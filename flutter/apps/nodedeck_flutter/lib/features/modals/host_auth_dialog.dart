import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

/// Prompts for a target host's local Access Password when `HOST_AUTH_REQUIRED` fires.
Future<bool?> showHostAuthDialog(
  BuildContext context, {
  required NdAppStore store,
  required NdToastController toasts,
  required String hostId,
}) {
  return showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => _HostAuthDialog(
      store: store,
      toasts: toasts,
      hostId: hostId,
    ),
  ).whenComplete(() {
    if (store.pendingAuthHostId == hostId) {
      store.clearPendingAuthHost();
    }
  });
}

/// Prompts whether to promote a one-time authorized session to remembered trust
/// after a successful connection (`prompt_remember == true`).
Future<bool?> showRememberAuthDialog(
  BuildContext context, {
  required NdAppStore store,
  required NdToastController toasts,
  required String hostId,
}) {
  return showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => _RememberAuthDialog(
      store: store,
      toasts: toasts,
      hostId: hostId,
    ),
  ).whenComplete(() {
    store.clearPendingRememberAuth();
  });
}

class _HostAuthDialog extends StatefulWidget {
  const _HostAuthDialog({
    required this.store,
    required this.toasts,
    required this.hostId,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final String hostId;

  @override
  State<_HostAuthDialog> createState() => _HostAuthDialogState();
}

class _HostAuthDialogState extends State<_HostAuthDialog> {
  final TextEditingController _pwdCtrl = TextEditingController();
  bool _obscure = true;
  bool _remember = true;
  bool _submitting = false;
  String? _error;

  @override
  void dispose() {
    _pwdCtrl.dispose();
    super.dispose();
  }

  String _hostAlias() {
    for (final h in widget.store.engineState.hosts) {
      if (h.id == widget.hostId) return h.alias;
    }
    return widget.hostId;
  }

  Future<void> _submit() async {
    if (_submitting) return;
    final l10n = widget.store.l10n;
    final pwd = _pwdCtrl.text.trim();
    if (pwd.isEmpty) {
      setState(() => _error = l10n.t('请输入访问密码', 'Please enter the access password'));
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await widget.store.authorizeHost(widget.hostId, pwd, remember: _remember);
      final willResume = widget.store.hasPendingAuthAction;
      widget.toasts.ok(
        willResume
            ? l10n.t('验证通过，正在继续连接…', 'Authorized — resuming connection…')
            : l10n.t('主机授权验证通过，请重试连接', 'Host authorized successfully'),
      );
      if (mounted) Navigator.of(context).pop(true);
      if (willResume) {
        unawaited(widget.store.runPendingAuthAction());
      }
    } catch (e) {
      final msg = e is EngineApiException ? e.message : e.toString();
      if (mounted) setState(() => _error = msg);
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  void _cancel() {
    widget.store.setPendingAuthAction(null);
    widget.store.clearPendingAuthHost();
    Navigator.of(context).pop(false);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final l10n = widget.store.l10n;
    final alias = _hostAlias();

    return NdDialog(
      icon: NdIconData.lock,
      title: l10n.hostAuthRequiredTitle,
      subtitle: alias,
      maxWidth: 430,
      onClose: _cancel,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l10n.hostAuthRequiredBody,
            style: NdTextStyles.ui(fontSize: 12.5, color: p.textSecondary, height: 1.45),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _pwdCtrl,
            autofocus: true,
            obscureText: _obscure,
            style: NdTextStyles.mono(fontSize: 13.5, color: p.textPrimary),
            decoration: InputDecoration(
              hintText: l10n.t('输入目标主机访问密码', 'Enter host access password'),
              suffixIcon: Padding(
                padding: const EdgeInsets.only(right: 4),
                child: NdButton(
                  icon: _obscure ? NdIconData.eye : NdIconData.eyeOff,
                  variant: NdButtonVariant.iconOnly,
                  size: NdButtonSize.small,
                  onPressed: () => setState(() => _obscure = !_obscure),
                ),
              ),
              suffixIconConstraints: const BoxConstraints(maxHeight: 28, maxWidth: 32),
            ),
            onSubmitted: (_) => _submit(),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              SizedBox(
                width: 20,
                height: 20,
                child: Checkbox(
                  value: _remember,
                  activeColor: p.accent,
                  onChanged: (v) => setState(() => _remember = v ?? true),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  l10n.t('记住此设备授权（下次免密连接）', 'Remember this host (skip password next time)'),
                  style: NdTextStyles.ui(fontSize: 12.5, color: p.textSecondary),
                ),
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
          onPressed: _cancel,
        ),
        NdAsyncButton(
          label: l10n.t('验证并继续', 'Verify & Continue'),
          variant: NdButtonVariant.primary,
          onPressed: _submit,
        ),
      ],
    );
  }
}

class _RememberAuthDialog extends StatelessWidget {
  const _RememberAuthDialog({
    required this.store,
    required this.toasts,
    required this.hostId,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final String hostId;

  String _hostAlias() {
    for (final h in store.engineState.hosts) {
      if (h.id == hostId) return h.alias;
    }
    return hostId;
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final l10n = store.l10n;
    final alias = _hostAlias();

    void dismiss() {
      store.clearPendingRememberAuth();
      Navigator.of(context).pop(false);
    }

    return NdDialog(
      icon: NdIconData.key,
      title: l10n.t('记住主机访问授权', 'Remember Host Authorization'),
      subtitle: alias,
      maxWidth: 420,
      onClose: dismiss,
      body: Text(
        l10n.rememberAuthPrompt,
        style: NdTextStyles.ui(fontSize: 13, color: p.textSecondary, height: 1.5),
      ),
      actions: [
        NdButton(
          label: l10n.t('仅本次有效', 'One-Time Only'),
          variant: NdButtonVariant.ghost,
          onPressed: dismiss,
        ),
        NdAsyncButton(
          label: l10n.t('记住密码授权', 'Remember Password'),
          variant: NdButtonVariant.primary,
          onPressed: () async {
            try {
              await store.rememberHostAuth(hostId);
              toasts.ok(l10n.t('已记住主机「$alias」的授权', 'Remembered authorization for "$alias"'));
              if (context.mounted) Navigator.of(context).pop(true);
            } catch (e) {
              toasts.err(e is EngineApiException ? e.message : e.toString());
            }
          },
        ),
      ],
    );
  }
}
