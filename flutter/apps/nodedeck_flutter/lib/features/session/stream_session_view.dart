import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/gestures.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

import '../mobile_controls/key_layout_editor_view.dart';
import '../mobile_controls/virtual_key_models.dart';
import 'stream_texture_controller.dart';

/// Unified 5-platform in-Flutter Remote Desktop session viewport.
///
/// Renders the native `FlutterTexture` inside a full-bleed dark `#070A0E` stage
/// with low-latency mouse/keyboard/scroll forwarding, a collapsible floating
/// top control bar (telemetry HUD, display switcher, privacy screen, remote
/// mic, virtual game keys + layout editor, quick actions, disconnect), and an
/// integrated Stream Stall Recovery overlay.
class StreamSessionView extends StatefulWidget {
  const StreamSessionView({
    super.key,
    required this.store,
    required this.toasts,
    required this.host,
    required this.controller,
    required this.onDisconnect,
    this.onReconnectAfterDisplaySwitch,
    this.initialDisplayMode = 'primary',
    this.initialShowGameKeys = false,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final HostConfig host;
  final StreamTextureController controller;
  final VoidCallback onDisconnect;
  final Future<void> Function(String displayMode)? onReconnectAfterDisplaySwitch;
  final String initialDisplayMode;
  final bool initialShowGameKeys;

  @override
  State<StreamSessionView> createState() => _StreamSessionViewState();
}

class _StreamSessionViewState extends State<StreamSessionView> {
  static const Color _stageBg = Color(0xFF070A0E);
  static const Color _barBg = Color(0xE611161E);
  static const Color _barBorder = Color(0xFF283241);
  static const Color _tealActive = Color(0xFF14B8A6);

  final FocusNode _keyboardFocusNode = FocusNode(debugLabel: 'stream_session_kb');
  final TransformationController _transformController = TransformationController();

  bool _toolbarCollapsed = false;
  bool _showGameKeys = false;
  bool _privacyEnabled = false;
  bool _swapCmdCtrl = false;
  bool _disconnecting = false;
  bool _busyDisplay = false;
  bool _busyPrivacy = false;
  bool _busyMic = false;
  String _displayMode = 'primary';
  int _activeMouseButtons = 0;

  late VirtualKeyLayout _keyLayout;

  @override
  void initState() {
    super.initState();
    _displayMode = StreamPrepareResult.normalizeDisplayMode(widget.initialDisplayMode);
    _showGameKeys = widget.initialShowGameKeys;
    _privacyEnabled = widget.host.privacyScreen;
    _swapCmdCtrl = !kIsWeb && Platform.isMacOS;
    _keyLayout = VirtualKeyLayoutRegistry.layoutForHost(widget.host.id);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _keyboardFocusNode.requestFocus();
      }
    });
  }

  @override
  void didUpdateWidget(covariant StreamSessionView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialDisplayMode != widget.initialDisplayMode) {
      _displayMode = StreamPrepareResult.normalizeDisplayMode(widget.initialDisplayMode);
    }
  }

  @override
  void dispose() {
    _keyboardFocusNode.dispose();
    _transformController.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // Pointer & Keyboard Forwarding
  // ---------------------------------------------------------------------------

  void _forwardPointerPosition(Offset localPosition, Size videoSize) {
    if (videoSize.width <= 0 || videoSize.height <= 0) return;
    final xNorm = (localPosition.dx / videoSize.width).clamp(0.0, 1.0);
    final yNorm = (localPosition.dy / videoSize.height).clamp(0.0, 1.0);
    final tel = widget.controller.telemetry;
    unawaited(
      widget.controller.sendMouseAbs(
        xNorm: xNorm,
        yNorm: yNorm,
        width: tel.width > 0 ? tel.width : 1920,
        height: tel.height > 0 ? tel.height : 1080,
      ),
    );
  }

  void _handlePointerDown(PointerDownEvent event, Size videoSize) {
    if (!_keyboardFocusNode.hasFocus) {
      _keyboardFocusNode.requestFocus();
    }
    _forwardPointerPosition(event.localPosition, videoSize);

    final nextButtons = event.buttons;
    final newlyPressed = nextButtons & ~_activeMouseButtons;
    _activeMouseButtons = nextButtons;

    if ((newlyPressed & kPrimaryMouseButton) != 0) {
      unawaited(widget.controller.sendMouseButton(button: 1, down: true));
    } else if ((newlyPressed & kSecondaryMouseButton) != 0) {
      unawaited(widget.controller.sendMouseButton(button: 3, down: true));
    } else if ((newlyPressed & kMiddleMouseButton) != 0) {
      unawaited(widget.controller.sendMouseButton(button: 2, down: true));
    } else if (event.kind == PointerDeviceKind.touch) {
      unawaited(widget.controller.sendMouseButton(button: 1, down: true));
    }
  }

  void _handlePointerUp(PointerUpEvent event, Size videoSize) {
    _forwardPointerPosition(event.localPosition, videoSize);

    final nextButtons = event.buttons;
    final released = _activeMouseButtons & ~nextButtons;
    _activeMouseButtons = nextButtons;

    if ((released & kPrimaryMouseButton) != 0) {
      unawaited(widget.controller.sendMouseButton(button: 1, down: false));
    }
    if ((released & kSecondaryMouseButton) != 0) {
      unawaited(widget.controller.sendMouseButton(button: 3, down: false));
    }
    if ((released & kMiddleMouseButton) != 0) {
      unawaited(widget.controller.sendMouseButton(button: 2, down: false));
    }
    if (released == 0 && event.kind == PointerDeviceKind.touch) {
      unawaited(widget.controller.sendMouseButton(button: 1, down: false));
    }
  }

  void _handlePointerMove(PointerMoveEvent event, Size videoSize) {
    _forwardPointerPosition(event.localPosition, videoSize);
  }

  void _handlePointerHover(PointerHoverEvent event, Size videoSize) {
    _forwardPointerPosition(event.localPosition, videoSize);
  }

  void _handlePointerSignal(PointerSignalEvent event) {
    if (event is PointerScrollEvent) {
      final dx = (-event.scrollDelta.dx).round();
      final dy = (-event.scrollDelta.dy).round();
      if (dx != 0 || dy != 0) {
        unawaited(widget.controller.sendScroll(dx: dx, dy: dy));
      }
    }
  }

  void _handleKeyEvent(KeyEvent event) {
    if (event is KeyRepeatEvent) return;
    final down = event is KeyDownEvent;
    final up = event is KeyUpEvent;
    if (!down && !up) return;

    final vk = StreamTextureController.logicalKeyToWindowsVk(
      event.logicalKey,
      swapCmdCtrl: _swapCmdCtrl,
    );
    if (vk == null) return;

    final mods = StreamTextureController.modifierMaskFromKeyboard(
      HardwareKeyboard.instance,
      swapCmdCtrl: _swapCmdCtrl,
    );
    unawaited(widget.controller.sendKey(vk: vk, down: down, mods: mods));
  }

  // ---------------------------------------------------------------------------
  // Toolbar Actions
  // ---------------------------------------------------------------------------

  Future<void> _switchDisplay(String mode) async {
    if (_busyDisplay) return;
    final l10n = widget.store.l10n;
    final canonical = StreamPrepareResult.normalizeDisplayMode(mode);
    setState(() => _busyDisplay = true);
    try {
      final tel = widget.controller.telemetry;
      final res = await widget.store.switchStreamDisplay(
        widget.host.id,
        mode: canonical,
        width: tel.width > 0 ? tel.width : null,
        height: tel.height > 0 ? tel.height : null,
        fps: widget.host.fps > 0 ? widget.host.fps : null,
      );
      if (!res.ok) {
        widget.toasts.err(
          res.message.isNotEmpty ? res.message : l10n.streamDisplaySwitched,
        );
        return;
      }
      if (mounted) {
        setState(() => _displayMode = canonical);
      }
      widget.toasts.ok(
        res.message.isNotEmpty ? res.message : l10n.streamDisplaySwitched,
      );
      if (widget.onReconnectAfterDisplaySwitch != null) {
        await widget.onReconnectAfterDisplaySwitch!(canonical);
      }
    } catch (e) {
      widget.toasts.err(e is EngineApiException ? e.message : e.toString());
    } finally {
      if (mounted) setState(() => _busyDisplay = false);
    }
  }

  Future<void> _togglePrivacy() async {
    if (_busyPrivacy) return;
    final l10n = widget.store.l10n;
    final next = !_privacyEnabled;
    setState(() => _busyPrivacy = true);
    try {
      final st = await widget.store.setRemotePrivacy(widget.host.id, next);
      if (mounted) {
        setState(() => _privacyEnabled = st.privacyActive || next);
      }
      widget.toasts.ok(
        st.message.isNotEmpty
            ? st.message
            : (next ? l10n.streamPrivacyEnabled : l10n.streamPrivacyDisabled),
      );
    } catch (e) {
      widget.toasts.err(e is EngineApiException ? e.message : e.toString());
    } finally {
      if (mounted) setState(() => _busyPrivacy = false);
    }
  }

  Future<void> _toggleRemoteMic() async {
    if (_busyMic) return;
    final l10n = widget.store.l10n;
    final active = widget.store.remoteMicStatus.active;
    setState(() => _busyMic = true);
    try {
      if (active) {
        final st = await widget.store.stopRemoteMic();
        widget.toasts.info(
          st.message.isNotEmpty ? st.message : l10n.streamRemoteMicDisabled,
        );
      } else {
        final st = await widget.store.startRemoteMic(widget.host.id);
        widget.toasts.ok(
          st.message.isNotEmpty ? st.message : l10n.streamRemoteMicEnabled,
        );
      }
    } catch (e) {
      widget.toasts.err(e is EngineApiException ? e.message : e.toString());
    } finally {
      if (mounted) setState(() => _busyMic = false);
    }
  }

  Future<void> _openKeyEditor() async {
    final saved = await openKeyLayoutEditor(
      context,
      initialLayout: _keyLayout,
      l10n: widget.store.l10n,
      hostAlias: widget.host.alias,
    );
    if (saved != null && mounted) {
      VirtualKeyLayoutRegistry.saveLayoutForHost(widget.host.id, saved);
      setState(() {
        _keyLayout = saved;
        _showGameKeys = true;
      });
      widget.toasts.ok(widget.store.l10n.keyLayoutSaved);
    }
  }

  Future<void> _handleQuickAction(String action) async {
    final l10n = widget.store.l10n;
    switch (action) {
      case 'ctrl_alt_del':
        await widget.controller.sendCtrlAltDel();
        widget.toasts.info(l10n.streamCtrlAltDelSent);
      case 'swap_cmd_ctrl':
        setState(() => _swapCmdCtrl = !_swapCmdCtrl);
      case 'lock_remote':
        try {
          final msg = await widget.store.lockRemoteScreen(widget.host.id);
          widget.toasts.ok(
            msg.isNotEmpty ? msg : l10n.lockRemoteScreenTriggered,
          );
        } catch (e) {
          widget.toasts.err(e is EngineApiException ? e.message : e.toString());
        }
      case 'sync_clipboard':
        try {
          final clip = await Clipboard.getData(Clipboard.kTextPlain);
          final text = clip?.text ?? '';
          if (text.isEmpty) {
            widget.toasts.info(l10n.streamClipboardEmpty);
            return;
          }
          await widget.controller.sendClipboard(text);
          widget.toasts.ok(l10n.streamClipboardSynced);
        } catch (e) {
          widget.toasts.err(e.toString());
        }
    }
  }

  Future<void> _disconnect() async {
    if (_disconnecting) return;
    setState(() => _disconnecting = true);
    try {
      if (widget.store.remoteMicStatus.active) {
        try {
          await widget.store.stopRemoteMic();
        } catch (_) {}
      }
      await widget.controller.destroySession();
      try {
        await widget.store.teardownStream(hostId: widget.host.id);
      } catch (_) {
        try {
          await widget.store.stopStream();
        } catch (_) {}
      }
    } finally {
      if (mounted) {
        widget.onDisconnect();
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[widget.store, widget.controller]),
      builder: (context, _) {
        final l10n = widget.store.l10n;
        final tel = widget.controller.telemetry;
        final textureId = widget.controller.textureId;
        final stall = widget.store.activeStreamStall;
        final micActive = widget.store.remoteMicStatus.active;

        return ColoredBox(
          key: const ValueKey<String>('stream_session_stage'),
          color: _stageBg,
          child: KeyboardListener(
            focusNode: _keyboardFocusNode,
            autofocus: true,
            onKeyEvent: _handleKeyEvent,
            child: Stack(
              fit: StackFit.expand,
              children: [
                // 1. Video Texture Surface (AspectRatio + InteractiveViewer + Pointer Listener)
                Center(
                  child: AspectRatio(
                    aspectRatio: tel.aspectRatio,
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        final videoSize = Size(
                          constraints.maxWidth,
                          constraints.maxHeight,
                        );
                        return InteractiveViewer(
                          transformationController: _transformController,
                          minScale: 1.0,
                          maxScale: 3.0,
                          panEnabled: false,
                          scaleEnabled: true,
                          child: Listener(
                            key: const ValueKey<String>('stream_video_input_surface'),
                            behavior: HitTestBehavior.opaque,
                            onPointerDown: (e) => _handlePointerDown(e, videoSize),
                            onPointerUp: (e) => _handlePointerUp(e, videoSize),
                            onPointerMove: (e) => _handlePointerMove(e, videoSize),
                            onPointerHover: (e) => _handlePointerHover(e, videoSize),
                            onPointerSignal: _handlePointerSignal,
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                if (textureId != null)
                                  Texture(
                                    key: ValueKey<String>('stream_video_texture_$textureId'),
                                    textureId: textureId,
                                    filterQuality: FilterQuality.medium,
                                  )
                                else
                                  _WaitingPlaceholder(
                                    label: l10n.streamSessionConnecting,
                                  ),
                                if (textureId != null && !widget.controller.connected && stall == null)
                                  Positioned(
                                    bottom: 18,
                                    left: 0,
                                    right: 0,
                                    child: Center(
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 12,
                                          vertical: 6,
                                        ),
                                        decoration: BoxDecoration(
                                          color: _barBg,
                                          borderRadius: BorderRadius.circular(999),
                                          border: Border.all(color: _barBorder),
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            const SizedBox(
                                              width: 12,
                                              height: 12,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 1.8,
                                                color: _tealActive,
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            Text(
                                              l10n.streamSessionWaitingFrame,
                                              style: NdTextStyles.ui(
                                                fontSize: 12,
                                                color: Colors.white.withValues(alpha: 0.85),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ),

                // 2. Virtual Game Keys Overlay directly over the video texture
                if (_showGameKeys)
                  Positioned.fill(
                    child: VirtualKeyOverlay(
                      key: const ValueKey<String>('stream_virtual_key_overlay'),
                      layout: _keyLayout,
                      onKeyDown: (code) =>
                          unawaited(widget.controller.sendVirtualKey(code, down: true)),
                      onKeyUp: (code) =>
                          unawaited(widget.controller.sendVirtualKey(code, down: false)),
                      onMouseClick: (code) =>
                          unawaited(widget.controller.sendVirtualMouseClick(code)),
                    ),
                  ),

                // 3. Collapsible Floating Top Control Bar
                Positioned(
                  top: 10,
                  left: 12,
                  right: 12,
                  child: SafeArea(
                    bottom: false,
                    child: Align(
                      alignment: Alignment.topCenter,
                      child: _toolbarCollapsed
                          ? _buildCollapsedPill(l10n, tel, micActive)
                          : _buildExpandedToolbar(l10n, tel, micActive),
                    ),
                  ),
                ),

                // 4. Integrated Stream Stall Recovery Overlay
                if (stall != null)
                  Positioned.fill(
                    child: _StreamStallRecoveryOverlay(
                      alert: stall,
                      store: widget.store,
                      toasts: widget.toasts,
                      host: widget.host,
                      onDisconnect: _disconnect,
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildCollapsedPill(
    NdL10n l10n,
    StreamTelemetry tel,
    bool micActive,
  ) {
    final compactMetrics = tel.fps > 0
        ? '${tel.fps.round()} FPS${tel.rttMs > 0 ? ' · ${tel.rttMs.round()}ms' : ''}'
        : l10n.online;

    return Tooltip(
      message: l10n.streamExpandToolbar,
      child: GestureDetector(
        key: const ValueKey<String>('stream_toolbar_collapsed_pill'),
        onTap: () => setState(() => _toolbarCollapsed = false),
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: _barBg,
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: _barBorder, width: 1),
              boxShadow: const <BoxShadow>[
                BoxShadow(
                  color: Color(0x66000000),
                  blurRadius: 14,
                  offset: Offset(0, 4),
                ),
              ],
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                NdStatusDot(
                  status: widget.controller.connected
                      ? NdStatusKind.online
                      : NdStatusKind.warning,
                  size: 7,
                  glow: widget.controller.connected,
                ),
                const SizedBox(width: 7),
                Text(
                  widget.host.alias,
                  style: NdTextStyles.ui(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  compactMetrics,
                  style: NdTextStyles.mono(
                    fontSize: 11,
                    color: Colors.white.withValues(alpha: 0.72),
                  ),
                ),
                if (micActive) ...[
                  const SizedBox(width: 6),
                  const NdIcon(NdIconData.mic, size: 12, color: _tealActive),
                ],
                const SizedBox(width: 6),
                NdIcon(
                  NdIconData.sliders,
                  size: 12.5,
                  color: Colors.white.withValues(alpha: 0.8),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildExpandedToolbar(
    NdL10n l10n,
    StreamTelemetry tel,
    bool micActive,
  ) {
    final telemetryText = tel.formatCompactBadge();

    return Container(
      key: const ValueKey<String>('stream_toolbar_expanded'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: _barBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: _barBorder, width: 1),
        boxShadow: const <BoxShadow>[
          BoxShadow(
            color: Color(0x88000000),
            blurRadius: 20,
            offset: Offset(0, 6),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Host identity + live telemetry badge
                  NdStatusDot(
                    status: widget.controller.connected
                        ? NdStatusKind.online
                        : NdStatusKind.warning,
                    size: 7.5,
                    glow: widget.controller.connected,
                  ),
                  const SizedBox(width: 7),
                  Text(
                    widget.host.alias,
                    style: NdTextStyles.ui(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: Colors.white,
                    ),
                  ),
                  if (telemetryText.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    Container(
                      key: const ValueKey<String>('stream_telemetry_badge'),
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.08),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.12),
                        ),
                      ),
                      child: Text(
                        telemetryText,
                        style: NdTextStyles.mono(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: const Color(0xFF93C5FD),
                        ),
                      ),
                    ),
                  ],
                  _barDivider(),

                  // Display Switcher popup
                  PopupMenuButton<String>(
                    key: const ValueKey<String>('stream_display_switcher'),
                    tooltip: l10n.streamDisplaySwitcher,
                    color: const Color(0xFF161C26),
                    surfaceTintColor: Colors.transparent,
                    elevation: 12,
                    offset: const Offset(0, 34),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                      side: const BorderSide(color: _barBorder),
                    ),
                    onSelected: _switchDisplay,
                    itemBuilder: (_) => <PopupMenuEntry<String>>[
                      _displayMenuItem('primary', l10n.streamDisplayPrimary),
                      _displayMenuItem('extend', l10n.streamDisplayExtendVirtual),
                      _displayMenuItem('virtual_only', l10n.streamDisplayOnlyVirtual),
                    ],
                    child: _ToolbarChip(
                      icon: NdIconData.display2,
                      label: _displayLabel(l10n, _displayMode),
                      active: _displayMode != 'primary',
                      busy: _busyDisplay,
                    ),
                  ),
                  const SizedBox(width: 5),

                  // Privacy Screen toggle
                  _ToolbarChip(
                    key: const ValueKey<String>('stream_privacy_toggle'),
                    icon: _privacyEnabled ? NdIconData.eyeOff : NdIconData.eye,
                    label: l10n.streamPrivacyShort,
                    active: _privacyEnabled,
                    busy: _busyPrivacy,
                    onTap: _togglePrivacy,
                  ),
                  const SizedBox(width: 5),

                  // Remote Mic toggle (teal indicator when active)
                  _ToolbarChip(
                    key: const ValueKey<String>('stream_mic_toggle'),
                    icon: micActive ? NdIconData.mic : NdIconData.micOff,
                    label: l10n.streamRemoteMic,
                    active: micActive,
                    activeColor: _tealActive,
                    busy: _busyMic,
                    onTap: _toggleRemoteMic,
                  ),
                  const SizedBox(width: 5),

                  // Game Keys Overlay toggle
                  _ToolbarChip(
                    key: const ValueKey<String>('stream_game_keys_toggle'),
                    icon: NdIconData.gamepad,
                    label: l10n.streamGameKeys,
                    active: _showGameKeys,
                    onTap: () => setState(() => _showGameKeys = !_showGameKeys),
                  ),
                  if (_showGameKeys) ...[
                    const SizedBox(width: 5),
                    _ToolbarChip(
                      key: const ValueKey<String>('stream_edit_key_layout_btn'),
                      icon: NdIconData.edit,
                      label: l10n.streamEditKeyLayout,
                      onTap: _openKeyEditor,
                    ),
                  ],
                  const SizedBox(width: 5),

                  // Quick Actions popup
                  PopupMenuButton<String>(
                    key: const ValueKey<String>('stream_quick_actions_menu'),
                    tooltip: l10n.streamQuickActions,
                    color: const Color(0xFF161C26),
                    surfaceTintColor: Colors.transparent,
                    elevation: 12,
                    offset: const Offset(0, 34),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                      side: const BorderSide(color: _barBorder),
                    ),
                    onSelected: _handleQuickAction,
                    itemBuilder: (_) => <PopupMenuEntry<String>>[
                      _quickActionItem('ctrl_alt_del', NdIconData.bolt, l10n.streamCtrlAltDel),
                      _quickActionItem(
                        'swap_cmd_ctrl',
                        _swapCmdCtrl ? NdIconData.check : NdIconData.key,
                        l10n.streamSwapCmdCtrl,
                        highlighted: _swapCmdCtrl,
                      ),
                      _quickActionItem('lock_remote', NdIconData.lock, l10n.lockRemoteScreen),
                      _quickActionItem('sync_clipboard', NdIconData.copy, l10n.streamSyncClipboard),
                    ],
                    child: _ToolbarChip(
                      icon: NdIconData.moreHorizontal,
                      label: l10n.streamQuickActions,
                    ),
                  ),
                ],
              ),
            ),
          ),

          _barDivider(),

          // Pinned Collapse toolbar button
          Tooltip(
            message: l10n.streamCollapseToolbar,
            child: _ToolbarChip(
              key: const ValueKey<String>('stream_toolbar_collapse_btn'),
              icon: NdIconData.arrowUp,
              onTap: () => setState(() => _toolbarCollapsed = true),
            ),
          ),
          const SizedBox(width: 5),

          // Pinned Disconnect button (always reachable without horizontal scroll)
          _ToolbarChip(
            key: const ValueKey<String>('stream_disconnect_btn'),
            icon: NdIconData.close,
            label: l10n.streamDisconnect,
            danger: true,
            busy: _disconnecting,
            onTap: _disconnect,
          ),
        ],
      ),
    );
  }

  Widget _barDivider() {
    return Container(
      width: 1,
      height: 18,
      margin: const EdgeInsets.symmetric(horizontal: 8),
      color: _barBorder,
    );
  }

  String _displayLabel(NdL10n l10n, String mode) {
    return switch (StreamPrepareResult.normalizeDisplayMode(mode)) {
      'extend' => l10n.streamDisplayExtendVirtual,
      'virtual_only' => l10n.streamDisplayOnlyVirtual,
      _ => l10n.streamDisplayPrimary,
    };
  }

  PopupMenuItem<String> _displayMenuItem(String value, String label) {
    final selected = _displayMode == value;
    return PopupMenuItem<String>(
      value: value,
      height: 34,
      child: Row(
        children: [
          SizedBox(
            width: 16,
            child: selected
                ? const NdIcon(NdIconData.check, size: 13, color: _tealActive)
                : null,
          ),
          const SizedBox(width: 6),
          Text(
            label,
            style: NdTextStyles.ui(
              fontSize: 12.5,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              color: selected ? _tealActive : Colors.white,
            ),
          ),
        ],
      ),
    );
  }

  PopupMenuItem<String> _quickActionItem(
    String value,
    NdIconData icon,
    String label, {
    bool highlighted = false,
  }) {
    return PopupMenuItem<String>(
      value: value,
      height: 34,
      child: Row(
        children: [
          NdIcon(
            icon,
            size: 13.5,
            color: highlighted ? _tealActive : Colors.white.withValues(alpha: 0.78),
          ),
          const SizedBox(width: 8),
          Text(
            label,
            style: NdTextStyles.ui(
              fontSize: 12.5,
              fontWeight: highlighted ? FontWeight.w600 : FontWeight.w500,
              color: highlighted ? _tealActive : Colors.white,
            ),
          ),
        ],
      ),
    );
  }
}

class _ToolbarChip extends StatefulWidget {
  const _ToolbarChip({
    super.key,
    required this.icon,
    this.label,
    this.active = false,
    this.danger = false,
    this.busy = false,
    this.activeColor = const Color(0xFF3B82F6),
    this.onTap,
  });

  final NdIconData icon;
  final String? label;
  final bool active;
  final bool danger;
  final bool busy;
  final Color activeColor;
  final VoidCallback? onTap;

  @override
  State<_ToolbarChip> createState() => _ToolbarChipState();
}

class _ToolbarChipState extends State<_ToolbarChip> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final Color fg;
    final Color bg;
    final Color border;

    if (widget.danger) {
      fg = Colors.white;
      bg = _hovered ? const Color(0xFFDC2626) : const Color(0xFFEF4444);
      border = const Color(0xFFF87171);
    } else if (widget.active) {
      fg = Colors.white;
      bg = widget.activeColor.withValues(alpha: _hovered ? 0.34 : 0.24);
      border = widget.activeColor.withValues(alpha: 0.85);
    } else {
      fg = Colors.white.withValues(alpha: 0.90);
      bg = Colors.white.withValues(alpha: _hovered ? 0.14 : 0.06);
      border = Colors.white.withValues(alpha: 0.14);
    }

    final child = MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 100),
        height: 28,
        padding: EdgeInsets.symmetric(
          horizontal: widget.label != null ? 9 : 7,
        ),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(7),
          border: Border.all(color: border, width: 1),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (widget.busy)
              SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(
                  strokeWidth: 1.7,
                  color: fg,
                ),
              )
            else
              NdIcon(
                widget.icon,
                size: 13.5,
                color: widget.active && !widget.danger ? widget.activeColor : fg,
              ),
            if (widget.label != null) ...[
              const SizedBox(width: 5),
              Text(
                widget.label!,
                style: NdTextStyles.ui(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: fg,
                ),
              ),
            ],
          ],
        ),
      ),
    );

    if (widget.onTap == null) return child;
    return GestureDetector(
      onTap: widget.busy ? null : widget.onTap,
      child: child,
    );
  }
}

class _WaitingPlaceholder extends StatelessWidget {
  const _WaitingPlaceholder({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      color: const Color(0xFF0A0F16),
      alignment: Alignment.center,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(
            width: 24,
            height: 24,
            child: CircularProgressIndicator(
              strokeWidth: 2.2,
              color: Color(0xFF14B8A6),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            label,
            style: NdTextStyles.ui(
              fontSize: 13,
              color: Colors.white.withValues(alpha: 0.78),
            ),
          ),
        ],
      ),
    );
  }
}

class _StreamStallRecoveryOverlay extends StatefulWidget {
  const _StreamStallRecoveryOverlay({
    required this.alert,
    required this.store,
    required this.toasts,
    required this.host,
    required this.onDisconnect,
  });

  final StreamStallAlert alert;
  final NdAppStore store;
  final NdToastController toasts;
  final HostConfig host;
  final Future<void> Function() onDisconnect;

  @override
  State<_StreamStallRecoveryOverlay> createState() =>
      _StreamStallRecoveryOverlayState();
}

class _StreamStallRecoveryOverlayState
    extends State<_StreamStallRecoveryOverlay> {
  bool _reconnecting = false;

  Future<void> _reconnect() async {
    if (_reconnecting) return;
    final l10n = widget.store.l10n;
    setState(() => _reconnecting = true);
    try {
      final res = await widget.store.reconnectStream(
        hostId: widget.alert.hostId.isNotEmpty ? widget.alert.hostId : widget.host.id,
      );
      widget.toasts.ok(
        res.message.isNotEmpty ? res.message : l10n.streamReconnectStarted,
      );
    } catch (e) {
      widget.toasts.err(e is EngineApiException ? e.message : e.toString());
    } finally {
      if (mounted) setState(() => _reconnecting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = widget.store.l10n;
    final detailParts = <String>[
      if (widget.alert.hostAlias.isNotEmpty) widget.alert.hostAlias,
      if (widget.alert.stallMs != null && widget.alert.stallMs! > 0)
        '${(widget.alert.stallMs! / 1000.0).toStringAsFixed(1)}s',
      if (widget.alert.message.isNotEmpty) widget.alert.message,
    ];

    return Container(
      key: const ValueKey<String>('stream_stall_overlay'),
      color: const Color(0xB8070A0E),
      alignment: Alignment.center,
      padding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Container(
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            color: const Color(0xFF131922),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: const Color(0xFFF59E0B).withValues(alpha: 0.55),
              width: 1.2,
            ),
            boxShadow: const <BoxShadow>[
              BoxShadow(
                color: Color(0x99000000),
                blurRadius: 28,
                offset: Offset(0, 10),
              ),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 44,
                height: 44,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: const Color(0xFFF59E0B).withValues(alpha: 0.16),
                  shape: BoxShape.circle,
                ),
                child: const NdIcon(
                  NdIconData.warning,
                  size: 22,
                  color: Color(0xFFF59E0B),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                l10n.streamStallOverlayTitle,
                textAlign: TextAlign.center,
                style: NdTextStyles.ui(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w700,
                  color: Colors.white,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                detailParts.isNotEmpty
                    ? detailParts.join(' · ')
                    : l10n.streamStallOverlayBody,
                textAlign: TextAlign.center,
                style: NdTextStyles.ui(
                  fontSize: 12.5,
                  color: Colors.white.withValues(alpha: 0.72),
                ),
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  NdButton(
                    key: const ValueKey<String>('stream_stall_reconnect_btn'),
                    icon: NdIconData.refresh,
                    label: _reconnecting
                        ? l10n.reconnectingStream
                        : l10n.reconnectNow,
                    variant: NdButtonVariant.primary,
                    loading: _reconnecting,
                    onPressed: _reconnecting ? null : _reconnect,
                  ),
                  const SizedBox(width: 10),
                  NdButton(
                    key: const ValueKey<String>('stream_stall_disconnect_btn'),
                    icon: NdIconData.close,
                    label: l10n.streamDisconnect,
                    variant: NdButtonVariant.danger,
                    onPressed: () => unawaited(widget.onDisconnect()),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
