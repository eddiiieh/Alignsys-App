// ignore_for_file: deprecated_member_use

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:mfiles_app/models/view_object.dart';
import 'package:mfiles_app/utils/error_messages.dart';
import 'package:mfiles_app/utils/snackbar_helper.dart';
import 'package:mfiles_app/widgets/scroll_jump_fab.dart';
import '../widgets/auto_suggest_dialog.dart';
import 'package:provider/provider.dart';
import '../services/mfiles_service.dart';
import '../widgets/lookup_field.dart';
import 'package:intl/intl.dart';
import '../theme/app_colors.dart';
import '../models/lookup_item.dart';
import '../models/vault_object_type.dart';
import '../models/quick_create_result.dart';
import 'dynamic_form_screen.dart';
import '../utils/conditional_properties.dart';

class TemplateFormScreen extends StatefulWidget {
  final int classId;
  final String className;
  final int templateObjectId;
  final String templateTitle;
  final int objectTypeId;
  final ViewObject? linkTarget;

  const TemplateFormScreen({
    super.key,
    required this.classId,
    required this.className,
    required this.templateObjectId,
    required this.templateTitle,
    required this.objectTypeId,
    required this.linkTarget,
  });

  @override
  State<TemplateFormScreen> createState() => _TemplateFormScreenState();
}

class _TemplateFormScreenState extends State<TemplateFormScreen> {
  List<Map<String, dynamic>> _props = [];
  bool _loading = true;
  bool _submitting = false;
  String? _error;

  static const _systemPropIds = {20, 21, 23, 25};

  // M-Files built-in: Class property
  static const _classPropId = 100;

  static final _uiDateFmt = DateFormat('dd MMM yyyy');
  static final _apiDateFmt = DateFormat('yyyy-MM-dd');

  final Map<int, TextEditingController> _controllers = {};
  final Map<int, dynamic> _values = {};
  final Map<int, List<dynamic>> _selectedLookupItems = {};
  final Map<int, int> _propTypeIds = {};
  final Map<int, bool> _propAllowAdding = {};
  final Map<int, bool> _propObjectTypeVL = {};

  final Map<int, bool?> _boolValues = {};

  // Tracks whether the user has attempted to submit the form, used to trigger validation messages on required fields.
  bool _submitAttempted = false;

  //
  final ScrollController _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _loadProps();
  }

  @override
  void dispose() {
    for (final c in _controllers.values) c.dispose();
    _scroll.dispose();
    super.dispose();
  }

    bool _resolveCanEdit(Map<String, dynamic> prop) {
    final up = prop['userPermission'];
    if (up == null) return true;

    // 1. Handle ClassProps format (Map)
    if (up is Map) {
      return up['editPermission'] as bool? ?? true;
    }

    // 2. Handle ClassTemplateProps format (List of user permissions)
    if (up is List) {
      final currentUserId = context.read<MFilesService>().mfilesUserId;
      for (final item in up) {
        if (item is Map && item['userid'] == currentUserId) {
          final perm = item['userPermission'];
          if (perm is Map) {
            return perm['editPermission'] as bool? ?? true;
          }
        }
      }
      // If the user isn't in the list, they don't have explicit permission.
      // Defaulting to false prevents them from editing fields they shouldn't.
      return false; 
    }

    return true; // Fallback
  }

  bool _isReadOnly(Map<String, dynamic> prop) {
    final id = (prop['propId'] as num?)?.toInt() ?? 0;
    final isAutomatic = prop['isAutomatic'] as bool? ?? false;
    final canEdit = _resolveCanEdit(prop);
    return isAutomatic || _systemPropIds.contains(id) || !canEdit;
  }

  bool _isVisible(Map<String, dynamic> prop) {
    return !(prop['isHidden'] as bool? ?? false);
  }

  // Returns true if the property is visible based on conditional rules.
  bool _isPropVisible(Map<String, dynamic> prop) {
    final id = (prop['propId'] as num?)?.toInt() ?? 0;
    return isConditionallyVisible(id, (depId) {
      // Boolean-typed controllers live in _boolValues; everything else in _values.
      return _boolValues.containsKey(depId)
          ? _boolValues[depId]
          : _values[depId];
    });
  }

  /// Resolves the object/value-list type ID from a prop map, trying all known
  /// key variants that different endpoints may return.
  int _resolveTypeId(Map<String, dynamic> prop) {
    final id = (prop['propId'] as num?)?.toInt() ?? 0;

    // Primary: use pre-fetched map from fetchClassProperties
    if (id > 0 && _propTypeIds.containsKey(id)) {
      return _propTypeIds[id]!;
    }

    // Fallback: try all known key variants
    final raw =
        prop['typeID'] ??
        prop['TypeID'] ??
        prop['typeId'] ??
        prop['TypeId'] ??
        prop['objectType'] ??
        prop['ObjectType'] ??
        prop['valueList'] ??
        prop['ValueList'];
    if (raw == null) {
      debugPrint(
        '⚠️ AutoSuggest: no typeID-like key on this prop. '
        'Available keys: ${prop.keys.toList()}',
      );
      return 0;
    }
    return raw is int
        ? raw
        : (raw is num ? raw.toInt() : int.tryParse('$raw') ?? 0);
  }

  /// Resolves whether the current user may add new items to this lookup's
  /// target, trying the raw prop map first (in case the template-props
  /// endpoint ever starts returning it directly) and falling back to the
  /// ClassProps-derived map. Defaults to false — if we can't confirm
  /// permission, we don't show the "+" button.
  bool _resolveAllowAdding(Map<String, dynamic> prop) {
    if (prop.containsKey('allowAdding')) {
      return prop['allowAdding'] as bool? ?? false;
    }
    final id = (prop['propId'] as num?)?.toInt() ?? 0;
    return _propAllowAdding[id] ?? false;
  }

  /// Resolves whether this lookup points at an M-Files object type (true)
  /// or a plain value list (false). See [_resolveAllowAdding] for the
  /// same fallback pattern.
  bool _resolveObjectTypeVL(Map<String, dynamic> prop) {
    if (prop.containsKey('objectTypeVL')) {
      return prop['objectTypeVL'] as bool? ?? false;
    }
    final id = (prop['propId'] as num?)?.toInt() ?? 0;
    return _propObjectTypeVL[id] ?? false;
  }

  // Keep _isReadOnly() exactly as-is — still used for controller setup,
  // validation, and payload building (automatic fields should never be
  // submitted by the user regardless of UI treatment).

  // NEW — used only to decide what appears in the form list at all.
  // System props and permission-locked fields stay hidden; automatic
  // fields are no longer excluded here, since we want to show them.
  bool _isFullyExcluded(Map<String, dynamic> prop) {
    final id = (prop['propId'] as num?)?.toInt() ?? 0;
    final canEdit = _resolveCanEdit(prop);
    // Hide most system props, but allow Class through so we can render it read-only
    if (id == _classPropId) return !canEdit;
    return _systemPropIds.contains(id) || !canEdit;
  }

  bool _isAutomatic(Map<String, dynamic> prop) =>
      prop['isAutomatic'] as bool? ?? false;

  Future<void> _loadProps() async {
    if (widget.templateObjectId <= 0) {
    setState(() {
      _loading = false;
      _error = 'This template is missing its object ID — pick it again.';
    });
    return;
  }
    final service = context.read<MFilesService>();
    final vaultGuid = service.selectedVault?.guid ?? '';
    setState(() {
      _loading = true;
      _error = null;
    });

    try {
      final data = await service.fetchClassTemplateProps(
        vaultGuid: vaultGuid,
        classId: widget.classId,
        objectId: widget.templateObjectId,
        userId: service.currentUserId,
      );

      // ── Fetch class properties separately just to resolve typeId per propId ──
      // fetchClassTemplateProps doesn't return typeID; fetchClassProperties does.
      try {
        await service.fetchClassProperties(widget.objectTypeId, widget.classId);
        for (final cp in service.classProperties) {
          if (cp.id > 0 && cp.typeId > 0) {
            _propTypeIds[cp.id] = cp.typeId;
          }
          if (cp.id > 0) {
            _propAllowAdding[cp.id] = cp.allowAdding;
            _propObjectTypeVL[cp.id] = cp.objectTypeVL;
          }
        }
        debugPrint('🔑 Resolved typeIds: $_propTypeIds');
      } catch (e) {
        debugPrint('⚠️ Could not resolve typeIds from class props: $e');
      }

      for (final prop in data) {
        final id = (prop['propId'] as num?)?.toInt() ?? 0;
        if (id <= 0) continue; 
        final value = (prop['value'] ?? '').toString();
        final type = prop['propertytype'] as String? ?? '';
        if (_isReadOnly(prop) && id != _classPropId) continue;

        // Capture the class value even though it's read-only
        if (id == _classPropId) {
          _values[id] = value.isNotEmpty ? value : widget.className;
          continue;
        }

        switch (type) {
          case 'MFDatatypeText':
          case 'MFDatatypeMultiLineText':
            _controllers[id] = TextEditingController(text: value);
            break;
          case 'MFDatatypeInteger':
            _controllers[id] = TextEditingController(
              text:
                  value.isNotEmpty &&
                          int.tryParse(value.split('.').first) != null
                      ? value.split('.').first
                      : '',
            );
            break;
          case 'MFDatatypeFloating':
            _controllers[id] = TextEditingController(
              text:
                  value.isNotEmpty && double.tryParse(value) != null
                      ? value
                      : '',
            );
            break;
          case 'MFDatatypeDate':
            _values[id] = _normaliseDateValue(value);
            break;
          case 'MFDatatypeLookup':
          case 'MFDatatypeMultiSelectLookup':
            _values[id] = null;
            break;
          case 'MFDatatypeBoolean':
            _boolValues[id] = null;
            break;
          default:
            _controllers[id] = TextEditingController(text: value);
            break;
        }
      }

      // Ensure the Class property is always present, even if the template didn't return it (some templates may not include it explicitly).
      final hasClassProp =
          data.any((p) => (p['propId'] as num?)?.toInt() == _classPropId);
      if (!hasClassProp) {
        data.insert(0, {
          'propId': _classPropId,
          'propertytype': 'MFDatatypeText',
          'value': widget.className,
          'isRequired': false,
          'isHidden': false,
          'isAutomatic': false,
          'title': 'Class',
          'userPermission': {'editPermission': false},
        });
        _values[_classPropId] = widget.className;
      }

      setState(() {
        _props = data;
        _loading = false;
      });
    } catch (e, st) {
      debugPrint('❌ _loadProps failed: $e'); // <--- You will now see the exact type error in terminal
      debugPrint('   stack: $st');
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  String? _normaliseDateValue(String raw) {
    if (raw.isEmpty) return null;
    if (RegExp(r'^\d{4}-\d{2}-\d{2}').hasMatch(raw)) {
      return raw.substring(0, 10);
    }
    try {
      final parts = raw.split('/');
      if (parts.length == 3) {
        final m = int.parse(parts[0]);
        final d = int.parse(parts[1]);
        final y = int.parse(parts[2].split(' ')[0]);
        return '${y.toString().padLeft(4, '0')}-'
            '${m.toString().padLeft(2, '0')}-'
            '${d.toString().padLeft(2, '0')}';
      }
    } catch (_) {}
    return null;
  }

  Map<String, dynamic> _buildPropEntry({
    required int id,
    required String type,
    required dynamic rawValue,
    required bool isRequired,
    required Map<String, dynamic> prop,
  }) {
    String stringValue;

    switch (type) {
      case 'MFDatatypeInteger':
        stringValue = (int.tryParse(rawValue.toString()) ?? 0).toString();
        break;
      case 'MFDatatypeFloating':
        final d = double.tryParse(rawValue.toString()) ?? 0.0;
        stringValue = d.toString().contains('.') ? d.toString() : '$d.0';
        break;
      case 'MFDatatypeDate':
        stringValue = rawValue.toString();
        break;
      case 'MFDatatypeLookup':
        final intId =
            rawValue is int ? rawValue : int.tryParse(rawValue.toString()) ?? 0;
        stringValue = intId.toString();
        break;
      case 'MFDatatypeMultiSelectLookup':
        if (rawValue is List) {
          stringValue = rawValue
              .map((e) => e is int ? e : int.tryParse('$e') ?? 0)
              .join(',');
        } else {
          stringValue = rawValue.toString();
        }
        break;
      case 'MFDatatypeBoolean':
        if (rawValue is bool) {
          stringValue = rawValue.toString();
        } else {
          final s = rawValue.toString().toLowerCase().trim();
          stringValue =
              (s == 'true' || s == 'yes' || s == '1') ? 'true' : 'false';
        }
        break;
      default:
        stringValue = rawValue.toString();
    }

    return {
      'propId': id,
      'propertytype': type,
      'value': stringValue,
      'isRequired': isRequired,
      'isHidden': prop['isHidden'] ?? false,
      'isAutomatic': prop['isAutomatic'] ?? false,
      'title': prop['title'] ?? '',
    };
  }

  Future<void> _submit() async {
    setState(() => _submitAttempted = true);

    // ── Required-field validation ────────────────────────────────────────
    for (final prop in _props) {
      if (!_isVisible(prop) || _isReadOnly(prop) || !_isPropVisible(prop)) {
        continue;
      }
      final required = prop['isRequired'] as bool? ?? false;
      if (!required) continue;

      final id = (prop['propId'] as num?)?.toInt() ?? 0;
      final type = prop['propertytype'] as String? ?? '';
      final ctrl = _controllers[id];
      final val = _values[id];

      bool isEmpty;
      if (ctrl != null) {
        isEmpty = ctrl.text.trim().isEmpty;
      } else if (type == 'MFDatatypeLookup') {
        isEmpty = val == null;
      } else if (type == 'MFDatatypeMultiSelectLookup') {
        isEmpty = val == null || (val is List && val.isEmpty);
      } else if (type == 'MFDatatypeBoolean') {
        isEmpty = _boolValues[id] == null;
      } else {
        isEmpty = val == null || val.toString().trim().isEmpty;
      }

      if (isEmpty) {
        _showSnack(
          'Required field "${prop['title']}" is missing',
          isError: true,
        );
        return;
      }
    }

    final service = context.read<MFilesService>();
    final vaultGuid = service.selectedVault?.guid ?? '';
    setState(() => _submitting = true);

    try {
      final propsPayload = <Map<String, dynamic>>[];

      for (final prop in _props) {
        final id = (prop['propId'] as num?)?.toInt() ?? 0;
        final type = prop['propertytype'] as String? ?? '';
        final isRequired = prop['isRequired'] as bool? ?? false;

        if (_isReadOnly(prop)) continue;
        if (!_isPropVisible(prop)) continue;

        dynamic rawValue;

        if (type == 'MFDatatypeText' ||
            type == 'MFDatatypeMultiLineText' ||
            type == 'MFDatatypeInteger' ||
            type == 'MFDatatypeFloating') {
          rawValue = _controllers[id]?.text.trim() ?? '';
          if ((rawValue as String).isEmpty && !isRequired) continue;
        } else if (type == 'MFDatatypeLookup') {
          rawValue = _values[id];
          if (rawValue == null) {
            if (!isRequired) continue;
            rawValue = 0;
          }
        } else if (type == 'MFDatatypeMultiSelectLookup') {
          rawValue = _values[id];
          if (rawValue == null || (rawValue is List && rawValue.isEmpty)) {
            if (!isRequired) continue;
            rawValue = <int>[];
          }
        } else if (type == 'MFDatatypeDate') {
          rawValue = _values[id] ?? '';
          if ((rawValue as String).isEmpty && !isRequired) continue;
        } else if (type == 'MFDatatypeBoolean') {
          final bv = _boolValues[id];
          if (bv == null && !isRequired) continue;
          rawValue = bv ?? false;
        } else {
          rawValue = _values[id] ?? _controllers[id]?.text ?? '';
          if (rawValue.toString().isEmpty && !isRequired) continue;
        }

        propsPayload.add(
          _buildPropEntry(
            id: id,
            type: type,
            rawValue: rawValue,
            isRequired: isRequired,
            prop: prop,
          ),
        );
      }

      if (kDebugMode) {
        debugPrint('📤 Template payload props:');
        for (final p in propsPayload) {
          debugPrint(
            '   ${p['title']}(${p['propertytype']}) = '
            '${p['value']} [${p['value'].runtimeType}]',
          );
        }
      }

      final payload = {
        'VaultGuid': vaultGuid,
        'ClassID': widget.classId,
        'ObjectId': widget.templateObjectId,
        'UserID': service.currentUserId,
        'Properties': propsPayload,
        'mfilesCreate': true,
      };

      // ── Create ─────────────────────────────────────────────────────────
      // NOTE: this expects createObjectFromTemplate to return int? (the new
      // object ID) or null. If it still returns Future<void>, change its
      // signature in MFilesService to `Future<int?>` and return the ID from
      // the response body. If you can't get the ID yet, swap `newObjectId`
      // below for `null` — the flow still works, it just skips invalidating
      // the new object's cache.
      final newObjectId = await service.createObjectFromTemplate(payload);
      if (!mounted) return;

      unawaited(service.fetchRecentObjects());

      // Pop FIRST (this is what was tripping _debugLocked when combined with
      // _showSnack in the same frame). The caller shows any success message.
      if (widget.linkTarget != null) {
        Navigator.of(context).pop(
          LinkedCreationResult(
            objectId: newObjectId,
            objectTypeId: widget.objectTypeId,
            classId: widget.classId,
          ),
        );
      } else {
        Navigator.of(context).pop(true);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _submitting = false);
      _showSnack('Error: $e', isError: true);
    }
  }

  void _showSnack(String message, {bool isError = false}) {
    if (!mounted) return;
    if (isError) {
      SnackbarHelper.showError(context, message);
    } else {
      SnackbarHelper.showSuccess(context, message);
    }
  }

  Future<void> _pickDate(int propId) async {
    final existing = _values[propId];
    DateTime initial;
    try {
      initial = existing != null && existing.toString().isNotEmpty
          ? _apiDateFmt.parse(existing.toString())
          : DateTime.now();
    } catch (_) {
      initial = DateTime.now();
    }

    final date = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(1900),
      lastDate: DateTime(2200),
      builder: (ctx, child) => Theme(
        data: Theme.of(ctx).copyWith(
          colorScheme: ColorScheme.fromSeed(
            seedColor: ctx.colors.brand,
            brightness: Theme.of(ctx).brightness,
          ),
        ),
        child: child!,
      ),
    );
    if (date != null) {
      setState(() => _values[propId] = _apiDateFmt.format(date));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: context.colors.surface,
      appBar: AppBar(
        backgroundColor: AppColors.primary,
        foregroundColor: Colors.white,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.templateTitle,
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
            ),
            Text(
              widget.className,
              style: const TextStyle(fontSize: 12, color: Colors.white70),
            ),
          ],
        ),
      ),
      floatingActionButton:
          (_loading || _error != null)
              ? null
              : ScrollJumpFab(controller: _scroll),
      bottomNavigationBar:
          (_loading || _error != null)
              ? null
              : Container(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                decoration: BoxDecoration(
                  color: context.colors.surfaceElevated,
                  border: Border(top: BorderSide(color: context.colors.divider)),
                ),
                child: SafeArea(
                  top: false,
                  child: SizedBox(
                    width: double.infinity,
                    height: 52,
                    child: ElevatedButton.icon(
                      onPressed: _submitting ? null : _submit,
                      icon:
                          _submitting
                              ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2.5,
                                  valueColor: AlwaysStoppedAnimation<Color>(
                                    Colors.white,
                                  ),
                                ),
                              )
                              : const Icon(
                                Icons.check_circle_rounded,
                                size: 20,
                              ),
                      label: Text(
                        _submitting ? 'Creating...' : 'Create from Template',
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: context.colors.brand,
                        foregroundColor: Colors.white,
                        elevation: 0,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
      body:
          _loading
              ? const Center(child: CircularProgressIndicator())
              : _error != null
              ? _buildError()
              : _buildForm(),
    );
  }

  Widget _buildForm() {
    final editableProps =
        _props
            .where(
              (p) => _isVisible(p) && !_isFullyExcluded(p) && _isPropVisible(p),
            )
            .toList();
    if (editableProps.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.info_outline, size: 40, color: context.colors.textTertiary),
              const SizedBox(height: 16),
              Text(
                'No editable fields for this template.',
                style: TextStyle(fontSize: 15, color: context.colors.textSecondary),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      );
    }

    return ListView(
      controller: _scroll,
      padding: EdgeInsets.fromLTRB(16, 16, 16, 16),
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      children: [
        _sectionHeader(
          'Fill in Details',
          subtitle: 'These fields will be reflected in the document.',
        ),
        const SizedBox(height: 12),
        Container(
          decoration: BoxDecoration(
            color: context.colors.surfaceElevated,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: context.colors.divider),
            boxShadow: [
              BoxShadow(
                color: context.colors.shadow,
                blurRadius: 14,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          padding: const EdgeInsets.all(16),
          child: Column(
            children: List.generate(editableProps.length * 2 - 1, (i) {
              if (i.isOdd) {
                return Padding(
                  padding: EdgeInsets.symmetric(vertical: 12),
                  child: Divider(
                    height: 1,
                    thickness: 1,
                    color: context.colors.divider,
                  ),
                );
              }
              return _buildEditableField(editableProps[i ~/ 2]);
            }),
          ),
        ),
      ],
    );
  }

  // Builds a single editable field widget based on the property map. Handles automatic fields, text fields, date pickers, lookups, booleans, etc.
  Widget _buildEditableField(Map<String, dynamic> prop) {
    final id = (prop['propId'] as num?)?.toInt() ?? 0;
    final title = prop['title'] as String? ?? 'Field $id';
    final required = prop['isRequired'] as bool? ?? false;

    // Class is always shown, always read-only (templates carry it implicitly).
    if (id == _classPropId) {
      final classValue = (_values[id] ?? widget.className).toString();
      return _readOnlyClassTile(title: title, value: classValue);
    }

    if (_isAutomatic(prop)) {
      return _automaticFieldTile(title: title, required: required);
    }

    final type = prop['propertytype'] as String? ?? '';
    final typeId = _resolveTypeId(prop);
    final allowAdding = _resolveAllowAdding(prop);
    final objectTypeVL = _resolveObjectTypeVL(prop);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: RichText(
            text: TextSpan(
              text: title,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: context.colors.textSecondary,
              ),
              children:
                  required
                      ? [
                        TextSpan(
                          text: ' *',
                          style: TextStyle(
                            color: context.colors.dangerText,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ]
                      : [],
            ),
          ),
        ),
        _buildInputForType(
          id,
          type,
          title,
          required,
          typeId,
          allowAdding,
          objectTypeVL,
        ),
      ],
    );
  }

  //
  Widget _readOnlyClassTile({required String title, required String value}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: context.colors.textSecondary,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              value,
              textAlign: TextAlign.right,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w500,
                color: context.colors.textPrimary,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Icon(
            Icons.lock_outline_rounded,
            size: 15,
            color: context.colors.textTertiary,
          ),
        ],
      ),
    );
  }

  // A read-only tile for automatic fields, showing the title and a note that
  Widget _automaticFieldTile({required String title, required bool required}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          RichText(
            text: TextSpan(
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: context.colors.textSecondary,
              ),
              children: [
                TextSpan(text: title),
                if (required)
                  TextSpan(
                    text: ' *',
                    style: TextStyle(
                      color: context.colors.dangerText,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                const TextSpan(text: ' :'),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '(Automatic)',
              textAlign: TextAlign.right,
              style: TextStyle(
                fontSize: 13.5,
                fontStyle: FontStyle.italic,
                fontWeight: FontWeight.w400,
                color: context.colors.textTertiary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildInputForType(
    int id,
    String type,
    String label,
    bool required,
    int typeId,
    bool allowAdding,
    bool objectTypeVL,
  ) {
    switch (type) {
      case 'MFDatatypeText':
      case 'MFDatatypeMultiLineText':
        final ctrl = _controllers.putIfAbsent(
          id,
          () => TextEditingController(),
        );
        return TextField(
          controller: ctrl,
          maxLines: type == 'MFDatatypeMultiLineText' ? 4 : 1,
          onChanged: (_) => setState(() {}),
          cursorColor: context.colors.brand,
          decoration: _textDeco(
            hint: 'Enter ${label.toLowerCase()}...',
            filled: ctrl.text.trim().isNotEmpty,
          ),
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w500,
            color: context.colors.textPrimary,
          ),
        );

      case 'MFDatatypeInteger':
        final ctrl = _controllers.putIfAbsent(
          id,
          () => TextEditingController(),
        );
        return TextField(
          controller: ctrl,
            maxLines: type == 'MFDatatypeMultiLineText' ? 4 : 1,
            onChanged: (_) => setState(() {}),
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w500,
              color: context.colors.textPrimary,
            ),
            cursorColor: context.colors.brand,
            decoration: _textDeco(
              hint: 'Enter number...',
              filled: ctrl.text.trim().isNotEmpty,
            ),
          );

      case 'MFDatatypeFloating':
        final ctrl = _controllers.putIfAbsent(
          id,
          () => TextEditingController(),
        );
        return TextField(
          controller: ctrl,
          maxLines: type == 'MFDatatypeMultiLineText' ? 4 : 1,
          onChanged: (_) => setState(() {}),
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w500,
            color: context.colors.textPrimary,
          ),
          cursorColor: context.colors.brand,
          decoration: _textDeco(
            hint: 'Enter amount...',
            filled: ctrl.text.trim().isNotEmpty,
          ),
        );

      case 'MFDatatypeDate':
        final val = _values[id];
        final has = val != null && val.toString().isNotEmpty;
        String display = 'Tap to select date';
        if (has) {
          try {
            display = _uiDateFmt.format(_apiDateFmt.parse(val.toString()));
          } catch (_) {
            display = val.toString();
          }
        }
        return GestureDetector(
          onTap: () => _pickDate(id),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
            decoration: BoxDecoration(
              color: has ? context.colors.brandTint : context.colors.surfaceSunken,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: has ? context.colors.brand : context.colors.border,
                width: has ? 1.5 : 1,
              ),
            ),
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(5),
                  decoration: BoxDecoration(
                    color: has
                        ? context.colors.brand.withOpacity(0.1)
                        : context.colors.surfaceSunken,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Icon(
                    Icons.calendar_today_rounded,
                    size: 16,
                    color: has
                        ? context.colors.brand
                        : context.colors.textTertiary,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    display,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: has ? FontWeight.w500 : FontWeight.w400,
                      color: has
                          ? context.colors.textPrimary
                          : context.colors.textTertiary,
                    ),
                  ),
                ),
                has
                    ? Icon(Icons.check_circle_rounded,
                        color: context.colors.brand, size: 18)
                    : Icon(Icons.keyboard_arrow_down,
                        color: context.colors.textTertiary, size: 20),
              ],
            ),
          ),
        );

      case 'MFDatatypeBoolean':
        final bv = _boolValues[id];
        return _buildBooleanField(id, bv, required);

      case 'MFDatatypeLookup':
        final hasValue = _values[id] != null;
        return _lookupShell(
          label: label,
          required: required,
          hasValue: hasValue,
          isSingleSelect: true,
          onCreateNew: _resolveLookupCreateCallback(
            propId: id,
            label: label,
            typeId: typeId,
            allowAdding: allowAdding,
            objectTypeVL: objectTypeVL,
            isMulti: false,
          ),
          field: LookupField(
            title: label,
            propertyId: id,
            isMultiSelect: false,
            preSelectedIds: hasValue ? [_values[id] as int] : [],
            injectedItems: (_selectedLookupItems[id])?.cast<LookupItem>(),
            onSelected: (items) {
              setState(() {
                if (items.isNotEmpty) {
                  _values[id] = items.first.id;
                  _selectedLookupItems[id] = items;
                } else {
                  _values[id] = null;
                  _selectedLookupItems.remove(id);
                }
              });
              if (items.isNotEmpty) {
                _triggerAutoSuggest(
                  selectedObjectId: items.first.id,
                  selectedObjectTypeId: typeId,
                  displayLabel: items.first.displayValue,
                );
              }
            },
          ),
        );

      case 'MFDatatypeMultiSelectLookup':
        final selectedItems = _selectedLookupItems[id] ?? [];
        final selectedIds =
            (_values[id] is List) ? (_values[id] as List).cast<int>() : <int>[];
        return _lookupShell(
          label: label,
          required: required,
          hasValue: selectedIds.isNotEmpty,
          selectedTexts:
              selectedItems.map((e) => e.displayValue.toString()).toList(),
          selectedItems: selectedItems,
          propertyId: id,
          onCreateNew: _resolveLookupCreateCallback(
            propId: id,
            label: label,
            typeId: typeId,
            allowAdding: allowAdding,
            objectTypeVL: objectTypeVL,
            isMulti: true,
          ),
          field: LookupField(
            key: ValueKey(selectedIds.join(',')),
            title: label,
            propertyId: id,
            isMultiSelect: true,
            preSelectedIds: selectedIds,
            injectedItems: selectedItems.cast<LookupItem>(),
            onSelected: (items) {
              setState(() {
                _values[id] = items.map((i) => i.id).toList();
                _selectedLookupItems[id] = items;
              });
              if (items.isNotEmpty) {
                _triggerAutoSuggest(
                  selectedObjectId: items.first.id,
                  selectedObjectTypeId: typeId,
                  displayLabel: items.first.displayValue,
                );
              }
            },
          ),
        );

      default:
        final ctrl = _controllers.putIfAbsent(
          id,
          () => TextEditingController(),
        );
        return TextField(
          controller: ctrl,
          onChanged: (_) => setState(() {}),
          decoration: _textDeco(
            hint: 'Enter value...',
            filled: ctrl.text.trim().isNotEmpty,
          ),
          style: const TextStyle(fontSize: 14, color: Color(0xFF111827)),
        );
    }
  }

  Widget _buildBooleanField(int id, bool? current, bool required) {
    Widget pill(String label, bool value) {
      final selected = current == value;
      final c = context.colors;
      return Expanded(
        child: GestureDetector(
          onTap: () => setState(() => _boolValues[id] = value),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            margin: const EdgeInsets.all(4),
            padding: const EdgeInsets.symmetric(vertical: 10),
            decoration: BoxDecoration(
              color: selected ? c.brand : Colors.transparent,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              label,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: selected ? Colors.white : context.colors.textSecondary,
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      decoration: BoxDecoration(
        color: context.colors.surfaceSunken,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: context.colors.border),
      ),
      child: Row(
        children: [
          pill('Yes', true),
          Container(width: 1, height: 36, color: context.colors.divider),
          pill('No', false),
        ],
      ),
    );
  }

  InputDecoration _textDeco({required String hint, required bool filled}) {
    final c = context.colors;
    return InputDecoration(
      hintText: hint,
      hintStyle: TextStyle(color: c.textTertiary, fontSize: 13),
      filled: true,
      fillColor: filled ? c.brandTint : c.inputFill,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(
          color: filled ? c.brand : c.inputBorder,
          width: filled ? 1.5 : 1,
        ),
      ),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: c.inputBorder),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: c.brand, width: 2),
      ),
      suffixIcon:
          filled
              ? Icon(
                Icons.check_circle_rounded,
                color: c.brand,
                size: 18,
              )
              : null,
    );
  }

  Widget _lookupShell({
    required String label,
    required bool required,
    required bool hasValue,
    required Widget field,
    bool isSingleSelect = false,
    List<String>? selectedTexts,
    List<dynamic>? selectedItems,
    int? propertyId,
    VoidCallback? onCreateNew,
  }) {
    final showMulti = selectedTexts != null && selectedTexts.isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 200),
                decoration: BoxDecoration(
                  color: hasValue ? context.colors.brandTint : context.colors.surfaceSunken,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: hasValue ? context.colors.brand : context.colors.border,
                    width: hasValue ? 1.5 : 1,
                  ),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        child: field,
                      ),
                    ),
                    if (hasValue)
                      Padding(
                        padding: EdgeInsets.only(right: 12),
                        child: Icon(
                          Icons.check_circle_rounded,
                          color: context.colors.brand,
                          size: 18,
                        ),
                      ),
                  ],
                ),
              ),
            ),
            if (onCreateNew != null) ...[
              const SizedBox(width: 8),
              _quickCreateButton(onCreateNew),
            ],
          ],
        ),
        if (showMulti) ...[
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: List.generate(selectedTexts.length, (index) {
              return Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: context.colors.brandTint,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: context.colors.brand.withOpacity(0.35)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        selectedTexts[index],
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: context.colors.brand,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    GestureDetector(
                      onTap: () {
                        if (propertyId == null || selectedItems == null) return;
                        setState(() {
                          final newItems = List<dynamic>.from(selectedItems)
                            ..removeAt(index);
                          _selectedLookupItems[propertyId] = newItems;
                          _values[propertyId] =
                              newItems.map((i) => i.id).toList();
                        });
                      },
                      child: Container(
                        width: 16,
                        height: 16,
                        decoration: BoxDecoration(
                          color: context.colors.brand.withOpacity(0.2),
                          shape: BoxShape.circle,
                        ),
                        child: Icon(
                          Icons.close,
                          size: 10,
                          color: context.colors.brand,
                        ),
                      ),
                    ),
                  ],
                ),
              );
            }),
          ),
        ],
        if (_submitAttempted && required && !hasValue)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Row(
              children: [
                Icon(Icons.error_outline, size: 14, color: context.colors.dangerText),
                const SizedBox(width: 4),
                Text(
                  'This field is required',
                  style: TextStyle(color: context.colors.dangerText, fontSize: 12),
                ),
              ],
            ),
          ),
      ],
    );
  }

  /// The blue "+" button rendered next to lookup fields, matching the web
  /// app's inline quick-create affordance.
  Widget _quickCreateButton(VoidCallback onTap) {
    return Material(
      color: context.colors.brand,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: const SizedBox(
          width: 48,
          height: 48,
          child: Icon(Icons.add, color: Colors.white, size: 22),
        ),
      ),
    );
  }

  Widget _sectionHeader(String title, {String? subtitle}) {
    final c = context.colors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w800,
            color: c.textPrimary,
          ),
        ),
        if (subtitle != null) ...[
          const SizedBox(height: 3),
          Text(
            subtitle,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: c.textSecondary,
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildError() {
    final c = context.colors;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.error_outline_rounded,
                size: 48, color: c.dangerText),
            const SizedBox(height: 16),
            Text(
              'Failed to load template',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: c.textPrimary,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              humanizeError(_error!),
              style: TextStyle(fontSize: 13, color: c.textSecondary),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 20),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: c.brand,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
              onPressed: () {
                setState(() {
                  _loading = true;
                  _error = null;
                });
                _loadProps();
              },
              child: const Text('Retry'),
            ),
          ],
        ),
      ),
    );
  }

  // ── QUICK CREATE (inline "+" button on lookup fields) ──────────────────────

  /// Decides which inline "+" action (if any) applies to a lookup property:
  /// - null: user lacks permission to add (allowAdding == false)
  /// - full quick-create screen: the lookup targets an M-Files object type
  /// - lightweight add-value dialog: the lookup targets a plain value list
  VoidCallback? _resolveLookupCreateCallback({
    required int propId,
    required String label,
    required int typeId,
    required bool allowAdding,
    required bool objectTypeVL,
    required bool isMulti,
  }) {
    if (!allowAdding) return null;
    if (objectTypeVL) {
      return () => _handleQuickCreate(
        propId: propId,
        label: label,
        typeId: typeId,
        isMulti: isMulti,
      );
    }
    return () => _handleAddValueListItem(
      propId: propId,
      label: label,
      typeId: typeId,
      isMulti: isMulti,
    );
  }

  /// Pushes a [DynamicFormScreen] scoped to [typeId] so the user can create
  /// a related object without leaving this template form.
  Future<void> _handleQuickCreate({
    required int propId,
    required String label,
    required int typeId,
    required bool isMulti,
  }) async {
    final service = context.read<MFilesService>();

    if (typeId <= 0) {
      _showSnack(
        'Cannot create a new $label: target type unknown',
        isError: true,
      );
      return;
    }

    final targetType = service.objectTypes.firstWhere(
      (t) => t.id == typeId,
      orElse:
          () => VaultObjectType(
            id: typeId,
            displayName: label,
            isDocument: false,
            name: label,
            alias: '',
          ),
    );

    final result = await Navigator.push<QuickCreateResult>(
      context,
      MaterialPageRoute(
        builder:
            (_) =>
                DynamicFormScreen(objectType: targetType, isQuickCreate: true),
      ),
    );

    if (result == null || !mounted) return;

    if (result.objectId == null) {
      _showSnack('$label created — please select it from the search list');
      return;
    }

    final newItem = LookupItem(
      id: result.objectId!,
      displayValue: result.displayValue,
    );

    setState(() {
      if (isMulti) {
        final existing = List<LookupItem>.from(
          (_selectedLookupItems[propId] ?? const []).cast<LookupItem>(),
        );
        if (!existing.any((i) => i.id == newItem.id)) {
          existing.add(newItem);
        }
        _selectedLookupItems[propId] = existing;
        _values[propId] = existing.map((i) => i.id).toList();
      } else {
        _selectedLookupItems[propId] = [newItem];
        _values[propId] = newItem.id;
      }
    });

    _showSnack('$label created and selected');

    _triggerAutoSuggest(
      selectedObjectId: newItem.id,
      selectedObjectTypeId: typeId,
      displayLabel: newItem.displayValue,
    );
  }

  /// Opens a lightweight "add a value" dialog for lookups that point at a
  /// plain value list (not an M-Files object type) — just a name, no class
  /// or metadata, posted straight to AddValuelistItem.
  Future<void> _handleAddValueListItem({
    required int propId,
    required String label,
    required int typeId,
    required bool isMulti,
  }) async {
    if (typeId <= 0) {
      _showSnack('Cannot add a new $label: value list unknown', isError: true);
      return;
    }

    final controller = TextEditingController();

    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        final c = context.colors;
        return Dialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          insetPadding:
              const EdgeInsets.symmetric(horizontal: 24, vertical: 40),
          backgroundColor: c.surfaceElevated,
          surfaceTintColor: Colors.transparent,
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Add new $label',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: controller,
                  autofocus: true,
                  style: TextStyle(color: c.textPrimary),
                  cursorColor: c.brand,
                  decoration: InputDecoration(
                    hintText: 'Enter ${label.toLowerCase()}',
                    hintStyle: TextStyle(color: c.textTertiary),
                    filled: true,
                    fillColor: c.inputFill,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 12,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide(color: c.inputBorder),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide(color: c.inputBorder),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide(color: c.brand, width: 2),
                    ),
                  ),
                  onSubmitted: (v) =>
                      Navigator.pop(dialogContext, v.trim()),
                ),
                const SizedBox(height: 20),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: () => Navigator.pop(dialogContext),
                      child: Text(
                        'Cancel',
                        style: TextStyle(color: c.textSecondary),
                      ),
                    ),
                    const SizedBox(width: 8),
                    ElevatedButton(
                      onPressed: () =>
                          Navigator.pop(dialogContext, controller.text.trim()),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: c.brand,
                        foregroundColor: Colors.white,
                        elevation: 0,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 20,
                          vertical: 12,
                        ),
                      ),
                      child: const Text('Add'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );

    if (name == null || name.isEmpty || !mounted) return;

    final service = context.read<MFilesService>();
    final newItem = await service.addValueListItem(
      valueListId: typeId,
      name: name,
    );

    if (!mounted) return;

    if (newItem == null) {
      _showSnack(
        'Failed to add value: ${service.error ?? "unknown error"}',
        isError: true,
      );
      return;
    }

    setState(() {
      if (isMulti) {
        final existing = List<LookupItem>.from(
          (_selectedLookupItems[propId] ?? const []).cast<LookupItem>(),
        );
        if (!existing.any((i) => i.id == newItem.id)) {
          existing.add(newItem);
        }
        _selectedLookupItems[propId] = existing;
        _values[propId] = existing.map((i) => i.id).toList();
      } else {
        _selectedLookupItems[propId] = [newItem];
        _values[propId] = newItem.id;
      }
    });

    _showSnack('$label value added and selected');
  }

  Future<void> _triggerAutoSuggest({
    required int selectedObjectId,
    required int selectedObjectTypeId,
    required String displayLabel,
  }) async {
    debugPrint(
      '🔍 AutoSuggest: objectId=$selectedObjectId typeId=$selectedObjectTypeId',
    );

    // ADDED: warn early if typeId resolved to 0 so we know to check the log
    // above for the "no typeID-like key" diagnostic from _resolveTypeId.
    if (selectedObjectTypeId == 0) {
      debugPrint(
        '⚠️ AutoSuggest: selectedObjectTypeId resolved to 0 — '
        'GetObjectViewProps will likely return nothing usable. Check the '
        '"no typeID-like key" log above for the real keys on this prop.',
      );
    }

    final service = context.read<MFilesService>();

    await Future.delayed(const Duration(milliseconds: 350));
    if (!mounted) return;

    showCheckingDialog(context);

    List<Map<String, dynamic>> fetched;
    try {
      fetched = await service.fetchObjectViewProps(
        objectId: selectedObjectId,
        objectTypeId: selectedObjectTypeId,
      );
    } catch (e) {
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
      return;
    }
    if (!mounted) return;
    Navigator.of(context, rootNavigator: true).pop();

    final formPropIds =
        _props
            .where(
              (p) =>
                  !(p['isHidden'] as bool? ?? false) &&
                  !(p['isAutomatic'] as bool? ?? false),
            )
            .map((p) => (p['propId'] as num?)?.toInt() ?? 0)
            .where((id) => id > 0)
            .toSet();

    final suggestions = extractSuggestions(
      fetchedProps: fetched,
      formPropertyIds: formPropIds,
    );

    debugPrint(
      '🔍 AutoSuggest: fetched ${fetched.length} props, '
      'formPropIds=$formPropIds, suggestions=${suggestions.length}',
    );

    if (suggestions.isEmpty || !mounted) return;

    final chosen = await showSuggestionsDialog(
      context: context,
      suggestions: suggestions,
      sourceLabel: displayLabel,
    );
    if (chosen == null || !mounted) return;
    _applySuggestions(chosen);
  }

  void _applySuggestions(List<SuggestedField> fields) {
    setState(() {
      for (final f in fields) {
        final type = f.propertyType.toLowerCase();

        if (type.contains('multiselectlookup')) {
          final ids = (f.rawValue as List).cast<int>();
          _values[f.propertyId] = ids;
          final names = f.displayValue.split(', ');
          _selectedLookupItems[f.propertyId] = List.generate(
            ids.length,
            (i) => LookupItem(
              id: ids[i],
              displayValue: i < names.length ? names[i] : ids[i].toString(),
            ),
          );
        } else if (type.contains('lookup')) {
          _values[f.propertyId] = f.rawValue as int;
          _selectedLookupItems[f.propertyId] = [
            LookupItem(id: f.rawValue as int, displayValue: f.displayValue),
          ];
        } else if (type.contains('text') ||
            type.contains('integer') ||
            type.contains('float')) {
          _controllers[f.propertyId]?.text = f.rawValue.toString();
        } else if (type.contains('boolean')) {
          _boolValues[f.propertyId] = f.rawValue as bool?;
        } else if (type.contains('date')) {
          _values[f.propertyId] = f.rawValue;
        } else {
          _values[f.propertyId] = f.rawValue;
        }
      }
    });
  }
}
