// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

/// Prompts the user to resolve either a remote single-controller conflict
/// (`HOST_STREAM_BUSY`) or a local active session conflict (`LOCAL_STREAM_ACTIVE`).
Future<bool?> showStreamConflictDialog(
  BuildContext context, {
  required NdAppStore store,
  required NdToastController toasts,
  required StreamConflictInfo conflict,
  Future<void> Function(StreamConflictInfo conflict)? onConfirmTakeover,
}) {
  return showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => _StreamConflictDialog(
      store: store,
      toasts: toasts,
      conflict: conflict,
      onConfirmTakeover: onConfirmTakeover,
    ),
  ).whenComplete(() {
    if (store.pendingStreamConflict == conflict) {
      store.clearPendingStreamConflict();
    }
  });
}

class _StreamConflictDialog extends StatelessWidget {
  const _StreamConflictDialog({
    required this.store,
    required this.toasts,
    required this.conflict,
    this.onConfirmTakeover,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final StreamConflictInfo conflict;
  final Future<void> Function(StreamConflictInfo conflict)? onConfirmTakeover;

  String _hostAlias() {
    for (final h in store.engineState.hosts) {
      if (h.id == conflict.hostId) return h.alias;
    }
    return conflict.hostId;
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final l10n = store.l10n;
    final isRemoteBusy = conflict.isRemoteBusy;
    final alias = _hostAlias();

    void handleCancel() {
      store.clearPendingStreamConflict();
      Navigator.of(context).pop(false);
    }

    return NdDialog(
      icon: NdIconData.warning,
      title: isRemoteBusy ? l10n.hostStreamBusyTitle : l10n.localStreamActiveTitle,
      subtitle: alias,
      maxWidth: 440,
      onClose: handleCancel,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            conflict.message.isNotEmpty
                ? conflict.message
                : (isRemoteBusy ? l10n.hostStreamBusyBody : l10n.localStreamActiveBody),
            style: NdTextStyles.ui(fontSize: 13, color: p.textSecondary, height: 1.5),
          ),
        ],
      ),
      actions: [
        NdButton(
          label: l10n.cancel,
          variant: NdButtonVariant.ghost,
          onPressed: handleCancel,
        ),
        NdAsyncButton(
          icon: NdIconData.playDisplay,
          label: isRemoteBusy
              ? l10n.t('接管并连接', 'Take Over & Connect')
              : l10n.t('切换会话', 'Switch Session'),
          variant: NdButtonVariant.primary,
          onPressed: () async {
            try {
              if (onConfirmTakeover != null) {
                store.clearPendingStreamConflict();
                if (context.mounted) Navigator.of(context).pop(true);
                await onConfirmTakeover!(conflict);
                return;
              }
              final res = await store.startStream(
                conflict.hostId,
                appTitle: conflict.appTitle,
                forceTakeover: true,
                secondaryDisplay: conflict.secondaryDisplay,
                placement: conflict.placement,
              );
              if (res.message.isNotEmpty) {
                toasts.ok(res.message);
              }
              if (context.mounted) Navigator.of(context).pop(true);
            } catch (e) {
              toasts.err(e is EngineApiException ? e.message : e.toString());
              if (context.mounted) Navigator.of(context).pop(false);
            }
          },
        ),
      ],
    );
  }
}
