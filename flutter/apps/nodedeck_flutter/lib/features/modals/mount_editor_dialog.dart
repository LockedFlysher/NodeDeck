import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

/// Opens the Add / Edit Remote Directory Mount dialog (`smb_first` / `sftp_only` / `smb_only`).
Future<bool?> showMountEditorDialog(
  BuildContext context, {
  required NdAppStore store,
  required NdToastController toasts,
  required HostConfig host,
  MountRule? existing,
}) {
  return showDialog<bool>(
    context: context,
    builder: (ctx) => _MountEditorDialog(
      store: store,
      toasts: toasts,
      host: host,
      existing: existing,
    ),
  );
}

class _MountEditorDialog extends StatefulWidget {
  const _MountEditorDialog({
    required this.store,
    required this.toasts,
    required this.host,
    this.existing,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final HostConfig host;
  final MountRule? existing;

  @override
  State<_MountEditorDialog> createState() => _MountEditorDialogState();
}

class _MountEditorDialogState extends State<_MountEditorDialog> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _remotePathCtrl;
  late final TextEditingController _localMountCtrl;
  String _strategy = 'smb_first';
  bool _autoMount = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final ex = widget.existing;
    final cleanAlias = widget.host.alias.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    _nameCtrl = TextEditingController(text: ex?.name ?? '${widget.host.alias} Home');
    final plat = widget.host.platform.toLowerCase();
    final defaultRemote = plat.contains('win')
        ? (widget.host.sshUser.isNotEmpty
            ? 'C:/Users/${widget.host.sshUser}'
            : 'C:/Users')
        : (plat.contains('mac') || plat.contains('darwin'))
            ? (widget.host.sshUser.isNotEmpty && widget.host.sshUser != 'root'
                ? '/Users/${widget.host.sshUser}'
                : '/Users')
            : (widget.host.sshUser.isNotEmpty && widget.host.sshUser != 'root'
                ? '/home/${widget.host.sshUser}'
                : '/home');
    _remotePathCtrl = TextEditingController(text: ex?.remotePath ?? defaultRemote);
    _localMountCtrl = TextEditingController(
      text: ex?.localPath ??
          (!kIsWeb && Platform.isWindows ? 'Z:' : '~/Mounts/$cleanAlias'),
    );
    _strategy = _uiStrategy(ex?.strategy ?? 'smbFirst');
    _autoMount = ex?.autoMount ?? false;
  }

  String _uiStrategy(String engineValue) {
    final norm = engineValue.trim().toLowerCase().replaceAll('_', '');
    return switch (norm) {
      'sftponly' => 'sftp_only',
      'smbonly' => 'smb_only',
      _ => 'smb_first',
    };
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _remotePathCtrl.dispose();
    _localMountCtrl.dispose();
    super.dispose();
  }

  String _engineStrategy(String uiValue) {
    return switch (uiValue) {
      'sftp_only' => 'sftpOnly',
      'smb_only' => 'smbOnly',
      _ => 'smbFirst',
    };
  }

  Future<void> _submit() async {
    final l10n = widget.store.l10n;
    final name = _nameCtrl.text.trim();
    final remotePath = _remotePathCtrl.text.trim();
    final localPath = _localMountCtrl.text.trim();

    if (remotePath.isEmpty || localPath.isEmpty) {
      setState(() {
        _error = l10n.t('远端目录与本地挂载点均不能为空', 'Remote path and local mount point are required');
      });
      return;
    }

    setState(() => _error = null);
    final id = widget.existing?.id ?? 'mnt-${DateTime.now().millisecondsSinceEpoch}';
    final label = name.isNotEmpty ? name : '${widget.host.alias}:$remotePath';

    try {
      await widget.store.transport.call(
        'POST',
        '/api/mounts/upsert',
        <String, dynamic>{
          'mount': <String, dynamic>{
            'id': id,
            'host_id': widget.host.id,
            'host_alias': widget.host.alias,
            'label': label,
            'remote_path': remotePath,
            'local_path': localPath,
            'auto_mount': _autoMount,
            'strategy': _engineStrategy(_strategy),
          },
        },
      );
      await widget.store.refreshMounts();
      widget.toasts.ok(l10n.t('远程目录挂载配置已保存', 'Folder mount saved'));
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      final msg = e is EngineApiException ? e.message : e.toString();
      if (mounted) setState(() => _error = msg);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final l10n = widget.store.l10n;

    return NdDialog(
      icon: NdIconData.drive,
      title: l10n.t('远程目录挂载 · ${widget.host.alias}', 'Remote Directory Mount · ${widget.host.alias}'),
      subtitle: l10n.t(
        '将远端工作目录挂载为本地文件夹（SMB / SFTP）',
        'Mount a remote directory locally via SMB or SFTP',
      ),
      maxWidth: 480,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _Label(l10n.t('挂载名称', 'Mount Name')),
          TextField(
            controller: _nameCtrl,
            autofocus: true,
            style: NdTextStyles.ui(fontSize: 13, color: p.textPrimary),
            decoration: InputDecoration(
              hintText: l10n.t('例如 Workspace', 'e.g. Workspace'),
            ),
          ),
          const SizedBox(height: 10),
          _Label(l10n.t('远端路径 *', 'Remote Path *')),
          TextField(
            controller: _remotePathCtrl,
            style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
            decoration: const InputDecoration(hintText: '/home/user/projects'),
          ),
          const SizedBox(height: 10),
          _Label(l10n.t('本地挂载点 *', 'Local Mount Point *')),
          TextField(
            controller: _localMountCtrl,
            style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
            decoration: InputDecoration(
              hintText: !kIsWeb && Platform.isWindows ? 'Z:' : '~/Mounts/server',
            ),
          ),
          const SizedBox(height: 12),
          _Label(l10n.t('挂载协议策略', 'Mount Strategy')),
          NdSegmentedBar<String>(
            expand: true,
            selected: _strategy,
            items: <NdSegmentItem<String>>[
              NdSegmentItem<String>(value: 'smb_first', label: l10n.t('SMB 优先', 'SMB First')),
              const NdSegmentItem<String>(value: 'sftp_only', label: 'SFTP Only'),
              const NdSegmentItem<String>(value: 'smb_only', label: 'SMB Only'),
            ],
            onChanged: (v) => setState(() => _strategy = v),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: Text(
                  l10n.t('启动时自动尝试挂载', 'Auto-mount on startup'),
                  style: NdTextStyles.ui(fontSize: 12.5, color: p.textSecondary),
                ),
              ),
              Switch(
                value: _autoMount,
                onChanged: (v) => setState(() => _autoMount = v),
              ),
            ],
          ),
          if (_error != null && _error!.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(_error!, style: NdTextStyles.ui(fontSize: 12, color: p.critical)),
          ],
        ],
      ),
      actions: [
        NdButton(
          label: l10n.cancel,
          variant: NdButtonVariant.ghost,
          onPressed: () => Navigator.of(context).pop(false),
        ),
        NdAsyncButton(
          label: l10n.save,
          variant: NdButtonVariant.primary,
          onPressed: _submit,
        ),
      ],
    );
  }
}

class _Label extends StatelessWidget {
  const _Label(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: Text(
        text,
        style: NdTextStyles.ui(
          fontSize: 12,
          fontWeight: FontWeight.w500,
          color: context.nd.textSecondary,
        ),
      ),
    );
  }
}
