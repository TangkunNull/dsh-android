// SPDX-License-Identifier: AGPL-3.0-only
/// 「DSH 内核版本」界面：选镜像、选版本、更新 / 回退 / 替换、离线导入与任务面板。
///
/// 这一页是设计文档 §5 / §6.1 的 Dart 侧实现，交互参考 DSHBox：
///
///   * 当前版本卡：版本、buildId、来源、检查更新、回退上一版本、清理备份；
///   * 镜像源区：自动最快 + 4 个实测源 + 自定义地址，显示延迟与失败原因；
///   * 版本列表：dist-tags 徽章、已适配/实验性/当前使用、按 semver 给动作按钮；
///   * 降级/实验性二次确认：勾选「我已知晓版本差异」后才允许确认；
///   * 任务面板：阶段、进度、字节、等宽日志尾、取消、结果。
///
/// [KernelVersionPanel] 是可复用的主体：设置页的 `kernel` 分区直接嵌它，
/// 「通用设置」入口则 push [KernelVersionScreen]（Scaffold + AppBar 包一层），
/// 两处共享同一份状态与交互，不会长出两套漂移的界面。
library kernel_version_screen;

import 'dart:async';

import 'package:flutter/material.dart';

import 'dsh_tokens.dart';
import 'icu_data_client.dart' show formatIcuBytes;
import 'kernel_client.dart';

/// 整页入口（从「通用设置 → DSH 内核版本」push 进来）。
class KernelVersionScreen extends StatelessWidget {
  final KernelClient? client;

  const KernelVersionScreen({super.key, this.client});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Scaffold(
      backgroundColor: t.bgOverlay,
      appBar: AppBar(
        key: const Key('kernel-version-app-bar'),
        title: const Text('DSH 内核版本', key: Key('kernel-version-title')),
        backgroundColor: t.bgBase,
        foregroundColor: t.labelPrimary,
        elevation: 0,
      ),
      body: KernelVersionPanel(client: client),
    );
  }
}

/// 页面主体，同时供设置页分区内嵌。
class KernelVersionPanel extends StatefulWidget {
  final KernelClient? client;
  final KernelStatus? initialStatus;
  final List<KernelMirror>? initialMirrors;

  const KernelVersionPanel({
    super.key,
    this.client,
    this.initialStatus,
    this.initialMirrors,
  });

  @override
  State<KernelVersionPanel> createState() => _KernelVersionPanelState();
}

class _KernelVersionPanelState extends State<KernelVersionPanel> {
  late final KernelClient _client = widget.client ?? KernelClient();
  late KernelStatus _status = widget.initialStatus ?? const KernelStatus();
  late List<KernelMirror> _mirrors = widget.initialMirrors ?? kKernelMirrors;
  KernelProbeResult _probeResult = const KernelProbeResult(ok: false);

  String _selectedMirrorId = 'auto';
  bool _customExpanded = false;
  final TextEditingController _customController = TextEditingController();
  bool _probing = false;
  String _probeError = '';
  String _actionError = '';
  String _notice = '';
  String? _pickedUri;
  String? _pickedName;

  Timer? _pollTimer;

  @override
  void initState() {
    super.initState();
    unawaited(_refreshStatus());
    _pollTimer = Timer.periodic(_client.pollInterval, (_) => unawaited(_refreshStatus()));
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _customController.dispose();
    super.dispose();
  }

  DshTokens get _t => DshTokens.of(context);

  Future<void> _refreshStatus() async {
    try {
      final next = await _client.status();
      if (!mounted) return;
      if (next.signature != _status.signature) {
        setState(() {
          final wasBusy = _status.busy;
          _status = next;
          if (wasBusy && next.done) _notice = '切换成功，运行时已重启';
        });
      }
    } on KernelClientException {
      // 轮询中的偶发失败不打断界面；下一次 tick 会自动重试。
    }
  }

  void _showError(String message) {
    if (message.isEmpty) return;
    if (mounted) setState(() => _actionError = message);
  }

  /// 传给原生 `kernelStartUpdate` 的镜像地址。auto 不传（由原生选最快）。
  String? get _effectiveMirror {
    if (_selectedMirrorId == 'auto') return null;
    if (_selectedMirrorId == 'custom') {
      final text = _customController.text.trim();
      return text.isEmpty ? null : text;
    }
    for (final m in _mirrors) {
      if (m.id == _selectedMirrorId) return m.url.isEmpty ? null : m.url;
    }
    return null;
  }

  KernelMirror? get _selectedMirror {
    for (final m in _mirrors) {
      if (m.id == _selectedMirrorId) return m;
    }
    return null;
  }

  /// 版本清单：优先 probe 作业结果 / 所选镜像实测 versions，
  /// 离线或探测失败时才回落 compat 基线。
  bool get _usingLiveVersions =>
      _probeResult.hasLiveVersions || (_selectedMirror?.versions.isNotEmpty ?? false);

  List<KernelVersionInfo> get _versions {
    final known = <String, KernelVersionInfo>{
      for (final item in kKernelVersionCatalog) item.version: item,
    };
    final fromMirror = _selectedMirror?.versions ?? const <String>[];
    final names = _probeResult.versions.isNotEmpty
        ? _probeResult.versions
        : (fromMirror.isNotEmpty
            ? fromMirror
            : kKernelVersionCatalog.map((e) => e.version).toList());
    final list = <KernelVersionInfo>[];
    for (final name in names) {
      if (name.isEmpty || list.any((e) => e.version == name)) continue;
      list.add(known[name] ?? KernelVersionInfo(version: name, status: 'experimental'));
    }
    list.sort((a, b) => compareKernelVersion(b.version, a.version));
    return list;
  }

  Map<String, String> get _effectiveDistTags {
    if (_selectedMirror?.distTags.isNotEmpty == true) return _selectedMirror!.distTags;
    if (_probeResult.distTags.isNotEmpty) return _probeResult.distTags;
    return kKernelDistTags;
  }

  /// 各镜像 dist-tag 或 versions 不一致时提示同步延迟（不伪造一致的版本表）。
  String get _syncHint {
    if (!_probeResult.ok || _probeResult.mirrors.isEmpty) return '';
    final okMirrors = _probeResult.mirrors.where((m) => m.ok).toList();
    final distinctTags = okMirrors
        .map((m) => m.distTags.entries.toList()
          ..sort((a, b) => a.key.compareTo(b.key)))
        .map((entries) => entries.map((e) => '${e.key}=${e.value}').join(','))
        .toSet();
    if (distinctTags.length > 1) {
      return '各镜像的 dist-tag 不一致，可能存在镜像同步延迟，请确认目标版本后再切换';
    }
    final selected = _selectedMirror;
    if (selected != null && selected.ok && selected.versions.isNotEmpty &&
        _probeResult.versions.isNotEmpty &&
        selected.versions.length < _probeResult.versions.length) {
      return '所选镜像暂未同步到全部版本，可能存在镜像同步延迟';
    }
    return '';
  }

  List<String> _distTagsFor(String version) {
    final tags = _effectiveDistTags;
    final out = <String>[];
    tags.forEach((tag, v) {
      if (v == version) out.add(tag);
    });
    out.sort();
    return out;
  }

  Future<void> _onProbe() async {
    setState(() {
      _probing = true;
      _probeError = '';
      _notice = '';
    });
    try {
      final result = await _client.probe();
      if (!mounted) return;
      final byId = <String, KernelMirror>{for (final m in result.mirrors) m.id: m};
      setState(() {
        _probeResult = result;
        _mirrors = kKernelMirrors.map((m) => byId[m.id] ?? m).toList();
        _probing = false;
        _probeError = result.ok
            ? ''
            : (result.error.isEmpty ? '所有镜像探测失败，请检查网络或改用离线导入' : result.error);
      });
      await _refreshStatus();
    } on KernelClientException catch (e) {
      if (mounted) setState(() => _probing = false);
      _showError(e.message);
    }
  }

  Future<void> _requestVersion(KernelVersionInfo info) async {
    final action = kernelActionFor(_status.currentVersion, info.version);
    if (action == 'current') return;
    if (_status.busy) {
      _showError('当前有更新任务正在进行，请先等待完成或取消');
      return;
    }
    setState(() => _actionError = '');
    if (action == 'downgrade' || info.experimental) {
      await _showDowngradeDialog(info.version, action, info.experimental);
      return;
    }
    await _runUpdate(info.version, confirmDowngrade: false);
  }

  Future<void> _runUpdate(String version, {required bool confirmDowngrade}) async {
    final result = await _client.startUpdate(
      version: version,
      mirror: _effectiveMirror,
      confirmDowngrade: confirmDowngrade,
    );
    if (!result.ok) {
      _showError(result.error);
      return;
    }
    if (mounted) setState(() => _notice = '已开始切换到 $version，运行时将自动重启');
    await _refreshStatus();
  }

  Future<void> _showDowngradeDialog(
    String version,
    String action,
    bool experimental,
  ) async {
    var acknowledged = false;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          key: const Key('kernel-downgrade-dialog'),
          title: Text('确认${action == 'downgrade' ? '回退' : '尝试'}到 $version？'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('会保留当前版本为上一版本，运行时将自动重启，未保存会话可能中断。'),
              if (experimental)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    '$version 为实验性版本，尚未做真机适配，可能无法正常启动；若失败会自动回退。',
                    style: TextStyle(fontSize: 12, color: _t.stateWarn),
                  ),
                ),
              CheckboxListTile(
                key: const Key('kernel-downgrade-ack'),
                contentPadding: EdgeInsets.zero,
                value: acknowledged,
                onChanged: (v) => setDialogState(() => acknowledged = v == true),
                title: const Text('我已知晓版本差异'),
              ),
            ],
          ),
          actions: [
            TextButton(
              key: const Key('kernel-downgrade-cancel'),
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            ElevatedButton(
              key: const Key('kernel-downgrade-confirm'),
              onPressed: acknowledged ? () => Navigator.of(ctx).pop(true) : null,
              style: ElevatedButton.styleFrom(primary: _t.primaryFill, onPrimary: _t.onPrimary),
              child: Text(action == 'downgrade' ? '确认回退' : '确认继续'),
            ),
          ],
        ),
      ),
    );
    if (!mounted) return;
    if (confirmed == true) {
      await _runUpdate(version, confirmDowngrade: true);
    }
  }

  Future<void> _onPickImport() async {
    if (_status.busy) {
      _showError('当前有更新任务正在进行，请先等待完成或取消');
      return;
    }
    setState(() => _actionError = '');
    try {
      final uri = await _client.pickLayerFile();
      if (uri == null || uri.isEmpty) return;
      final name = _fileNameOf(uri);
      setState(() {
        _pickedUri = uri;
        _pickedName = name;
      });
      final result = await _client.importLayer(uri);
      if (!result.ok) {
        _showError(result.error);
        return;
      }
      await _refreshStatus();
    } on KernelClientException catch (e) {
      _showError(e.message);
    }
  }

  String _fileNameOf(String uri) {
    final segments = Uri.tryParse(uri)?.pathSegments;
    final last = (segments == null || segments.isEmpty) ? '' : segments.last;
    return last.isEmpty ? '本地层包' : last;
  }

  Future<void> _onCancel() async {
    final result = await _client.cancel();
    if (!result.ok) _showError(result.error);
    await _refreshStatus();
  }

  Future<void> _onRollback() async {
    if (_status.busy) return;
    final result = await _client.rollback();
    if (!result.ok) {
      _showError(result.error);
      return;
    }
    if (mounted) {
      setState(() => _notice = result.accepted ? '已回退到上一版本，运行时已重启' : '没有可回退的上一版本');
    }
    await _refreshStatus();
  }

  Future<void> _onCleanup() async {
    if (_status.busy) return;
    final result = await _client.cleanup();
    if (!result.ok) {
      _showError(result.error);
      return;
    }
    if (mounted) {
      setState(() => _notice = '已清理旧版本备份，释放 ${formatIcuBytes(result.freedBytes)}');
    }
    await _refreshStatus();
  }

  Future<void> _onFullLog() async {
    try {
      final text = await _client.log();
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          key: const Key('kernel-log-dialog'),
          title: const Text('完整更新日志'),
          content: SizedBox(
            width: 600,
            height: 360,
            child: SingleChildScrollView(
              child: SelectableText(
                text.isEmpty ? '暂无日志' : text,
                key: const Key('kernel-log-content'),
                style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('关闭'),
            ),
          ],
        ),
      );
    } on KernelClientException catch (e) {
      _showError(e.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = _t;
    return SingleChildScrollView(
      key: const Key('kernel-version-list'),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 40),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
        Text(
          '管理 DSH 内核版本：选镜像、更新、回退、替换或离线导入层包。',
          style: TextStyle(fontSize: 12, height: 1.5, color: t.labelSecondary),
        ),
        const SizedBox(height: 12),
        if (!_status.available)
          _card(
            key: const Key('kernel-unavailable'),
            title: '当前平台不支持',
            children: const [
              Text('内核版本管理仅在 Android 设备上可用。', style: TextStyle(fontSize: 13)),
            ],
          )
        else ...[
          _currentCard(),
          const SizedBox(height: 12),
          _mirrorSection(),
          const SizedBox(height: 12),
          _versionSection(),
          const SizedBox(height: 12),
          _importSection(),
          const SizedBox(height: 12),
          if (_status.busy ||
              _status.failed ||
              _status.cancelled ||
              _status.done ||
              _actionError.isNotEmpty ||
              _notice.isNotEmpty ||
              _pickedUri != null)
            _taskPanel(),
        ],
        ],
      ),
    );
  }

  Widget _card({
    required Key key,
    required String title,
    required List<Widget> children,
    Widget? trailing,
  }) {
    final t = _t;
    return Container(
      key: key,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: t.bgLayer1,
        borderRadius: BorderRadius.circular(DshTokens.radiusMd),
        border: Border.all(color: t.borderL2, width: DshTokens.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: t.labelPrimary,
                  ),
                ),
              ),
              if (trailing != null) trailing,
            ],
          ),
          const SizedBox(height: 10),
          ...children,
        ],
      ),
    );
  }

  Widget _currentCard() {
    final t = _t;
    final version = _status.currentVersion.isEmpty ? '未知' : _status.currentVersion;
    final buildId = _status.currentBuildId.isEmpty ? '—' : _status.currentBuildId;
    return _card(
      key: const Key('kernel-current-card'),
      title: '当前内核',
      children: [
        Text(
          version,
          key: const Key('kernel-current-version'),
          style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600, color: t.labelPrimary),
        ),
        const SizedBox(height: 6),
        _meta('buildId', buildId, keyName: 'kernel-current-build-id'),
        _meta('来源', _status.sourceLabel, keyName: 'kernel-current-source'),
        _meta('占用空间', _status.storageLabel, keyName: 'kernel-current-size'),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            ElevatedButton.icon(
              key: const Key('kernel-probe-button'),
              onPressed: _status.busy || _probing ? null : _onProbe,
              style: ElevatedButton.styleFrom(primary: t.primaryFill, onPrimary: t.onPrimary),
              icon: const Icon(Icons.refresh, size: 16),
              label: Text(_probing ? '正在检查…' : '检查更新'),
            ),
            OutlinedButton(
              key: const Key('kernel-rollback-button'),
              onPressed: _status.busy || !_status.canRollback ? null : _onRollback,
              child: const Text('回退到上一版本'),
            ),
            TextButton(
              key: const Key('kernel-cleanup-button'),
              onPressed: _status.busy ? null : _onCleanup,
              child: const Text('清理旧版本备份'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _meta(String label, String value, {String? keyName}) {
    final t = _t;
    return Padding(
      padding: const EdgeInsets.only(top: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 76,
            child: Text('$label：', style: TextStyle(fontSize: 12, color: t.labelTertiary)),
          ),
          Expanded(
            child: Text(
              value,
              key: keyName == null ? null : Key(keyName),
              style: TextStyle(fontSize: 12, color: t.labelSecondary),
            ),
          ),
        ],
      ),
    );
  }

  Widget _mirrorSection() {
    final t = _t;
    return _card(
      key: const Key('kernel-mirrors'),
      title: '镜像源',
      children: [
        for (final mirror in _mirrors) ...[
          _mirrorRow(mirror),
          if (mirror.id == 'custom' && _customExpanded)
            Padding(
              padding: const EdgeInsets.fromLTRB(28, 4, 0, 8),
              child: TextField(
                key: const Key('kernel-mirror-custom-input'),
                controller: _customController,
                decoration: InputDecoration(
                  hintText: 'https://registry.example.com/npm/',
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(DshTokens.radiusSm),
                  ),
                ),
                style: TextStyle(fontSize: 12, color: t.labelPrimary),
              ),
            ),
        ],
        TextButton.icon(
          key: const Key('kernel-mirror-custom-toggle'),
          onPressed: () => setState(() {
            _customExpanded = !_customExpanded;
            if (_customExpanded && _selectedMirrorId != 'custom') {
              _selectedMirrorId = 'custom';
            }
          }),
          icon: Icon(_customExpanded ? Icons.expand_less : Icons.expand_more, size: 16),
          label: Text(_customExpanded ? '收起自定义镜像' : '自定义镜像地址'),
        ),
        if (_probeError.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              _probeError,
              key: const Key('kernel-probe-error'),
              style: TextStyle(fontSize: 12, color: t.stateError),
            ),
          ),
        if (_syncHint.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              _syncHint,
              key: const Key('kernel-mirror-sync-hint'),
              style: TextStyle(fontSize: 12, color: t.stateWarn),
            ),
          ),
      ],
    );
  }

  Widget _mirrorRow(KernelMirror mirror) {
    final t = _t;
    final selected = _selectedMirrorId == mirror.id;
    final failed = mirror.probed && !mirror.ok;
    final color = failed ? t.stateIdle : (mirror.ok ? t.stateSuccess : t.stateIdle);
    return InkWell(
      key: Key('kernel-mirror-${mirror.id}'),
      onTap: () => setState(() {
        _selectedMirrorId = mirror.id;
        if (mirror.id == 'custom') _customExpanded = true;
      }),
      borderRadius: BorderRadius.circular(DshTokens.radiusSm),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
        child: Row(
          children: [
            Icon(
              selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
              size: 18,
              color: selected ? t.stateBusinessPrimary : t.labelTertiary,
            ),
            const SizedBox(width: 8),
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    mirror.name,
                    style: TextStyle(
                      fontSize: 13,
                      color: failed ? t.labelTertiary : t.labelPrimary,
                    ),
                  ),
                  if (mirror.url.isNotEmpty)
                    Text(
                      mirror.url,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: t.labelTertiary),
                    ),
                  if (failed && mirror.error.isNotEmpty)
                    Text(
                      mirror.error,
                      maxLines: 2,
                      style: TextStyle(fontSize: 11, color: t.labelTertiary),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Text(
              mirror.ok && mirror.probed ? '${mirror.latencyMs} ms' : (failed ? '不可用' : '未探测'),
              key: Key('kernel-mirror-latency-${mirror.id}'),
              style: TextStyle(
                fontSize: 11,
                color: failed ? t.labelTertiary : t.labelSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _versionSection() {
    final t = _t;
    final versions = _versions;
    return _card(
      key: const Key('kernel-versions'),
      title: '可选内核版本',
      children: [
        Text(
          _usingLiveVersions
              ? '按所选镜像列出，已适配版本可稳定使用；实验性版本需要二次确认。'
              : '离线/探测失败：暂显示已适配基线版本，联网检查更新后可获取镜像完整版本列表。',
          key: const Key('kernel-version-list-hint'),
          style: TextStyle(fontSize: 12, color: t.labelTertiary),
        ),
        const SizedBox(height: 6),
        for (final info in versions) _versionRow(info),
      ],
    );
  }

  Widget _versionRow(KernelVersionInfo info) {
    final t = _t;
    final action = kernelActionFor(_status.currentVersion, info.version);
    final tags = _distTagsFor(info.version);
    final compatLabel = action == 'current'
        ? '当前使用'
        : (info.supported ? '已适配' : '实验性');
    final compatColor = action == 'current'
        ? t.stateSuccess
        : (info.supported ? t.stateBusinessPrimary : t.stateWarn);
    return Container(
      key: Key('kernel-version-row-${info.version}'),
      padding: const EdgeInsets.symmetric(vertical: 10),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: t.borderL2, width: DshTokens.hairline)),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      info.version,
                      style: TextStyle(fontSize: 13, color: t.labelPrimary),
                    ),
                    _badge(compatLabel, compatColor, key: Key('kernel-version-compat-${info.version}')),
                    for (final tag in tags)
                      _badge(tag, t.labelTertiary, key: Key('kernel-version-tag-${info.version}-$tag')),
                  ],
                ),
                if (info.buildId.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      'buildId ${info.buildId}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: t.labelTertiary),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          OutlinedButton(
            key: Key('kernel-version-action-${info.version}'),
            onPressed: action == 'current' || _status.busy ? null : () => _requestVersion(info),
            style: OutlinedButton.styleFrom(
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            ),
            child: Text(kernelActionLabel(action), style: const TextStyle(fontSize: 12)),
          ),
        ],
      ),
    );
  }

  Widget _badge(String label, Color color, {Key? key}) {
    final t = _t;
    return Container(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: t.markdownTag,
        borderRadius: BorderRadius.circular(DshTokens.radiusXs),
      ),
      child: Text(
        label,
        style: TextStyle(fontSize: 10, color: color),
      ),
    );
  }

  Widget _importSection() {
    final t = _t;
    return _card(
      key: const Key('kernel-import-section'),
      title: '离线导入',
      children: [
        Text(
          '支持 .zip / .tar.gz / .tgz / .tar 层包（暂不支持 .tar.zst）；导入后会走同一套校验与提交流程。',
          style: TextStyle(fontSize: 12, color: t.labelTertiary),
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          key: const Key('kernel-import-button'),
          onPressed: _status.busy ? null : _onPickImport,
          icon: const Icon(Icons.upload_file, size: 16),
          label: const Text('导入本地层包'),
        ),
        if (_pickedName != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              '已选择：$_pickedName',
              key: const Key('kernel-import-file-label'),
              style: TextStyle(fontSize: 12, color: t.labelSecondary),
            ),
          ),
      ],
    );
  }

  Widget _taskPanel() {
    final t = _t;
    final status = _status;
    final log = status.logTail.join('\n');
    return _card(
      key: const Key('kernel-task-panel'),
      title: status.phaseLabel,
      children: [
        if (status.busy) ...[
          LinearProgressIndicator(
            key: const Key('kernel-task-progress'),
            value: status.progress / 100.0,
            minHeight: 6,
            backgroundColor: t.markdownTag,
            valueColor: AlwaysStoppedAnimation<Color>(t.stateBusinessPrimary),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Text('${status.progress}%', style: TextStyle(fontSize: 12, color: t.labelSecondary)),
              const Spacer(),
              Text(
                status.bytesLabel,
                key: const Key('kernel-task-bytes'),
                style: TextStyle(fontSize: 12, color: t.labelSecondary),
              ),
            ],
          ),
        ],
        if (status.message.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(status.message, style: TextStyle(fontSize: 12, color: t.labelSecondary)),
          ),
        if (status.done)
          Text(
            '切换成功，运行时已重启',
            key: const Key('kernel-task-success'),
            style: TextStyle(fontSize: 13, color: t.stateSuccess),
          ),
        if (status.failed || status.cancelled)
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                status.error.isNotEmpty
                    ? '${status.phaseLabel}：${status.error}'
                    : status.phaseLabel,
                key: const Key('kernel-task-error'),
                style: TextStyle(fontSize: 13, color: t.stateError),
              ),
              if (status.failed)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '已保留原版本（必要时已自动回退）',
                    style: TextStyle(fontSize: 12, color: t.labelSecondary),
                  ),
                ),
            ],
          ),
        if (_actionError.isNotEmpty)
          Text(
            _actionError,
            key: const Key('kernel-action-error'),
            style: TextStyle(fontSize: 12, color: t.stateError),
          ),
        if (_notice.isNotEmpty && !status.done)
          Text(
            _notice,
            key: const Key('kernel-notice'),
            style: TextStyle(fontSize: 12, color: t.stateSuccess),
          ),
        if (log.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: SizedBox(
              height: 110,
              child: SingleChildScrollView(
                child: SelectableText(
                  log,
                  key: const Key('kernel-task-log'),
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11,
                    color: t.labelSecondary,
                  ),
                ),
              ),
            ),
          ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          children: [
            if (status.busy)
              OutlinedButton(
                key: const Key('kernel-task-cancel'),
                onPressed: _onCancel,
                child: const Text('取消'),
              ),
            TextButton(
              key: const Key('kernel-task-log-button'),
              onPressed: _onFullLog,
              child: const Text('查看完整日志'),
            ),
          ],
        ),
      ],
    );
  }
}
