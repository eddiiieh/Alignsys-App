// object_details_screen.dart
// ignore_for_file: use_build_context_synchronously, deprecated_member_use

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:mfiles_app/models/object_class.dart';
import 'package:mfiles_app/models/user_permissions.dart';
import 'package:mfiles_app/screens/dynamic_form_screen.dart';
import 'package:mfiles_app/utils/error_messages.dart';
import 'package:mfiles_app/widgets/file_type_badge.dart';
import 'package:mfiles_app/widgets/version_history_sheet.dart';
import 'package:provider/provider.dart';
import 'package:mfiles_app/screens/document_preview_screen.dart';

import '../services/mfiles_service.dart';
import '../models/view_object.dart';
import '../models/object_file.dart';
import '../models/object_comment.dart';
import '../widgets/lookup_field.dart';
import 'package:mfiles_app/widgets/breadcrumb_bar.dart';
import 'package:mfiles_app/widgets/network_banner.dart';
import '../theme/app_colors.dart';
import 'package:mfiles_app/dss/screens/dss_signing_screen.dart';
import 'package:mfiles_app/widgets/checkout_badge.dart';
import 'package:mfiles_app/utils/delete_object_helper.dart';
import 'package:mfiles_app/widgets/batch_actions_menu.dart';
import 'package:mfiles_app/utils/snackbar_helper.dart';
import '../widgets/grouped_picker_sheet.dart';

class ObjectDetailsScreen extends StatefulWidget {
  final ViewObject obj;
  final String? parentViewName;
  final String? parentSection;
  final String? groupingName;

  const ObjectDetailsScreen({
    super.key,
    required this.obj,
    this.parentViewName,
    this.parentSection,
    this.groupingName,
  });

  @override
  State<ObjectDetailsScreen> createState() => _ObjectDetailsScreenState();
}

class _ObjectDetailsScreenState extends State<ObjectDetailsScreen> {
  late Future<List<_PropVm>> _future;
  late Future<List<ObjectFile>> _filesFuture;

  // Workflow
  late Future<WorkflowInfo?> _workflowFuture;
  int? _selectedNextStateId;
  bool _changingWorkflow = false;

  //
  bool _changingClass = false;

  // Props that belong to the workflow card (state, assignee, etc.) — we hide these from the metadata list.
  final Set<int> _workflowPropIds = {20, 21, 23, 25, 38, 81, 97};

  late Future<List<WorkflowOption>> _workflowsFuture;
  int? _selectedWorkflowId;
  bool _assigningWorkflow = false;

  late Future<List<VaultWorkflowDefinition>> _vaultWorkflowsFuture;
  int? _selectedAssignStateId;

  // _editingPropId == null  →  no field is being edited
  // _editingPropId == p.id  →  that field's inline editor is open
  int? _editingPropId;

  bool _saving = false;
  bool _downloading = false;

  /// True while we're fetching the source object's props for a Make-a-Copy
  /// operation. Drives a full-screen loader so the user isn't left staring
  /// at a frozen details screen during the network round-trip.
  bool _preparingCopy = false;

  // e-Sign state
  bool _eSigning = false;

  // Assignment completion (legacy simple button fallback)
  bool _completingAssignment = false;
  bool _assignmentCompleted = false;

  // ── Per-user approval state ──
  final Set<int> _approvedUserIds = {};
  final Set<int> _approvingUserIds = {};

  // Captured once so the per-user approval list doesn't flip to the
  // "Mark as Complete" fallback after the backend clears the assignee
  // property once every approval is in.
  List<int>? _assignedIdsSnapshot;
  Map<int, String> _assignedLabelsSnapshot = {};

  bool _headerDetailsExpanded = false;

  String _title = '';

  final Map<int, String> _propNameById = {};
  final Set<int> _allowedMetaPropIds = {};
  static const Set<int> _excludeMetaPropIds = {20, 21, 23, 25, 38, 81, 97, 100};
  final Map<int, _PropVm> _dirty = {};

  final Map<int, List<String>> _dirtyLookupLabels = {};

  // ── Per-field TextEditingControllers so we can show an inline editor ──
  final Map<int, TextEditingController> _fieldCtrl = {};

  final ScrollController _pageScroll = ScrollController();

  // Comments
  late Future<List<ObjectComment>> _commentsFuture;
  final TextEditingController _commentCtrl = TextEditingController();
  final ScrollController _commentInputScroll = ScrollController();
  bool _postingComment = false;
  final FocusNode _commentFocusNode = FocusNode();
  bool _commentInputFocused = false;
  bool _commentsExpanded = true;
  bool _showCommentSend = false;

  // ── Design constant — fields visible before "Show all" ──
  static const int _metaPreviewCount = 5;

  // Tracks who we've already sent each file to signing this session, so the
  // dialog can warn against re-sending to the same person and avoid the
  // "already sent" error from DSS.
  final Map<int, Set<String>> _sentSigneesByFile = {};

  // ── Collapsible metadata state ──
  bool _metadataExpanded = false;

  String _currentUserInitials = '';

  final GlobalKey _commentInputKey = GlobalKey();

  //
  bool get _isCheckedOut =>
      context.read<MFilesService>().isCheckedOutLocally(widget.obj.id);

  // ── Build the workflow dropdown card ──────────────────────────
  Widget _buildWorkflowDropdown() => _assignWorkflowCard();

  Widget _buildStateSelector(WorkflowInfo? info) {
    if (info == null) return const SizedBox.shrink();
    return _buildWorkflowCardWithState(info);
  }

  /// True when a raw property map (from `fetchObjectViewProps`) holds a
  /// usable, non-empty value. Handles text, numbers, booleans, lookups,
  /// multi-lookups, and lists.
  bool _rawPropHasValue(Map<String, dynamic> m) {
    dynamic v = m['value'] ?? m['typedValue'] ?? m['displayValue'];

    // Some payloads nest the value under typedValue.
    if (v == null) {
      final typed = m['typedValue'];
      if (typed is Map) v = typed['value'] ?? typed['displayValue'];
    }
    if (v == null) return false;

    if (v is String) return v.trim().isNotEmpty;
    if (v is num || v is bool) return true;

    if (v is List) {
      return v.any((e) {
        if (e == null) return false;
        if (e is String) return e.trim().isNotEmpty;
        if (e is num || e is bool) return true;
        if (e is Map) {
          final id = e['id'] ?? e['itemId'] ?? e['value'];
          return id != null;
        }
        return e.toString().trim().isNotEmpty;
      });
    }

    if (v is Map) {
      final id = v['id'] ?? v['itemId'] ?? v['value'];
      if (id != null) return true;
      return v.isNotEmpty;
    }

    return v.toString().trim().isNotEmpty;
  }

  // ── Derive initials from a name string for comments ──────────
  String _initialsFor(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return '?';
    final parts = trimmed.split(' ').where((s) => s.isNotEmpty).toList();
    return parts.length >= 2
        ? '${parts.first[0]}${parts.last[0]}'.toUpperCase()
        : trimmed.substring(0, trimmed.length.clamp(0, 2)).toUpperCase();
  }

  bool get _isAssignment =>
      widget.obj.classId == -100 ||
      widget.obj.classTypeName.trim().toLowerCase() == 'assignment';

  // State field
  List<_PropVm> _currentProps = [];

  // Wrap the load so every fetch keeps _currentProps in sync.
  Future<List<_PropVm>> _loadPropsTracked() async {
    final props = await _loadProps();
    if (mounted) _currentProps = props;
    return props;
  }

  @override
  void initState() {
    super.initState();
    _title = widget.obj.title;

    // Initialise with empty futures so FutureBuilders don't crash before
    // the first frame — then load everything safely after the frame is done.
    _commentsFuture = Future.value([]);
    _future = Future.value([]);
    _filesFuture = Future.value([]);
    _workflowFuture = Future.value(null);
    _workflowsFuture = Future.value([]);
    _vaultWorkflowsFuture = Future.value([]);

    _commentFocusNode.addListener(() {
      if (mounted) {
        setState(() => _commentInputFocused = _commentFocusNode.hasFocus);
        if (_commentFocusNode.hasFocus) {
          Future.delayed(const Duration(milliseconds: 450), () {
            if (!mounted) return;
            final ctx = _commentInputKey.currentContext;
            if (ctx != null) {
              Scrollable.ensureVisible(
                ctx,
                duration: const Duration(milliseconds: 300),
                curve: Curves.easeOut,
                alignment: 1.0,
              );
            }
          });
        }
      }
    });

    WidgetsBinding.instance.addPostFrameCallback((_) {
      final svc = context.read<MFilesService>();
      final name = svc.userEmail ?? svc.username ?? '';
      setState(() {
        _currentUserInitials = _initialsFor(name);

        // Now safe to start loading — frame is fully built
        _commentsFuture = _loadComments();
        _future = _loadPropsTracked();
        _filesFuture = _loadFiles();
        _workflowFuture = _loadWorkflow();
        _workflowsFuture = _loadWorkflowsForThisObject();
        _vaultWorkflowsFuture = svc.fetchVaultWorkflowDefinitions();
      });
    });
  }

  @override
  void dispose() {
    _pageScroll.dispose();
    _commentCtrl.dispose();
    _commentInputScroll.dispose();
    _commentFocusNode.dispose();
    for (final c in _fieldCtrl.values) {
      c.dispose();
    }
    super.dispose();
  }

  // ── Open a single field for editing ──────────────────────────────────────
  void _startEditingField(_PropVm p, String currentText) {
    _cancelEditingField();
    final ctrl = TextEditingController(text: currentText);
    _fieldCtrl[p.id] = ctrl;
    setState(() => _editingPropId = p.id);
  }

  // ── Cancel / close without saving ────────────────────────────────────────
  void _cancelEditingField() {
    if (_editingPropId == null) return;
    final old = _editingPropId!;
    _fieldCtrl[old]?.dispose();
    _fieldCtrl.remove(old);
    setState(() {
      _editingPropId = null;
      _dirty.remove(old);
      _dirtyLookupLabels.remove(old);
    });
  }

  // ── Save a single field ───────────────────────────────────────────────────
  Future<void> _saveField(_PropVm p) async {
    if (!_dirty.containsKey(p.id)) {
      _cancelEditingField();
      return;
    }
    if (_saving) return;
    setState(() => _saving = true);

    try {
      final svc = context.read<MFilesService>();
      final dirty = _dirty[p.id]!;
      dynamic v = dirty.editedValue ?? dirty.value ?? '';

      if (p.datatype == 'MFDatatypeLookup') {
        if (v is int) v = v.toString();
        if (v is List<int> && v.isNotEmpty) v = v.first.toString();
      } else if (p.datatype == 'MFDatatypeMultiSelectLookup') {
        if (v is List<int>) v = v.map((x) => x.toString()).join(',');
      }

      final ok = await svc.updateObjectProps(
        objectId: widget.obj.id,
        objectTypeId: widget.obj.objectTypeId,
        classId: widget.obj.classId,
        props: [
          {"id": p.id, "value": v.toString(), "datatype": p.datatype},
        ],
      );

      if (!mounted) return;
      if (!ok) {
        SnackbarHelper.showError(context, svc.error ?? 'Update failed');
        return;
      }

      // ── Build the value the read-only tile should show ────────────────
      // For lookups we want the *label*, not the raw id, so future renders
      // don't fall back to "ID 42".
      dynamic displayValue = v;

      if (_isMultiLookup(p)) {
        final labels = _dirtyLookupLabels[p.id] ?? const <String>[];
        final ids =
            v is String && v.isNotEmpty
                ? v
                    .split(',')
                    .map((s) => int.tryParse(s.trim()))
                    .whereType<int>()
                    .toList()
                : <int>[];
        displayValue = List.generate(
          ids.length,
          (i) => {
            'id': ids[i],
            'title': i < labels.length ? labels[i] : 'Item ${ids[i]}',
          },
        );
      } else if (_isLookup(p)) {
        final labels = _dirtyLookupLabels[p.id] ?? const <String>[];
        final id = int.tryParse(v.toString());
        displayValue = {
          'id': id,
          'title': labels.isNotEmpty ? labels.first : 'Item $id',
        };
      }

      // ── Optimistic update: swap the tile's value in place and feed
      //    the FutureBuilder a completed future, so no spinner flashes
      //    and the new value shows immediately.
      final updated =
          _currentProps.isEmpty
              ? _currentProps
              : _currentProps
                  .map(
                    (x) => x.id == p.id ? x.copyWith(value: displayValue) : x,
                  )
                  .toList();

      _dirty.remove(p.id);
      _dirtyLookupLabels.remove(p.id);
      _fieldCtrl[p.id]?.dispose();
      _fieldCtrl.remove(p.id);

      setState(() {
        _editingPropId = null;
        if (updated.isNotEmpty) {
          _currentProps = updated;
          _future = SynchronousFuture(updated);
        }
      });

      // Keep the AppBar / header title in sync if the user just edited Name.
      if (p.id == 0 && v.toString().trim().isNotEmpty) {
        _scheduleTitleUpdate(v.toString());
      }

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Row(
            children: [
              Icon(Icons.check_circle, color: Colors.white, size: 16),
              SizedBox(width: 8),
              Text('Saved'),
            ],
          ),
          backgroundColor: context.colors.successText,
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 2),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  String _friendlyPropLabel(_PropVm p) {
    final mapped = _propNameById[p.id];
    if (mapped != null && mapped.trim().isNotEmpty) return mapped;
    final n = p.name.trim();
    final isFallback = n.startsWith('Property ');
    if (!isFallback && n.isNotEmpty) return n;
    return 'Property (${p.id})';
  }

  String _valueToText(dynamic v) {
    if (v == null) return '';
    if (v is String) return v;
    if (v is num || v is bool) return v.toString();
    if (v is List) {
      return v.map(_valueToText).where((s) => s.trim().isNotEmpty).join(', ');
    }
    if (v is Map) {
      for (final key in const [
        'displayValue',
        'title',
        'name',
        'caption',
        'text',
        'label',
      ]) {
        final x = v[key];
        if (x is String && x.trim().isNotEmpty) return x;
        if (x is num || x is bool) return x.toString();
      }
      if (v.containsKey('value')) return _valueToText(v['value']);
      if (v.containsKey('id')) return 'ID ${v['id']}';
      return '';
    }
    return v.toString();
  }

  bool _isLookup(_PropVm p) => p.datatype == 'MFDatatypeLookup';
  bool _isMultiLookup(_PropVm p) => p.datatype == 'MFDatatypeMultiSelectLookup';
  bool _isDate(_PropVm p) => p.datatype == 'MFDatatypeDate';
  bool _isTimestamp(_PropVm p) => p.datatype == 'MFDatatypeTimestamp';
  bool _isBoolean(_PropVm p) => p.datatype == 'MFDatatypeBoolean';

  List<int> _selectedIdsForLookup(_PropVm p, {required bool isMulti}) {
    final source = _dirty[p.id]?.editedValue ?? p.value;

    int? toInt(dynamic x) {
      if (x == null) return null;
      if (x is int) return x;
      if (x is num) return x.toInt();
      if (x is String) return int.tryParse(x.trim());
      if (x is Map) {
        final id = x['id'] ?? x['itemId'] ?? x['value'];
        if (id is int) return id;
        if (id is num) return id.toInt();
        if (id is String) return int.tryParse(id.trim());
      }
      return null;
    }

    if (isMulti) {
      if (source is List<int>) return List<int>.from(source);
      if (source is List) return source.map(toInt).whereType<int>().toList();
      if (source is String && source.contains(',')) {
        return source
            .split(',')
            .map((s) => int.tryParse(s.trim()))
            .whereType<int>()
            .toList();
      }
      final one = toInt(source);
      return one == null ? <int>[] : <int>[one];
    }

    final one = toInt(source);
    return one == null ? <int>[] : <int>[one];
  }

  List<String> _selectedLabelsForLookup(_PropVm p) {
    if (_dirtyLookupLabels.containsKey(p.id)) {
      return _dirtyLookupLabels[p.id]!;
    }

    final source = _dirty[p.id]?.editedValue ?? p.value;

    if (source is int || source is List<int>) return const <String>[];

    final out = <String>[];

    void addFrom(dynamic x) {
      if (x == null) return;
      if (x is String) {
        final t = x.trim();
        if (t.isNotEmpty) out.add(t);
        return;
      }
      if (x is Map) {
        final t = (x['displayValue'] ?? x['title'] ?? x['name'])?.toString();
        if (t != null && t.trim().isNotEmpty) out.add(t.trim());
        return;
      }
      final s = x.toString().trim();
      if (s.isNotEmpty) out.add(s);
    }

    if (source is List) {
      for (final e in source) addFrom(e);
    } else {
      addFrom(source);
    }

    return out.toSet().toList();
  }

  String _lookupDisplayText(_PropVm p) {
    final source = _dirty[p.id]?.editedValue ?? p.value;
    if (source is List) {
      final titles = <String>[];
      for (final e in source) {
        if (e is Map) {
          final t = (e['title'] ?? e['name'] ?? e['displayValue'])?.toString();
          if (t != null && t.trim().isNotEmpty) titles.add(t.trim());
        } else {
          final t = e.toString().trim();
          if (t.isNotEmpty) titles.add(t);
        }
      }
      return titles.join(', ');
    }
    return _valueToText(source);
  }

  void _scheduleTitleUpdate(String newTitle) {
    if (!mounted) return;
    if (newTitle.trim().isEmpty) return;
    if (newTitle == _title) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (newTitle == _title) return;
      setState(() => _title = newTitle);
    });
  }

  void _maybeUpdateTitleFromProps(List<_PropVm> vms) {
    final byId = {for (final p in vms) p.id: p};
    String? candidate;
    if (byId.containsKey(0)) {
      final t = _valueToText(byId[0]!.value).trim();
      if (t.isNotEmpty) candidate = t;
    }
    candidate ??= vms
        .where(
          (p) =>
              p.datatype == 'MFDatatypeText' ||
              p.datatype == 'MFDatatypeMultiLineText',
        )
        .map((p) => _valueToText(p.value).trim())
        .firstWhere((s) => s.isNotEmpty, orElse: () => '');
    if (candidate.trim().isNotEmpty) _scheduleTitleUpdate(candidate);
  }

  Widget _buildBreadcrumbs() {
    final segments = <BreadcrumbSegment>[
      BreadcrumbSegment(
        label: 'Home',
        icon: Icons.home_rounded,
        onTap: () => Navigator.popUntil(context, (route) => route.isFirst),
      ),
    ];
    if (widget.parentViewName != null) {
      segments.add(
        BreadcrumbSegment(
          label: widget.parentViewName!,
          onTap: () {
            if (widget.groupingName != null) {
              Navigator.pop(context);
              Navigator.pop(context);
            } else {
              Navigator.pop(context);
            }
          },
        ),
      );
    }
    if (widget.groupingName != null) {
      segments.add(
        BreadcrumbSegment(
          label: widget.groupingName!,
          onTap: () => Navigator.pop(context),
        ),
      );
    }
    final objTitle = _title.isEmpty ? widget.obj.title : _title;
    final displayTitle =
        objTitle.length > 30 ? '${objTitle.substring(0, 30)}...' : objTitle;
    segments.add(BreadcrumbSegment(label: displayTitle));
    return BreadcrumbBar(segments: segments);
  }

  Future<List<_PropVm>> _loadProps() async {
    final svc = context.read<MFilesService>();
    await svc.fetchClassProperties(widget.obj.objectTypeId, widget.obj.classId);

    _propNameById
      ..clear()
      ..addAll({0: 'Name or title', 100: 'Class'})
      ..addEntries(svc.classProperties.map((p) => MapEntry(p.id, p.title)));

    final displayIdInt = int.tryParse(widget.obj.displayId) ?? widget.obj.id;
    debugPrint(
      'fetchObjectViewProps → '
      'id=${widget.obj.id} '
      'displayId=${widget.obj.displayId} '
      'classId=${widget.obj.classId} '
      'objectTypeId=${widget.obj.objectTypeId} '
      'title=${widget.obj.title}',
    );
    final raw = await svc.fetchObjectViewProps(
      objectId: displayIdInt,
      objectTypeId: widget.obj.objectTypeId,
    );

    // Allow-list is now derived from what the server actually returned for
    // this object — same approach as ObjectInfoDropdown — instead of
    // classProperties.isHidden/isAutomatic, which was silently hiding fields
    // the dropdown shows fine.
    _allowedMetaPropIds
      ..clear()
      ..addAll(
        raw.map((m) {
          final id =
              (m['id'] as num?)?.toInt() ??
              (m['propId'] as num?)?.toInt() ??
              (m['propertyId'] as num?)?.toInt();
          return id;
        }).whereType<int>(),
      )
      ..add(0)
      ..removeAll(_excludeMetaPropIds);

    for (final m in raw) {
      final int? id =
          (m['id'] as num?)?.toInt() ??
          (m['propId'] as num?)?.toInt() ??
          (m['propertyId'] as num?)?.toInt();
      if (id == null) continue;
      final candidate =
          (m['propName'] as String?) ??
          (m['propertyName'] as String?) ??
          (m['name'] as String?) ??
          (m['title'] as String?);
      if (candidate == null) continue;
      final trimmed = candidate.trim();
      if (trimmed.isEmpty || trimmed.startsWith('Property ')) continue;
      _propNameById[id] = trimmed;
    }

    final vms = raw.map(_PropVm.fromJsonLoose).toList();

    _maybeUpdateTitleFromProps(vms);

    debugPrint('classProperties count: ${svc.classProperties.length}');
    debugPrint('allowedMetaPropIds: $_allowedMetaPropIds');
    debugPrint('raw props count: ${raw.length}');
    debugPrint(
      'raw prop IDs: ${raw.map((m) => m['id'] ?? m['propId']).toList()}',
    );

    const checkIds = {20, 21, 23, 25, 38, 81, 100};
    for (final m in raw) {
      final id = (m['id'] as num?)?.toInt() ?? (m['propId'] as num?)?.toInt();
      if (id != null && checkIds.contains(id)) {
        debugPrint(
          '🔎 system prop check: id=$id '
          'title="${m['title'] ?? m['propName'] ?? m['name']}" '
          'alias="${m['alias']}"',
        );
      }
    }

    return vms;
  }

  Future<List<ObjectFile>> _loadFiles() async {
    final svc = context.read<MFilesService>();
    return svc.fetchObjectFiles(
      objectId: widget.obj.id,
      objectTypeId: widget.obj.objectTypeId,
    );
  }

  Future<WorkflowInfo?> _loadWorkflow() async {
    final svc = context.read<MFilesService>();
    final info = await svc.getObjectWorkflowState(
      objectTypeId: widget.obj.objectTypeId,
      objectId: widget.obj.id,
    );
    if (info == null) {
      _selectedNextStateId = null;
      return null;
    }
    if (mounted) {
      setState(() {
        _selectedNextStateId =
            info.nextStates.isNotEmpty ? info.nextStates.first.id : null;
      });
    }
    return info;
  }

  // ── Show a dialog with the object's automatic permissions ──────────────────
  void _showPermissionsSheet() {
    final svc = context.read<MFilesService>();

    // 👇 ADD THIS DEBUG PRINT
    debugPrint('=== PERMISSIONS DEBUG ===');
    debugPrint('My User ID: ${svc.mfilesUserId}');
    debugPrint('Entries received: ${widget.obj.permissionEntries.length}');
    for (final e in widget.obj.permissionEntries) {
      debugPrint(' -> User ${e.userId} (${e.displayName})');
    }
    debugPrint('=========================');

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder:
          (_) => _PermissionsSheet(
            title: _title.isEmpty ? widget.obj.title : _title,
            objectTypeName: widget.obj.objectTypeName,
            className: widget.obj.classTypeName,
            myPermission: widget.obj.userPermission,
            allEntries: widget.obj.permissionEntries, // Requires Step 2
            currentUserId: svc.mfilesUserId,
            myFullName: svc.fullname ?? svc.username,
          ),
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // e-SIGN ─ SEND FOR SIGNING DIALOG
  // ─────────────────────────────────────────────────────────────────────────
  Future<void> _showSendForSigningDialog(ObjectFile file) async {
    final alreadySent = _sentSigneesByFile[file.fileId] ?? const <String>{};

    // DSS only allows one active signing request per file. Once a signee
    // has been sent the document and their signature is pending, the
    // backend rejects any further DSSPostObjectFile calls for that file
    // (400 "Server could not post"). Block "add another signee" at the
    // source instead of letting the user hit that error.
    if (alreadySent.isNotEmpty) {
      await showDialog(
        context: context,
        builder:
            (ctx) => AlertDialog(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
              ),
              backgroundColor: context.colors.surfaceElevated,
              title: const Text(
                'Signing already in progress',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
              ),
              content: Text(
                'This file has already been sent for signing and is waiting on '
                '${alreadySent.length == 1 ? 'a signature' : 'signatures'} from '
                '${alreadySent.join(', ')}.\n\n'
                'Additional signees cannot be added once sending has started. '
                'To send to multiple people, include all their emails the first '
                'time you send for signing.',
                style: TextStyle(
                  color: context.colors.textSecondary,
                  fontSize: 13.5,
                  height: 1.4,
                ),
              ),
              actions: [
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: context.colors.brand,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                    elevation: 0,
                  ),
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('Got it'),
                ),
              ],
            ),
      );
      return;
    }

    await showDialog(
      context: context,
      builder:
          (_) => _SendForSigningDialog(
            file: file,
            alreadySent: _sentSigneesByFile[file.fileId] ?? const <String>{},
            onSend: (emails) => _sendForSigning(file: file, emails: emails),
          ),
    );
  }

  Future<void> _sendForSigning({
    required ObjectFile file,
    required List<String> emails,
  }) async {
    final svc = context.read<MFilesService>();
    final displayIdInt = int.tryParse(widget.obj.displayId) ?? widget.obj.id;
    try {
      for (final email in emails) {
        await svc.dssPostObjectFile(
          objectId: displayIdInt,
          classId: widget.obj.classId,
          fileId: file.fileId,
          versionId: file.fileVersion,
          vaultGuid: svc.vaultGuidWithBraces,
          signerEmail: email,
        );
      }

      _sentSigneesByFile
          .putIfAbsent(file.fileId, () => {})
          .addAll(emails.map((e) => e.trim().toLowerCase()));

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Row(
            children: [
              const Icon(Icons.check_circle, color: Colors.white, size: 18),
              const SizedBox(width: 8),
              Text(
                'Sent for signing to ${emails.length} signee${emails.length == 1 ? '' : 's'}',
              ),
            ],
          ),
          backgroundColor: context.colors.successText,
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
        ),
      );

      await _refreshAll(clearDirty: false);
    } catch (e) {
      if (!mounted) return;
      final msg =
          e.toString().contains('Send for signing failed.')
              ? 'This item has been checked out and cannot be signed until it is checked back in.'
              : 'Failed to send: $e';
      SnackbarHelper.showError(context, msg);
    }
  }

  Future<void> _selfSign(ObjectFile file) async {
    final alreadySent = _sentSigneesByFile[file.fileId] ?? const <String>{};

    // Same DSS constraint as sending to others: only one active signing
    // request per file. If a send-for-signing is already pending, self-sign
    // will also be rejected with the same 400 "Server could not post."
    if (alreadySent.isNotEmpty) {
      await showDialog(
        context: context,
        builder:
            (ctx) => AlertDialog(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
              ),
              backgroundColor: context.colors.surfaceElevated,
              title: const Text(
                'Signing already in progress',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
              ),
              content: Text(
                'This file is already waiting on '
                '${alreadySent.length == 1 ? 'a signature' : 'signatures'} from '
                '${alreadySent.join(', ')} and cannot be signed by anyone else '
                'until that request is completed or cancelled.',
                style: TextStyle(
                  color: context.colors.textSecondary,
                  fontSize: 13.5,
                  height: 1.4,
                ),
              ),
              actions: [
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: context.colors.brand,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                    elevation: 0,
                  ),
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('Got it'),
                ),
              ],
            ),
      );

      if (mounted) await _refreshAll(clearDirty: false);

      return;
    }

    final svc = context.read<MFilesService>();
    final displayIdInt = int.tryParse(widget.obj.displayId) ?? widget.obj.id;
    final userEmail = svc.userEmail ?? svc.username ?? '';

    setState(() => _eSigning = true);
    try {
      final signingUrl = await svc.dssSelfSign(
        objectId: displayIdInt,
        classId: widget.obj.classId,
        fileId: file.fileId,
        versionId: file.fileVersion,
        vaultGuid: svc.vaultGuidWithBraces,
        signerEmail: userEmail,
        userId: svc.mfilesUserId ?? 0,
      );

      if (!mounted) return;
      setState(() => _eSigning = false);

      await Navigator.push<bool>(
        context,
        MaterialPageRoute(
          builder: (_) => DssSigningScreen(signingUrl: signingUrl),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _eSigning = false);
      final msg =
          e.toString().contains('Self sign failed.')
              ? 'This item has been checked out and cannot be self-signed right now.'
              : 'Signing failed: $e';
      SnackbarHelper.showError(context, msg);
    }
  }

  // ─────────────────────────────────────────────────────────────────────────
  // WORKFLOW CARD HELPERS
  // ─────────────────────────────────────────────────────────────────────────
  Widget _descriptionBox({required String desc, required bool isAssignedToMe}) {
    final c = context.colors;

    if (isAssignedToMe) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            margin: const EdgeInsets.only(bottom: 6),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: c.warningSurface,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: c.warningBorder),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.person_pin_outlined, size: 11, color: c.warningText),
                const SizedBox(width: 4),
                Text(
                  'Assigned to you',
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: c.warningText,
                    letterSpacing: 0.3,
                  ),
                ),
              ],
            ),
          ),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: c.warningSurface,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: c.warningBorder.withOpacity(0.5)),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.assignment_ind_outlined,
                  size: 15,
                  color: c.warningText,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    desc,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: c.warningText,
                      height: 1.5,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: c.brandTint,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: c.brand.withOpacity(0.15)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.info_outline, size: 15, color: c.textSecondary),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              desc,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w500,
                color: c.textPrimary,
                height: 1.5,
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // ASSIGNMENT APPROVAL HELPERS
  // ─────────────────────────────────────────────────────────────────────────

  List<int> _assignedUserIds(List<_PropVm> props) {
    final candidates =
        props.where((p) {
          final n = (_propNameById[p.id] ?? p.name).toLowerCase();
          return n.contains('assign') &&
              (p.datatype == 'MFDatatypeMultiSelectLookup' ||
                  p.datatype == 'MFDatatypeLookup');
        }).toList();

    int? toInt(dynamic x) {
      if (x is int) return x;
      if (x is num) return x.toInt();
      if (x is String) return int.tryParse(x.trim());
      if (x is Map) {
        final id = x['id'] ?? x['itemId'] ?? x['value'];
        if (id is int) return id;
        if (id is num) return id.toInt();
        if (id is String) return int.tryParse(id.trim());
      }
      return null;
    }

    final ids = <int>{};
    for (final p in candidates) {
      final source = p.value;
      if (source is List) {
        ids.addAll(source.map(toInt).whereType<int>());
      } else {
        final id = toInt(source);
        if (id != null) ids.add(id);
      }
    }
    return ids.toList();
  }

  Map<int, String> _assignedUserLabels(List<_PropVm> props) {
    final out = <int, String>{};
    final candidates =
        props.where((p) {
          final n = (_propNameById[p.id] ?? p.name).toLowerCase();
          return n.contains('assign') &&
              (p.datatype == 'MFDatatypeMultiSelectLookup' ||
                  p.datatype == 'MFDatatypeLookup');
        }).toList();

    void addFromMap(dynamic x) {
      if (x is! Map) return;
      final rawId = x['id'] ?? x['itemId'] ?? x['value'];
      int? id;
      if (rawId is int) id = rawId;
      if (rawId is num) id = rawId.toInt();
      if (rawId is String) id = int.tryParse(rawId.trim());
      if (id == null) return;
      final label =
          (x['displayValue'] ?? x['title'] ?? x['name'])?.toString().trim() ??
          '';
      if (label.isNotEmpty) out[id] = label;
    }

    for (final p in candidates) {
      final source = p.value;
      if (source is List) {
        for (final e in source) addFromMap(e);
      } else {
        addFromMap(source);
      }
    }
    return out;
  }

  Future<void> _toggleApproval({
    required int userId,
    required bool currentlyApproved,
  }) async {
    if (_approvingUserIds.contains(userId)) return;

    setState(() => _approvingUserIds.add(userId));
    try {
      final svc = context.read<MFilesService>();
      final ok = await svc.approveAssignment(
        objectId: widget.obj.id,
        classId: widget.obj.classId,
        objectTypeId: widget.obj.objectTypeId,
        userId: userId,
        approve: !currentlyApproved,
      );

      if (!mounted) return;

      if (ok) {
        setState(() {
          if (!currentlyApproved) {
            _approvedUserIds.add(userId);
          } else {
            _approvedUserIds.remove(userId);
          }
        });

        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Row(
              children: [
                Icon(
                  !currentlyApproved ? Icons.check_circle : Icons.undo,
                  color: Colors.white,
                  size: 18,
                ),
                const SizedBox(width: 8),
                Text(
                  !currentlyApproved
                      ? 'Assignment approved'
                      : 'Approval withdrawn',
                ),
              ],
            ),
            backgroundColor:
                !currentlyApproved
                    ? context.colors.successText
                    : context.colors.warningText,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          ),
        );

        await _refreshAll();
      } else {
        SnackbarHelper.showError(
          context,
          svc.error ?? 'Failed to update approval',
        );
      }
    } finally {
      if (mounted) setState(() => _approvingUserIds.remove(userId));
    }
  }

  Widget _buildAssignmentApprovalSection(List<_PropVm> props) {
    final svc = context.read<MFilesService>();
    final int? currentUserId = svc.mfilesUserId;

    final freshIds = _assignedUserIds(props);
    final freshLabels = _assignedUserLabels(props);

    // Capture the assignee list the first time we see it, and only refresh
    // it when new assignees show up. This stops the card from flipping to
    // the "Mark as Complete" fallback once the backend clears the assignee
    // property after everyone has approved.
    if (_assignedIdsSnapshot == null || freshIds.isNotEmpty) {
      _assignedIdsSnapshot = freshIds;
      _assignedLabelsSnapshot = freshLabels;
    }

    final assignedIds = _assignedIdsSnapshot!;
    final labels = _assignedLabelsSnapshot;

    if (assignedIds.isEmpty) {
      return SizedBox(
        width: double.infinity,
        child: ElevatedButton.icon(
          onPressed:
              (_assignmentCompleted ||
                      _completingAssignment ||
                      _saving ||
                      _downloading)
                  ? null
                  : _markAssignmentComplete,
          style: ElevatedButton.styleFrom(
            backgroundColor:
                _assignmentCompleted
                    ? context.colors.successSurface
                    : context.colors.brand,
            foregroundColor:
                _assignmentCompleted
                    ? context.colors.successText
                    : Colors.white,
            disabledBackgroundColor:
                _assignmentCompleted
                    ? context.colors.successSurface
                    : context.colors.surfaceSunken,
            disabledForegroundColor:
                _assignmentCompleted
                    ? context.colors.successText
                    : context.colors.textTertiary,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
            elevation: 0,
            padding: const EdgeInsets.symmetric(vertical: 14),
          ),
          icon:
              _completingAssignment
                  ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
                    ),
                  )
                  : Icon(
                    _assignmentCompleted
                        ? Icons.check_circle
                        : Icons.check_circle_outline,
                    size: 18,
                  ),
          label: Text(
            _completingAssignment
                ? 'Completing...'
                : _assignmentCompleted
                ? 'Marked as Complete'
                : 'Mark as Complete',
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'APPROVALS',
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w800,
            color: context.colors.textSecondary,
            letterSpacing: 1.0,
          ),
        ),
        const SizedBox(height: 10),
        ...assignedIds.map((uid) {
          final isMe = uid == currentUserId;
          final isApproved = _approvedUserIds.contains(uid);
          final isBusy = _approvingUserIds.contains(uid);
          final isBusyGlobal =
              _saving ||
              _downloading ||
              _completingAssignment ||
              _changingClass;

          final rawLabel = labels[uid] ?? 'User $uid';
          final nameParts =
              rawLabel.split(' ').where((s) => s.isNotEmpty).toList();
          final initials =
              nameParts.length >= 2
                  ? '${nameParts.first[0]}${nameParts.last[0]}'.toUpperCase()
                  : rawLabel
                      .substring(0, rawLabel.length.clamp(0, 2))
                      .toUpperCase();

          return Container(
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color:
                  isApproved
                      ? context.colors.successSurface
                      : isMe
                      ? context.colors.brandTint
                      : context.colors.surfaceSunken,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color:
                    isApproved
                        ? context.colors.successBorder
                        : isMe
                        ? context.colors.brand.withOpacity(0.35)
                        : context.colors.border,
              ),
            ),
            child: Row(
              children: [
                Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color:
                        isMe
                            ? context.colors.brand
                            : context.colors.surfaceSunken,
                    shape: BoxShape.circle,
                  ),
                  child: Center(
                    child: Text(
                      initials,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color:
                            isMe ? Colors.white : context.colors.textSecondary,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              rawLabel,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color:
                                    isMe
                                        ? context.colors.brand
                                        : context.colors.textPrimary,
                              ),
                            ),
                          ),
                          if (isMe) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: context.colors.brandTint,
                                borderRadius: BorderRadius.circular(20),
                              ),
                              child: Text(
                                'You',
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  color: context.colors.brand,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        isApproved ? 'Approved ✓' : 'Pending approval',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w500,
                          color:
                              isApproved
                                  ? context.colors.successText
                                  : context.colors.textTertiary,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (isBusy)
                  const SizedBox(
                    width: 26,
                    height: 26,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                else if (!isMe)
                  Icon(
                    isApproved
                        ? Icons.check_circle
                        : Icons.radio_button_unchecked,
                    size: 24,
                    color:
                        isApproved
                            ? context.colors.successText
                            : context.colors.textTertiary,
                  )
                else
                  Tooltip(
                    message:
                        isApproved ? 'Withdraw approval' : 'Approve assignment',
                    child: GestureDetector(
                      onTap:
                          isBusyGlobal
                              ? null
                              : () => _toggleApproval(
                                userId: uid,
                                currentlyApproved: isApproved,
                              ),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 200),
                        width: 28,
                        height: 28,
                        decoration: BoxDecoration(
                          color:
                              isApproved
                                  ? context.colors.successText
                                  : context.colors.surfaceElevated,
                          shape: BoxShape.circle,
                          border: Border.all(
                            color:
                                isBusyGlobal
                                    ? context.colors.textTertiary
                                    : isApproved
                                    ? context.colors.successText
                                    : context.colors.brand,
                            width: 2,
                          ),
                          boxShadow:
                              isMe && !isApproved
                                  ? [
                                    BoxShadow(
                                      color: context.colors.brand.withOpacity(
                                        0.2,
                                      ),
                                      blurRadius: 6,
                                      offset: const Offset(0, 2),
                                    ),
                                  ]
                                  : null,
                        ),
                        child:
                            isApproved
                                ? const Icon(
                                  Icons.check,
                                  size: 16,
                                  color: Colors.white,
                                )
                                : null,
                      ),
                    ),
                  ),
              ],
            ),
          );
        }),
      ],
    );
  }

  Future<List<WorkflowOption>> _loadWorkflowsForThisObject() async {
    final svc = context.read<MFilesService>();
    return svc.fetchWorkflowsForObjectTypeClass(
      objectTypeId: widget.obj.objectTypeId,
      classTypeId: widget.obj.classId,
    );
  }

  Widget _assignWorkflowCard() {
    final canInteract =
        !_assigningWorkflow &&
        !_saving &&
        !_downloading &&
        !_changingWorkflow &&
        !_changingClass;

    return Container(
      decoration: BoxDecoration(
        color: context.colors.surfaceElevated,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: context.colors.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // ── Card header (unchanged) ──────────────────────────────────────
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: context.colors.brandTint,
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(12),
              ),
              border: Border(bottom: BorderSide(color: context.colors.divider)),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.account_tree_outlined,
                  size: 16,
                  color: context.colors.brand,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    'Workflow',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: context.colors.brand,
                    ),
                  ),
                ),
                if (_assigningWorkflow)
                  const SizedBox(
                    height: 16,
                    width: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
              ],
            ),
          ),

          Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // ── Assign section ────────────────────────────────────────
                Row(
                  children: [
                    Icon(
                      Icons.add_circle_outline_rounded,
                      size: 14,
                      color: context.colors.brand,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      'ASSIGN WORKFLOW',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        color: context.colors.brand,
                        letterSpacing: 0.8,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),

                FutureBuilder<List<WorkflowOption>>(
                  future: _workflowsFuture,
                  builder: (context, snap) {
                    if (snap.connectionState == ConnectionState.waiting) {
                      return const Padding(
                        padding: EdgeInsets.symmetric(vertical: 8),
                        child: LinearProgressIndicator(minHeight: 2),
                      );
                    }
                    if (snap.hasError) {
                      return Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: context.colors.warningSurface,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: context.colors.warningBorder,
                          ),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.error_outline_rounded,
                              size: 15,
                              color: context.colors.warningText,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                "Couldn't load workflows. Pull to refresh or try again.",
                                style: TextStyle(
                                  fontSize: 13,
                                  color: context.colors.warningText,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                    }
                    final workflows = snap.data ?? [];
                    if (workflows.isEmpty) {
                      return Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: context.colors.surfaceSunken,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: context.colors.border),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.info_outline_rounded,
                              size: 15,
                              color: context.colors.textTertiary,
                            ),
                            const SizedBox(width: 8),
                            Text(
                              "No workflow available for this item",
                              style: TextStyle(
                                fontSize: 13,
                                color: context.colors.textSecondary,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ],
                        ),
                      );
                    }
                    _selectedWorkflowId ??= workflows.first.id;

                    // ── Nested: derive states for the selected workflow ──────
                    return FutureBuilder<List<VaultWorkflowDefinition>>(
                      future: _vaultWorkflowsFuture,
                      builder: (context, defSnap) {
                        final defs =
                            defSnap.data ?? const <VaultWorkflowDefinition>[];
                        final selectedDef = defs.firstWhere(
                          (d) => d.workflowId == _selectedWorkflowId,
                          orElse:
                              () => VaultWorkflowDefinition(
                                workflowId: _selectedWorkflowId ?? -1,
                                workflowName: '',
                                classId: 0,
                                states: const [],
                              ),
                        );

                        // Default or reset the starting-state pick whenever the
                        // workflow selection changes or hasn't been set yet.
                        if (selectedDef.states.isNotEmpty &&
                            !selectedDef.states.any(
                              (s) => s.id == _selectedAssignStateId,
                            )) {
                          final entry = selectedDef.states.firstWhere(
                            (s) => s.isSelectable,
                            orElse: () => selectedDef.states.first,
                          );
                          WidgetsBinding.instance.addPostFrameCallback((_) {
                            if (mounted)
                              setState(() => _selectedAssignStateId = entry.id);
                          });
                        }

                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            // ── Workflow dropdown (full width now) ──────────
                            PopupMenuButton<int>(
                              enabled: canInteract,
                              tooltip: '',
                              offset: const Offset(
                                0,
                                48,
                              ), // Pushes the menu exactly below the field
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                              color:
                                  context
                                      .colors
                                      .surfaceElevated, // Light blue background from screenshot
                              elevation: 8,
                              constraints: const BoxConstraints(
                                maxHeight: 345,
                                minWidth: 345,
                              ), // Prevents full-screen takeover
                              onSelected:
                                  (v) => setState(() {
                                    _selectedWorkflowId = v;
                                    _selectedAssignStateId = null;
                                  }),
                              itemBuilder: (context) {
                                return workflows.map((w) {
                                  final isSelected =
                                      w.id == _selectedWorkflowId;
                                  return PopupMenuItem<int>(
                                    value: w.id,
                                    height: 44,
                                    child: Container(
                                      width: double.infinity,
                                      padding: const EdgeInsets.symmetric(
                                        vertical: 6,
                                        horizontal: 8,
                                      ),
                                      decoration: BoxDecoration(
                                        color:
                                            isSelected
                                                ? context.colors.brandTintStrong
                                                : Colors
                                                    .transparent, // Grey highlight for selected item
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: Text(
                                        w.title,
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          fontWeight:
                                              isSelected
                                                  ? FontWeight.w700
                                                  : FontWeight.w500,
                                          color:
                                              isSelected
                                                  ? context.colors.brand
                                                  : context.colors.textPrimary,
                                        ),
                                      ),
                                    ),
                                  );
                                }).toList();
                              },
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 12,
                                ),
                                decoration: BoxDecoration(
                                  color:
                                      canInteract
                                          ? context.colors.inputFill
                                          : context.colors.surfaceSunken,
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                    color: context.colors.border,
                                  ),
                                ),
                                child: Row(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: [
                                    Expanded(
                                      child: Text(
                                        workflows
                                            .firstWhere(
                                              (w) =>
                                                  w.id == _selectedWorkflowId,
                                              orElse: () => workflows.first,
                                            )
                                            .title,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w500,
                                          color: context.colors.textPrimary,
                                        ),
                                      ),
                                    ),
                                    Icon(
                                      Icons.keyboard_arrow_down_rounded,
                                      color: context.colors.textSecondary,
                                      size: 20,
                                    ),
                                  ],
                                ),
                              ),
                            ),

                            // ── Starting state dropdown (new) ────────────────
                            if (selectedDef.states.isNotEmpty) ...[
                              const SizedBox(height: 10),
                              Row(
                                children: [
                                  Icon(
                                    Icons.flag_outlined,
                                    size: 14,
                                    color: context.colors.brand,
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    'STATE',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w800,
                                      color: context.colors.brand,
                                      letterSpacing: 0.8,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 10),
                              PopupMenuButton<int>(
                                enabled: canInteract,
                                tooltip: '',
                                offset: const Offset(0, 48),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                color: const Color(0xFFEAF3FF),
                                elevation: 8,
                                constraints: const BoxConstraints(
                                  maxHeight: 340,
                                  minWidth: 345,
                                ),
                                onSelected:
                                    (v) => setState(
                                      () => _selectedAssignStateId = v,
                                    ),
                                itemBuilder: (context) {
                                  return selectedDef.states
                                      .where((s) => s.isSelectable)
                                      .map((s) {
                                        final isSelected =
                                            s.id == _selectedAssignStateId;
                                        return PopupMenuItem<int>(
                                          value: s.id,
                                          height: 44,
                                          child: Container(
                                            width: double.infinity,
                                            padding: const EdgeInsets.symmetric(
                                              vertical: 6,
                                              horizontal: 8,
                                            ),
                                            decoration: BoxDecoration(
                                              color:
                                                  isSelected
                                                      ? context
                                                          .colors
                                                          .brandTintStrong
                                                      : Colors.transparent,
                                              borderRadius:
                                                  BorderRadius.circular(6),
                                            ),
                                            child: Text(
                                              s.name,
                                              style: TextStyle(
                                                fontSize: 13.5,
                                                fontWeight:
                                                    isSelected
                                                        ? FontWeight.w700
                                                        : FontWeight.w500,
                                                color:
                                                    isSelected
                                                        ? context.colors.brand
                                                        : context
                                                            .colors
                                                            .textPrimary,
                                              ),
                                            ),
                                          ),
                                        );
                                      })
                                      .toList();
                                },
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 12,
                                  ),
                                  decoration: BoxDecoration(
                                    color:
                                        canInteract
                                            ? context.colors.inputFill
                                            : context.colors.surfaceSunken,
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(
                                      color: context.colors.border,
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisAlignment:
                                        MainAxisAlignment.spaceBetween,
                                    children: [
                                      Expanded(
                                        child: Text(
                                          selectedDef.states
                                              .firstWhere(
                                                (s) =>
                                                    s.id ==
                                                    _selectedAssignStateId,
                                                orElse:
                                                    () => selectedDef.states
                                                        .firstWhere(
                                                          (s) => s.isSelectable,
                                                          orElse:
                                                              () =>
                                                                  selectedDef
                                                                      .states
                                                                      .first,
                                                        ),
                                              )
                                              .name,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 13.5,
                                            fontWeight: FontWeight.w500,
                                            color: context.colors.textPrimary,
                                          ),
                                        ),
                                      ),
                                      Icon(
                                        Icons.keyboard_arrow_down_rounded,
                                        color: context.colors.textSecondary,
                                        size: 20,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],

                            // ── Assign button ────────────────────────────────
                            const SizedBox(height: 10),
                            SizedBox(
                              width: double.infinity,
                              height: 44,
                              child: ElevatedButton(
                                onPressed:
                                    (!canInteract ||
                                            _selectedWorkflowId == null ||
                                            _selectedAssignStateId == null)
                                        ? null
                                        : () async {
                                          if (_isCheckedOut) {
                                            SnackbarHelper.showWarning(
                                              context,
                                              'Check this item in before assigning a workflow.',
                                            );
                                            return;
                                          }
                                          setState(
                                            () => _assigningWorkflow = true,
                                          );
                                          try {
                                            final workflowId =
                                                _selectedWorkflowId!;
                                            final initialStateId =
                                                _selectedAssignStateId;
                                            if (initialStateId == null) {
                                              throw Exception(
                                                'Select a starting state before assigning.',
                                              );
                                            }
                                            final svc =
                                                context.read<MFilesService>();
                                            final ok = await svc
                                                .setObjectWorkflowState(
                                                  objectTypeId:
                                                      widget.obj.objectTypeId,
                                                  objectId: widget.obj.id,
                                                  workflowId: workflowId,
                                                  stateId: initialStateId,
                                                );
                                            if (!ok) {
                                              throw Exception(
                                                svc.error ?? 'Unknown',
                                              );
                                            }
                                            if (!mounted) return;

                                            await _refreshAll();
                                          } catch (e) {
                                            if (!mounted) return;
                                            SnackbarHelper.showError(
                                              context,
                                              e,
                                            );
                                          } finally {
                                            if (mounted) {
                                              setState(
                                                () =>
                                                    _assigningWorkflow = false,
                                              );
                                            }
                                          }
                                        },
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: context.colors.brand,
                                  foregroundColor: Colors.white,
                                  disabledBackgroundColor:
                                      context.colors.surfaceSunken,
                                  disabledForegroundColor:
                                      context.colors.textTertiary,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  elevation: 0,
                                ),
                                child: const Text(
                                  'Assign',
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        );
                      },
                    );
                  },
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// ────────────────────────── MAKE COPY ────────────────────────────────────
  Future<void> _makeCopy() async {
    final svc = context.read<MFilesService>();

    final objectType =
        svc.objectTypes
            .where((t) => t.id == widget.obj.objectTypeId)
            .firstOrNull;
    if (objectType == null) {
      SnackbarHelper.showWarning(
        context,
        'Object type unavailable — please refresh',
      );
      return;
    }

    // ── Block the details body while we fetch props for the copy form.
    setState(() => _preparingCopy = true);

    try {
      await svc.fetchClassProperties(
        widget.obj.objectTypeId,
        widget.obj.classId,
      );

      final displayIdInt = int.tryParse(widget.obj.displayId) ?? widget.obj.id;
      List<Map<String, dynamic>>? srcProps;
      try {
        srcProps = await svc.fetchObjectViewProps(
          objectId: displayIdInt,
          objectTypeId: widget.obj.objectTypeId,
        );
      } catch (e) {
        debugPrint('⚠️ Make-a-copy: could not preload source props: $e');
      }

      if (!mounted) return;

      await Navigator.push(
        context,
        MaterialPageRoute(
          builder:
              (_) => DynamicFormScreen(
                objectType: objectType,
                copyFrom: widget.obj,
                copyFromPrefetchedProps: srcProps,
              ),
        ),
      );
    } finally {
      // Clear the flag whether we succeeded, failed, or the user
      // navigated away mid-fetch. Never leave the screen stuck on the loader.
      if (mounted) setState(() => _preparingCopy = false);
    }
  }

  /// ────────────────────────── CHANGE CLASS ─────────────────────────────────
  Future<void> _openClassPicker(ViewObject obj) async {
    final svc = context.read<MFilesService>();
    setState(() => _changingClass = true);

    try {
      // Reusing the same fetch mechanism as DynamicFormScreen
      await svc.fetchObjectClasses(obj.objectTypeId);

      if (!mounted) return;

      final typeId = obj.objectTypeId;
      final flat =
          svc.objectClasses.where((c) => c.objectTypeId == typeId).toList();

      // Filter out the CURRENT class from all available options
      final options = flat.where((c) => c.id != obj.classId).toList();

      if (options.isEmpty) {
        SnackbarHelper.showWarning(context, 'No other classes available.');
        return;
      }

      final ungroupedRaw = svc.getUngroupedClassesForType(typeId);
      final groupedRaw = svc.getClassGroupsForType(typeId);

      // Filter the current class out of ungrouped and grouped lists
      final ungrouped = ungroupedRaw.where((c) => c.id != obj.classId).toList();

      final grouped =
          groupedRaw
              .map((g) {
                final filteredMembers =
                    g.members.where((c) => c.id != obj.classId).toList();
                return (group: g, members: filteredMembers);
              })
              .where((x) => x.members.isNotEmpty)
              .toList();

      final picked = await showGroupedPickerSheet<ObjectClass>(
        context,
        title: 'Select New Class',
        headerIcon: Icons.category_outlined,
        selected: null, // No current selection since we are changing it
        isSame: (a, b) => a.id == b.id,
        labelOf: (c) => c.displayName,
        groups:
            (ungrouped.isEmpty && grouped.isEmpty)
                ? [PickerGroup(items: options)] // defensive fallback
                : [
                  if (ungrouped.isNotEmpty)
                    PickerGroup(
                      title: grouped.isEmpty ? null : 'General',
                      icon: Icons.folder_open_rounded,
                      items: ungrouped,
                      initiallyOpen: true,
                    ),
                  for (final g in grouped)
                    PickerGroup(
                      title: g.group.classGroupName,
                      items: g.members,
                    ),
                ],
      );

      if (picked == null || !mounted) return;

      final proceed = await _confirmClassChange(
        oldClass: obj.classTypeName,
        newClass: picked.displayName,
      );
      if (proceed != true || !mounted) return;

      await _routeToClassChangeForm(obj, picked);
    } finally {
      if (mounted) setState(() => _changingClass = false);
    }
  }

  /// ────────────────────────── CONFIRM CLASS CHANGE ─────────────────────────
  Future<bool?> _confirmClassChange({
    required String oldClass,
    required String newClass,
  }) {
    final c = context.colors;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    // Deep brand blue that keeps white text readable in both modes.
    // In light mode this is your existing AppColors.primary look.
    final headerColor = isDark ? const Color(0xFF1E3A8A) : c.brand;

    return showDialog<bool>(
      context: context,
      builder:
          (ctx) => Dialog(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
              side: isDark ? BorderSide(color: c.border) : BorderSide.none,
            ),
            backgroundColor: c.surfaceElevated,
            surfaceTintColor: Colors.transparent,
            insetPadding: const EdgeInsets.symmetric(
              horizontal: 20,
              vertical: 24,
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // ── Header ──
                Container(
                  padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
                  color: headerColor,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(
                            Icons.warning_rounded,
                            color: Color(0xFFFFC107),
                            size: 22,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Change class to "$newClass"?',
                              style: const TextStyle(
                                fontSize: 17,
                                fontWeight: FontWeight.w700,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        'Reclassifying from "$oldClass"',
                        style: const TextStyle(
                          fontSize: 12.5,
                          color: Colors.white70,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),

                // ── Body ──
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Please review the following before proceeding:',
                        style: TextStyle(
                          fontSize: 13.5,
                          height: 1.4,
                          color: c.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 16),
                      _bullet('File and version history are preserved.'),
                      _bullet(
                        'Properties unique to "$oldClass" will be cleared.',
                      ),
                      _bullet('New required fields must be completed.'),
                      _bullet('The current workflow may be detached.'),
                    ],
                  ),
                ),

                // ── Footer ──
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                  child: Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          onPressed: () => Navigator.pop(ctx, false),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: c.textPrimary,
                            side: BorderSide(color: c.border),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                            padding: const EdgeInsets.symmetric(vertical: 14),
                          ),
                          child: const Text(
                            'Cancel',
                            style: TextStyle(
                              fontWeight: FontWeight.w600,
                              fontSize: 14,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: ElevatedButton(
                          style: ElevatedButton.styleFrom(
                            // Same deep blue as the header so the dialog feels cohesive
                            backgroundColor: headerColor,
                            foregroundColor: Colors.white,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                            elevation: 0,
                            padding: const EdgeInsets.symmetric(vertical: 14),
                          ),
                          onPressed: () => Navigator.pop(ctx, true),
                          child: const Text(
                            'Continue',
                            style: TextStyle(
                              fontWeight: FontWeight.w700,
                              fontSize: 14,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
    );
  }

  // ── Updated Bullet Widget with Color Parameters ─────────────────
  Widget _bullet(
    String text, {
    IconData icon = Icons.info_outline_rounded,
    Color? iconColor,
    Color? bgColor,
  }) {
    final c = context.colors;
    final fg = iconColor ?? c.brand;
    final bg = bgColor ?? c.brand.withOpacity(0.18);

    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 22,
            height: 22,
            decoration: BoxDecoration(shape: BoxShape.circle, color: bg),
            child: Icon(icon, size: 14, color: fg),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                text,
                style: TextStyle(
                  fontSize: 13.5,
                  color: c.textPrimary,
                  height: 1.4,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _routeToClassChangeForm(
    ViewObject obj,
    ObjectClass target,
  ) async {
    final svc = context.read<MFilesService>();
    final objectType =
        svc.objectTypes.where((t) => t.id == obj.objectTypeId).firstOrNull;
    if (objectType == null) return;

    // Pre-fetch the source props so the form can map them to the new class
    // instantly (and so we can pick the non-empty ones to carry over).
    final displayIdInt = int.tryParse(obj.displayId) ?? obj.id;
    List<Map<String, dynamic>>? srcProps;
    try {
      srcProps = await svc.fetchObjectViewProps(
        objectId: displayIdInt,
        objectTypeId: obj.objectTypeId,
      );
    } catch (_) {}

    if (!mounted) return;

    // ── NEW: carry over only the source props that actually hold a value,
    //    skipping the object name, the class property, and the workflow /
    //    assignment system properties.
    final carryOverProps =
        (srcProps ?? []).where((m) {
          final id =
              (m['id'] as num?)?.toInt() ??
              (m['propId'] as num?)?.toInt() ??
              (m['propertyId'] as num?)?.toInt();
          if (id != null && (_excludeMetaPropIds.contains(id) || id == 0)) {
            return false;
          }
          return _rawPropHasValue(m);
        }).toList();

    final changed = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder:
            (_) => DynamicFormScreen(
              objectType: objectType,
              classChangeFrom: obj,
              classChangeTo: target,
              classChangeFromProps: srcProps,
              // NEW: non-empty source props to append after the new class fields.
              classChangeCarryOverProps: carryOverProps,
            ),
      ),
    );

    if (!mounted) return;
    if (changed == true) {
      // Force the local UI to display the NEW class name immediately
      widget.obj.classTypeName = target.displayName;
      await _refreshAll();

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Row(
              children: [
                Icon(Icons.check_circle, color: Colors.white, size: 18),
                SizedBox(width: 8),
                Text('Class changed successfully'),
              ],
            ),
            backgroundColor: context.colors.successText,
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 5),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          ),
        );
      }
    }
  }

  Future<void> _confirmAndDelete() async {
    await showLongPressDeleteSheet(
      context,
      obj: widget.obj,
      onDeleted: () {
        if (!mounted) return;
        Navigator.pop(context, true);
      },
    );
  }

  Future<void> _markAssignmentComplete() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
            ),
            backgroundColor: context.colors.surfaceElevated,
            title: const Text(
              'Complete assignment?',
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
            ),
            content: Text(
              'Mark this assignment as complete?\nThis cannot be undone.',
              style: TextStyle(
                color: context.colors.textSecondary,
                fontSize: 14,
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(
                  'Cancel',
                  style: TextStyle(color: context.colors.textSecondary),
                ),
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: context.colors.brand,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                  elevation: 0,
                ),
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Complete'),
              ),
            ],
          ),
    );

    if (confirmed != true || !mounted) return;

    setState(() => _completingAssignment = true);
    try {
      final svc = context.read<MFilesService>();
      final ok = await svc.approveAssignment(
        objectId: widget.obj.id,
        classId: widget.obj.classId,
        objectTypeId: widget.obj.objectTypeId,
        userId: svc.mfilesUserId ?? 0,
        approve: true,
      );
      if (!mounted) return;
      if (ok) {
        setState(() => _assignmentCompleted = true);
        SnackbarHelper.showSuccess(context, 'Assignment marked as complete');

        // land fresh data before popping
        await _refreshAll();
        if (!mounted) return;
        Navigator.pop(context, true);
      } else {
        SnackbarHelper.showError(
          context,
          svc.error ?? 'Failed to complete assignment! Please try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _completingAssignment = false);
    }
  }

  String _fmt(DateTime? dt) {
    if (dt == null) return '-';
    final local = dt.toLocal();
    return '${local.year}-${local.month.toString().padLeft(2, '0')}-${local.day.toString().padLeft(2, '0')} '
        '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
  }

  /// Parses a stored date/timestamp string back to a DateTime for pre-filling
  /// the picker. Accepts ISO 8601 and yyyy-MM-dd.
  DateTime? _parseDateValue(dynamic raw) {
    if (raw == null) return null;
    final s = raw.toString().trim();
    if (s.isEmpty) return null;
    try {
      return DateTime.parse(s);
    } catch (_) {
      return null;
    }
  }

  /// Formats a DateTime as the ISO 8601 string M-Files expects.
  /// Date-only:  yyyy-MM-dd
  /// Timestamp:  yyyy-MM-ddTHH:mm:ss
  String _formatForMFiles(DateTime dt, {required bool includeTime}) {
    final y = dt.year.toString().padLeft(4, '0');
    final mo = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    if (!includeTime) return '$y-$mo-$d';
    final h = dt.hour.toString().padLeft(2, '0');
    final mi = dt.minute.toString().padLeft(2, '0');
    final s = dt.second.toString().padLeft(2, '0');
    return '$y-$mo-${d}T$h:$mi:$s';
  }

  /// Human-readable display string shown in the read-only tile.
  String _displayDate(String isoValue, {required bool includeTime}) {
    final dt = _parseDateValue(isoValue);
    if (dt == null) return isoValue;
    final local = dt.toLocal();
    final y = local.year.toString().padLeft(4, '0');
    final mo = local.month.toString().padLeft(2, '0');
    final d = local.day.toString().padLeft(2, '0');
    if (!includeTime) return '$d/$mo/$y';
    final h = local.hour.toString().padLeft(2, '0');
    final mi = local.minute.toString().padLeft(2, '0');
    return '$d/$mo/$y $h:$mi';
  }

  /// Opens the date picker (and optionally time picker), marks the field dirty,
  /// then auto-saves so the user does not need to tap Save manually.
  Future<void> _pickDate(_PropVm p, {required bool includeTime}) async {
    final rawCurrent = _dirty[p.id]?.editedValue ?? p.value;
    final initial = _parseDateValue(rawCurrent) ?? DateTime.now();

    final pickedDate = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(1900),
      lastDate: DateTime(2100),
      builder:
          (ctx, child) => Theme(
            data: Theme.of(ctx).copyWith(
              colorScheme: ColorScheme.fromSeed(
                seedColor: context.colors.brand,
                brightness: Theme.of(ctx).brightness,
              ),
            ),
            child: child!,
          ),
    );

    if (pickedDate == null || !mounted) return;

    DateTime finalDt = pickedDate;

    if (includeTime) {
      final pickedTime = await showTimePicker(
        context: context,
        initialTime: TimeOfDay(hour: initial.hour, minute: initial.minute),
        builder:
            (ctx, child) => Theme(
              data: Theme.of(ctx).copyWith(
                colorScheme: ColorScheme.fromSeed(
                  seedColor: context.colors.brand,
                  brightness: Theme.of(ctx).brightness,
                ),
              ),
              child: child!,
            ),
      );
      if (!mounted) return;
      if (pickedTime != null) {
        finalDt = DateTime(
          pickedDate.year,
          pickedDate.month,
          pickedDate.day,
          pickedTime.hour,
          pickedTime.minute,
        );
      }
    }

    final iso = _formatForMFiles(finalDt, includeTime: includeTime);
    setState(() => _dirty[p.id] = p.copyWith(editedValue: iso));
    await _saveField(p);
  }

  @override
  Widget build(BuildContext context) {
    final obj = widget.obj;
    return Scaffold(
      backgroundColor: context.colors.surface,
      appBar: AppBar(
        backgroundColor: AppColors.primary,
        foregroundColor: Colors.white,
        titleSpacing: 12,
        title: Text(
          _title.isEmpty ? obj.title : _title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 15, height: 1.2),
        ),
        actions: [
          if (_saving)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 16),
              child: Center(
                child: SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2.5,
                    valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
                  ),
                ),
              ),
            ),

          // ── TEMPORARY: smoke-test button for checkoutObject/undoCheckoutObject.
          //    Remove once the long-press multi-select menu ships this properly.
          Consumer<MFilesService>(
            builder: (context, svc, _) {
              final isCheckedOut = svc.isCheckedOutLocally(widget.obj.id);
              final busy =
                  _saving ||
                  _downloading ||
                  _changingWorkflow ||
                  _changingClass;
              return IconButton(
                tooltip: isCheckedOut ? 'Check In' : 'Check Out',
                onPressed:
                    busy
                        ? null
                        : () async {
                          final ok =
                              isCheckedOut
                                  ? await svc.undoCheckoutObject(
                                    objectId: widget.obj.id,
                                    objectTypeId: widget.obj.objectTypeId,
                                  )
                                  : await svc.checkoutObject(
                                    objectId: widget.obj.id,
                                    objectTypeId: widget.obj.objectTypeId,
                                  );
                          if (!mounted) return;
                          final err = svc.error ?? '';
                          if (ok) {
                            SnackbarHelper.showSuccess(
                              context,
                              isCheckedOut ? 'Checked in' : 'Checked out',
                            );
                          } else if (err == 'already_checked_out') {
                            SnackbarHelper.showWarning(
                              context,
                              'Already checked out — status updated',
                            );
                          } else {
                            SnackbarHelper.showError(
                              context,
                              err.isEmpty ? 'Action failed' : err,
                            );
                          }
                        },
                icon: Icon(isCheckedOut ? Icons.lock_open : Icons.lock),
              );
            },
          ),

          Consumer<MFilesService>(
            builder:
                (context, svc, _) => BatchActionsMenu(
                  onSelected: (value) async {
                    switch (value) {
                      case 'history':
                        if (svc.isCheckedOutLocally(widget.obj.id)) {
                          SnackbarHelper.showWarning(
                            context,
                            'Check in this item to view its version history.',
                          );
                          break;
                        }
                        await showVersionHistorySheet(
                          context,
                          obj: widget.obj,
                          onRolledBack: () {
                            _refreshAll();
                          },
                        );
                        break;

                      case 'copy':
                        await _makeCopy();
                        break;

                      case 'delete':
                        await _confirmAndDelete();
                        break;
                    }
                  },
                  disabledValues: {
                    // Match the list screens' guards: only single-object screens
                    // here, so history/copy are always enabled.
                    // Hide the actions the user lacks permission for.
                    if (svc.isCheckedOutLocally(widget.obj.id)) 'history',
                    if (!(widget.obj.userPermission?.readPermission ?? false))
                      'copy',
                    if (!(widget.obj.userPermission?.deletePermission ?? false))
                      'delete',
                  },
                  items: const [
                    BatchMenuAction(
                      'history',
                      Icons.history_rounded,
                      'Version History',
                    ),
                    BatchMenuAction('copy', Icons.copy_rounded, 'Make a Copy'),
                    // Delete is not in the default items list; add it explicitly here.
                    BatchMenuAction('delete', Icons.delete_outline, 'Delete'),
                  ],
                  // White icon to match the appbar foreground.
                  iconColor: Colors.white,
                ),
          ),
        ],
      ),
      body: NetworkBanner(
        child: Column(
          children: [
            _buildBreadcrumbs(),
            Expanded(
              child:
                  _preparingCopy
                      ? const _PreparingCopyLoader()
                      : FutureBuilder<List<_PropVm>>(
                        future: _future,
                        builder: (context, snap) {
                          if (snap.connectionState == ConnectionState.waiting) {
                            return const Center(
                              child: CircularProgressIndicator(),
                            );
                          }

                          // ── Error state ─────────
                          if (snap.hasError) {
                            return Padding(
                              padding: const EdgeInsets.all(16),
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.info_outline_rounded,
                                    size: 16,
                                    color: context.colors.textTertiary,
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      'Object details aren\'t available right now. Pull to refresh to try again.',
                                      style: TextStyle(
                                        fontSize: 13,
                                        color: context.colors.textSecondary,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            );
                          }

                          final props = snap.data ?? [];
                          final metaProps =
                              props
                                  .where(
                                    (p) => _allowedMetaPropIds.contains(p.id),
                                  )
                                  .toList();
                          return RefreshIndicator(
                            onRefresh: () async {
                              setState(() {
                                _future = _loadPropsTracked();
                                _filesFuture = _loadFiles();
                                _workflowFuture = _loadWorkflow();
                                _commentsFuture = _loadComments();
                                _workflowsFuture =
                                    _loadWorkflowsForThisObject();
                                _vaultWorkflowsFuture =
                                    context
                                        .read<MFilesService>()
                                        .fetchVaultWorkflowDefinitions();
                                _dirty.clear();
                                _dirtyLookupLabels.clear();
                                _editingPropId = null;
                                _approvedUserIds.clear();
                                _approvingUserIds.clear();
                                _assignedIdsSnapshot = null;
                                _selectedWorkflowId = null;
                                _selectedAssignStateId = null;
                                // Reset title so a renamed object picks up the new name from props.
                                _title = widget.obj.title;
                              });

                              // Re-sync checkout state from the server FIRST, in parallel with the
                              // other loads, so the padlock/badge update on the same refresh.
                              await Future.wait([
                                // _syncCheckoutState(), // Commented out as it's not needed in this context
                                _future,
                                _filesFuture,
                                _workflowFuture,
                                _commentsFuture,
                                _workflowsFuture,
                                _vaultWorkflowsFuture,
                              ]);

                              if (mounted) setState(() {});
                            },
                            child: Scrollbar(
                              controller: _pageScroll,
                              thickness: 6,
                              radius: const Radius.circular(3),
                              interactive: true,
                              child: ListView(
                                controller: _pageScroll,
                                keyboardDismissBehavior:
                                    ScrollViewKeyboardDismissBehavior.onDrag,
                                physics: const AlwaysScrollableScrollPhysics(),
                                padding: const EdgeInsets.fromLTRB(8, 8, 8, 18),
                                children: [
                                  // ── Header card ──────────────────────────────────
                                  FutureBuilder<List<ObjectFile>>(
                                    future: _filesFuture,
                                    builder: (context, sigSnap) {
                                      final files = sigSnap.data ?? [];
                                      return Column(
                                        children: [
                                          const SizedBox(height: 0),
                                          _headerCard(
                                            obj,
                                            firstFile:
                                                files.isNotEmpty
                                                    ? files.first
                                                    : null,
                                          ),
                                        ],
                                      );
                                    },
                                  ),
                                  const SizedBox(height: 12),

                                  // ── Metadata card ────────────────────────────────
                                  _metadataCard(metaProps),

                                  // ── Workflow card ────────────────────────────────
                                  const SizedBox(height: 12),

                                  // Inside your build method or workflow section builder:
                                  FutureBuilder<WorkflowInfo?>(
                                    future: _workflowFuture,
                                    builder: (context, snapshot) {
                                      final workflowInfo = snapshot.data;
                                      final bool hasWorkflowAssigned =
                                          workflowInfo != null &&
                                          workflowInfo.workflowId > 0;

                                      return Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          // Assign card — only while nothing is assigned yet
                                          if (!hasWorkflowAssigned)
                                            _buildWorkflowDropdown(),

                                          // Assigned card — only once the workflow is actually on the object
                                          if (hasWorkflowAssigned)
                                            _buildStateSelector(workflowInfo),
                                        ],
                                      );
                                    },
                                  ),

                                  // ── Preview card ─────────────────────────────────
                                  const SizedBox(height: 12),
                                  FutureBuilder<List<ObjectFile>>(
                                    future: _filesFuture,
                                    builder: (context, previewSnap) {
                                      final files = previewSnap.data;
                                      if (files != null &&
                                          files.isEmpty &&
                                          widget.obj.objectTypeId != 0) {
                                        return const SizedBox.shrink();
                                      }
                                      return _previewCard(obj);
                                    },
                                  ),

                                  // ── e-Signature card (separate, optional) ────────
                                  FutureBuilder<List<ObjectFile>>(
                                    future: _filesFuture,
                                    builder: (context, sigSnap) {
                                      final files = sigSnap.data ?? [];
                                      if (files.isEmpty) {
                                        return const SizedBox.shrink();
                                      }
                                      return Column(
                                        children: [
                                          const SizedBox(height: 12),
                                          _signingCard(files),
                                        ],
                                      );
                                    },
                                  ),

                                  // ── Comments card ────────────────────────────────
                                  const SizedBox(height: 12),
                                  _commentsCard(),
                                  const SizedBox(height: 32),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
            ),
          ],
        ),
      ),
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // e-SIGNATURE CARD  ── standalone, clearly optional
  // ─────────────────────────────────────────────────────────────────────────

  Widget _signingCard(List<ObjectFile> files) {
    final busy = _saving || _downloading || _changingWorkflow || _eSigning;

    ObjectFile? pdfFile;
    for (final f in files) {
      if (f.extension.trim().toLowerCase() == 'pdf') {
        pdfFile = f;
        break;
      }
    }
    final hasPdf = pdfFile != null;
    final conversionTarget =
        files.first; // offered for conversion when no PDF exists

    return Container(
      decoration: BoxDecoration(
        color: context.colors.surfaceElevated,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: context.colors.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // ── Card header (unchanged) ──
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: context.colors.brandTint,
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(12),
              ),
              border: Border(bottom: BorderSide(color: context.colors.divider)),
            ),
            child: Row(
              children: [
                Icon(Icons.draw_rounded, size: 16, color: context.colors.brand),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    'e-Sign options',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: context.colors.brand,
                    ),
                  ),
                ),
                if (_eSigning)
                  const SizedBox(
                    height: 16,
                    width: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
              ],
            ),
          ),

          Padding(
            padding: const EdgeInsets.all(12),
            child:
                hasPdf
                    ? _signingReadyBody(pdfFile, busy)
                    : _signingLockedBody(conversionTarget, busy),
          ),
        ],
      ),
    );
  }

  // Extracted from the old body — unchanged buttons, just fed `pdfFile` explicitly
  Widget _signingReadyBody(ObjectFile file, bool busy) {
    final fileName =
        file.fileTitle.trim().isEmpty ? 'this file' : file.fileTitle;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              Icons.info_outline,
              size: 13,
              color: context.colors.textTertiary,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                'Optionally sign or send "$fileName" for signing.',
                style: TextStyle(
                  fontSize: 12,
                  color: context.colors.textSecondary,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: ElevatedButton.icon(
                onPressed: busy ? null : () => _selfSign(file),
                style: ElevatedButton.styleFrom(
                  backgroundColor: context.colors.brand,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                  padding: const EdgeInsets.symmetric(vertical: 11),
                  elevation: 0,
                  textStyle: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                icon:
                    _eSigning
                        ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            valueColor: AlwaysStoppedAnimation<Color>(
                              Colors.white,
                            ),
                          ),
                        )
                        : const Icon(Icons.draw_rounded, size: 15),
                label: const Text('Sign Myself'),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: busy ? null : () => _showSendForSigningDialog(file),
                style: OutlinedButton.styleFrom(
                  foregroundColor: context.colors.brand,
                  side: BorderSide(color: context.colors.brand),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                  padding: const EdgeInsets.symmetric(vertical: 11),
                  elevation: 0,
                  textStyle: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                icon: const Icon(Icons.send_rounded, size: 15),
                label: const Text('Send for Signing'),
              ),
            ),
          ],
        ),
      ],
    );
  }

  // New — locked state shown when no PDF version exists yet
  Widget _signingLockedBody(ObjectFile conversionTarget, bool busy) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              Icons.lock_outline_rounded,
              size: 13,
              color: context.colors.textTertiary,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                'Convert this file to PDF to enable e-signing.',
                style: TextStyle(
                  fontSize: 12,
                  color: context.colors.textSecondary,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        SizedBox(
          width: double.infinity,
          child: OutlinedButton.icon(
            onPressed:
                busy ? null : () => _convertToPdf(widget.obj, conversionTarget),
            style: OutlinedButton.styleFrom(
              foregroundColor: context.colors.brand,
              side: BorderSide(color: context.colors.brand),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
              ),
              padding: const EdgeInsets.symmetric(vertical: 11),
              elevation: 0,
              textStyle: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
            icon: const Icon(Icons.picture_as_pdf_rounded, size: 15),
            label: const Text('Convert to PDF'),
          ),
        ),
      ],
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // WORKFLOW CARD WITH STATE
  // ─────────────────────────────────────────────────────────────────────────

  Widget _buildWorkflowCardWithState(WorkflowInfo info) {
    final canChange =
        info.nextStates.isNotEmpty &&
        !_changingWorkflow &&
        !_saving &&
        !_downloading &&
        !_changingClass;
    final hasDesc = info.assignmentDesc.trim().isNotEmpty;
    final isAssignedToMe = info.isAssignedToMe;

    return Container(
      decoration: BoxDecoration(
        color: context.colors.surfaceElevated,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: context.colors.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // ── Card header ─────────────────────────────────────────────────
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: context.colors.brandTint,
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(12),
              ),
              border: Border(bottom: BorderSide(color: context.colors.divider)),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.account_tree_outlined,
                  size: 16,
                  color: context.colors.brand,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    'Workflow',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: context.colors.brand,
                    ),
                  ),
                ),
                if (_changingWorkflow)
                  const SizedBox(
                    height: 16,
                    width: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
              ],
            ),
          ),

          Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // ── Workflow name ──────────────────────────────────────────
                Text(
                  info.workflowTitle,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: context.colors.textPrimary,
                  ),
                ),
                const SizedBox(height: 12),

                // ── Current state pill ─────────────────────────────────────
                Row(
                  children: [
                    Text(
                      'Current state',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: context.colors.textSecondary,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: context.colors.brandTint,
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(
                          color: context.colors.brand.withOpacity(0.3),
                        ),
                      ),
                      child: Text(
                        info.currentStateTitle,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: context.colors.brand,
                        ),
                      ),
                    ),
                  ],
                ),

                // ── Assignment description ─────────────────────────────────
                if (hasDesc) ...[
                  const SizedBox(height: 14),
                  _descriptionBox(
                    desc: info.assignmentDesc.trim(),
                    isAssignedToMe: isAssignedToMe,
                  ),
                ],

                // ── Advance to ────────────────────────────────────────────
                if (info.nextStates.isEmpty) ...[
                  const SizedBox(height: 14),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: context.colors.surfaceSunken,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: context.colors.border),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.lock_outline_rounded,
                          size: 15,
                          color: context.colors.textTertiary,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          'No further steps available',
                          style: TextStyle(
                            fontSize: 13,
                            color: context.colors.textSecondary,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ],
                    ),
                  ),
                ] else ...[
                  const SizedBox(height: 16),
                  Divider(height: 1, color: context.colors.divider),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Icon(
                        Icons.arrow_circle_right_outlined,
                        size: 14,
                        color: context.colors.brand,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        'ADVANCE TO',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w800,
                          color: context.colors.brand,
                          letterSpacing: 0.8,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(
                        child: Container(
                          decoration: BoxDecoration(
                            color: context.colors.inputFill,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: context.colors.inputBorder,
                            ),
                          ),
                          child: DropdownButtonHideUnderline(
                            child: ButtonTheme(
                              alignedDropdown: true,
                              child: DropdownButton<int>(
                                value: _selectedNextStateId,
                                isExpanded: true,
                                isDense: true,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w500,
                                  color: context.colors.textPrimary,
                                ),
                                icon: Icon(
                                  Icons.keyboard_arrow_down_rounded,
                                  color: context.colors.textSecondary,
                                  size: 20,
                                ),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 10,
                                ),
                                borderRadius: BorderRadius.circular(10),
                                dropdownColor: context.colors.surfaceElevated,
                                menuMaxHeight: 400,
                                elevation: 8,
                                items:
                                    info.nextStates
                                        .map(
                                          (s) => DropdownMenuItem<int>(
                                            value: s.id,
                                            child: Text(
                                              s.title,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 13.5,
                                                fontWeight: FontWeight.w500,
                                                color:
                                                    context.colors.textPrimary,
                                              ),
                                            ),
                                          ),
                                        )
                                        .toList(),
                                onChanged:
                                    canChange
                                        ? (v) => setState(
                                          () => _selectedNextStateId = v,
                                        )
                                        : null,
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      SizedBox(
                        height: 44,
                        child: ElevatedButton(
                          onPressed:
                              (!canChange || _selectedNextStateId == null)
                                  ? null
                                  : () async {
                                    if (_isCheckedOut) {
                                      SnackbarHelper.showWarning(
                                        context,
                                        'Check this item in before changing its workflow state.',
                                      );
                                      return;
                                    }
                                    setState(() => _changingWorkflow = true);
                                    try {
                                      final svc = context.read<MFilesService>();
                                      final ok = await svc
                                          .setObjectWorkflowState(
                                            objectTypeId:
                                                widget.obj.objectTypeId,
                                            objectId: widget.obj.id,
                                            workflowId: info.workflowId,
                                            stateId: _selectedNextStateId!,
                                          );
                                      if (!ok) {
                                        if (!mounted) return;
                                        SnackbarHelper.showError(
                                          context,
                                          svc.error ??
                                              'Workflow update failed. Please try again.',
                                        );
                                        return;
                                      }
                                      if (!mounted) return;

                                      await _refreshAll();
                                    } catch (e) {
                                      if (mounted) {
                                        SnackbarHelper.showError(context, e);
                                      }
                                    } finally {
                                      if (mounted) {
                                        setState(
                                          () => _changingWorkflow = false,
                                        );
                                      }
                                    }
                                  },
                          style: ElevatedButton.styleFrom(
                            backgroundColor: context.colors.brand,
                            foregroundColor: Colors.white,
                            disabledBackgroundColor: context.colors.brand
                                .withOpacity(0.3),
                            disabledForegroundColor:
                                context.colors.textTertiary,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                            ),
                            elevation: 0,
                            padding: const EdgeInsets.symmetric(horizontal: 20),
                          ),
                          child: const Text(
                            'Apply',
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _headerCard(ViewObject obj, {ObjectFile? firstFile}) {
    return Consumer<MFilesService>(
      builder: (context, svc, _) {
        final c = context.colors;
        final isMultiFileObj = svc.isMultiFile(
          objectTypeId: obj.objectTypeId,
          isSingleFile: obj.isSingleFile,
        );

        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
          decoration: BoxDecoration(
            color: c.surfaceElevated,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: c.divider),
          ),
          child: Column(
            children: [
              Row(
                children: [
                  (firstFile != null && !isMultiFileObj)
                      ? CheckoutBadge(
                        isCheckedOut:
                            svc.isCheckedOutLocally(obj.id) || obj.isCheckedOut,
                        checkoutUserId:
                            svc.checkoutOwnerId(obj.id) ?? obj.checkoutUserId,
                        child: FileTypeBadge(
                          extension: firstFile.extension,
                          size: 36,
                        ),
                      )
                      : CheckoutBadge(
                        isCheckedOut:
                            svc.isCheckedOutLocally(obj.id) || obj.isCheckedOut,
                        checkoutUserId:
                            svc.checkoutOwnerId(obj.id) ?? obj.checkoutUserId,
                        child: Container(
                          width: 36,
                          height: 36,
                          decoration: BoxDecoration(
                            color: c.brandTint,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Center(
                            child: Icon(
                              isMultiFileObj
                                  ? Icons.folder_copy_rounded
                                  : svc.iconForViewObject(obj),
                              size: 20,
                              color:
                                  isMultiFileObj
                                      ? const Color(0xFF4CAF50)
                                      : c.brand,
                            ),
                          ),
                        ),
                      ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      _title.isEmpty ? obj.title : _title,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        height: 1.3,
                        color: c.textPrimary,
                      ),
                    ),
                  ),
                  Material(
                    color: Colors.transparent,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(20),
                      onTap:
                          () => setState(
                            () =>
                                _headerDetailsExpanded =
                                    !_headerDetailsExpanded,
                          ),
                      child: Padding(
                        padding: const EdgeInsets.all(4),
                        child: Icon(
                          _headerDetailsExpanded
                              ? Icons.keyboard_arrow_up
                              : Icons.keyboard_arrow_down,
                          color: c.textSecondary,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '${obj.classTypeName} • ID ${obj.displayId} • v${obj.versionId}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: c.textSecondary),
                ),
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: GestureDetector(
                  onTap: _showPermissionsSheet,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: c.brandTint,
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: c.brand.withOpacity(0.25)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.lock_outline_rounded,
                          size: 13,
                          color: c.brand,
                        ),
                        const SizedBox(width: 5),
                        Text(
                          'Permissions',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: c.brand,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              AnimatedCrossFade(
                firstChild: const SizedBox.shrink(),
                secondChild: Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Column(
                    children: [
                      _kv('Object ID', obj.id.toString()),
                      _kv('Object Type', obj.objectTypeName),
                      _kv('Class', obj.classTypeName),
                      _kv('Version', obj.versionId.toString()),
                      _kv('Created', _fmt(obj.createdUtc)),
                      _kv('Last modified', _fmt(obj.lastModifiedUtc)),
                    ],
                  ),
                ),
                crossFadeState:
                    _headerDetailsExpanded
                        ? CrossFadeState.showSecond
                        : CrossFadeState.showFirst,
                duration: const Duration(milliseconds: 180),
              ),
            ],
          ),
        );
      },
    );
  }

  // ───────────────────────────────── CLASS ROW ────────────────────────────────────────
  Widget _classRow(ViewObject obj) {
    final c = context.colors;

    // Same gating precedent as _propField's `busy`, plus the guards that
    // matter for a class change: e-sign in flight or pending, workflow
    // assign mid-flight, edit permission.
    final hasPendingSigning = _sentSigneesByFile.values.any(
      (s) => s.isNotEmpty,
    );

    final busy =
        _saving ||
        _downloading ||
        _changingWorkflow ||
        _assigningWorkflow ||
        _changingClass ||
        _eSigning;

    final canChange =
        !busy &&
        !_isCheckedOut &&
        !hasPendingSigning &&
        (obj.userPermission?.editPermission ?? false);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // ── Label row + pencil (matches _readOnlyFieldWithPencil) ──────────
        Row(
          children: [
            Expanded(
              child: Text(
                'Class',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: c.textSecondary,
                ),
              ),
            ),
            if (_changingClass)
              const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            else if (canChange)
              GestureDetector(
                onTap: () => _openClassPicker(obj),
                child: Container(
                  padding: const EdgeInsets.all(6),
                  decoration: BoxDecoration(
                    color: c.brandTint,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(Icons.edit_outlined, size: 14, color: c.brand),
                ),
              )
            else
              Icon(Icons.lock_outline_rounded, size: 14, color: c.textTertiary),
          ],
        ),
        const SizedBox(height: 8),

        // ── Value tile (matches _readOnlyFieldWithPencil) ──────────────────
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
          decoration: BoxDecoration(
            color: c.surfaceSunken,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: c.border),
          ),
          child: Text(
            obj.classTypeName,
            style: TextStyle(
              fontSize: 14.5,
              fontWeight: FontWeight.w500,
              color: canChange ? c.textPrimary : c.textTertiary,
            ),
          ),
        ),
      ],
    );
  }

  Widget _metadataCard(List<_PropVm> props) {
    // Filter out workflow properties so they don't duplicate the Workflow card
    final visibleProps =
        props.where((p) => !_workflowPropIds.contains(p.id)).toList();
    final hasMore = visibleProps.length > _metaPreviewCount;
    final shownProps =
        _metadataExpanded
            ? visibleProps
            : visibleProps.take(_metaPreviewCount).toList();

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: context.colors.surfaceElevated,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: context.colors.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // ── Header ────────────────────────────────────────────────────────
          Row(
            children: [
              Icon(Icons.tune_rounded, size: 15, color: context.colors.brand),
              const SizedBox(width: 6),
              const Text(
                'Metadata',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
              ),
              const Spacer(),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: context.colors.brandTint,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Text(
                  '${props.length} fields',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: context.colors.brand,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),

          // ── NEW: Class Row ──────────────────────────────────────────
          _classRow(widget.obj),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Divider(
              height: 1,
              thickness: 1.5,
              color: context.colors.divider,
            ),
          ),

          // ── Fields (animated expand/collapse) ─────────────────────────────
          if (shownProps.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text(
                'No metadata fields to display',
                style: TextStyle(
                  fontSize: 13,
                  color: context.colors.textTertiary,
                ),
              ),
            )
          else
            AnimatedSize(
              duration: const Duration(milliseconds: 250),
              curve: Curves.easeInOut,
              alignment: Alignment.topCenter,
              child: Column(
                children: List.generate(shownProps.length * 2 - 1, (index) {
                  if (index.isOdd) {
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Divider(
                        height: 1,
                        thickness: 1.5,
                        color: context.colors.divider,
                      ),
                    );
                  }
                  return _propField(shownProps[index ~/ 2]);
                }),
              ),
            ),

          // ── Show more / less toggle ────────────────────────────────────────
          if (hasMore) ...[
            const SizedBox(height: 12),
            Divider(height: 1, color: context.colors.divider),
            const SizedBox(height: 8),
            Center(
              child: GestureDetector(
                onTap:
                    () =>
                        setState(() => _metadataExpanded = !_metadataExpanded),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: context.colors.brandTint,
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(
                      color: context.colors.brand.withOpacity(0.25),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _metadataExpanded
                            ? 'Show less'
                            : 'Show all ${visibleProps.length} fields',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: context.colors.brand,
                        ),
                      ),
                      const SizedBox(width: 6),
                      AnimatedRotation(
                        turns: _metadataExpanded ? 0.5 : 0.0,
                        duration: const Duration(milliseconds: 250),
                        child: Icon(
                          Icons.keyboard_arrow_down_rounded,
                          size: 16,
                          color: context.colors.brand,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],

          // ── Assignment approval section (always visible) ───────────────────
          if (_isAssignment) ...[
            const SizedBox(height: 16),
            Divider(height: 1, color: context.colors.divider),
            const SizedBox(height: 12),
            _buildAssignmentApprovalSection(props),
          ],
        ],
      ),
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // PREVIEW CARD  ── file list only; signing moved to _signingCard
  // ─────────────────────────────────────────────────────────────────────────

  Widget _previewCard(ViewObject obj) {
    return Container(
      decoration: BoxDecoration(
        color: context.colors.surfaceElevated,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: context.colors.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: context.colors.brandTint.withOpacity(0.04),
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(12),
              ),
              border: Border(bottom: BorderSide(color: context.colors.divider)),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.insert_drive_file_outlined,
                  size: 16,
                  color: context.colors.brand,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    'Preview file',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: context.colors.brand,
                    ),
                  ),
                ),
                if (_downloading)
                  const SizedBox(
                    height: 16,
                    width: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(12),
            child: FutureBuilder<List<ObjectFile>>(
              future: _filesFuture,
              builder: (context, snap) {
                if (snap.connectionState == ConnectionState.waiting) {
                  return const Padding(
                    padding: EdgeInsets.symmetric(vertical: 16),
                    child: Center(child: CircularProgressIndicator()),
                  );
                }
                if (snap.hasError) {
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text(
                      humanizeError(snap.error.toString()),
                      style: TextStyle(
                        fontSize: 12,
                        color: context.colors.dangerText,
                      ),
                    ),
                  );
                }

                final files = snap.data ?? [];
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (files.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 20),
                        child: Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.insert_drive_file_outlined,
                                color: context.colors.textTertiary,
                                size: 36,
                              ),
                              const SizedBox(height: 8),
                              Text(
                                'There are no files attached to this item yet.',
                                style: TextStyle(
                                  color: context.colors.textSecondary,
                                ),
                                textAlign: TextAlign.center,
                              ),
                            ],
                          ),
                        ),
                      ),
                    // ── File rows — no signing buttons here ───────────────
                    ...files.map((f) {
                      (f.extension.isEmpty ? '' : '.${f.extension}')
                          .toLowerCase();
                      return Container(
                        margin: const EdgeInsets.only(bottom: 8),
                        decoration: BoxDecoration(
                          color: context.colors.surfaceSunken,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: context.colors.border),
                        ),
                        child: Material(
                          color: Colors.transparent,
                          child: InkWell(
                            borderRadius: BorderRadius.circular(12),
                            onTap:
                                (_saving ||
                                        _downloading ||
                                        _changingWorkflow ||
                                        _changingClass)
                                    ? null
                                    : () => _previewFileInApp(obj, f),
                            child: ListTile(
                              dense: true,
                              leading: FileTypeBadge(
                                extension: f.extension,
                                size: 36,
                              ),
                              title: Text(
                                f.fileTitle.isEmpty
                                    ? 'File ${f.fileId}'
                                    : f.fileTitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              //subtitle: Text(
                              //'v${f.fileVersion}${ext.isEmpty ? '' : ' • $ext'}'),
                              trailing: PopupMenuButton<String>(
                                onSelected: (action) async {
                                  final displayIdInt = int.tryParse(
                                    obj.displayId,
                                  );
                                  if (displayIdInt == null) {
                                    if (!mounted) return;
                                    SnackbarHelper.showError(
                                      context,
                                      'Invalid object display ID: ${obj.displayId}',
                                    );
                                    return;
                                  }
                                  setState(() => _downloading = true);
                                  try {
                                    final svc = context.read<MFilesService>();
                                    if (action == 'preview') {
                                      await _previewFileInApp(obj, f);
                                    } else if (action == 'open') {
                                      await svc.downloadAndOpenFile(
                                        displayObjectId: displayIdInt,
                                        classId: obj.classId,
                                        fileId: f.fileId,
                                        fileTitle: f.fileTitle,
                                        extension: f.extension,
                                        reportGuid: f.reportGuid,
                                      );
                                    } else if (action == 'download') {
                                      final savedPath = await svc
                                          .downloadAndSaveFile(
                                            displayObjectId: displayIdInt,
                                            classId: obj.classId,
                                            fileId: f.fileId,
                                            fileTitle: f.fileTitle,
                                            extension: f.extension,
                                            reportGuid: f.reportGuid,
                                          );

                                      if (!mounted) return;
                                      ScaffoldMessenger.of(
                                        context,
                                      ).showSnackBar(
                                        SnackBar(
                                          content: Text('Saved to: $savedPath'),
                                          backgroundColor:
                                              context.colors.successText,
                                          duration: const Duration(seconds: 4),
                                        ),
                                      );
                                    } else if (action == 'convert_pdf') {
                                      _downloading = false;
                                      setState(() {});
                                      await _convertToPdf(obj, f);
                                    }
                                  } catch (e) {
                                    if (!mounted) return;
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(
                                        content: Text('Action failed: $e'),
                                        backgroundColor:
                                            context.colors.dangerText,
                                      ),
                                    );
                                  } finally {
                                    if (mounted) {
                                      setState(() => _downloading = false);
                                    }
                                  }
                                },
                                itemBuilder: (_) {
                                  final canDownload =
                                      widget
                                          .obj
                                          .userPermission
                                          ?.readPermission ??
                                      false;
                                  return [
                                    const PopupMenuItem(
                                      value: 'preview',
                                      child: Row(
                                        children: [
                                          Icon(Icons.visibility, size: 18),
                                          SizedBox(width: 12),
                                          Text('Preview'),
                                        ],
                                      ),
                                    ),
                                    const PopupMenuItem(
                                      value: 'open',
                                      child: Row(
                                        children: [
                                          Icon(Icons.open_in_new, size: 18),
                                          SizedBox(width: 12),
                                          Text('Open Externally'),
                                        ],
                                      ),
                                    ),
                                    if (canDownload)
                                      const PopupMenuItem(
                                        value: 'download',
                                        child: Row(
                                          children: [
                                            Icon(Icons.download, size: 18),
                                            SizedBox(width: 12),
                                            Text('Download'),
                                          ],
                                        ),
                                      ),

                                    // ── Only show for non-PDF files ──
                                    if (f.extension.trim().toLowerCase() !=
                                        'pdf')
                                      const PopupMenuItem(
                                        value: 'convert_pdf',
                                        child: Row(
                                          children: [
                                            Icon(
                                              Icons.picture_as_pdf_rounded,
                                              size: 18,
                                            ),
                                            SizedBox(width: 12),
                                            Text('Convert to PDF'),
                                          ],
                                        ),
                                      ),
                                  ];
                                },
                                child: const Icon(Icons.more_vert, size: 18),
                              ),
                            ),
                          ),
                        ),
                      );
                    }),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _previewFileInApp(ViewObject obj, ObjectFile f) async {
    final displayIdInt = int.tryParse(obj.displayId);
    if (displayIdInt == null) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Invalid object display ID: ${obj.displayId}'),
          backgroundColor: context.colors.dangerText,
        ),
      );
      return;
    }
    Navigator.push(
      context,
      MaterialPageRoute(
        builder:
            (_) => DocumentPreviewScreen(
              displayObjectId: displayIdInt,
              classId: obj.classId,
              fileId: f.fileId,
              fileTitle: f.fileTitle,
              extension: f.extension,
              reportGuid: f.reportGuid,
              objectTypeId: widget.obj.objectTypeId,
              canDownload: widget.obj.userPermission?.readPermission ?? false,
            ),
      ),
    );
  }

  Future<void> _convertToPdf(ViewObject obj, ObjectFile f) async {
    // Show options bottom sheet
    bool overwrite = false;
    bool separate = true;

    final confirmed = await showModalBottomSheet<bool>(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        final c = ctx.colors;
        return StatefulBuilder(
          builder: (ctx, setSheet) {
            return Padding(
              padding: const EdgeInsets.fromLTRB(20, 20, 20, 32),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Handle bar
                  Center(
                    child: Container(
                      width: 36,
                      height: 4,
                      margin: const EdgeInsets.only(bottom: 20),
                      decoration: BoxDecoration(
                        color: c.divider,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  // Header
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: c.brandTint,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Icon(
                          Icons.picture_as_pdf_rounded,
                          color: c.brand,
                          size: 20,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Convert to PDF',
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                                color: c.textPrimary,
                              ),
                            ),
                            SizedBox(height: 2),
                            Text(
                              'Choose conversion options',
                              style: TextStyle(
                                fontSize: 12,
                                color: c.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 24),
                  Divider(height: 1, color: c.divider),
                  const SizedBox(height: 8),

                  // Toggle: Overwrite original
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      'Overwrite original file',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                    subtitle: Text(
                      'Replace the existing file with the PDF version',
                      style: TextStyle(fontSize: 12, color: c.textSecondary),
                    ),
                    value: overwrite,
                    activeColor: c.brand,
                    onChanged:
                        (v) => setSheet(() {
                          overwrite = v;
                          if (v) {
                            separate =
                                false; // Disable separate if overwrite is enabled
                          }
                        }),
                  ),
                  Divider(height: 1, color: c.divider),

                  // Toggle: Save as separate file
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      'Save as separate file',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                      ),
                    ),
                    subtitle: Text(
                      'Keep the original and add the PDF alongside it',
                      style: TextStyle(fontSize: 12, color: c.textSecondary),
                    ),
                    value: separate,
                    activeColor: c.brand,
                    onChanged:
                        (v) => setSheet(() {
                          separate = v;
                          if (v) overwrite = false;
                        }),
                  ),
                  const SizedBox(height: 24),

                  // Confirm button
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton.icon(
                      onPressed: () => Navigator.pop(ctx, true),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: c.brand,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        elevation: 0,
                      ),
                      icon: const Icon(Icons.picture_as_pdf_rounded, size: 18),
                      label: const Text(
                        'Convert',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );

    if (confirmed != true || !mounted) return;

    setState(() => _downloading = true);
    try {
      final svc = context.read<MFilesService>();
      await svc.convertToPdf(
        objectId: widget.obj.id,
        classId: widget.obj.classId,
        fileId: f.fileId,
        overWriteOriginal: overwrite,
        separateFile: separate,
      );
      if (!mounted) return;
      await _refreshAll();
      SnackbarHelper.showSuccess(context, 'Converted to PDF successfully!');
    } catch (e) {
      if (!mounted) return;
      SnackbarHelper.showError(
        context,
        'Conversion failed, please try again: $e',
      );
    } finally {
      if (mounted) setState(() => _downloading = false);
    }
  }

  // ─────────────────────────────────────────────────────────────────────────
  // COMMENTS
  // ─────────────────────────────────────────────────────────────────────────

  Future<List<ObjectComment>> _loadComments() async {
    final svc = context.read<MFilesService>();
    try {
      final items = await svc.fetchComments(
        objectId: widget.obj.id,
        objectTypeId: widget.obj.objectTypeId,
        vaultGuid: svc.vaultGuidWithBraces,
      );
      // ── TEMP: inspect what the server returns for web-posted comments ──
      for (final c in items) {
        debugPrint(
          'COMMENT → author="${c.author}" '
          'date=${c.modifiedDate} text="${c.text}"',
        );
      }
      return items;
    } catch (_) {
      return <ObjectComment>[];
    }
  }

  // ─────────────────────────────────────────────────────────────────────────────
  // CANONICAL REFRESH — call this after ANY mutating action.
  // ─────────────────────────────────────────────────────────────────────────────
  Future<void> _refreshAll({
    bool clearDirty = true,
    bool resetTitle = true,
  }) async {
    if (!mounted) return;

    final svc = context.read<MFilesService>();

    // 1. Rebuild the futures FIRST so every FutureBuilder receives a new
    //    Future instance. If we only call setState() without reassigning,
    //    FutureBuilder keeps its old future and never re-runs.
    setState(() {
      _future = _loadPropsTracked();
      _filesFuture = _loadFiles();
      _workflowFuture = _loadWorkflow();
      _commentsFuture = _loadComments();
      _workflowsFuture = _loadWorkflowsForThisObject();
      _vaultWorkflowsFuture = svc.fetchVaultWorkflowDefinitions();

      if (clearDirty) {
        _dirty.clear();
        _dirtyLookupLabels.clear();
        _editingPropId = null;
        for (final c in _fieldCtrl.values) {
          c.dispose();
        }
        _fieldCtrl.clear();
      }

      if (resetTitle) {
        _title = widget.obj.title;
      }

      // Drop per-action scratch state that's keyed to the old object state.
      _approvedUserIds.clear();
      _approvingUserIds.clear();
      _assignedIdsSnapshot = null;
      _assignedLabelsSnapshot = {};
      _selectedWorkflowId = null;
      _selectedAssignStateId = null;
    });

    // 2. Await them all so callers can chain off completion (e.g. dismiss
    //    a loader only after fresh data lands).
    await Future.wait([
      _future,
      _filesFuture,
      _workflowFuture,
      _commentsFuture,
      _workflowsFuture,
      _vaultWorkflowsFuture,
    ]);

    // Keep the optimistic snapshot in sync with the server response.
    try {
      _currentProps = await _future;
    } catch (_) {}
  }

  Future<void> _submitComment() async {
    final text = _commentCtrl.text.trim();
    if (text.isEmpty) return;
    if (_postingComment) return;
    setState(() => _postingComment = true);
    try {
      final svc = context.read<MFilesService>();
      final ok = await svc.postComment(
        comment: text,
        objectId: widget.obj.id,
        objectTypeId: widget.obj.objectTypeId,
        vaultGuid: svc.vaultGuidWithBraces,
      );
      if (!ok) {
        if (!mounted) return;
        SnackbarHelper.showError(context, svc.error ?? 'Comment failed');
        return;
      }
      _commentCtrl.clear();
      _commentFocusNode.unfocus();
      if (!mounted) return;
      setState(() {
        _commentsFuture = _loadComments();
        _showCommentSend = false;
      });
    } finally {
      if (mounted) setState(() => _postingComment = false);
    }
  }

  String _fmtCommentDate(DateTime? dt) {
    if (dt == null) return '';
    final local = dt.toLocal();
    final h = local.hour.toString().padLeft(2, '0');
    final m = local.minute.toString().padLeft(2, '0');
    return '${local.day}/${local.month}/${local.year} $h:$m';
  }

  Widget _commentRow(ObjectComment c, {bool isPreview = false}) {
    final colors = context.colors;
    final dateText = _fmtCommentDate(c.modifiedDate);
    final authorName = c.author.trim();
    final hasAuthor = authorName.isNotEmpty;
    final initials = hasAuthor ? _initialsFor(authorName) : '?';

    const avatarColors = [
      Color(0xFF6366F1),
      Color(0xFF0EA5E9),
      Color(0xFF10B981),
      Color(0xFFF59E0B),
      Color(0xFFEF4444),
      Color(0xFF8B5CF6),
      Color(0xFF14B8A6),
    ];
    final avatarColor =
        avatarColors[authorName.hashCode.abs() % avatarColors.length];

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 30,
            height: 30,
            decoration: BoxDecoration(
              color: hasAuthor ? avatarColor : colors.surfaceSunken,
              shape: BoxShape.circle,
            ),
            child: Center(
              child: Text(
                initials,
                style: const TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: Colors.white,
                  letterSpacing: 0.2,
                ),
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    if (hasAuthor)
                      Flexible(
                        child: Text(
                          authorName,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: colors.textPrimary,
                            letterSpacing: -0.1,
                          ),
                        ),
                      ),
                    if (hasAuthor && dateText.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        child: Text(
                          '·',
                          style: TextStyle(fontSize: 12, color: colors.divider),
                        ),
                      ),
                    if (dateText.isNotEmpty)
                      Text(
                        dateText,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: colors.textTertiary,
                          fontWeight: FontWeight.w400,
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  c.text,
                  style: TextStyle(
                    fontSize: 13.5,
                    height: 1.45,
                    color: colors.textPrimary,
                    letterSpacing: -0.05,
                  ),
                  maxLines: isPreview ? 2 : null,
                  overflow:
                      isPreview ? TextOverflow.ellipsis : TextOverflow.visible,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // DATE SEPARATOR CHIP
  // ─────────────────────────────────────────────────────────────────────────
  Widget _dateSeparator(String label) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        children: [
          Expanded(child: Divider(height: 1, color: c.divider)),
          const SizedBox(width: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
            decoration: BoxDecoration(
              color: c.surfaceSunken,
              borderRadius: BorderRadius.circular(20),
            ),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: c.textSecondary,
                letterSpacing: 0.3,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(child: Divider(height: 1, color: c.divider)),
        ],
      ),
    );
  }

  String _dateGroupLabel(DateTime? dt) {
    if (dt == null) return '';
    final now = DateTime.now();
    final local = dt.toLocal();
    final diff =
        DateTime(
          now.year,
          now.month,
          now.day,
        ).difference(DateTime(local.year, local.month, local.day)).inDays;
    if (diff == 0) return 'Today';
    if (diff == 1) return 'Yesterday';
    if (diff < 7) return '${diff} days ago';
    return '${local.day}/${local.month}/${local.year}';
  }

  // ─────────────────────────────────────────────────────────────────────────
  // COMMENTS CARD  ── redesigned
  // ─────────────────────────────────────────────────────────────────────────
  Widget _commentsCard() {
    final disabled =
        _saving || _downloading || _changingWorkflow || _assigningWorkflow;

    return FutureBuilder<List<ObjectComment>>(
      future: _commentsFuture,
      builder: (context, snap) {
        final isLoading = snap.connectionState == ConnectionState.waiting;
        final comments = (snap.data ?? []).reversed.toList();
        final count = comments.length;

        return Container(
          decoration: BoxDecoration(
            color: context.colors.surfaceElevated,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: context.colors.divider),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // ── Header (tappable toggle) ─────────────────────────────
              Material(
                color: Colors.transparent,
                borderRadius: BorderRadius.circular(12),
                child: InkWell(
                  borderRadius: BorderRadius.only(
                    topLeft: const Radius.circular(12),
                    topRight: const Radius.circular(12),
                    bottomLeft: Radius.circular(_commentsExpanded ? 0 : 12),
                    bottomRight: Radius.circular(_commentsExpanded ? 0 : 12),
                  ),
                  onTap:
                      () => setState(() {
                        _commentsExpanded = !_commentsExpanded;
                        if (!_commentsExpanded) _commentFocusNode.unfocus();
                      }),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.chat_bubble_outline_rounded,
                          size: 15,
                          color: context.colors.brand,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          count > 0 ? 'Comments ($count)' : 'Comments',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: context.colors.brand,
                          ),
                        ),
                        const Spacer(),
                        if (_postingComment)
                          const Padding(
                            padding: EdgeInsets.only(right: 8),
                            child: SizedBox(
                              height: 14,
                              width: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          ),
                        AnimatedRotation(
                          turns: _commentsExpanded ? 0.5 : 0.0,
                          duration: const Duration(milliseconds: 220),
                          child: Icon(
                            Icons.keyboard_arrow_down_rounded,
                            size: 20,
                            color: context.colors.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),

              // ── Collapsed preview ─────────────────────────────────────
              if (!_commentsExpanded) ...[
                Divider(height: 1, color: context.colors.divider),
                if (isLoading)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: 12,
                      horizontal: 14,
                    ),
                    child: LinearProgressIndicator(
                      minHeight: 2,
                      backgroundColor: context.colors.surfaceSunken,
                      valueColor: AlwaysStoppedAnimation<Color>(
                        context.colors.brand,
                      ),
                    ),
                  )
                else if (comments.isEmpty)
                  InkWell(
                    borderRadius: const BorderRadius.vertical(
                      bottom: Radius.circular(12),
                    ),
                    onTap: () => setState(() => _commentsExpanded = true),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 14,
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.add_comment_outlined,
                            size: 14,
                            color: context.colors.textTertiary,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            'No comments yet — tap to add one',
                            style: TextStyle(
                              fontSize: 12.5,
                              color: context.colors.textTertiary,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ),
                    ),
                  )
                else
                  InkWell(
                    borderRadius: const BorderRadius.vertical(
                      bottom: Radius.circular(12),
                    ),
                    onTap: () => setState(() => _commentsExpanded = true),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _commentRow(comments.first, isPreview: true),
                          if (count > 1) ...[
                            const SizedBox(height: 8),
                            Center(
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 5,
                                ),
                                decoration: BoxDecoration(
                                  color: context.colors.brandTint,
                                  borderRadius: BorderRadius.circular(20),
                                  border: Border.all(
                                    color: context.colors.brand.withOpacity(
                                      0.25,
                                    ),
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      '+${count - 1} more comment${count - 1 == 1 ? '' : 's'}',
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                        color: context.colors.brand,
                                      ),
                                    ),
                                    const SizedBox(width: 4),
                                    Icon(
                                      Icons.arrow_forward_rounded,
                                      size: 12,
                                      color: context.colors.brand,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
              ],

              // ── Expanded: list + input ────────────────────────────────
              if (_commentsExpanded) ...[
                Divider(height: 1, color: context.colors.divider),

                if (isLoading)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 24),
                    child: Center(
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                else if (snap.hasError)
                  Padding(
                    padding: const EdgeInsets.all(14),
                    child: Text(
                      humanizeError(snap.error.toString()),
                      style: TextStyle(
                        fontSize: 12,
                        color: context.colors.dangerText,
                      ),
                    ),
                  )
                else if (comments.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 28),
                    child: Center(
                      child: Column(
                        children: [
                          Icon(
                            Icons.chat_bubble_outline_rounded,
                            size: 30,
                            color: context.colors.textTertiary,
                          ),
                          const SizedBox(height: 8),
                          Text(
                            'No comments yet.\nBe the first to comment.',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: context.colors.textSecondary,
                              height: 1.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                  )
                else
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
                    child: _buildCommentList(comments),
                  ),

                // ── Docked composer ────────────────────────────────────
                Divider(height: 1, color: context.colors.divider),
                Padding(
                  key: _commentInputKey,
                  padding: EdgeInsets.fromLTRB(
                    12,
                    10,
                    12,
                    MediaQuery.of(context).viewInsets.bottom > 0 ? 10 : 12,
                  ),
                  child: _commentComposer(disabled),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  // ── Apple-grade expanding comment composer ──────────────────────────────
  Widget _commentComposer(bool disabled) {
    final c = context.colors;
    const int minLines = 1;
    const int maxLines = 6;

    final hasText = _commentCtrl.text.trim().isNotEmpty;
    final canSend = hasText && !disabled && !_postingComment;

    return Container(
      decoration: BoxDecoration(
        color: c.surfaceSunken,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: _commentInputFocused ? c.brand.withOpacity(0.5) : c.divider,
          width: _commentInputFocused ? 1.5 : 1,
        ),
        boxShadow:
            _commentInputFocused
                ? [
                  BoxShadow(
                    color: c.brand.withOpacity(0.08),
                    blurRadius: 12,
                    offset: const Offset(0, 2),
                  ),
                ]
                : null,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          // Avatar
          Padding(
            padding: const EdgeInsets.only(
              left: 8,
              right: 0,
              top: 8,
              bottom: 8,
            ),
            child: Container(
              width: 30,
              height: 30,
              decoration: BoxDecoration(color: c.brand, shape: BoxShape.circle),
              child: Center(
                child:
                    _currentUserInitials.isNotEmpty
                        ? Text(
                          _currentUserInitials,
                          style: const TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
                            letterSpacing: 0.2,
                          ),
                        )
                        : const Icon(
                          Icons.person_outline,
                          size: 16,
                          color: Colors.white,
                        ),
              ),
            ),
          ),
          const SizedBox(width: 6),

          // Expanding TextField (internal scroll, Enter = newline)
          Expanded(
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 40, maxHeight: 160),
              child: Scrollbar(
                controller: _commentInputScroll,
                thumbVisibility: false,
                radius: const Radius.circular(8),
                child: TextField(
                  controller: _commentCtrl,
                  focusNode: _commentFocusNode,
                  scrollController: _commentInputScroll,
                  enabled: !disabled && !_postingComment,
                  minLines: minLines,
                  maxLines: maxLines,
                  keyboardType: TextInputType.multiline,
                  textInputAction: TextInputAction.newline,
                  textCapitalization: TextCapitalization.sentences,
                  onChanged: (_) {
                    final now = _commentCtrl.text.trim().isNotEmpty;
                    if (now != _showCommentSend) {
                      setState(() => _showCommentSend = now);
                    } else {
                      setState(() {});
                    }
                  },
                  style: TextStyle(
                    fontSize: 14,
                    height: 1.4,
                    color: c.textPrimary,
                    letterSpacing: -0.1,
                  ),
                  decoration: InputDecoration(
                    hintText: 'Add a comment…',
                    hintStyle: TextStyle(
                      color: c.textTertiary,
                      fontSize: 14,
                      letterSpacing: -0.1,
                    ),
                    filled: false,                     
                    fillColor: Colors.transparent,
                    hoverColor: Colors.transparent,
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    disabledBorder: InputBorder.none,
                    errorBorder: InputBorder.none,
                    focusedErrorBorder: InputBorder.none,
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 12,
                    ),
                    suffixIcon: null,
                  ),
                ),
              ),
            ),
          ),

          // Send button (only visible when there is text)
          AnimatedSize(
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOut,
            child:
                _showCommentSend || hasText
                    ? Padding(
                      padding: const EdgeInsets.only(
                        right: 8,
                        bottom: 8,
                        top: 8,
                        left: 2,
                      ),
                      child: GestureDetector(
                        onTap: canSend ? _submitComment : null,
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 160),
                          width: 32,
                          height: 32,
                          decoration: BoxDecoration(
                            color:
                                canSend ? c.brand : c.brand.withOpacity(0.35),
                            shape: BoxShape.circle,
                          ),
                          child:
                              _postingComment
                                  ? const Padding(
                                    padding: EdgeInsets.all(8),
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      valueColor: AlwaysStoppedAnimation<Color>(
                                        Colors.white,
                                      ),
                                    ),
                                  )
                                  : const Icon(
                                    Icons.arrow_upward_rounded,
                                    size: 18,
                                    color: Colors.white,
                                  ),
                        ),
                      ),
                    )
                    : const SizedBox(width: 8),
          ),
        ],
      ),
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // COMMENT LIST WITH DATE GROUP SEPARATORS
  // ─────────────────────────────────────────────────────────────────────────

  Widget _buildCommentList(List<ObjectComment> comments) {
    final items = <Widget>[];
    String? lastGroup;

    for (final c in comments) {
      final group = _dateGroupLabel(c.modifiedDate);
      if (group != lastGroup) {
        items.add(_dateSeparator(group));
        lastGroup = group;
      }
      items.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: _commentRow(c),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: items,
    );
  }

  Widget _kv(String k, String v) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        children: [
          SizedBox(
            width: 110,
            child: Text(
              k,
              style: TextStyle(fontSize: 12, color: c.textSecondary),
            ),
          ),
          Expanded(
            child: Text(
              v.isEmpty ? '-' : v,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: c.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // PROP FIELD  ── per-field pencil + inline save/cancel
  // ─────────────────────────────────────────────────────────────────────────

  Widget _propField(_PropVm p) {
    final label = _friendlyPropLabel(p);
    final isThisFieldEditing = _editingPropId == p.id;

    // ── Read-only fields — no pencil, just show the value ──────────────────
    if (p.isReadOnly) {
      String display;
      if (_isLookup(p) || _isMultiLookup(p)) {
        display = _lookupDisplayText(p);
      } else if (_isBoolean(p)) {
        bool b = false;
        final raw = p.value;
        if (raw is bool) {
          b = raw;
        } else if (raw is String) {
          b = raw.toLowerCase() == 'true' || raw == '1';
        } else if (raw is num) {
          b = raw != 0;
        }
        display = b ? 'Yes' : 'No';
      } else if (_isDate(p) || _isTimestamp(p)) {
        final text = _valueToText(p.value);
        display =
            text.trim().isNotEmpty
                ? _displayDate(text, includeTime: _isTimestamp(p))
                : '';
      } else {
        display = _valueToText(p.value);
      }
      return _readOnlyRow(label, display);
    }

    // ── Lookup fields ─────────────────────────────────────────────────────
    if (_isLookup(p) || _isMultiLookup(p)) {
      final isMulti = _isMultiLookup(p);
      final displayText = _lookupDisplayText(p);

      if (isThisFieldEditing) {
        final dirtyLabels = _dirtyLookupLabels[p.id];
        final hasDirtySelection = _dirty.containsKey(p.id);

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _fieldLabelRow(label, p, isDirty: hasDirtySelection),
            const SizedBox(height: 8),
            AnimatedContainer(
              duration: const Duration(milliseconds: 200),
              decoration: BoxDecoration(
                color:
                    hasDirtySelection
                        ? context.colors.brandTint
                        : context.colors.surfaceSunken,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color:
                      hasDirtySelection
                          ? context.colors.brand
                          : context.colors.border,
                  width: hasDirtySelection ? 1.5 : 1,
                ),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: LookupField(
                        title: label,
                        propertyId: p.id,
                        isMultiSelect: isMulti,
                        preSelectedIds: _selectedIdsForLookup(
                          p,
                          isMulti: isMulti,
                        ),
                        preSelectedLabels: _selectedLabelsForLookup(p),
                        onSelected: (items) {
                          setState(() {
                            if (isMulti) {
                              final ids = items.map((x) => x.id).toList();
                              final labels =
                                  items
                                      .map((x) => x.displayValue.toString())
                                      .toList();
                              if (ids.isEmpty) {
                                _dirty.remove(p.id);
                                _dirtyLookupLabels.remove(p.id);
                              } else {
                                _dirty[p.id] = p.copyWith(editedValue: ids);
                                _dirtyLookupLabels[p.id] = labels;
                              }
                            } else {
                              final id =
                                  items.isNotEmpty ? items.first.id : null;
                              if (id == null) {
                                _dirty.remove(p.id);
                                _dirtyLookupLabels.remove(p.id);
                              } else {
                                final label =
                                    items.first.displayValue.toString();
                                _dirty[p.id] = p.copyWith(editedValue: id);
                                _dirtyLookupLabels[p.id] = [label];
                              }
                            }
                          });
                        },
                      ),
                    ),
                  ),
                  if (hasDirtySelection)
                    Padding(
                      padding: const EdgeInsets.only(right: 12),
                      child: Icon(
                        Icons.check_circle_rounded,
                        color: context.colors.brand,
                        size: 18,
                      ),
                    ),
                ],
              ),
            ),
            if (isMulti && dirtyLabels != null && dirtyLabels.isNotEmpty) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: List.generate(dirtyLabels.length, (index) {
                  return Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: context.colors.brandTint,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color: context.colors.brand.withOpacity(0.35),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            dirtyLabels[index],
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
                            setState(() {
                              final currentIds =
                                  (_dirty[p.id]?.editedValue is List)
                                      ? List<int>.from(
                                        _dirty[p.id]!.editedValue as List,
                                      )
                                      : <int>[];
                              final newIds = List<int>.from(currentIds)
                                ..removeAt(index);
                              final newLabels = List<String>.from(dirtyLabels)
                                ..removeAt(index);
                              if (newIds.isEmpty) {
                                _dirty.remove(p.id);
                                _dirtyLookupLabels.remove(p.id);
                              } else {
                                _dirty[p.id] = p.copyWith(editedValue: newIds);
                                _dirtyLookupLabels[p.id] = newLabels;
                              }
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
          ],
        );
      }

      return _readOnlyFieldWithPencil(
        label: label,
        value: displayText,
        prop: p,
      );
    }

    // ── Date and timestamp fields ─────────────────────────────────────────────
    final rawCurrent = _dirty[p.id]?.editedValue ?? p.value;
    final currentText = _valueToText(rawCurrent);

    // -- Boolean fields --
    if (_isBoolean(p)) {
      bool currentBool = false;
      final raw = _dirty[p.id]?.editedValue ?? p.value;
      if (raw is bool) {
        currentBool = raw;
      } else if (raw is String) {
        currentBool = raw.toLowerCase() == 'true' || raw == '1';
      } else if (raw is num) {
        currentBool = raw != 0;
      }

      final busy = _saving || _downloading || _changingWorkflow;

      // ── Read-only tile — pencil icon is the only way into edit mode ────
      if (!isThisFieldEditing) {
        final c = context.colors;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: c.textSecondary,
                    ),
                  ),
                ),
                GestureDetector(
                  onTap:
                      busy ? null : () => setState(() => _editingPropId = p.id),
                  child: Container(
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      color: busy ? c.surfaceSunken : c.brandTint,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Icon(
                      Icons.edit_outlined,
                      size: 14,
                      color: busy ? c.textTertiary : c.brand,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
              decoration: BoxDecoration(
                color: c.surfaceSunken,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.border),
              ),
              child: Text(
                currentBool ? 'Yes' : 'No',
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w500,
                  color: c.textPrimary,
                ),
              ),
            ),
          ],
        );
      }

      // ── Editing mode — toggle just marks the field dirty; Save commits ──
      final isDirty = _dirty.containsKey(p.id);

      Widget pill(String pillLabel, bool value) {
        final selected = currentBool == value;
        final c = context.colors;
        return Expanded(
          child: GestureDetector(
            onTap:
                selected
                    ? null
                    : () => setState(() {
                      _dirty[p.id] = p.copyWith(editedValue: value);
                    }),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 180),
              margin: const EdgeInsets.all(4),
              padding: const EdgeInsets.symmetric(vertical: 10),
              decoration: BoxDecoration(
                color: selected ? c.brand : Colors.transparent,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Center(
                child: Text(
                  pillLabel,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: selected ? Colors.white : c.textSecondary,
                  ),
                ),
              ),
            ),
          ),
        );
      }

      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _fieldLabelRow(label, p, isDirty: isDirty),
          const SizedBox(height: 8),
          Container(
            decoration: BoxDecoration(
              color:
                  isDirty
                      ? context.colors.brandTint
                      : context.colors.surfaceSunken,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: isDirty ? context.colors.brand : context.colors.border,
                width: isDirty ? 1.5 : 1,
              ),
            ),
            child: Row(
              children: [
                pill('Yes', true),
                Container(width: 1, height: 36, color: context.colors.divider),
                pill('No', false),
              ],
            ),
          ),
        ],
      );
    }

    // -- Date and timestamp fields --
    if (_isDate(p) || _isTimestamp(p)) {
      final isTimestamp = _isTimestamp(p);
      final displayText =
          currentText.trim().isNotEmpty
              ? _displayDate(currentText, includeTime: isTimestamp)
              : '';

      if (isThisFieldEditing) {
        // Show a tappable read-only tile while in editing mode;
        // the picker fires immediately so the user never types a date manually.
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _fieldLabelRow(label, p, isDirty: _dirty.containsKey(p.id)),
            const SizedBox(height: 8),
            GestureDetector(
              onTap: () => _pickDate(p, includeTime: isTimestamp),
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 14,
                ),
                decoration: BoxDecoration(
                  color: context.colors.brandTint,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: context.colors.brand, width: 1.5),
                ),
                child: Row(
                  children: [
                    Icon(
                      isTimestamp
                          ? Icons.schedule_rounded
                          : Icons.calendar_today_rounded,
                      size: 16,
                      color: context.colors.brand,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        displayText.isEmpty
                            ? 'Tap to select ${isTimestamp ? 'date & time' : 'date'}'
                            : displayText,
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w500,
                          color:
                              displayText.isEmpty
                                  ? context.colors.textTertiary
                                  : context.colors.textPrimary,
                        ),
                      ),
                    ),
                    Icon(
                      Icons.edit_calendar_rounded,
                      size: 16,
                      color: context.colors.brand.withOpacity(0.6),
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
      }

      // Read-only tile: pencil icon opens the picker directly
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: context.colors.textSecondary,
                  ),
                ),
              ),
              GestureDetector(
                onTap:
                    (_saving || _downloading || _changingWorkflow)
                        ? null
                        : () {
                          setState(() => _editingPropId = p.id);
                          WidgetsBinding.instance.addPostFrameCallback((_) {
                            _pickDate(p, includeTime: isTimestamp);
                          });
                        },
                child: Container(
                  padding: const EdgeInsets.all(6),
                  decoration: BoxDecoration(
                    color:
                        (_saving || _downloading || _changingWorkflow)
                            ? context.colors.surfaceSunken
                            : context.colors.brandTint,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(
                    Icons.edit_calendar_rounded,
                    size: 14,
                    color:
                        (_saving || _downloading || _changingWorkflow)
                            ? context.colors.textTertiary
                            : context.colors.brand,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
            decoration: BoxDecoration(
              color: context.colors.surfaceSunken,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: context.colors.border),
            ),
            child: Row(
              children: [
                Icon(
                  isTimestamp
                      ? Icons.schedule_rounded
                      : Icons.calendar_today_rounded,
                  size: 15,
                  color:
                      displayText.isNotEmpty
                          ? context.colors.textSecondary
                          : context.colors.textTertiary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    displayText.isNotEmpty ? displayText : '-',
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight:
                          displayText.isNotEmpty
                              ? FontWeight.w500
                              : FontWeight.w400,
                      color:
                          displayText.isNotEmpty
                              ? context.colors.textPrimary
                              : context.colors.textTertiary,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    }

    if (isThisFieldEditing) {
      final ctrl = _fieldCtrl[p.id]!;
      final isDirty = _dirty.containsKey(p.id);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _fieldLabelRow(label, p, isDirty: isDirty),
          const SizedBox(height: 8),
          // 👇 REPLACE THE CONTAINER WRAPPER WITH THIS:
          TextField(
            controller: ctrl,
            maxLines: p.datatype == 'MFDatatypeMultiLineText' ? null : 1,
            style: TextStyle(color: context.colors.textPrimary),
            cursorColor: context.colors.brand,
            decoration: InputDecoration(
              filled: true,
              fillColor:
                  isDirty ? context.colors.brandTint : context.colors.inputFill,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 14,
                vertical: 14,
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(color: context.colors.border),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(
                  color: isDirty ? context.colors.brand : context.colors.border,
                  width: isDirty ? 1.5 : 1,
                ),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(color: context.colors.brand, width: 2),
              ),
            ),
            onChanged:
                (v) => setState(() {
                  _dirty[p.id] = p.copyWith(editedValue: v);
                }),
          ),
        ],
      );
    }

    return _readOnlyFieldWithPencil(label: label, value: currentText, prop: p);
  }

  Widget _fieldLabelRow(String label, _PropVm p, {required bool isDirty}) {
    final c = context.colors;
    return Row(
      children: [
        Expanded(
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: c.textSecondary,
            ),
          ),
        ),
        GestureDetector(
          onTap: _cancelEditingField,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: c.surfaceSunken,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              'Cancel',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: c.textSecondary,
              ),
            ),
          ),
        ),
        const SizedBox(width: 8),
        GestureDetector(
          onTap: (isDirty && !_saving) ? () => _saveField(p) : null,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 150),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: (isDirty && !_saving) ? c.brand : c.surfaceSunken,
              borderRadius: BorderRadius.circular(8),
            ),
            child:
                _saving && _editingPropId == p.id
                    ? const SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
                      ),
                    )
                    : Text(
                      'Save',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color:
                            (isDirty && !_saving)
                                ? Colors.white
                                : c.textTertiary,
                      ),
                    ),
          ),
        ),
      ],
    );
  }

  Widget _readOnlyFieldWithPencil({
    required String label,
    required String value,
    required _PropVm prop,
  }) {
    final c = context.colors;
    final hasValue = value.trim().isNotEmpty;
    final busy = _saving || _downloading || _changingWorkflow;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: c.textSecondary,
                ),
              ),
            ),
            GestureDetector(
              onTap:
                  busy
                      ? null
                      : () =>
                          _startEditingField(prop, _valueToText(prop.value)),
              child: Container(
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  color: busy ? c.surfaceSunken : c.brandTint,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(
                  Icons.edit_outlined,
                  size: 14,
                  color: busy ? c.textTertiary : c.brand,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
          decoration: BoxDecoration(
            color: c.surfaceSunken,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: c.border),
          ),
          child: Text(
            hasValue ? value : '—',
            style: TextStyle(
              fontSize: 14.5,
              fontWeight: hasValue ? FontWeight.w500 : FontWeight.w400,
              color: hasValue ? c.textPrimary : c.textTertiary,
            ),
          ),
        ),
      ],
    );
  }

  /// Renders a property that cannot be edited at all — no pencil, no tap
  /// target, just a "Read only" tag so it's visually distinct from editable
  /// fields that simply haven't been tapped yet.
  Widget _readOnlyRow(String label, String value) {
    final c = context.colors;
    final hasValue = value.trim().isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: c.textSecondary,
                ),
              ),
            ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: c.surfaceSunken,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: c.border),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.lock_outline_rounded,
                    size: 11,
                    color: c.textTertiary,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    'Read only',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: c.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
          decoration: BoxDecoration(
            color: c.surfaceSunken,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: c.border),
          ),
          child: Text(
            hasValue ? value : '—',
            style: TextStyle(
              fontSize: 14.5,
              fontWeight: hasValue ? FontWeight.w500 : FontWeight.w400,
              color: hasValue ? c.textPrimary : c.textTertiary,
            ),
          ),
        ),
      ],
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// SEND FOR SIGNING DIALOG
// ─────────────────────────────────────────────────────────────────────────────

class _SendForSigningDialog extends StatefulWidget {
  final ObjectFile file;
  final Set<String> alreadySent;
  final Future<void> Function(List<String> emails) onSend;

  const _SendForSigningDialog({
    required this.file,
    required this.onSend,
    this.alreadySent = const <String>{},
  });

  @override
  State<_SendForSigningDialog> createState() => _SendForSigningDialogState();
}

class _SendForSigningDialogState extends State<_SendForSigningDialog> {
  final List<TextEditingController> _controllers = [TextEditingController()];
  bool _sending = false;

  static const _emailRegex = r'^[^@\s]+@[^@\s]+\.[^@\s]+$';

  @override
  void dispose() {
    for (final c in _controllers) c.dispose();
    super.dispose();
  }

  void _addEmail() {
    setState(() => _controllers.add(TextEditingController()));
  }

  void _removeEmail(int index) {
    setState(() {
      _controllers[index].dispose();
      _controllers.removeAt(index);
    });
  }

  bool _isValidFormat(String v) => RegExp(_emailRegex).hasMatch(v.trim());

  /// Returns an error string for this field, or null if it's fine.
  String? _fieldError(int index) {
    final val = _controllers[index].text.trim();
    if (val.isEmpty) return null; // empty rows are just ignored on send
    if (!_isValidFormat(val)) return 'Enter a valid email';
    final lower = val.toLowerCase();
    if (widget.alreadySent.contains(lower)) {
      return 'Already sent to this person';
    }
    for (int i = 0; i < _controllers.length; i++) {
      if (i == index) continue;
      if (_controllers[i].text.trim().toLowerCase() == lower) {
        return 'Duplicate entry';
      }
    }
    return null;
  }

  List<String> get _validEmails {
    final out = <String>[];
    for (int i = 0; i < _controllers.length; i++) {
      final val = _controllers[i].text.trim();
      if (val.isEmpty) continue;
      if (_fieldError(i) != null) continue;
      out.add(val);
    }
    return out;
  }

  bool get _canSend => !_sending && _validEmails.isNotEmpty;

  Future<void> _submit() async {
    if (!_canSend) return;
    setState(() => _sending = true);
    try {
      await widget.onSend(_validEmails);
      if (mounted) Navigator.pop(context);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final fileName =
        widget.file.fileTitle.trim().isEmpty
            ? 'this file'
            : widget.file.fileTitle;

    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 48),
      backgroundColor: context.colors.surfaceElevated,
      surfaceTintColor: Colors.transparent,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.95,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // ── Header — matches auto-suggest dialog styling ──────────────
            Container(
              padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
              decoration: const BoxDecoration(
                color: AppColors.primary,
                borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'Send for Signing',
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
                          ),
                        ),
                      ),
                      GestureDetector(
                        onTap: _sending ? null : () => Navigator.pop(context),
                        child: Container(
                          width: 26,
                          height: 26,
                          decoration: BoxDecoration(
                            color: Colors.white.withOpacity(0.15),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: const Icon(
                            Icons.close,
                            size: 15,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'File: $fileName',
                    style: const TextStyle(fontSize: 12, color: Colors.white70),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),

            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // ── Already sent section ───────────────────────────
                    if (widget.alreadySent.isNotEmpty) ...[
                      Text(
                        'ALREADY SENT',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w800,
                          color: context.colors.textSecondary,
                          letterSpacing: 0.8,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Container(
                        decoration: BoxDecoration(
                          color: context.colors.warningSurface,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: context.colors.warningBorder,
                          ),
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 4,
                        ),
                        child: Column(
                          children:
                              widget.alreadySent.map((email) {
                                return Padding(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 8,
                                  ),
                                  child: Row(
                                    children: [
                                      Icon(
                                        Icons.hourglass_top_rounded,
                                        size: 15,
                                        color: context.colors.warningText,
                                      ),
                                      const SizedBox(width: 8),
                                      Expanded(
                                        child: Text(
                                          email,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                            color: context.colors.warningText,
                                          ),
                                        ),
                                      ),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 3,
                                        ),
                                        decoration: BoxDecoration(
                                          color: context.colors.warningBorder
                                              .withOpacity(0.3),
                                          borderRadius: BorderRadius.circular(
                                            20,
                                          ),
                                        ),
                                        child: Text(
                                          'Pending signature',
                                          style: TextStyle(
                                            fontSize: 10.5,
                                            fontWeight: FontWeight.w700,
                                            color: context.colors.warningText,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                );
                              }).toList(),
                        ),
                      ),
                      const SizedBox(height: 18),
                    ],

                    // ── New signees ─────────────────────────────────────
                    Text(
                      'ADD SIGNEES',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        color: context.colors.brand,
                        letterSpacing: 0.8,
                      ),
                    ),
                    const SizedBox(height: 10),
                    ...List.generate(_controllers.length, (i) {
                      final text = _controllers[i].text.trim();
                      final error = _fieldError(i);
                      final isValid = text.isNotEmpty && error == null;

                      return Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: TextField(
                                controller: _controllers[i],
                                keyboardType: TextInputType.emailAddress,
                                onChanged: (_) => setState(() {}),
                                style: TextStyle(
                                  color: context.colors.textPrimary,
                                ),
                                cursorColor: context.colors.brand,
                                decoration: InputDecoration(
                                  hintText: 'name@example.com',
                                  hintStyle: TextStyle(
                                    color: context.colors.textTertiary,
                                    fontSize: 14,
                                  ),
                                  prefixIcon: Icon(
                                    Icons.email_outlined,
                                    color: context.colors.textTertiary,
                                    size: 18,
                                  ),
                                  suffixIcon:
                                      isValid
                                          ? Icon(
                                            Icons.check_circle_rounded,
                                            color: context.colors.brand,
                                            size: 18,
                                          )
                                          : null,
                                  filled: true,
                                  fillColor:
                                      isValid
                                          ? context.colors.brandTint
                                          : context.colors.surfaceSunken,
                                  errorText: error,
                                  errorStyle: const TextStyle(fontSize: 11.5),
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(12),
                                    borderSide: BorderSide(
                                      color: context.colors.inputBorder,
                                    ),
                                  ),
                                  enabledBorder: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(12),
                                    borderSide: BorderSide(
                                      color:
                                          error != null
                                              ? context.colors.dangerText
                                                  .withOpacity(0.5)
                                              : isValid
                                              ? context.colors.brand
                                              : context.colors.inputBorder,
                                      width: isValid ? 1.5 : 1,
                                    ),
                                  ),
                                  focusedBorder: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(12),
                                    borderSide: BorderSide(
                                      color:
                                          error != null
                                              ? context.colors.dangerText
                                              : context.colors.brand,
                                      width: 2,
                                    ),
                                  ),
                                  contentPadding: const EdgeInsets.symmetric(
                                    vertical: 13,
                                    horizontal: 14,
                                  ),
                                  isDense: true,
                                ),
                              ),
                            ),
                            if (_controllers.length > 1) ...[
                              const SizedBox(width: 8),
                              GestureDetector(
                                onTap: () => _removeEmail(i),
                                child: Container(
                                  width: 32,
                                  height: 32,
                                  margin: const EdgeInsets.only(top: 2),
                                  decoration: BoxDecoration(
                                    color: context.colors.dangerSurface,
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Icon(
                                    Icons.remove,
                                    size: 16,
                                    color: context.colors.dangerText,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      );
                    }),
                    TextButton.icon(
                      onPressed: _sending ? null : _addEmail,
                      icon: Icon(
                        Icons.add_circle_outline,
                        size: 16,
                        color: context.colors.brand,
                      ),
                      label: Text(
                        'Add another email',
                        style: TextStyle(
                          fontSize: 13,
                          color: context.colors.brand,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 4,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),

            // ── Footer ────────────────────────────────────────────────
            Container(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
              decoration: BoxDecoration(
                border: Border(top: BorderSide(color: context.colors.divider)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _sending ? null : () => Navigator.pop(context),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: context.colors.textPrimary,
                        side: BorderSide(color: context.colors.border),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                        padding: const EdgeInsets.symmetric(vertical: 13),
                      ),
                      child: const Text(
                        'Cancel',
                        style: TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: ElevatedButton(
                      onPressed: _canSend ? _submit : null,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: context.colors.brand,
                        foregroundColor: Colors.white,
                        disabledBackgroundColor: context.colors.surfaceSunken,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                        padding: const EdgeInsets.symmetric(vertical: 13),
                        elevation: 0,
                      ),
                      child:
                          _sending
                              ? const SizedBox(
                                height: 18,
                                width: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  valueColor: AlwaysStoppedAnimation<Color>(
                                    Colors.white,
                                  ),
                                ),
                              )
                              : Text(
                                _validEmails.isEmpty
                                    ? 'Send'
                                    : 'Send (${_validEmails.length})',
                                style: const TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// DATA CLASSES
// ─────────────────────────────────────────────────────────────────────────────

class _PropVm {
  final int id;
  final String name;
  final String datatype;
  final dynamic value;
  final dynamic editedValue;
  final bool isReadOnly;

  _PropVm({
    required this.id,
    required this.name,
    required this.datatype,
    required this.value,
    this.editedValue,
    this.isReadOnly = false,
  });

  _PropVm copyWith({dynamic editedValue, dynamic value}) {
    return _PropVm(
      id: id,
      name: name,
      datatype: datatype,
      value: value ?? this.value,
      editedValue: editedValue,
      isReadOnly: isReadOnly,
    );
  }

  static _PropVm fromJsonLoose(Map<String, dynamic> m) {
    final id =
        (m['id'] as num?)?.toInt() ??
        (m['propId'] as num?)?.toInt() ??
        (m['propertyId'] as num?)?.toInt() ??
        0;

    final name =
        (m['propName'] as String?) ??
        (m['name'] as String?) ??
        (m['propertyName'] as String?) ??
        (m['title'] as String?) ??
        'Property $id';

    final rawDatatype =
        (m['datatype'] as String?) ??
        (m['dataType'] as String?) ??
        (m['propertytype'] as String?) ??
        'MFDatatypeText';

    final datatype = rawDatatype.replaceAll('MFDataType', 'MFDatatype');
    final value =
        m.containsKey('value') ? m['value'] : (m['displayValue'] ?? '');

    // Same read-only signal used by TemplateFormScreen: automatic fields,
    // or fields where the server says we can't edit them.
    final isAutomatic = (m['isAutomatic'] as bool?) ?? false;
    final canEdit =
        (m['userPermission'] is Map)
            ? ((m['userPermission'] as Map)['editPermission'] as bool?) ?? true
            : true;
    final isReadOnly = isAutomatic || !canEdit;

    return _PropVm(
      id: id,
      name: name,
      datatype: datatype,
      value: value,
      isReadOnly: isReadOnly,
    );
  }
}

class _ESignFab extends StatefulWidget {
  final VoidCallback onTap;
  final bool isBusy;
  const _ESignFab({required this.onTap, required this.isBusy});

  @override
  State<_ESignFab> createState() => _ESignFabState();
}

class _ESignFabState extends State<_ESignFab>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse;
  late final Animation<double> _scale;

  @override
  void initState() {
    super.initState();
    _pulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1400),
    )..repeat(reverse: true);
    _scale = Tween<double>(
      begin: 1.0,
      end: 1.06,
    ).animate(CurvedAnimation(parent: _pulse, curve: Curves.easeInOut));
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ScaleTransition(
      scale: _scale,
      child: FloatingActionButton.extended(
        onPressed: widget.isBusy ? null : widget.onTap,
        backgroundColor:
            widget.isBusy ? context.colors.surfaceSunken : context.colors.brand,
        foregroundColor: Colors.white,
        elevation: 4,
        icon:
            widget.isBusy
                ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
                  ),
                )
                : const Icon(Icons.draw_outlined, size: 20),
        label: const Text(
          'e-Sign',
          style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
        ),
      ),
    );
  }
}

//
class _PreparingCopyLoader extends StatelessWidget {
  const _PreparingCopyLoader();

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

class _PermissionsSheet extends StatefulWidget {
  final String title;
  final String objectTypeName;
  final String className;
  final UserPermission? myPermission;
  final List<UserPermissionEntry> allEntries;
  final int? currentUserId;
  final String? myFullName;

  const _PermissionsSheet({
    required this.title,
    required this.objectTypeName,
    required this.className,
    required this.myPermission,
    required this.allEntries,
    required this.currentUserId,
    required this.myFullName,
  });

  @override
  State<_PermissionsSheet> createState() => _PermissionsSheetState();
}

class _PermissionsSheetState extends State<_PermissionsSheet> {
  bool _showAllUsers = false;
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  final GlobalKey _searchFieldKey = GlobalKey();
  String _searchQuery = '';

  @override
  void initState() {
    super.initState();
    _searchFocusNode.addListener(_onSearchFocusChanged);
  }

  void _onSearchFocusChanged() {
    if (!_searchFocusNode.hasFocus) return;
    // Give the keyboard inset animation time to settle before measuring.
    Future.delayed(const Duration(milliseconds: 350), () {
      if (!mounted) return;
      final ctx = _searchFieldKey.currentContext;
      if (ctx == null) return;
      Scrollable.ensureVisible(
        ctx,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOut,
        alignment: 0.0, // align search field to top of visible viewport
      );
    });
  }

  @override
  void dispose() {
    _searchFocusNode.removeListener(_onSearchFocusChanged);
    _searchFocusNode.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // DEBUG PRINT
    debugPrint('=== PERMISSIONS SHEET ===');
    debugPrint('My User ID: ${widget.currentUserId}');
    debugPrint('Total entries received: ${widget.allEntries.length}');
    debugPrint('My Permission is null?: ${widget.myPermission == null}');
    //

    // Find the current user's entry in the list
    final myEntry = widget.allEntries.firstWhere(
      (e) => e.userId == widget.currentUserId,
      orElse:
          () => UserPermissionEntry(
            userId: widget.currentUserId ?? 0,
            fullName: widget.myFullName ?? 'You',
            permission: widget.myPermission ?? UserPermission.denyAll,
          ),
    );

    // Extract everyone EXCEPT the current user
    final others =
        widget.allEntries
            .where((e) => e.userId != widget.currentUserId)
            .toList();

    // Apply search filter
    final filteredOthers =
        others.where((e) {
          if (_searchQuery.isEmpty) return true;
          final query = _searchQuery.toLowerCase();
          return e.displayName.toLowerCase().contains(query);
        }).toList();

    // Determine how many to show initially
    // If searching, show all matches. If not searching, limit to 4 unless expanded.
    final displayedUsers =
        _searchQuery.isNotEmpty
            ? filteredOthers
            : (_showAllUsers ? others : others.take(4).toList());

    // Determine if the "Show all" pill should appear
    final showAllButton = _searchQuery.isEmpty && others.length > 4;

    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(context).size.height * 0.85,
      ),
      child: Container(
        decoration: BoxDecoration(
          color: context.colors.surfaceElevated,
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            // Extra bottom room so the search field can clear the keyboard.
            padding: EdgeInsets.only(
              bottom: MediaQuery.of(context).viewInsets.bottom,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // ── Drag Handle ──
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: context.colors.divider,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 16),

                // ── Header ──
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Permissions',
                        style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                          color: context.colors.brand,
                        ),
                      ),
                    ),
                    GestureDetector(
                      onTap: () => Navigator.pop(context),
                      child: Container(
                        width: 30,
                        height: 30,
                        decoration: BoxDecoration(
                          color: context.colors.surfaceSunken,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Icon(
                          Icons.close,
                          size: 16,
                          color: context.colors.textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 20),

                // ── Object Info ──
                _sectionLabel('OBJECT INFORMATION'),
                const SizedBox(height: 10),
                _infoRow('Title', widget.title),
                _infoRow('Type', widget.objectTypeName),
                _infoRow('Class', widget.className),
                const SizedBox(height: 22),

                // ── Your Access ──
                _sectionLabel('YOUR ACCESS'),
                const SizedBox(height: 10),
                _permissionLegend(),
                const SizedBox(height: 10),
                if (myEntry.permission.isClassDeleted) _classDeletedBanner(),
                Container(
                  decoration: BoxDecoration(
                    color: context.colors.surfaceElevated,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: context.colors.brand.withOpacity(0.35),
                      width: 1.5,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: context.colors.shadow,
                        blurRadius: 10,
                        offset: const Offset(0, 4),
                      ),
                    ],
                  ),
                  child: _buildUserRow(myEntry, isMe: true, isLast: true),
                ),

                //

                // ── Other Users ──
                if (others.isNotEmpty) ...[
                  const SizedBox(height: 24),
                  _sectionLabel('OTHER USERS WITH ACCESS (${others.length})'),
                  const SizedBox(height: 10),

                  // ── Search Bar ──
                  Container(
                    key: _searchFieldKey,
                    child: TextField(
                      controller: _searchCtrl,
                      focusNode: _searchFocusNode,
                      onChanged: (val) {
                        setState(() => _searchQuery = val.trim());
                      },
                      style: TextStyle(
                        fontSize: 14,
                        color: context.colors.textPrimary,
                      ),
                      cursorColor: context.colors.brand,
                      decoration: InputDecoration(
                        hintText: 'Search by name...',
                        hintStyle: TextStyle(
                          fontSize: 14,
                          color: context.colors.textTertiary,
                        ),
                        prefixIcon: Icon(
                          Icons.search,
                          size: 20,
                          color: context.colors.textSecondary,
                        ),
                        suffixIcon:
                            _searchQuery.isNotEmpty
                                ? IconButton(
                                  icon: Icon(
                                    Icons.clear,
                                    size: 18,
                                    color: context.colors.textSecondary,
                                  ),
                                  onPressed: () {
                                    _searchCtrl.clear();
                                    setState(() => _searchQuery = '');
                                    FocusScope.of(context).unfocus();
                                  },
                                )
                                : null,

                        // Rounded fill is provided by the TextField itself, so the
                        // OutlineInputBorder's borderRadius actually clips the fill.
                        filled: true,
                        fillColor: context.colors.surfaceSunken,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: BorderSide.none,
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: BorderSide.none,
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: BorderSide.none,
                        ),
                        contentPadding: const EdgeInsets.symmetric(
                          vertical: 14,
                        ),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),

                  // ── List Container ──
                  Container(
                    decoration: BoxDecoration(
                      color: context.colors.surfaceElevated,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: context.colors.divider),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (displayedUsers.isEmpty)
                          Padding(
                            padding: const EdgeInsets.all(24.0),
                            child: Center(
                              child: Column(
                                children: [
                                  Icon(
                                    Icons.person_off_outlined,
                                    size: 28,
                                    color: context.colors.textTertiary,
                                  ),
                                  const SizedBox(height: 8),
                                  Text(
                                    'No users found',
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w500,
                                      color: context.colors.textSecondary,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          )
                        else
                          // Bounded, independently-scrolling list.
                          ConstrainedBox(
                            constraints: BoxConstraints(
                              maxHeight:
                                  MediaQuery.of(context).size.height * 0.35,
                            ),
                            child: ListView.builder(
                              shrinkWrap: true,
                              padding: EdgeInsets.zero,
                              physics: const ClampingScrollPhysics(),
                              itemCount: displayedUsers.length,
                              itemBuilder: (context, i) {
                                return _buildUserRow(
                                  displayedUsers[i],
                                  isMe: false,
                                  isLast: i == displayedUsers.length - 1,
                                );
                              },
                            ),
                          ),

                        // ── Show all / Show less (pinned below the list) ──
                        if (showAllButton)
                          InkWell(
                            onTap:
                                () => setState(
                                  () => _showAllUsers = !_showAllUsers,
                                ),
                            borderRadius: const BorderRadius.vertical(
                              bottom: Radius.circular(14),
                            ),
                            child: Container(
                              width: double.infinity,
                              padding: const EdgeInsets.symmetric(vertical: 14),
                              decoration: BoxDecoration(
                                border: Border(
                                  top: BorderSide(
                                    color: context.colors.divider,
                                  ),
                                ),
                              ),
                              child: Center(
                                child: Text(
                                  _showAllUsers
                                      ? 'Show less'
                                      : 'Show all ${others.length} users',
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                    color: context.colors.brand,
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 32),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ── Unified Row for Both You and Others ──
  Widget _buildUserRow(
    UserPermissionEntry e, {
    required bool isMe,
    bool isLast = false,
  }) {
    final name = e.displayName;

    // Generate initials (e.g. "Mathew Namanda" -> "MN")
    final parts = name.split(' ').where((s) => s.isNotEmpty).toList();
    final initials =
        parts.length >= 2
            ? '${parts.first[0]}${parts.last[0]}'.toUpperCase()
            : name.substring(0, name.length.clamp(0, 2)).toUpperCase();

    final p = e.permission;

    return Container(
      decoration: BoxDecoration(
        border:
            isLast
                ? null
                : Border(bottom: BorderSide(color: context.colors.divider)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: Row(
        children: [
          // Avatar
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: isMe ? context.colors.brand : context.colors.surfaceSunken,
              shape: BoxShape.circle,
            ),
            child: Center(
              child: Text(
                initials,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: isMe ? Colors.white : context.colors.textSecondary,
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),

          // Name & ID
          Expanded(
            child: Text(
              name,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: isMe ? FontWeight.w700 : FontWeight.w600,
                color: context.colors.textPrimary,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),

          // Permission Badges (R E D A)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _miniPermChip('R', p.readPermission, isMe),
              const SizedBox(width: 4),
              _miniPermChip('E', p.editPermission, isMe),
              const SizedBox(width: 4),
              _miniPermChip('D', p.deletePermission, isMe),
              const SizedBox(width: 4),
              _miniPermChip('A', p.attachObjectsPermission, isMe),
            ],
          ),
        ],
      ),
    );
  }

  // Small badges for the list view
  Widget _miniPermChip(String label, bool allowed, bool isMe) => Container(
    width: 18,
    height: 18,
    decoration: BoxDecoration(
      color:
          allowed
              ? (isMe
                  ? context.colors.brand
                  : context.colors.brand.withOpacity(0.1))
              : context
                  .colors
                  .surfaceSunken, // slate-100 – gives the letter a shape
      borderRadius: BorderRadius.circular(4),
    ),
    child: Center(
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w700,
          color:
              allowed
                  ? (isMe ? Colors.white : context.colors.brand)
                  : context.colors.textTertiary, // slate-400 – legible on white
        ),
      ),
    ),
  );

  //
  Widget _permissionLegend() => Container(
    width: double.infinity,
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
    child: Row(
      children: const [
        Expanded(child: _LegendItem('R', 'Read')),
        Expanded(child: _LegendItem('E', 'Edit')),
        Expanded(child: _LegendItem('D', 'Delete')),
        Expanded(child: _LegendItem('A', 'Attach')),
      ],
    ),
  );

  Widget _classDeletedBanner() => Container(
    width: double.infinity,
    margin: const EdgeInsets.only(bottom: 10),
    padding: const EdgeInsets.all(10),
    decoration: BoxDecoration(
      color: context.colors.warningSurface,
      borderRadius: BorderRadius.circular(10),
      border: Border.all(color: context.colors.warningBorder),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(
          Icons.warning_amber_rounded,
          size: 15,
          color: context.colors.warningText,
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            'The class for this object has been deleted.',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: context.colors.warningText,
            ),
          ),
        ),
      ],
    ),
  );

  Widget _sectionLabel(String text) => Text(
    text,
    style: TextStyle(
      fontSize: 11,
      fontWeight: FontWeight.w800,
      color: context.colors.textPrimary,
      letterSpacing: 0.8,
    ),
  );

  Widget _infoRow(String label, String value) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 70,
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              color: context.colors.textSecondary,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
        Expanded(
          child: Text(
            value.isEmpty ? '-' : value,
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              color: context.colors.textPrimary,
            ),
          ),
        ),
      ],
    ),
  );
}

// ignore: unused_element
class _PermissionGroup {
  final UserPermission permission;
  final List<UserPermissionEntry> members;
  const _PermissionGroup({required this.permission, required this.members});
}

//
class _LegendItem extends StatelessWidget {
  final String letter;
  final String label;
  const _LegendItem(this.letter, this.label);

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Container(
        width: 18,
        height: 18,
        decoration: BoxDecoration(
          color: context.colors.brandTint,
          borderRadius: BorderRadius.circular(4),
        ),
        child: Center(
          child: Text(
            letter,
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w700,
              color: context.colors.brand,
            ),
          ),
        ),
      ),
      const SizedBox(width: 6),
      Text(
        label,
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w500,
          color: context.colors.textSecondary,
        ),
      ),
    ],
  );
}
