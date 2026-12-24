// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。
/// 首次启动第 2 页兼「Linux 沙箱安装」独立页。
///
/// 流程（与原生 `SandboxManager` 的状态机逐阶段对应）：
///
/// ```
/// idle → downloading → extracting → preparing → ready_base
///                                                   ↓ (点开始安装)
///                                               installing → ready
/// ```
///
/// * 进入即 `status()`：已 `ready` → 直接完成态；否则发一次 `prepare()`
///   （幂等，下载/解压/apt 索引/版本目录全在原生后台线程，靠 600ms 轮询更新）。
/// * 准备完成后 `catalog()` 拉六个组件（python3 / git / curl / openssl /
///   ca-certificates / nano）的可用版本，逐行下拉可选「最新」或旧版。
/// * 「开始安装」把 `id → version`（空串 = 最新）交给 `startInstall`，随后
///   逐项显示等待安装 / 安装中… / 已完成 / 失败；失败给错误原文 + 重试。
/// * 全部完成（`status.ready`）后延迟约 600ms 回调 `onFinished` 一次（防重复），
///   独立使用（`onFinished == null`）则显示「完成」按钮返回上一页。
///
/// 文案与 key 是测试约定：`sandbox-install-title` / `-desc` / `-capability` /
/// `-prepare` / `-pkg-<id>` / `-version-<id>-<index>` / `-pkg-status-<id>` /
/// `-start` / `-skip` / `-cancel` / `-error` / `-retry` / `-done`。
library sandbox_install_screen;

import 'dart:async';

import 'package:flutter/material.dart';

import 'dsh_tokens.dart';
import 'sandbox_client.dart';

/// 目录还没拉回来时也要画出的六行（与原生 `SandboxManager.PACKAGES` 一致）。
const List<SandboxCatalogPackage> _kFallbackPackages = <SandboxCatalogPackage>[
  SandboxCatalogPackage(id: 'python3', title: 'Python 3'),
  SandboxCatalogPackage(id: 'git', title: 'Git'),
  SandboxCatalogPackage(id: 'curl', title: 'curl'),
  SandboxCatalogPackage(id: 'openssl', title: 'OpenSSL'),
  SandboxCatalogPackage(id: 'ca-certificates', title: 'CA 证书'),
  SandboxCatalogPackage(id: 'nano', title: 'Nano 编辑器'),
];

/// 失败态：phase 为 failed，或上次操作把原因写进 error 且当前不在忙。
/// 原生侧 `startInstall` 校验失败会保留 `ready_base`/`ready` 相位只写 error，
/// 不能只看 phase，否则「基础环境已就绪」会盖住真实错误。
bool _sandboxHasFailure(SandboxStatus s) =>
    s.failed || (s.error.isNotEmpty && !s.busy);

class SandboxInstallScreen extends StatefulWidget {
  /// 沙箱通道封装（测试注入假实现）。
  final SandboxClient sandboxClient;

  /// Page1 系统能力检测的结论原文（`无内核沙箱` / `已隔离` / 空）。
  final String capability;

  /// 全部安装完成后的回调（首次启动传入：写标记并进入主界面）。
  final VoidCallback? onFinished;

  /// 用户点「稍后再说」/跳过。null = 独立使用，改为返回上一页。
  final VoidCallback? onSkip;

  /// 完成后是否自动延迟回调 [onFinished]（默认 true）。
  final bool autoFinish;

  const SandboxInstallScreen({
    super.key,
    this.sandboxClient = const SandboxClient(),
    this.capability = '',
    this.onFinished,
    this.onSkip,
    this.autoFinish = true,
  });

  @override
  State<SandboxInstallScreen> createState() => _SandboxInstallScreenState();
}

class _SandboxInstallScreenState extends State<SandboxInstallScreen> {
  SandboxStatus? _status;

  /// 版本目录。null / 空 + `_catalogLoaded=false` 时六行显示禁用「加载中…」。
  List<SandboxCatalogPackage> _catalog = const <SandboxCatalogPackage>[];
  bool _catalogLoaded = false;
  bool _catalogLoading = false;
  bool _catalogFailed = false;

  /// 自动拉目录只尝试一次（失败由按钮显式重试，避免每轮轮询刷屏幕）。
  bool _catalogAttempted = false;

  /// 每个组件选中的版本：id → version，空串 = 最新。默认全为最新。
  final Map<String, String> _selections = <String, String>{};

  Timer? _poll;
  bool _polling = false;

  bool _preparing = false;
  bool _prepareRetrying = false;
  bool _starting = false;
  bool _cancelling = false;

  /// 已经点过「开始安装」：用来区分准备失败与安装失败（两者的错误 UI 不同）。
  bool _installRequested = false;

  bool _completed = false;

  Timer? _finishTimer;
  bool _finishedNotified = false;

  @override
  void initState() {
    super.initState();
    unawaited(_bootstrap());
  }

  @override
  void dispose() {
    _poll?.cancel();
    _poll = null;
    _finishTimer?.cancel();
    _finishTimer = null;
    super.dispose();
  }

  Future<SandboxStatus> _readStatus() async {
    try {
      return await widget.sandboxClient.status();
    } catch (_) {
      return SandboxStatus.unavailable;
    }
  }

  Future<void> _bootstrap() async {
    final status = await _readStatus();
    if (!mounted) return;
    setState(() => _status = status);
    if (status.ready) {
      _handleReady();
      return;
    }
    if (!status.available) return;
    await _prepare();
  }

  /// 发一次 `prepare()`（幂等）。返回状态决定后续：就绪 → 拉目录；在跑 → 轮询。
  Future<void> _prepare() async {
    if (_preparing) return;
    _preparing = true;
    SandboxStatus status;
    try {
      status = await widget.sandboxClient.prepare();
    } catch (_) {
      status = await _readStatus();
    } finally {
      _preparing = false;
    }
    if (!mounted) return;
    setState(() {
      _status = status;
      if (!status.ready && !status.prepared) _installRequested = false;
    });
    _applyStatus(status);
  }

  void _startPolling() {
    _poll ??= Timer.periodic(const Duration(milliseconds: 600), (_) {
      unawaited(_pollOnce());
    });
  }

  void _stopPolling() {
    _poll?.cancel();
    _poll = null;
  }

  Future<void> _pollOnce() async {
    if (_polling) return;
    _polling = true;
    try {
      final status = await _readStatus();
      if (!mounted) return;
      setState(() => _status = status);
      _applyStatus(status);
    } finally {
      _polling = false;
    }
  }

  /// 按状态推进轮询 / 目录加载 / 完成通知。
  void _applyStatus(SandboxStatus status) {
    if (status.ready) {
      _stopPolling();
      _handleReady();
      return;
    }
    if (status.busy) {
      _startPolling();
      return;
    }
    _stopPolling();
    if (status.failed || !status.available) return;
    if (status.prepared) {
      if (_installRequested && status.error.isEmpty) {
        // 取消之后回到选择态；上次遗留的安装请求标记要清掉。
        _installRequested = false;
      }
      unawaited(_loadCatalog());
    }
  }

  Future<void> _loadCatalog({bool retry = false}) async {
    if (_catalogLoaded || _catalogLoading) return;
    if (_catalogAttempted && !retry) return;
    _catalogAttempted = true;
    _catalogLoading = true;
    if (retry && mounted && _catalogFailed) {
      setState(() => _catalogFailed = false);
    }
    List<SandboxCatalogPackage> packages;
    try {
      packages = await widget.sandboxClient.catalog();
    } catch (_) {
      packages = const <SandboxCatalogPackage>[];
    }
    _catalogLoading = false;
    if (!mounted) return;
    if (packages.isEmpty) {
      setState(() => _catalogFailed = true);
      return;
    }
    setState(() {
      _catalog = packages;
      _catalogLoaded = true;
      _catalogFailed = false;
      for (final pkg in packages) {
        _selections.putIfAbsent(pkg.id, () => '');
      }
    });
  }

  Future<void> _retryPrepare() async {
    if (_prepareRetrying) return;
    setState(() {
      _prepareRetrying = true;
      _catalogAttempted = false;
      _catalogFailed = false;
      _catalogLoaded = false;
      _catalog = const <SandboxCatalogPackage>[];
      _installRequested = false;
    });
    try {
      await _prepare();
    } finally {
      if (mounted) setState(() => _prepareRetrying = false);
    }
  }

  Future<void> _startInstall() async {
    if (_starting) return;
    if (!_catalogLoaded || _catalog.isEmpty) return;
    final selections = <String, String>{};
    for (final pkg in _catalog) {
      selections[pkg.id] = (_selections[pkg.id] ?? '').trim();
    }
    setState(() {
      _starting = true;
      _installRequested = true;
    });
    SandboxStatus status;
    try {
      status = await widget.sandboxClient.startInstall(selections);
    } catch (_) {
      status = await _readStatus();
    }
    if (!mounted) return;
    setState(() {
      _starting = false;
      _status = status;
    });
    _applyStatus(status);
  }

  Future<void> _cancel() async {
    if (_cancelling) return;
    setState(() => _cancelling = true);
    SandboxStatus status;
    try {
      status = await widget.sandboxClient.cancel();
    } catch (_) {
      status = await _readStatus();
    }
    if (!mounted) return;
    setState(() {
      _cancelling = false;
      _status = status;
      if (!status.failed && !status.busy && status.error.isEmpty) {
        _installRequested = false;
      }
    });
    _applyStatus(status);
  }

  void _handleReady() {
    if (_completed) return;
    _stopPolling();
    if (mounted) setState(() => _completed = true);
    if (widget.onFinished == null) return;
    if (!widget.autoFinish) return;
    if (_finishTimer != null || _finishedNotified) return;
    _finishTimer = Timer(const Duration(milliseconds: 600), () {
      _finishTimer = null;
      if (!mounted || _finishedNotified) return;
      _finishedNotified = true;
      widget.onFinished!();
    });
  }

  void _skip() {
    _finishTimer?.cancel();
    _finishTimer = null;
    _stopPolling();
    if (widget.onSkip != null) {
      widget.onSkip!();
      return;
    }
    final nav = Navigator.of(context);
    if (nav.canPop()) nav.pop(false);
  }

  void _finishFromButton() {
    if (widget.onFinished != null) {
      if (_finishedNotified) return;
      _finishedNotified = true;
      widget.onFinished!();
      return;
    }
    final nav = Navigator.of(context);
    if (nav.canPop()) nav.pop(true);
  }

  bool get _canSkip =>
      widget.onSkip != null || Navigator.of(context).canPop();

  // ── 渲染 ──────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final bottom = _bottomSection(t);
    return Scaffold(
      backgroundColor: t.bgBase,
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 18, 20, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Linux 沙箱安装',
                      key: const Key('sandbox-install-title'),
                      style: TextStyle(
                        fontSize: 23,
                        fontWeight: FontWeight.w600,
                        height: 1.3,
                        color: t.labelPrimary,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '选择要安装的软件与版本，终端与 AI 命令将在 Debian 沙箱中运行。',
                      key: const Key('sandbox-install-desc'),
                      style: TextStyle(
                        fontSize: 13,
                        height: 1.5,
                        color: t.labelSecondary,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      _capabilityLabel(widget.capability),
                      key: const Key('sandbox-install-capability'),
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.5,
                        color: t.labelTertiary,
                      ),
                    ),
                    const SizedBox(height: 14),
                    if (_completed)
                      _doneCard(t)
                    else ...[
                      _prepareSection(t),
                      const SizedBox(height: 14),
                      if (_catalogFailed) _catalogError(t),
                      ..._packageRows(t),
                    ],
                  ],
                ),
              ),
            ),
            if (bottom != null) bottom,
          ],
        ),
      ),
    );
  }

  static String _capabilityLabel(String raw) {
    switch (raw) {
      case '':
        return '系统能力：已检测';
      case '无内核沙箱':
        return '系统能力：无内核沙箱 · 使用 PRoot 用户态沙箱';
      case '已隔离':
        return '系统能力：内核沙箱可用（Landlock）';
      default:
        return '系统能力：$raw';
    }
  }

  Widget _doneCard(DshTokens t) {
    return Container(
      key: const Key('sandbox-install-done'),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 22, 16, 22),
      decoration: BoxDecoration(
        color: t.bgLayer1,
        borderRadius: BorderRadius.circular(DshTokens.radiusMd),
        border: Border.all(color: t.borderL1, width: DshTokens.hairline),
      ),
      child: Column(
        children: [
          Icon(Icons.check_circle_rounded, size: 40, color: t.stateSuccess),
          const SizedBox(height: 10),
          Text(
            '安装完成',
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: t.labelPrimary,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '终端与 AI 命令现在运行在 Linux 沙箱中。',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 12,
              height: 1.5,
              color: t.labelSecondary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _boxed(DshTokens t, {required Key key, required Widget child}) {
    return Container(
      key: key,
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
      decoration: BoxDecoration(
        color: t.bgLayer1,
        borderRadius: BorderRadius.circular(DshTokens.radiusMd),
        border: Border.all(color: t.borderL1, width: DshTokens.hairline),
      ),
      child: child,
    );
  }

  Widget _prepareSection(DshTokens t) {
    final s = _status;
    // 通道不存在（桌面 / 测试）：不转圈、不重试。
    if (s != null && !s.available) {
      return _boxed(
        t,
        key: const Key('sandbox-install-prepare'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '当前平台不支持 Linux 沙箱',
              style: TextStyle(
                fontSize: 12,
                height: 1.5,
                color: t.labelSecondary,
              ),
            ),
            if (_canSkip)
              Align(
                alignment: Alignment.centerRight,
                child: _textButton(
                  t,
                  key: const Key('sandbox-install-skip'),
                  label: '稍后再说',
                  onPressed: _skip,
                ),
              ),
          ],
        ),
      );
    }
    // 失败态优先于 prepared / readyBase：即使基础环境曾就绪，也不能显示
    // 「Debian 基础环境已就绪」把错误盖住。
    final failed = s != null && _sandboxHasFailure(s);
    if (failed) {
      // 安装失败由底部错误卡统一展示，避免两处重复错误与重复「稍后再说」。
      if (_installRequested) return const SizedBox.shrink();
      return _boxed(
        t,
        key: const Key('sandbox-install-prepare'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              s.error.isEmpty ? '准备基础环境失败' : s.error,
              key: const Key('sandbox-install-prepare-error'),
              style: TextStyle(
                fontSize: 12,
                height: 1.5,
                color: t.stateError,
              ),
            ),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (_canSkip)
                  _textButton(
                    t,
                    key: const Key('sandbox-install-skip'),
                    label: '稍后再说',
                    onPressed: _prepareRetrying ? null : _skip,
                  ),
                const SizedBox(width: 4),
                _textButton(
                  t,
                  key: const Key('sandbox-install-prepare-retry'),
                  label: '重试',
                  onPressed: _prepareRetrying ? null : _retryPrepare,
                ),
              ],
            ),
          ],
        ),
      );
    }

    final prepared = s != null && (s.prepared || s.readyBase);
    if (prepared) {
      return _boxed(
        t,
        key: const Key('sandbox-install-prepare'),
        child: Row(
          children: [
            Icon(Icons.check_circle_rounded, size: 16, color: t.stateSuccess),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'Debian 基础环境已就绪',
                style: TextStyle(
                  fontSize: 12,
                  color: t.labelSecondary,
                ),
              ),
            ),
          ],
        ),
      );
    }

    final phase = s?.phase ?? 'downloading';
    final String heading;
    if (phase == 'extracting') {
      heading = '正在解压 Debian 基础环境…';
    } else if (phase == 'preparing') {
      heading = '正在更新软件源列表…';
    } else {
      heading = '正在准备 Debian 基础环境…';
    }
    final double? value =
        (phase == 'downloading' && (s?.progress ?? 0) > 0)
            ? (s!.progress / 100).clamp(0.0, 1.0).toDouble()
            : null;
    final String detail;
    if (phase == 'downloading') {
      detail = (s?.progress ?? 0) > 0 ? '正在下载 ${s!.progress}%' : '正在连接';
    } else if (phase == 'preparing') {
      detail = s?.detail ?? '';
    } else {
      detail = '';
    }
    return _boxed(
      t,
      key: const Key('sandbox-install-prepare'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            heading,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w500,
              color: t.labelPrimary,
            ),
          ),
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: value,
              minHeight: 4,
              backgroundColor: t.borderL1,
              valueColor: AlwaysStoppedAnimation<Color>(t.brandPrimary),
            ),
          ),
          if (detail.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              detail,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                color: t.labelTertiary,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _catalogError(DshTokens t) {
    return Container(
      key: const Key('sandbox-install-catalog-error'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      decoration: BoxDecoration(
        color: t.bgLayer1,
        borderRadius: BorderRadius.circular(DshTokens.radiusMd),
        border: Border.all(
            color: t.stateError.withOpacity(0.35), width: DshTokens.hairline),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              '加载软件版本列表失败',
              style: TextStyle(
                fontSize: 12,
                color: t.stateError,
              ),
            ),
          ),
          TextButton(
            key: const Key('sandbox-install-catalog-retry'),
            onPressed: () => unawaited(_loadCatalog(retry: true)),
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              minimumSize: const Size(0, 28),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: const Text('重试加载目录',
                style: TextStyle(fontSize: 12)),
          ),
        ],
      ),
    );
  }

  List<Widget> _packageRows(DshTokens t) {
    final packages = _catalogLoaded ? _catalog : _kFallbackPackages;
    final byId = <String, SandboxPackageProgress>{};
    for (final pkg in _status?.packages ?? const <SandboxPackageProgress>[]) {
      byId[pkg.id] = pkg;
    }
    final locked = _completed ||
        _starting ||
        _cancelling ||
        (_status?.busy ?? false);
    final out = <Widget>[];
    for (final pkg in packages) {
      final enabled = _catalogLoaded && !locked;
      final selected = _selections[pkg.id] ?? '';
      final label = !_catalogLoaded
          ? (_catalogFailed ? '未加载' : '加载中…')
          : _selectionLabel(pkg, selected);
      final status = _packageStatus(t, pkg, byId[pkg.id]);
      out.add(
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Icon(_packageIcon(pkg.id), size: 18, color: t.labelSecondary),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      pkg.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                        color: t.labelPrimary,
                      ),
                    ),
                    if (status != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: status,
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              _versionMenu(
                t,
                pkg,
                label: label,
                enabled: enabled,
              ),
            ],
          ),
        ),
      );
    }
    return out;
  }

  String _selectionLabel(SandboxCatalogPackage pkg, String selected) {
    if (selected.isNotEmpty) return selected;
    if (pkg.versions.isEmpty) return '最新（需更新目录）';
    return '最新（${pkg.versions.first}）';
  }

  Widget _versionMenu(
    DshTokens t,
    SandboxCatalogPackage pkg, {
    required String label,
    required bool enabled,
  }) {
    final versions = pkg.versions;
    return PopupMenuButton<String>(
      key: Key('sandbox-install-pkg-${pkg.id}'),
      enabled: enabled,
      tooltip: '',
      padding: EdgeInsets.zero,
      position: PopupMenuPosition.under,
      onSelected: (value) {
        setState(() => _selections[pkg.id] = value);
      },
      itemBuilder: (context) {
        final items = <PopupMenuEntry<String>>[
          PopupMenuItem<String>(
            key: Key('sandbox-install-version-${pkg.id}-0'),
            value: '',
            height: 36,
            child: Text(
              versions.isEmpty ? '最新' : '最新（${versions.first}）',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12),
            ),
          ),
        ];
        for (var i = 1; i < versions.length; i++) {
          items.add(
            PopupMenuItem<String>(
              key: Key('sandbox-install-version-${pkg.id}-$i'),
              value: versions[i],
              height: 36,
              child: Text(
                versions[i],
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12),
              ),
            ),
          );
        }
        return items;
      },
      child: Container(
        constraints: const BoxConstraints(maxWidth: 152),
        padding: const EdgeInsets.fromLTRB(8, 5, 4, 5),
        decoration: BoxDecoration(
          color: t.bgLayer1,
          borderRadius: BorderRadius.circular(DshTokens.radiusSm),
          border: Border.all(color: t.borderL2, width: DshTokens.hairline),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  color: enabled ? t.labelSecondary : t.labelTertiary,
                ),
              ),
            ),
            Icon(Icons.arrow_drop_down,
                size: 16,
                color: enabled ? t.labelSecondary : t.labelTertiary),
          ],
        ),
      ),
    );
  }

  Widget? _packageStatus(
    DshTokens t,
    SandboxCatalogPackage pkg,
    SandboxPackageProgress? prog,
  ) {
    final show = _installRequested || _completed;
    if (!show) return null;
    String phase;
    String detail = '';
    if (_completed) {
      phase = 'done';
    } else if (prog != null) {
      phase = prog.phase;
      detail = prog.detail;
    } else {
      phase = 'pending';
    }
    Widget? leading;
    String text;
    Color color;
    switch (phase) {
      case 'installing':
        leading = SizedBox(
          width: 10,
          height: 10,
          child: CircularProgressIndicator(
            strokeWidth: 1.5,
            valueColor: AlwaysStoppedAnimation<Color>(t.labelSecondary),
          ),
        );
        text = '安装中…';
        color = t.labelSecondary;
        break;
      case 'done':
        leading = Icon(Icons.check_rounded, size: 12, color: t.stateSuccess);
        text = '已完成';
        color = t.stateSuccess;
        break;
      case 'failed':
        leading = Icon(Icons.close_rounded, size: 12, color: t.stateError);
        text = '失败';
        color = t.stateError;
        break;
      default:
        leading = null;
        text = '等待安装';
        color = t.labelTertiary;
    }
    return Row(
      key: Key('sandbox-install-pkg-status-${pkg.id}'),
      mainAxisSize: MainAxisSize.min,
      children: [
        if (leading != null) ...[leading, const SizedBox(width: 4)],
        Flexible(
          child: Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11, color: color),
          ),
        ),
        if (detail.isNotEmpty && phase == 'installing') ...[
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              detail,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 10, color: t.labelTertiary),
            ),
          ),
        ],
      ],
    );
  }

  static IconData _packageIcon(String id) {
    switch (id) {
      case 'python3':
        return Icons.code_rounded;
      case 'git':
        return Icons.commit_rounded;
      case 'curl':
        return Icons.cloud_download_outlined;
      case 'openssl':
        return Icons.lock_outline_rounded;
      case 'ca-certificates':
        return Icons.verified_user_outlined;
      case 'nano':
        return Icons.edit_outlined;
      default:
        return Icons.extension_outlined;
    }
  }

  Widget? _bottomSection(DshTokens t) {
    if (_completed) {
      final showButton = widget.onFinished == null || !widget.autoFinish;
      if (!showButton) return null;
      return _bottomBox(
        t,
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _primaryButton(
              t,
              key: const Key('sandbox-install-finish'),
              label: '完成',
              onPressed: _finishFromButton,
            ),
          ],
        ),
      );
    }
    final s = _status;
    if (s == null) return null;
    if (!s.available) return null;
    final failed = _sandboxHasFailure(s);
    // 准备失败的错误原文与重试入口在 _prepareSection，底部不重复渲染。
    if (failed && !_installRequested) return null;

    final installFailed = failed && _installRequested;
    if (installFailed) {
      return _bottomBox(
        t,
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              key: const Key('sandbox-install-error'),
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
              decoration: BoxDecoration(
                color: t.bgLayer1,
                borderRadius: BorderRadius.circular(DshTokens.radiusMd),
                border: Border.all(
                    color: t.stateError.withOpacity(0.35),
                    width: DshTokens.hairline),
              ),
              child: Text(
                s.error.isEmpty ? '安装失败' : s.error,
                style: TextStyle(
                  fontSize: 12,
                  height: 1.5,
                  color: t.stateError,
                ),
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                if (_canSkip)
                  _textButton(
                    t,
                    key: const Key('sandbox-install-skip'),
                    label: '稍后再说',
                    onPressed: _starting ? null : _skip,
                  ),
                const SizedBox(width: 8),
                Expanded(
                  child: _primaryButton(
                    t,
                    key: const Key('sandbox-install-retry'),
                    label: '重试',
                    onPressed: _starting ? null : _startInstall,
                  ),
                ),
              ],
            ),
          ],
        ),
      );
    }

    if (s.phase == 'installing') {
      return _bottomBox(
        t,
        Row(
          children: [
            Expanded(
              child: _primaryButton(
                t,
                key: const Key('sandbox-install-start'),
                label: '正在安装…',
                onPressed: null,
              ),
            ),
            const SizedBox(width: 8),
            _textButton(
              t,
              key: const Key('sandbox-install-cancel'),
              label: '取消',
              onPressed: _cancelling ? null : _cancel,
            ),
          ],
        ),
      );
    }

    final prepared = s.prepared || s.readyBase;
    if (prepared && !s.busy) {
      return _bottomBox(
        t,
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _primaryButton(
              t,
              key: const Key('sandbox-install-start'),
              label: '开始安装',
              onPressed: (_catalogLoaded && !_starting && !_cancelling)
                  ? _startInstall
                  : null,
            ),
            if (_canSkip) ...[
              const SizedBox(height: 4),
              _textButton(
                t,
                key: const Key('sandbox-install-skip'),
                label: '稍后再说',
                onPressed: _skip,
              ),
            ],
          ],
        ),
      );
    }
    return null;
  }

  Widget _bottomBox(DshTokens t, Widget child) {
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: t.bgBase,
        border: Border(
          top: BorderSide(color: t.borderL1, width: DshTokens.hairline),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(20, 10, 20, 14),
      child: child,
    );
  }

  Widget _primaryButton(
    DshTokens t, {
    required Key key,
    required String label,
    VoidCallback? onPressed,
  }) {
    return SizedBox(
      width: double.infinity,
      height: 46,
      child: Opacity(
        opacity: onPressed == null ? 0.45 : 1,
        child: Material(
          color: t.primaryFill,
          borderRadius: BorderRadius.circular(DshTokens.radiusMd),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: key,
            onTap: onPressed,
            child: Center(
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: t.onPrimary,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _textButton(
    DshTokens t, {
    required Key key,
    required String label,
    VoidCallback? onPressed,
  }) {
    return TextButton(
      key: key,
      onPressed: onPressed,
      style: TextButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 10),
        minimumSize: const Size(0, 32),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      child: Text(
        label,
        style: TextStyle(fontSize: 12, color: t.labelSecondary),
      ),
    );
  }
}
