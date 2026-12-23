import 'dart:convert';

import 'package:flutter/foundation.dart';

/// Geometric shape rendered for a virtual touch/game control key.
enum VirtualKeyShape {
  circle('circle'),
  pill('pill'),
  dpad('dpad'),
  joystick('joystick');

  const VirtualKeyShape(this.wireName);
  final String wireName;

  static VirtualKeyShape fromWire(String? raw) {
    final norm = (raw ?? '').trim().toLowerCase();
    for (final v in VirtualKeyShape.values) {
      if (v.wireName == norm) return v;
    }
    return VirtualKeyShape.circle;
  }
}

/// Touch pointer behavior over the remote desktop stream surface.
enum VirtualInputMode {
  touch('touch'),
  trackpad('trackpad');

  const VirtualInputMode(this.wireName);
  final String wireName;

  static VirtualInputMode fromWire(String? raw) {
    final norm = (raw ?? '').trim().toLowerCase();
    if (norm == 'trackpad') return VirtualInputMode.trackpad;
    return VirtualInputMode.touch;
  }
}

/// Predefined key binding option shown in the layout editor picker.
@immutable
class VirtualKeyBindingOption {
  const VirtualKeyBindingOption({
    required this.label,
    required this.keyCode,
    this.isMouseButton = false,
    this.defaultShape = VirtualKeyShape.circle,
  });

  final String label;
  final String keyCode;
  final bool isMouseButton;
  final VirtualKeyShape defaultShape;
}

const List<VirtualKeyBindingOption> kVirtualKeyBindings = <VirtualKeyBindingOption>[
  VirtualKeyBindingOption(label: 'W', keyCode: 'KeyW'),
  VirtualKeyBindingOption(label: 'A', keyCode: 'KeyA'),
  VirtualKeyBindingOption(label: 'S', keyCode: 'KeyS'),
  VirtualKeyBindingOption(label: 'D', keyCode: 'KeyD'),
  VirtualKeyBindingOption(label: 'Q', keyCode: 'KeyQ'),
  VirtualKeyBindingOption(label: 'E', keyCode: 'KeyE'),
  VirtualKeyBindingOption(label: 'R', keyCode: 'KeyR'),
  VirtualKeyBindingOption(label: 'F', keyCode: 'KeyF'),
  VirtualKeyBindingOption(label: 'B', keyCode: 'KeyB'),
  VirtualKeyBindingOption(label: 'Shift', keyCode: 'ShiftLeft', defaultShape: VirtualKeyShape.pill),
  VirtualKeyBindingOption(label: 'Space', keyCode: 'Space', defaultShape: VirtualKeyShape.pill),
  VirtualKeyBindingOption(label: 'Ctrl', keyCode: 'ControlLeft', defaultShape: VirtualKeyShape.pill),
  VirtualKeyBindingOption(label: 'Alt', keyCode: 'AltLeft', defaultShape: VirtualKeyShape.pill),
  VirtualKeyBindingOption(label: 'Esc', keyCode: 'Escape', defaultShape: VirtualKeyShape.pill),
  VirtualKeyBindingOption(label: 'Tab', keyCode: 'Tab', defaultShape: VirtualKeyShape.pill),
  VirtualKeyBindingOption(label: 'Enter', keyCode: 'Enter', defaultShape: VirtualKeyShape.pill),
  VirtualKeyBindingOption(label: 'Win/Cmd', keyCode: 'MetaLeft', defaultShape: VirtualKeyShape.pill),
  VirtualKeyBindingOption(label: 'Ctrl+C', keyCode: 'Ctrl+KeyC', defaultShape: VirtualKeyShape.pill),
  VirtualKeyBindingOption(label: 'Ctrl+V', keyCode: 'Ctrl+KeyV', defaultShape: VirtualKeyShape.pill),
  VirtualKeyBindingOption(label: 'Ctrl+Z', keyCode: 'Ctrl+KeyZ', defaultShape: VirtualKeyShape.pill),
  VirtualKeyBindingOption(label: 'LMB', keyCode: 'MouseLeft', isMouseButton: true),
  VirtualKeyBindingOption(label: 'RMB', keyCode: 'MouseRight', isMouseButton: true),
  VirtualKeyBindingOption(label: 'Scroll', keyCode: 'MouseWheel', isMouseButton: true, defaultShape: VirtualKeyShape.pill),
];

/// Single draggable virtual key or mouse control placed in normalized canvas
/// coordinates (`xNorm`, `yNorm` in `[0.0, 1.0]`).
@immutable
class VirtualKeyItem {
  const VirtualKeyItem({
    required this.id,
    required this.label,
    required this.keyCode,
    required this.xNorm,
    required this.yNorm,
    this.scale = 1.0,
    this.shape = VirtualKeyShape.circle,
    this.isMouseButton = false,
    this.toggleMode = false,
  });

  final String id;
  final String label;
  final String keyCode;
  final double xNorm;
  final double yNorm;
  final double scale;
  final VirtualKeyShape shape;
  final bool isMouseButton;
  final bool toggleMode;

  VirtualKeyItem copyWith({
    String? id,
    String? label,
    String? keyCode,
    double? xNorm,
    double? yNorm,
    double? scale,
    VirtualKeyShape? shape,
    bool? isMouseButton,
    bool? toggleMode,
  }) {
    return VirtualKeyItem(
      id: id ?? this.id,
      label: label ?? this.label,
      keyCode: keyCode ?? this.keyCode,
      xNorm: (xNorm ?? this.xNorm).clamp(0.0, 1.0),
      yNorm: (yNorm ?? this.yNorm).clamp(0.0, 1.0),
      scale: (scale ?? this.scale).clamp(0.6, 1.8),
      shape: shape ?? this.shape,
      isMouseButton: isMouseButton ?? this.isMouseButton,
      toggleMode: toggleMode ?? this.toggleMode,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'label': label,
        'keyCode': keyCode,
        'xNorm': xNorm,
        'yNorm': yNorm,
        'scale': scale,
        'shape': shape.wireName,
        'isMouseButton': isMouseButton,
        'toggleMode': toggleMode,
      };

  factory VirtualKeyItem.fromJson(Map<String, dynamic> json) {
    double asDouble(Object? raw, double fallback) {
      if (raw is num) return raw.toDouble();
      if (raw is String) return double.tryParse(raw) ?? fallback;
      return fallback;
    }

    return VirtualKeyItem(
      id: (json['id'] ?? '').toString(),
      label: (json['label'] ?? '').toString(),
      keyCode: (json['keyCode'] ?? json['key_code'] ?? '').toString(),
      xNorm: asDouble(json['xNorm'] ?? json['x_norm'], 0.5).clamp(0.0, 1.0),
      yNorm: asDouble(json['yNorm'] ?? json['y_norm'], 0.5).clamp(0.0, 1.0),
      scale: asDouble(json['scale'], 1.0).clamp(0.6, 1.8),
      shape: VirtualKeyShape.fromWire(json['shape']?.toString()),
      isMouseButton: json['isMouseButton'] == true || json['is_mouse_button'] == true,
      toggleMode: json['toggleMode'] == true || json['toggle_mode'] == true,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is VirtualKeyItem &&
        other.id == id &&
        other.label == label &&
        other.keyCode == keyCode &&
        (other.xNorm - xNorm).abs() < 1e-6 &&
        (other.yNorm - yNorm).abs() < 1e-6 &&
        (other.scale - scale).abs() < 1e-6 &&
        other.shape == shape &&
        other.isMouseButton == isMouseButton &&
        other.toggleMode == toggleMode;
  }

  @override
  int get hashCode => Object.hash(
        id,
        label,
        keyCode,
        xNorm.toStringAsFixed(4),
        yNorm.toStringAsFixed(4),
        scale.toStringAsFixed(3),
        shape,
        isMouseButton,
        toggleMode,
      );
}

/// Complete customizable virtual control layout serialized to/from JSON.
@immutable
class VirtualKeyLayout {
  const VirtualKeyLayout({
    required this.id,
    required this.name,
    this.opacity = 0.72,
    this.inputMode = VirtualInputMode.touch,
    required this.keys,
  });

  final String id;
  final String name;
  final double opacity;
  final VirtualInputMode inputMode;
  final List<VirtualKeyItem> keys;

  VirtualKeyLayout copyWith({
    String? id,
    String? name,
    double? opacity,
    VirtualInputMode? inputMode,
    List<VirtualKeyItem>? keys,
  }) {
    return VirtualKeyLayout(
      id: id ?? this.id,
      name: name ?? this.name,
      opacity: (opacity ?? this.opacity).clamp(0.2, 1.0),
      inputMode: inputMode ?? this.inputMode,
      keys: keys ?? this.keys,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'name': name,
        'opacity': opacity,
        'inputMode': inputMode.wireName,
        'keys': keys.map((k) => k.toJson()).toList(growable: false),
      };

  String toJsonString() => jsonEncode(toJson());

  factory VirtualKeyLayout.fromJson(Map<String, dynamic> json) {
    double asDouble(Object? raw, double fallback) {
      if (raw is num) return raw.toDouble();
      if (raw is String) return double.tryParse(raw) ?? fallback;
      return fallback;
    }

    final rawKeys = json['keys'];
    final parsedKeys = <VirtualKeyItem>[];
    if (rawKeys is List) {
      for (final item in rawKeys) {
        if (item is Map<String, dynamic>) {
          parsedKeys.add(VirtualKeyItem.fromJson(item));
        } else if (item is Map) {
          parsedKeys.add(VirtualKeyItem.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }

    return VirtualKeyLayout(
      id: (json['id'] ?? 'custom').toString(),
      name: (json['name'] ?? 'Custom').toString(),
      opacity: asDouble(json['opacity'], 0.72).clamp(0.2, 1.0),
      inputMode: VirtualInputMode.fromWire(
        (json['inputMode'] ?? json['input_mode'])?.toString(),
      ),
      keys: List<VirtualKeyItem>.unmodifiable(parsedKeys),
    );
  }

  factory VirtualKeyLayout.fromJsonString(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is Map<String, dynamic>) {
      return VirtualKeyLayout.fromJson(decoded);
    }
    if (decoded is Map) {
      return VirtualKeyLayout.fromJson(Map<String, dynamic>.from(decoded));
    }
    return VirtualKeyPresets.wasd();
  }
}

/// Built-in presets absorbing OpenRemote's virtual game/office control layouts.
class VirtualKeyPresets {
  VirtualKeyPresets._();

  static const String wasdId = 'preset_wasd';
  static const String mobaId = 'preset_moba';
  static const String officeId = 'preset_office';

  /// FPS / WASD Game preset: W/A/S/D cluster, Shift, Space, Ctrl, E, R, Esc, Tab, LMB, RMB.
  static VirtualKeyLayout wasd() {
    return const VirtualKeyLayout(
      id: wasdId,
      name: 'FPS / WASD',
      opacity: 0.75,
      inputMode: VirtualInputMode.trackpad,
      keys: <VirtualKeyItem>[
        // Left-side WASD cluster
        VirtualKeyItem(
          id: 'wasd_w',
          label: 'W',
          keyCode: 'KeyW',
          xNorm: 0.16,
          yNorm: 0.56,
          scale: 1.05,
          shape: VirtualKeyShape.dpad,
        ),
        VirtualKeyItem(
          id: 'wasd_a',
          label: 'A',
          keyCode: 'KeyA',
          xNorm: 0.08,
          yNorm: 0.70,
          scale: 1.05,
          shape: VirtualKeyShape.dpad,
        ),
        VirtualKeyItem(
          id: 'wasd_s',
          label: 'S',
          keyCode: 'KeyS',
          xNorm: 0.16,
          yNorm: 0.84,
          scale: 1.05,
          shape: VirtualKeyShape.dpad,
        ),
        VirtualKeyItem(
          id: 'wasd_d',
          label: 'D',
          keyCode: 'KeyD',
          xNorm: 0.24,
          yNorm: 0.70,
          scale: 1.05,
          shape: VirtualKeyShape.dpad,
        ),
        // Modifiers & system keys
        VirtualKeyItem(
          id: 'wasd_shift',
          label: 'Shift',
          keyCode: 'ShiftLeft',
          xNorm: 0.08,
          yNorm: 0.42,
          scale: 0.95,
          shape: VirtualKeyShape.pill,
          toggleMode: true,
        ),
        VirtualKeyItem(
          id: 'wasd_ctrl',
          label: 'Ctrl',
          keyCode: 'ControlLeft',
          xNorm: 0.08,
          yNorm: 0.90,
          scale: 0.90,
          shape: VirtualKeyShape.pill,
          toggleMode: true,
        ),
        VirtualKeyItem(
          id: 'wasd_esc',
          label: 'Esc',
          keyCode: 'Escape',
          xNorm: 0.08,
          yNorm: 0.12,
          scale: 0.85,
          shape: VirtualKeyShape.pill,
        ),
        VirtualKeyItem(
          id: 'wasd_tab',
          label: 'Tab',
          keyCode: 'Tab',
          xNorm: 0.20,
          yNorm: 0.12,
          scale: 0.85,
          shape: VirtualKeyShape.pill,
        ),
        // Right-side action & mouse buttons
        VirtualKeyItem(
          id: 'wasd_e',
          label: 'E',
          keyCode: 'KeyE',
          xNorm: 0.74,
          yNorm: 0.46,
          scale: 0.95,
          shape: VirtualKeyShape.circle,
        ),
        VirtualKeyItem(
          id: 'wasd_r',
          label: 'R',
          keyCode: 'KeyR',
          xNorm: 0.86,
          yNorm: 0.46,
          scale: 0.95,
          shape: VirtualKeyShape.circle,
        ),
        VirtualKeyItem(
          id: 'wasd_space',
          label: 'Space',
          keyCode: 'Space',
          xNorm: 0.76,
          yNorm: 0.86,
          scale: 1.05,
          shape: VirtualKeyShape.pill,
        ),
        VirtualKeyItem(
          id: 'wasd_lmb',
          label: 'LMB',
          keyCode: 'MouseLeft',
          xNorm: 0.88,
          yNorm: 0.68,
          scale: 1.15,
          shape: VirtualKeyShape.circle,
          isMouseButton: true,
        ),
        VirtualKeyItem(
          id: 'wasd_rmb',
          label: 'RMB',
          keyCode: 'MouseRight',
          xNorm: 0.74,
          yNorm: 0.68,
          scale: 1.0,
          shape: VirtualKeyShape.circle,
          isMouseButton: true,
        ),
      ],
    );
  }

  /// MOBA / Quick Skills preset: Q/W/E/R, D/F, B, Space, LMB, RMB.
  static VirtualKeyLayout moba() {
    return const VirtualKeyLayout(
      id: mobaId,
      name: 'MOBA',
      opacity: 0.75,
      inputMode: VirtualInputMode.touch,
      keys: <VirtualKeyItem>[
        VirtualKeyItem(
          id: 'moba_q',
          label: 'Q',
          keyCode: 'KeyQ',
          xNorm: 0.62,
          yNorm: 0.78,
          scale: 1.05,
          shape: VirtualKeyShape.circle,
        ),
        VirtualKeyItem(
          id: 'moba_w',
          label: 'W',
          keyCode: 'KeyW',
          xNorm: 0.72,
          yNorm: 0.68,
          scale: 1.05,
          shape: VirtualKeyShape.circle,
        ),
        VirtualKeyItem(
          id: 'moba_e',
          label: 'E',
          keyCode: 'KeyE',
          xNorm: 0.82,
          yNorm: 0.60,
          scale: 1.05,
          shape: VirtualKeyShape.circle,
        ),
        VirtualKeyItem(
          id: 'moba_r',
          label: 'R',
          keyCode: 'KeyR',
          xNorm: 0.90,
          yNorm: 0.50,
          scale: 1.15,
          shape: VirtualKeyShape.circle,
        ),
        VirtualKeyItem(
          id: 'moba_d',
          label: 'D',
          keyCode: 'KeyD',
          xNorm: 0.56,
          yNorm: 0.58,
          scale: 0.9,
          shape: VirtualKeyShape.circle,
        ),
        VirtualKeyItem(
          id: 'moba_f',
          label: 'F',
          keyCode: 'KeyF',
          xNorm: 0.66,
          yNorm: 0.48,
          scale: 0.9,
          shape: VirtualKeyShape.circle,
        ),
        VirtualKeyItem(
          id: 'moba_b',
          label: 'B',
          keyCode: 'KeyB',
          xNorm: 0.48,
          yNorm: 0.84,
          scale: 0.88,
          shape: VirtualKeyShape.circle,
        ),
        VirtualKeyItem(
          id: 'moba_space',
          label: 'Space',
          keyCode: 'Space',
          xNorm: 0.14,
          yNorm: 0.84,
          scale: 1.0,
          shape: VirtualKeyShape.pill,
        ),
        VirtualKeyItem(
          id: 'moba_lmb',
          label: 'LMB',
          keyCode: 'MouseLeft',
          xNorm: 0.12,
          yNorm: 0.64,
          scale: 1.05,
          shape: VirtualKeyShape.circle,
          isMouseButton: true,
        ),
        VirtualKeyItem(
          id: 'moba_rmb',
          label: 'RMB',
          keyCode: 'MouseRight',
          xNorm: 0.24,
          yNorm: 0.64,
          scale: 1.1,
          shape: VirtualKeyShape.circle,
          isMouseButton: true,
        ),
      ],
    );
  }

  /// Office Quick Bar preset: Esc, Tab, Ctrl+C, Ctrl+V, Ctrl+Z, Win/Cmd, LMB, RMB, Scroll.
  static VirtualKeyLayout office() {
    return const VirtualKeyLayout(
      id: officeId,
      name: 'Office',
      opacity: 0.72,
      inputMode: VirtualInputMode.trackpad,
      keys: <VirtualKeyItem>[
        VirtualKeyItem(
          id: 'office_esc',
          label: 'Esc',
          keyCode: 'Escape',
          xNorm: 0.10,
          yNorm: 0.86,
          scale: 0.9,
          shape: VirtualKeyShape.pill,
        ),
        VirtualKeyItem(
          id: 'office_tab',
          label: 'Tab',
          keyCode: 'Tab',
          xNorm: 0.21,
          yNorm: 0.86,
          scale: 0.9,
          shape: VirtualKeyShape.pill,
        ),
        VirtualKeyItem(
          id: 'office_copy',
          label: 'Ctrl+C',
          keyCode: 'Ctrl+KeyC',
          xNorm: 0.34,
          yNorm: 0.86,
          scale: 0.92,
          shape: VirtualKeyShape.pill,
        ),
        VirtualKeyItem(
          id: 'office_paste',
          label: 'Ctrl+V',
          keyCode: 'Ctrl+KeyV',
          xNorm: 0.48,
          yNorm: 0.86,
          scale: 0.92,
          shape: VirtualKeyShape.pill,
        ),
        VirtualKeyItem(
          id: 'office_undo',
          label: 'Ctrl+Z',
          keyCode: 'Ctrl+KeyZ',
          xNorm: 0.62,
          yNorm: 0.86,
          scale: 0.92,
          shape: VirtualKeyShape.pill,
        ),
        VirtualKeyItem(
          id: 'office_meta',
          label: 'Win/Cmd',
          keyCode: 'MetaLeft',
          xNorm: 0.77,
          yNorm: 0.86,
          scale: 0.92,
          shape: VirtualKeyShape.pill,
        ),
        VirtualKeyItem(
          id: 'office_lmb',
          label: 'LMB',
          keyCode: 'MouseLeft',
          xNorm: 0.88,
          yNorm: 0.56,
          scale: 0.95,
          shape: VirtualKeyShape.pill,
          isMouseButton: true,
        ),
        VirtualKeyItem(
          id: 'office_rmb',
          label: 'RMB',
          keyCode: 'MouseRight',
          xNorm: 0.88,
          yNorm: 0.70,
          scale: 0.95,
          shape: VirtualKeyShape.pill,
          isMouseButton: true,
        ),
        VirtualKeyItem(
          id: 'office_scroll',
          label: 'Scroll',
          keyCode: 'MouseWheel',
          xNorm: 0.88,
          yNorm: 0.40,
          scale: 0.95,
          shape: VirtualKeyShape.pill,
          isMouseButton: true,
        ),
      ],
    );
  }

  static List<VirtualKeyLayout> all() => <VirtualKeyLayout>[
        wasd(),
        moba(),
        office(),
      ];

  static VirtualKeyLayout byId(String id) {
    return switch (id) {
      mobaId => moba(),
      officeId => office(),
      _ => wasd(),
    };
  }
}

/// Session-scoped registry storing saved [VirtualKeyLayout] configurations
/// keyed by host ID so changes persist cleanly across editor opens and stream overlays.
class VirtualKeyLayoutRegistry {
  VirtualKeyLayoutRegistry._();

  static final Map<String, VirtualKeyLayout> _byHost = <String, VirtualKeyLayout>{};

  static VirtualKeyLayout layoutForHost(String hostId) {
    return _byHost[hostId] ?? VirtualKeyPresets.wasd();
  }

  static void saveLayoutForHost(String hostId, VirtualKeyLayout layout) {
    _byHost[hostId] = layout;
  }
}
