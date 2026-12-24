// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show FontFeature;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'app_info.dart';
import 'boot_progress.dart';
import 'dsh_tokens.dart';
import 'host_boot.dart';
import 'icu_data_client.dart';
import 'sandbox_client.dart';
import 'sandbox_install_screen.dart';
import 'settings_prefs.dart';
import 'unix_bridge.dart';

/// 启动加载页（首次启动两页流程的 Page1）。
///
/// **两种形态，由"这次是不是首次启动设置"决定**：
///
///   * 首次启动（运行时加载清单 / Page1）：
///       - 首次安装 / APK 升级后（`HostBootstrap.needsUnpack == true`，判断在
///         原生侧 `RuntimeUnpacker.needsUnpack`）：要展开 16 453 个文件，
///         30-40 秒；
///       - 升级后首次启动（`SettingsKeys.firstRunSetupDone` 还没写过）且这台
///         设备支持 Linux 沙箱。
///     显示运行时清单：九步里除「检测系统能力」外的八步逐项打勾（能力结论
///     存下来交给 Page2 显示），并在 ICU 通道可用时末尾追加「下载完整语言数据」
///     一行（首次启动默认自动下载，失败只警告不阻塞）。
///   * 日常启动：一两秒。只显示品牌与一行状态，不做进度条。给每天开十次的人
///     摆一张清单，反而像卡住了。
///
/// 快照完成（或桥接后 60 秒兜底，失败不进入）后的分流（见
/// [_BootScreenState._finishBootSetup]）：首次启动未完成 + 设备支持沙箱 +
/// 沙箱未就绪 → Page2（`SandboxInstallScreen`）；否则首次启动补写
/// `SettingsKeys.firstRunSetupDone` 后进入主界面；老用户直接进入（不自动弹
/// Page2）。
///
/// 数据来源都是原生侧已有的通道，没有为这个页面新增协议：
///   * `HostBootstrap.readLog()`   —— harness.log（轮询只要尾部 16 KB，下载要全文）
///   * `HostBootstrap.readStatus()` —— status.json（解包 done/total 的兜底）
///   * `SandboxClient.status()` / `install()` —— Linux 沙箱状态与安装
///   * `SettingsStore` —— `onboarding.firstRunSetupDone` 标记
/// 失败时还有第三个出口：`HostBootstrap.saveLog()` 把日志（或日志为空时的诊断
/// 文本）写进「下载」，见 [_BootScreenState._downloadLog]。
class BootScreen extends StatefulWidget {
  /// 桥是否已建立。加载页只读它，不负责连接。
  final ValueListenable<UnixHarnessBridge?> host;

  /// 判定完成后调用。由外层把主界面换上来，这一页随即被卸载。
  final VoidCallback onEnter;

  /// 偏好存储（`onboarding.firstRunSetupDone`）。null = 现造一个（走
  /// `ai.dsh/host` 的 `paths`）；测试可注入 `SettingsStore(persist: false)`。
  final SettingsStore? store;

  /// Linux 沙箱的通道封装。测试注入假实现即可断言状态与第 2 页流转。
  final SandboxClient sandboxClient;

  /// 「完整国际化数据」的通道封装（首次启动自动下载，测试注入假实现）。
  final IcuDataClient icuClient;

  const BootScreen({
    super.key,
    required this.host,
    required this.onEnter,
    this.store,
    this.sandboxClient = const SandboxClient(),
    this.icuClient = const IcuDataClient(),
  });

  @override
  State<BootScreen> createState() => _BootScreenState();
}

class _BootScreenState extends State<BootScreen> {
  Timer? _timer;
  bool _busy = false;
  bool _entering = false;

  /// 「下载日志」正在进行：按钮置灰 + 转圈，挡掉连点造成的多份文件。
  bool _savingLog = false;

  /// 偏好存储：读 / 写 `onboarding.firstRunSetupDone`。
  late final SettingsStore _store = widget.store ?? SettingsStore();

  /// null = 还没问到。问到 false 就是快速启动，永远不进清单模式 ——
  /// 这样界面不会先闪一下清单再切走。
  bool? _needsUnpack;

  /// 这次启动时 `onboarding.firstRunSetupDone` 还没写过（升级后首次启动 /
  /// 新装）。写标记的时机在进入主界面（或沙箱失败点「稍后再说」）。
  bool _firstRunPending = false;

  /// 初始化读到沙箱在设备上可用（`available == true`）。**锁定**这个事实：
  /// 之后沙箱状态即使中途变成 unavailable，也不能把 `_setupMode` 翻回日常形态
  /// （见 [_sandboxCanEnter] 的不卡死处理）。
  bool _sandboxAvailableAtStart = false;

  /// Linux 沙箱的当前快照（设置页之外的第二处状态显示）。
  SandboxStatus _sandbox = SandboxStatus.unavailable;

  /// 是否已经切到首次启动第 2 页（Linux 沙箱安装）。
  bool _showSandboxPage = false;

  /// Page1 系统能力检测的结论原文（`无内核沙箱` / `已隔离`），交给第 2 页显示。
  String _capability = '';

  /// 完整国际化数据的当前状态（Page1 清单末尾一行）。默认 unavailable = 隐藏。
  IcuStatus _icu = IcuStatus.unavailable;

  /// 本次启动是否已经自动触发过 `icuInstall()`（失败不自动无限重试）。
  bool _icuAttempted = false;

  /// 正在做「收尾写标记 → 进入主界面」，防止重复触发。
  bool _finishing = false;

  String _rawStatus = '';
  BootSnapshot _snapshot = const BootSnapshot(
    steps: [],
    progress: null,
    error: '',
    bridgeConnected: false,
  );

  /// 桥连上但迟迟等不到 `dsh attached` 的兜底计时（只在首次启动清单模式下有意义）。
  DateTime? _bridgeSince;

  final DateTime _startedAt = DateTime.now();

  /// 本次是否走「首次启动清单」形态（Page1）：
  ///
  ///   * 要解包（首次安装 / APK 升级）→ 完整清单；
  ///   * `firstRunSetupDone` 没写过 且 设备支持 Linux 沙箱 → 完整清单（完成后
  ///     再进 Page2 安装 Linux 沙箱）；
  ///   * 其余日常启动 → slim splash，桥一通就进主界面。
  ///
  /// 判定未完成（[_needsUnpack] 为 null）时按 false 处理：首帧仍是 slim splash，
  /// 读完三项事实（needsUnpack / firstRunSetupDone / sandboxStatus）再定形态。
  bool get _setupMode =>
      _needsUnpack != null &&
      (_needsUnpack == true || (_firstRunPending && _sandboxAvailableAtStart));

  @override
  void initState() {
    super.initState();
    widget.host.addListener(_onBridgeChanged);
    if (widget.host.value != null) _bridgeSince = DateTime.now();
    unawaited(_initSetup());
    unawaited(_tick());
    _timer =
        Timer.periodic(const Duration(seconds: 1), (_) => unawaited(_tick()));
  }

  @override
  void dispose() {
    widget.host.removeListener(_onBridgeChanged);
    _timer?.cancel();
    super.dispose();
  }

  /// 初始化读三项事实：要不要解包（原生侧）、`firstRunSetupDone`（偏好）、
  /// Linux 沙箱状态（原生侧）。读完之前首帧保持 slim splash（`_needsUnpack`
  /// 还是 null），读完才决定形态并处理"已经很早就有桥"的快速启动。
  Future<void> _initSetup() async {
    final needsFuture = HostBootstrap.needsUnpack();
    final sandboxFuture = _readSandboxStatus();
    final loadFuture = _store.load();

    final needs = await needsFuture;
    final sandbox = await sandboxFuture;
    await loadFuture;
    if (!mounted) return;

    // 问不到（桌面 / 测试）就按"要解包"处理：多显示一张清单无害，白屏有。
    final needsUnpack = needs ?? true;
    final firstRunPending = !_store.boolOf(SettingsKeys.firstRunSetupDone);

    setState(() {
      _needsUnpack = needsUnpack;
      _firstRunPending = firstRunPending;
      _sandbox = sandbox;
      _sandboxAvailableAtStart = sandbox.available;
    });

    if (_setupMode) {
      // 首次启动清单（Page1）：开始轮询完整国际化数据的默认下载。
      unawaited(_refreshIcu());
    } else if (widget.host.value != null) {
      // 快速启动：不依赖日志，桥一通就进。
      _enterWhenReady();
    }
  }

  Future<SandboxStatus> _readSandboxStatus() async {
    try {
      return await widget.sandboxClient.status();
    } catch (_) {
      return SandboxStatus.unavailable;
    }
  }

  /// 读完整国际化数据状态；通道异常按 unavailable 处理（那一行隐藏）。
  Future<IcuStatus> _readIcuStatus() async {
    try {
      return await widget.icuClient.read();
    } catch (_) {
      return IcuStatus.unavailable;
    }
  }

  /// Page1 每次轮询刷新 ICU 状态，并按需自动触发一次下载。
  Future<void> _refreshIcu() async {
    if (_entering || _showSandboxPage) return;
    final status = await _readIcuStatus();
    if (!mounted || _entering || _showSandboxPage) return;
    setState(() => _icu = status);
    _maybeStartIcu();
  }

  /// 首次启动默认自动下载一次完整国际化数据（`available && !valid && !busy`）。
  /// 本次启动只自动发一次：失败后不自动无限重试，设置页可手动重试。
  void _maybeStartIcu() {
    if (_icuAttempted || _entering || _showSandboxPage || !_setupMode) return;
    final s = _icu;
    if (!s.available || s.valid || s.busy) return;
    _icuAttempted = true;
    unawaited(_fireIcuInstall());
  }

  Future<void> _fireIcuInstall() async {
    IcuStatus status;
    try {
      status = await widget.icuClient.install();
    } catch (_) {
      return;
    }
    if (!mounted) return;
    setState(() => _icu = status);
    _maybeStartIcu();
  }

  /// 快速启动（不走清单）：首次启动未写标记时顺手补写并进入。
  void _enterWhenReady() {
    if (_firstRunPending) {
      unawaited(_completeSetupAndEnter());
      return;
    }
    _enter();
  }

  /// 首次启动清单完成：写 `firstRunSetupDone` → 落盘 → 进入主界面。
  ///
  /// 落盘失败不阻塞进入：内存里的标记已经写了，本次会话不会再当作首次启动。
  Future<void> _completeSetupAndEnter() async {
    if (_finishing || _entering) return;
    _finishing = true;
    try {
      _store.putBool(SettingsKeys.firstRunSetupDone, true);
      try {
        await _store.flush();
      } catch (_) {
        // 落盘失败不该把用户扣在启动页。
      }
      if (!mounted) return;
      _enter();
    } finally {
      _finishing = false;
    }
  }

  void _onBridgeChanged() {
    if (widget.host.value != null) {
      _bridgeSince ??= DateTime.now();
      // 只有「已判定不是首次启动清单形态」才桥一通就进；首次启动清单要等
      // 解包 / 沙箱都完成，由 [_tick] 判定（见 _setupMode 的说明）。
      if (_needsUnpack == false && !_setupMode) {
        _enterWhenReady();
        return;
      }
      unawaited(_tick());
    }
  }

  Future<void> _tick() async {
    // 上一次读还没回来就跳过这一秒：慢设备上 channel 排队比刷新更重要。
    if (_busy || _entering || _showSandboxPage) return;
    _busy = true;
    try {
      final log = await HostBootstrap.readLog();
      final status = await HostBootstrap.readStatus();
      if (!mounted) return;

      final snapshot = parseBoot(
        log: log,
        bridgeConnected: widget.host.value != null,
        status: status,
        rawStatus: HostBootstrap.status.value,
      );

      // Page1 不再显示「检测系统能力」行，但把它的结论留给第 2 页显示。
      final probe = snapshot.steps.where((s) => s.id == 'probe').toList();
      final capability = probe.isEmpty ? '' : probe.first.detail;

      setState(() {
        _snapshot = snapshot;
        _rawStatus = HostBootstrap.status.value;
        _capability = capability;
      });

      // 三项事实还没读完：只更新快照，不判定形态也不进入。
      if (_needsUnpack == null) return;

      if (_setupMode) {
        // 完整清单（Page1）：同频轮询 ICU 默认下载的进度。
        await _refreshIcu();
        if (_entering || _showSandboxPage) return;

        if (snapshot.finished) {
          _finishBootSetup();
          return;
        }
        // 启动失败不进入（走 _FailurePanel），也不切到 Page2。
        if (snapshot.failed) return;

        // 兜底：桥通了、没报错、但 60 秒都没等到装配完成的信号（旧 runtime
        // 不打 `plugins {…}`）。同样按快照完成处理：该进 Page2 就进，否则进主界面。
        final since = _bridgeSince;
        if (since != null &&
            DateTime.now().difference(since) > const Duration(seconds: 60)) {
          _finishBootSetup();
        }
        return;
      }

      // 日常启动（快速启动）：不解析清单，桥连上就走。但也不能永远停在
      // "正在启动"—— 服务崩了、或者被系统回收，15 秒后切到清单页，那里有
      // 失败原因和日志。
      if (widget.host.value != null) {
        _enterWhenReady();
      } else if (DateTime.now().difference(_startedAt) >
          const Duration(seconds: 15)) {
        setState(() {
          _needsUnpack = true;
          _firstRunPending = false;
        });
      }
    } finally {
      _busy = false;
    }
  }

  /// Page1 启动快照完成后的分流：
  ///   * 首次启动未完成 + 设备支持沙箱 + 沙箱未就绪 → 第 2 页（Linux 沙箱安装）；
  ///   * 首次启动未完成但无需/无法装沙箱 → 写标记后直接进主界面；
  ///   * 老用户/已设置过 → 直接进主界面（即便 needsUnpack=true 也不弹第 2 页）。
  void _finishBootSetup() {
    if (_entering || _showSandboxPage || _finishing) return;
    if (_firstRunPending && _sandbox.available && !_sandbox.ready) {
      _timer?.cancel();
      _timer = null;
      setState(() => _showSandboxPage = true);
      return;
    }
    if (_firstRunPending) {
      unawaited(_completeSetupAndEnter());
      return;
    }
    _enter();
  }

  /// 停顿一拍再切：清单刚打满勾就闪走，用户看不到"全部完成"。
  /// 快速启动不停顿 —— 那一秒本来就不该让人等。
  void _enter() {
    if (_entering) return;
    _entering = true;
    _timer?.cancel();
    final delay =
        _setupMode ? const Duration(milliseconds: 700) : Duration.zero;
    Future<void>.delayed(delay, () {
      if (mounted) widget.onEnter();
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_showSandboxPage) {
      return SandboxInstallScreen(
        sandboxClient: widget.sandboxClient,
        capability: _capability,
        onFinished: _completeSetupAndEnter,
        onSkip: _completeSetupAndEnter,
      );
    }
    final t = DshTokens.of(context);
    // 分段规则见 [bootStatusLine]：解包给真实进度，装配给 Loading plugins...，
    // 失败保留中文原文。`_needsUnpack` 仍是 null（还没问到）时按"要解包"处理。
    final status = bootStatusLine(
      snapshot: _snapshot,
      rawStatus: _rawStatus,
      needsUnpack: _needsUnpack != false,
    );
    if (!_setupMode) return _SlimSplash(t: t, status: status);

    final steps = _displaySteps;
    final ratio = _overall(_snapshot);

    return Scaffold(
      backgroundColor: t.bgBase,
      body: SafeArea(
        // 平板横屏时 `maxWidth: 460` 的列会被 SingleChildScrollView 顶到左边，
        // 看着像"整块偏左"。宽度先算出来，再交给 Center —— 小屏仍占满可用宽。
        child: LayoutBuilder(
          builder: (context, box) {
            final width = math.min(box.maxWidth - 56, 460.0);
            return SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 24),
              // 内容比屏幕矮时垂直居中，比屏幕高时可滚动。直接给 Center 是没用的
              // —— scroll view 的 child 高度不受限，Center 只会缩到内容高。
              child: ConstrainedBox(
                constraints:
                    BoxConstraints(minHeight: math.max(0, box.maxHeight - 48)),
                child: Center(
                  child: SizedBox(
                    width: width,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _Brand(t: t, failed: _snapshot.failed, status: status),
                        const SizedBox(height: 30),
                        _ProgressBar(
                            t: t,
                            value: ratio,
                            label: '${(ratio * 100).round()}%'),
                        const SizedBox(height: 22),
                        if (steps.isNotEmpty) _Checklist(t: t, steps: steps),
                        if (_snapshot.failed) ...[
                          const SizedBox(height: 18),
                          _FailurePanel(
                            t: t,
                            error: _snapshot.error.isEmpty
                                ? '启动失败'
                                : _snapshot.error,
                            saving: _savingLog,
                            onDownloadLog: _downloadLog,
                          ),
                        ],
                        const SizedBox(height: 18),
                        Text(
                          _rawStatus,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: DshTokens.fontMicro,
                              color: t.labelTertiary),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  /// 失败时的日志出口：把日志**写到用户能拿到的目录**，而不是在界面上开一个
  /// 只会显示几行的浮层。
  ///
  /// 为什么改：0.1.22 上点「查看日志」什么都不会发生 —— 那时把日志尾巴塞进
  /// 底部浮层，而失败发生在运行时写出第一行之前（起 Node 时 `MODULE_NOT_FOUND`），
  /// 尾巴是空的，浮层里就只有一行标题，看起来像按钮坏了。用户要的是「把日志
  /// 拿出来发给你们」，那就直接落盘并告诉他落在哪。
  ///
  /// 日志为空时**不保存空文件**：改为拼一段诊断文本（九步状态 + 原始 status +
  /// 错误），让用户手里的文件一定带信息。文件名与落点都由原生侧决定（Android
  /// 10+ 走 MediaStore 写 `下载/DSH Android/`），Dart 只显示原生返回的路径。
  Future<void> _downloadLog() async {
    if (_savingLog) return; // 连点会生成好几份文件
    setState(() => _savingLog = true);
    try {
      final log = await HostBootstrap.readLog(maxChars: 0);
      final text = log.trim().isEmpty
          ? buildBootDiagnostics(
              snapshot: _snapshot,
              rawStatus: _rawStatus,
              now: DateTime.now(),
            )
          : log;
      final saved = await HostBootstrap.saveLog(text: text, name: logFileName());
      if (!mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      if (messenger == null) return;
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(
          content: Text(saved.ok
              ? '日志已保存到 ${saved.path}'
              : '保存失败：${saved.error}'),
          duration: const Duration(seconds: 6),
        ));
    } finally {
      if (mounted) setState(() => _savingLog = false);
    }
  }

  /// 清单里展示的步骤：九步里的八步（去掉「检测系统能力」——结论挪到第 2 页
  /// 显示）+ 首次启动形态下的「下载完整语言数据」（仅 ICU 通道可用时）。
  List<BootStep> get _displaySteps {
    final out = <BootStep>[
      for (final s in _snapshot.steps)
        if (s.id != 'probe') s,
    ];
    if (_setupMode && _icu.available) out.add(_icuStep());
    return out;
  }

  /// ICU 这一行：状态映射见各分支（downloading → 下载中 xx%；extracting →
  /// 解包中；verifying → 校验中；valid → 已就绪；failed → warning 不阻塞）。
  BootStep _icuStep() {
    final s = _icu;
    final BootPhase phase;
    final String detail;
    if (s.busy) {
      phase = BootPhase.running;
      if (s.phase == 'downloading') {
        detail = s.progress > 0 ? '下载中 ${s.progress}%' : '正在连接';
      } else if (s.phase == 'extracting') {
        detail = '解包中';
      } else {
        detail = '校验中';
      }
    } else if (s.failed) {
      phase = BootPhase.warning;
      detail = '稍后可在设置重试';
    } else if (s.valid && s.installed) {
      phase = BootPhase.done;
      detail = '已就绪（重启后生效）';
    } else {
      phase = BootPhase.running;
      detail = '准备下载';
    }
    return BootStep(
      id: 'icu',
      title: '下载完整语言数据',
      phase: phase,
      detail: detail,
    );
  }

  /// 解包占整体一半：它是最长的一段（冷启动 30-40 秒），如果按"九步里完成
  /// 一步"算，进度条会在 11% 上停半分钟，比没有进度还难受。
  static double _overall(BootSnapshot s) {
    if (s.steps.isEmpty) return s.progress ?? 0;
    final unpack = s.stepById('unpack');
    final unpackDone =
        unpack.phase == BootPhase.done || unpack.phase == BootPhase.warning;
    final rest = s.steps.length - 1;
    final restDone = s.doneCount - (unpackDone ? 1 : 0);
    final unpackPart = unpackDone ? 0.5 : (s.progress ?? 0) * 0.5;
    final value = unpackPart + (rest <= 0 ? 0 : 0.5 * restDone / rest);
    return value.clamp(0.0, 1.0);
  }
}

/// 启动页状态行里"装配阶段"那句，与桌面客户端一致。
const String kLoadingPlugins = 'Loading plugins...';

/// 两位补零。Dart 2.17 没有 `NumberFormat`，标准库的 padLeft 就够。
String _two(int v) => v.toString().padLeft(2, '0');

/// `2026-11-24 10:22:43`（**设备本地时区**，不用 UTC：用户要对上「文件」App
/// 里的时间，也要对上这份文件名）。
String _localStamp(DateTime t) =>
    '${t.year}-${_two(t.month)}-${_two(t.day)} '
    '${_two(t.hour)}:${_two(t.minute)}:${_two(t.second)}';

/// 日志文件名：`dsh-log-yyyyMMdd-HHmmss.txt`。
///
/// 时间戳在 Dart 侧算、在原生侧还会再兜一层（原生拿到空名或没有扩展名时自己
/// 按同样的格式生成），因为「重名不覆盖」的判定只能在真正落盘的那一侧做。
String logFileName([DateTime? at]) {
  final t = at ?? DateTime.now();
  return 'dsh-log-${t.year}${_two(t.month)}${_two(t.day)}'
      '-${_two(t.hour)}${_two(t.minute)}${_two(t.second)}.txt';
}

/// 把阶段名固定成英文短词，方便在工单里 grep（UI 文案会改，这些不会）。
const Map<BootPhase, String> _phaseNames = <BootPhase, String>{
  BootPhase.pending: 'pending',
  BootPhase.running: 'running',
  BootPhase.done: 'done',
  BootPhase.warning: 'warning',
  BootPhase.failed: 'failed',
};

/// 日志为空时保存的那份文本。
///
/// **为什么需要它**：0.1.22 的失败点在「启动 Node 运行时」——运行时在写出第一行
/// 日志之前就死了（`ERR_MODULE_NOT_FOUND`），所以 `harness.log` 是空的。空文件
/// 对排障毫无价值，而「保存了一份空文件」还会让用户以为日志真的什么都没有。
/// 这份文本替代它：九步状态、原始 status、错误原文，都是那一刻 UI 真的看到过的
/// 事实，不是猜的。
String buildBootDiagnostics({
  required BootSnapshot snapshot,
  required String rawStatus,
  required DateTime now,
  String version = appVersion,
}) {
  final out = <String>[
    'dsh-android 启动诊断',
    '生成时间：${_localStamp(now)}（设备本地时区）',
    '版本：$version',
    '',
    '—— 为什么是这份文本 ——',
    'harness.log 为空：运行时在写出第一行之前就失败了。',
    '下面是启动页当时看到的全部状态，请连同本文件一起反馈。',
    '',
    '—— 九步状态 ——',
  ];
  if (snapshot.steps.isEmpty) {
    out.add('（还没读到任何一步 —— 首帧就失败了）');
  } else {
    for (final s in snapshot.steps) {
      final detail = s.detail.isEmpty ? '' : '  ${s.detail}';
      out.add('${s.id.padRight(9)}${(_phaseNames[s.phase] ?? 'unknown').padRight(9)}'
          '${s.title}$detail');
    }
  }
  out
    ..add('')
    ..add('—— 解包进度 ——')
    ..add(snapshot.progress == null
        ? '未知（没有 done/total）'
        : '${(snapshot.progress! * 100).round()}%')
    ..add('')
    ..add('—— 原始 status（HostBootstrap.status） ——')
    ..add(rawStatus.isEmpty ? '（空）' : rawStatus)
    ..add('')
    ..add('—— 错误 ——')
    ..add(snapshot.error.isEmpty ? '（没有捕获到错误文本）' : snapshot.error)
    ..add('')
    ..add('—— 界面连接 ——')
    ..add(snapshot.bridgeConnected ? '已连接' : '未连接')
    ..add('');
  return out.join('\n');
}

/// 启动页那一行状态。
///
/// **分成三段，不能一刀切**：
///
///  1. **解包中**（`unpack` 步骤还在 pending/running，或原生侧 status 写着
///     `unpacking`）—— 保留真实进度，形如 `正在解压运行时 (8400/16433)`。
///     这一段在真机上要跑几十秒，写死 `Loading plugins...` 会让用户以为卡住。
///  2. **解包完成 → 连上界面之前**（起 Node、加载原生绑定、准备语言数据、
///     装配插件）—— 上游写的就是 `Loading plugins...`，跟着写。
///  3. **失败** —— 保留中文错误原文，不改成英文。
///
/// [rawStatus] 是原生侧/宿主的状态字符串（`HostBootstrap.status`）：解包阶段
/// 它本身就是"正在解压运行时 (8400/16433)"，直接用它比在 Dart 侧重新拼更准。
String bootStatusLine({
  required BootSnapshot snapshot,
  required String rawStatus,
  required bool needsUnpack,
}) {
  if (snapshot.failed) return rawStatus.isEmpty ? '启动失败' : rawStatus;
  if (unpackPhase(snapshot, needsUnpack)) {
    return rawStatus.isEmpty ? kLoadingPlugins : rawStatus;
  }
  return kLoadingPlugins;
}

/// 这次启动的解包阶段是否还没走完。
///
/// [needsUnpack] 为 false 表示这次启动根本不解包（装好之后的日常启动）。这时候
/// 光看 `unpack` 步骤会判错，而且**两种时刻错法还不一样**：
///
///   * 第一份日志还没读到的首帧，九步全 pending —— 按"unpack 还在 pending"会
///     把原生状态原文当成解包进度显示出来；
///   * 之后任何一步有了状态，`parseBoot` 的顺序流水线（`boot_progress.dart:282`）
///     就会把 unpack 回填成 done —— 这时同样的判断又变成"已经解包完了"。
///
/// 同一件事有两种形态，只有 needsUnpack 这个外部事实能一句话定下来。
bool unpackPhase(BootSnapshot snapshot, bool needsUnpack) {
  if (!needsUnpack) return false;
  // `steps` 为空**不是** `parseBoot` 的产物（它恒返回九步骨架），而是
  // `_BootScreenState` 的首帧：`const BootSnapshot(steps: [])`，此时 `_tick()`
  // 还没回来。这一段不能删 —— 去掉它，下面的 `firstWhere` 在空列表上会执行
  // `orElse: steps.first` 并抛 StateError，首帧就崩在 build 里。按"在解包"处理
  // 也正是首帧该有的表现：那时还不知道要不要解包，别把进度盖掉。
  if (snapshot.steps.isEmpty) return true;
  final unpack = snapshot.steps.firstWhere(
    (s) => s.id == 'unpack',
    orElse: () => snapshot.steps.first,
  );
  return unpack.phase == BootPhase.pending || unpack.phase == BootPhase.running;
}

/// 字标规格。桌面版启动画面里 wordmark 与页面标题同源，参数固定：
/// 16px / 行高 24 / 600 字重 / 字距 .08em。
TextStyle _wordmarkStyle(Color color) => TextStyle(
      fontSize: 16,
      height: 24 / 16,
      fontWeight: FontWeight.w600,
      letterSpacing: 16 * 0.08,
      color: color,
    );

/// 平时的启动态：逐项对齐桌面版 web 的 boot 画面。
///
/// 参数全部来自 `@deepseek-ai/dsh-web-frontend/dist/assets/index-*.css` 的
/// `_boot_u7vgf_*` 规则，不做"移动端放大"这种自作主张：
///
/// | 元素 | 原样式 |
/// |---|---|
/// | wordmark | 16px / lh 24 / 600 / letter-spacing .08em / label-primary |
/// | spinner  | 20×20 / 2px 环 / 弧 72° / .8s linear 无限旋转 / brand-primary |
/// | hint     | 12px / lh 18 / label-tertiary |
/// | 间距      | card 是 column + gap 16px |
///
/// 唯一与桌面不同的一处：状态行（hint）按 [bootStatusLine] 分段 —— 解包阶段
/// 给真实进度，装配阶段才是桌面那句 `Loading plugins...`。桌面不显示解包进度
/// 是因为它没有这一段几十秒的解压。
class _SlimSplash extends StatelessWidget {
  final DshTokens t;
  final String status;

  const _SlimSplash({required this.t, required this.status});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: t.bgBase,
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('HARNESS ANDROID', style: _wordmarkStyle(t.labelPrimary)),
            const SizedBox(height: 16),
            _SplashSpinner(track: t.borderL2, arc: t.brandPrimary),
            const SizedBox(height: 16),
            SizedBox(
              height: 18,
              child: Text(
                status,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12,
                  height: 18 / 12,
                  color: t.labelTertiary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 桌面版的转圈：一圈 2px 的轨道，上面顶着 72° 的亮弧，0.8 秒一圈。
///
/// 没有用 `CircularProgressIndicator` —— 它只有弧、没有轨道，转起来像一段
/// 孤立的线在飘。桌面版是 `border` 画轨道 + `conic-gradient` 画弧再拿
/// `mask` 挖空中心，这里用两条 drawArc 等价实现。
class _SplashSpinner extends StatefulWidget {
  final Color track;
  final Color arc;
  final double size;
  final double stroke;

  const _SplashSpinner({
    required this.track,
    required this.arc,
    this.size = 20,
    this.stroke = 2,
  });

  @override
  State<_SplashSpinner> createState() => _SplashSpinnerState();
}

class _SplashSpinnerState extends State<_SplashSpinner>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 800),
  )..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: AnimatedBuilder(
        animation: _c,
        builder: (context, _) => CustomPaint(
          painter: _SpinnerPainter(
            turn: _c.value,
            track: widget.track,
            arc: widget.arc,
            stroke: widget.stroke,
          ),
        ),
      ),
    );
  }
}

class _SpinnerPainter extends CustomPainter {
  final double turn;
  final Color track;
  final Color arc;
  final double stroke;

  static const double _sweep = 72 * math.pi / 180;

  _SpinnerPainter({
    required this.turn,
    required this.track,
    required this.arc,
    this.stroke = 2,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = (size.shortestSide - stroke) / 2;

    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..color = track,
    );

    // CSS 的 conic-gradient 端点是竖直切面，不是圆头，所以不给 strokeCap。
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius),
      turn * 2 * math.pi - math.pi / 2,
      _sweep,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..color = arc,
    );
  }

  @override
  bool shouldRepaint(_SpinnerPainter old) =>
      old.turn != turn || old.arc != arc || old.track != track;
}

class _Brand extends StatelessWidget {
  final DshTokens t;
  final bool failed;

  /// 解包 / 装配两段的状态行，由 [bootStatusLine] 算好传进来。
  final String status;

  const _Brand({required this.t, required this.failed, required this.status});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('HARNESS ANDROID', style: _wordmarkStyle(t.labelPrimary)),
        const SizedBox(height: 4),
        Text(
          failed ? '本地运行时没能起来' : status,
          style:
              TextStyle(fontSize: 12, height: 18 / 12, color: t.labelTertiary),
        ),
      ],
    );
  }
}

class _ProgressBar extends StatelessWidget {
  final DshTokens t;
  final double value;
  final String label;

  const _ProgressBar(
      {required this.t, required this.value, required this.label});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: value,
              minHeight: 4,
              backgroundColor: t.borderL1,
              valueColor: AlwaysStoppedAnimation<Color>(t.labelPrimary),
            ),
          ),
        ),
        const SizedBox(width: 12),
        SizedBox(
          width: 38,
          child: Text(
            label,
            textAlign: TextAlign.right,
            style: TextStyle(
              fontSize: DshTokens.fontCaption,
              color: t.labelSecondary,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    );
  }
}

class _Checklist extends StatelessWidget {
  final DshTokens t;
  final List<BootStep> steps;

  const _Checklist({required this.t, required this.steps});

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        for (final s in steps)
          Padding(
            key: Key('boot-step-${s.id}'),
            padding: const EdgeInsets.symmetric(vertical: 5),
            child: Row(
              children: [
                SizedBox(
                    width: 18,
                    height: 18,
                    child: _PhaseIcon(t: t, phase: s.phase)),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    s.title,
                    style: TextStyle(
                      fontSize: DshTokens.fontBody,
                      color: s.phase == BootPhase.pending
                          ? t.labelTertiary
                          : t.labelPrimary,
                      fontWeight: s.phase == BootPhase.running
                          ? FontWeight.w500
                          : FontWeight.w400,
                    ),
                  ),
                ),
                if (s.detail.isNotEmpty)
                  Text(
                    s.detail,
                    style: TextStyle(
                      fontSize: DshTokens.fontCaption,
                      color: t.labelTertiary,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

class _PhaseIcon extends StatelessWidget {
  final DshTokens t;
  final BootPhase phase;

  const _PhaseIcon({required this.t, required this.phase});

  @override
  Widget build(BuildContext context) {
    switch (phase) {
      case BootPhase.done:
        return Icon(Icons.check_rounded, size: 17, color: t.stateSuccess);
      case BootPhase.warning:
        return Icon(Icons.priority_high_rounded, size: 16, color: t.stateWarn);
      case BootPhase.failed:
        return Icon(Icons.close_rounded, size: 17, color: t.stateError);
      case BootPhase.running:
        // 与启动画面同一个弧，只是缩小到行内尺寸 —— 两种转圈形态并存会显得杂。
        return _SplashSpinner(
          size: 14,
          stroke: 1.6,
          track: t.borderL2,
          arc: t.labelSecondary,
        );
      case BootPhase.pending:
        return Center(
          child: Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: t.borderL3, width: 1),
            ),
          ),
        );
    }
  }
}

/// 失败时才出现：一行原因 + 一个能看日志的入口。
///
/// 不做"重试"按钮：插件装配失败时 Node 进程还活着，再调 startHarness 是空转，
/// 会让人以为按钮坏了。重启应用才是真的重来，所以这里只给日志。
class _FailurePanel extends StatelessWidget {
  final DshTokens t;
  final String error;

  /// 正在写文件：按钮置灰并显示转圈，避免连点生成多份日志。
  final bool saving;
  final VoidCallback onDownloadLog;

  const _FailurePanel({
    required this.t,
    required this.error,
    required this.saving,
    required this.onDownloadLog,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: t.bgLayer1,
        borderRadius: BorderRadius.circular(DshTokens.radiusMd),
        border: Border.all(
            color: t.stateError.withOpacity(0.35), width: DshTokens.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            error,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style:
                TextStyle(fontSize: DshTokens.fontCaption, color: t.stateError),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Text(
                '重启应用可重试',
                style: TextStyle(
                    fontSize: DshTokens.fontMicro, color: t.labelTertiary),
              ),
              const Spacer(),
              TextButton(
                onPressed: saving ? null : onDownloadLog,
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 28),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: saving
                    ? Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox(
                            width: 11,
                            height: 11,
                            child: CircularProgressIndicator(
                              strokeWidth: 1.5,
                              valueColor: AlwaysStoppedAnimation<Color>(
                                  t.labelTertiary),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text('正在保存…',
                              style: TextStyle(
                                  fontSize: DshTokens.fontCaption,
                                  color: t.labelTertiary)),
                        ],
                      )
                    : Text('下载日志',
                        style: TextStyle(fontSize: DshTokens.fontCaption)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
