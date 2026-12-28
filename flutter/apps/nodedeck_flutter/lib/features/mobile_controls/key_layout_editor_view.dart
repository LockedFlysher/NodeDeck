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
  String? hostId,
}) {
  return Navigator.of(context).push<VirtualKeyLayout>(
    MaterialPageRoute<VirtualKeyLayout>(
      fullscreenDialog: true,
      builder: (routeCtx) => KeyLayoutEditorView(
        initialLayout: initialLayout,
        l10n: l10n,
        hostAlias: hostAlias,
        hostId: hostId,
        onSave: (saved) => Navigator.of(routeCtx).pop(saved),
        onClose: () => Navigator.of(routeCtx).pop(),
      ),
    ),
  );
}

/// Owns and disposes its own [TextEditingController]s inside [State.dispose]
/// so dialog exit animations never reference disposed controllers.
class _ProfileNameDialog extends StatefulWidget {
  const _ProfileNameDialog({
    required this.title,
    required this.icon,
    required this.nameLabel,
    required this.tagLabel,
    required this.cancelLabel,
    required this.confirmLabel,
    required this.nameFieldKey,
    required this.tagFieldKey,
    required this.confirmKey,
    this.subtitle,
    this.initialName = '',
    this.initialTag = '',
    this.nameHint,
    this.tagHint,
  });

  final String title;
  final String? subtitle;
  final NdIconData icon;
  final String initialName;
  final String initialTag;
  final String nameLabel;
  final String? nameHint;
  final String tagLabel;
  final String? tagHint;
  final String cancelLabel;
  final String confirmLabel;
  final Key nameFieldKey;
  final Key tagFieldKey;
  final Key confirmKey;

  @override
  State<_ProfileNameDialog> createState() => _ProfileNameDialogState();
}

class _ProfileNameDialogState extends State<_ProfileNameDialog> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _tagCtrl;

  @override
  void initState() {
    super.initState();
    _nameCtrl = TextEditingController(text: widget.initialName);
    _tagCtrl = TextEditingController(text: widget.initialTag);
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _tagCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dp = context.nd;
    return NdDialog(
      title: widget.title,
      subtitle: widget.subtitle,
      icon: widget.icon,
      maxWidth: 420,
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            key: widget.nameFieldKey,
            controller: _nameCtrl,
            autofocus: true,
            style: NdTextStyles.ui(fontSize: 13, color: dp.textPrimary),
            decoration: InputDecoration(
              labelText: widget.nameLabel,
              hintText: widget.nameHint,
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            key: widget.tagFieldKey,
            controller: _tagCtrl,
            style: NdTextStyles.ui(fontSize: 13, color: dp.textPrimary),
            decoration: InputDecoration(
              labelText: widget.tagLabel,
              hintText: widget.tagHint,
            ),
          ),
        ],
      ),
      actions: [
        NdButton(
          label: widget.cancelLabel,
          variant: NdButtonVariant.secondary,
          onPressed: () => Navigator.of(context).pop(),
        ),
        NdButton(
          key: widget.confirmKey,
          label: widget.confirmLabel,
          icon: NdIconData.check,
          variant: NdButtonVariant.primary,
          onPressed: () {
            final name = _nameCtrl.text.trim();
            if (name.isEmpty) return;
            Navigator.of(context).pop((name, _tagCtrl.text.trim()));
          },
        ),
      ],
    );
  }
}

/// Interactive full-canvas Virtual Touch / Mouse & WASD Game Key Layout Editor.
///
/// Features a live 16:9 remote canvas preview with subtle grid snapping,
/// drag-to-reposition keys clamped to `[0.04, 0.96]`, multi-game persistent
/// profile CRUD, preset switcher (`WASD` / `MOBA` / `Office`), opacity slider,
/// Touch vs Trackpad toggle, and a bottom inspector strip for scale, binding,
/// shape, toggle hold, and delete.
class KeyLayoutEditorView extends StatefulWidget {
  const KeyLayoutEditorView({
    super.key,
    required this.initialLayout,
    required this.l10n,
    this.hostAlias,
    this.hostId,
    this.onSave,
    this.onClose,
  });

  final VirtualKeyLayout initialLayout;
  final NdL10n l10n;
  final String? hostAlias;
  final String? hostId;
  final ValueChanged<VirtualKeyLayout>? onSave;
  final VoidCallback? onClose;

  @override
  State<KeyLayoutEditorView> createState() => _KeyLayoutEditorViewState();
}

class _KeyLayoutEditorViewState extends State<KeyLayoutEditorView> {
  late VirtualKeyLayout _layout;
  late String _activePresetId;
  late List<VirtualKeyLayout> _profiles;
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
    _reloadProfiles();
    if (_layout.keys.isNotEmpty) {
      _selectedKeyId = _layout.keys.first.id;
    }
  }

  void _reloadProfiles() {
    final list = List<VirtualKeyLayout>.of(VirtualKeyLayoutRegistry.allProfiles());
    if (!list.any((p) => p.id == _layout.id)) {
      list.add(_layout);
    }
    _profiles = list;
  }

  bool get _isBuiltInCurrent =>
      VirtualKeyLayoutRegistry.isBuiltInId(_layout.id) || _layout.isBuiltIn;

  void _selectProfile(String profileId) {
    final target = VirtualKeyLayoutRegistry.profileById(profileId) ??
        _profiles.firstWhere(
          (p) => p.id == profileId,
          orElse: () => VirtualKeyPresets.wasd(),
        );
    setState(() {
      _layout = target;
      _activePresetId = _inferPresetId(target.id);
      _selectedKeyId = _layout.keys.isNotEmpty ? _layout.keys.first.id : null;
      _reloadProfiles();
    });
  }

  Future<void> _promptNewProfile() async {
    final l10n = widget.l10n;
    final confirmed = await showDialog<(String, String)>(
      context: context,
      builder: (_) => _ProfileNameDialog(
        title: l10n.t('新建游戏配置', 'New Game Profile'),
        subtitle: l10n.t('为特定游戏保存独立按键布局', 'Save a dedicated layout for a game'),
        icon: NdIconData.gamepad,
        nameLabel: l10n.t('配置名称', 'Profile Name'),
        nameHint: l10n.t('例如：黑神话 / 僵尸毁灭工程', 'e.g. Black Myth / Zomboid'),
        tagLabel: l10n.t('游戏标签（可选）', 'Game Tag (Optional)'),
        tagHint: l10n.t('例如：FPS / RPG / Survival', 'e.g. FPS / RPG / Survival'),
        cancelLabel: l10n.cancel,
        confirmLabel: l10n.confirm,
        nameFieldKey: const ValueKey<String>('key_editor_profile_name_input'),
        tagFieldKey: const ValueKey<String>('key_editor_profile_tag_input'),
        confirmKey: const ValueKey<String>('key_editor_profile_dialog_confirm'),
      ),
    );
    if (confirmed == null || !mounted) return;
    final created = VirtualKeyLayoutRegistry.createProfile(
      name: confirmed.$1,
      gameTag: confirmed.$2,
      baseLayout: _layout,
      hostId: widget.hostId,
    );
    setState(() {
      _layout = created;
      _reloadProfiles();
      _selectedKeyId = _layout.keys.isNotEmpty ? _layout.keys.first.id : null;
    });
  }

  void _duplicateCurrentProfile() {
    final l10n = widget.l10n;
    final suffix = l10n.t('副本', 'Copy');
    final created = VirtualKeyLayoutRegistry.duplicateProfile(
      _layout.id,
      newName: '${_layout.name} ($suffix)',
      hostId: widget.hostId,
    );
    setState(() {
      _layout = created;
      _reloadProfiles();
      _selectedKeyId = _layout.keys.isNotEmpty ? _layout.keys.first.id : null;
    });
  }

  Future<void> _promptRenameProfile() async {
    if (_isBuiltInCurrent) {
      _duplicateCurrentProfile();
      return;
    }
    final l10n = widget.l10n;
    final confirmed = await showDialog<(String, String)>(
      context: context,
      builder: (_) => _ProfileNameDialog(
        title: l10n.t('重命名游戏配置', 'Rename Game Profile'),
        icon: NdIconData.edit,
        initialName: _layout.name,
        initialTag: _layout.gameTag,
        nameLabel: l10n.t('配置名称', 'Profile Name'),
        tagLabel: l10n.t('游戏标签（可选）', 'Game Tag (Optional)'),
        cancelLabel: l10n.cancel,
        confirmLabel: l10n.confirm,
        nameFieldKey: const ValueKey<String>('key_editor_rename_name_input'),
        tagFieldKey: const ValueKey<String>('key_editor_rename_tag_input'),
        confirmKey: const ValueKey<String>('key_editor_rename_confirm'),
      ),
    );
    if (confirmed == null || !mounted) return;
    final renamed = VirtualKeyLayoutRegistry.renameProfile(
      _layout.id,
      confirmed.$1,
      gameTag: confirmed.$2,
    );
    if (renamed != null) {
      setState(() {
        _layout = renamed;
        _reloadProfiles();
      });
    }
  }

  void _deleteCurrentProfile() {
    if (_isBuiltInCurrent) return;
    final deleted = VirtualKeyLayoutRegistry.deleteProfile(_layout.id);
    if (!deleted) return;
    final fallback = widget.hostId != null
        ? VirtualKeyLayoutRegistry.layoutForHost(widget.hostId!)
        : VirtualKeyPresets.wasd();
    setState(() {
      _layout = fallback;
      _activePresetId = _inferPresetId(fallback.id);
      _reloadProfiles();
      _selectedKeyId = _layout.keys.isNotEmpty ? _layout.keys.first.id : null;
    });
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
    // Cycle valid Win32 VK-backed keys starting with F1..F12 (0x70..0x7B),
    // then extra action keys (never unmapped KeyF13+).
    const selectable = <VirtualKeyBindingOption>[
      VirtualKeyBindingOption(label: 'F1', keyCode: 'KeyF1'),
      VirtualKeyBindingOption(label: 'F2', keyCode: 'KeyF2'),
      VirtualKeyBindingOption(label: 'F3', keyCode: 'KeyF3'),
      VirtualKeyBindingOption(label: 'F4', keyCode: 'KeyF4'),
      VirtualKeyBindingOption(label: 'F5', keyCode: 'KeyF5'),
      VirtualKeyBindingOption(label: 'F6', keyCode: 'KeyF6'),
      VirtualKeyBindingOption(label: 'F7', keyCode: 'KeyF7'),
      VirtualKeyBindingOption(label: 'F8', keyCode: 'KeyF8'),
      VirtualKeyBindingOption(label: 'F9', keyCode: 'KeyF9'),
      VirtualKeyBindingOption(label: 'F10', keyCode: 'KeyF10'),
      VirtualKeyBindingOption(label: 'F11', keyCode: 'KeyF11'),
      VirtualKeyBindingOption(label: 'F12', keyCode: 'KeyF12'),
      VirtualKeyBindingOption(label: 'G', keyCode: 'KeyG'),
      VirtualKeyBindingOption(label: 'C', keyCode: 'KeyC'),
      VirtualKeyBindingOption(label: 'V', keyCode: 'KeyV'),
      VirtualKeyBindingOption(label: 'X', keyCode: 'KeyX'),
      VirtualKeyBindingOption(label: 'Z', keyCode: 'KeyZ'),
      VirtualKeyBindingOption(label: 'M', keyCode: 'KeyM'),
      VirtualKeyBindingOption(label: 'I', keyCode: 'KeyI'),
      VirtualKeyBindingOption(label: '1', keyCode: 'Digit1'),
      VirtualKeyBindingOption(label: '2', keyCode: 'Digit2'),
      VirtualKeyBindingOption(label: '3', keyCode: 'Digit3'),
      VirtualKeyBindingOption(label: '4', keyCode: 'Digit4'),
      VirtualKeyBindingOption(label: '5', keyCode: 'Digit5'),
      VirtualKeyBindingOption(label: '6', keyCode: 'Digit6'),
    ];
    final chosen = selectable[(idx - 1) % selectable.length];
    final newItem = VirtualKeyItem(
      id: 'custom_${DateTime.now().microsecondsSinceEpoch}_$idx',
      label: chosen.label,
      keyCode: chosen.keyCode,
      xNorm: (0.50 + offset).clamp(_minNorm, _maxNorm),
      yNorm: (0.50 + offset).clamp(_minNorm, _maxNorm),
      scale: 1.0,
      shape: chosen.defaultShape,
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
                final resolvedCode = nextCode.isNotEmpty ? nextCode : item.keyCode;
                Navigator.of(dialogCtx).pop(
                  item.copyWith(
                    label: nextLabel.isNotEmpty ? nextLabel : item.label,
                    keyCode: resolvedCode,
                    isMouseButton: resolvedCode.startsWith('Mouse'),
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
                onPressed: () {
                  if (widget.hostId != null && widget.hostId!.isNotEmpty) {
                    VirtualKeyLayoutRegistry.saveProfile(_layout, hostId: widget.hostId);
                  } else if (!_isBuiltInCurrent) {
                    VirtualKeyLayoutRegistry.saveProfile(_layout);
                  }
                  widget.onSave?.call(_layout);
                },
              ),
            ],
          ),
          const SizedBox(height: 8),
          // Row 2: Multi-game profile CRUD bar
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                Container(
                  height: 30,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  decoration: BoxDecoration(
                    color: p.cardBg,
                    borderRadius: NdRadii.controlBorder,
                    border: Border.all(color: p.border),
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      key: const ValueKey<String>('key_editor_profile_dropdown'),
                      value: _profiles.any((e) => e.id == _layout.id)
                          ? _layout.id
                          : _profiles.first.id,
                      dropdownColor: p.modalBg,
                      isDense: true,
                      style: NdTextStyles.ui(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: p.textPrimary,
                      ),
                      items: [
                        for (final prof in _profiles)
                          DropdownMenuItem<String>(
                            value: prof.id,
                            child: Text(
                              prof.gameTag.isNotEmpty
                                  ? '${prof.name} · ${prof.gameTag}'
                                  : prof.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                      onChanged: (id) {
                        if (id != null) _selectProfile(id);
                      },
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                NdButton(
                  key: const ValueKey<String>('key_editor_new_profile_btn'),
                  label: l10n.t('新建游戏', 'New Game'),
                  icon: NdIconData.plus,
                  variant: NdButtonVariant.secondary,
                  size: NdButtonSize.small,
                  onPressed: _promptNewProfile,
                ),
                const SizedBox(width: 6),
                NdButton(
                  key: const ValueKey<String>('key_editor_duplicate_profile_btn'),
                  label: l10n.t('复制', 'Duplicate'),
                  icon: NdIconData.copy,
                  variant: NdButtonVariant.secondary,
                  size: NdButtonSize.small,
                  onPressed: _duplicateCurrentProfile,
                ),
                const SizedBox(width: 6),
                NdButton(
                  key: const ValueKey<String>('key_editor_rename_profile_btn'),
                  label: l10n.t('重命名', 'Rename'),
                  icon: NdIconData.edit,
                  variant: NdButtonVariant.secondary,
                  size: NdButtonSize.small,
                  onPressed: _promptRenameProfile,
                ),
                const SizedBox(width: 6),
                NdButton(
                  key: const ValueKey<String>('key_editor_delete_profile_btn'),
                  label: l10n.t('删除配置', 'Delete Profile'),
                  icon: NdIconData.trash,
                  variant: NdButtonVariant.danger,
                  size: NdButtonSize.small,
                  onPressed: _isBuiltInCurrent ? null : _deleteCurrentProfile,
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          // Row 3: Preset selector + Input mode + Opacity + Add/Reset (horizontally scrollable on narrow screens)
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
/// multi-touch keyboard, 8-way WASD joystick, and mouse button hold/click input.
class VirtualKeyOverlay extends StatefulWidget {
  const VirtualKeyOverlay({
    super.key,
    required this.layout,
    this.onKeyDown,
    this.onKeyUp,
    this.onMouseClick,
    this.onMouseButton,
  });

  final VirtualKeyLayout layout;
  final ValueChanged<String>? onKeyDown;
  final ValueChanged<String>? onKeyUp;
  final ValueChanged<String>? onMouseClick;
  final void Function(String keyCode, bool down)? onMouseButton;

  @override
  State<VirtualKeyOverlay> createState() => _VirtualKeyOverlayState();
}

class _VirtualKeyOverlayState extends State<VirtualKeyOverlay> {
  final Set<String> _pressedIds = <String>{};
  final Set<String> _toggledIds = <String>{};
  final Set<String> _pressedMouseIds = <String>{};
  final Map<String, Offset> _joystickOffsets = <String, Offset>{};
  final Map<String, Set<String>> _joystickActiveDirs = <String, Set<String>>{};

  static const double _joystickDeadzone = 0.18;

  VirtualKeyItem? _itemById(String id) {
    for (final k in widget.layout.keys) {
      if (k.id == id) return k;
    }
    return null;
  }

  void _releaseAllActiveInputs() {
    for (final id in List<String>.of(_pressedIds)) {
      final item = _itemById(id);
      if (item != null && !item.isMouseButton && item.shape != VirtualKeyShape.joystick) {
        widget.onKeyUp?.call(item.keyCode);
      }
    }
    _pressedIds.clear();

    for (final id in List<String>.of(_toggledIds)) {
      final item = _itemById(id);
      if (item != null) {
        if (item.isMouseButton && widget.onMouseButton != null) {
          widget.onMouseButton!(item.keyCode, false);
        } else if (!item.isMouseButton) {
          widget.onKeyUp?.call(item.keyCode);
        }
      }
    }
    _toggledIds.clear();

    for (final id in List<String>.of(_pressedMouseIds)) {
      final item = _itemById(id);
      if (item != null && widget.onMouseButton != null) {
        widget.onMouseButton!(item.keyCode, false);
      }
    }
    _pressedMouseIds.clear();

    for (final entry in _joystickActiveDirs.entries) {
      for (final code in entry.value) {
        widget.onKeyUp?.call(code);
      }
    }
    _joystickActiveDirs.clear();
    _joystickOffsets.clear();
  }

  @override
  void dispose() {
    _releaseAllActiveInputs();
    super.dispose();
  }

  void _handlePointerDown(VirtualKeyItem item) {
    if (!mounted) return;
    if (item.isMouseButton) {
      if (widget.onMouseButton != null) {
        if (item.toggleMode) {
          final wasActive = _toggledIds.contains(item.id);
          setState(() {
            if (wasActive) {
              _toggledIds.remove(item.id);
            } else {
              _toggledIds.add(item.id);
            }
          });
          widget.onMouseButton!(item.keyCode, !wasActive);
        } else if (_pressedMouseIds.add(item.id)) {
          setState(() => _pressedIds.add(item.id));
          widget.onMouseButton!(item.keyCode, true);
        }
      } else {
        setState(() => _pressedIds.add(item.id));
        widget.onMouseClick?.call(item.keyCode);
      }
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
    if (!mounted) return;
    if (item.isMouseButton) {
      if (item.toggleMode && widget.onMouseButton != null) return;
      final removedMouse = _pressedMouseIds.remove(item.id);
      final removedVisual = _pressedIds.remove(item.id);
      if (removedVisual) {
        setState(() {});
      }
      if (removedMouse && widget.onMouseButton != null) {
        widget.onMouseButton!(item.keyCode, false);
      }
      return;
    }
    if (item.toggleMode) return;
    if (_pressedIds.remove(item.id)) {
      setState(() {});
      widget.onKeyUp?.call(item.keyCode);
    }
  }

  void _updateJoystick(VirtualKeyItem item, Offset localPos, Size keySize) {
    if (!mounted) return;
    final radius = math.max(12.0, math.min(keySize.width, keySize.height) / 2.0);
    final center = Offset(keySize.width / 2.0, keySize.height / 2.0);
    final raw = localPos - center;
    final dist = raw.distance;
    final clamped = dist > radius ? raw * (radius / dist) : raw;
    final nx = clamped.dx / radius;
    final ny = clamped.dy / radius;

    final nextDirs = <String>{};
    if (ny < -_joystickDeadzone) nextDirs.add('KeyW');
    if (ny > _joystickDeadzone) nextDirs.add('KeyS');
    if (nx < -_joystickDeadzone) nextDirs.add('KeyA');
    if (nx > _joystickDeadzone) nextDirs.add('KeyD');

    final prevDirs = _joystickActiveDirs[item.id] ?? const <String>{};
    for (final code in prevDirs) {
      if (!nextDirs.contains(code)) {
        widget.onKeyUp?.call(code);
      }
    }
    for (final code in nextDirs) {
      if (!prevDirs.contains(code)) {
        widget.onKeyDown?.call(code);
      }
    }

    setState(() {
      _joystickOffsets[item.id] = clamped;
      _joystickActiveDirs[item.id] = nextDirs;
      _pressedIds.add(item.id);
    });
  }

  void _releaseJoystick(VirtualKeyItem item) {
    final prevDirs = _joystickActiveDirs.remove(item.id) ?? const <String>{};
    for (final code in prevDirs) {
      widget.onKeyUp?.call(code);
    }
    if (!mounted) {
      _joystickOffsets.remove(item.id);
      _pressedIds.remove(item.id);
      return;
    }
    setState(() {
      _joystickOffsets.remove(item.id);
      _pressedIds.remove(item.id);
    });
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

    if (item.shape == VirtualKeyShape.joystick) {
      final offset = _joystickOffsets[item.id] ?? Offset.zero;
      final thumbSize = math.min(keySize.width, keySize.height) * 0.42;
      final maxTravel = math.min(keySize.width, keySize.height) * 0.30;
      final radius = math.max(12.0, math.min(keySize.width, keySize.height) / 2.0);
      final visualOffset = offset * (maxTravel / radius);
      return Positioned(
        left: left,
        top: top,
        width: keySize.width,
        height: keySize.height,
        child: Listener(
          key: ValueKey<String>('overlay_vkey_${item.id}'),
          behavior: HitTestBehavior.opaque,
          onPointerDown: (e) => _updateJoystick(item, e.localPosition, keySize),
          onPointerMove: (e) => _updateJoystick(item, e.localPosition, keySize),
          onPointerUp: (_) => _releaseJoystick(item),
          onPointerCancel: (_) => _releaseJoystick(item),
          child: Opacity(
            opacity: widget.layout.opacity.clamp(0.2, 1.0),
            child: Container(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: NdPalette.dark.cardHover.withValues(alpha: 0.72),
                border: Border.all(
                  color: active ? p.accent : Colors.white.withValues(alpha: 0.32),
                  width: active ? 2.0 : 1.3,
                ),
              ),
              child: Center(
                child: Transform.translate(
                  offset: visualOffset,
                  child: Container(
                    width: thumbSize,
                    height: thumbSize,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: active ? p.accent.withValues(alpha: 0.92) : Colors.white.withValues(alpha: 0.24),
                      border: Border.all(color: Colors.white.withValues(alpha: 0.65), width: 1.2),
                    ),
                    child: Text(
                      item.label,
                      style: NdTextStyles.mono(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w700,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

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
