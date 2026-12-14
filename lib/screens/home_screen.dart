// ignore_for_file: unnecessary_underscores, use_build_context_synchronously, duplicate_ignore, deprecated_member_use

import 'package:flutter/material.dart';
import 'package:mfiles_app/models/object_class.dart';
import 'package:mfiles_app/models/vault_object_type.dart';
import 'package:mfiles_app/screens/dynamic_form_screen.dart';
import 'package:mfiles_app/screens/object_details_screen.dart';
import 'package:mfiles_app/screens/template_form_screen.dart';
import 'package:mfiles_app/screens/view_details_screen.dart';
import 'package:mfiles_app/theme/theme_service.dart';
import 'package:mfiles_app/utils/snackbar_helper.dart';
import 'package:mfiles_app/widgets/flashing_dots.dart';
import 'package:mfiles_app/widgets/grouped_picker_sheet.dart';
import 'package:mfiles_app/widgets/network_banner.dart';
import 'package:mfiles_app/services/mfiles_service.dart';
import 'package:mfiles_app/utils/delete_object_helper.dart';
import 'package:mfiles_app/widgets/object_info_dropdown.dart';
import 'package:mfiles_app/widgets/processing_dialog.dart';
import 'package:provider/provider.dart';
import '../models/vault.dart';
import '../models/view_item.dart';
import '../models/view_object.dart';
import '../widgets/relationships_dropdown.dart';
import 'package:mfiles_app/widgets/file_type_badge.dart';
import 'package:mfiles_app/screens/search_results_screen.dart';
import 'package:url_launcher/url_launcher.dart';
import '../theme/app_colors.dart';
import 'package:mfiles_app/screens/document_preview_screen.dart';
import '../utils/error_messages.dart';
import '../utils/scan_document_flow.dart';
import 'package:mfiles_app/widgets/batch_actions_menu.dart';
import 'package:mfiles_app/widgets/version_history_sheet.dart';
import 'dart:async';
import 'package:launcher_shortcuts/launcher_shortcuts.dart';
import 'package:mfiles_app/services/shortcut_router.dart';
import 'package:mfiles_app/widgets/loading_overlay.dart';
import 'package:mfiles_app/utils/app_dialogs.dart';
import 'package:mfiles_app/widgets/link_create_sheet.dart';
import 'package:mfiles_app/widgets/checkout_badge.dart';
import 'package:flutter/services.dart';

enum _MoreSubTab { trash, reports }

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;

  // Tabs: Home | Recent | Assigned | More (Trash + Reports live inside More)
  final List<String> tabs = ['Home', 'Recent', 'Assigned', 'More'];

  // Which sub-list is shown inside the "More" tab.
  _MoreSubTab _moreSubTab = _MoreSubTab.trash;

  // Resolves the tab name that should drive long-press / "is trash" logic,
  // even when we're nested inside the "More" tab.
  String get _effectiveTabName {
    final tab = tabs[_tabController.index];
    if (tab != 'More') return tab;
    return _moreSubTab == _MoreSubTab.trash ? 'Trash' : 'Reports';
  }

  bool _switchingVault = false;
  String _switchingVaultName = '';

  String _searchQuery = '';

  static const double _sectionSpacing = 10;

  bool _commonExpanded = true;
  bool _otherExpanded = true;

  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  final ScrollController _homeScroll = ScrollController();

  StreamSubscription<String>? _liveShortcutSub;

  final TextEditingController _selectionFilterController =
      TextEditingController();

  String _selectionFilter = '';

  final Set<int> _expandedInfoItemIds = {};
  final Set<int> _expandedRelationshipsItemIds = {};

  final Set<int> _previewLoading = {};

  IconData _iconForObj(MFilesService svc, ViewObject obj) =>
      svc.iconForViewObject(obj);

  bool _isDocumentObj(MFilesService svc, ViewObject obj) =>
      svc.isDocumentViewObject(obj);

  List<ViewItem> _sortedViews(List<ViewItem> items) {
    final copy = List<ViewItem>.from(items);
    copy.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return copy;
  }

  final Set<int> _selectedIds = {};
  final Map<int, ViewObject> _selectedObjects = {};

  bool _isProcessing = false;

  String _processingText = '';

  bool _scanLoading = false;
  String? _scanMessage;

  void _setProcessing(bool value, [String text = '']) {
    if (!mounted) return;

    setState(() {
      _isProcessing = value;
      _processingText = text;
    });
  }

  bool get _selectionMode => _selectedIds.isNotEmpty;

  List<ViewObject> get _currentObjects {
    final service = context.read<MFilesService>();

    switch (tabs[_tabController.index]) {
      case 'Recent':
        return service.recentObjects;

      case 'Assigned':
        return service.assignedObjects;

      case 'More':
        return _moreSubTab == _MoreSubTab.trash
            ? service.deletedObjects
            : service.reportObjects;

      default:
        return const [];
    }
  }

  List<ViewObject> get _visibleObjects {
    if (_selectionFilter.trim().isEmpty) {
      return _currentObjects;
    }

    final query = _selectionFilter.toLowerCase();

    return _currentObjects.where((object) {
      final title = object.title.toLowerCase();
      return title.contains(query);
    }).toList();
  }

  bool _isSelected(int id) => _selectedIds.contains(id);

  void _toggleSelection(ViewObject obj) {
    setState(() {
      if (_selectedIds.remove(obj.id)) {
        _selectedObjects.remove(obj.id);
      } else {
        _selectedIds.add(obj.id);
        _selectedObjects[obj.id] = obj;
      }
    });
  }

  void _clearSelection() {
    setState(() {
      _selectedIds.clear();
      _selectedObjects.clear();
      _expandedInfoItemIds.clear();
      _expandedRelationshipsItemIds.clear();
    });
  }

  void _selectAll() {
    setState(() {
      _selectedIds
        ..clear()
        ..addAll(_visibleObjects.map((o) => o.id));

      _selectedObjects
        ..clear()
        ..addEntries(_visibleObjects.map((o) => MapEntry(o.id, o)));
    });
  }

  bool get _allSelected {
    if (_visibleObjects.isEmpty) return false;
    final visibleIds = _visibleObjects.map((o) => o.id).toSet();
    return _selectedIds.length == visibleIds.length &&
        _selectedIds.containsAll(visibleIds);
  }

  void _toggleSelectAll() {
    if (_allSelected) {
      _clearSelection();
    } else {
      _selectAll();
    }
  }

  // Batch delete selected objects
  Future<void> _batchDelete() async {
    if (_selectedIds.isEmpty) return;

    final confirmed = await showBatchDeleteConfirmDialog(
      context,
      count: _selectedIds.length,
    );

    if (confirmed != true || !mounted) return;

    _setProcessing(true, "Deleting objects...");

    try {
      final service = context.read<MFilesService>();

      final selectedObjects = _selectedObjects.values.toList();

      debugPrint('Selected IDs: $_selectedIds');
      debugPrint('Matched objects: ${selectedObjects.length}');

      int success = 0;
      int failed = 0;

      for (final obj in selectedObjects) {
        debugPrint(
          'Deleting: ${obj.title} | id=${obj.id} | classId=${obj.classId}',
        );

        final deleted = await service.deleteObject(
          objectId: obj.id,
          classId: obj.classId,
          isCheckedOut: obj.isCheckedOut,
        );

        debugPrint('Delete result: $deleted');
        debugPrint('Service error: ${service.error}');

        if (deleted) {
          success++;
        } else {
          failed++;
        }
      }

      await _refreshActiveTab();

      if (!mounted) return;

      if (success > 0 && failed == 0) {
        SnackbarHelper.showSuccess(
          context,
          success == 1 ? '1 object deleted' : '$success objects deleted',
        );
      } else if (success > 0 && failed > 0) {
        SnackbarHelper.showWarning(
          context,
          '$success objects deleted, $failed failed',
        );
      } else {
        SnackbarHelper.showError(
          context,
          failed == 1
              ? '1 object could not be deleted'
              : '$failed objects could not be deleted',
        );
      }

      _clearSelection();
    } finally {
      _setProcessing(false);
    }
  }

  // Batch checkout selected objects
  Future<void> _batchCheckout() async {
    if (_selectedObjects.isEmpty) return;

    _setProcessing(true, "Checking out documents...");
    try {
      final service = context.read<MFilesService>();

      int success = 0;
      int failed = 0;

      for (final obj in _selectedObjects.values) {
        final checkedOut = await service.checkoutObject(
          objectId: obj.id,
          objectTypeId: obj.objectTypeId,
        );

        if (checkedOut) {
          success++;
        } else {
          failed++;
        }
      }

      await _refreshActiveTab();

      if (!mounted) return;

      if (success > 0 && failed == 0) {
        SnackbarHelper.showSuccess(
          context,
          success == 1
              ? '1 object checked out'
              : '$success objects checked out',
        );
      } else if (success > 0 && failed > 0) {
        SnackbarHelper.showWarning(
          context,
          '$success objects checked out, $failed failed',
        );
      } else {
        SnackbarHelper.showError(
          context,
          failed == 1
              ? '1 object could not be checked out'
              : '$failed objects could not be checked out',
        );
      }

      _clearSelection();
    } finally {
      _setProcessing(false);
    }
  }

  // Batch undo checkout selected objects
  Future<void> _batchUndoCheckout() async {
    if (_selectedObjects.isEmpty) return;

    _setProcessing(true, "Checking in documents...");

    try {
      final service = context.read<MFilesService>();

      int success = 0;
      int failed = 0;

      for (final obj in _selectedObjects.values) {
        final checkedIn = await service.undoCheckoutObject(
          objectId: obj.id,
          objectTypeId: obj.objectTypeId,
        );

        if (checkedIn) {
          success++;
        } else {
          failed++;
        }
      }

      await _refreshActiveTab();

      if (!mounted) return;

      if (success > 0 && failed == 0) {
        SnackbarHelper.showSuccess(
          context,
          success == 1 ? '1 object checked in' : '$success objects checked in',
        );
      } else if (success > 0 && failed > 0) {
        SnackbarHelper.showWarning(
          context,
          '$success objects checked in, $failed failed',
        );
      } else {
        SnackbarHelper.showError(
          context,
          failed == 1
              ? '1 object could not be checked in'
              : '$failed objects could not be checked in',
        );
      }

      _clearSelection();
    } finally {
      _setProcessing(false);
    }
  }

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: tabs.length, vsync: this);

    _tabController.addListener(() {
      if (_tabController.indexIsChanging) return;

      setState(() {});

      _onTabChanged(_tabController.index);

      if (tabs[_tabController.index] == 'Home') {
        _resetSearch();
      }
    });

    _liveShortcutSub = LauncherShortcuts.shortcutStream.listen((type) {
      if (!mounted) return;
      _handlePendingAction(ShortcutRouter.parse(type));
      ShortcutRouter.clearStash();
    });

    WidgetsBinding.instance.addPostFrameCallback((_) => _loadInitialData());
  }

  Widget _buildDocumentBadge(MFilesService svc, ViewObject obj) {
    final isTrashed = svc.isObjectDeleted(obj.id);
    final isCheckedOut = svc.isCheckedOutLocally(obj.id) || obj.isCheckedOut;
    final ownerId = svc.checkoutOwnerId(obj.id) ?? obj.checkoutUserId;
    final badgeColor =
        (ownerId == null || ownerId == svc.mfilesUserId)
            ? const Color(0xFF0F766E)
            : const Color(0xFFDC2626);
    return Stack(
      clipBehavior: Clip.none,
      children: [
        FileTypeBadge(
          extension: svc.cachedExtensionForObject(obj.id) ?? '',
          size: 28,
          opacity: isTrashed ? 0.55 : 1.0,
        ),
        if (isTrashed)
          Positioned(
            bottom: -3,
            right: -5,
            child: Container(
              width: 15,
              height: 15,
              decoration: BoxDecoration(
                color: context.colors.surfaceElevated,
                shape: BoxShape.circle,
                border: Border.all(
                  color: context.colors.dangerText,
                  width: 1.5,
                ),
                boxShadow: [
                  BoxShadow(
                    color: context.colors.shadow,
                    blurRadius: 2,
                    offset: const Offset(0, 1),
                  ),
                ],
              ),
              child: Center(
                child: Icon(
                  Icons.remove,
                  size: 9,
                  color: context.colors.dangerText,
                ),
              ),
            ),
          )
        else if (isCheckedOut)
          Positioned(
            bottom: -3,
            right: -5,
            child: Container(
              width: 15,
              height: 15,
              decoration: BoxDecoration(
                color: badgeColor,
                shape: BoxShape.circle,
              ),
              child: const Icon(
                Icons.drive_file_rename_outline,
                size: 9,
                color: Colors.white,
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildMultiFileBadge(MFilesService svc, ViewObject obj) {
    final isTrashed = svc.isObjectDeleted(obj.id);
    return Opacity(
      opacity: isTrashed ? 0.55 : 1.0,
      child: CheckoutBadge(
        isCheckedOut: svc.isCheckedOutLocally(obj.id) || obj.isCheckedOut,
        checkoutUserId: svc.checkoutOwnerId(obj.id) ?? obj.checkoutUserId,
        child: Container(
          width: 28,
          height: 28,
          decoration: BoxDecoration(
            color: context.colors.brandTint,
            borderRadius: BorderRadius.circular(8),
          ),
          child: const Icon(
            Icons.folder_copy_rounded,
            size: 22,
            color: Color(0xFF4CAF50),
          ),
        ),
      ),
    );
  }

  // Syncs the checkout state of a list of objects with the M-Files service.
  void _syncCheckoutStateForObjects(
    MFilesService svc,
    List<ViewObject> objects,
  ) {
    for (final obj in objects) {
      svc.syncCheckoutStateFromServer(
        obj.id,
        obj.isCheckedOut,
        ownerId: obj.checkoutUserId,
      );
    }
  }

  Future<void> _loadInitialData() async {
    final service = context.read<MFilesService>();
    try {
      if (service.mfilesUserId == null) await service.fetchMFilesUserId();
      if (service.mfilesUserId == null) {
        if (mounted) Navigator.pushReplacementNamed(context, '/login');
        return;
      }
      await Future.wait([
        service.fetchObjectTypes(),
        service.fetchAllViews(),
        service.fetchRecentObjects(),
        service.fetchAssignedObjects(),
        service.fetchDeletedObjects(),
      ]);
      await service.fetchReportObjects();

      _syncCheckoutStateForObjects(service, service.recentObjects);
      _syncCheckoutStateForObjects(service, service.assignedObjects);
      _syncCheckoutStateForObjects(service, service.deletedObjects);
      _syncCheckoutStateForObjects(service, service.reportObjects);

      final pending = await ShortcutRouter.consume();
      if (mounted) _handlePendingAction(pending);
    } catch (e) {
      if (mounted) {
        await showAppInfoDialog(
          context,
          title: 'Couldn\'t Load Your Data',
          message: humanizeError(e.toString()),
          icon: Icons.cloud_off_rounded,
          iconColor: Colors.red.shade600,
        );
      }
    }
  }

  void _onTabChanged(int index) {
    if (_selectionMode) {
      _clearSelection();
      _expandedInfoItemIds.clear();
      _expandedRelationshipsItemIds.clear();
    }
    final service = context.read<MFilesService>();
    final tab = tabs[index];
    service.setActiveTab(tab);

    switch (tab) {
      case 'Recent':
        service.fetchRecentObjects(background: true);
        _syncCheckoutStateForObjects(service, service.recentObjects);
        break;
      case 'Assigned':
        service.fetchAssignedObjects(background: true);
        _syncCheckoutStateForObjects(service, service.assignedObjects);
        break;
      case 'More':
        _refreshMoreSubTab(service);
        break;
      default:
        break;
    }
  }

  void _refreshMoreSubTab(MFilesService service, {bool background = true}) {
    if (_moreSubTab == _MoreSubTab.trash) {
      service.fetchDeletedObjects(background: background);
      _syncCheckoutStateForObjects(service, service.deletedObjects);
    } else {
      service.fetchReportObjects();
      _syncCheckoutStateForObjects(service, service.reportObjects);
    }
  }

  Future<void> _refreshActiveTab() async {
    final service = context.read<MFilesService>();
    final tab = tabs[_tabController.index];
    switch (tab) {
      case 'Recent':
        await service.fetchRecentObjects();
        _syncCheckoutStateForObjects(service, service.recentObjects);
        break;
      case 'Assigned':
        await service.fetchAssignedObjects();
        _syncCheckoutStateForObjects(service, service.assignedObjects);
        break;
      case 'More':
        if (_moreSubTab == _MoreSubTab.trash) {
          await service.fetchDeletedObjects();
          _syncCheckoutStateForObjects(service, service.deletedObjects);
        } else {
          await service.fetchReportObjects();
          _syncCheckoutStateForObjects(service, service.reportObjects);
        }
        break;
      default:
        break;
    }
  }

  @override
  void dispose() {
    _homeScroll.dispose();
    _tabController.dispose();
    _searchController.dispose();
    _searchFocus.dispose();
    super.dispose();
    _liveShortcutSub?.cancel();
  }

  Future<void> _openPreview(ViewObject obj) async {
    if (_previewLoading.contains(obj.id)) return;
    setState(() => _previewLoading.add(obj.id));
    try {
      final svc = context.read<MFilesService>();
      final files = await svc.fetchObjectFiles(
        objectId: obj.id,
        objectTypeId: obj.objectTypeId,
      );

      if (!mounted) return;

      if (files.isEmpty) {
        await showAppInfoDialog(
          context,
          title: 'No File Attached',
          message: 'This object doesn\'t have any files attached to preview.',
          icon: Icons.insert_drive_file_outlined,
        );
        return;
      }

      final f = files.first;
      debugPrint(
        '🔍 fileId=${f.fileId} fileTitle=${f.fileTitle} ext=${f.extension}',
      );

      Navigator.push(
        context,
        MaterialPageRoute(
          builder:
              (_) => DocumentPreviewScreen(
                displayObjectId: obj.id,
                classId: obj.classId,
                fileId: f.fileId,
                fileTitle: f.fileTitle,
                extension: f.extension,
                reportGuid: f.reportGuid,
                objectTypeId: obj.objectTypeId,
                canDownload: true,
              ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      await showAppInfoDialog(
        context,
        title: 'Preview Failed',
        message:
            'Something went wrong loading this document. Please try again.',
        icon: Icons.error_outline_rounded,
        iconColor: Colors.red.shade600,
      );
    } finally {
      if (mounted) setState(() => _previewLoading.remove(obj.id));
    }
  }

  PreferredSizeWidget _buildHomeAppBar() {
    return AppBar(
      backgroundColor: AppColors.primary,
      elevation: 0,
      toolbarHeight: 64,
      titleSpacing: 12,
      title: GestureDetector(
        onTap: () async {
          final uri = Uri.parse('https://alignsys.tech');
          final launched = await launchUrl(
            uri,
            mode: LaunchMode.externalApplication,
          );
          if (!launched && context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Could not open Alignsys website')),
            );
          }
        },
        child: Container(
          padding: const EdgeInsets.all(4),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: Image.asset(
              'assets/alignsysnew.png',
              height: 36,
              fit: BoxFit.cover,
            ),
          ),
        ),
      ),
      actions: [
        Builder(
          builder:
              (ctx) => TextButton.icon(
                onPressed: () => _showCreateBottomSheet(ctx),
                icon: const Icon(Icons.add, size: 20, color: Colors.white),
                label: const Text(
                  'Create',
                  style: TextStyle(
                    fontSize: 14,
                    color: Colors.white,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
        ),
        const SizedBox(width: 4),
        Builder(
          builder:
              (ctx) => IconButton(
                icon: const Icon(
                  Icons.person_rounded,
                  size: 20,
                  color: Colors.white,
                ),
                onPressed: () => _showProfileMenu(ctx),
              ),
        ),
        const SizedBox(width: 4),
      ],
    );
  }

  PreferredSizeWidget _buildSelectionAppBar() {
    final allCheckedOut = _selectedObjects.values.every((o) => o.isCheckedOut);

    final allNotCheckedOut = _selectedObjects.values.every(
      (o) => !o.isCheckedOut,
    );

    return AppBar(
      backgroundColor: AppColors.primary,
      foregroundColor: Colors.white,
      elevation: 0,
      toolbarHeight: 64,

      leading: IconButton(
        icon: const Icon(Icons.arrow_back),
        onPressed: _clearSelection,
      ),

      title: Text(
        '${_selectedIds.length} selected',
        style: const TextStyle(fontWeight: FontWeight.w600),
      ),

      actions: [
        if (_selectedObjects.length == 1)
          IconButton(
            tooltip: 'Create & Link',
            icon: const Icon(Icons.add_link_rounded),
            onPressed:
                () => _showLinkCreateSheet(
                  context,
                  _selectedObjects.values.first,
                ),
          ),

        if (allNotCheckedOut)
          IconButton(
            tooltip: 'Checkout',
            icon: const Icon(Icons.lock_open),
            onPressed: _batchCheckout,
          ),

        if (allCheckedOut)
          IconButton(
            tooltip: 'Check In',
            icon: const Icon(Icons.lock),
            onPressed: _batchUndoCheckout,
          ),

        // Delete is available ONLY when none of the selected
        // objects are checked out.
        if (allNotCheckedOut)
          IconButton(
            tooltip: 'Delete',
            icon: const Icon(Icons.delete_outline),
            onPressed: _batchDelete,
          ),
        BatchActionsMenu(
          disabledValues: () {
            final svc = context.read<MFilesService>();
            final single = _selectedObjects.length == 1;
            return <String>{
              if (!single) 'copy',
              if (!single ||
                  svc.isCheckedOutLocally(_selectedObjects.values.first.id))
                'history',
            };
          }(),
          onSelected: (value) async {
            switch (value) {
              case 'history':
                if (_selectedObjects.length == 1) {
                  final obj = _selectedObjects.values.first;
                  final svc = context.read<MFilesService>();
                  if (svc.isCheckedOutLocally(obj.id)) {
                    SnackbarHelper.showWarning(
                      context,
                      'Check in this item to view its version history.',
                    );
                    break;
                  }
                  _clearSelection();
                  showVersionHistorySheet(
                    context,
                    obj: obj,
                    onRolledBack: () {
                      _refreshActiveTab();
                    },
                  );
                }
                break;

              case 'copy':
                if (_selectedObjects.length == 1) {
                  final src = _selectedObjects.values.first;
                  _clearSelection();

                  final svc = context.read<MFilesService>();
                  final objectType =
                      svc.objectTypes
                          .where((t) => t.id == src.objectTypeId)
                          .firstOrNull;

                  if (objectType == null) {
                    if (!mounted) break;
                    SnackbarHelper.showWarning(
                      context,
                      'Object type unavailable — please refresh',
                    );
                    break;
                  }

                  await svc.fetchClassProperties(src.objectTypeId, src.classId);
                  if (!mounted) break;

                  await Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder:
                          (_) => DynamicFormScreen(
                            objectType: objectType,
                            copyFrom: src,
                          ),
                    ),
                  );
                }
                break;

              case 'download':
                _setProcessing(true, "Downloading files...");
                try {
                  final svc = context.read<MFilesService>();

                  int success = 0;
                  String? lastPath;

                  for (final obj in _selectedObjects.values) {
                    try {
                      final files = await svc.fetchObjectFiles(
                        objectId: obj.id,
                        objectTypeId: obj.objectTypeId,
                      );

                      if (files.isEmpty) continue;

                      final file = files.first;

                      lastPath = await svc.downloadAndSaveFile(
                        displayObjectId: obj.id,
                        classId: obj.classId,
                        fileId: file.fileId,
                        reportGuid: file.reportGuid,
                        fileTitle: file.fileTitle,
                        extension: file.extension,
                      );

                      success++;
                    } catch (e) {
                      debugPrint(e.toString());
                    }
                  }

                  if (!mounted) return;

                  if (success == 1 && lastPath != null) {
                    SnackbarHelper.showSuccess(
                      context,
                      'Downloaded to: $lastPath',
                    );
                  } else if (success > 1 && lastPath != null) {
                    final folder = lastPath.substring(
                      0,
                      lastPath.lastIndexOf('/'),
                    );
                    SnackbarHelper.showSuccess(
                      context,
                      'Downloaded $success files to: $folder',
                    );
                  } else {
                    SnackbarHelper.showSuccess(
                      context,
                      'Downloaded $success files',
                    );
                  }

                  _clearSelection();
                } finally {
                  _setProcessing(false);
                }

                break;

              case 'convertPdf':
                _setProcessing(true, "Converting to PDF...");
                try {
                  final svc = context.read<MFilesService>();

                  int converted = 0;

                  for (final obj in _selectedObjects.values) {
                    try {
                      final files = await svc.fetchObjectFiles(
                        objectId: obj.id,
                        objectTypeId: obj.objectTypeId,
                      );

                      if (files.isEmpty) continue;

                      await svc.convertToPdf(
                        objectId: obj.id,
                        classId: obj.classId,
                        fileId: files.first.fileId,
                        overWriteOriginal: false,
                        separateFile: true,
                      );

                      converted++;
                    } catch (e) {
                      debugPrint(e.toString());
                    }
                  }

                  if (!mounted) return;

                  SnackbarHelper.showSuccess(
                    context,
                    'Converted $converted ${converted == 1 ? "document" : "documents"} to PDF',
                  );

                  _clearSelection();
                } finally {
                  _setProcessing(false);
                }

                break;
            }
          },
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return LoadingOverlay(
      isLoading: _scanLoading,
      message: _scanMessage,
      child: SafeArea(
        top: false,
        child: Stack(
          children: [
            Scaffold(
              backgroundColor: context.colors.surface,
              appBar:
                  _selectionMode ? _buildSelectionAppBar() : _buildHomeAppBar(),
              floatingActionButton:
                  !_selectionMode && _tabController.index == 0
                      ? FloatingActionButton.extended(
                        onPressed: _startDocumentScan,
                        label: const Text('Scan'),
                        icon: const Icon(Icons.document_scanner_rounded),
                        backgroundColor: AppColors.primary,
                        foregroundColor: Colors.white,
                      )
                      : null,
              floatingActionButtonLocation:
                  FloatingActionButtonLocation.endFloat,
              body: NetworkBanner(
                child: Column(
                  children: [
                    if (_selectionMode) ...[
                      _buildSelectAllBar(),
                      const SizedBox(height: 2),
                    ],

                    _selectionMode
                        ? _buildSelectionSearchBar()
                        : _buildSearchBar(),
                    const SizedBox(height: _sectionSpacing),

                    if (!_selectionMode) ...[
                      _buildTabBar(),
                      const SizedBox(height: _sectionSpacing),
                    ],

                    Expanded(
                      child: TabBarView(
                        controller: _tabController,
                        physics: const ClampingScrollPhysics(),
                        children: [
                          _buildHomeTab(),
                          _buildRecentTab(),
                          _buildAssignedTab(),
                          _buildMoreTab(),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            // ── Vault-switching overlay ──────────────────────────────────────
            if (_switchingVault)
              Positioned.fill(
                child: Container(
                  color: AppColors.primary,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: Image.asset(
                          'assets/alignsysnew.png',
                          height: 70,
                          fit: BoxFit.contain,
                        ),
                      ),
                      const SizedBox(height: 40),
                      const FlashingDots(),
                      const SizedBox(height: 24),
                      Text(
                        'Switching to $_switchingVaultName',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          decoration: TextDecoration.none,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            if (_isProcessing)
              Positioned.fill(
                child: ColoredBox(
                  color: Colors.black45,
                  child: Center(
                    child: ProcessingDialog(operation: _processingText),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  // ── Search bar ────────────────────────────────────────────────────────────

  Widget _buildSearchBar() {
    final hasText = _searchController.text.trim().isNotEmpty;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withOpacity(0.05),
              blurRadius: 10,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: GestureDetector(
          onTap: () {
            _searchFocus.unfocus();
            Navigator.push(
              context,
              MaterialPageRoute(
                builder:
                    (_) => SearchResultsScreen(
                      initialQuery: _searchController.text.trim(),
                    ),
              ),
            ).then((_) => _resetSearch());
          },
          child: AbsorbPointer(
            child: TextField(
              controller: _searchController,
              focusNode: _searchFocus,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                hintText: 'Search...',
                hintStyle: TextStyle(color: context.colors.textTertiary),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none,
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none,
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide(
                    color: context.colors.brand,
                    width: 2,
                  ),
                ),
                filled: true,
                fillColor: context.colors.surfaceElevated,
                contentPadding: const EdgeInsets.symmetric(
                  vertical: 14,
                  horizontal: 16,
                ),
                prefixIcon: Icon(Icons.search, color: context.colors.textTertiary),
                suffixIconConstraints: BoxConstraints(
                  minHeight: 40,
                  minWidth: hasText ? 48 : 0,
                ),
                suffixIcon:
                    hasText
                        ? IconButton(
                          icon: Icon(Icons.close, color: context.colors.textTertiary),
                          onPressed: () {
                            _searchController.clear();
                            setState(() => _searchQuery = '');
                            _searchFocus.unfocus();
                          },
                        )
                        : null,
              ),
              onChanged: (v) {
                setState(() => _searchQuery = v.trim());
                if (v.trim().isNotEmpty) _executeSearch();
              },
              onSubmitted: (_) => _executeSearch(),
            ),
          ),
        ),
      ),
    );
  }

  // ── Selection filter bar ─────────────────────────────────────────────────
  Widget _buildSelectionSearchBar() {
    final hasText = _selectionFilterController.text.trim().isNotEmpty;

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withOpacity(0.05),
              blurRadius: 10,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: TextField(
          controller: _selectionFilterController,
          textInputAction: TextInputAction.search,
          decoration: InputDecoration(
            hintText: 'Filter items...',
            hintStyle: TextStyle(color: Colors.grey.shade400),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(
                color: Color.fromRGBO(25, 76, 129, 1),
                width: 2,
              ),
            ),
            filled: true,
            fillColor: context.colors.surfaceElevated,
            contentPadding: const EdgeInsets.symmetric(
              vertical: 14,
              horizontal: 16,
            ),
            prefixIcon: Icon(Icons.search, color: Colors.grey.shade400),
            suffixIcon:
                hasText
                    ? IconButton(
                      icon: Icon(Icons.close, color: Colors.grey.shade400),
                      onPressed: () {
                        _selectionFilterController.clear();

                        setState(() {
                          _selectionFilter = '';
                        });
                      },
                    )
                    : null,
          ),
          onChanged: (value) {
            setState(() {
              _selectionFilter = value.trim();
            });
          },
        ),
      ),
    );
  }

  // ── Select All bar ───────────────────────────────────────────────────────
  Widget _buildSelectAllBar() {
    return Material(
      color: context.colors.surfaceElevated,
      child: Column(
        children: [
          InkWell(
            onTap: _toggleSelectAll,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              child: Row(
                children: [
                  AnimatedSwitcher(
                    duration: const Duration(milliseconds: 200),
                    child: Icon(
                      _allSelected
                          ? Icons.check_box
                          : Icons.check_box_outline_blank,
                      key: ValueKey(_allSelected),
                      color: context.colors.brand,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      _allSelected
                          ? 'Deselect All'
                          : 'Select All (${_currentObjects.length})',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: context.colors.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          Divider(height: 1, thickness: 1, color: context.colors.divider),
        ],
      ),
    );
  }

  // ── Tab bar ───────────────────────────────────────────────────────────────

  Widget _buildTabBar() {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 12),
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: context.colors.surfaceElevated,
        borderRadius: BorderRadius.circular(12),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.05),
            blurRadius: 10,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: TabBar(
        controller: _tabController,
        isScrollable: false,
        tabAlignment: TabAlignment.fill,
        padding: EdgeInsets.zero,
        labelPadding: EdgeInsets.zero,
        indicatorPadding: const EdgeInsets.all(4),
        dividerColor: Colors.transparent,
        indicator: BoxDecoration(
          color: AppColors.primary,
          borderRadius: BorderRadius.circular(8),
        ),
        labelColor: Colors.white,
        unselectedLabelColor: context.colors.textSecondary,
        labelStyle: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
        unselectedLabelStyle: const TextStyle(
          fontWeight: FontWeight.w500,
          fontSize: 13,
        ),
        tabs: [
          _buildTab(Icons.home_rounded, 'Home'),
          _buildTab(Icons.history_rounded, 'Recent'),
          _buildAssignedTab2(),
          _buildTab(Icons.more_horiz_rounded, 'More'),
        ],
        onTap: _onTabChanged,
      ),
    );
  }

  Widget _buildTab(IconData icon, String label) {
    return Tab(
      height: 36,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 16),
            const SizedBox(width: 6),
            Text(label),
          ],
        ),
      ),
    );
  }

  Widget _buildAssignedTab2() {
    return Consumer<MFilesService>(
      builder: (context, service, _) {
        final count = service.assignedObjects.length;
        return Tab(
          height: 36,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8), // was 12
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Stack(
                    clipBehavior: Clip.none,
                    children: [
                      const Icon(Icons.assignment_rounded, size: 16),
                      if (count > 0)
                        Positioned(
                          top: -6,
                          right: -8,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 4,
                              vertical: 1,
                            ),
                            constraints: const BoxConstraints(minWidth: 16),
                            decoration: BoxDecoration(
                              color: Colors.red,
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: Colors.white,
                                width: 1.2,
                              ),
                            ),
                            child: Text(
                              count > 99 ? '99+' : '$count',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 9,
                                fontWeight: FontWeight.w800,
                                height: 1.2,
                              ),
                              textAlign: TextAlign.center,
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(width: 2),
                  const Text('Assigned', overflow: TextOverflow.ellipsis),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  // ── Tab content ───────────────────────────────────────────────────────────

  Widget _buildHomeTab() {
    return Consumer<MFilesService>(
      builder: (context, service, _) {
        if (service.isLoading && service.allViews.isEmpty) {
          return const Center(child: CircularProgressIndicator());
        }
        if (service.viewsError != null && service.allViews.isEmpty) {
          return _buildErrorState(humanizeError(service.viewsError!));
        }
        final commonSorted = _sortedViews(service.commonViews);
        final otherSorted = _sortedViews(service.otherViews);
        return RefreshIndicator(
          onRefresh: service.fetchAllViews,
          child: Scrollbar(
            controller: _homeScroll,
            interactive: true,
            thickness: 6,
            radius: const Radius.circular(8),
            child: ListView(
              primary: false,
              controller: _homeScroll,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              children: [
                _buildSection(
                  title: 'Common Views',
                  count: commonSorted.length,
                  expanded: _commonExpanded,
                  onToggle:
                      () => setState(() => _commonExpanded = !_commonExpanded),
                  items: commonSorted,
                  emptyText: 'No common views',
                  leadingIcon: Icons.star_rounded,
                ),
                const SizedBox(height: 10),
                _buildSection(
                  title: 'Other Views',
                  count: otherSorted.length,
                  expanded: _otherExpanded,
                  onToggle:
                      () => setState(() => _otherExpanded = !_otherExpanded),
                  items: otherSorted,
                  emptyText: 'No views available',
                  leadingIcon: Icons.folder_rounded,
                ),
                // Extra bottom padding so FAB doesn't overlap last row
                const SizedBox(height: 80),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildSection({
    required String title,
    required int count,
    required bool expanded,
    required VoidCallback onToggle,
    required List<ViewItem> items,
    required String emptyText,
    required IconData leadingIcon,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildSectionHeaderRow(
          title: title,
          count: count,
          expanded: expanded,
          onTap: onToggle,
          icon: leadingIcon,
        ),
        AnimatedSize(
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeInOut,
          child:
              expanded
                  ? Column(
                    children: [
                      const SizedBox(height: 8),
                      if (items.isEmpty)
                        _buildEmptySection(emptyText)
                      else
                        Container(
                          decoration: BoxDecoration(
                            color: context.colors.surfaceElevated,
                            borderRadius: BorderRadius.circular(12),
                            boxShadow: [
                              BoxShadow(
                                color: context.colors.shadow,
                                blurRadius: 10,
                                offset: const Offset(0, 2),
                              ),
                            ],
                          ),
                          child: Column(children: _buildFlatViewRows(items)),
                        ),
                    ],
                  )
                  : const SizedBox.shrink(),
        ),
      ],
    );
  }

  Widget _buildSectionHeaderRow({
    required String title,
    required int count,
    required bool expanded,
    required VoidCallback onTap,
    required IconData icon,
  }) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
          decoration: BoxDecoration(
            color: context.colors.brandTint,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: context.colors.brand.withOpacity(0.15),
              width: 1,
            ),
          ),
          child: Row(
            children: [
              Icon(icon, size: 20, color: context.colors.brand),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: context.colors.brand,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: context.colors.brandTintStrong,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  '$count',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: context.colors.brand,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Icon(
                expanded
                    ? Icons.keyboard_arrow_up_rounded
                    : Icons.keyboard_arrow_down_rounded,
                color: context.colors.brand,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildEmptySection(String text) {
    return Container(
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: context.colors.surfaceElevated,
        borderRadius: BorderRadius.circular(12),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.05),
            blurRadius: 10,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Center(
        child: Column(
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: context.colors.surfaceSunken,
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.folder_open_rounded,
                size: 32,
                color: context.colors.textTertiary,
              ),
            ),
            const SizedBox(height: 12),
            Text(
              text,
              style: TextStyle(
                color: context.colors.textSecondary,
                fontSize: 14,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildFlatViewRows(List<ViewItem> views) {
    final rows = <Widget>[];
    for (int i = 0; i < views.length; i++) {
      rows.add(_buildFlatViewRow(views[i]));
      if (i != views.length - 1) {
        rows.add(
          Divider(height: 1, thickness: 1, color: context.colors.divider),
        );
      }
    }
    return rows;
  }

  Widget _buildFlatViewRow(ViewItem view) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () {
          final service = context.read<MFilesService>();
          final isCommon = service.commonViews.any((v) => v.id == view.id);
          Navigator.push(
            context,
            MaterialPageRoute(
              builder:
                  (_) => ViewDetailsScreen(
                    view: view,
                    parentSection: isCommon ? 'Common Views' : 'Other Views',
                  ),
            ),
          );
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
          child: Row(
            children: [
              // Original blue rounded-square icon container
              Container(
                padding: const EdgeInsets.all(7),
                decoration: BoxDecoration(
                  color: context.colors.brandTint,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(
                  Icons.grid_view_rounded,
                  size: 18,
                  color: context.colors.brand,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  view.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w400,
                    letterSpacing: -0.1,
                    color: context.colors.textPrimary,
                  ),
                ),
              ),
              if (view.count > 0) ...[
                const SizedBox(width: 8),
                Text(
                  '${view.count}',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w400,
                    color: context.colors.textTertiary,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
              const SizedBox(width: 6),
              Icon(
                Icons.chevron_right_rounded,
                size: 16,
                color: context.colors.textTertiary,
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ── Object-list tabs ──────────────────────────────────────────────────────

  Widget _buildRecentTab() {
    return _buildObjectList(
      selector:
          (s) => _searchQuery.isNotEmpty ? s.searchResults : s.recentObjects,
      emptyIcon: Icons.history_rounded,
      emptyText:
          _searchQuery.isNotEmpty ? 'No results found' : 'No recent items',
      emptySubtext:
          _searchQuery.isNotEmpty
              ? 'Try a different search term'
              : 'Items you open will appear here',
      onRefresh:
          (s) =>
              _searchQuery.isNotEmpty
                  ? s.searchVault(_searchQuery)
                  : s.fetchRecentObjects(),
      onLongPress: (obj) async {
        _toggleSelection(obj);
      },
      errorSelector: (s) => s.recentError,
    );
  }

  Widget _buildAssignedTab() {
    return _buildObjectList(
      selector: (s) => s.assignedObjects,
      emptyIcon: Icons.assignment_rounded,
      emptyText: 'No assigned items',
      emptySubtext: 'Items assigned to you will appear here',
      onRefresh: (s) => s.fetchAssignedObjects(),
      onLongPress: (obj) async {
        _toggleSelection(obj);
      },
      errorSelector: (s) => s.assignedError,
    );
  }

  Widget _buildDeletedTab() {
    return _buildObjectList(
      selector: (s) => s.deletedObjects,
      emptyIcon: Icons.delete_outline_rounded,
      emptyText: 'No deleted items',
      emptySubtext: 'Deleted items will appear here',
      onRefresh: (s) => s.fetchDeletedObjects(),
      onLongPress:
          (obj) => showLongPressRestoreSheet(
            context,
            obj: obj,
            onRestored: _refreshActiveTab,
          ),
      errorSelector: (s) => s.deletedError,
    );
  }

  Widget _buildReportsTab() {
    return _buildObjectList(
      selector: (s) => s.reportObjects,
      emptyIcon: Icons.analytics_outlined,
      emptyText: 'No reports found',
      emptySubtext: 'Reports will appear here when available',
      onRefresh: (s) => s.fetchReportObjects(),
      onLongPress: (obj) async {
        _toggleSelection(obj);
      },
      errorSelector: (s) => s.reportError,
    );
  }

  Widget _buildMoreTab() {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
          child: _buildMoreSubTabSelector(),
        ),
        const SizedBox(height: 6),
        Expanded(
          child:
              _moreSubTab == _MoreSubTab.trash
                  ? _buildDeletedTab()
                  : _buildReportsTab(),
        ),
      ],
    );
  }

  Widget _buildMoreSubTabSelector() {
    return Consumer<MFilesService>(
      builder: (context, service, _) {
        return Container(
          padding: const EdgeInsets.all(4),
          decoration: BoxDecoration(
            color: context.colors.surfaceElevated,
            borderRadius: BorderRadius.circular(12),
            boxShadow: [
              BoxShadow(
                color: context.colors.shadow,
                blurRadius: 10,
                offset: const Offset(0, 2),
              ),
            ],
          ),
          child: Row(
            children: [
              Expanded(
                child: _buildMoreSubTabButton(
                  icon: Icons.delete_outline_rounded,
                  label: 'Trash',
                  count: service.deletedObjects.length,
                  selected: _moreSubTab == _MoreSubTab.trash,
                  onTap: () => _selectMoreSubTab(_MoreSubTab.trash, service),
                ),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: _buildMoreSubTabButton(
                  icon: Icons.analytics_outlined,
                  label: 'Reports',
                  count: service.reportObjects.length,
                  selected: _moreSubTab == _MoreSubTab.reports,
                  onTap: () => _selectMoreSubTab(_MoreSubTab.reports, service),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  void _selectMoreSubTab(_MoreSubTab subTab, MFilesService service) {
    if (_moreSubTab == subTab) return;
    setState(() => _moreSubTab = subTab);
    _refreshMoreSubTab(service);
  }

  // ── Pending shortcut actions ─────────────────────────────────────────────
  void _handlePendingAction(PendingShortcutAction action) {
    switch (action) {
      case PendingShortcutAction.create:
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => _showCreateBottomSheet(context),
        );
        break;
      case PendingShortcutAction.scan:
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => _startDocumentScan(),
        );
        break;
      case PendingShortcutAction.search:
        _tabController.animateTo(0); // Home tab, where the search bar lives
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => _searchFocus.requestFocus(),
        );
        break;
      case PendingShortcutAction.assigned:
        _tabController.animateTo(2); // tabs[2] == 'Assigned'
        _onTabChanged(2);
        break;
      case PendingShortcutAction.none:
        break;
    }
  }

  Widget _buildMoreSubTabButton({
    required IconData icon,
    required String label,
    required int count,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          padding: const EdgeInsets.symmetric(vertical: 10),
          decoration: BoxDecoration(
            color: selected ? AppColors.primary : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: 16,
                color: selected ? Colors.white : context.colors.textSecondary,
              ),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: selected ? Colors.white : context.colors.textSecondary,
                ),
              ),
              if (count > 0) ...[
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 1,
                  ),
                  constraints: const BoxConstraints(minWidth: 18),
                  decoration: BoxDecoration(
                    color:
                        selected ? Colors.white.withOpacity(0.25) : Colors.red,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    count > 99 ? '99+' : '$count',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w800,
                      color: Colors.white,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildObjectList({
    required List<ViewObject> Function(MFilesService) selector,
    required IconData emptyIcon,
    required String emptyText,
    required String emptySubtext,
    required Future<void> Function(MFilesService) onRefresh,
    required Future<void> Function(ViewObject) onLongPress,
    String? Function(MFilesService)? errorSelector,
  }) {
    return Consumer<MFilesService>(
      builder: (context, service, _) {
        final objects = selector(service);

        final visibleObjects =
            _selectionMode && _selectionFilter.isNotEmpty
                ? objects.where((obj) {
                  final q = _selectionFilter.toLowerCase();

                  return obj.title.toLowerCase().contains(q) ||
                      obj.objectTypeName.toLowerCase().contains(q) ||
                      obj.displayId.toLowerCase().contains(q);
                }).toList()
                : objects;

        errorSelector?.call(service);
        if (service.isLoading && objects.isEmpty) {
          return const Center(child: CircularProgressIndicator());
        }
        if (objects.isEmpty) {
          return RefreshIndicator(
            onRefresh: () => onRefresh(service),
            child: ListView(
              primary: false,
              physics: const AlwaysScrollableScrollPhysics(),
              children: [
                SizedBox(height: MediaQuery.of(context).size.height * 0.18),
                _buildEmptyState(
                  emptyIcon,
                  emptyText,
                  emptySubtext,
                  onRetry: () => onRefresh(service),
                ),
              ],
            ),
          );
        }
        return RefreshIndicator(
          onRefresh: () => onRefresh(service),
          child: Scrollbar(
            interactive: true,
            thickness: 6,
            radius: const Radius.circular(8),
            child: ListView.builder(
              primary: true,
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.all(10),
              itemCount: visibleObjects.length,
              itemBuilder:
                  (context, index) => _buildCompactObjectRow(
                    visibleObjects[index],
                    onLongPress,
                  ),
            ),
          ),
        );
      },
    );
  }

  // ── Object row ────────────────────────────────────────────────────────────
  Widget _buildCompactObjectRow(
    ViewObject obj,
    Future<void> Function(ViewObject) onLongPress,
  ) {
    final type = obj.objectTypeName.trim();
    final idPart =
        obj.displayId.trim().isNotEmpty ? obj.displayId.trim() : '${obj.id}';
    final subtitle = type.isEmpty ? 'ID $idPart' : '$type • ID $idPart';

    final svc = context.watch<MFilesService>();
    final objIcon = _iconForObj(svc, obj);

    final bool isDocument = _isDocumentObj(svc, obj);
    final bool isMultiFileObj = svc.isMultiFile(
      objectTypeId: obj.objectTypeId,
      isSingleFile: obj.isSingleFile,
    );

    // isDeleted check: effective tab resolves to 'Trash' even when nested
    // inside the More tab.
    final bool isTrashTab = _effectiveTabName == 'Trash';

    // On the Trash tab there's nothing to expand — no relationships, no
    // info dropdown. Just identify the item and offer Restore.
    final bool canExpand = obj.id != 0 && !isTrashTab;

    final bool infoExpanded =
        canExpand && _expandedInfoItemIds.contains(obj.id);
    final bool relationshipsExpanded =
        canExpand && _expandedRelationshipsItemIds.contains(obj.id);

    if (canExpand && svc.cachedHasRelationships(obj.id) == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        svc.ensureRelationshipsPresenceForObject(
          objectId: obj.id,
          objectTypeId: obj.objectTypeId,
          versionId: obj.versionId,
          notify: true,
        );
      });
    }

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color:
            _isSelected(obj.id)
                ? context.colors.brandTintStrong
                : context.colors.surfaceElevated,
        borderRadius: BorderRadius.circular(12),

        //ADDED: Softer, multi-layered elevation for the expanded state
        boxShadow:
            (infoExpanded || relationshipsExpanded)
                ? [
                  BoxShadow(
                    color: context.colors.shadow,
                    blurRadius: 24,
                    offset: const Offset(0, 8),
                  ),
                  BoxShadow(
                    color: context.colors.shadow,
                    blurRadius: 6,
                    offset: const Offset(0, 2),
                  ),
                ]
                : [
                  BoxShadow(
                    color: context.colors.shadow,
                    blurRadius: 10,
                    offset: const Offset(0, 2),
                  ),
                ],
      ),
      child: Column(
        children: [
          Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () async {
                if (_selectionMode) {
                  _toggleSelection(obj);
                  return;
                }

                await Navigator.push<bool>(
                  context,
                  MaterialPageRoute(
                    builder: (_) => ObjectDetailsScreen(obj: obj),
                  ),
                );
                if (mounted) {
                  await context.read<MFilesService>().fetchRecentObjects();
                }
              },
              onLongPress:
                  canLongPress(obj, context, _effectiveTabName)
                      ? () => onLongPress(obj)
                      : null,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
                child: Row(
                  children: [
                    // Relationships chevron (non-trash only)
                    if (canExpand &&
                        svc.cachedHasRelationships(obj.id) == true) ...[
                      Material(
                        color: Colors.transparent,
                        child: InkWell(
                          onTap:
                              () => setState(() {
                                if (_expandedRelationshipsItemIds.contains(
                                  obj.id,
                                )) {
                                  _expandedRelationshipsItemIds.remove(obj.id);
                                } else {
                                  _expandedRelationshipsItemIds.add(obj.id);
                                  _expandedInfoItemIds.remove(
                                    obj.id,
                                  ); // keep per-item mutual exclusion
                                }
                              }),
                          borderRadius: BorderRadius.circular(4),
                          child: Padding(
                            padding: const EdgeInsets.all(4),
                            child: Icon(
                              relationshipsExpanded
                                  ? Icons.expand_more
                                  : Icons.chevron_right,
                              size: 18,
                              color: AppColors.primary,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                    ] else
                      const SizedBox(width: 4),

                    // Badge / icon
                    AnimatedSwitcher(
                      duration: const Duration(milliseconds: 180),
                      child:
                          _isSelected(obj.id)
                              ? Container(
                                key: const ValueKey('selected'),
                                width: 42,
                                height: 42,
                                decoration: const BoxDecoration(
                                  color: AppColors.primary,
                                  shape: BoxShape.circle,
                                ),
                                child: const Icon(
                                  Icons.check,
                                  color: Colors.white,
                                  size: 24,
                                ),
                              )
                              : Container(
                                key: const ValueKey('normal'),
                                child:
                                    isDocument
                                        ? _buildDocumentBadge(svc, obj)
                                        : isMultiFileObj
                                        ? _buildMultiFileBadge(svc, obj)
                                        : CheckoutBadge(
                                          isCheckedOut:
                                              svc.isCheckedOutLocally(obj.id) ||
                                              obj.isCheckedOut,
                                          checkoutUserId:
                                              svc.checkoutOwnerId(obj.id) ??
                                              obj.checkoutUserId,
                                          child: Container(
                                            width: 28,
                                            height: 28,
                                            child: Icon(
                                              objIcon,
                                              size: 28,
                                              color: AppColors.primary,
                                            ),
                                          ),
                                        ),
                              ),
                    ),

                    const SizedBox(width: 12),

                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            obj.title,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: context.colors.textPrimary,
                              height: 1.2,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: context.colors.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),

                    //if (!_selectionMode)
                    if (isTrashTab) ...[
                      const SizedBox(width: 8),
                      _buildRestoreButton(obj, onLongPress),
                    ] else ...[
                      // Eye icon for document objects
                      if (isDocument) ...[
                        const SizedBox(width: 6),
                        GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => _openPreview(obj),
                          child: Container(
                            padding: const EdgeInsets.all(6),
                            decoration: BoxDecoration(
                              color: context.colors.brandTint,
                              shape: BoxShape.circle,
                            ),
                            child:
                                _previewLoading.contains(obj.id)
                                    ? SizedBox(
                                      width: 18,
                                      height: 18,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        valueColor:
                                            AlwaysStoppedAnimation<Color>(
                                              context.colors.brand,
                                            ),
                                      ),
                                    )
                                    : Icon(
                                      Icons.remove_red_eye_outlined,
                                      size: 18,
                                      color: context.colors.brand,
                                    ),
                          ),
                        ),
                      ],

                      // Info icon
                      if (canExpand) ...[
                        const SizedBox(width: 8),
                        Material(
                          color: Colors.transparent,
                          child: InkWell(
                            onTap:
                                () => setState(() {
                                  if (_expandedInfoItemIds.contains(obj.id)) {
                                    _expandedInfoItemIds.remove(obj.id);
                                  } else {
                                    _expandedInfoItemIds.add(obj.id);
                                    _expandedRelationshipsItemIds.remove(
                                      obj.id,
                                    );
                                  }
                                }),
                            borderRadius: BorderRadius.circular(20),
                            child: Container(
                              padding: const EdgeInsets.all(6),
                              decoration: BoxDecoration(
                                color:
                                    infoExpanded
                                        ? context.colors.brandTintStrong
                                        : context.colors.brandTint,
                                shape: BoxShape.circle,
                              ),
                              child: Icon(
                                infoExpanded
                                    ? Icons.keyboard_arrow_up_rounded
                                    : Icons.info_outline,
                                size: 18,
                                color: context.colors.brand,
                              ),
                            ),
                          ),
                        ),
                      ] else
                        Icon(
                          Icons.chevron_right_rounded,
                          size: 20,
                          color: context.colors.textTertiary,
                        ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          if (infoExpanded && canExpand) ...[
            Divider(height: 1, color: context.colors.divider),
            ObjectInfoDropdown(obj: obj, isDeleted: isTrashTab),
          ],
          if (relationshipsExpanded && canExpand) ...[
            Divider(height: 1, color: context.colors.divider),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: RelationshipsDropdown(
                key: ValueKey('rel_${obj.id}'),
                obj: obj,
                initiallyExpanded: true,
              ),
            ),
          ],
        ],
      ),
    );
  }

  // New: clear, tappable Restore pill for the Trash tab.
  Widget _buildRestoreButton(
    ViewObject obj,
    Future<void> Function(ViewObject) onRestore,
  ) {
    final c = context.colors;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () => onRestore(obj),
        borderRadius: BorderRadius.circular(20),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            // Soft tinted background
            color: c.brandTint,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: c.brand.withOpacity(0.35)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Brand color for icon
              Icon(Icons.restore_rounded, size: 16, color: c.brand),
              const SizedBox(width: 6),
              Text(
                'Restore',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  // Brand color for text
                  color: c.brand,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ── Empty / error states ──────────────────────────────────────────────────
  Widget _buildEmptyState(
    IconData icon,
    String text,
    String subtext, {
    VoidCallback? onRetry,
  }) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.all(24),
              decoration: BoxDecoration(
                color: context.colors.surfaceSunken,
                shape: BoxShape.circle,
              ),
              child: Icon(icon, size: 48, color: context.colors.textTertiary),
            ),
            const SizedBox(height: 20),
            Text(
              text,
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w600,
                color: context.colors.textPrimary,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            Text(
              subtext,
              style: TextStyle(
                fontSize: 14,
                color: context.colors.textSecondary,
              ),
              textAlign: TextAlign.center,
            ),
            if (onRetry != null) ...[
              const SizedBox(height: 16),
              OutlinedButton.icon(
                onPressed: onRetry,
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('Retry'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppColors.primary,
                  side: BorderSide(color: AppColors.primary.withOpacity(0.3)),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 24,
                    vertical: 12,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildErrorState(String error) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.all(24),
              decoration: BoxDecoration(
                color: context.colors.dangerSurface,
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.error_outline_rounded,
                size: 48,
                color: context.colors.dangerText,
              ),
            ),
            const SizedBox(height: 20),
            Text(
              'Oops! Something went wrong',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w600,
                color: context.colors.textPrimary,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            Text(
              error,
              style: TextStyle(
                fontSize: 14,
                color: context.colors.textSecondary,
              ),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }

  // ── Search ────────────────────────────────────────────────────────────────

  void _resetSearch({bool clearResults = true}) {
    _searchController.clear();
    _searchFocus.unfocus();
    if (mounted) setState(() => _searchQuery = '');
    if (clearResults) context.read<MFilesService>().clearSearchResults();
  }

  Future<void> _executeSearch() async {
    if (_searchQuery.isEmpty) return;
    _searchFocus.unfocus();
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => SearchResultsScreen(initialQuery: _searchQuery),
      ),
    );
    _resetSearch();
  }

  // ── Scan document ──────────────────────────────────────────
  Future<void> _startDocumentScan() async {
    try {
      final service = context.read<MFilesService>();

      final docType = service.objectTypes.firstWhere(
        (t) => t.isDocument,
        orElse: () => service.objectTypes.first,
      );

      final pdfFile = await ScanDocumentFlow.captureAndConvert(
        context,
        onStatusChange: (message) {
          if (!mounted) return;
          setState(() {
            _scanLoading = message != null;
            _scanMessage = message;
          });
        },
      );

      if (pdfFile == null) return;

      await Navigator.of(context).push(
        MaterialPageRoute(
          builder:
              (_) =>
                  DynamicFormScreen(objectType: docType, scannedFile: pdfFile),
        ),
      );
    } catch (e, st) {
      debugPrint("HOME ERROR");
      debugPrint(e.toString());
      debugPrint(st.toString());
    } finally {
      if (mounted) {
        setState(() {
          _scanLoading = false;
          _scanMessage = null;
        });
      }
    }
  }

  // ── Create bottom sheet ───────────────────────────────────────────────────
  void _showCreateBottomSheet(BuildContext context) {
    final service = context.read<MFilesService>();
    final svc = context.read<MFilesService>();
    if (service.objectTypes.isEmpty) {
      showAppInfoDialog(
        context,
        title: 'Still Loading, check your internet connection',
        message:
            'Object types haven\'t finished loading yet. Please wait a moment and try again.',
        icon: Icons.hourglass_empty_rounded,
        iconColor: Colors.orange.shade700,
      );
      return;
    }

    final sortedTypes = [
      ...service.objectTypes.where((t) => t.isDocument),
      ...([...service.objectTypes.where((t) => !t.isDocument)]..sort(
        (a, b) =>
            a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase()),
      )),
    ];

    final searchController = TextEditingController();
    final searchFocusNode = FocusNode();

    final List<_CreateEntry> allEntries = [
      const _CreateEntry.scan(),
      const _CreateEntry.template(),
      ...sortedTypes.map((t) => _CreateEntry.objectType(t)),
    ];
    List<_CreateEntry> filteredEntries = List.from(allEntries);
    bool showSearch = false;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder:
          (_) => StatefulBuilder(
            builder:
                (ctx, setSheet) => Container(
                  decoration: BoxDecoration(
                    color: context.colors.surfaceElevated,
                    borderRadius: BorderRadius.vertical(
                      top: Radius.circular(20),
                    ),
                  ),
                  padding: EdgeInsets.only(
                    left: 20,
                    right: 20,
                    top: 14,
                    bottom: MediaQuery.of(ctx).viewInsets.bottom + 20,
                  ),
                  constraints: BoxConstraints(
                    maxHeight: MediaQuery.of(context).size.height * 0.8,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 40,
                        height: 4,
                        decoration: BoxDecoration(
                          color: Colors.grey.shade300,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                      const SizedBox(height: 20),
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: AppColors.primary.withOpacity(0.1),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: const Icon(
                              Icons.add_circle_outline_rounded,
                              color: AppColors.primary,
                              size: 24,
                            ),
                          ),
                          const SizedBox(width: 12),
                          const Expanded(
                            child: Text(
                              'Create New',
                              style: TextStyle(
                                fontSize: 20,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          IconButton(
                            icon: Icon(
                              Icons.search_rounded,
                              color:
                                  showSearch
                                      ? AppColors.primary
                                      : Colors.grey.shade700,
                            ),
                            onPressed: () {
                              setSheet(() {
                                showSearch = !showSearch;
                                if (!showSearch) {
                                  searchController.clear();
                                  filteredEntries = List.from(allEntries);
                                } else {
                                  WidgetsBinding.instance.addPostFrameCallback((
                                    _,
                                  ) {
                                    searchFocusNode.requestFocus();
                                  });
                                }
                              });
                            },
                          ),
                          IconButton(
                            icon: const Icon(Icons.close, color: Colors.grey),
                            onPressed: () => Navigator.pop(ctx),
                          ),
                        ],
                      ),
                      AnimatedSize(
                        duration: const Duration(milliseconds: 200),
                        curve: Curves.easeInOut,
                        child:
                            showSearch
                                ? Padding(
                                  padding: const EdgeInsets.only(top: 12),
                                  child: TextField(
                                    controller: searchController,
                                    focusNode: searchFocusNode,
                                    decoration: InputDecoration(
                                      hintText: 'Search...',
                                      hintStyle: TextStyle(
                                        color: Colors.grey.shade400,
                                        fontSize: 14,
                                      ),
                                      prefixIcon: Icon(
                                        Icons.search,
                                        color: Colors.grey.shade400,
                                        size: 20,
                                      ),
                                      filled: true,
                                      fillColor: context.colors.inputFill,
                                      border: OutlineInputBorder(
                                        borderRadius: BorderRadius.circular(12),
                                        borderSide: BorderSide(
                                          color: context.colors.inputBorder,
                                        ),
                                      ),
                                      enabledBorder: OutlineInputBorder(
                                        borderRadius: BorderRadius.circular(12),
                                        borderSide: BorderSide(
                                          color: context.colors.inputBorder,
                                        ),
                                      ),
                                      focusedBorder: OutlineInputBorder(
                                        borderRadius: BorderRadius.circular(12),
                                        borderSide: const BorderSide(
                                          color: AppColors.primary,
                                          width: 2,
                                        ),
                                      ),
                                      contentPadding:
                                          const EdgeInsets.symmetric(
                                            horizontal: 14,
                                            vertical: 12,
                                          ),
                                      isDense: true,
                                      suffixIcon:
                                          searchController.text.isNotEmpty
                                              ? IconButton(
                                                icon: Icon(
                                                  Icons.close,
                                                  size: 16,
                                                  color: Colors.grey.shade400,
                                                ),
                                                onPressed: () {
                                                  searchController.clear();
                                                  setSheet(
                                                    () =>
                                                        filteredEntries =
                                                            List.from(
                                                              allEntries,
                                                            ),
                                                  );
                                                },
                                              )
                                              : null,
                                    ),
                                    onChanged: (q) {
                                      setSheet(() {
                                        if (q.trim().isEmpty) {
                                          filteredEntries = List.from(
                                            allEntries,
                                          );
                                        } else {
                                          filteredEntries =
                                              allEntries.where((e) {
                                                if (e.isScan) {
                                                  return 'scan document'
                                                      .contains(
                                                        q.toLowerCase(),
                                                      );
                                                }
                                                if (e.isTemplate) {
                                                  return 'templates'.contains(
                                                    q.toLowerCase(),
                                                  );
                                                }
                                                return e.objectType!.displayName
                                                    .toLowerCase()
                                                    .contains(q.toLowerCase());
                                              }).toList();
                                        }
                                      });
                                    },
                                  ),
                                )
                                : const SizedBox.shrink(),
                      ),
                      const SizedBox(height: 8),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Text(
                            '${filteredEntries.length} item${filteredEntries.length == 1 ? '' : 's'}',
                            style: TextStyle(
                              fontSize: 12,
                              color: Colors.grey.shade500,
                            ),
                          ),
                        ),
                      ),
                      Flexible(
                        child:
                            filteredEntries.isEmpty
                                ? Padding(
                                  padding: const EdgeInsets.all(24),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.search_off,
                                        size: 36,
                                        color: Colors.grey.shade300,
                                      ),
                                      const SizedBox(height: 8),
                                      Text(
                                        'No matches found',
                                        style: TextStyle(
                                          color: Colors.grey.shade500,
                                          fontSize: 13,
                                        ),
                                      ),
                                    ],
                                  ),
                                )
                                : Flexible(
                                  child:
                                      filteredEntries.isEmpty
                                          ? Padding(
                                            padding: const EdgeInsets.all(24),
                                            child: Column(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Icon(
                                                  Icons.search_off,
                                                  size: 36,
                                                  color: Colors.grey.shade300,
                                                ),
                                                const SizedBox(height: 8),
                                                Text(
                                                  'No matches found',
                                                  style: TextStyle(
                                                    color: Colors.grey.shade500,
                                                    fontSize: 13,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          )
                                          : SingleChildScrollView(
                                            child: Column(
                                              children: [
                                                for (
                                                  var i = 0;
                                                  i < filteredEntries.length;
                                                  i++
                                                ) ...[
                                                  Builder(
                                                    builder: (rowCtx) {
                                                      final entry =
                                                          filteredEntries[i];
                                                      if (entry.isScan) {
                                                        return _buildCreateRow(
                                                          ctx: ctx,
                                                          icon:
                                                              Icons
                                                                  .document_scanner_rounded,
                                                          title:
                                                              'Scan Document',
                                                          subtitle:
                                                              'Take a photo and upload as a PDF',
                                                          onTap: () async {
                                                            Navigator.pop(ctx);
                                                            await Future.delayed(
                                                              const Duration(
                                                                milliseconds:
                                                                    300,
                                                              ),
                                                            );
                                                            if (!mounted)
                                                              return;
                                                            await _startDocumentScan();
                                                          },
                                                        );
                                                      }
                                                      if (entry.isTemplate) {
                                                        return _buildCreateRow(
                                                          ctx: ctx,
                                                          icon:
                                                              Icons
                                                                  .dashboard_customize_rounded,
                                                          title: 'Templates',
                                                          subtitle:
                                                              'Create from a pre-defined template',
                                                          onTap: () {
                                                            Navigator.pop(ctx);
                                                            _showTemplateClassPicker();
                                                          },
                                                        );
                                                      }
                                                      final ot =
                                                          entry.objectType!;
                                                      return _buildCreateRow(
                                                        ctx: ctx,
                                                        icon:
                                                            ot.isDocument
                                                                ? Icons
                                                                    .description_rounded
                                                                : svc
                                                                    .iconForObjectTypeId(
                                                                      ot.id,
                                                                    ),
                                                        title: ot.displayName,
                                                        onTap: () {
                                                          Navigator.pop(ctx);
                                                          Navigator.push(
                                                            context,
                                                            MaterialPageRoute(
                                                              builder:
                                                                  (
                                                                    _,
                                                                  ) => DynamicFormScreen(
                                                                    objectType:
                                                                        ot,
                                                                  ),
                                                            ),
                                                          );
                                                        },
                                                      );
                                                    },
                                                  ),
                                                  if (i !=
                                                      filteredEntries.length -
                                                          1)
                                                    Divider(
                                                      height: 1,
                                                      thickness: 0.5,
                                                      indent: 52,
                                                      color: Colors.black
                                                          .withOpacity(0.06),
                                                    ),
                                                ],
                                              ],
                                            ),
                                          ),
                                ),
                      ),
                    ],
                  ),
                ),
          ),
    );
  }

  // ── Create bottom sheet rows ───────────────────────────────────────────────
  Widget _buildCreateRow({
    required BuildContext ctx,
    required IconData icon,
    required String title,
    String? subtitle,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 0, vertical: 11),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: AppColors.primary.withOpacity(0.08),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Icon(icon, size: 20, color: AppColors.primary),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w500,
                      letterSpacing: -0.1,
                      height: 1.25,
                      color: context.colors.textPrimary,
                    ),
                  ),
                  if (subtitle != null && subtitle.trim().isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w400,
                        color: context.colors.textSecondary,
                        letterSpacing: -0.05,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            Icon(
              Icons.chevron_right_rounded,
              size: 18,
              color: context.colors.textTertiary,
            ),
          ],
        ),
      ),
    );
  }

  // ── Create & Link bottom sheet ────────────────────────────────────────────
  void _showLinkCreateSheet(BuildContext context, ViewObject target) {
    showLinkCreateSheet(
      context,
      target: target,
      onLinked: () async {
        _clearSelection();
        await _refreshActiveTab();
      },
      onScanStatusChange: (message) {
        if (!mounted) return;
        setState(() {
          _scanLoading = message != null;
          _scanMessage = message;
        });
      },
    );
  }

  // ── Template class picker ─────────────────────────────────────────────────

  void _showTemplateClassPicker() => _loadClassesWithTemplates();

  List<ObjectClass> _collectAllClasses(MFilesService service) {
    final result = service.getAllClasses();
    if (result.isEmpty) result.addAll(service.objectClasses);
    result.sort(
      (a, b) =>
          a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase()),
    );
    return result;
  }

  Future<void> _loadClassesWithTemplates() async {
    if (!mounted) return;
    final service = context.read<MFilesService>();

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => const Center(child: CircularProgressIndicator()),
    );

    try {
      if (service.objectTypes.isEmpty) await service.fetchObjectTypes();
      await Future.wait(
        service.objectTypes.map((ot) => service.fetchObjectClasses(ot.id)),
      );

      final vaultGuid = service.selectedVault?.guid ?? '';

      final allTemplates = await service.fetchAllTemplates(
        vaultGuid: vaultGuid,
      );

      if (!mounted) return;
      Navigator.of(context, rootNavigator: true).pop();

      if (allTemplates.isEmpty) {
        await showAppInfoDialog(
          context,
          title: 'No Templates Found',
          message:
              "This repository doesn't have any templates set up yet. "
              "You can still create the document from scratch, or ask your "
              "vault admin to add one.",
          icon: Icons.dashboard_customize_rounded,
        );
        return;
      }

      final Map<int, List<Map<String, dynamic>>> templatesByClass = {};
      for (final t in allTemplates) {
        final classId =
            (t['classId'] ?? t['classID'] ?? t['ClassID'] ?? t['ClassId'])
                as int?;
        if (classId == null) continue;
        templatesByClass.putIfAbsent(classId, () => []).add(t);
      }

      final allClasses = _collectAllClasses(service);
      final classesWithTemplates =
          allClasses
              .where((cls) => templatesByClass.containsKey(cls.id))
              .toList();

      if (classesWithTemplates.isEmpty) {
        await showAppInfoDialog(
          context,
          title: 'No Templates Found',
          message:
              "This repository doesn't have any templates set up yet. "
              "You can still create the document from scratch, or ask your "
              "vault admin to add one.",
          icon: Icons.dashboard_customize_rounded,
        );
        return;
      }

      if (classesWithTemplates.length == 1) {
        final cls = classesWithTemplates.first;
        await _openTemplateDocumentSheetDirect(
          cls,
          templatesByClass[cls.id] ?? [],
        );
        return;
      }

      _openTemplateClassSheet(
        classesWithTemplates,
        templatesByClass: templatesByClass,
      );
    } catch (e) {
      if (!mounted) return;
      Navigator.of(context, rootNavigator: true).pop();
      await showAppInfoDialog(
        context,
        title: 'Couldn\'t Load Templates',
        message:
            'Something went wrong fetching templates for this repository. Please try again.',
        icon: Icons.error_outline_rounded,
        iconColor: Colors.red.shade600,
      );
    }
  }

  Future<void> _openTemplateClassSheet(
    List<ObjectClass> classes, {
    required Map<int, List<Map<String, dynamic>>> templatesByClass,
  }) async {
    if (!mounted) return;
    final service = context.read<MFilesService>();
    final clsById = {for (final c in classes) c.id: c};

    int? classIdOf(Map<String, dynamic> t) =>
        (t['classId'] ?? t['classID'] ?? t['ClassID'] ?? t['ClassId']) as int?;

    // classId → class group name (only for classes that sit in a group)
    final groupOf = <int, String>{};
    for (final ot in service.objectTypes) {
      for (final g in service.getClassGroupsForType(ot.id)) {
        for (final m in g.members) {
          if (clsById.containsKey(m.id)) groupOf[m.id] = g.classGroupName;
        }
      }
    }
    final useGroups = groupOf.isNotEmpty;

    // Bucket templates: by class group if groups exist, otherwise by class name
    final buckets = <String, List<Map<String, dynamic>>>{};
    for (final e in templatesByClass.entries) {
      final cls = clsById[e.key];
      if (cls == null) continue;
      final key = useGroups ? (groupOf[cls.id] ?? 'General') : cls.displayName;
      buckets.putIfAbsent(key, () => []).addAll(e.value);
    }

    final keys =
        buckets.keys.toList()..sort((a, b) {
          if (a == 'General') return -1;
          if (b == 'General') return 1;
          return a.toLowerCase().compareTo(b.toLowerCase());
        });

    String titleOf(Map<String, dynamic> t) =>
        (t['title'] as String?) ?? 'Untitled';

    final groups = [
      for (final k in keys)
        PickerGroup<Map<String, dynamic>>(
          title: k,
          icon: Icons.dashboard_customize_rounded,
          initiallyOpen: true,
          items:
              buckets[k]!..sort(
                (a, b) => titleOf(
                  a,
                ).toLowerCase().compareTo(titleOf(b).toLowerCase()),
              ),
        ),
    ];

    final picked = await showGroupedPickerSheet<Map<String, dynamic>>(
      context,
      title: 'Select Template',
      headerIcon: Icons.dashboard_customize_rounded,
      groups: groups,
      isSame: (a, b) => a['id'] == b['id'],
      labelOf: titleOf,
      // When grouped by class group, show which class each template belongs to
      subtitleOf: (t) => useGroups ? clsById[classIdOf(t)]?.displayName : null,
    );

    if (picked == null || !mounted) return;
    final cls = clsById[classIdOf(picked)];
    if (cls == null) return;
    // A single template goes straight to TemplateFormScreen
    _openTemplateDocumentSheetDirect(cls, [picked]);
  }

  Future<void> _openTemplateDocumentSheetDirect(
    ObjectClass cls,
    List<Map<String, dynamic>> templates, {
    ViewObject? linkTarget,
  }) async {
    if (!mounted) return;

    if (templates.isEmpty) {
      await showAppInfoDialog(
        context,
        title: 'No Templates for This Class',
        message:
            '${cls.displayName} doesn\'t have any templates yet. '
            'Try a different class or create the document from scratch.',
        icon: Icons.dashboard_customize_rounded,
      );
      return;
    }

    // ── Resolve objectTypeId from the class ──
    context.read<MFilesService>();

    if (templates.length == 1) {
    final t = templates.first;

    // Read every field from the template row itself. The ObjectClass cache
    // (cls) is only a fallback — if it ever drifts from what GetTemplate
    // returned, the push would go to the wrong class.
    final templateObjectId = (t['id'] as num?)?.toInt() ?? 0;
    final templateClassId =
        ((t['classID'] ?? t['classId'] ?? t['ClassID'] ?? t['ClassId']) as num?)
            ?.toInt() ??
        cls.id;
    final templateClassTitle =
        (t['classTypeName'] as String?) ?? cls.displayName;
    final templateObjectTypeId = cls.objectTypeId;

    if (templateObjectId <= 0) {
      await showAppInfoDialog(
        context,
        title: 'Invalid Template',
        message: 'This template row is missing its object ID. '
                'Please refresh the repository and try again.',
        icon: Icons.error_outline_rounded,
        iconColor: Colors.red.shade600,
      );
      return;
    }

    Navigator.push(
      context,
      MaterialPageRoute(
        builder:
            (_) => TemplateFormScreen(
              classId: templateClassId,
              className: templateClassTitle,
              templateObjectId: templateObjectId,
              templateTitle: (t['title'] as String?) ?? 'Template',
              objectTypeId: templateObjectTypeId,
              linkTarget: linkTarget,
            ),
      ),
    );
    return;
  }
    _openTemplateDocumentSheet(cls, templates, linkTarget: linkTarget);
  }

  void _openTemplateDocumentSheet(
    ObjectClass cls,
    List<Map<String, dynamic>> templates, {
    ViewObject? linkTarget,
  }) {
    if (!mounted) return;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder:
          (_) => Container(
            decoration: const BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
            ),
            padding: EdgeInsets.only(
              left: 20,
              right: 20,
              top: 14,
              bottom: MediaQuery.of(context).viewInsets.bottom + 20,
            ),
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(context).size.height * 0.7,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Drag handle
                Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.grey.shade300,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(height: 20),

                // Header (unchanged)
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: AppColors.primary.withOpacity(0.1),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: const Icon(
                        Icons.description_rounded,
                        color: AppColors.primary,
                        size: 24,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Choose Template',
                            style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          Text(
                            cls.displayName,
                            style: TextStyle(
                              fontSize: 12,
                              color: Colors.grey.shade500,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, color: Colors.grey),
                      onPressed: () => Navigator.pop(context),
                    ),
                  ],
                ),
                const SizedBox(height: 12),

                // ── Card + rows — matches GroupedPickerSheet exactly ──
                Flexible(
                  child: Container(
                    decoration: BoxDecoration(
                      color: Colors.grey.shade50,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: Colors.grey.shade200),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: SingleChildScrollView(
                      child: Column(
                        children: [
                          for (var i = 0; i < templates.length; i++) ...[
                            _buildTemplateRow(
                              ctx: context,
                              t: templates[i],
                              cls: cls,
                              linkTarget: linkTarget,
                            ),
                            if (i != templates.length - 1)
                              Divider(
                                height: 1,
                                thickness: 0.5,
                                indent: 16,
                                color: Colors.black.withOpacity(0.06),
                              ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
    );
  }

  Widget _buildTemplateRow({
    required BuildContext ctx,
    required Map<String, dynamic> t,
    required ObjectClass cls,
    ViewObject? linkTarget,
  }) {
    final title = t['title'] as String? ?? 'Untitled';
    final modified = t['lastModifiedUtc'] as String?;
    String? dateStr;
    if (modified != null) {
      try {
        final dt = DateTime.parse(modified);
        dateStr = '${dt.day} ${_monthName(dt.month)} ${dt.year}';
      } catch (_) {}
    }

    return InkWell(
    onTap: () {
      // Pop the sheet first, always — otherwise a bad row leaves the
      // bottom sheet open behind the error dialog.
      Navigator.pop(ctx);

      final templateObjectId = (t['id'] as num?)?.toInt() ?? 0;
      if (templateObjectId <= 0) {
        showAppInfoDialog(
          context,
          title: 'Invalid Template',
          message: 'This template row is missing its object ID. '
                  'Please refresh the repository and try again.',
          icon: Icons.error_outline_rounded,
          iconColor: Colors.red.shade600,
        );
        return;
      }

      final templateClassId =
          ((t['classID'] ?? t['classId'] ?? t['ClassID'] ?? t['ClassId'])
                  as num?)
              ?.toInt() ??
          cls.id;
      final templateClassTitle =
          (t['classTypeName'] as String?) ?? cls.displayName;

      Navigator.push(
        context,
        MaterialPageRoute(
          builder:
              (_) => TemplateFormScreen(
                classId: templateClassId,
                className: templateClassTitle,
                templateObjectId: templateObjectId,
                templateTitle: title,
                objectTypeId: cls.objectTypeId,
                linkTarget: linkTarget,
              ),
        ),
      );
    },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14.5,
                      height: 1.3,
                      fontWeight: FontWeight.w500,
                      color: context.colors.textPrimary,
                    ),
                  ),
                  if (dateStr != null) ...[
                    const SizedBox(height: 3),
                    Text(
                      dateStr,
                      style: TextStyle(
                        fontSize: 12,
                        color: context.colors.textSecondary,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 10),
            Icon(
              Icons.chevron_right_rounded,
              size: 20,
              color: context.colors.textTertiary,
            ),
          ],
        ),
      ),
    );
  }

  String _monthName(int m) =>
      const [
        '',
        'Jan',
        'Feb',
        'Mar',
        'Apr',
        'May',
        'Jun',
        'Jul',
        'Aug',
        'Sep',
        'Oct',
        'Nov',
        'Dec',
      ][m];

 void _showVaultSwitcher(BuildContext context) {
    final service = context.read<MFilesService>();

    // Fetch once, up front, so rebuilds of the sheet don't refetch the list.
    final vaultsFuture = service.getUserVaults();

    // Same switching flow as before, pulled out so the row stays readable.
    Future<void> switchTo(Vault v) async {
      setState(() {
        _switchingVault = true;
        _switchingVaultName = v.name;
      });
      try {
        await service.saveSelectedVault(v);
        await service.fetchMFilesUserId();
        await service.fetchObjectTypes();
        await service.fetchAllViews();
        await Future.wait([
          service.fetchRecentObjects(),
          service.fetchDeletedObjects(),
          service.fetchAssignedObjects(),
          service.fetchReportObjects(),
        ]);
      } finally {
        if (mounted) {
          setState(() => _switchingVault = false);
        }
      }
    }

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder:
          (_) => DraggableScrollableSheet(
            initialChildSize: 0.6,
            minChildSize: 0.3,
            maxChildSize: 0.85,
            expand: false,
            builder: (sheetContext, scrollController) {
              final c = sheetContext.colors;
              final tones = _SheetTones.of(sheetContext);
              final isDark =
                  Theme.of(sheetContext).brightness == Brightness.dark;
              final bottomInset = MediaQuery.of(sheetContext).padding.bottom;

              return ClipRRect(
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(24),
                ),
                child: Container(
                  color: c.surfaceElevated,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      // Hairline highlight on the top edge (tonal elevation)
                      Positioned(
                        top: 0,
                        left: 0,
                        right: 0,
                        height: 1,
                        child: ColoredBox(color: tones.topEdge),
                      ),
                      Column(
                        children: [
                          const SizedBox(height: 10),
                          // Handle bar
                          Container(
                            width: 36,
                            height: 5,
                            decoration: BoxDecoration(
                              color: tones.handle,
                              borderRadius: BorderRadius.circular(3),
                            ),
                          ),
                          const SizedBox(height: 16),

                          // ── Blue banner (matches the profile sheet) ──
                          Container(
                            width: double.infinity,
                            margin: const EdgeInsets.symmetric(horizontal: 16),
                            padding: const EdgeInsets.fromLTRB(14, 14, 12, 14),
                            decoration: BoxDecoration(
                              color: AppColors.primary,
                              borderRadius: BorderRadius.circular(16),
                            ),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Container(
                                  width: 48,
                                  height: 48,
                                  decoration: BoxDecoration(
                                    color: Colors.white.withValues(alpha: 0.18),
                                    borderRadius: BorderRadius.circular(14),
                                    border: Border.all(
                                      color: Colors.white.withValues(
                                        alpha: 0.35,
                                      ),
                                      width: 1.5,
                                    ),
                                  ),
                                  child: const Icon(
                                    Icons.storage_rounded,
                                    color: Colors.white,
                                    size: 22,
                                  ),
                                ),
                                const SizedBox(width: 12),
                                const Expanded(
                                  child: Padding(
                                    padding: EdgeInsets.only(top: 5),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          'Switch repository',
                                          style: TextStyle(
                                            fontSize: 16,
                                            fontWeight: FontWeight.w600,
                                            color: Colors.white,
                                          ),
                                        ),
                                        SizedBox(height: 2),
                                        Text(
                                          'Select a repository to work in',
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: Colors.white70,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                _CircleButton(
                                  tooltip: 'Close',
                                  onTap: () => Navigator.pop(sheetContext),
                                  child: const Icon(
                                    Icons.close_rounded,
                                    size: 16,
                                    color: Colors.white,
                                  ),
                                ),
                              ],
                            ),
                          ),

                          const SizedBox(height: 14),

                          // ── Repository list ──
                          Expanded(
                            child: FutureBuilder<List<Vault>>(
                              future: vaultsFuture,
                              builder: (ctx, snapshot) {
                                if (snapshot.connectionState ==
                                    ConnectionState.waiting) {
                                  return const Center(
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  );
                                }
                                if (snapshot.hasError) {
                                  return Center(
                                    child: Padding(
                                      padding: const EdgeInsets.all(24),
                                      child: Text(
                                        humanizeError(
                                          snapshot.error.toString(),
                                        ),
                                        textAlign: TextAlign.center,
                                        style: TextStyle(
                                          color: c.dangerText,
                                          fontSize: 13,
                                        ),
                                      ),
                                    ),
                                  );
                                }
                                final vaults = snapshot.data ?? [];
                                if (vaults.isEmpty) {
                                  return Center(
                                    child: Text(
                                      'No repositories available',
                                      style: TextStyle(
                                        color: c.textSecondary,
                                        fontSize: 13,
                                      ),
                                    ),
                                  );
                                }

                                final selectedGuid =
                                    service.selectedVault?.guid;

                                return ListView(
                                  controller: scrollController,
                                  padding: EdgeInsets.fromLTRB(
                                    16,
                                    0,
                                    16,
                                    bottomInset + 16,
                                  ),
                                  children: [
                                    ClipRRect(
                                      borderRadius: BorderRadius.circular(14),
                                      child: Material(
                                        color: tones.group,
                                        child: Column(
                                          children: [
                                            for (
                                              var i = 0;
                                              i < vaults.length;
                                              i++
                                            ) ...[
                                              if (i > 0)
                                                Padding(
                                                  padding:
                                                      const EdgeInsets.only(
                                                        left: 60,
                                                      ),
                                                  child: Divider(
                                                    height: 1,
                                                    thickness: 1,
                                                    color: tones.hairline,
                                                  ),
                                                ),
                                              _buildVaultRow(
                                                vault: vaults[i],
                                                isSelected:
                                                    vaults[i].guid ==
                                                    selectedGuid,
                                                isDark: isDark,
                                                tones: tones,
                                                colors: c,
                                                onSelect: () {
                                                  Navigator.pop(sheetContext);
                                                  switchTo(vaults[i]);
                                                },
                                              ),
                                            ],
                                          ],
                                        ),
                                      ),
                                    ),
                                  ],
                                );
                              },
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
    );
  }

  /// One repository row. The active vault is not tappable (same as before).
  /// NOTE: if your colors extension type isn't named AppColorScheme, change the
  /// `colors` parameter type below to match what `context.colors` returns.
  Widget _buildVaultRow({
    required Vault vault,
    required bool isSelected,
    required bool isDark,
    required _SheetTones tones,
    required AppColorsExtension colors,
    required VoidCallback onSelect,
  }) {
    if (isSelected) {
      return _SheetRow(
        icon: Icons.storage_rounded,
        iconColor: tones.vaultIcon,
        tileColor:
            isDark
                ? AppColors.primary.withValues(alpha: 0.35)
                : colors.brandTint,
        title: vault.name,
        titleColor: colors.textPrimary,
        titleWeight: FontWeight.w600,
        trailing: const _ActivePill(),
      );
    }
    return _SheetRow(
      icon: Icons.storage_rounded,
      iconColor: colors.textSecondary,
      tileColor: tones.tile,
      title: vault.name,
      titleColor: colors.textPrimary,
      trailing: Icon(
        Icons.chevron_right_rounded,
        size: 20,
        color: colors.textTertiary,
      ),
      onTap: onSelect,
    );
  }

  // ── Profile menu ──────────────────────────────────────────────────────────
  void _showProfileMenu(BuildContext context) {
    final service = context.read<MFilesService>();

    final email = service.userEmail?.trim();
    final hasEmail = email != null && email.isNotEmpty;
    final initial = hasEmail ? email.substring(0, 1).toUpperCase() : '?';
    final host = Uri.tryParse(service.baseUrl)?.host ?? service.baseUrl;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) {
        final c = sheetContext.colors;
        final tones = _SheetTones.of(sheetContext);
        final isDark = Theme.of(sheetContext).brightness == Brightness.dark;

        return ClipRRect(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
          child: Container(
            color: c.surfaceElevated,
            child: Stack(
              children: [
                // Hairline highlight on the top edge (tonal elevation)
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  height: 1,
                  child: ColoredBox(color: tones.topEdge),
                ),
                SafeArea(
                  top: false,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // Handle bar
                        Container(
                          width: 36,
                          height: 5,
                          decoration: BoxDecoration(
                            color: tones.handle,
                            borderRadius: BorderRadius.circular(3),
                          ),
                        ),
                        const SizedBox(height: 16),

                        // ── Blue banner: avatar + identity + controls ──
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.fromLTRB(14, 14, 12, 14),
                          decoration: BoxDecoration(
                            color: AppColors.primary,
                            borderRadius: BorderRadius.circular(16),
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              // 4px nudge so the 48pt avatar centres against
                              // the taller text column
                              Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: _ProfileAvatar(initial: initial),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const Text(
                                      "You're logged in as",
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: Colors.white70,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      hasEmail ? email : 'No email on file',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 15,
                                        fontWeight: FontWeight.w600,
                                        color: Colors.white,
                                      ),
                                    ),
                                    const SizedBox(height: 3),
                                    Row(
                                      children: [
                                        const Icon(
                                          Icons.language_rounded,
                                          size: 12,
                                          color: Colors.white60,
                                        ),
                                        const SizedBox(width: 4),
                                        Flexible(
                                          child: Text(
                                            host,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontSize: 11,
                                              color: Colors.white60,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 8),

                              // Theme toggle (sun / moon)
                              Consumer<ThemeService>(
                                builder: (ctx, themeService, _) {
                                  final dark =
                                      Theme.of(ctx).brightness ==
                                      Brightness.dark;
                                  return _CircleButton(
                                    tooltip:
                                        dark
                                            ? 'Switch to light mode'
                                            : 'Switch to dark mode',
                                    onTap: () {
                                      HapticFeedback.selectionClick();
                                      themeService.toggle(ctx);
                                    },
                                    child: AnimatedSwitcher(
                                      duration: const Duration(
                                        milliseconds: 220,
                                      ),
                                      switchInCurve: Curves.easeOutCubic,
                                      switchOutCurve: Curves.easeInCubic,
                                      transitionBuilder:
                                          (child, anim) => RotationTransition(
                                            turns: Tween<double>(
                                              begin: 0.75,
                                              end: 1.0,
                                            ).animate(anim),
                                            child: FadeTransition(
                                              opacity: anim,
                                              child: child,
                                            ),
                                          ),
                                      child: Icon(
                                        dark
                                            ? Icons.light_mode_rounded
                                            : Icons.dark_mode_rounded,
                                        key: ValueKey(dark),
                                        size: 16,
                                        color: Colors.white,
                                      ),
                                    ),
                                  );
                                },
                              ),
                              const SizedBox(width: 6),

                              // Close
                              _CircleButton(
                                tooltip: 'Close',
                                onTap: () => Navigator.pop(sheetContext),
                                child: const Icon(
                                  Icons.close_rounded,
                                  size: 16,
                                  color: Colors.white,
                                ),
                              ),
                            ],
                          ),
                        ),

                        const SizedBox(height: 14),

                        // ── Grouped list: active vault + switch repository ──
                        ClipRRect(
                          borderRadius: BorderRadius.circular(14),
                          child: Material(
                            color: tones.group,
                            child: Column(
                              children: [
                                _SheetRow(
                                  icon: Icons.storage_rounded,
                                  iconColor: tones.vaultIcon,
                                  // Brand-tinted tile ties the row to the banner
                                  tileColor:
                                      isDark
                                          ? AppColors.primary.withValues(
                                            alpha: 0.35,
                                          )
                                          : c.brandTint,
                                  title:
                                      service.selectedVault?.name ??
                                      'No vault selected',
                                  titleColor: c.textPrimary,
                                  titleWeight: FontWeight.w600,
                                  trailing: const _ActivePill(),
                                ),
                                Padding(
                                  padding: const EdgeInsets.only(left: 60),
                                  child: Divider(
                                    height: 1,
                                    thickness: 1,
                                    color: tones.hairline,
                                  ),
                                ),
                                _SheetRow(
                                  icon: Icons.swap_horiz_rounded,
                                  iconColor: c.textSecondary,
                                  tileColor: tones.tile,
                                  title: 'Switch repository',
                                  titleColor: c.textPrimary,
                                  trailing: Icon(
                                    Icons.chevron_right_rounded,
                                    size: 20,
                                    color: c.textTertiary,
                                  ),
                                  onTap: () {
                                    Navigator.pop(sheetContext);
                                    _showVaultSwitcher(context);
                                  },
                                ),
                              ],
                            ),
                          ),
                        ),

                        const SizedBox(height: 12),

                        // ── Log out: separate, quiet destructive block ──
                        ClipRRect(
                          borderRadius: BorderRadius.circular(14),
                          child: Material(
                            color: c.dangerSurface,
                            child: _SheetRow(
                              icon: Icons.logout_rounded,
                              iconColor: c.dangerText,
                              tileColor: c.dangerText.withValues(alpha: 0.16),
                              title: 'Log out',
                              titleColor: c.dangerText,
                              trailing: Icon(
                                Icons.chevron_right_rounded,
                                size: 20,
                                color: c.dangerText.withValues(alpha: 0.5),
                              ),
                              onTap: () {
                                HapticFeedback.selectionClick();
                                Navigator.pop(sheetContext);
                                _handleLogout(context);
                              },
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  void _handleLogout(BuildContext context) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder:
          (context) => AlertDialog(
            backgroundColor: context.colors.surfaceElevated,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
            ),
            contentPadding: const EdgeInsets.fromLTRB(24, 20, 24, 0),
            actionsPadding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: context.colors.dangerSurface,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    Icons.logout_rounded,
                    size: 28,
                    color: Colors.red.shade500,
                  ),
                ),
                const SizedBox(height: 12),
                const Text(
                  'Log Out',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 8),
                Text(
                  'Are you sure you want to log out?',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13,
                    color: context.colors.textPrimary,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  "You'll need to sign in again to access your documents.",
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12,
                    color: context.colors.textSecondary,
                  ),
                ),
                const SizedBox(height: 4),
              ],
            ),
            actions: [
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Navigator.pop(context),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: context.colors.textPrimary,
                        side: BorderSide(color: context.colors.border),
                        padding: const EdgeInsets.symmetric(vertical: 11),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      child: const Text(
                        'Cancel',
                        style: TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: ElevatedButton(
                      onPressed: () {
                        Navigator.pop(context);
                        context.read<MFilesService>().logout();
                        Navigator.pushReplacementNamed(context, '/login');
                      },
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.red.shade600,
                        foregroundColor: Colors.white,
                        elevation: 0,
                        padding: const EdgeInsets.symmetric(vertical: 11),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      child: const Text(
                        'Log Out',
                        style: TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
    );
  }
}

// ── Create entry type ─────────────────────────────────────────────────────────
class _CreateEntry {
  final bool isTemplate;
  final bool isScan;
  final VaultObjectType? objectType;

  const _CreateEntry.scan()
    : isScan = true,
      isTemplate = false,
      objectType = null;

  const _CreateEntry.template()
    : isTemplate = true,
      isScan = false,
      objectType = null;

  const _CreateEntry.objectType(VaultObjectType type)
    : isTemplate = false,
      isScan = false,
      objectType = type;
}

/// Mode-aware tones for the sheet. Dark mode uses white washes (tonal
/// elevation); light mode falls back to your existing tokens / black washes.
class _SheetTones {
  final Color group;
  final Color tile;
  final Color control;
  final Color hairline;
  final Color handle;
  final Color topEdge;
  final Color vaultIcon;
  final Color success;

  const _SheetTones({
    required this.group,
    required this.tile,
    required this.control,
    required this.hairline,
    required this.handle,
    required this.topEdge,
    required this.vaultIcon,
    required this.success,
  });

  factory _SheetTones.of(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final c = context.colors;
    return isDark
        ? _SheetTones(
          group: Colors.white.withValues(alpha: 0.05),
          tile: Colors.white.withValues(alpha: 0.07),
          control: Colors.white.withValues(alpha: 0.08),
          hairline: Colors.white.withValues(alpha: 0.07),
          handle: Colors.white.withValues(alpha: 0.25),
          topEdge: Colors.white.withValues(alpha: 0.08),
          vaultIcon: const Color(0xFF8FA8F8),
          success: const Color(0xFF5FD38D),
        )
        : _SheetTones(
          group: c.surfaceSunken,
          tile: c.surfaceElevated,
          control: Colors.black.withValues(alpha: 0.06),
          hairline: Colors.black.withValues(alpha: 0.07),
          handle: Colors.black.withValues(alpha: 0.15),
          topEdge: Colors.black.withValues(alpha: 0.05),
          vaultIcon: AppColors.primary,
          success: const Color(0xFF1E8E4A),
        );
  }
}

/// 72pt gradient avatar with a soft ring and a subtle open animation.
class _ProfileAvatar extends StatelessWidget {
  final String initial;
  const _ProfileAvatar({required this.initial});

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 380),
      curve: Curves.easeOutCubic,
      builder:
          (_, t, child) => Opacity(
            opacity: t.clamp(0.0, 1.0),
            child: Transform.scale(scale: 0.85 + 0.15 * t, child: child),
          ),
      child: Container(
        width: 48,
        height: 48,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: Colors.white.withValues(alpha: 0.18),
          border: Border.all(
            color: Colors.white.withValues(alpha: 0.35),
            width: 1.5,
          ),
        ),
        child: Text(
          initial,
          style: const TextStyle(
            fontSize: 22,
            fontWeight: FontWeight.w600,
            color: Colors.white,
            height: 1.0,
          ),
        ),
      ),
    );
  }
}

/// Small translucent 32pt circle button for the sheet corners.
class _CircleButton extends StatelessWidget {
  final String tooltip;
  final VoidCallback onTap;
  final Widget child;

  const _CircleButton({
    required this.tooltip,
    required this.onTap,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.white.withValues(alpha: 0.16),
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          customBorder: const CircleBorder(),
          child: SizedBox(
            width: 30,
            height: 30,
            child: Center(child: child),
          ),
        ),
      ),
    );
  }
}

/// Green "Active" status pill (check + label).
class _ActivePill extends StatelessWidget {
  const _ActivePill();

  @override
  Widget build(BuildContext context) {
    final color = _SheetTones.of(context).success;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.check_rounded, size: 13, color: color),
          const SizedBox(width: 4),
          Text(
            'Active',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

/// One row inside a grouped block: icon tile, title, trailing widget.
/// Must sit under a Material (the group provides it) so the ripple renders.
class _SheetRow extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final Color tileColor;
  final String title;
  final Color titleColor;
  final FontWeight titleWeight;
  final Widget trailing;
  final VoidCallback? onTap;

  const _SheetRow({
    required this.icon,
    required this.iconColor,
    required this.tileColor,
    required this.title,
    required this.titleColor,
    required this.trailing,
    this.titleWeight = FontWeight.w500,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          children: [
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                color: tileColor,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(icon, size: 18, color: iconColor),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: titleWeight,
                  color: titleColor,
                ),
              ),
            ),
            const SizedBox(width: 8),
            trailing,
          ],
        ),
      ),
    );
  }
}