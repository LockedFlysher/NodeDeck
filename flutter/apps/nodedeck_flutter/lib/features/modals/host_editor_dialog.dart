import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

/// Opens the Add / Edit SSH or Manual Host modal dialog.
Future<HostConfig?> showHostEditorDialog(
  BuildContext context, {
  required NdAppStore store,
  required NdToastController toasts,
  HostConfig? existing,
}) {
  return showDialog<HostConfig>(
    context: context,
    builder: (ctx) => _HostEditorDialog(
      store: store,
      toasts: toasts,
      existing: existing,
    ),
  );
}

class _HostEditorDialog extends StatefulWidget {
  const _HostEditorDialog({
    required this.store,
    required this.toasts,
    this.existing,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final HostConfig? existing;

  @override
  State<_HostEditorDialog> createState() => _HostEditorDialogState();
}

class _HostEditorDialogState extends State<_HostEditorDialog> {
  late final TextEditingController _aliasCtrl;
  late final TextEditingController _hostnameCtrl;
  late final TextEditingController _sshUserCtrl;
  late final TextEditingController _sshPortCtrl;
  late final TextEditingController _identityCtrl;
  late final TextEditingController _httpPortCtrl;
  late String _platform;
  String _preservedNonDesktopPlatform = '';
  bool _writeSshConfig = true;
  String? _error;

  bool get _isEdit => widget.existing != null;
  bool get _isMobileClient {
    final hostPlat = widget.store.engineState.hostPlatform.toLowerCase();
    return (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) ||
        hostPlat == 'android' ||
        hostPlat == 'ios';
  }

  @override
  void initState() {
    super.initState();
    final ex = widget.existing;
    _writeSshConfig = !_isMobileClient;
    _aliasCtrl = TextEditingController(text: ex?.alias ?? '');
    _hostnameCtrl = TextEditingController(text: ex?.hostname ?? '');
    _sshUserCtrl = TextEditingController(text: ex?.sshUser ?? '');
    _sshPortCtrl = TextEditingController(text: '${ex?.sshPort ?? 22}');
    _identityCtrl = TextEditingController(text: ex?.identityFile ?? '');
    _httpPortCtrl = TextEditingController(text: '${ex?.httpPort ?? 47989}');
    final plat = (ex?.platform ?? '').toLowerCase();
    _platform = (plat == 'linux' || plat == 'macos' || plat == 'windows') ? plat : '';
    _preservedNonDesktopPlatform = (plat == 'android' || plat == 'ios') ? plat : '';
  }

  @override
  void dispose() {
    _aliasCtrl.dispose();
    _hostnameCtrl.dispose();
    _sshUserCtrl.dispose();
    _sshPortCtrl.dispose();
    _identityCtrl.dispose();
    _httpPortCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final l10n = widget.store.l10n;
    final alias = _aliasCtrl.text.trim();
    final hostname = _hostnameCtrl.text.trim();
    if (alias.isEmpty || hostname.isEmpty) {
      setState(() {
        _error = l10n.t('设备别名与主机地址不能为空', 'Alias and hostname are required');
      });
      return;
    }

    final sshPort = int.tryParse(_sshPortCtrl.text.trim()) ?? 22;
    final httpPort = int.tryParse(_httpPortCtrl.text.trim()) ?? 47989;
    if (sshPort < 1 || sshPort > 65535 || httpPort < 1 || httpPort > 65535) {
      setState(() {
        _error = l10n.t('端口号必须在 1 - 65535 之间', 'Ports must be between 1 and 65535');
      });
      return;
    }

    setState(() => _error = null);
    final base = widget.existing ??
        HostConfig(
          id: 'manual-${DateTime.now().millisecondsSinceEpoch}',
          alias: alias,
          source: 'manual',
        );
    final effectivePlatform = _platform.isNotEmpty ? _platform : _preservedNonDesktopPlatform;
    final httpsPort = (httpPort - 5).clamp(1, 65535);
    final updated = base.copyWith(
      alias: alias,
      hostname: hostname,
      sshUser: _sshUserCtrl.text.trim(),
      sshPort: sshPort,
      identityFile: _identityCtrl.text.trim(),
      httpPort: httpPort,
      httpsPort: httpsPort,
      hasCustomPort: httpPort != 47989,
      platform: effectivePlatform,
    );

    try {
      final saved = await widget.store.upsertHost(
        updated,
        writeSshConfig: _writeSshConfig,
      );
      widget.toasts.ok(
        _isEdit
            ? l10n.t('已更新设备「${saved.alias}」', 'Updated host "${saved.alias}"')
            : l10n.t('已添加设备「${saved.alias}」', 'Added host "${saved.alias}"'),
      );
      if (mounted) {
        Navigator.of(context).pop(saved);
      }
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
      icon: NdIconData.server,
      title: _isEdit
          ? l10n.t('编辑设备配置', 'Edit Host Configuration')
          : (_isMobileClient
              ? l10n.t('添加手动设备', 'Add Manual Host')
              : l10n.t('添加 SSH / 手动设备', 'Add SSH / Manual Host')),
      subtitle: _isMobileClient
          ? l10n.t(
              '手动添加局域网或远程主机地址及桌面端口',
              'Manually add a LAN or remote host address and desktop port',
            )
          : l10n.t(
              '支持自动写入 ~/.ssh/config，并配置远程桌面端口',
              'Supports syncing to ~/.ssh/config and custom remote desktop ports',
            ),
      maxWidth: 500,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                flex: 3,
                child: _DialogField(
                  label: l10n.t('设备别名 *', 'Host Alias *'),
                  child: TextField(
                    controller: _aliasCtrl,
                    autofocus: !_isEdit,
                    style: NdTextStyles.ui(fontSize: 13, color: p.textPrimary),
                    decoration: InputDecoration(
                      hintText: l10n.t('例如 gpu-lab-01', 'e.g. gpu-lab-01'),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                flex: 2,
                child: _DialogField(
                  label: l10n.t('系统平台', 'Platform'),
                  child: DropdownButtonFormField<String>(
                    initialValue: _platform,
                    isExpanded: true,
                    dropdownColor: p.modalBg,
                    style: NdTextStyles.ui(fontSize: 12.5, color: p.textPrimary),
                    items: <DropdownMenuItem<String>>[
                      DropdownMenuItem(
                        value: '',
                        child: Text(
                          l10n.t('自动检测', 'Auto Detect'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const DropdownMenuItem(value: 'linux', child: Text('Linux', maxLines: 1)),
                      const DropdownMenuItem(value: 'macos', child: Text('macOS', maxLines: 1)),
                      const DropdownMenuItem(value: 'windows', child: Text('Windows', maxLines: 1)),
                    ],
                    onChanged: (v) => setState(() => _platform = v ?? ''),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          _DialogField(
            label: l10n.t('主机地址 / IP *', 'Hostname / IP *'),
            child: TextField(
              controller: _hostnameCtrl,
              style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
              decoration: const InputDecoration(hintText: '192.168.1.50 or gpu.internal'),
            ),
          ),
          const SizedBox(height: 10),
          if (_isMobileClient)
            _DialogField(
              label: l10n.t('远程桌面端口 (HTTP)', 'Host HTTP Port'),
              child: TextField(
                controller: _httpPortCtrl,
                keyboardType: TextInputType.number,
                inputFormatters: <TextInputFormatter>[FilteringTextInputFormatter.digitsOnly],
                style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
                decoration: const InputDecoration(hintText: '47989'),
              ),
            )
          else ...[
            Row(
              children: [
                Expanded(
                  flex: 3,
                  child: _DialogField(
                    label: l10n.t('SSH 用户名', 'SSH Username'),
                    child: TextField(
                      controller: _sshUserCtrl,
                      style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
                      decoration: const InputDecoration(hintText: 'ubuntu / root'),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 1,
                  child: _DialogField(
                    label: l10n.t('SSH 端口', 'SSH Port'),
                    child: TextField(
                      controller: _sshPortCtrl,
                      keyboardType: TextInputType.number,
                      inputFormatters: <TextInputFormatter>[FilteringTextInputFormatter.digitsOnly],
                      style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
                      decoration: const InputDecoration(hintText: '22'),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 2,
                  child: _DialogField(
                    label: l10n.t('桌面端口 (HTTP)', 'Host HTTP Port'),
                    child: TextField(
                      controller: _httpPortCtrl,
                      keyboardType: TextInputType.number,
                      inputFormatters: <TextInputFormatter>[FilteringTextInputFormatter.digitsOnly],
                      style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
                      decoration: const InputDecoration(hintText: '47989'),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            _DialogField(
              label: l10n.t('SSH 私钥路径（可选）', 'Identity File (optional)'),
              child: TextField(
                controller: _identityCtrl,
                style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
                decoration: const InputDecoration(hintText: '~/.ssh/id_ed25519'),
              ),
            ),
          ],
          if (!_isMobileClient) ...[
            const SizedBox(height: 12),
            Row(
              children: [
                SizedBox(
                  width: 20,
                  height: 20,
                  child: Checkbox(
                    value: _writeSshConfig,
                    activeColor: p.accent,
                    onChanged: (v) => setState(() => _writeSshConfig = v ?? true),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    l10n.t('同时写入本机 ~/.ssh/config', 'Sync entry to ~/.ssh/config'),
                    style: NdTextStyles.ui(fontSize: 12.5, color: p.textSecondary),
                  ),
                ),
              ],
            ),
          ],
          if (_error != null && _error!.isNotEmpty) ...[
            const SizedBox(height: 10),
            Text(
              _error!,
              style: NdTextStyles.ui(fontSize: 12, color: p.critical),
            ),
          ],
        ],
      ),
      actions: [
        NdButton(
          label: l10n.cancel,
          variant: NdButtonVariant.ghost,
          onPressed: () => Navigator.of(context).pop(),
        ),
        NdAsyncButton(
          label: _isEdit ? l10n.save : l10n.addHost,
          variant: NdButtonVariant.primary,
          onPressed: _submit,
        ),
      ],
    );
  }
}

class _DialogField extends StatelessWidget {
  const _DialogField({required this.label, required this.child});

  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: NdTextStyles.ui(
            fontSize: 12,
            fontWeight: FontWeight.w500,
            color: context.nd.textSecondary,
          ),
        ),
        const SizedBox(height: 5),
        child,
      ],
    );
  }
}
