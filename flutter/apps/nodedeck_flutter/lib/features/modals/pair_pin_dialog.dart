// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

/// Opens the 4-digit Sunshine PIN pairing dialog.
Future<bool?> showPairPinDialog(
  BuildContext context, {
  required NdAppStore store,
  required NdToastController toasts,
  required HostConfig host,
}) {
  return showDialog<bool>(
    context: context,
    builder: (ctx) => _PairPinDialog(
      store: store,
      toasts: toasts,
      host: host,
    ),
  );
}

class _PairPinDialog extends StatefulWidget {
  const _PairPinDialog({
    required this.store,
    required this.toasts,
    required this.host,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final HostConfig host;

  @override
  State<_PairPinDialog> createState() => _PairPinDialogState();
}

class _PairPinDialogState extends State<_PairPinDialog> {
  final TextEditingController _pinCtrl = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _pinCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final l10n = widget.store.l10n;
    final pin = _pinCtrl.text.trim();
    if (pin.length != 4) {
      setState(() => _error = l10n.t('请输入 4 位数字 PIN 码', 'Enter a 4-digit numeric PIN'));
      return;
    }
    setState(() => _error = null);
    try {
      await widget.store.pairWithPin(widget.host.id, pin);
      widget.toasts.ok(
        l10n.t('已与「${widget.host.alias}」完成配对', 'Paired with "${widget.host.alias}"'),
      );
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
      icon: NdIconData.key,
      title: '${l10n.pairWithPin} · ${widget.host.alias}',
      subtitle: widget.host.primaryAddress,
      maxWidth: 400,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l10n.t(
              '输入任意 4 位数字配对 PIN，并在目标主机的 Sunshine Web 控制台 (PIN 页面) 中输入相同的 4 位数字以建立 TLS 信任。',
              'Enter any 4-digit pairing PIN here and enter the exact same PIN on the target host Sunshine Web UI (PIN page) to establish TLS trust.',
            ),
            style: NdTextStyles.ui(fontSize: 12.5, color: p.textSecondary, height: 1.45),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _pinCtrl,
            autofocus: true,
            maxLength: 4,
            textAlign: TextAlign.center,
            keyboardType: TextInputType.number,
            inputFormatters: <TextInputFormatter>[
              FilteringTextInputFormatter.digitsOnly,
              LengthLimitingTextInputFormatter(4),
            ],
            style: NdTextStyles.mono(
              fontSize: 24,
              fontWeight: FontWeight.w700,
              color: p.textPrimary,
              letterSpacing: 10,
            ),
            decoration: const InputDecoration(
              hintText: '0000',
              counterText: '',
              contentPadding: EdgeInsets.symmetric(vertical: 12, horizontal: 16),
            ),
            onSubmitted: (_) => _submit(),
          ),
          if (_error != null && _error!.isNotEmpty) ...[
            const SizedBox(height: 10),
            Text(
              _error!,
              textAlign: TextAlign.center,
              style: NdTextStyles.ui(fontSize: 12, color: p.critical),
            ),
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
          label: l10n.t('开始配对', 'Pair Now'),
          variant: NdButtonVariant.primary,
          onPressed: _submit,
        ),
      ],
    );
  }
}
