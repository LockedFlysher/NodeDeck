import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

enum _SortColumn { name, size, modified }

class _PaneState {
  String cwd = '~';
  String lastRequestedPath = '~';
  String home = '~';
  String transport = '';
  bool loading = false;
  String? errorMessage;
  bool isProtectedPathError = false;
  bool isMacOsPermissionDenied = false;
  bool isAuthRequiredError = false;
  List<FsEntry> entries = const <FsEntry>[];
  final List<String> history = <String>[];
  final Set<String> selectedPaths = <String>{};
  int? lastClickedIndex;
  _SortColumn sortColumn = _SortColumn.name;
  bool sortAscending = true;
}

/// Non-blocking dual-pane file transfer workbench overlay (Local <-> Remote).
class FileTransferOverlay extends StatefulWidget {
  const FileTransferOverlay({
    super.key,
    required this.store,
    required this.toasts,
    required this.host,
    required this.onClose,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final HostConfig host;
  final VoidCallback onClose;

  @override
  State<FileTransferOverlay> createState() => _FileTransferOverlayState();
}

class _FileTransferOverlayState extends State<FileTransferOverlay> {
  static const MethodChannel _platformChannel = MethodChannel('com.nodedeck.app/platform');

  final _PaneState _local = _PaneState();
  final _PaneState _remote = _PaneState();

  late final TextEditingController _localPathCtrl;
  late final TextEditingController _remotePathCtrl;
  late final TextEditingController _authPasswordCtrl;

  String _conflictPolicy = 'overwrite'; // 'overwrite' | 'skip' | 'rename'
  bool _hadEphemeralAuth = false;
  bool _hadActiveTasks = false;
  bool _closing = false;
  bool _mobileViewingRemote = true;
  Timer? _transferPollTimer;

  @override
  void initState() {
    super.initState();
    _localPathCtrl = TextEditingController(text: '~');
    _remotePathCtrl = TextEditingController(text: '~');
    _authPasswordCtrl = TextEditingController();

    unawaited(_loadPane(isRemote: false, path: '~', pushHistory: false));
    unawaited(_loadPane(isRemote: true, path: '~', pushHistory: false));
    unawaited(_refreshTransfersAndCheck());

    _transferPollTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final hasActive = widget.store.transferTasks.any((t) => t.isActive);
      if (hasActive || _hadActiveTasks) {
        unawaited(_refreshTransfersAndCheck());
      }
    });
  }

  @override
  void dispose() {
    _transferPollTimer?.cancel();
    _localPathCtrl.dispose();
    _remotePathCtrl.dispose();
    _authPasswordCtrl.dispose();
    super.dispose();
  }

  Future<void> _refreshTransfersAndCheck() async {
    try {
      final tasks = await widget.store.refreshTransfers();
      if (!mounted) return;
      final hasActiveNow = tasks.any((t) => t.isActive);
      if (_hadActiveTasks && !hasActiveNow) {
        // Refresh both panes once active transfers finish.
        unawaited(_loadPane(isRemote: false, path: _local.cwd, pushHistory: false));
        unawaited(_loadPane(isRemote: true, path: _remote.cwd, pushHistory: false));
      }
      _hadActiveTasks = hasActiveNow;
    } catch (_) {
      // Silent best-effort transfer poll.
    }
  }

  Future<void> _handleClose() async {
    if (_closing) return;
    _closing = true;
    final needsRevoke = _hadEphemeralAuth ||
        widget.store.pendingRememberAuthHostId == widget.host.id;
    if (needsRevoke) {
      unawaited(widget.store.revokeHostSession(widget.host.id).catchError((_) {}));
    }
    widget.onClose();
  }

  String _friendlyError(Object e, NdL10n l10n) {
    if (e is EngineApiException) return e.message;
    return l10n.t('操作失败：$e', 'Operation failed: $e');
  }

  Future<void> _loadPane({
    required bool isRemote,
    required String path,
    bool pushHistory = true,
  }) async {
    final pane = isRemote ? _remote : _local;
    final ctrl = isRemote ? _remotePathCtrl : _localPathCtrl;
    final previousCwd = pane.cwd;
    final reqPath = path.trim().isEmpty ? '~' : path.trim();
    pane.lastRequestedPath = reqPath;

    setState(() {
      pane.loading = true;
      pane.errorMessage = null;
      pane.isProtectedPathError = false;
      pane.isMacOsPermissionDenied = false;
      pane.isAuthRequiredError = false;
    });

    try {
      final result = await widget.store.listFs(
        hostId: isRemote ? widget.host.id : null,
        path: reqPath,
      );
      if (!mounted) return;

      setState(() {
        if (pushHistory &&
            previousCwd.isNotEmpty &&
            previousCwd != '~' &&
            previousCwd != result.cwd) {
          pane.history.add(previousCwd);
          if (pane.history.length > 40) {
            pane.history.removeAt(0);
          }
        }
        pane.cwd = result.cwd.isNotEmpty ? result.cwd : path;
        if (result.home.isNotEmpty) {
          pane.home = result.home;
        }
        if (isRemote && result.transport.isNotEmpty) {
          pane.transport = result.transport;
        }
        if (isRemote && result.promptRemember) {
          _hadEphemeralAuth = true;
        }
        pane.entries = result.entries;
        pane.selectedPaths.clear();
        pane.lastClickedIndex = null;
        pane.loading = false;
        ctrl.text = pane.cwd;
      });
    } on EngineApiException catch (e) {
      if (!mounted) return;
      setState(() {
        pane.loading = false;
        pane.errorMessage = e.message;
        pane.isProtectedPathError = e.isProtectedPath;
        pane.isMacOsPermissionDenied = e.isPermissionDenied;
        pane.isAuthRequiredError = isRemote && e.isHostAuthRequired;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        pane.loading = false;
        pane.errorMessage = _friendlyError(e, widget.store.l10n);
      });
    }
  }

  List<FsEntry> _sortedEntries(_PaneState pane) {
    final list = List<FsEntry>.from(pane.entries);
    list.sort((a, b) {
      if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
      int cmp;
      switch (pane.sortColumn) {
        case _SortColumn.name:
          cmp = a.name.toLowerCase().compareTo(b.name.toLowerCase());
        case _SortColumn.size:
          cmp = a.size.compareTo(b.size);
        case _SortColumn.modified:
          cmp = a.modified.compareTo(b.modified);
      }
      return pane.sortAscending ? cmp : -cmp;
    });
    return list;
  }

  void _toggleSort(_PaneState pane, _SortColumn col) {
    setState(() {
      if (pane.sortColumn == col) {
        pane.sortAscending = !pane.sortAscending;
      } else {
        pane.sortColumn = col;
        pane.sortAscending = true;
      }
    });
  }

  void _handleRowTap(_PaneState pane, List<FsEntry> sorted, int index, {bool forceToggle = false}) {
    final entry = sorted[index];
    final kb = HardwareKeyboard.instance;
    final multiKey = forceToggle || kb.isMetaPressed || kb.isControlPressed;
    final shiftKey = kb.isShiftPressed;

    setState(() {
      if (shiftKey && pane.lastClickedIndex != null) {
        final start = pane.lastClickedIndex! < index ? pane.lastClickedIndex! : index;
        final end = pane.lastClickedIndex! > index ? pane.lastClickedIndex! : index;
        for (var i = start; i <= end; i++) {
          pane.selectedPaths.add(sorted[i].path);
        }
      } else if (multiKey) {
        if (!pane.selectedPaths.remove(entry.path)) {
          pane.selectedPaths.add(entry.path);
        }
        pane.lastClickedIndex = index;
      } else {
        if (pane.selectedPaths.length == 1 && pane.selectedPaths.contains(entry.path)) {
          pane.selectedPaths.clear();
        } else {
          pane.selectedPaths
            ..clear()
            ..add(entry.path);
        }
        pane.lastClickedIndex = index;
      }
    });
  }

  String _joinPath(String baseDir, String childName) {
    final trimmedBase = baseDir.trim();
    if (trimmedBase.isEmpty || trimmedBase == '~') return childName;
    final usesBackslash = trimmedBase.contains('\\') && !trimmedBase.contains('/');
    final sep = usesBackslash ? '\\' : '/';
    if (trimmedBase.endsWith(sep)) return '$trimmedBase$childName';
    return '$trimmedBase$sep$childName';
  }

  String _parentPath(String current) {
    final trimmed = current.trim();
    if (trimmed.isEmpty || trimmed == '/' || trimmed == '~') return trimmed;
    final usesBackslash = trimmed.contains('\\') && !trimmed.contains('/');
    final sep = usesBackslash ? '\\' : '/';
    var cleaned = trimmed;
    while (cleaned.length > 1 && cleaned.endsWith(sep)) {
      if (usesBackslash && cleaned.length == 3 && cleaned[1] == ':') break;
      cleaned = cleaned.substring(0, cleaned.length - 1);
    }
    if (usesBackslash && cleaned.length <= 3 && cleaned.contains(':')) {
      return '__DRIVES__';
    }
    if (trimmed == '__DRIVES__') {
      return '__DRIVES__';
    }
    final idx = cleaned.lastIndexOf(sep);
    if (idx < 0) return trimmed;
    if (idx == 0) return sep;
    final parent = cleaned.substring(0, idx);
    if (usesBackslash && parent.length == 2 && parent[1] == ':') {
      return '$parent\\';
    }
    return parent;
  }

  Future<void> _importLocalFiles() async {
    final l10n = widget.store.l10n;
    final destDir = _local.cwd.isNotEmpty && _local.cwd != '~'
        ? _local.cwd
        : _local.home;
    try {
      final raw = await _platformChannel.invokeMethod<dynamic>(
        'pickFilesToDir',
        <String, dynamic>{'destDir': destDir},
      );
      if (!mounted) return;
      final imported = (raw is List)
          ? raw.map((e) => e.toString()).where((s) => s.isNotEmpty).toList()
          : const <String>[];
      if (imported.isEmpty) return;
      widget.toasts.ok(
        l10n.t('已导入 ${imported.length} 个文件', 'Imported ${imported.length} file(s)'),
      );
      await _loadPane(isRemote: false, path: destDir, pushHistory: false);
    } catch (e) {
      widget.toasts.err(_friendlyError(e, l10n));
    }
  }

  Future<void> _shareSelectedLocalFile() async {
    final l10n = widget.store.l10n;
    if (_local.selectedPaths.length != 1) return;
    final path = _local.selectedPaths.first;
    final entry = _local.entries.where((e) => e.path == path).firstOrNull;
    if (entry == null || entry.isDir) return;
    try {
      await _platformChannel.invokeMethod<dynamic>(
        'shareFile',
        <String, dynamic>{'path': entry.path},
      );
    } catch (e) {
      widget.toasts.err(_friendlyError(e, l10n));
    }
  }

  Future<void> _promptNewFolder({required bool isRemote}) async {
    final l10n = widget.store.l10n;
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (dialogCtx) {
        return NdDialog(
          title: l10n.newFolder,
          subtitle: isRemote ? widget.host.alias : l10n.localFiles,
          icon: NdIconData.folderPlus,
          maxWidth: 380,
          body: TextField(
            controller: ctrl,
            autofocus: true,
            style: NdTextStyles.ui(fontSize: 13, color: dialogCtx.nd.textPrimary),
            decoration: InputDecoration(
              hintText: l10n.t('输入新文件夹名称', 'Enter new folder name'),
            ),
            onSubmitted: (v) => Navigator.of(dialogCtx).pop(v.trim()),
          ),
          actions: [
            NdButton(
              label: l10n.cancel,
              variant: NdButtonVariant.secondary,
              onPressed: () => Navigator.of(dialogCtx).pop(),
            ),
            NdButton(
              label: l10n.confirm,
              icon: NdIconData.check,
              variant: NdButtonVariant.primary,
              onPressed: () => Navigator.of(dialogCtx).pop(ctrl.text.trim()),
            ),
          ],
        );
      },
    );
    ctrl.dispose();

    if (name == null || name.isEmpty || !mounted) return;
    final pane = isRemote ? _remote : _local;
    final fullPath = _joinPath(pane.cwd, name);
    try {
      await widget.store.mkdirFs(
        hostId: isRemote ? widget.host.id : null,
        path: fullPath,
      );
      if (!mounted) return;
      widget.toasts.ok(l10n.t('已创建文件夹「$name」', 'Created folder "$name"'));
      await _loadPane(isRemote: isRemote, path: pane.cwd, pushHistory: false);
    } catch (e) {
      widget.toasts.err(_friendlyError(e, l10n));
    }
  }

  Future<void> _confirmAndDelete({required bool isRemote}) async {
    final l10n = widget.store.l10n;
    final pane = isRemote ? _remote : _local;
    if (pane.selectedPaths.isEmpty) return;

    final targets = pane.entries
        .where((e) => pane.selectedPaths.contains(e.path))
        .toList(growable: false);
    if (targets.isEmpty) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) {
        final preview = targets.length == 1
            ? targets.first.name
            : l10n.t(
                '${targets.first.name} 等 ${targets.length} 项',
                '${targets.first.name} and ${targets.length - 1} more items',
              );
        return NdDialog(
          title: l10n.t('确认删除', 'Confirm Delete'),
          subtitle: isRemote ? widget.host.alias : l10n.localFiles,
          icon: NdIconData.trash,
          maxWidth: 420,
          body: Text(
            l10n.t(
              '确定永久删除「$preview」吗？此操作无法撤销。',
              'Permanently delete "$preview"? This action cannot be undone.',
            ),
            style: NdTextStyles.ui(
              fontSize: 13,
              color: dialogCtx.nd.textSecondary,
              height: 1.45,
            ),
          ),
          actions: [
            NdButton(
              label: l10n.cancel,
              variant: NdButtonVariant.secondary,
              onPressed: () => Navigator.of(dialogCtx).pop(false),
            ),
            NdButton(
              label: l10n.delete,
              icon: NdIconData.trash,
              variant: NdButtonVariant.danger,
              onPressed: () => Navigator.of(dialogCtx).pop(true),
            ),
          ],
        );
      },
    );

    if (confirmed != true || !mounted) return;

    try {
      for (final item in targets) {
        await widget.store.deleteFs(
          hostId: isRemote ? widget.host.id : null,
          path: item.path,
        );
      }
      if (!mounted) return;
      widget.toasts.ok(
        l10n.t('已删除 ${targets.length} 项', 'Deleted ${targets.length} item(s)'),
      );
      await _loadPane(isRemote: isRemote, path: pane.cwd, pushHistory: false);
    } catch (e) {
      widget.toasts.err(_friendlyError(e, l10n));
    }
  }

  Future<void> _sendSelected({required bool upload}) async {
    final l10n = widget.store.l10n;
    final srcPane = upload ? _local : _remote;
    final dstPane = upload ? _remote : _local;
    if (srcPane.selectedPaths.isEmpty) return;

    final items = srcPane.entries
        .where((e) => srcPane.selectedPaths.contains(e.path))
        .toList(growable: false);
    if (items.isEmpty) return;

    var queued = 0;
    try {
      for (final item in items) {
        final dstPath = _joinPath(dstPane.cwd, item.name);
        await widget.store.startTransfer(
          hostId: widget.host.id,
          direction: upload ? 'upload' : 'download',
          localPath: upload ? item.path : dstPath,
          remotePath: upload ? dstPath : item.path,
          targetDir: dstPane.cwd,
          isDir: item.isDir,
          size: item.size,
          conflictPolicy: _conflictPolicy,
        );
        queued++;
      }
      if (!mounted) return;
      _hadActiveTasks = true;
      setState(() => srcPane.selectedPaths.clear());
      widget.toasts.ok(
        upload
            ? l10n.t('已加入上传队列（$queued 项）', 'Queued $queued upload(s)')
            : l10n.t('已加入下载队列（$queued 项）', 'Queued $queued download(s)'),
      );
    } catch (e) {
      widget.toasts.err(_friendlyError(e, l10n));
    }
  }

  Future<void> _submitInlineAuth(NdL10n l10n) async {
    final pwd = _authPasswordCtrl.text.trim();
    if (pwd.isEmpty) {
      widget.toasts.err(l10n.t('请输入主机访问密码', 'Enter host access password'));
      return;
    }
    try {
      await widget.store.authorizeHost(widget.host.id, pwd, remember: false);
      if (!mounted) return;
      _hadEphemeralAuth = true;
      _authPasswordCtrl.clear();
      await _loadPane(isRemote: true, path: _remote.lastRequestedPath, pushHistory: false);
    } catch (e) {
      widget.toasts.err(_friendlyError(e, l10n));
    }
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    const units = <String>['KB', 'MB', 'GB', 'TB'];
    double v = bytes / 1024.0;
    var idx = 0;
    while (v >= 1024.0 && idx < units.length - 1) {
      v /= 1024.0;
      idx++;
    }
    return '${v >= 100 ? v.toStringAsFixed(0) : v.toStringAsFixed(1)} ${units[idx]}';
  }

  String _formatSpeed(double bps) {
    if (bps <= 0) return '—';
    final mbps = bps / (1024.0 * 1024.0);
    if (mbps >= 1.0) return '${mbps.toStringAsFixed(1)} MB/s';
    final kbps = bps / 1024.0;
    if (kbps >= 1.0) return '${kbps.toStringAsFixed(0)} KB/s';
    return '${bps.toStringAsFixed(0)} B/s';
  }

  String _formatTimestamp(int epochSec) {
    if (epochSec <= 0) return '—';
    final dt = DateTime.fromMillisecondsSinceEpoch(epochSec * 1000).toLocal();
    String two(int n) => n < 10 ? '0$n' : '$n';
    return '${dt.year}-${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
  }

  List<(String label, String path)> _breadcrumbSegments(String rawPath) {
    final trimmed = rawPath.trim();
    if (trimmed == '__DRIVES__') {
      return <(String, String)>[(widget.store.l10n.t('驱动器', 'Drives'), '__DRIVES__')];
    }
    if (trimmed.isEmpty || trimmed == '~') {
      return const <(String, String)>[('~', '~')];
    }
    final usesBackslash = trimmed.contains('\\') && !trimmed.contains('/');
    if (usesBackslash) {
      final parts = trimmed.split('\\').where((s) => s.isNotEmpty).toList();
      if (parts.isEmpty) return <(String, String)>[(trimmed, trimmed)];
      final out = <(String, String)>[];
      var acc = '';
      for (var i = 0; i < parts.length; i++) {
        final seg = parts[i];
        if (i == 0 && seg.endsWith(':')) {
          acc = '$seg\\';
          out.add((seg, acc));
        } else {
          acc = acc.endsWith('\\') ? '$acc$seg' : (acc.isEmpty ? seg : '$acc\\$seg');
          out.add((seg, acc));
        }
      }
      return out;
    }

    final isAbsolute = trimmed.startsWith('/');
    final parts = trimmed.split('/').where((s) => s.isNotEmpty).toList();
    final out = <(String, String)>[];
    if (isAbsolute) {
      out.add(('/', '/'));
    }
    var acc = isAbsolute ? '' : '';
    for (final seg in parts) {
      if (isAbsolute) {
        acc = '$acc/$seg';
      } else {
        acc = acc.isEmpty ? seg : '$acc/$seg';
      }
      out.add((seg, acc));
    }
    return out.isEmpty ? const <(String, String)>[('/', '/')] : out;
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.store,
      builder: (context, _) {
        final p = context.nd;
        final l10n = widget.store.l10n;
        final tasks = widget.store.transferTasks;

        return LayoutBuilder(
          builder: (context, constraints) {
            final isCompact = constraints.maxWidth < 760.0;
            final isMobileOs = widget.store.isMobileClient;
            if (isCompact) {
              return Material(
                color: p.modalBg,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _buildCompactHeaderBar(context, p, l10n),
                    Divider(height: 1, thickness: 1, color: p.divider),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                      child: Row(
                        children: [
                          Expanded(
                            child: NdSegmentedBar<bool>(
                              expand: true,
                              compact: true,
                              selected: _mobileViewingRemote,
                              onChanged: (v) => setState(() => _mobileViewingRemote = v),
                              items: <NdSegmentItem<bool>>[
                                NdSegmentItem<bool>(
                                  value: false,
                                  label: l10n.localFiles,
                                  icon: isMobileOs ? NdIconData.phone : NdIconData.desktop,
                                ),
                                NdSegmentItem<bool>(
                                  value: true,
                                  label: l10n.remoteFiles,
                                  icon: NdIconData.server,
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          NdAsyncButton(
                            label: _mobileViewingRemote ? l10n.download : l10n.upload,
                            icon: _mobileViewingRemote
                                ? NdIconData.sendLeft
                                : NdIconData.sendRight,
                            variant: NdButtonVariant.primary,
                            size: NdButtonSize.small,
                            enabled: _mobileViewingRemote
                                ? _remote.selectedPaths.isNotEmpty
                                : _local.selectedPaths.isNotEmpty,
                            onPressed: () =>
                                _sendSelected(upload: !_mobileViewingRemote),
                          ),
                        ],
                      ),
                    ),
                    Divider(height: 1, thickness: 1, color: p.divider),
                    Expanded(
                      child: _buildFilePane(
                        context,
                        p,
                        l10n,
                        isRemote: _mobileViewingRemote,
                        pane: _mobileViewingRemote ? _remote : _local,
                        pathCtrl: _mobileViewingRemote
                            ? _remotePathCtrl
                            : _localPathCtrl,
                        compactPane: true,
                      ),
                    ),
                    if (tasks.isNotEmpty) ...[
                      Divider(height: 1, thickness: 1, color: p.divider),
                      SizedBox(
                        height: 132,
                        child: _buildTransferQueue(
                          context,
                          p,
                          l10n,
                          tasks,
                          compact: true,
                        ),
                      ),
                    ],
                  ],
                ),
              );
            }

            return Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1040, maxHeight: 680),
                child: Material(
                  color: Colors.transparent,
                  child: Container(
                    decoration: BoxDecoration(
                      color: p.modalBg,
                      borderRadius: NdRadii.modalBorder,
                      border: Border.all(color: p.border, width: 1),
                      boxShadow: <BoxShadow>[
                        BoxShadow(
                          color: Colors.black.withValues(alpha: p.isDark ? 0.45 : 0.16),
                          blurRadius: 28,
                          offset: const Offset(0, 12),
                        ),
                      ],
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _buildDeviceHeaderBar(context, p, l10n),
                        Divider(height: 1, thickness: 1, color: p.divider),
                        Expanded(
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Expanded(
                                child: _buildFilePane(
                                  context,
                                  p,
                                  l10n,
                                  isRemote: false,
                                  pane: _local,
                                  pathCtrl: _localPathCtrl,
                                ),
                              ),
                              VerticalDivider(width: 1, thickness: 1, color: p.divider),
                              Expanded(
                                child: _buildFilePane(
                                  context,
                                  p,
                                  l10n,
                                  isRemote: true,
                                  pane: _remote,
                                  pathCtrl: _remotePathCtrl,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Divider(height: 1, thickness: 1, color: p.divider),
                        SizedBox(
                          height: 185,
                          child: _buildTransferQueue(context, p, l10n, tasks),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildCompactHeaderBar(BuildContext context, NdPalette p, NdL10n l10n) {
    final remoteTransport = _remote.transport;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      color: p.sidebarBg,
      child: Row(
        children: [
          NdButton(
            icon: NdIconData.arrowLeft,
            variant: NdButtonVariant.iconOnly,
            size: NdButtonSize.small,
            tooltip: l10n.close,
            onPressed: () => unawaited(_handleClose()),
          ),
          const SizedBox(width: 8),
          NdIcon(NdIconData.transfer, size: 15, color: p.accent),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  widget.host.alias,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyles.ui(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: p.textPrimary,
                  ),
                ),
                Text(
                  l10n.fileTransfer,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyles.ui(fontSize: 11, color: p.textTertiary),
                ),
              ],
            ),
          ),
          if (remoteTransport.isNotEmpty)
            NdBadge(
              label: remoteTransport == 'peer_agent' ? 'P2P' : 'SFTP',
              tone: remoteTransport == 'peer_agent'
                  ? NdBadgeTone.online
                  : NdBadgeTone.ssh,
              mono: true,
              compact: true,
            ),
        ],
      ),
    );
  }

  Widget _buildDeviceHeaderBar(BuildContext context, NdPalette p, NdL10n l10n) {
    final account = widget.store.engineState.account;
    final localName = account.deviceName.isNotEmpty ? account.deviceName : l10n.localLabel;
    final localIp = account.virtualIp;
    final remoteTransport = _remote.transport;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      color: p.sidebarBg,
      child: Row(
        children: [
          // Local device side
          Expanded(
            child: Row(
              children: [
                NdIcon(NdIconData.desktop, size: 16, color: p.accent),
                const SizedBox(width: 8),
                Flexible(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        localName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: NdTextStyles.ui(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: p.textPrimary,
                        ),
                      ),
                      Text(
                        localIp.isNotEmpty
                            ? '${l10n.localFiles} · $localIp'
                            : l10n.localFiles,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: NdTextStyles.mono(fontSize: 10.5, color: p.textTertiary),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          // Center transfer buttons
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              NdAsyncButton(
                label: l10n.t('发送', 'Send'),
                trailingIcon: NdIconData.sendRight,
                variant: NdButtonVariant.primary,
                size: NdButtonSize.small,
                enabled: _local.selectedPaths.isNotEmpty,
                tooltip: l10n.t('上传选中文件到远程目录', 'Upload selected local items to remote'),
                onPressed: () => _sendSelected(upload: true),
              ),
              const SizedBox(width: 8),
              NdAsyncButton(
                label: l10n.t('拉取', 'Pull'),
                icon: NdIconData.sendLeft,
                variant: NdButtonVariant.primary,
                size: NdButtonSize.small,
                enabled: _remote.selectedPaths.isNotEmpty,
                tooltip: l10n.t('下载选中远程文件到本地目录', 'Download selected remote items to local'),
                onPressed: () => _sendSelected(upload: false),
              ),
            ],
          ),
          // Remote host side + Close button
          Expanded(
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (remoteTransport.isNotEmpty) ...[
                  NdBadge(
                    label: remoteTransport == 'peer_agent' ? 'PeerFS P2P' : 'SFTP',
                    tone: remoteTransport == 'peer_agent'
                        ? NdBadgeTone.online
                        : NdBadgeTone.ssh,
                    mono: true,
                    compact: true,
                  ),
                  const SizedBox(width: 8),
                ],
                Flexible(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        widget.host.alias,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: NdTextStyles.ui(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: p.textPrimary,
                        ),
                      ),
                      Text(
                        widget.host.primaryAddress,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: NdTextStyles.mono(fontSize: 10.5, color: p.textTertiary),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                NdIcon(NdIconData.server, size: 15, color: p.cloudText),
                const SizedBox(width: 10),
                NdButton(
                  icon: NdIconData.close,
                  variant: NdButtonVariant.iconOnly,
                  size: NdButtonSize.small,
                  tooltip: l10n.close,
                  onPressed: () => unawaited(_handleClose()),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFilePane(
    BuildContext context,
    NdPalette p,
    NdL10n l10n, {
    required bool isRemote,
    required _PaneState pane,
    required TextEditingController pathCtrl,
    bool compactPane = false,
  }) {
    final sorted = _sortedEntries(pane);
    final breadcrumbs = _breadcrumbSegments(pane.cwd);
    final paneTag = isRemote ? 'remote' : 'local';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Pinned pane navigation bar (Back / Up / Home / Path / Actions) — outside scrolling ListView
        Container(
          key: ValueKey<String>('ft_nav_$paneTag'),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          color: p.windowBg,
          child: Row(
            children: [
              NdButton(
                icon: NdIconData.arrowLeft,
                variant: NdButtonVariant.iconOnly,
                size: NdButtonSize.small,
                tooltip: l10n.t('返回', 'Back'),
                onPressed: pane.history.isEmpty
                    ? null
                    : () {
                        final prev = pane.history.removeLast();
                        unawaited(_loadPane(isRemote: isRemote, path: prev, pushHistory: false));
                      },
              ),
              NdButton(
                icon: NdIconData.arrowUp,
                variant: NdButtonVariant.iconOnly,
                size: NdButtonSize.small,
                tooltip: l10n.t('上一级目录', 'Up'),
                onPressed: () {
                  final parent = _parentPath(pane.cwd);
                  if (parent != pane.cwd) {
                    unawaited(_loadPane(isRemote: isRemote, path: parent));
                  }
                },
              ),
              NdButton(
                icon: NdIconData.home,
                variant: NdButtonVariant.iconOnly,
                size: NdButtonSize.small,
                tooltip: l10n.t('主目录', 'Home'),
                onPressed: () => unawaited(
                  _loadPane(isRemote: isRemote, path: pane.home.isNotEmpty ? pane.home : '~'),
                ),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: SizedBox(
                  height: 26,
                  child: TextField(
                    controller: pathCtrl,
                    style: NdTextStyles.mono(fontSize: 11.5, color: p.textPrimary),
                    decoration: const InputDecoration(
                      contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    ),
                    onSubmitted: (val) => unawaited(
                      _loadPane(isRemote: isRemote, path: val.trim()),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              NdButton(
                icon: NdIconData.refresh,
                variant: NdButtonVariant.iconOnly,
                size: NdButtonSize.small,
                loading: pane.loading,
                tooltip: l10n.refresh,
                onPressed: () => unawaited(
                  _loadPane(isRemote: isRemote, path: pane.lastRequestedPath, pushHistory: false),
                ),
              ),
              NdButton(
                icon: NdIconData.folderPlus,
                variant: NdButtonVariant.iconOnly,
                size: NdButtonSize.small,
                tooltip: l10n.newFolder,
                onPressed: () => unawaited(_promptNewFolder(isRemote: isRemote)),
              ),
              if (!isRemote && widget.store.isMobileClient) ...[
                NdButton(
                  key: const ValueKey<String>('ft_local_import_btn'),
                  icon: NdIconData.plus,
                  variant: NdButtonVariant.iconOnly,
                  size: NdButtonSize.small,
                  tooltip: l10n.t('导入本地文件', 'Import files'),
                  onPressed: () => unawaited(_importLocalFiles()),
                ),
                NdButton(
                  key: const ValueKey<String>('ft_local_share_btn'),
                  icon: NdIconData.externalLink,
                  variant: NdButtonVariant.iconOnly,
                  size: NdButtonSize.small,
                  tooltip: l10n.t('系统分享', 'Share file'),
                  onPressed: _local.selectedPaths.length == 1 &&
                          _local.entries.any(
                            (e) => !e.isDir && e.path == _local.selectedPaths.first,
                          )
                      ? () => unawaited(_shareSelectedLocalFile())
                      : null,
                ),
              ],
              NdButton(
                icon: NdIconData.trash,
                variant: NdButtonVariant.iconOnly,
                size: NdButtonSize.small,
                tooltip: l10n.delete,
                onPressed: pane.selectedPaths.isEmpty
                    ? null
                    : () => unawaited(_confirmAndDelete(isRemote: isRemote)),
              ),
            ],
          ),
        ),
        // Pinned clickable breadcrumb trail — stays sticky above the scrolling file list
        Container(
          key: ValueKey<String>('ft_breadcrumb_$paneTag'),
          height: 28,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          color: p.sidebarBg.withValues(alpha: p.isDark ? 0.55 : 0.65),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (var i = 0; i < breadcrumbs.length; i++) ...[
                  if (i > 0)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 3),
                      child: NdIcon(
                        NdIconData.chevronRight,
                        size: 10,
                        color: p.textTertiary,
                      ),
                    ),
                  MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () {
                        final targetPath = breadcrumbs[i].$2;
                        if (targetPath != pane.cwd) {
                          unawaited(_loadPane(isRemote: isRemote, path: targetPath));
                        }
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
                        child: Text(
                          breadcrumbs[i].$1,
                          style: NdTextStyles.mono(
                            fontSize: 11,
                            fontWeight: i == breadcrumbs.length - 1
                                ? FontWeight.w600
                                : FontWeight.w400,
                            color: i == breadcrumbs.length - 1
                                ? p.textPrimary
                                : p.textSecondary,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        Divider(height: 1, thickness: 1, color: p.divider),
        // Pinned sortable table column header
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          color: p.cardBg,
          child: Row(
            children: [
              const SizedBox(width: 24),
              Expanded(
                child: _SortHeaderCell(
                  label: l10n.t('名称', 'Name'),
                  active: pane.sortColumn == _SortColumn.name,
                  ascending: pane.sortAscending,
                  onTap: () => _toggleSort(pane, _SortColumn.name),
                ),
              ),
              SizedBox(
                width: 74,
                child: _SortHeaderCell(
                  label: l10n.t('大小', 'Size'),
                  alignRight: true,
                  active: pane.sortColumn == _SortColumn.size,
                  ascending: pane.sortAscending,
                  onTap: () => _toggleSort(pane, _SortColumn.size),
                ),
              ),
              if (!compactPane) ...[
                const SizedBox(width: 10),
                SizedBox(
                  width: 112,
                  child: _SortHeaderCell(
                    label: l10n.t('修改时间', 'Modified'),
                    alignRight: true,
                    active: pane.sortColumn == _SortColumn.modified,
                    ascending: pane.sortAscending,
                    onTap: () => _toggleSort(pane, _SortColumn.modified),
                  ),
                ),
              ],
            ],
          ),
        ),
        Divider(height: 1, thickness: 1, color: p.divider),
        // File list or error / guidance state
        Expanded(
          child: _buildPaneBody(
            context,
            p,
            l10n,
            isRemote: isRemote,
            pane: pane,
            sorted: sorted,
            compactPane: compactPane,
          ),
        ),
      ],
    );
  }

  Widget _buildPaneBody(
    BuildContext context,
    NdPalette p,
    NdL10n l10n, {
    required bool isRemote,
    required _PaneState pane,
    required List<FsEntry> sorted,
    bool compactPane = false,
  }) {
    if (pane.isMacOsPermissionDenied || pane.isProtectedPathError) {
      final isMacPerm = pane.isMacOsPermissionDenied;
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: p.warning.withValues(alpha: p.isDark ? 0.14 : 0.09),
              borderRadius: NdRadii.cardBorder,
              border: Border.all(color: p.warning.withValues(alpha: 0.40)),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    NdIcon(NdIconData.shield, size: 16, color: p.warning),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        isMacPerm
                            ? l10n.t(
                                '需要 macOS 完全磁盘访问权限',
                                'macOS Full Disk Access Required',
                              )
                            : l10n.t(
                                '受保护的系统或凭证路径不可访问',
                                'Protected System / Credential Path',
                              ),
                        style: NdTextStyles.ui(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: p.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  isMacPerm
                      ? l10n.t(
                          '此目录受 macOS 隐私保护（桌面、文稿、下载等）。请在目标 Mac 上打开「系统设置 → 隐私与安全性 → 完全磁盘访问权限」，开启 NodeDeck 后重试。',
                          'This directory is protected by macOS privacy controls (Desktop, Documents, Downloads). Open System Settings -> Privacy & Security -> Full Disk Access on the target Mac, enable NodeDeck, and retry.',
                        )
                      : l10n.t(
                          '为保护安全凭证与系统核心配置，NodeDeck 拒绝通过文件管理器访问此目录。',
                          'Access to this directory is blocked to protect sensitive credentials and core system configuration.',
                        ),
                  style: NdTextStyles.ui(fontSize: 12, color: p.textSecondary, height: 1.45),
                ),
                if (pane.errorMessage != null && pane.errorMessage!.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(
                    pane.errorMessage!,
                    style: NdTextStyles.mono(fontSize: 11, color: p.textTertiary),
                  ),
                ],
                const SizedBox(height: 12),
                Row(
                  children: [
                    NdButton(
                      label: l10n.t('返回主目录', 'Go Home'),
                      icon: NdIconData.home,
                      variant: NdButtonVariant.secondary,
                      size: NdButtonSize.small,
                      onPressed: () => unawaited(
                        _loadPane(isRemote: isRemote, path: pane.home.isNotEmpty ? pane.home : '~'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    NdButton(
                      label: l10n.t('重试', 'Retry'),
                      icon: NdIconData.refresh,
                      variant: NdButtonVariant.primary,
                      size: NdButtonSize.small,
                      onPressed: () => unawaited(
                        _loadPane(isRemote: isRemote, path: pane.lastRequestedPath, pushHistory: false),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    }

    if (pane.isAuthRequiredError) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 340),
            child: Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: p.windowBg,
                borderRadius: NdRadii.cardBorder,
                border: Border.all(color: p.border),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      NdIcon(NdIconData.lock, size: 15, color: p.accent),
                      const SizedBox(width: 8),
                      Text(
                        l10n.hostAuthRequiredTitle,
                        style: NdTextStyles.ui(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: p.textPrimary,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    pane.errorMessage ?? l10n.hostAuthRequiredBody,
                    style: NdTextStyles.ui(fontSize: 12, color: p.textSecondary),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _authPasswordCtrl,
                          obscureText: true,
                          style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
                          decoration: InputDecoration(
                            hintText: l10n.t('输入被控端访问密码', 'Host access password'),
                          ),
                          onSubmitted: (_) => unawaited(_submitInlineAuth(l10n)),
                        ),
                      ),
                      const SizedBox(width: 8),
                      NdAsyncButton(
                        label: l10n.confirm,
                        variant: NdButtonVariant.primary,
                        size: NdButtonSize.small,
                        onPressed: () => _submitInlineAuth(l10n),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    if (pane.errorMessage != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              NdIcon(NdIconData.warning, size: 22, color: p.critical),
              const SizedBox(height: 8),
              Text(
                pane.errorMessage!,
                textAlign: TextAlign.center,
                style: NdTextStyles.ui(fontSize: 12, color: p.textSecondary),
              ),
              const SizedBox(height: 10),
              NdButton(
                label: l10n.t('重试', 'Retry'),
                icon: NdIconData.refresh,
                variant: NdButtonVariant.secondary,
                size: NdButtonSize.small,
                onPressed: () => unawaited(
                  _loadPane(isRemote: isRemote, path: pane.lastRequestedPath, pushHistory: false),
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (pane.loading && sorted.isEmpty) {
      return Center(
        child: SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            valueColor: AlwaysStoppedAnimation<Color>(p.accent),
          ),
        ),
      );
    }

    if (sorted.isEmpty) {
      return Center(
        child: Text(
          l10n.t('此目录为空', 'Empty directory'),
          style: NdTextStyles.ui(fontSize: 12, color: p.textTertiary),
        ),
      );
    }

    final isTouchOs = widget.store.isMobileClient;
    return ListView.builder(
      itemCount: sorted.length,
      itemExtent: (compactPane || isTouchOs) ? 42 : 30,
      itemBuilder: (context, index) {
        final entry = sorted[index];
        final selected = pane.selectedPaths.contains(entry.path);
        return _FileEntryRow(
          entry: entry,
          selected: selected,
          sizeText: entry.isDir ? '—' : _formatBytes(entry.size),
          modifiedText: _formatTimestamp(entry.modified),
          showModified: !compactPane,
          onToggleCheckbox: () => _handleRowTap(pane, sorted, index, forceToggle: true),
          onTap: (isTouchOs && entry.isDir)
              ? () => unawaited(_loadPane(isRemote: isRemote, path: entry.path))
              : () => _handleRowTap(pane, sorted, index),
          onDoubleTap: entry.isDir
              ? () => unawaited(_loadPane(isRemote: isRemote, path: entry.path))
              : null,
        );
      },
    );
  }

  Widget _buildTransferQueue(
    BuildContext context,
    NdPalette p,
    NdL10n l10n,
    List<TransferTask> tasks, {
    bool compact = false,
  }) {
    final activeCount = tasks.where((t) => t.isActive).length;

    return Container(
      color: p.windowBg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
            child: Row(
              children: [
                NdIcon(NdIconData.transfer, size: 14, color: p.accent),
                const SizedBox(width: 6),
                Text(
                  l10n.transferQueue,
                  style: NdTextStyles.ui(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: p.textPrimary,
                  ),
                ),
                const SizedBox(width: 6),
                NdBadge(
                  label: activeCount > 0
                      ? l10n.t('$activeCount 进行中 / ${tasks.length}', '$activeCount active / ${tasks.length}')
                      : '${tasks.length}',
                  tone: activeCount > 0 ? NdBadgeTone.accent : NdBadgeTone.neutral,
                  mono: true,
                  compact: true,
                ),
                const Spacer(),
                if (!compact) ...[
                  Text(
                    l10n.t('同名冲突：', 'Conflict:'),
                    style: NdTextStyles.ui(fontSize: 11, color: p.textTertiary),
                  ),
                  const SizedBox(width: 6),
                ],
                NdSegmentedBar<String>(
                  compact: true,
                  selected: _conflictPolicy,
                  onChanged: (v) => setState(() => _conflictPolicy = v),
                  items: <NdSegmentItem<String>>[
                    NdSegmentItem<String>(
                      value: 'overwrite',
                      label: l10n.t('覆盖', 'Overwrite'),
                    ),
                    NdSegmentItem<String>(
                      value: 'skip',
                      label: l10n.t('跳过', 'Skip'),
                    ),
                    NdSegmentItem<String>(
                      value: 'rename',
                      label: l10n.t('重命名', 'Rename'),
                    ),
                  ],
                ),
                const SizedBox(width: 8),
                NdAsyncButton(
                  label: l10n.clearCompleted,
                  variant: NdButtonVariant.ghost,
                  size: NdButtonSize.small,
                  enabled: tasks.any((t) => t.isFinished),
                  onPressed: () async {
                    try {
                      await widget.store.clearTransfers();
                    } catch (e) {
                      widget.toasts.err(_friendlyError(e, l10n));
                    }
                  },
                ),
              ],
            ),
          ),
          Divider(height: 1, thickness: 1, color: p.divider),
          Expanded(
            child: tasks.isEmpty
                ? Center(
                    child: Text(
                      l10n.t(
                        '选择左侧或右侧文件后点击顶部发送按钮即可开始 P2P / SFTP 高速传输',
                        'Select files on either pane and click Send to start transferring',
                      ),
                      style: NdTextStyles.ui(fontSize: 11.5, color: p.textTertiary),
                    ),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    itemCount: tasks.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 5),
                    itemBuilder: (context, idx) {
                      final task = tasks[idx];
                      return _buildTransferRow(context, p, l10n, task);
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildTransferRow(
    BuildContext context,
    NdPalette p,
    NdL10n l10n,
    TransferTask task,
  ) {
    final isUpload = task.direction == 'upload';
    final (String statusLabel, NdBadgeTone tone) = switch (task.status) {
      'queued' => (l10n.statusQueued, NdBadgeTone.neutral),
      'transferring' => (l10n.statusTransferring, NdBadgeTone.accent),
      'completed' => (l10n.statusCompleted, NdBadgeTone.online),
      'skipped' => (l10n.statusSkipped, NdBadgeTone.warning),
      'cancelled' => (l10n.statusCancelled, NdBadgeTone.neutral),
      'failed' => (l10n.statusFailed, NdBadgeTone.critical),
      _ => (task.status, NdBadgeTone.neutral),
    };

    final pct = (task.progressFraction * 100).round();

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: p.cardBg,
        borderRadius: NdRadii.buttonBorder,
        border: Border.all(color: p.border),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final isCompact = constraints.maxWidth < 560;
          final meter = NdMeterBar(
            fraction: task.progressFraction,
            baseColor: task.status == 'failed'
                ? p.critical
                : (task.status == 'completed' ? p.online : p.accent),
            applySeverity: false,
            height: 5,
          );
          final progressText = task.status == 'transferring'
              ? '$pct% · ${_formatSpeed(task.speedBps)}'
              : (task.totalBytes > 0
                  ? '$pct% · ${_formatBytes(task.totalBytes)}'
                  : '$pct%');
          final cancelWidget = task.isActive
              ? NdAsyncButton(
                  icon: NdIconData.close,
                  variant: NdButtonVariant.iconOnly,
                  size: NdButtonSize.small,
                  tooltip: l10n.cancel,
                  onPressed: () async {
                    try {
                      await widget.store.cancelTransfer(task.id);
                    } catch (e) {
                      widget.toasts.err(_friendlyError(e, l10n));
                    }
                  },
                )
              : const SizedBox.shrink();

          if (isCompact) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    NdIcon(
                      isUpload ? NdIconData.sendRight : NdIconData.sendLeft,
                      size: 13,
                      color: isUpload ? p.accent : p.cloudText,
                    ),
                    const SizedBox(width: 6),
                    NdIcon(
                      task.isDir ? NdIconData.folder : NdIconData.file,
                      size: 13,
                      color: task.isDir ? p.ssh : p.textSecondary,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        task.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: NdTextStyles.ui(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: p.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    NdBadge(
                      label: statusLabel,
                      tone: tone,
                      compact: true,
                      tooltip: task.error.isNotEmpty ? task.error : null,
                    ),
                    if (task.isActive) ...[
                      const SizedBox(width: 4),
                      SizedBox(width: 24, child: cancelWidget),
                    ],
                  ],
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(child: meter),
                    const SizedBox(width: 8),
                    Text(
                      progressText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: NdTextStyles.mono(fontSize: 10.5, color: p.textSecondary),
                    ),
                  ],
                ),
              ],
            );
          }

          return Row(
            children: [
              NdIcon(
                isUpload ? NdIconData.sendRight : NdIconData.sendLeft,
                size: 13,
                color: isUpload ? p.accent : p.cloudText,
              ),
              const SizedBox(width: 7),
              NdIcon(
                task.isDir ? NdIconData.folder : NdIconData.file,
                size: 13,
                color: task.isDir ? p.ssh : p.textSecondary,
              ),
              const SizedBox(width: 7),
              SizedBox(
                width: 190,
                child: Text(
                  task.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyles.ui(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: p.textPrimary,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(child: meter),
              const SizedBox(width: 10),
              SizedBox(
                width: 100,
                child: Text(
                  progressText,
                  textAlign: TextAlign.right,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyles.mono(fontSize: 10.5, color: p.textSecondary),
                ),
              ),
              const SizedBox(width: 10),
              NdBadge(
                label: statusLabel,
                tone: tone,
                compact: true,
                tooltip: task.error.isNotEmpty ? task.error : null,
              ),
              const SizedBox(width: 6),
              SizedBox(width: 24, child: cancelWidget),
            ],
          );
        },
      ),
    );
  }
}

class _SortHeaderCell extends StatelessWidget {
  const _SortHeaderCell({
    required this.label,
    required this.active,
    required this.ascending,
    required this.onTap,
    this.alignRight = false,
  });

  final String label;
  final bool active;
  final bool ascending;
  final VoidCallback onTap;
  final bool alignRight;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Row(
          mainAxisAlignment: alignRight ? MainAxisAlignment.end : MainAxisAlignment.start,
          children: [
            Text(
              label,
              style: NdTextStyles.ui(
                fontSize: 11,
                fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                color: active ? p.textPrimary : p.textTertiary,
              ),
            ),
            if (active) ...[
              const SizedBox(width: 3),
              Text(
                ascending ? '▲' : '▼',
                style: NdTextStyles.mono(fontSize: 8, color: p.accent),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _FileEntryRow extends StatefulWidget {
  const _FileEntryRow({
    required this.entry,
    required this.selected,
    required this.sizeText,
    required this.modifiedText,
    this.showModified = true,
    required this.onToggleCheckbox,
    required this.onTap,
    this.onDoubleTap,
  });

  final FsEntry entry;
  final bool selected;
  final String sizeText;
  final String modifiedText;
  final bool showModified;
  final VoidCallback onToggleCheckbox;
  final VoidCallback onTap;
  final VoidCallback? onDoubleTap;

  @override
  State<_FileEntryRow> createState() => _FileEntryRowState();
}

class _FileEntryRowState extends State<_FileEntryRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final bg = widget.selected
        ? p.accent.withValues(alpha: p.isDark ? 0.20 : 0.12)
        : (_hovered ? p.cardHover : Colors.transparent);

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        onDoubleTap: widget.onDoubleTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          color: bg,
          child: Row(
            children: [
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: widget.onToggleCheckbox,
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: Center(
                    child: Container(
                      width: 14,
                      height: 14,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: widget.selected ? p.accent : Colors.transparent,
                        borderRadius: BorderRadius.circular(3.5),
                        border: Border.all(
                          color: widget.selected ? p.accent : p.border,
                          width: 1.2,
                        ),
                      ),
                      child: widget.selected
                          ? const NdIcon(NdIconData.check, size: 10, color: Colors.white, strokeWidth: 2.2)
                          : null,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              NdIcon(
                widget.entry.isDir ? NdIconData.folder : NdIconData.file,
                size: 14,
                color: widget.entry.isDir ? p.ssh : p.textSecondary,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  widget.entry.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyles.ui(
                    fontSize: 12,
                    fontWeight: widget.entry.isDir ? FontWeight.w500 : FontWeight.w400,
                    color: p.textPrimary,
                  ),
                ),
              ),
              SizedBox(
                width: 74,
                child: Text(
                  widget.sizeText,
                  textAlign: TextAlign.right,
                  maxLines: 1,
                  style: NdTextStyles.mono(fontSize: 11, color: p.textSecondary),
                ),
              ),
              if (widget.showModified) ...[
                const SizedBox(width: 10),
                SizedBox(
                  width: 112,
                  child: Text(
                    widget.modifiedText,
                    textAlign: TextAlign.right,
                    maxLines: 1,
                    style: NdTextStyles.mono(fontSize: 10.5, color: p.textTertiary),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
