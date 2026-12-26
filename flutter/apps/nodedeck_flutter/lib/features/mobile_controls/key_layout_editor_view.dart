import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kIsWeb;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

import 'virtual_key_models.dart';

/// Opens [KeyLayoutEditorView] as a full-screen route and returns the saved
/// [VirtualKeyLayout] (or null if dismissed without saving).
Future<VirtualKeyLayout?> openKeyLayoutEditor(
  BuildContext context, {
  required VirtualKeyLayout initialLayout,
  required NdL10n l10n,
  String? hostAlias,
}) {
  return Navigator.of(context).push<VirtualKeyLayout>(
    MaterialPageRoute<VirtualKeyLayout>(
      fullscreenDialog: true,
      builder: (routeCtx) => KeyLayoutEditorView(
        initialLayout: initialLayout,
        l10n: l10n,
        hostAlias: hostAlias,
        onSave: (saved) => Navigator.of(routeCtx).pop(saved),
        onClose: () => Navigator.of(routeCtx).pop(),
      ),
    ),
  );
}

/// Interactive full-canvas Virtual Touch / Mouse & WASD Game Key Layout Editor.
///
/// Features a live 16:9 remote canvas preview with subtle grid snapping,
/// drag-to-reposition keys clamped to `[0.04, 0.96]`, preset switcher
/// (`WASD` / `MOBA` / `Office`), opacity slider, Touch vs Trackpad toggle,
/// and a bottom inspector strip for scale, binding, shape, toggle hold, and delete.
class KeyLayoutEditorView extends StatefulWidget {
  const KeyLayoutEditorView({
    super.key,
    required this.initialLayout,
    required this.l10n,
    this.hostAlias,
    this.onSave,
    this.onClose,
  });

  final VirtualKeyLayout initialLayout;
  final NdL10n l10n;
  final String? hostAlias;
  final ValueChanged<VirtualKeyLayout>? onSave;
  final VoidCallback? onClose;

  @override
  State<KeyLayoutEditorView> createState() => _KeyLayoutEditorViewState();
}

class _KeyLayoutEditorViewState extends State<KeyLayoutEditorView> {
  late VirtualKeyLayout _layout;
  late String _activePresetId;
  String? _selectedKeyId;
  int _customKeyCounter = 1;

  static const double _minNorm = 0.04;
  static const double _maxNorm = 0.96;
  static const double _gridSnapStep = 0.02;

  @override
  void initState() {
    super.initState();
    _layout = widget.initialLayout;
    _activePresetId = _inferPresetId(widget.initialLayout.id);
    if (_layout.keys.isNotEmpty) {
      _selectedKeyId = _layout.keys.first.id;
    }
  }

  String _inferPresetId(String id) {
    if (id == VirtualKeyPresets.mobaId) return VirtualKeyPresets.mobaId;
    if (id == VirtualKeyPresets.officeId) return VirtualKeyPresets.officeId;
    return VirtualKeyPresets.wasdId;
  }

  VirtualKeyItem? get _selectedKey {
    final targetId = _selectedKeyId;
    if (targetId == null) return null;
    for (final k in _layout.keys) {
      if (k.id == targetId) return k;
    }
    return null;
  }

  void _switchPreset(String presetId) {
    final preset = VirtualKeyPresets.byId(presetId);
    setState(() {
      _activePresetId = presetId;
      _layout = preset.copyWith(
        opacity: _layout.opacity,
      );
      _selectedKeyId = _layout.keys.isNotEmpty ? _layout.keys.first.id : null;
    });
  }

  void _resetPreset() {
    final preset = VirtualKeyPresets.byId(_activePresetId);
    setState(() {
      _layout = preset;
      _selectedKeyId = _layout.keys.isNotEmpty ? _layout.keys.first.id : null;
    });
  }

  void _addKey() {
    final idx = _customKeyCounter++;
    final offset = ((idx % 5) - 2) * 0.04;
    final newItem = VirtualKeyItem(
      id: 'custom_${DateTime.now().microsecondsSinceEpoch}_$idx',
      label: 'F$idx',
      keyCode: 'KeyF$idx',
      xNorm: (0.50 + offset).clamp(_minNorm, _maxNorm),
      yNorm: (0.50 + offset).clamp(_minNorm, _maxNorm),
      scale: 1.0,
      shape: VirtualKeyShape.circle,
    );
    setState(() {
      _layout = _layout.copyWith(
        keys: List<VirtualKeyItem>.unmodifiable(<VirtualKeyItem>[
          ..._layout.keys,
          newItem,
        ]),
      );
      _selectedKeyId = newItem.id;
    });
  }

  void _updateKey(VirtualKeyItem updated) {
    final nextKeys = _layout.keys
        .map((k) => k.id == updated.id ? updated : k)
        .toList(growable: false);
    setState(() {
      _layout = _layout.copyWith(keys: List<VirtualKeyItem>.unmodifiable(nextKeys));
    });
  }

  void _deleteSelectedKey() {
    final id = _selectedKeyId;
    if (id == null) return;
    final remaining = _layout.keys.where((k) => k.id != id).toList(growable: false);
    setState(() {
      _layout = _layout.copyWith(keys: List<VirtualKeyItem>.unmodifiable(remaining));
      _selectedKeyId = remaining.isNotEmpty ? remaining.first.id : null;
    });
  }

  void _moveKeyByDelta(String keyId, Offset deltaPx, Size canvasSize) {
    if (canvasSize.width <= 0 || canvasSize.height <= 0) return;
    VirtualKeyItem? target;
    for (final k in _layout.keys) {
      if (k.id == keyId) {
        target = k;
        break;
      }
    }
    if (target == null) return;
    final nextX = (target.xNorm + deltaPx.dx / canvasSize.width).clamp(_minNorm, _maxNorm);
    final nextY = (target.yNorm + deltaPx.dy / canvasSize.height).clamp(_minNorm, _maxNorm);
    _updateKey(target.copyWith(xNorm: nextX, yNorm: nextY));
  }

  void _snapKeyToGrid(String keyId) {
    VirtualKeyItem? target;
    for (final k in _layout.keys) {
      if (k.id == keyId) {
        target = k;
        break;
      }
    }
    if (target == null) return;
    final snappedX = ((target.xNorm / _gridSnapStep).round() * _gridSnapStep)
        .clamp(_minNorm, _maxNorm);
    final snappedY = ((target.yNorm / _gridSnapStep).round() * _gridSnapStep)
        .clamp(_minNorm, _maxNorm);
    _updateKey(target.copyWith(xNorm: snappedX, yNorm: snappedY));
  }

  Future<void> _openBindingPicker(VirtualKeyItem item) async {
    final l10n = widget.l10n;
    final customLabelCtrl = TextEditingController(text: item.label);
    final customCodeCtrl = TextEditingController(text: item.keyCode);

    final picked = await showDialog<VirtualKeyItem>(
      context: context,
      builder: (dialogCtx) {
        final dp = dialogCtx.nd;
        return NdDialog(
          title: l10n.keyBinding,
          subtitle: '${item.label} (${item.keyCode})',
          icon: NdIconData.gamepad,
          maxWidth: 460,
          body: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final opt in kVirtualKeyBindings)
                      GestureDetector(
                        onTap: () => Navigator.of(dialogCtx).pop(
                          item.copyWith(
                            label: opt.label,
                            keyCode: opt.keyCode,
                            isMouseButton: opt.isMouseButton,
                          ),
                        ),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: item.keyCode == opt.keyCode
                                ? dp.accent.withValues(alpha: 0.22)
                                : dp.segmentedBg,
                            borderRadius: NdRadii.controlBorder,
                            border: Border.all(
                              color: item.keyCode == opt.keyCode
                                  ? dp.accent
                                  : dp.border,
                            ),
                          ),
                          child: Text(
                            opt.label,
                            style: NdTextStyles.mono(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: item.keyCode == opt.keyCode
                                  ? dp.accent
                                  : dp.textPrimary,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                Divider(height: 1, thickness: 1, color: dp.divider),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: customLabelCtrl,
                        style: NdTextStyles.ui(fontSize: 12.5, color: dp.textPrimary),
                        decoration: InputDecoration(labelText: l10n.keyLabel),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        controller: customCodeCtrl,
                        style: NdTextStyles.mono(fontSize: 12.5, color: dp.textPrimary),
                        decoration: InputDecoration(labelText: l10n.keyBinding),
                      ),
                    ),
                  ],
                ),
              ],
            ),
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
              onPressed: () {
                final nextLabel = customLabelCtrl.text.trim();
                final nextCode = customCodeCtrl.text.trim();
                Navigator.of(dialogCtx).pop(
                  item.copyWith(
                    label: nextLabel.isNotEmpty ? nextLabel : item.label,
                    keyCode: nextCode.isNotEmpty ? nextCode : item.keyCode,
                  ),
                );
              },
            ),
          ],
        );
      },
    );

    customLabelCtrl.dispose();
    customCodeCtrl.dispose();

    if (picked != null && mounted) {
      _updateKey(picked);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final l10n = widget.l10n;
    final selected = _selectedKey;

    final isIos = !kIsWeb && Platform.isIOS;
    return Scaffold(
      backgroundColor: p.windowBg,
      body: SafeArea(
        top: !isIos,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildTopToolbar(context, p, l10n),
            Divider(height: 1, thickness: 1, color: p.divider),
            Expanded(
              child: _buildCanvasArea(context, p, l10n),
            ),
            Divider(height: 1, thickness: 1, color: p.divider),
            _buildBottomInspector(context, p, l10n, selected),
          ],
        ),
      ),
    );
  }

  Widget _buildTopToolbar(BuildContext context, NdPalette p, NdL10n l10n) {
    final macLeadingInset = (!kIsWeb && Platform.isMacOS) ? 76.0 : 0.0;
    final iosTopInset = (!kIsWeb && Platform.isIOS)
        ? math.max(MediaQuery.paddingOf(context).top, 24.0) + 16.0
        : 10.0;
    return Container(
      color: p.sidebarBg,
      padding: EdgeInsets.fromLTRB(12 + macLeadingInset, iosTopInset, 12, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          // Row 1: Back + Title + Primary Save/Done
          Row(
            children: [
              if (widget.onClose != null) ...[
                NdButton(
                  icon: NdIconData.arrowLeft,
                  variant: NdButtonVariant.iconOnly,
                  size: NdButtonSize.small,
                  tooltip: l10n.close,
                  onPressed: widget.onClose,
                ),
                const SizedBox(width: 8),
              ],
              NdIcon(NdIconData.gamepad, size: 16, color: p.accent),
              const SizedBox(width: 7),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      l10n.keyLayoutEditorTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: NdTextStyles.ui(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: p.textPrimary,
                      ),
                    ),
                    if (widget.hostAlias != null && widget.hostAlias!.isNotEmpty)
                      Text(
                        widget.hostAlias!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: NdTextStyles.mono(
                          fontSize: 11,
                          color: p.textSecondary,
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              NdButton(
                label: l10n.keyDoneSave,
                icon: NdIconData.check,
                variant: NdButtonVariant.primary,
                size: NdButtonSize.small,
                onPressed: () => widget.onSave?.call(_layout),
              ),
            ],
          ),
          const SizedBox(height: 8),
          // Row 2: Preset selector + Input mode + Opacity + Add/Reset (horizontally scrollable on narrow screens)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                NdSegmentedBar<String>(
                  compact: true,
                  selected: _activePresetId,
                  onChanged: _switchPreset,
                  items: <NdSegmentItem<String>>[
                    NdSegmentItem<String>(
                      value: VirtualKeyPresets.wasdId,
                      label: l10n.keyPresetWasd,
                    ),
                    NdSegmentItem<String>(
                      value: VirtualKeyPresets.mobaId,
                      label: l10n.keyPresetMoba,
                    ),
                    NdSegmentItem<String>(
                      value: VirtualKeyPresets.officeId,
                      label: l10n.keyPresetOffice,
                    ),
                  ],
                ),
                const SizedBox(width: 10),
                NdSegmentedBar<VirtualInputMode>(
                  compact: true,
                  selected: _layout.inputMode,
                  onChanged: (mode) => setState(() {
                    _layout = _layout.copyWith(inputMode: mode);
                  }),
                  items: <NdSegmentItem<VirtualInputMode>>[
                    NdSegmentItem<VirtualInputMode>(
                      value: VirtualInputMode.touch,
                      label: l10n.keyInputModeTouch,
                    ),
                    NdSegmentItem<VirtualInputMode>(
                      value: VirtualInputMode.trackpad,
                      label: l10n.keyInputModeTrackpad,
                    ),
                  ],
                ),
                const SizedBox(width: 10),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: p.cardBg,
                    borderRadius: NdRadii.controlBorder,
                    border: Border.all(color: p.border),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '${l10n.keyOpacity} ${(_layout.opacity * 100).round()}%',
                        style: NdTextStyles.mono(
                          fontSize: 11,
                          color: p.textSecondary,
                        ),
                      ),
                      SizedBox(
                        width: 96,
                        height: 24,
                        child: SliderTheme(
                          data: SliderTheme.of(context).copyWith(
                            trackHeight: 2.5,
                            thumbShape: const RoundSliderThumbShape(
                              enabledThumbRadius: 6,
                            ),
                            overlayShape: SliderComponentShape.noOverlay,
                            activeTrackColor: p.accent,
                            inactiveTrackColor: p.divider,
                            thumbColor: p.accent,
                          ),
                          child: Slider(
                            value: _layout.opacity,
                            min: 0.2,
                            max: 1.0,
                            onChanged: (v) => setState(() {
                              _layout = _layout.copyWith(opacity: v);
                            }),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                NdButton(
                  label: l10n.keyAddButton,
                  icon: NdIconData.plus,
                  variant: NdButtonVariant.secondary,
                  size: NdButtonSize.small,
                  onPressed: _addKey,
                ),
                const SizedBox(width: 6),
                NdButton(
                  label: l10n.keyResetPreset,
                  icon: NdIconData.refresh,
                  variant: NdButtonVariant.secondary,
                  size: NdButtonSize.small,
                  onPressed: _resetPreset,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCanvasArea(BuildContext context, NdPalette p, NdL10n l10n) {
    final canvasBg = p.isDark
        ? Color.lerp(p.windowBg, Colors.black, 0.38)!
        : p.cardBg;
    final gridColor = p.isDark
        ? Colors.white.withValues(alpha: 0.065)
        : p.divider;

    return Padding(
      padding: const EdgeInsets.all(14),
      child: Center(
        child: AspectRatio(
          aspectRatio: 16 / 9,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final canvasSize = Size(constraints.maxWidth, constraints.maxHeight);
              return GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => setState(() => _selectedKeyId = null),
                child: Container(
                  key: const ValueKey<String>('virtual_key_canvas'),
                  decoration: BoxDecoration(
                    color: canvasBg,
                    borderRadius: NdRadii.cardBorder,
                    border: Border.all(
                      color: p.accent.withValues(alpha: p.isDark ? 0.42 : 0.35),
                      width: 1.2,
                    ),
                    boxShadow: <BoxShadow>[
                      BoxShadow(
                        color: Colors.black.withValues(alpha: p.isDark ? 0.36 : 0.08),
                        blurRadius: 18,
                        offset: const Offset(0, 6),
                      ),
                    ],
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Stack(
                    children: [
                      // Subtle remote screen & grid background
                      Positioned.fill(
                        child: CustomPaint(
                          painter: _CanvasGridPainter(
                            accentColor: p.accent,
                            gridColor: gridColor,
                          ),
                        ),
                      ),
                      // Subtle top-center viewport badge
                      Positioned(
                        top: 8,
                        left: 0,
                        right: 0,
                        child: IgnorePointer(
                          child: Center(
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 9,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: p.cardBg.withValues(
                                  alpha: p.isDark ? 0.86 : 0.92,
                                ),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(color: p.border),
                              ),
                              child: Text(
                                '16:9 · ${_layout.name} · ${_layout.keys.length} keys',
                                style: NdTextStyles.mono(
                                  fontSize: 10.5,
                                  color: p.textSecondary,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      // Draggable virtual keys
                      for (final item in _layout.keys)
                        _buildEditableKeyNode(
                          context,
                          p,
                          item: item,
                          canvasSize: canvasSize,
                          selected: item.id == _selectedKeyId,
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildEditableKeyNode(
    BuildContext context,
    NdPalette p, {
    required VirtualKeyItem item,
    required Size canvasSize,
    required bool selected,
  }) {
    final keySize = _computeKeyPixelSize(item, canvasSize);
    final left = (item.xNorm * canvasSize.width) - (keySize.width / 2);
    final top = (item.yNorm * canvasSize.height) - (keySize.height / 2);

    return Positioned(
      left: left,
      top: top,
      width: keySize.width,
      height: keySize.height,
      child: GestureDetector(
        key: ValueKey<String>('vkey_${item.id}'),
        behavior: HitTestBehavior.opaque,
        onTap: () => setState(() => _selectedKeyId = item.id),
        onPanStart: (_) {
          if (_selectedKeyId != item.id) {
            setState(() => _selectedKeyId = item.id);
          }
        },
        onPanUpdate: (details) =>
            _moveKeyByDelta(item.id, details.delta, canvasSize),
        onPanEnd: (_) => _snapKeyToGrid(item.id),
        child: _VirtualKeyCap(
          item: item,
          opacity: _layout.opacity,
          accentColor: p.accent,
          selected: selected,
          pressed: false,
        ),
      ),
    );
  }

  Widget _buildBottomInspector(
    BuildContext context,
    NdPalette p,
    NdL10n l10n,
    VirtualKeyItem? selected,
  ) {
    if (selected == null) {
      return Container(
        color: p.sidebarBg,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          children: [
            NdIcon(NdIconData.info, size: 14, color: p.textTertiary),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                l10n.keyInspectorHint,
                style: NdTextStyles.ui(fontSize: 12, color: p.textSecondary),
              ),
            ),
          ],
        ),
      );
    }

    return Container(
      color: p.sidebarBg,
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            // Selected Key Badge + Binding Picker button
            NdButton(
              label: '${selected.label} · ${selected.keyCode}',
              icon: NdIconData.edit,
              variant: NdButtonVariant.secondary,
              size: NdButtonSize.small,
              onPressed: () => _openBindingPicker(selected),
            ),
            const SizedBox(width: 10),
            // Scale slider
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              decoration: BoxDecoration(
                color: p.cardBg,
                borderRadius: NdRadii.controlBorder,
                border: Border.all(color: p.border),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '${l10n.keyScale} ${selected.scale.toStringAsFixed(1)}x',
                    style: NdTextStyles.mono(fontSize: 11, color: p.textSecondary),
                  ),
                  SizedBox(
                    width: 96,
                    height: 24,
                    child: SliderTheme(
                      data: SliderTheme.of(context).copyWith(
                        trackHeight: 2.5,
                        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                        overlayShape: SliderComponentShape.noOverlay,
                        activeTrackColor: p.accent,
                        inactiveTrackColor: p.divider,
                        thumbColor: p.accent,
                      ),
                      child: Slider(
                        value: selected.scale,
                        min: 0.6,
                        max: 1.8,
                        onChanged: (v) => _updateKey(selected.copyWith(scale: v)),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            // Shape selector
            NdSegmentedBar<VirtualKeyShape>(
              compact: true,
              selected: selected.shape,
              onChanged: (shape) => _updateKey(selected.copyWith(shape: shape)),
              items: <NdSegmentItem<VirtualKeyShape>>[
                NdSegmentItem<VirtualKeyShape>(
                  value: VirtualKeyShape.circle,
                  label: l10n.keyShapeCircle,
                ),
                NdSegmentItem<VirtualKeyShape>(
                  value: VirtualKeyShape.pill,
                  label: l10n.keyShapePill,
                ),
                NdSegmentItem<VirtualKeyShape>(
                  value: VirtualKeyShape.dpad,
                  label: l10n.keyShapeDpad,
                ),
                NdSegmentItem<VirtualKeyShape>(
                  value: VirtualKeyShape.joystick,
                  label: l10n.keyShapeJoystick,
                ),
              ],
            ),
            const SizedBox(width: 10),
            // Toggle Hold chip
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () =>
                  _updateKey(selected.copyWith(toggleMode: !selected.toggleMode)),
              child: Container(
                height: 28,
                padding: const EdgeInsets.symmetric(horizontal: 9),
                decoration: BoxDecoration(
                  color: selected.toggleMode
                      ? p.accent.withValues(alpha: 0.18)
                      : p.cardBg,
                  borderRadius: NdRadii.controlBorder,
                  border: Border.all(
                    color: selected.toggleMode ? p.accent : p.border,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    NdIcon(
                      NdIconData.lock,
                      size: 12,
                      color: selected.toggleMode ? p.accent : p.textSecondary,
                    ),
                    const SizedBox(width: 5),
                    Text(
                      l10n.keyToggleHold,
                      style: NdTextStyles.ui(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: selected.toggleMode ? p.accent : p.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 10),
            // Delete key button
            NdButton(
              label: l10n.delete,
              icon: NdIconData.trash,
              variant: NdButtonVariant.danger,
              size: NdButtonSize.small,
              onPressed: _deleteSelectedKey,
            ),
          ],
        ),
      ),
    );
  }
}

/// Read-only interactive virtual control overlay ready to sit above any remote
/// stream viewport. Uses raw [Listener] pointer events for low-latency
/// multi-touch keyboard & mouse button input.
class VirtualKeyOverlay extends StatefulWidget {
  const VirtualKeyOverlay({
    super.key,
    required this.layout,
    this.onKeyDown,
    this.onKeyUp,
    this.onMouseClick,
  });

  final VirtualKeyLayout layout;
  final ValueChanged<String>? onKeyDown;
  final ValueChanged<String>? onKeyUp;
  final ValueChanged<String>? onMouseClick;

  @override
  State<VirtualKeyOverlay> createState() => _VirtualKeyOverlayState();
}

class _VirtualKeyOverlayState extends State<VirtualKeyOverlay> {
  final Set<String> _pressedIds = <String>{};
  final Set<String> _toggledIds = <String>{};

  void _handlePointerDown(VirtualKeyItem item) {
    if (item.isMouseButton) {
      setState(() => _pressedIds.add(item.id));
      widget.onMouseClick?.call(item.keyCode);
      return;
    }

    if (item.toggleMode) {
      final wasActive = _toggledIds.contains(item.id);
      setState(() {
        if (wasActive) {
          _toggledIds.remove(item.id);
        } else {
          _toggledIds.add(item.id);
        }
      });
      if (wasActive) {
        widget.onKeyUp?.call(item.keyCode);
      } else {
        widget.onKeyDown?.call(item.keyCode);
      }
      return;
    }

    if (_pressedIds.add(item.id)) {
      setState(() {});
      widget.onKeyDown?.call(item.keyCode);
    }
  }

  void _handlePointerUpOrCancel(VirtualKeyItem item) {
    if (item.isMouseButton) {
      if (_pressedIds.remove(item.id)) {
        setState(() {});
      }
      return;
    }
    if (item.toggleMode) return;
    if (_pressedIds.remove(item.id)) {
      setState(() {});
      widget.onKeyUp?.call(item.keyCode);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = Size(constraints.maxWidth, constraints.maxHeight);
        return Stack(
          children: [
            for (final item in widget.layout.keys)
              _buildOverlayKey(p, item, size),
          ],
        );
      },
    );
  }

  Widget _buildOverlayKey(NdPalette p, VirtualKeyItem item, Size canvasSize) {
    final keySize = _computeKeyPixelSize(item, canvasSize);
    final left = (item.xNorm * canvasSize.width) - (keySize.width / 2);
    final top = (item.yNorm * canvasSize.height) - (keySize.height / 2);
    final active = _pressedIds.contains(item.id) || _toggledIds.contains(item.id);

    return Positioned(
      left: left,
      top: top,
      width: keySize.width,
      height: keySize.height,
      child: Listener(
        key: ValueKey<String>('overlay_vkey_${item.id}'),
        behavior: HitTestBehavior.opaque,
        onPointerDown: (_) => _handlePointerDown(item),
        onPointerUp: (_) => _handlePointerUpOrCancel(item),
        onPointerCancel: (_) => _handlePointerUpOrCancel(item),
        child: _VirtualKeyCap(
          item: item,
          opacity: widget.layout.opacity,
          accentColor: p.accent,
          selected: false,
          pressed: active,
          onDarkStage: true,
        ),
      ),
    );
  }
}

Size _computeKeyPixelSize(VirtualKeyItem item, Size canvasSize) {
  final minSide = math.min(canvasSize.width, canvasSize.height);
  final base = (minSide * 0.14).clamp(32.0, 56.0) * item.scale;
  return switch (item.shape) {
    VirtualKeyShape.circle => Size(base, base),
    VirtualKeyShape.dpad => Size(base * 0.96, base * 0.96),
    VirtualKeyShape.pill => Size(
        math.max(base * 1.48, 44.0 * item.scale),
        math.max(base * 0.72, 26.0 * item.scale),
      ),
    VirtualKeyShape.joystick => Size(base * 1.35, base * 1.35),
  };
}

class _VirtualKeyCap extends StatelessWidget {
  const _VirtualKeyCap({
    required this.item,
    required this.opacity,
    required this.accentColor,
    required this.selected,
    required this.pressed,
    this.onDarkStage = false,
  });

  final VirtualKeyItem item;
  final double opacity;
  final Color accentColor;
  final bool selected;
  final bool pressed;
  final bool onDarkStage;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final useDarkSurface = onDarkStage || p.isDark;
    final darkBase = p.isDark ? p.cardBg : NdPalette.dark.cardBg;
    final darkHover = p.isDark ? p.cardHover : NdPalette.dark.cardHover;
    final darkCloud = p.isDark ? p.cloud : NdPalette.dark.cloud;

    final BorderRadius radius = switch (item.shape) {
      VirtualKeyShape.circle || VirtualKeyShape.joystick => BorderRadius.circular(999),
      VirtualKeyShape.pill => BorderRadius.circular(999),
      VirtualKeyShape.dpad => BorderRadius.circular(10),
    };

    final Color baseFill = pressed
        ? accentColor.withValues(alpha: useDarkSurface ? 0.78 : 0.85)
        : (item.isMouseButton
            ? (useDarkSurface
                ? Color.alphaBlend(
                    darkCloud.withValues(alpha: 0.24),
                    darkBase,
                  ).withValues(alpha: 0.90)
                : Color.alphaBlend(
                    p.cloud.withValues(alpha: 0.14),
                    p.cardBg,
                  ).withValues(alpha: 0.94))
            : (useDarkSurface
                ? darkHover.withValues(alpha: 0.88)
                : p.sidebarBg.withValues(alpha: 0.94)));

    final Color borderColor = selected
        ? p.accentHover
        : (pressed
            ? (useDarkSurface ? Colors.white : p.accentHover)
            : (item.toggleMode
                ? accentColor.withValues(alpha: 0.85)
                : (item.isMouseButton
                    ? (useDarkSurface ? darkCloud : p.cloud).withValues(
                        alpha: useDarkSurface ? 0.55 : 0.45,
                      )
                    : (useDarkSurface
                        ? Colors.white.withValues(alpha: 0.30)
                        : p.border))));

    final Color labelColor = pressed || useDarkSurface
        ? Colors.white
        : (item.isMouseButton ? p.cloudText : p.textPrimary);

    return Opacity(
      opacity: opacity.clamp(0.2, 1.0),
      child: Container(
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: baseFill,
          borderRadius: radius,
          border: Border.all(
            color: borderColor,
            width: selected ? 2.2 : 1.3,
          ),
          boxShadow: selected || pressed
              ? <BoxShadow>[
                  BoxShadow(
                    color: accentColor.withValues(alpha: useDarkSurface ? 0.45 : 0.30),
                    blurRadius: 10,
                    spreadRadius: 1,
                  ),
                ]
              : (!useDarkSurface
                  ? <BoxShadow>[
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.08),
                        blurRadius: 4,
                        offset: const Offset(0, 1.5),
                      ),
                    ]
                  : null),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: item.shape == VirtualKeyShape.joystick
            ? Container(
                width: 22 * item.scale,
                height: 22 * item.scale,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: accentColor.withValues(alpha: useDarkSurface ? 0.38 : 0.18),
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: useDarkSurface
                        ? Colors.white.withValues(alpha: 0.55)
                        : accentColor.withValues(alpha: 0.55),
                  ),
                ),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    item.label,
                    maxLines: 1,
                    style: NdTextStyles.mono(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: useDarkSurface ? Colors.white : accentColor,
                    ),
                  ),
                ),
              )
            : FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  item.label,
                  maxLines: 1,
                  style: NdTextStyles.mono(
                    fontSize: 12 * item.scale.clamp(0.85, 1.25),
                    fontWeight: FontWeight.w700,
                    color: labelColor,
                  ),
                ),
              ),
      ),
    );
  }
}

class _CanvasGridPainter extends CustomPainter {
  const _CanvasGridPainter({
    required this.accentColor,
    required this.gridColor,
  });

  final Color accentColor;
  final Color gridColor;

  @override
  void paint(Canvas canvas, Size size) {
    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 1;

    const cols = 16;
    const rows = 9;
    for (var i = 1; i < cols; i++) {
      final x = size.width * (i / cols);
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), gridPaint);
    }
    for (var j = 1; j < rows; j++) {
      final y = size.height * (j / rows);
      canvas.drawLine(Offset(0, y), Offset(size.width, y), gridPaint);
    }

    // Subtle center crosshair
    final centerPaint = Paint()
      ..color = accentColor.withValues(alpha: 0.28)
      ..strokeWidth = 1;
    final cx = size.width / 2;
    final cy = size.height / 2;
    canvas.drawLine(Offset(cx - 10, cy), Offset(cx + 10, cy), centerPaint);
    canvas.drawLine(Offset(cx, cy - 10), Offset(cx, cy + 10), centerPaint);
  }

  @override
  bool shouldRepaint(covariant _CanvasGridPainter oldDelegate) {
    return oldDelegate.accentColor != accentColor ||
        oldDelegate.gridColor != gridColor;
  }
}
