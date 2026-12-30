import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

/// Opens the Remote / Linux Host Encoder & Multi-User Virtual Display dialog.
Future<bool?> showEncoderProfileDialog(
  BuildContext context, {
  required NdAppStore store,
  required NdToastController toasts,
  required HostConfig host,
}) {
  return showDialog<bool>(
    context: context,
    builder: (ctx) => _EncoderProfileDialog(
      store: store,
      toasts: toasts,
      host: host,
    ),
  );
}

class _EncoderProfileDialog extends StatefulWidget {
  const _EncoderProfileDialog({
    required this.store,
    required this.toasts,
    required this.host,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final HostConfig host;

  @override
  State<_EncoderProfileDialog> createState() => _EncoderProfileDialogState();
}

class _EncoderProfileDialogState extends State<_EncoderProfileDialog> {
  bool _loading = true;
  String? _loadError;
  String? _saveError;
  RemoteEncoderStatus? _status;

  String _encoder = 'auto';
  String _capture = 'auto';
  String _adapterName = 'auto';
  bool _virtualMode = false;
  final TextEditingController _portCtrl = TextEditingController(text: '47989');
  final TextEditingController _displayCtrl = TextEditingController(text: ':0');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_readProfile());
    });
  }

  @override
  void dispose() {
    _portCtrl.dispose();
    _displayCtrl.dispose();
    super.dispose();
  }

  Future<void> _readProfile() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final res = await widget.store.transport.call(
        'POST',
        '/api/encoder/read',
        <String, dynamic>{'host_id': widget.host.id},
      );
      final st = RemoteEncoderStatus.fromJson(res);
      if (!mounted) return;
      setState(() {
        _status = st;
        _encoder = st.encoder.isNotEmpty ? st.encoder : 'auto';
        _capture = st.capture.isNotEmpty ? st.capture : 'auto';
        _adapterName = st.adapterName.isNotEmpty ? st.adapterName : 'auto';
        _virtualMode = st.virtualMode;
        _portCtrl.text = '${st.port > 0 ? st.port : 47989}';
        _displayCtrl.text = st.display.isNotEmpty ? st.display : ':0';
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = e is EngineApiException ? e.message : e.toString();
      });
    }
  }

  Future<void> _saveProfile() async {
    final l10n = widget.store.l10n;
    final port = int.tryParse(_portCtrl.text.trim()) ?? 47989;
    if (port < 1024 || port > 65500) {
      setState(() {
        _saveError = l10n.t('端口必须在 1024 - 65500 之间', 'Port must be between 1024 and 65500');
      });
      return;
    }

    setState(() => _saveError = null);
    try {
      final res = await widget.store.transport.call(
        'POST',
        '/api/encoder/save',
        <String, dynamic>{
          'host_id': widget.host.id,
          'profile': <String, dynamic>{
            'encoder': _encoder,
            'capture': _capture,
            'adapter_name': _adapterName,
            'port': port,
            'virtual_mode': _virtualMode,
            'display': _displayCtrl.text.trim().isEmpty ? ':0' : _displayCtrl.text.trim(),
          },
        },
      );
      final st = RemoteEncoderStatus.fromJson(res);
      unawaited(widget.store.refreshState(silent: true));
      widget.toasts.ok(
        st.activeEncoder.isNotEmpty
            ? l10n.t('已生效 · 当前编码器：${st.activeEncoder}', 'Applied · Active encoder: ${st.activeEncoder}')
            : l10n.t('远端编码器配置已保存并重启', 'Remote encoder profile saved and applied'),
      );
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      final msg = e is EngineApiException ? e.message : e.toString();
      if (mounted) setState(() => _saveError = msg);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final l10n = widget.store.l10n;

    return NdDialog(
      icon: NdIconData.sliders,
      title: l10n.t('远端编码器与虚拟屏 · ${widget.host.alias}', 'Remote Encoder & Display · ${widget.host.alias}'),
      subtitle: widget.host.primaryAddress,
      maxWidth: 500,
      body: _buildBody(context, p, l10n),
      actions: [
        NdButton(
          label: l10n.cancel,
          variant: NdButtonVariant.ghost,
          onPressed: () => Navigator.of(context).pop(false),
        ),
        if (!_loading && _loadError == null)
          NdAsyncButton(
            icon: NdIconData.check,
            label: l10n.saveAndApply,
            variant: NdButtonVariant.primary,
            onPressed: _saveProfile,
          ),
      ],
    );
  }

  Widget _buildBody(BuildContext context, NdPalette p, NdL10n l10n) {
    if (_loading) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 28),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                valueColor: AlwaysStoppedAnimation<Color>(p.accent),
              ),
            ),
            const SizedBox(width: 10),
            Text(
              l10n.t('正在通过 SSH 读取远端编码器配置…', 'Reading remote encoder profile via SSH…'),
              style: NdTextStyles.ui(fontSize: 12.5, color: p.textSecondary),
            ),
          ],
        ),
      );
    }

    if (_loadError != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          NdCard(
            borderColor: p.critical.withValues(alpha: 0.45),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                NdIcon(NdIconData.warning, size: 16, color: p.critical),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _loadError!,
                    style: NdTextStyles.ui(fontSize: 12.5, color: p.critical),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerRight,
            child: NdButton(
              icon: NdIconData.refresh,
              label: l10n.t('重试读取', 'Retry'),
              onPressed: _readProfile,
            ),
          ),
        ],
      );
    }

    final st = _status ?? const RemoteEncoderStatus();
    final plat = widget.host.platform.toLowerCase();
    final isMacHost = plat.contains('mac') || plat.contains('darwin');
    final isWinHost = plat.contains('win');
    final isLinuxHost =
        plat.contains('linux') || st.renderNodes.isNotEmpty || st.sessionType.isNotEmpty;

    final renderNodes = <String>['auto', ...st.renderNodes];
    if (_adapterName.isNotEmpty && !renderNodes.contains(_adapterName)) {
      renderNodes.add(_adapterName);
    }

    final encoders = <(String, String)>[
      ('auto', l10n.t('自动 (auto)', 'Auto')),
      if (isMacHost)
        ('videotoolbox', 'Apple VideoToolbox')
      else if (isWinHost) ...[
        ('nvenc', 'NVIDIA NVENC'),
        ('amdvce', 'AMD AMF / VCE'),
        ('quicksync', 'Intel QuickSync'),
      ] else ...[
        ('nvenc', 'NVIDIA NVENC'),
        ('vaapi', 'VA-API (Intel / AMD)'),
        ('vulkan', 'Vulkan Video'),
      ],
      ('software', l10n.t('CPU 软编 (libx264)', 'Software (libx264)')),
    ];
    if (!encoders.any((e) => e.$1 == _encoder)) {
      encoders.add((_encoder, _encoder));
    }

    final captures = <(String, String)>[
      ('auto', l10n.t('自动 (auto)', 'Auto')),
      ('kms', 'KMS (Wayland)'),
      ('x11', 'X11 (Xorg)'),
    ];
    if (!captures.any((e) => e.$1 == _capture)) {
      captures.add((_capture, _capture));
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        NdCard(
          padding: const EdgeInsets.all(12),
          backgroundColor: p.windowBg,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _KvRow(
                label: l10n.t('桌面会话', 'Session Type'),
                value: (st.sessionType.isNotEmpty ? st.sessionType : '—').toUpperCase(),
                mono: true,
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      l10n.t('当前生效编码器', 'Active Encoder'),
                      style: NdTextStyles.ui(fontSize: 12, color: p.textSecondary),
                    ),
                  ),
                  NdBadge(
                    label: st.activeEncoder.isNotEmpty
                        ? st.activeEncoder
                        : l10n.t('未检测到', 'Not Detected'),
                    tone: st.activeEncoder.isNotEmpty ? NdBadgeTone.online : NdBadgeTone.warning,
                    compact: true,
                    mono: true,
                  ),
                ],
              ),
              if (st.confPath.isNotEmpty) ...[
                const SizedBox(height: 6),
                _KvRow(
                  label: l10n.t('配置文件', 'Config File'),
                  value: st.confPath,
                  mono: true,
                ),
              ],
              if (st.encoderWarning.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  st.encoderWarning,
                  style: NdTextStyles.ui(fontSize: 11.5, color: p.warning),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: _Field(
                label: l10n.t('视频编码器', 'Video Encoder'),
                child: DropdownButtonFormField<String>(
                  key: ValueKey<String>(_encoder),
                  initialValue: _encoder,
                  isExpanded: true,
                  dropdownColor: p.modalBg,
                  style: NdTextStyles.ui(fontSize: 12.5, color: p.textPrimary),
                  items: encoders
                      .map((e) => DropdownMenuItem<String>(value: e.$1, child: Text(e.$2)))
                      .toList(growable: false),
                  onChanged: (v) {
                    if (v != null) setState(() => _encoder = v);
                  },
                ),
              ),
            ),
            if (isLinuxHost) ...[
              const SizedBox(width: 10),
              Expanded(
                child: _Field(
                  label: l10n.t('画面采集方式', 'Capture Backend'),
                  child: DropdownButtonFormField<String>(
                    key: ValueKey<String>(_capture),
                    initialValue: _capture,
                    isExpanded: true,
                    dropdownColor: p.modalBg,
                    style: NdTextStyles.ui(fontSize: 12.5, color: p.textPrimary),
                    items: captures
                        .map((e) => DropdownMenuItem<String>(value: e.$1, child: Text(e.$2)))
                        .toList(growable: false),
                    onChanged: (v) {
                      if (v != null) setState(() => _capture = v);
                    },
                  ),
                ),
              ),
            ] else ...[
              const SizedBox(width: 10),
              Expanded(
                child: _Field(
                  label: l10n.t('监听端口', 'Host Port'),
                  child: TextField(
                    controller: _portCtrl,
                    keyboardType: TextInputType.number,
                    inputFormatters: <TextInputFormatter>[FilteringTextInputFormatter.digitsOnly],
                    style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
                  ),
                ),
              ),
            ],
          ],
        ),
        if (isLinuxHost) ...[
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                flex: 3,
                child: _Field(
                  label: l10n.t('DRM 渲染节点', 'DRM Render Node'),
                  child: DropdownButtonFormField<String>(
                    key: ValueKey<String>(_adapterName),
                    initialValue: _adapterName,
                    isExpanded: true,
                    dropdownColor: p.modalBg,
                    style: NdTextStyles.mono(fontSize: 12, color: p.textPrimary),
                    items: renderNodes
                        .map(
                          (n) => DropdownMenuItem<String>(
                            value: n,
                            child: Text(n == 'auto' ? l10n.t('自动', 'Auto') : n),
                          ),
                        )
                        .toList(growable: false),
                    onChanged: (v) {
                      if (v != null) setState(() => _adapterName = v);
                    },
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                flex: 2,
                child: _Field(
                  label: l10n.t('监听端口', 'Host Port'),
                  child: TextField(
                    controller: _portCtrl,
                    keyboardType: TextInputType.number,
                    inputFormatters: <TextInputFormatter>[FilteringTextInputFormatter.digitsOnly],
                    style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          NdCard(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            backgroundColor: p.windowBg,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            l10n.t('多用户隔离虚拟桌面 (Xvfb / Virtual Display)', 'Multi-User Virtual Display'),
                            style: NdTextStyles.ui(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w500,
                              color: p.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            l10n.t(
                              '为无头 Linux 或多用户 GPU 服务器分配独立 X11/虚拟显示器',
                              'Isolate an independent virtual display for headless Linux / multi-user GPU nodes',
                            ),
                            style: NdTextStyles.ui(fontSize: 11.5, color: p.textSecondary),
                          ),
                        ],
                      ),
                    ),
                    Switch(
                      value: _virtualMode,
                      onChanged: (v) => setState(() => _virtualMode = v),
                    ),
                  ],
                ),
                if (_virtualMode) ...[
                  const SizedBox(height: 8),
                  _Field(
                    label: 'DISPLAY',
                    child: TextField(
                      controller: _displayCtrl,
                      style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
                      decoration: const InputDecoration(hintText: ':0 or :10'),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
        if (_saveError != null && _saveError!.isNotEmpty) ...[
          const SizedBox(height: 10),
          Text(_saveError!, style: NdTextStyles.ui(fontSize: 12, color: p.critical)),
        ],
      ],
    );
  }
}

class _Field extends StatelessWidget {
  const _Field({required this.label, required this.child});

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

class _KvRow extends StatelessWidget {
  const _KvRow({required this.label, required this.value, this.mono = false});

  final String label;
  final String value;
  final bool mono;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Row(
      children: [
        Text(label, style: NdTextStyles.ui(fontSize: 12, color: p.textSecondary)),
        const SizedBox(width: 12),
        Expanded(
          child: Text(
            value,
            textAlign: TextAlign.right,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: mono
                ? NdTextStyles.mono(fontSize: 11.5, color: p.textPrimary)
                : NdTextStyles.ui(fontSize: 12, color: p.textPrimary),
          ),
        ),
      ],
    );
  }
}
