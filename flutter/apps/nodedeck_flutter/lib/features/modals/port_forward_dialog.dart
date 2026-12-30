// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

/// Opens the Add / Edit SSH Port Forward dialog (`local -L`, `remote -R`, `socks -D`).
Future<bool?> showPortForwardDialog(
  BuildContext context, {
  required NdAppStore store,
  required NdToastController toasts,
  required HostConfig host,
  PortForwardRule? existing,
}) {
  return showDialog<bool>(
    context: context,
    builder: (ctx) => _PortForwardDialog(
      store: store,
      toasts: toasts,
      host: host,
      existing: existing,
    ),
  );
}

class _PortForwardDialog extends StatefulWidget {
  const _PortForwardDialog({
    required this.store,
    required this.toasts,
    required this.host,
    this.existing,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final HostConfig host;
  final PortForwardRule? existing;

  @override
  State<_PortForwardDialog> createState() => _PortForwardDialogState();
}

class _PortForwardDialogState extends State<_PortForwardDialog> {
  late String _direction;
  late final TextEditingController _nameCtrl;
  late final TextEditingController _localPortCtrl;
  late final TextEditingController _remoteHostCtrl;
  late final TextEditingController _remotePortCtrl;
  String? _error;

  @override
  void initState() {
    super.initState();
    final ex = widget.existing;
    _direction = ex?.direction ?? 'local';
    _nameCtrl = TextEditingController(text: ex?.name ?? '');
    _localPortCtrl = TextEditingController(
      text: ex != null && ex.localPort > 0 ? '${ex.localPort}' : '8888',
    );
    _remoteHostCtrl = TextEditingController(
      text: (ex?.remoteHost.isNotEmpty ?? false) ? ex!.remoteHost : '127.0.0.1',
    );
    _remotePortCtrl = TextEditingController(
      text: ex != null && ex.remotePort > 0 ? '${ex.remotePort}' : '8888',
    );
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _localPortCtrl.dispose();
    _remoteHostCtrl.dispose();
    _remotePortCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final l10n = widget.store.l10n;
    final name = _nameCtrl.text.trim();
    final localPort = int.tryParse(_localPortCtrl.text.trim());
    final isSocks = _direction == 'socks';
    final remoteHost = _remoteHostCtrl.text.trim().isEmpty
        ? '127.0.0.1'
        : _remoteHostCtrl.text.trim();
    final remotePort = isSocks ? 0 : int.tryParse(_remotePortCtrl.text.trim());

    if (localPort == null || localPort < 1 || localPort > 65535) {
      setState(() {
        _error = l10n.t('请输入有效的本地端口 (1-65535)', 'Enter a valid local port (1-65535)');
      });
      return;
    }
    if (!isSocks && (remotePort == null || remotePort < 1 || remotePort > 65535)) {
      setState(() {
        _error = l10n.t('请输入有效的远端端口 (1-65535)', 'Enter a valid remote port (1-65535)');
      });
      return;
    }

    setState(() => _error = null);
    final rule = PortForwardRule(
      id: widget.existing?.id ?? 'pf-${DateTime.now().millisecondsSinceEpoch}',
      hostId: widget.host.id,
      name: name.isNotEmpty
          ? name
          : (isSocks ? 'SOCKS5 :$localPort' : 'Port $localPort -> ${remotePort ?? 0}'),
      direction: _direction,
      localPort: localPort,
      remoteHost: isSocks ? '127.0.0.1' : remoteHost,
      remotePort: remotePort ?? 0,
    );

    try {
      await widget.store.upsertForward(rule);
      widget.toasts.ok(l10n.t('端口转发规则已保存', 'Port forward rule saved'));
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
    final isSocks = _direction == 'socks';

    return NdDialog(
      icon: NdIconData.link,
      title: widget.existing != null
          ? l10n.t('编辑端口转发 · ${widget.host.alias}', 'Edit Port Forward · ${widget.host.alias}')
          : l10n.t('新增端口转发 · ${widget.host.alias}', 'Add Port Forward · ${widget.host.alias}'),
      subtitle: l10n.t(
        '通过 SSH 隧道安全映射本地或远端服务端口',
        'Securely tunnel local, remote, or dynamic SOCKS5 ports over SSH',
      ),
      maxWidth: 460,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l10n.t('转发模式', 'Direction'),
            style: NdTextStyles.ui(fontSize: 12, fontWeight: FontWeight.w500, color: p.textSecondary),
          ),
          const SizedBox(height: 6),
          NdSegmentedBar<String>(
            expand: true,
            selected: _direction,
            items: <NdSegmentItem<String>>[
              NdSegmentItem<String>(value: 'local', label: l10n.t('本地 (-L)', 'Local (-L)')),
              NdSegmentItem<String>(value: 'remote', label: l10n.t('远端 (-R)', 'Remote (-R)')),
              const NdSegmentItem<String>(value: 'socks', label: 'SOCKS5 (-D)'),
            ],
            onChanged: (v) => setState(() => _direction = v),
          ),
          const SizedBox(height: 12),
          Text(
            l10n.t('规则名称', 'Rule Name'),
            style: NdTextStyles.ui(fontSize: 12, fontWeight: FontWeight.w500, color: p.textSecondary),
          ),
          const SizedBox(height: 5),
          TextField(
            controller: _nameCtrl,
            autofocus: true,
            style: NdTextStyles.ui(fontSize: 13, color: p.textPrimary),
            decoration: InputDecoration(
              hintText: l10n.t('例如 Jupyter / TensorBoard', 'e.g. Jupyter / TensorBoard'),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.t('本地端口', 'Local Port'),
                      style: NdTextStyles.ui(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: p.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 5),
                    TextField(
                      controller: _localPortCtrl,
                      keyboardType: TextInputType.number,
                      inputFormatters: <TextInputFormatter>[FilteringTextInputFormatter.digitsOnly],
                      style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
                      decoration: const InputDecoration(hintText: '8888'),
                    ),
                  ],
                ),
              ),
              if (!isSocks) ...[
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.t('远端端口', 'Remote Port'),
                        style: NdTextStyles.ui(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: p.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 5),
                      TextField(
                        controller: _remotePortCtrl,
                        keyboardType: TextInputType.number,
                        inputFormatters: <TextInputFormatter>[FilteringTextInputFormatter.digitsOnly],
                        style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
                        decoration: const InputDecoration(hintText: '8888'),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
          if (!isSocks) ...[
            const SizedBox(height: 10),
            Text(
              l10n.t('目标主机地址', 'Remote Target Host'),
              style: NdTextStyles.ui(fontSize: 12, fontWeight: FontWeight.w500, color: p.textSecondary),
            ),
            const SizedBox(height: 5),
            TextField(
              controller: _remoteHostCtrl,
              style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
              decoration: const InputDecoration(hintText: '127.0.0.1'),
            ),
          ],
          if (_error != null && _error!.isNotEmpty) ...[
            const SizedBox(height: 10),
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
