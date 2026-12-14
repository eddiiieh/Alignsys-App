// ignore_for_file: deprecated_member_use
import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:mfiles_app/utils/snackbar_helper.dart';
import 'package:mfiles_app/widgets/grouped_picker_sheet.dart';
import 'package:mfiles_app/widgets/scroll_jump_fab.dart';
import '../widgets/auto_suggest_dialog.dart';
import '../widgets/lookup_field.dart';
import 'package:provider/provider.dart';

import '../models/class_property.dart';
import '../models/object_class.dart';
import '../models/object_creation_request.dart';
import '../models/vault_object_type.dart';

import '../widgets/network_banner.dart';
import '../services/mfiles_service.dart';
import '../theme/app_colors.dart';
import '../models/lookup_item.dart';
import '../models/quick_create_result.dart';
import '../models/view_object.dart';
import '../utils/conditional_properties.dart';
import 'package:path_provider/path_provider.dart';
import 'template_form_screen.dart';

class DynamicFormScreen extends StatefulWidget {
  const DynamicFormScreen({
    super.key,
    required this.objectType,
    this.objectClass,
    this.isQuickCreate = false,
    this.scannedFile,
    this.linkTarget,
    this.copyFrom,
    this.copyFromPrefetchedProps,
    this.templateId,
    this.classChangeFrom,
    this.classChangeTo,
    this.classChangeFromProps,
    this.classChangeCarryOverProps,
  });

  final VaultObjectType objectType;
  final ObjectClass? objectClass;
  final String? templateId;

  /// When set, this form acts as a "Change Class" flow rather than a create/copy flow.
  final ViewObject? classChangeFrom;
  final ObjectClass? classChangeTo;
  final List<Map<String, dynamic>>? classChangeFromProps;
  final List<Map<String, dynamic>>? classChangeCarryOverProps;

  /// When set, pre-populates the file attachment section with a scanned PDF
  /// so the user only needs to pick a class and fill metadata.
  final File? scannedFile;

  /// The object to which the new object will be linked, if applicable.
  final ViewObject? linkTarget;

  /// True when pushed from the "+" button next to a lookup field on
  /// another form, to create a related object inline. Locks the
  /// object-type switcher (the type is dictated by the calling lookup) and,
  /// on success, pops a [QuickCreateResult] instead of popping empty.
  final bool isQuickCreate;

  /// When set, the form pre-fills from this object's current property values
  /// ("Make a Copy" flow). Title is auto-suffixed with "Copy of …" unless the
  /// user edits it. Files are not copied — only properties.
  final ViewObject? copyFrom;

  /// When set, the form pre-fills from this list of property values, which
  /// were fetched from the source object in advance. This is used to avoid
  /// redundant API calls.
  final List<Map<String, dynamic>>? copyFromPrefetchedProps;

  @override
  State<DynamicFormScreen> createState() => _DynamicFormScreenState();
}

class LinkedCreationResult {
  final int? objectId;
  final int objectTypeId;
  final int classId;

  const LinkedCreationResult({
    required this.objectId,
    required this.objectTypeId,
    required this.classId,
  });
}

class _DynamicFormScreenState extends State<DynamicFormScreen> {
  final _formKey = GlobalKey<FormState>();
  final Map<int, dynamic> _formValues = {};
  final Map<int, List<dynamic>> _selectedLookupItems = {};

  PlatformFile? _selectedFile;
  String? _selectedFileName;

  ObjectClass? _selectedClass;
  bool _isLoadingClasses = false;

  // Store available templates for the selected document class
  List<Map<String, dynamic>> _availableTemplates = [];

  // Track whether the user has attempted to submit the form, so we can show validation errors only after the first attempt.
  bool _submitAttempted = false;

  // ── FIX: local snapshot of properties for the currently selected class.
  //         This prevents the service's shared `classProperties` list (which
  //         holds whatever was fetched last) from leaking into this form when
  //         the user switches class quickly or two fetches race each other.
  List<ClassProperty> _localProperties = [];

  // ── NEW: Holds the source props carried over from a previous class
  List<Map<String, dynamic>> _carryOverProps = [];

  // ── Carry-over card display state ──
  bool _carryOverExpanded = false;
  static const int _carryOverPreviewCount = 3;
  static const List<String> _monthShort = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];

  // Track which text fields have been filled
  final Map<int, bool> _fieldFilled = {};

  late VaultObjectType _currentObjectType;

  static final DateFormat _apiDateFmt = DateFormat('yyyy-MM-dd');
  static final DateFormat _uiDateFmt = DateFormat('dd MMM yyyy');
  static final DateFormat _uiTimeFmt = DateFormat('HH:mm');

  TextStyle get _labelStyle => TextStyle(
    fontSize: 13,
    fontWeight: FontWeight.w600,
    color: context.colors.textSecondary,
  );

  TextStyle get _inputStyle => TextStyle(
    fontSize: 14.5,
    fontWeight: FontWeight.w500,
    color: context.colors.textPrimary,
  );

  /// Returns true if the property is visible based on conditional rules.
  bool _isPropVisible(ClassProperty p) =>
      isConditionallyVisible(p.id, (id) => _formValues[id]);

  /// ── NEW: Incremented each time the form is rebuilt
  int _formRebuildToken = 0;

  /// True when we're in the middle of the very first prefill for a
  /// Make-a-Copy flow. The body renders a spinner instead of the form
  /// until this flips to false.
  bool _copyPrefillPending = false;

  //
  final ScrollController _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _currentObjectType = widget.objectType;
    _selectedClass = widget.objectClass ?? widget.classChangeTo;

    // ── NEW: Make a Copy or Change Class — pre-select the source's class.
    if (widget.copyFrom != null && widget.objectClass == null) {
      // Defer assignment until after fetchObjectClasses() returns.
    }

    // ── Block the form until the prefill finishes.
    _copyPrefillPending = widget.copyFrom != null;

    // Pre-populate file section when launched from the scan flow.
    if (widget.scannedFile != null) {
      _selectedFile = PlatformFile(
        name: widget.scannedFile!.path.split('/').last,
        path: widget.scannedFile!.path,
        size: widget.scannedFile!.lengthSync(),
      );
      _selectedFileName = _selectedFile!.name;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final service = context.read<MFilesService>();

      setState(() => _isLoadingClasses = true);
      await service.fetchObjectClasses(widget.objectType.id);

      // ── Make a Copy: pre-select the source's class, but only if that class
      //    actually exists under the target object type (defensive against
      //    mismatched data).
      if (_selectedClass == null && widget.copyFrom != null) {
        final match =
            service.objectClasses
                .where(
                  (c) =>
                      c.id == widget.copyFrom!.classId &&
                      c.objectTypeId == widget.objectType.id,
                )
                .firstOrNull;
        if (match != null) _selectedClass = match;
      }

      // Check if a class wasn't already passed, and if there is only one class available
      if (_selectedClass == null) {
        final all = _classesForType(service, widget.objectType.id);
        if (all.length == 1) _selectedClass = all.first;
      }

      setState(() => _isLoadingClasses = false);

      if (_selectedClass != null) {
        final targetClassId = _selectedClass!.id;
        await service.fetchClassProperties(
          widget.objectType.id,
          _selectedClass!.id,
        );
        if (mounted && _selectedClass?.id == targetClassId) {
          setState(() {
            _localProperties = List.from(service.classProperties);
            _computeCarryOverProps();
          });
          if (widget.copyFrom != null || widget.classChangeFrom != null) {
            unawaited(_applyCopyPrefill());
          }
        }
      }
    });
  }

  @override
  void dispose() {
    super.dispose();
    _scroll.dispose();
  }

  // ---------- UI helpers ----------
  Widget _card({required Widget child}) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: c.surfaceElevated,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: c.divider, width: 1),
        boxShadow: [
          BoxShadow(
            color: c.shadow,
            blurRadius: 14,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: child,
    );
  }

  Widget _sectionHeader(String title, {String? subtitle}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w800,
            color: context.colors.textPrimary,
            letterSpacing: 0.2,
          ),
        ),
        if (subtitle != null) ...[
          const SizedBox(height: 4),
          Text(
            subtitle,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w500,
              color: context.colors.textSecondary,
            ),
          ),
        ],
      ],
    );
  }

  Widget _classChangeBanner() {
  final c = context.colors;
  final fromName = widget.classChangeFrom!.classTypeName;
  final toName =
      _selectedClass?.displayName ??
      widget.classChangeTo?.displayName ??
      'New class';

  return Container(
    padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
    decoration: BoxDecoration(
      color: c.brandTint,                                   // was warningText @ 10%
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: c.brand.withOpacity(0.30)), // was warningText @ 30%
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: Icon(Icons.info_outline_rounded, size: 18, color: c.brand),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 6,
                runSpacing: 2,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(fromName,
                      style: TextStyle(
                          fontSize: 13, height: 1.35,
                          fontWeight: FontWeight.w500, color: c.brand)),
                  Icon(Icons.arrow_forward_rounded, size: 14, color: c.brand),
                  Text(toName,
                      style: TextStyle(
                          fontSize: 13, height: 1.35,
                          fontWeight: FontWeight.w500, color: c.brand)),
                ],
              ),
              const SizedBox(height: 2),
              Text(
                'Properties unique to the old class will be cleared on save.',
                style: TextStyle(
                    fontSize: 12, height: 1.4, fontWeight: FontWeight.w500,
                    color: c.brand.withOpacity(0.9)),
              ),
            ],
          ),
        ),
      ],
    ),
  );
}

  Widget _topLabel(String label, {required bool required}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: RichText(
        text: TextSpan(
          text: label,
          style: _labelStyle,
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
                  : const [],
        ),
      ),
    );
  }

  InputDecoration _decoBox({
    String? hint,
    String? helper,
    bool filled = false,
  }) {
    final c = context.colors;
    return InputDecoration(
      hintText: hint,
      helperText: helper,
      helperStyle: TextStyle(fontSize: 12, color: c.textSecondary),
      isDense: true,
      filled: true,
      fillColor: filled ? c.brandTint : c.inputFill,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide:
            filled
                ? BorderSide(color: c.brand, width: 1.5)
                : BorderSide(color: c.inputBorder),
      ),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: c.inputBorder),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: c.brand, width: 2),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: c.dangerText.withOpacity(0.5)),
      ),
      focusedErrorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: c.dangerText, width: 2),
      ),
      suffixIcon:
          filled
              ? Icon(Icons.check_circle_rounded, color: c.brand, size: 18)
              : null,
    );
  }

  Widget _requiredHint(bool show) {
    if (!show) return const SizedBox.shrink();
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        children: [
          Icon(Icons.error_outline, size: 14, color: c.dangerText),
          const SizedBox(width: 4),
          Text(
            'This field is required',
            style: TextStyle(color: c.dangerText, fontSize: 12),
          ),
        ],
      ),
    );
  }

  Widget _fieldShell({
    required String label,
    required bool required,
    required Widget field,
    bool showRequiredHint = false,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _topLabel(label, required: required),
        field,
        _requiredHint(showRequiredHint),
      ],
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
    final showMulti = (selectedTexts != null && selectedTexts.isNotEmpty);
    final isFilled = hasValue;
    final c = context.colors;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _topLabel(label, required: required),

        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 200),
                decoration: BoxDecoration(
                  color: isFilled ? c.brandTint : c.surfaceSunken,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: isFilled ? c.brand : c.border,
                    width: isFilled ? 1.5 : 1,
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
                    if (isFilled)
                      Padding(
                        padding: EdgeInsets.only(right: 12),
                        child: Icon(
                          Icons.check_circle_rounded,
                          color: c.brand,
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
              return AnimatedContainer(
                duration: const Duration(milliseconds: 150),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: c.brandTint,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: c.brand.withOpacity(0.35)),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          selectedTexts[index],
                          overflow: TextOverflow.ellipsis,
                          maxLines: 1,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: c.brand,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      GestureDetector(
                        onTap: () {
                          if (propertyId == null || selectedItems == null)
                            return;
                          setState(() {
                            final newItems = List<dynamic>.from(selectedItems)
                              ..removeAt(index);
                            _selectedLookupItems[propertyId] = newItems;
                            _formValues[propertyId] =
                                newItems.map((i) => i.id).toList();
                          });
                        },
                        child: Container(
                          width: 16,
                          height: 16,
                          decoration: BoxDecoration(
                            color: c.brand.withOpacity(0.2),
                            shape: BoxShape.circle,
                          ),
                          child: Icon(Icons.close, size: 10, color: c.brand),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            }),
          ),
        ],

        _requiredHint(_submitAttempted && required && !hasValue),
      ],
    );
  }

  /// The blue "+" button rendered next to lookup fields, matching the web
  /// app's inline quick-create affordance.
  Widget _quickCreateButton(VoidCallback onTap) {
    final c = context.colors;
    return Material(
      color: c.brand,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: const SizedBox(
          width: 48,
          height: 48,
          child: Icon(Icons.add, color: Colors.white, size: 22),
        ),
      ),
    );
  }

  /// The bottom bar with the "Create Object" button.
  Widget _buildSubmitBar() => Consumer<MFilesService>(
    builder: (context, service, _) {
      final c = context.colors;
      return Container(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
        decoration: BoxDecoration(
          color: c.surfaceElevated,
          border: Border(top: BorderSide(color: c.divider)),
          boxShadow: [
            BoxShadow(
              color: c.shadow,
              blurRadius: 12,
              offset: const Offset(0, -2),
            ),
          ],
        ),
        child: SizedBox(
          width: double.infinity,
          height: 52,
          child: ElevatedButton.icon(
            onPressed: service.isLoading ? null : _submitForm,
            icon:
                service.isLoading
                    ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2.5,
                        valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
                      ),
                    )
                    : const Icon(Icons.check_circle_rounded, size: 20),
            label: Text(
              service.isLoading
                  ? (widget.classChangeFrom != null
                      ? 'Saving...'
                      : 'Creating...')
                  : widget.classChangeFrom != null
                  ? 'Save Changes' // <-- ADDED
                  : widget.copyFrom != null
                  ? 'Make a Copy'
                  : 'Create Object',
              style: const TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.3,
              ),
            ),
            style: ElevatedButton.styleFrom(
              backgroundColor: c.brand,
              foregroundColor: Colors.white,
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              disabledBackgroundColor: c.surfaceSunken,
              disabledForegroundColor: c.textTertiary,
            ),
          ),
        ),
      );
    },
  );

  /// Picks an object class from the available options.
  Future<ObjectClass?> _pickClass(MFilesService service) {
    final typeId = _currentObjectType.id;
    final ungrouped = service.getUngroupedClassesForType(typeId);
    final grouped = service.getClassGroupsForType(typeId);
    final flat =
        service.objectClasses.where((c) => c.objectTypeId == typeId).toList();

    return showGroupedPickerSheet<ObjectClass>(
      context,
      title: 'Select Class',
      headerIcon: Icons.category_outlined,
      selected: _selectedClass,
      isSame: (a, b) => a.id == b.id,
      labelOf: (c) => c.displayName,
      groups:
          (ungrouped.isEmpty && grouped.isEmpty)
              ? [PickerGroup(items: flat)] // defensive fallback
              : [
                if (ungrouped.isNotEmpty)
                  PickerGroup(
                    title: grouped.isEmpty ? null : 'General',
                    icon: Icons.folder_open_rounded,
                    items: ungrouped,
                    initiallyOpen: true,
                  ),
                for (final g in grouped)
                  PickerGroup(title: g.classGroupName, items: g.members),
              ],
    );
  }

  /// All classes for [typeId], de-duplicated, across flat + grouped sources
  /// (same sources _pickClass uses).
  List<ObjectClass> _classesForType(MFilesService s, int typeId) {
    final seen = <int>{};
    final out = <ObjectClass>[];
    void add(ObjectClass c) {
      if (c.objectTypeId == typeId && seen.add(c.id)) out.add(c);
    }

    s.objectClasses.forEach(add);
    s.getUngroupedClassesForType(typeId).forEach(add);
    for (final g in s.getClassGroupsForType(typeId)) {
      g.members.forEach(add);
    }
    return out;
  }

  // ---------- Object type switcher ----------
  Future<void> _onObjectTypeChanged(VaultObjectType newType) async {
    setState(() {
      _currentObjectType = newType;
      _selectedClass = null;
      _localProperties = [];
      _formValues.clear();
      _selectedLookupItems.clear();
      _fieldFilled.clear();
      _selectedFile = null;
      _selectedFileName = null;
      _isLoadingClasses = true;
      _availableTemplates = []; // Clear templates when switching types
    });

    // ── NEW: reset the "Make a Copy" prefill flag when switching types.
    _copyPrefillApplied = false;

    final service = context.read<MFilesService>();
    final typeId = newType.id;
    await service.fetchObjectClasses(typeId);
    if (!mounted || _currentObjectType.id != typeId) return;

    final all = _classesForType(service, typeId);
    if (all.length == 1) {
      final only = all.first;
      setState(() => _selectedClass = only);
      await service.fetchClassProperties(typeId, only.id);
      if (!mounted || _selectedClass?.id != only.id) return;
      setState(() {
        _localProperties = List.from(service.classProperties);
        _computeCarryOverProps();
      });
      if (widget.copyFrom != null || widget.classChangeFrom != null) {
        unawaited(_applyCopyPrefill());
      }
    }

    if (mounted) setState(() => _isLoadingClasses = false);
  }

  // ---------- Actions ----------

  /// Called when the user picks a class from the dropdown.
  ///
  /// Key fix: we capture [targetClassId] before the async gap so we can
  /// check on return whether the user has already switched to a different
  /// class while the fetch was in flight.  If they have, we discard the
  /// stale result instead of overwriting _localProperties with the wrong data.
  Future<void> _onClassSelected(ObjectClass? objectClass) async {
    if (objectClass == null) return;

    // Capture the class we are fetching for.
    final targetClassId = objectClass.id;

    setState(() {
      _selectedClass = objectClass;
      _formValues.clear();
      _selectedLookupItems.clear();
      _fieldFilled.clear();
      _availableTemplates = []; // Clear old templates when switching classes
      if (widget.scannedFile == null && widget.copyFrom == null) {
        _selectedFile = null;
        _selectedFileName = null;
      }
      // ── FIX: clear immediately so the UI never shows stale properties
      //         from the previously selected class while the fetch runs.
      _localProperties = [];
    });

    final service = context.read<MFilesService>();
    await service.fetchClassProperties(_currentObjectType.id, objectClass.id);

    // ── FIX: only update _localProperties if the user is still on the same
    //         class. If they tapped another class while we were waiting, the
    //         second _onClassSelected call will update things instead.
    if (!mounted) return;
    if (_selectedClass?.id != targetClassId) return;

    setState(() {
      _localProperties = List.from(service.classProperties);
      _computeCarryOverProps();
    });

    // Load templates for documents
    if (_currentObjectType.isDocument) {
      unawaited(_loadTemplates());
    }

    // ── NEW: prefill once we know the target class's property set.
    if (widget.copyFrom != null || widget.classChangeFrom != null) {
      unawaited(_applyCopyPrefill());
    }
  }

  /// Returns a specific icon based on the file extension
  IconData _getFileIcon(String? fileName) {
    if (fileName == null || fileName.isEmpty)
      return Icons.insert_drive_file_rounded;

    final ext = fileName.split('.').last.toLowerCase();
    switch (ext) {
      case 'pdf':
        return Icons.picture_as_pdf_rounded;
      case 'doc':
      case 'docx':
        return Icons.description_rounded;
      case 'xls':
      case 'xlsx':
      case 'csv':
        return Icons.table_chart_rounded;
      case 'png':
      case 'jpg':
      case 'jpeg':
      case 'gif':
      case 'webp':
        return Icons.image_rounded;
      case 'zip':
      case 'rar':
      case '7z':
        return Icons.folder_zip_rounded;
      case 'txt':
        return Icons.text_snippet_rounded;
      default:
        return Icons.insert_drive_file_rounded;
    }
  }

  Future<void> _pickFile() async {
    final result = await FilePicker.pickFiles(type: FileType.any);

    if (result != null && result.files.isNotEmpty) {
      final file = result.files.first;

      setState(() {
        _selectedFile = file;
        _selectedFileName = file.name;
      });
    }
  }

  DateTime _safeParseDateOnly(String yyyyMmDd) =>
      DateTime.parse('${yyyyMmDd}T00:00:00');

  Future<void> _pickDate(ClassProperty property) async {
    final existing = _formValues[property.id];
    final initialDate =
        (existing is String && existing.isNotEmpty)
            ? _safeParseDateOnly(existing)
            : DateTime.now();

    final date = await showDatePicker(
      context: context,
      initialDate: initialDate,
      firstDate: DateTime(1800),
      lastDate: DateTime(2200),
      builder:
          (context, child) => Theme(
            data: Theme.of(context).copyWith(
              colorScheme: ColorScheme.fromSeed(
                seedColor: context.colors.brand,
                brightness: Theme.of(context).brightness,
              ),
            ),
            child: child!,
          ),
    );

    if (date != null) {
      setState(() => _formValues[property.id] = _apiDateFmt.format(date));
    }
  }

  Future<void> _pickTime(ClassProperty property) async {
    final existing = _formValues[property.id];
    final initialTime =
        (existing is String && existing.isNotEmpty)
            ? TimeOfDay.fromDateTime(
              DateTime.tryParse(existing) ?? DateTime.now(),
            )
            : TimeOfDay.now();

    final time = await showTimePicker(
      context: context,
      initialTime: initialTime,
      builder:
          (context, child) => Theme(
            data: Theme.of(context).copyWith(
              colorScheme: ColorScheme.fromSeed(
                seedColor: context.colors.brand,
                brightness: Theme.of(context).brightness,
              ),
            ),
            child: child!,
          ),
    );

    if (time != null) {
      final now = DateTime.now();
      final combined = DateTime(
        now.year,
        now.month,
        now.day,
        time.hour,
        time.minute,
      );
      setState(() => _formValues[property.id] = combined.toIso8601String());
    }
  }

  String _formatDateForUi(String yyyyMmDd) {
    try {
      return _uiDateFmt.format(_safeParseDateOnly(yyyyMmDd));
    } catch (_) {
      return 'Invalid date';
    }
  }

  String _formatTimeForUi(String isoString) {
    try {
      final dt = DateTime.parse(isoString);
      return _uiTimeFmt.format(dt);
    } catch (_) {
      return 'Invalid time';
    }
  }

  // ---------- Searchable dropdown dialog ----------
  Future<T?> _showSearchableDropdown<T>({
    required String title,
    required List<T> items,
    required String Function(T) labelOf,
    T? selected,
  }) async {
    final controller = TextEditingController();
    final focusNode = FocusNode();
    List<T> filtered = List.from(items);

    final result = await showDialog<T>(
      context: context,
      builder: (ctx) {
        final c = context.colors;
        return StatefulBuilder(
          builder: (ctx, setInner) {
            return Dialog(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
              insetPadding: const EdgeInsets.symmetric(
                horizontal: 20,
                vertical: 40,
              ),
              backgroundColor: c.surfaceElevated,
              surfaceTintColor: Colors.transparent,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.of(context).size.height * 0.75,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // Header
                    Container(
                      padding: const EdgeInsets.fromLTRB(20, 20, 12, 16),
                      decoration: const BoxDecoration(
                        color: AppColors.primary,
                        borderRadius: BorderRadius.vertical(
                          top: Radius.circular(20),
                        ),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              title,
                              style: const TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                                color: Colors.white,
                              ),
                            ),
                          ),
                          IconButton(
                            icon: const Icon(
                              Icons.close,
                              color: Colors.white,
                              size: 20,
                            ),
                            onPressed: () => Navigator.pop(ctx),
                          ),
                        ],
                      ),
                    ),
                    // Search field
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                      child: TextField(
                        controller: controller,
                        focusNode: focusNode,
                        style: TextStyle(color: c.textPrimary),
                        cursorColor: c.brand,
                        decoration: InputDecoration(
                          hintText: 'Search...',
                          hintStyle: TextStyle(
                            color: c.textTertiary,
                            fontSize: 14,
                          ),
                          prefixIcon: Icon(
                            Icons.search,
                            color: c.textTertiary,
                            size: 20,
                          ),
                          filled: true,
                          fillColor: c.surfaceSunken,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(color: c.border),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(color: c.border),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(color: c.brand, width: 2),
                          ),
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 12,
                          ),
                          isDense: true,
                          suffixIcon:
                              controller.text.isNotEmpty
                                  ? IconButton(
                                    icon: Icon(
                                      Icons.close,
                                      size: 16,
                                      color: c.textTertiary,
                                    ),
                                    onPressed: () {
                                      controller.clear();
                                      setInner(
                                        () => filtered = List.from(items),
                                      );
                                    },
                                  )
                                  : null,
                        ),
                        onChanged: (q) {
                          setInner(() {
                            filtered =
                                items
                                    .where(
                                      (i) => labelOf(
                                        i,
                                      ).toLowerCase().contains(q.toLowerCase()),
                                    )
                                    .toList();
                          });
                        },
                      ),
                    ),
                    // Count
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 4,
                      ),
                      child: Row(
                        children: [
                          Text(
                            '${filtered.length} result${filtered.length == 1 ? '' : 's'}',
                            style: TextStyle(
                              fontSize: 12,
                              color: c.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    // List
                    Flexible(
                      child:
                          filtered.isEmpty
                              ? Padding(
                                padding: const EdgeInsets.all(24),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      Icons.search_off,
                                      size: 36,
                                      color: c.textTertiary,
                                    ),
                                    const SizedBox(height: 8),
                                    Text(
                                      'No matches found',
                                      style: TextStyle(
                                        color: c.textTertiary,
                                        fontSize: 13,
                                      ),
                                    ),
                                  ],
                                ),
                              )
                              : ListView.separated(
                                shrinkWrap: true,
                                padding: const EdgeInsets.symmetric(
                                  vertical: 8,
                                ),
                                itemCount: filtered.length,
                                separatorBuilder:
                                    (_, __) =>
                                        Divider(height: 1, color: c.divider),
                                itemBuilder: (_, index) {
                                  final item = filtered[index];
                                  final label = labelOf(item);
                                  final isSelected =
                                      selected != null &&
                                      labelOf(selected) == label;
                                  return Material(
                                    color:
                                        isSelected
                                            ? c.brandTint
                                            : Colors.transparent,
                                    child: InkWell(
                                      onTap: () => Navigator.pop(ctx, item),
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 20,
                                          vertical: 14,
                                        ),
                                        child: Row(
                                          children: [
                                            Expanded(
                                              child: Text(
                                                label,
                                                style: TextStyle(
                                                  fontSize: 14,
                                                  fontWeight:
                                                      isSelected
                                                          ? FontWeight.w600
                                                          : FontWeight.w500,
                                                  color:
                                                      isSelected
                                                          ? c.brand
                                                          : c.textPrimary,
                                                ),
                                              ),
                                            ),
                                            if (isSelected)
                                              Icon(
                                                Icons.check_rounded,
                                                size: 18,
                                                color: c.brand,
                                              ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  );
                                },
                              ),
                    ),
                    const SizedBox(height: 8),
                  ],
                ),
              ),
            );
          },
        );
      },
    );

    return result;
  }

  // ---------- Field builders ----------
  Widget _dateField(ClassProperty p) {
    final c = context.colors;
    final v = _formValues[p.id];
    final has = v is String && v.isNotEmpty;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _topLabel(p.title, required: p.isRequired),
        InkWell(
          onTap: () => _pickDate(p),
          borderRadius: BorderRadius.circular(12),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
            decoration: BoxDecoration(
              color: has ? c.brandTint : c.surfaceSunken,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: has ? c.brand : c.border,
                width: has ? 1.5 : 1,
              ),
            ),
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(6),
                  decoration: BoxDecoration(
                    color: has ? c.brand.withOpacity(0.1) : c.surfaceElevated,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Icon(
                    Icons.calendar_today_rounded,
                    size: 18,
                    color: has ? c.brand : c.textTertiary,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    has ? _formatDateForUi(v) : 'Tap to select date',
                    style: _inputStyle.copyWith(
                      color: has ? c.textPrimary : c.textTertiary,
                      fontWeight: has ? FontWeight.w500 : FontWeight.w400,
                    ),
                  ),
                ),
                if (has)
                  Icon(Icons.check_circle_rounded, color: c.brand, size: 18)
                else
                  Icon(
                    Icons.keyboard_arrow_down,
                    color: c.textTertiary,
                    size: 20,
                  ),
              ],
            ),
          ),
        ),
        _requiredHint(_submitAttempted && p.isRequired && !has),
      ],
    );
  }

  Widget _timeField(ClassProperty p) {
    final c = context.colors;
    final v = _formValues[p.id];
    final has = v is String && v.isNotEmpty;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _topLabel(p.title, required: p.isRequired),
        InkWell(
          onTap: () => _pickTime(p),
          borderRadius: BorderRadius.circular(10),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
            decoration: BoxDecoration(
              color: has ? c.brandTint : c.surfaceSunken,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: has ? c.brand : c.border,
                width: has ? 1.5 : 1,
              ),
            ),
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(6),
                  decoration: BoxDecoration(
                    color: has ? c.brand.withOpacity(0.1) : c.surfaceElevated,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Icon(
                    Icons.access_time_rounded,
                    size: 18,
                    color: has ? c.brand : c.textTertiary,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    has ? _formatTimeForUi(v) : 'Tap to select time',
                    style: _inputStyle.copyWith(
                      color: has ? c.textPrimary : c.textTertiary,
                      fontWeight: has ? FontWeight.w500 : FontWeight.w400,
                    ),
                  ),
                ),
                if (has)
                  Icon(Icons.check_circle_rounded, color: c.brand, size: 18)
                else
                  Icon(
                    Icons.keyboard_arrow_down,
                    color: c.textTertiary,
                    size: 20,
                  ),
              ],
            ),
          ),
        ),
        _requiredHint(_submitAttempted && p.isRequired && !has),
      ],
    );
  }

  Widget _buildField(ClassProperty property) {
    if (property.isAutomatic) {
      return _automaticFieldTile(property);
    }
    switch (property.propertyType) {
      case 'MFDatatypeLookup':
        final hasValue = _formValues[property.id] != null;
        final selectedId =
            _formValues[property.id] is int
                ? _formValues[property.id] as int
                : null;

        return _lookupShell(
          label: property.title,
          required: property.isRequired,
          hasValue: hasValue,
          isSingleSelect: true,
          onCreateNew: _resolveLookupCreateCallback(property),
          field: LookupField(
            key: ValueKey('lookup_${property.id}_${selectedId ?? "none"}'),
            title: property.title,
            propertyId: property.id,
            isMultiSelect: false,
            preSelectedIds: selectedId == null ? const [] : [selectedId],
            injectedItems:
                (_selectedLookupItems[property.id])?.cast<LookupItem>(),
            onSelected: (items) {
              setState(() {
                if (items.isNotEmpty) {
                  _formValues[property.id] = items.first.id;
                  _selectedLookupItems[property.id] = items;
                } else {
                  _formValues[property.id] = null;
                  _selectedLookupItems.remove(property.id);
                }
              });
              if (items.isNotEmpty) {
                _triggerAutoSuggest(
                  selectedObjectId: items.first.id,
                  selectedObjectTypeId: property.typeId,
                  displayLabel: items.first.displayValue,
                );
              }
            },
          ),
        );

      case 'MFDatatypeMultiSelectLookup':
        {
          final selectedItems = _selectedLookupItems[property.id] ?? [];
          final selectedIds =
              (_formValues[property.id] is List)
                  ? (_formValues[property.id] as List).cast<int>()
                  : <int>[];

          final selectedTexts =
              selectedItems.map((e) => e.displayValue.toString()).toList();

          return _lookupShell(
            label: property.title,
            required: property.isRequired,
            hasValue: selectedIds.isNotEmpty,
            selectedTexts: selectedTexts,
            selectedItems: selectedItems,
            propertyId: property.id,
            onCreateNew: _resolveLookupCreateCallback(property),
            field: LookupField(
              key: ValueKey('lookup_${property.id}_${selectedIds.join(",")}'),
              title: property.title,
              propertyId: property.id,
              isMultiSelect: true,
              preSelectedIds:
                  (_formValues[property.id] is List)
                      ? (_formValues[property.id] as List).cast<int>()
                      : const [],
              injectedItems: selectedItems.cast<LookupItem>(),
              onSelected: (items) {
                setState(() {
                  _formValues[property.id] = items.map((i) => i.id).toList();
                  _selectedLookupItems[property.id] = items;
                });
                if (items.isNotEmpty) {
                  _triggerAutoSuggest(
                    selectedObjectId: items.first.id,
                    selectedObjectTypeId: property.typeId,
                    displayLabel: items.first.displayValue,
                  );
                }
              },
            ),
          );
        }

      case 'MFDatatypeText':
        final initial = _formValues[property.id]?.toString() ?? '';
        final isFilled = _fieldFilled[property.id] == true;
        return _fieldShell(
          label: property.title,
          required: property.isRequired,
          field: TextFormField(
            key: ValueKey('text_${property.id}_$_formRebuildToken'),
            initialValue: initial,
            decoration: _decoBox(
              hint: 'Enter ${property.title.toLowerCase()}',
              filled: isFilled,
            ),
            style: _inputStyle,
            cursorColor: context.colors.brand,
            validator: (value) {
              if (property.isRequired &&
                  (value == null || value.trim().isEmpty)) {
                return 'This field is required';
              }
              return null;
            },
            onChanged: (value) {
              setState(() {
                _formValues[property.id] = value;
                _fieldFilled[property.id] = value.trim().isNotEmpty;
              });
            },
          ),
        );

      case 'MFDatatypeMultiLineText':
        final initial = _formValues[property.id]?.toString() ?? '';
        final isFilled = _fieldFilled[property.id] == true;
        return _fieldShell(
          label: property.title,
          required: property.isRequired,
          field: TextFormField(
            key: ValueKey('text_${property.id}_$_formRebuildToken'),
            initialValue: initial,
            decoration: _decoBox(
              hint: 'Enter ${property.title.toLowerCase()}',
              filled: isFilled,
            ),
            style: _inputStyle,
            cursorColor: context.colors.brand,
            validator: (value) {
              if (property.isRequired &&
                  (value == null || value.trim().isEmpty)) {
                return 'This field is required';
              }
              return null;
            },
            onChanged: (value) {
              setState(() {
                _formValues[property.id] = value;
                _fieldFilled[property.id] = value.trim().isNotEmpty;
              });
            },
          ),
        );

      case 'MFDatatypeInteger':
        final initial = _formValues[property.id]?.toString() ?? '';
        final isFilled = _fieldFilled[property.id] == true;
        return _fieldShell(
          label: property.title,
          required: property.isRequired,
          field: TextFormField(
            key: ValueKey('text_${property.id}_$_formRebuildToken'),
            initialValue: initial,
            decoration: _decoBox(
              hint: 'Enter ${property.title.toLowerCase()}',
              filled: isFilled,
            ),
            style: _inputStyle,
            cursorColor: context.colors.brand,
            validator: (value) {
              if (property.isRequired &&
                  (value == null || value.trim().isEmpty)) {
                return 'This field is required';
              }
              return null;
            },
            onChanged: (value) {
              setState(() {
                _formValues[property.id] = value;
                _fieldFilled[property.id] = value.trim().isNotEmpty;
              });
            },
          ),
        );

      case 'MFDatatypeDate':
        return _dateField(property);

      case 'MFDatatypeTime':
        return _timeField(property);

      case 'MFDatatypeBoolean':
        {
          final current = _formValues[property.id];
          final bool? currentBool = current is bool ? current : null;
          final isFilled = currentBool != null;
          final c = context.colors;

          return _fieldShell(
            label: property.title,
            required: property.isRequired,
            field: GestureDetector(
              onTap: () async {
                final result = await _showSearchableDropdown<bool>(
                  title: property.title,
                  items: const [true, false],
                  labelOf: (v) => v ? 'Yes' : 'No',
                  selected: currentBool,
                );
                if (result != null) {
                  setState(() => _formValues[property.id] = result);
                }
              },
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 200),
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 14,
                ),
                decoration: BoxDecoration(
                  color: isFilled ? c.brandTint : c.surfaceSunken,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: isFilled ? c.brand : c.border,
                    width: isFilled ? 1.5 : 1,
                  ),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        currentBool == null
                            ? 'Select ${property.title.toLowerCase()}'
                            : (currentBool ? 'Yes' : 'No'),
                        style: _inputStyle.copyWith(
                          color:
                              currentBool == null
                                  ? c.textTertiary
                                  : c.textPrimary,
                          fontWeight:
                              currentBool == null
                                  ? FontWeight.w400
                                  : FontWeight.w500,
                        ),
                      ),
                    ),
                    if (isFilled)
                      Icon(Icons.check_circle_rounded, color: c.brand, size: 18)
                    else
                      Icon(
                        Icons.keyboard_arrow_down,
                        color: c.textTertiary,
                        size: 20,
                      ),
                  ],
                ),
              ),
            ),
          );
        }

      default:
        final initial = _formValues[property.id]?.toString() ?? '';
        final isFilled = _fieldFilled[property.id] == true;
        return _fieldShell(
          label: property.title,
          required: property.isRequired,
          field: TextFormField(
            key: ValueKey('text_${property.id}_$_formRebuildToken'),
            initialValue: initial,
            decoration: _decoBox(
              hint: 'Enter ${property.title.toLowerCase()}',
              filled: isFilled,
            ),
            style: _inputStyle,
            validator: (value) {
              if (property.isRequired &&
                  (value == null || value.trim().isEmpty)) {
                return 'This field is required';
              }
              return null;
            },
            onChanged: (value) {
              setState(() {
                _formValues[property.id] = value;
                _fieldFilled[property.id] = value.trim().isNotEmpty;
              });
            },
          ),
        );
    }
  }

  // ---------- Automatic field tile ----------
  Widget _automaticFieldTile(ClassProperty property) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          // Label — matches _topLabel styling but inline, with colon like web
          RichText(
            text: TextSpan(
              style: _labelStyle,
              children: [
                TextSpan(text: property.title),
                if (property.isRequired)
                  TextSpan(
                    text: ' *',
                    style: TextStyle(
                      color: c.dangerText,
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
                color: c.textTertiary,
              ),
            ),
          ),
        ],
      ),
    );
  }

    // ---------- Carry-over section ----------

  String _carryLabel(Map<String, dynamic> m) =>
      (m['propName'] ??
              m['propertyName'] ??
              m['name'] ??
              m['title'] ??
              'Property')
          .toString()
          .trim();

  String _carryValue(Map<String, dynamic> m) =>
      (m['displayValue'] ?? m['title'] ?? m['name'] ?? m['value'] ?? '')
          .toString()
          .trim();

  /// Display-only view of [_carryOverProps]. Does NOT affect what is saved.
  ///  • drops empty values
  ///  • drops rows that duplicate the Name field
  ///  • merges DD / MM / YYYY into a single "Date" row
  List<_CarryRow> _carryOverDisplayRows() {
    final nameValue = (_formValues[0] ?? '').toString().trim().toLowerCase();

    final rows = <_CarryRow>[];
    final dateParts = <String, String>{};
    int? dateInsertAt;

    for (final m in _carryOverProps) {
      final label = _carryLabel(m);
      final value = _carryValue(m);
      if (value.isEmpty) continue;
      if (nameValue.isNotEmpty && value.toLowerCase() == nameValue) continue;

      final key = label.toUpperCase();
      if (key == 'DD' || key == 'MM' || key == 'YYYY') {
        dateParts[key] = value;
        dateInsertAt ??= rows.length;
        continue;
      }
      rows.add((label: label, value: value));
    }

    if (dateParts.length == 3) {
      final monthRaw = dateParts['MM']!;
      final monthIdx = int.tryParse(monthRaw);
      final month =
          (monthIdx != null && monthIdx >= 1 && monthIdx <= 12)
              ? _monthShort[monthIdx - 1]
              : monthRaw;
      rows.insert(dateInsertAt!, (
        label: 'Date',
        value: '${dateParts['DD']} $month ${dateParts['YYYY']}',
      ));
    } else {
      // Incomplete trio — show whatever we have as normal rows.
      for (final e in dateParts.entries) {
        rows.add((label: e.key, value: e.value));
      }
    }
    return rows;
  }

  Widget _carryOverSection() {
    final c = context.colors;
    final rows = _carryOverDisplayRows();
    if (rows.isEmpty) return const SizedBox.shrink();

    final hasMore = rows.length > _carryOverPreviewCount;
    final shown =
        _carryOverExpanded ? rows : rows.take(_carryOverPreviewCount).toList();
    final fromClass = widget.classChangeFrom?.classTypeName ?? 'previous class';

    return Container(
      decoration: BoxDecoration(
        color: c.surfaceElevated,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // ── Header ──
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
            child: Row(
              children: [
                Container(
                  width: 28,
                  height: 28,
                  decoration: BoxDecoration(
                    color: c.brandTint,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(
                    Icons.move_down_rounded,
                    size: 16,
                    color: c.brand,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Carried over',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: c.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 1),
                      Text(
                        'From $fromClass',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: c.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 9, vertical: 2),
                  decoration: BoxDecoration(
                    color: c.brandTint,
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text(
                    '${rows.length}',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: c.brand,
                    ),
                  ),
                ),
              ],
            ),
          ),

          // ── Rows ──
          AnimatedSize(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeInOut,
            alignment: Alignment.topCenter,
            child: Column(
              children: [
                for (final r in shown) ...[
                  Divider(height: 1, thickness: 1, color: c.divider),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 11, 14, 11),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          width: double.infinity,
                          child: Text(
                            r.label,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: c.textSecondary,
                              letterSpacing: 0.2,
                            ),
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          r.value,
                          style: TextStyle(
                            fontSize: 14,
                            height: 1.4,
                            fontWeight: FontWeight.w500,
                            color: c.textPrimary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),

          // ── Show more / less ──
          if (hasMore) ...[
            Divider(height: 1, thickness: 1, color: c.divider),
            InkWell(
              onTap:
                  () => setState(
                    () => _carryOverExpanded = !_carryOverExpanded,
                  ),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 11),
                child: Center(
                  child: Text(
                    _carryOverExpanded
                        ? 'Show less'
                        : 'Show ${rows.length - _carryOverPreviewCount} more',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: c.brand,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }


  void _showSnackBar(String message, {bool isError = false}) {
    if (!mounted) return;
    if (isError) {
      SnackbarHelper.showError(context, message);
    } else {
      SnackbarHelper.showSuccess(context, message);
    }
  }

  // ── QUICK CREATE (inline "+" button on lookup fields) ──────────────────────

  /// Decides which inline "+" action (if any) applies to [property]:
  /// - null: user lacks permission to add (allowAdding == false)
  /// - full quick-create screen: the lookup targets an M-Files object type
  /// - lightweight add-value dialog: the lookup targets a plain value list
  VoidCallback? _resolveLookupCreateCallback(ClassProperty property) {
    if (!property.allowAdding) return null;
    if (property.objectTypeVL) {
      return () => _handleQuickCreate(property);
    }
    return () => _handleAddValueListItem(property);
  }

  /// Pushes a [DynamicFormScreen] scoped to [property]'s target object type
  /// so the user can create a related object without leaving this form.
  /// On success, selects the new object exactly as if chosen from the
  /// lookup's own search dialog.
  Future<void> _handleQuickCreate(ClassProperty property) async {
    final service = context.read<MFilesService>();

    if (property.typeId <= 0) {
      _showSnackBar(
        'Cannot create a new ${property.title}: target type unknown',
        isError: true,
      );
      return;
    }

    final targetType = service.objectTypes.firstWhere(
      (t) => t.id == property.typeId,
      orElse:
          () => VaultObjectType(
            id: property.typeId,
            displayName: property.title,
            isDocument: false,
            name: property.title,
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
      _showSnackBar(
        '${property.title} created — please select it from the search list',
      );
      return;
    }

    final newItem = LookupItem(
      id: result.objectId!,
      displayValue: result.displayValue,
    );

    setState(() {
      if (property.propertyType == 'MFDatatypeMultiSelectLookup') {
        final existing = List<LookupItem>.from(
          (_selectedLookupItems[property.id] ?? const []).cast<LookupItem>(),
        );
        if (!existing.any((i) => i.id == newItem.id)) {
          existing.add(newItem);
        }
        _selectedLookupItems[property.id] = existing;
        _formValues[property.id] = existing.map((i) => i.id).toList();
      } else {
        _selectedLookupItems[property.id] = [newItem];
        _formValues[property.id] = newItem.id;
      }
    });

    _showSnackBar('${property.title} created and selected');

    _triggerAutoSuggest(
      selectedObjectId: newItem.id,
      selectedObjectTypeId: property.typeId,
      displayLabel: newItem.displayValue,
    );
  }

  /// Opens a lightweight "add a value" dialog for lookups that point at a
  /// plain value list (not an M-Files object type) — just a name, no class
  /// or metadata, posted straight to AddValuelistItem.
  Future<void> _handleAddValueListItem(ClassProperty property) async {
    if (property.typeId <= 0) {
      _showSnackBar(
        'Cannot add a new ${property.title}: value list unknown',
        isError: true,
      );
      return;
    }

    final controller = TextEditingController();

    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        final c = context.colors;
        return Dialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 24,
            vertical: 40,
          ),
          backgroundColor: c.surfaceElevated,
          surfaceTintColor: Colors.transparent,
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Add new ${property.title}',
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
                    hintText: 'Enter ${property.title.toLowerCase()}',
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
                  onSubmitted: (v) => Navigator.pop(dialogContext, v.trim()),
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
                      onPressed:
                          () => Navigator.pop(
                            dialogContext,
                            controller.text.trim(),
                          ),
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
      valueListId: property.typeId,
      name: name,
    );

    if (!mounted) return;

    if (newItem == null) {
      _showSnackBar(
        'Failed to add value: ${service.error ?? "unknown error"}',
        isError: true,
      );
      return;
    }

    setState(() {
      if (property.propertyType == 'MFDatatypeMultiSelectLookup') {
        final existing = List<LookupItem>.from(
          (_selectedLookupItems[property.id] ?? const []).cast<LookupItem>(),
        );
        if (!existing.any((i) => i.id == newItem.id)) {
          existing.add(newItem);
        }
        _selectedLookupItems[property.id] = existing;
        _formValues[property.id] = existing.map((i) => i.id).toList();
      } else {
        _selectedLookupItems[property.id] = [newItem];
        _formValues[property.id] = newItem.id;
      }
    });

    _showSnackBar('${property.title} value added and selected');
  }

  // ── AUTO-SUGGEST ──────────────────────────────────────────────────────────

  Future<void> _triggerAutoSuggest({
    required int selectedObjectId,
    required int selectedObjectTypeId,
    required String displayLabel,
  }) async {
    debugPrint(
      '🔍 AutoSuggest: objectId=$selectedObjectId typeId=$selectedObjectTypeId',
    );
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

    // ── FIX: use _localProperties (the snapshot for the current class)
    //         instead of service.classProperties, which may have been
    //         overwritten by a different class fetch by this point.
    final formPropIds =
        _localProperties
            .where((p) => !p.isHidden && !p.isAutomatic)
            .map((p) => p.id)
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
          _formValues[f.propertyId] = ids;
          // Split display names by ', ' to pair with each id
          final names = f.displayValue.split(', ');
          _selectedLookupItems[f.propertyId] = List.generate(
            ids.length,
            (i) => LookupItem(
              id: ids[i],
              displayValue: i < names.length ? names[i] : ids[i].toString(),
            ),
          );
        } else if (type.contains('lookup')) {
          final id = f.rawValue as int;
          _formValues[f.propertyId] = id;
          _selectedLookupItems[f.propertyId] = [
            LookupItem(id: id, displayValue: f.displayValue),
          ];
        } else if (type.contains('text') ||
            type.contains('integer') ||
            type.contains('float')) {
          _formValues[f.propertyId] = f.rawValue.toString();
          _fieldFilled[f.propertyId] = true;
        } else if (type.contains('date')) {
          _formValues[f.propertyId] = f.rawValue;
        } else if (type.contains('boolean')) {
          _formValues[f.propertyId] = f.rawValue;
        } else {
          _formValues[f.propertyId] = f.rawValue;
        }
      }
      _formRebuildToken++;
    });
  }

  // ── MAKE A COPY — PREFILL ────────────────────────────────────────────────

  /// Loads the source object's current property values and translates them
  /// into this form's internal state so every field renders pre-filled.
  /// Runs once, after `_localProperties` is populated for the target class.
  bool _copyPrefillApplied = false;

  Future<void> _applyCopyPrefill() async {
    if (_copyPrefillApplied) return;
    final src = widget.copyFrom ?? widget.classChangeFrom;
    if (src == null) return;
    _copyPrefillApplied = true;

    try {
      final service = context.read<MFilesService>();

      List<Map<String, dynamic>> raw;
      if (widget.copyFromPrefetchedProps != null) {
        raw = widget.copyFromPrefetchedProps!;
      } else if (widget.classChangeFromProps != null) {
        raw = widget.classChangeFromProps!;
      } else {
        final objectIdInt = int.tryParse(src.displayId) ?? src.id;
        try {
          raw = await service.fetchObjectViewProps(
            objectId: objectIdInt,
            objectTypeId: src.objectTypeId,
          );
        } catch (e) {
          debugPrint('⚠️ Make-a-copy: could not fetch source props: $e');
          return; // ← finally still runs
        }
      }
      if (!mounted) return;

      // Build propId → { value, displayValue, itemId? } — because the backend
      // may return either raw ids (as `value`) or display strings (as
      // `displayValue`) depending on the property type, we keep both.
      final Map<int, Map<String, dynamic>> srcProps = {};
      for (final m in raw) {
        final id =
            (m['id'] as num?)?.toInt() ??
            (m['propId'] as num?)?.toInt() ??
            (m['propertyId'] as num?)?.toInt();
        if (id == null) continue;
        debugPrint('📋 copy src prop $id: $m');

        // Try to recover the raw lookup item id from several plausible keys —
        // GetObjectViewProps returns it inconsistently across properties.
        dynamic lookupId =
            m['valueId'] ??
            m['lookupId'] ??
            m['itemId'] ??
            m['valueID'] ??
            m['ValueId'];

        if (lookupId == null && m['value'] is Map) {
          final map = m['value'] as Map;
          lookupId = map['id'] ?? map['itemId'];
        }

        if (lookupId == null && m['value'] is List) {
          final list = m['value'] as List;
          if (list.isNotEmpty && list.first is Map) {
            // Pull ids out of each {id, title} entry, tolerating strings, doubles,
            // and missing keys. Deliberately NOT using .whereType<num>() here,
            // because the backend sometimes sends ids as strings.
            final ids = <int>[];
            for (final raw in list) {
              if (raw is! Map) continue;
              final candidate = raw['id'] ?? raw['itemId'] ?? raw['value'];
              final parsed = _coerceInt(candidate);
              if (parsed != null) ids.add(parsed);
            }
            if (ids.isNotEmpty) lookupId = ids;
          }
        }

        srcProps[id] = {
          'value': m.containsKey('value') ? m['value'] : null,
          'displayValue':
              (m['displayValue'] ?? m['title'] ?? m['name'] ?? '').toString(),
          'lookupId': lookupId,
        };
      }

      if (!mounted) return;

      setState(() {
        for (final prop in _localProperties) {
          if (prop.id == 100) continue; // Class — skip, user picks
          if (prop.isAutomatic) continue; // Automatic — server fills

          final entry = srcProps[prop.id];
          if (entry == null) continue;

          _prefillOneProperty(prop, entry);
        }

        // Fresh Title: "Copy of <original>"
        final titleProp = _localProperties.where((p) => p.id == 0).firstOrNull;
        if (titleProp != null && !titleProp.isAutomatic) {
          final originalTitle =
              (srcProps[0]?['value'] ??
                      srcProps[0]?['displayValue'] ??
                      src.title)
                  .toString()
                  .trim();

          if (widget.copyFrom != null) {
            final newTitle =
                originalTitle.isEmpty ? 'Copy' : 'Copy of $originalTitle';
            _formValues[0] = newTitle;
          } else {
            // Class change — keep the original title
            _formValues[0] = originalTitle;
          }
          _fieldFilled[0] = true;
        }
        _formRebuildToken++;
      });

      debugPrint('🧾 srcProps keys: ${srcProps.keys.toList()}');
      debugPrint('🧾 srcProps[1319] = ${srcProps[1319]}');

      if (kDebugMode) {
        debugPrint(
          '🧾 COPY prefill applied. _formValues=${_formValues.length} entries:',
        );
        for (final prop in _localProperties) {
          if (prop.id == 100) continue;
          final inForm = _formValues[prop.id];
          final lookups = _selectedLookupItems[prop.id];
          debugPrint(
            '   prop ${prop.id} (${prop.title}) '
            '[${prop.propertyType}] '
            '=> formValue: ${inForm ?? "‹none›"} '
            '| lookupItems: ${lookups?.length ?? 0}'
            '${lookups != null && lookups.isNotEmpty ? " → ${lookups.first.displayValue}" : ""}',
          );
        }
      }
      //await _prefillSourceFile();
    } finally {
      // Flip the pending flag regardless of how we exited — success, early
      // return, or thrown error. Never trap the user on the spinner.
      if (mounted && _copyPrefillPending) {
        setState(() => _copyPrefillPending = false);
      }
    }
  }

  /// Translates one source entry into the form's internal state for [prop].
  /// Handles every datatype the form renders; unknown types are stored raw.
  void _prefillOneProperty(ClassProperty prop, Map<String, dynamic> entry) {
    debugPrint(
      '    🔍 _prefillOneProperty: ${prop.id} (${prop.title}) '
      'type=${prop.propertyType} '
      'entryKeys=${entry.keys.toList()} '
      'lookupId=${entry['lookupId']} (${entry['lookupId'].runtimeType}) '
      'value=${entry['value']} (${entry['value'].runtimeType})',
    );

    final rawValue = entry['value'];
    final display = (entry['displayValue'] as String).trim();
    final lookupId = entry['lookupId'];

    switch (prop.propertyType) {
      case 'MFDatatypeText':
      case 'MFDatatypeMultiLineText':
        {
          final v = (rawValue ?? display).toString();
          if (v.isEmpty) return;
          _formValues[prop.id] = v;
          _fieldFilled[prop.id] = true;
        }
        break;

      case 'MFDatatypeInteger':
      case 'MFDatatypeFloat':
      case 'MFDatatypeNumber':
        {
          final n = num.tryParse((rawValue ?? '').toString());
          if (n == null) return;
          _formValues[prop.id] =
              prop.propertyType == 'MFDatatypeInteger' ? n.toInt() : n;
          _fieldFilled[prop.id] = true;
        }
        break;

      case 'MFDatatypeBoolean':
        {
          final b =
              rawValue is bool
                  ? rawValue
                  : rawValue == 1 ||
                      rawValue == '1' ||
                      rawValue.toString().toLowerCase() == 'true';
          _formValues[prop.id] = b;
        }
        break;

      case 'MFDatatypeDate':
        {
          // Backend gives yyyy-MM-dd; the form stores it the same way.
          final s = (rawValue ?? '').toString().trim();
          if (s.isEmpty) return;
          _formValues[prop.id] = s.length >= 10 ? s.substring(0, 10) : s;
        }
        break;

      case 'MFDatatypeTime':
        {
          final s = (rawValue ?? '').toString().trim();
          if (s.isEmpty) return;
          _formValues[prop.id] = s;
        }
        break;

      case 'MFDatatypeTimestamp':
        {
          final s = (rawValue ?? '').toString().trim();
          if (s.isEmpty) return;
          // Form treats timestamps as ISO strings.
          _formValues[prop.id] = s;
        }
        break;

      case 'MFDatatypeLookup':
        {
          // Only pre-fill if we recovered a numeric item id. Otherwise leave
          // the field empty so the user re-picks — safer than guessing by
          // title (breaks on rename/duplicate names).
          final int? id = _coerceInt(lookupId);
          if (id == null) return;

          _formValues[prop.id] = id;
          _selectedLookupItems[prop.id] = [
            LookupItem(id: id, displayValue: display),
          ];
        }
        break;

      case 'MFDatatypeMultiSelectLookup':
        {
          final ids = <int>[];
          if (lookupId is List) {
            for (final x in lookupId) {
              final i = _coerceInt(x);
              if (i != null) ids.add(i);
            }
          } else if (lookupId is int) {
            ids.add(lookupId);
          }
          if (ids.isEmpty) return;

          // Split display string on commas to pair with ids. Fragile if a
          // display value contains a comma — acceptable for now, and the user
          // can remove a chip if it looks wrong.
          final names =
              display.isEmpty
                  ? <String>[]
                  : display.split(',').map((s) => s.trim()).toList();

          _formValues[prop.id] = ids;
          _selectedLookupItems[prop.id] = List.generate(
            ids.length,
            (i) => LookupItem(
              id: ids[i],
              displayValue: i < names.length ? names[i] : ids[i].toString(),
            ),
          );
        }
        break;

      default:
        {
          if (rawValue == null) return;
          _formValues[prop.id] = rawValue;
        }
    }
  }

  int? _coerceInt(dynamic x) {
    if (x == null) return null;
    if (x is int) return x;
    if (x is num) return x.toInt();
    if (x is String) return int.tryParse(x.trim());
    if (x is List) {
      if (x.isEmpty) return null;
      return _coerceInt(x.first); // ← unwrap single-element list
    }
    if (x is Map) {
      return _coerceInt(x['id'] ?? x['itemId'] ?? x['value']);
    }
    return null;
  }

  /// Non-empty source-class props that aren't part of the target class.
/// Filtered against `_localProperties` so we never duplicate a field
/// that the new class already declares (by id or by title).
void _computeCarryOverProps() {
  final src = widget.classChangeCarryOverProps;
  if (src == null || src.isEmpty) {
    _carryOverProps = [];
    return;
  }

  final newIds = _localProperties.map((p) => p.id).toSet();
  final newNames =
      _localProperties.map((p) => p.title.toLowerCase().trim()).toSet();

  _carryOverProps = src.where((m) {
    final id =
        (m['id'] as num?)?.toInt() ??
        (m['propId'] as num?)?.toInt() ??
        (m['propertyId'] as num?)?.toInt();
    if (id != null && (id == 0 || id == 100 || newIds.contains(id))) {
      return false;
    }
    final name =
        ((m['propName'] ?? m['propertyName'] ?? m['name'] ?? m['title'])
                as String?)
            ?.toLowerCase()
            .trim();
    if (name != null && newNames.contains(name)) return false;
    return true;
  }).toList();
}

  /// Downloads the source object's first file and loads it into the form
  /// as if the user had picked it, so the normal upload flow runs on submit.
  Future<void> _prefillSourceFile() async {
    final src = widget.copyFrom;
    if (src == null) return;
    if (!_currentObjectType.isDocument) return;
    if (_selectedFile != null) return;

    try {
      final service = context.read<MFilesService>();

      final files = await service.fetchObjectFiles(
        objectId: src.id,
        objectTypeId: src.objectTypeId,
      );
      if (files.isEmpty || !mounted) return;

      final f = files.first;
      final displayIdInt = int.tryParse(src.displayId) ?? src.id;

      final result = await service.downloadFileBytesWithFallback(
        displayObjectId: displayIdInt,
        classId: src.classId,
        fileId: f.fileId,
        reportGuid: f.reportGuid,
        expectedExtension: f.extension,
      );
      if (!mounted) return;

      // Build a safe filename: "<title>.<ext>"
      final ext = f.extension.trim().toLowerCase().replaceFirst('.', '');
      var base =
          f.fileTitle.trim().isEmpty ? 'file_${f.fileId}' : f.fileTitle.trim();
      base = base.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
      final name =
          (ext.isEmpty || base.toLowerCase().endsWith('.$ext'))
              ? base
              : '$base.$ext';

      final dir = await getTemporaryDirectory();
      final path =
          '${dir.path}/copy_${DateTime.now().millisecondsSinceEpoch}_$name';
      final file = File(path);
      await file.writeAsBytes(result.bytes, flush: true);

      if (!mounted) return;
      setState(() {
        _selectedFile = PlatformFile(
          name: name,
          path: path,
          size: result.bytes.length,
        );
        _selectedFileName = name;
      });
    } catch (e) {
      debugPrint('⚠️ Make-a-copy: could not copy source file: $e');
      if (mounted) {
        _showSnackBar(
          'Could not copy the original file. Please attach one manually.',
          isError: true,
        );
      }
    }
  }

  // ── TEMPLATES ──────────────────────────────────────────────────────────────

  /// Fetches the available quick templates for the currently selected class.
  /// (Assuming your MFilesService has a method to get templates for a class.
  /// If not, you will need to implement the endpoint call here).
  Future<void> _loadTemplates() async {
    if (!_currentObjectType.isDocument || _selectedClass == null) return;

    final service = context.read<MFilesService>();
    try {
      final templates = await service.fetchTemplatesForClass(
        classId: _selectedClass!.id, // <-- Removed objectTypeId
      );

      if (mounted && _selectedClass?.id == _selectedClass?.id) {
        setState(() {
          _availableTemplates = templates;
        });
      }
    } catch (e) {
      debugPrint('⚠️ Failed to load templates: $e');
    }
  }

  /// Opens the TemplateFormScreen for the selected template.
  void _openTemplate(Map<String, dynamic> template) {
    if (_selectedClass == null) return;

    Navigator.push(
      context,
      MaterialPageRoute(
        builder:
            (_) => TemplateFormScreen(
              classId: _selectedClass!.id,
              className: _selectedClass!.displayName,
              templateObjectId: (template['id'] as num?)?.toInt() ?? 0,
              templateTitle: template['title']?.toString() ?? 'Template',
              objectTypeId: _currentObjectType.id,
              linkTarget: widget.linkTarget,
            ),
      ),
    );
  }

  // ── SUBMIT ────────────────────────────────────────────────────────────────

  Future<void> _submitForm() async {
    setState(() => _submitAttempted = true);

    if (_selectedClass == null) {
      _showSnackBar('Please select a class first', isError: true);
      return;
    }

    if (!_formKey.currentState!.validate()) return;

    final service = context.read<MFilesService>();

    // ── FIX: validate against _localProperties, not service.classProperties
    for (final prop in _localProperties.where(
      (p) => !p.isHidden && !p.isAutomatic && _isPropVisible(p),
    )) {
      if (!prop.isRequired) continue;
      final v = _formValues[prop.id];

      if (prop.propertyType == 'MFDatatypeLookup' && v == null) {
        _showSnackBar(
          'Required field "${prop.title}" is missing',
          isError: true,
        );
        return;
      }
      if (prop.propertyType == 'MFDatatypeMultiSelectLookup' &&
          (v == null || (v is List && v.isEmpty))) {
        _showSnackBar(
          'Required field "${prop.title}" is missing',
          isError: true,
        );
        return;
      }
      if (prop.propertyType == 'MFDatatypeDate' &&
          !(v is String && v.isNotEmpty)) {
        _showSnackBar(
          'Required field "${prop.title}" is missing',
          isError: true,
        );
        return;
      }
      if (prop.propertyType == 'MFDatatypeTime' &&
          !(v is String && v.isNotEmpty)) {
        _showSnackBar(
          'Required field "${prop.title}" is missing',
          isError: true,
        );
        return;
      }
    }

    String? uploadId;
    if (_currentObjectType.isDocument && widget.classChangeTo == null) {
      if (_selectedFile == null) {
        _showSnackBar(
          'Please select a file for document objects',
          isError: true,
        );
        return;
      }

      final file = File(_selectedFile!.path!);
      uploadId = await service.uploadFile(file);

      if (uploadId == null) {
        _showSnackBar('File upload failed', isError: true);
        return;
      }
    }

    final properties = <PropertyValueRequest>[];

    // ── FIX: use _localProperties for class-property checks
    final hasClassProperty = _localProperties.any((p) => p.id == 100);
    if (hasClassProperty) {
      properties.add(
        PropertyValueRequest(
          propId: 100,
          value: _selectedClass!.id.toString(),
          propertyType: 'MFDatatypeLookup',
        ),
      );
    }

    for (final prop in _localProperties) {
      if (prop.isAutomatic) continue;
      if (prop.id == 100 && hasClassProperty) continue;
      if (!_isPropVisible(prop)) continue;

      final value = _formValues[prop.id];
      if (value == null && !prop.isRequired) continue;

      if (value == null && prop.isRequired) {
        _showSnackBar(
          'Required field "${prop.title}" is missing',
          isError: true,
        );
        return;
      }

      properties.add(
        PropertyValueRequest(
          propId: prop.id,
          value: value,
          propertyType: prop.propertyType,
        ),
      );
    }

    // ── FIX: ensure Title property (id 0) is included if required
    final titleProp = _localProperties.where((p) => p.id == 0).toList();
    final titlePropIsAutomatic =
        titleProp.isNotEmpty && titleProp.first.isAutomatic;
    final classHasTitleProp = titleProp.isNotEmpty;
    final hasTitleInPayload = properties.any((p) => p.propId == 0);

    if (classHasTitleProp && !hasTitleInPayload && !titlePropIsAutomatic) {
      final title = (_formValues[0] ?? '').toString().trim();
      if (title.isEmpty) {
        _showSnackBar('Name or title is required', isError: true);
        return;
      }
      properties.add(
        PropertyValueRequest(
          propId: 0,
          value: title,
          propertyType: 'MFDatatypeText',
        ),
      );
    }

    // ── CHANGE CLASS FLOW ────────────────────────────────────────────────
    if (widget.classChangeFrom != null && widget.classChangeTo != null) {
      final displayIdInt =
          int.tryParse(widget.classChangeFrom!.displayId) ??
          widget.classChangeFrom!.id;

      // 1. Force-add the new Class property (ID 100)
      if (!properties.any((p) => p.propId == 100)) {
        properties.add(
          PropertyValueRequest(
            propId: 100,
            value: widget.classChangeTo!.id.toString(),
            propertyType: 'MFDatatypeLookup',
          ),
        );
      }

      // 2. Force-add the Title property (ID 0)
      if (!properties.any((p) => p.propId == 0) &&
          widget.classChangeFrom!.title.isNotEmpty) {
        properties.add(
          PropertyValueRequest(
            propId: 0,
            value: widget.classChangeFrom!.title,
            propertyType: 'MFDatatypeText',
          ),
        );
      }

      // ── NEW: preserve non-empty props from the old class that the new class
      //    does not declare. Skip if any of these ids are already present.
      final existingIds = properties.map((p) => p.propId).toSet();
      for (final m in _carryOverProps) {
        final id =
            (m['id'] as num?)?.toInt() ??
            (m['propId'] as num?)?.toInt() ??
            (m['propertyId'] as num?)?.toInt();
        if (id == null || existingIds.contains(id)) continue;

        dynamic value = m['value'] ?? m['displayValue'];
        if (value is Map) {
          value = value['id'] ?? value['itemId'] ?? value['value'];
        }
        if (value is List) {
          value = value
              .map((e) => e is Map ? (e['id'] ?? e['value']) : e)
              .where((e) => e != null)
              .join(',');
        }

        properties.add(
          PropertyValueRequest(
            propId: id,
            value: value,
            propertyType:
                (m['propertyType'] ?? m['datatype'] ?? 'MFDatatypeText').toString(),
          ),
        );
      }

      final ok = await service.changeObjectClass(
        objectId: displayIdInt,
        objectTypeId: widget.classChangeFrom!.objectTypeId,
        oldClassId: widget.classChangeFrom!.classId,
        newClassId: widget.classChangeTo!.id,
        props:
            properties.where((p) => p.propId != 100 && p.propId != 0).map((
              property,
            ) {
              dynamic val = property.value;

              // Safely convert Lists (like Multi-Select Lookups) to comma-separated strings
              if (val is List) val = val.map((x) => x.toString()).join(',');

              return {
                'id': property.propId, // ✅ Fixed
                'value': val,
                'datatype': property.propertyType, // ✅ Fixed
              };
            }).toList(),
      );

      if (!mounted) return;

      if (ok) {
        _showSnackBar('Class changed successfully!');
        Navigator.pop(context, true); // <-- Returns true to trigger refresh
      } else {
        _showSnackBar(
          'Failed to change class: ${service.error}',
          isError: true,
        );
      }
      return; // <-- Important: exit early
    }

    final ObjectCreationResult result;

    if (widget.linkTarget != null) {
      final target = widget.linkTarget!;
      final linkRequest = LinkObjectRequest(
        objectID: _currentObjectType.id,
        classID: _selectedClass!.id,
        properties: properties,
        vaultGuid: service.vaultGuidWithBraces,
        userID: service.currentUserId,
        uploadId: uploadId,
        oldObjectType: target.objectTypeId,
        oldObjectInternalID: target.id,
        version: target.versionId,
      );
      result = await service.linkNewObject(linkRequest);
    } else {
      final request = ObjectCreationRequest(
        objectID: _currentObjectType.id,
        objectTypeID: _currentObjectType.id,
        classID: _selectedClass!.id,
        properties: properties,
        vaultGuid: service.vaultGuidWithBraces,
        userID: service.currentUserId,
        uploadId: uploadId,
      );
      result = await service.createObject(request);
    }

    if (!mounted) return;

    if (result.success) {
      unawaited(service.fetchRecentObjects());

      if (widget.linkTarget != null) {
        _showSnackBar('Created and linked to "${widget.linkTarget!.title}"');
        Navigator.pop(
          context,
          LinkedCreationResult(
            objectId: result.objectId,
            objectTypeId: _currentObjectType.id,
            classId: _selectedClass!.id,
          ),
        );
        return;
      }

      // ── QUICK CREATE ─────────────────────────────────────────────────────
      if (widget.isQuickCreate) {
        // When Title is an automatic field, _formValues[0] is empty and
        // _resolveQuickCreateDisplayValue() falls back to the class/type name,
        // which is NOT what the user expects to see in the lookup field.
        // Fetch the real Title from the server instead.
        String displayValue = _resolveQuickCreateDisplayValue();

        if (result.objectId != null) {
          // Give the backend a moment to index the new object, then retry a
          // couple of times — creating and immediately fetching can return an
          // empty list while M-Files is still catching up.
          List<Map<String, dynamic>> fetched = [];
          for (int attempt = 0; attempt < 3; attempt++) {
            if (attempt > 0) {
              await Future.delayed(Duration(milliseconds: 400 + attempt * 300));
              if (!mounted) return;
            }
            try {
              fetched = await service.fetchObjectViewProps(
                objectId: result.objectId!,
                objectTypeId: _currentObjectType.id,
              );
              if (fetched.isNotEmpty) break;
            } catch (e) {
              debugPrint(
                '⚠️ Quick-create fetch attempt ${attempt + 1} failed: $e',
              );
            }
          }

          if (fetched.isNotEmpty) {
            // Title is id 0. Tolerate different key spellings across endpoints.
            Map<String, dynamic> titleEntry = {};
            for (final m in fetched) {
              final id =
                  (m['id'] as num?)?.toInt() ??
                  (m['propId'] as num?)?.toInt() ??
                  (m['propertyId'] as num?)?.toInt() ??
                  (m['PropertyId'] as num?)?.toInt();
              if (id == 0) {
                titleEntry = m;
                break;
              }
            }

            final actualTitle =
                (titleEntry['displayValue'] ??
                        titleEntry['value'] ??
                        titleEntry['title'] ??
                        titleEntry['name'] ??
                        '')
                    .toString()
                    .trim();

            debugPrint(
              '🔍 Quick-create: fetched ${fetched.length} props, '
              'titleEntry=$titleEntry, actualTitle="$actualTitle"',
            );

            if (actualTitle.isNotEmpty) displayValue = actualTitle;
          } else {
            debugPrint(
              '⚠️ Quick-create: all fetch attempts returned empty for '
              'objectId=${result.objectId}, '
              'objectTypeId=${_currentObjectType.id}',
            );
          }
        }

        if (!mounted) return;
        Navigator.pop(
          context,
          QuickCreateResult(
            objectId: result.objectId,
            displayValue: displayValue,
          ),
        );
        return;
      }

      // ── NORMAL CREATE / COPY ─────────────────────────────────────────────
      _showSnackBar(
        widget.copyFrom != null
            ? 'Copy created successfully!'
            : 'Object created successfully!',
      );
      Navigator.pop(context);
    } else {
      _showSnackBar('Failed to create object: ${service.error}', isError: true);
    }
  }

  /// Best label for the object just created, used to populate the lookup
  /// field that launched this quick-create screen. Prefers the Title
  /// property (id 0); falls back to the class/object-type name.
  String _resolveQuickCreateDisplayValue() {
    final titleVal = _formValues[0];
    if (titleVal is String && titleVal.trim().isNotEmpty) {
      return titleVal.trim();
    }
    return _selectedClass?.displayName ?? _currentObjectType.displayName;
  }

  // ---------- Build ----------
  @override
  Widget build(BuildContext context) {
    // ── Determine if this is a scanned document (from camera or scanner)
    final bool isScannedDocument = widget.scannedFile != null;
    return SafeArea(
      top: false,
      child: Scaffold(
        floatingActionButton: ScrollJumpFab(controller: _scroll),
        bottomNavigationBar: _selectedClass == null ? null : _buildSubmitBar(),
        backgroundColor: context.colors.surface,
        appBar: AppBar(
          backgroundColor: AppColors.primary,
          elevation: 0,
          toolbarHeight: 64,
          titleSpacing: 0,
          leading: IconButton(
            icon: const Icon(Icons.arrow_back_rounded, color: Colors.white),
            onPressed: () => Navigator.pop(context),
          ),
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                widget.linkTarget != null
                    ? 'Create & Link ${_currentObjectType.displayName}'
                    : widget.classChangeFrom != null
                    ? 'Change Class'
                    : widget.copyFrom != null
                    ? 'Copy ${_currentObjectType.displayName}'
                    : 'Create ${_currentObjectType.displayName}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
              if (widget.classChangeFrom != null) // <-- ADDED
                Text(
                  'From ${widget.classChangeFrom!.classTypeName} to ${_selectedClass?.displayName ?? ""}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12, color: Colors.white70),
                )
              else if (widget.copyFrom != null)
                Text(
                  'From "${widget.copyFrom!.title}"',
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12, color: Colors.white70),
                )
              else if (widget.linkTarget != null)
                Text(
                  'Linking to "${widget.linkTarget!.title}"',
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12, color: Colors.white70),
                )
              else if (_selectedClass != null)
                Text(
                  _selectedClass!.displayName,
                  style: const TextStyle(fontSize: 12, color: Colors.white70),
                ),
            ],
          ),
        ),
        body: NetworkBanner(
          child:
              _copyPrefillPending
                  ? const _CopyPrefillLoader()
                  : GestureDetector(
                    onTap: () => FocusScope.of(context).unfocus(),
                    child: Consumer<MFilesService>(
                      builder: (context, service, _) {
                        service.objectClasses
                            .where(
                              (cls) =>
                                  cls.objectTypeId == _currentObjectType.id,
                            )
                            .toList();

                        final visibleProperties =
                            _localProperties
                                .where(
                                  (p) => !p.isHidden && _isPropVisible(p),
                                ) // ← added _isPropVisible check
                                .toList()
                              ..sort((a, b) {
                                if (a.id == 0) return -1;
                                if (b.id == 0) return 1;
                                return 0;
                              });

                        return ListView(
                          controller: _scroll,
                          padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
                          keyboardDismissBehavior:
                              ScrollViewKeyboardDismissBehavior.onDrag,
                          children: [
                            // ── Header card ──
                            if (widget.classChangeFrom != null)
                              _classChangeBanner()
                            else
                              // ── Standard Header card with object type switcher ──
                              _card(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                'Object Type',
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  fontWeight: FontWeight.w600,
                                                  color:
                                                      context
                                                          .colors
                                                          .textTertiary,
                                                  letterSpacing: 0.8,
                                                ),
                                              ),
                                              const SizedBox(height: 4),
                                              GestureDetector(
                                                onTap:
                                                    widget.isQuickCreate
                                                        ? null
                                                        : () async {
                                                          final result = await _showSearchableDropdown<
                                                            VaultObjectType
                                                          >(
                                                            title:
                                                                'Select Object Type',
                                                            items:
                                                                service
                                                                    .objectTypes,
                                                            labelOf:
                                                                (t) =>
                                                                    t.displayName,
                                                            selected:
                                                                _currentObjectType,
                                                          );
                                                          if (result != null &&
                                                              result.id !=
                                                                  _currentObjectType
                                                                      .id) {
                                                            await _onObjectTypeChanged(
                                                              result,
                                                            );
                                                          }
                                                        },
                                                child: Row(
                                                  children: [
                                                    Expanded(
                                                      // 2. Wrap the Text in Expanded
                                                      child: Text(
                                                        'Create ${_currentObjectType.displayName}',
                                                        maxLines:
                                                            1, // 3. Restrict to one line
                                                        overflow:
                                                            TextOverflow
                                                                .ellipsis, // 4. Add ellipsis
                                                        style: TextStyle(
                                                          fontSize: 16,
                                                          fontWeight:
                                                              FontWeight.w800,
                                                          color:
                                                              context
                                                                  .colors
                                                                  .textPrimary,
                                                          letterSpacing: 0.2,
                                                        ),
                                                      ),
                                                    ),
                                                    if (!widget
                                                        .isQuickCreate) ...[
                                                      const SizedBox(width: 6),
                                                      Container(
                                                        padding:
                                                            const EdgeInsets.symmetric(
                                                              horizontal: 6,
                                                              vertical: 3,
                                                            ),
                                                        decoration: BoxDecoration(
                                                          color:
                                                              context
                                                                  .colors
                                                                  .brandTint,
                                                          borderRadius:
                                                              BorderRadius.circular(
                                                                6,
                                                              ),
                                                        ),
                                                        child: Row(
                                                          mainAxisSize:
                                                              MainAxisSize.min,
                                                          children: [
                                                            Text(
                                                              'Change',
                                                              style: TextStyle(
                                                                fontSize: 10,
                                                                fontWeight:
                                                                    FontWeight
                                                                        .w700,
                                                                color:
                                                                    context
                                                                        .colors
                                                                        .brand,
                                                              ),
                                                            ),
                                                            const SizedBox(
                                                              width: 2,
                                                            ),
                                                            Icon(
                                                              Icons
                                                                  .swap_horiz_rounded,
                                                              size: 12,
                                                              color:
                                                                  context
                                                                      .colors
                                                                      .brand,
                                                            ),
                                                          ],
                                                        ),
                                                      ),
                                                    ],
                                                  ],
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 6),
                                    Text(
                                      _selectedClass != null
                                          ? 'Class: ${_selectedClass!.displayName}'
                                          : 'Select a class to continue',
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w500,
                                        color: context.colors.textSecondary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            const SizedBox(height: 16),

                            // ── Class selector ──
                            if (widget.classChangeTo == null) ...[
                              _card(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    if (_isLoadingClasses)
                                      Column(
                                        children: [
                                          LinearProgressIndicator(
                                            minHeight: 3,
                                            backgroundColor: Color(0xFFE8EEF5),
                                            valueColor:
                                                AlwaysStoppedAnimation<Color>(
                                                  context.colors.brand,
                                                ),
                                          ),
                                          const SizedBox(height: 8),
                                          Text(
                                            'Loading classes...',
                                            style: TextStyle(
                                              fontSize: 12,
                                              color:
                                                  context.colors.textSecondary,
                                            ),
                                          ),
                                        ],
                                      )
                                    else
                                      _fieldShell(
                                        label: 'Class',
                                        required: false,
                                        field: GestureDetector(
                                          onTap: () async {
                                            final result = await _pickClass(
                                              service,
                                            );
                                            if (result != null)
                                              _onClassSelected(result);
                                          },
                                          child: AnimatedContainer(
                                            duration: const Duration(
                                              milliseconds: 200,
                                            ),
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 14,
                                              vertical: 14,
                                            ),
                                            decoration: BoxDecoration(
                                              color:
                                                  _selectedClass != null
                                                      ? context.colors.brandTint
                                                      : context
                                                          .colors
                                                          .surfaceSunken,
                                              borderRadius:
                                                  BorderRadius.circular(12),
                                              border: Border.all(
                                                color:
                                                    _selectedClass != null
                                                        ? context.colors.brand
                                                        : context.colors.border,
                                                width:
                                                    _selectedClass != null
                                                        ? 1.5
                                                        : 1,
                                              ),
                                            ),
                                            child: Row(
                                              children: [
                                                Expanded(
                                                  child: Text(
                                                    _selectedClass
                                                            ?.displayName ??
                                                        'Tap to select class',
                                                    style: _inputStyle.copyWith(
                                                      color:
                                                          _selectedClass != null
                                                              ? context
                                                                  .colors
                                                                  .textPrimary
                                                              : context
                                                                  .colors
                                                                  .textTertiary,
                                                      fontWeight:
                                                          _selectedClass != null
                                                              ? FontWeight.w500
                                                              : FontWeight.w400,
                                                    ),
                                                  ),
                                                ),
                                                if (_selectedClass != null)
                                                  Icon(
                                                    Icons.check_circle_rounded,
                                                    color: context.colors.brand,
                                                    size: 18,
                                                  )
                                                else
                                                  Icon(
                                                    Icons.keyboard_arrow_down,
                                                    color:
                                                        context
                                                            .colors
                                                            .textTertiary,
                                                    size: 20,
                                                  ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 16),
                            ],                           

                            // ── File upload (documents only) ──
                            if (_selectedClass != null &&
                                widget.classChangeTo == null &&
                                _currentObjectType.isDocument) ...[
                              _card(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    // Modern Header
                                    Text(
                                      'File Upload',
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w800,
                                        color: context.colors.textPrimary,
                                        letterSpacing: -0.2,
                                      ),
                                    ),
                                    const SizedBox(height: 12),

                                    // ── Upload Zone ──
                                    InkWell(
                                      onTap: _pickFile,
                                      borderRadius: BorderRadius.circular(16),
                                      child: AnimatedContainer(
                                        duration: const Duration(
                                          milliseconds: 250,
                                        ),
                                        curve: Curves.easeOutCubic,
                                        width: double.infinity,
                                        padding: EdgeInsets.symmetric(
                                          vertical:
                                              _selectedFile == null ? 24 : 12,
                                          horizontal: 16,
                                        ),
                                        decoration: BoxDecoration(
                                          // Removed the blue highlight (brandTint) for a neutral look
                                          color:
                                              _selectedFile != null
                                                  ? context.colors.surfaceSunken
                                                      .withOpacity(0.3)
                                                  : context.colors.surfaceSunken
                                                      .withOpacity(0.5),
                                          borderRadius: BorderRadius.circular(
                                            16,
                                          ),
                                          border: Border.all(
                                            // Neutral border instead of blue
                                            color: context.colors.border,
                                            width: 1.5,
                                          ),
                                        ),
                                        child:
                                            _selectedFile == null
                                                // ── EMPTY STATE ──
                                                ? Column(
                                                  children: [
                                                    Icon(
                                                      Icons
                                                          .cloud_upload_outlined,
                                                      size: 32,
                                                      color:
                                                          context.colors.brand,
                                                    ),
                                                    const SizedBox(height: 8),
                                                    Text(
                                                      'Tap to browse files',
                                                      style: TextStyle(
                                                        fontSize: 14,
                                                        fontWeight:
                                                            FontWeight.w600,
                                                        color:
                                                            context
                                                                .colors
                                                                .textPrimary,
                                                      ),
                                                    ),
                                                    const SizedBox(height: 2),
                                                    Text(
                                                      'PDF, DOCX, XLSX, etc.',
                                                      style: TextStyle(
                                                        fontSize: 12,
                                                        color:
                                                            context
                                                                .colors
                                                                .textTertiary,
                                                      ),
                                                    ),
                                                  ],
                                                )
                                                // ── FILLED STATE ──
                                                : Row(
                                                  children: [
                                                    Container(
                                                      padding:
                                                          const EdgeInsets.all(
                                                            8,
                                                          ),
                                                      decoration: BoxDecoration(
                                                        // White background for the icon to pop
                                                        color:
                                                            context
                                                                .colors
                                                                .surfaceElevated,
                                                        borderRadius:
                                                            BorderRadius.circular(
                                                              10,
                                                            ),
                                                        border: Border.all(
                                                          color:
                                                              context
                                                                  .colors
                                                                  .divider,
                                                        ),
                                                      ),
                                                      child: Icon(
                                                        // Dynamically resolve the icon based on extension
                                                        _getFileIcon(
                                                          _selectedFileName,
                                                        ),
                                                        color:
                                                            context
                                                                .colors
                                                                .brand,
                                                        size: 20,
                                                      ),
                                                    ),
                                                    const SizedBox(width: 12),
                                                    Expanded(
                                                      child: Column(
                                                        crossAxisAlignment:
                                                            CrossAxisAlignment
                                                                .start,
                                                        children: [
                                                          Text(
                                                            _selectedFileName ??
                                                                'File selected',
                                                            maxLines: 1,
                                                            overflow:
                                                                TextOverflow
                                                                    .ellipsis,
                                                            style: TextStyle(
                                                              fontSize: 14,
                                                              fontWeight:
                                                                  FontWeight
                                                                      .w600,
                                                              color:
                                                                  context
                                                                      .colors
                                                                      .textPrimary,
                                                            ),
                                                          ),
                                                          const SizedBox(
                                                            height: 2,
                                                          ),
                                                          Row(
                                                            children: [
                                                              Icon(
                                                                Icons
                                                                    .check_circle,
                                                                size: 14,
                                                                color:
                                                                    context
                                                                        .colors
                                                                        .textTertiary, // Neutral color
                                                              ),
                                                              const SizedBox(
                                                                width: 4,
                                                              ),
                                                              Text(
                                                                isScannedDocument
                                                                    ? "Scanned & ready"
                                                                    : "Ready to upload",
                                                                style: TextStyle(
                                                                  fontSize: 11,
                                                                  fontWeight:
                                                                      FontWeight
                                                                          .w500,
                                                                  color:
                                                                      context
                                                                          .colors
                                                                          .textSecondary, // Neutral color
                                                                ),
                                                              ),
                                                            ],
                                                          ),
                                                        ],
                                                      ),
                                                    ),
                                                    IconButton(
                                                      icon: Icon(
                                                        Icons.close,
                                                        color:
                                                            context
                                                                .colors
                                                                .textTertiary,
                                                        size: 18,
                                                      ),
                                                      onPressed:
                                                          () => setState(() {
                                                            _selectedFile =
                                                                null;
                                                            _selectedFileName =
                                                                null;
                                                          }),
                                                    ),
                                                  ],
                                                ),
                                      ),
                                    ),

                                    _requiredHint(
                                      _submitAttempted && _selectedFile == null,
                                    ),

                                    // ── Quick Templates ──
                                    if (_availableTemplates.isNotEmpty) ...[
                                      const SizedBox(height: 24),
                                      Row(
                                        children: [
                                          Expanded(
                                            child: Divider(
                                              color: context.colors.divider,
                                            ),
                                          ),
                                          Padding(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 12,
                                            ),
                                            child: Text(
                                              'OR CREATE FROM A TEMPLATE',
                                              style: TextStyle(
                                                fontSize: 10,
                                                fontWeight: FontWeight.w700,
                                                color:
                                                    context.colors.textTertiary,
                                                letterSpacing: 0.8,
                                              ),
                                            ),
                                          ),
                                          Expanded(
                                            child: Divider(
                                              color: context.colors.divider,
                                            ),
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 16),
                                      ..._availableTemplates.map(
                                        (tpl) => Padding(
                                          padding: const EdgeInsets.only(
                                            bottom: 10,
                                          ),
                                          child: InkWell(
                                            onTap: () => _openTemplate(tpl),
                                            borderRadius: BorderRadius.circular(
                                              12,
                                            ),
                                            child: Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 16,
                                                    vertical: 14,
                                                  ),
                                              decoration: BoxDecoration(
                                                color:
                                                    context
                                                        .colors
                                                        .surfaceElevated,
                                                borderRadius:
                                                    BorderRadius.circular(12),
                                                border: Border.all(
                                                  color: context.colors.border,
                                                ),
                                                boxShadow: [
                                                  BoxShadow(
                                                    color: context.colors.shadow
                                                        .withOpacity(0.02),
                                                    blurRadius: 4,
                                                    offset: const Offset(0, 2),
                                                  ),
                                                ],
                                              ),
                                              child: Row(
                                                children: [
                                                  Container(
                                                    padding:
                                                        const EdgeInsets.all(8),
                                                    decoration: BoxDecoration(
                                                      color:
                                                          context
                                                              .colors
                                                              .brandTint,
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            8,
                                                          ),
                                                    ),
                                                    child: Icon(
                                                      Icons
                                                          .description_outlined,
                                                      size: 18,
                                                      color:
                                                          context.colors.brand,
                                                    ),
                                                  ),
                                                  const SizedBox(width: 12),
                                                  Expanded(
                                                    child: Text(
                                                      tpl['title']
                                                              ?.toString() ??
                                                          'Template',
                                                      maxLines: 1,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                      style: TextStyle(
                                                        fontSize: 13.5,
                                                        fontWeight:
                                                            FontWeight.w600,
                                                        color:
                                                            context
                                                                .colors
                                                                .textPrimary,
                                                      ),
                                                    ),
                                                  ),
                                                  Icon(
                                                    Icons
                                                        .arrow_forward_ios_rounded,
                                                    size: 14,
                                                    color:
                                                        context
                                                            .colors
                                                            .textTertiary,
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                              const SizedBox(height: 16),
                            ],

                            // ── Properties ──
                            if (_selectedClass != null) ...[
                              _card(
                                child: Form(
                                  key: _formKey,
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      _sectionHeader(
                                        'Properties',
                                        subtitle:
                                            'Fill in the required details below.',
                                      ),
                                      const SizedBox(height: 14),

                                      // Show spinner while the fetch for this class
                                      // is still in flight (_localProperties is empty
                                      // but a class IS selected).
                                      if (service.isLoading &&
                                          _localProperties.isEmpty)
                                        Padding(
                                          padding: const EdgeInsets.symmetric(
                                            vertical: 24,
                                          ),
                                          child: Center(
                                            child: Column(
                                              children: [
                                                const CircularProgressIndicator(),
                                                const SizedBox(height: 16),
                                                Text(
                                                  'Loading properties...',
                                                  style: TextStyle(
                                                    fontSize: 13,
                                                    color:
                                                        context
                                                            .colors
                                                            .textSecondary,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        )
                                      else if (visibleProperties.isEmpty)
                                        Padding(
                                          padding: const EdgeInsets.symmetric(
                                            vertical: 24,
                                          ),
                                          child: Center(
                                            child: Column(
                                              children: [
                                                Container(
                                                  padding: const EdgeInsets.all(
                                                    16,
                                                  ),
                                                  decoration: BoxDecoration(
                                                    color:
                                                        context
                                                            .colors
                                                            .surfaceSunken,
                                                    shape: BoxShape.circle,
                                                  ),
                                                  child: Icon(
                                                    Icons.info_outline,
                                                    size: 32,
                                                    color:
                                                        context
                                                            .colors
                                                            .textTertiary,
                                                  ),
                                                ),
                                                const SizedBox(height: 12),
                                                Text(
                                                  'No properties to configure',
                                                  style: TextStyle(
                                                    fontSize: 13,
                                                    color:
                                                        context
                                                            .colors
                                                            .textSecondary,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        )
                                      else
                                        Column(
                                          children: List.generate(
                                            visibleProperties.length * 2 - 1,
                                            (index) {
                                              if (index.isOdd) {
                                                return Padding(
                                                  padding: EdgeInsets.symmetric(
                                                    vertical: 12,
                                                  ),
                                                  child: Divider(
                                                    height: 1,
                                                    thickness: 1,
                                                    color:
                                                        context.colors.divider,
                                                  ),
                                                );
                                              }
                                              final p =
                                                  visibleProperties[index ~/ 2];
                                              return _buildField(p);
                                            },
                                          ),
                                        ),
                                      if (_carryOverProps.isNotEmpty) ...[
                                        const SizedBox(height: 20),
                                        _carryOverSection(),
                                      ],
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ],
                        );
                      },
                    ),
                  ),
        ),
      ),
    );
  }
}

//
typedef _CarryRow = ({String label, String value});

// ─────────────────────────── COPY PREFILL LOADER ─────────────────────────────────────
class _CopyPrefillLoader extends StatelessWidget {
  const _CopyPrefillLoader();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 48),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 16),
            Text(
              'Preparing your copy…',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w500,
                color: context.colors.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
