// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;

import 'archive_store.dart';
import 'account_menu.dart';
import 'account_store.dart';
import 'boot_screen.dart';
import 'brand_mark.dart';
import 'chat_screen.dart';
import 'client.dart';
import 'dsh_icons.dart';
import 'dsh_tokens.dart';
import 'harness_client.dart';
import 'new_session_view.dart';
import 'host_boot.dart';
import 'host_clipboard.dart';
import 'ir.dart';
import 'onboarding_permissions.dart';
import 'plugin_center.dart';
import 'plugin_manager.dart';
import 'right_sidebar.dart';
import 'sandbox_files_screen.dart';
import 'schedule_page.dart';
import 'session.dart';
import 'session_list.dart';
import 'session_repository.dart';
import 'settings_prefs.dart';
import 'settings_screen.dart';
import 'slots.dart';
import 'unix_bridge.dart';
import 'webview_back.dart';
import 'webview_gate.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final boot = await BootData.load();
  // The host slot starts empty and is filled in later. A cold start unpacks
  // 16 452 files before Node even exists; waiting here used to freeze the app
  // on a blank screen for minutes with nothing on screen to explain it.
  final host = ValueNotifier<UnixHarnessBridge?>(null);
  // 插件 UI 的两条来源：
  //   * assets/slots.json（构建期快照）——首屏兜底，与设备上装了什么无关；
  //   * bridge 的 `slots` 命令（运行期导出）——bridge 就绪后异步拉取，成功且
  //     非空才替换。用 ValueNotifier 走可重建路径，替换时所有 SlotHost 重建。
  final slots = ValueNotifier<SlotBundle?>(boot.slots);
  final slotInfo = ValueNotifier<SlotDiagnostics?>(null);
  runApp(DshApp(boot: boot, host: host, slots: slots, slotInfo: slotInfo)); // 先出首帧，运行时在后台起来
  unawaited(_bootHostThenAttach(host));
}

/// Boots the runtime off the critical path and publishes the bridge when it is
/// up. The UI listens to [host], so the shell appears immediately and attaches
/// to the backend whenever it becomes available instead of being rebuilt by
/// `main`.
Future<void> _bootHostThenAttach(ValueNotifier<UnixHarnessBridge?> host) async {
  final bridge = await _bootHost();
  if (bridge != null) host.value = bridge;
}

/// Starts libnode and opens the bridge, or returns null when there is no
/// embedded runtime (tests, desktop). The caller keeps the shell visible and
/// shows [HostBootstrap.status] instead of pretending a backend is there.
Future<UnixHarnessBridge?> _bootHost() async {
  final endpoint = await HostBootstrap.ensureRunning();
  if (endpoint == null) {
    debugPrint('[host] ${HostBootstrap.status.value}');
    return null;
  }
  final bridge = UnixHarnessBridge(
    socketPath: endpoint.socketPath,
    token: endpoint.token,
    // 握手被拒时再读一次 endpoint：服务被系统重启（或 node 崩了被拉起）之后
    // token 会换，旧 token 连不上新 socket。原生侧 `endpoint` 是同步读一个小
    // 文件，不会阻塞；这里只做「HostEndpoint → HarnessEndpoint」的搬运，
    // unix_bridge 不依赖 host_boot。
    reloadEndpoint: () async {
      final fresh = await HostBootstrap.readEndpoint();
      if (fresh == null) return null;
      return HarnessEndpoint(
        socket: fresh.socketPath,
        token: fresh.token,
        pid: fresh.pid,
      );
    },
    // Deliberately not writing to HostBootstrap.status here: that notifier is
    // the boot progress ("已就绪"), and the transport's reconnect chatter would
    // overwrite it with state the user cannot act on.
    onState: (state) => debugPrint('[host] bridge $state'),
    onLog: (message, [detail]) => debugPrint('[host] $message ${detail ?? ''}'),
  );
  // 宿主反向请求（剪贴板）：Node 侧的 `ctx.clipboard` 最终落到这里，再由
  // `ai.dsh/host` 的 clipboardGet/clipboardSet 进 ClipboardManager。
  // 接在 bridge 上而不是 global：处理函数只在有连接时才有意义。
  bridge.hostHandler = HostClipboard.handle;
  // connect() retries internally and only reports through onState; awaiting it
  // would block the first frame on a backend that may take seconds.
  unawaited(bridge.connect());
  return bridge;
}

/// Everything the shell reads at startup. One loader, so a missing asset is a
/// degraded screen rather than a crash on the splash.
class BootData {
  final SlotBundle? slots;
  final PluginRegistry plugins;
  final List<dynamic> pluginSections;

  const BootData({this.slots, required this.plugins, this.pluginSections = const []});

  static Future<BootData> load() async {
    SlotBundle? slots;
    var plugins = PluginRegistry.empty();
    try {
      slots = SlotBundle.fromString(await rootBundle.loadString('assets/slots.json'));
    } catch (_) {
      slots = null; // a missing bundle must not block the shell
    }
    try {
      plugins = PluginRegistry.fromJsonString(await rootBundle.loadString('assets/plugins.json'));
    } catch (_) {
      plugins = PluginRegistry.empty();
    }
    return BootData(slots: slots, plugins: plugins);
  }
}

class DshApp extends StatefulWidget {
  final BootData boot;

  /// Empty until the embedded runtime is up. A notifier rather than a plain
  /// field so the first frame can be shown before the backend exists, and the
  /// shell can rebuild exactly once when it attaches.
  final ValueNotifier<UnixHarnessBridge?> host;

  /// 插件 UI 当前生效的一份（运行期导出，或构建期快照兜底）。null = 调用方
  /// 不接这条通路（截图/旧测试），State 里退化成只读 boot.slots 的本地 notifier。
  final ValueNotifier<SlotBundle?>? slots;

  /// 运行期导出的诊断（设置页「插件」分区那一行）。
  final ValueNotifier<SlotDiagnostics?>? slotInfo;

  const DshApp({super.key, required this.boot, required this.host, this.slots, this.slotInfo});

  @override
  State<DshApp> createState() => _DshAppState();
}

class _DshAppState extends State<DshApp> {
  bool _dark = false;

  /// widget.slots 没给时（截图/旧测试）退化成 boot 快照的本地 notifier，
  /// 让下面的读取路径只有一个形状。
  late final ValueNotifier<SlotBundle?> _slots =
      widget.slots ?? ValueNotifier<SlotBundle?>(widget.boot.slots);
  late final ValueNotifier<SlotDiagnostics?> _slotInfo =
      widget.slotInfo ?? ValueNotifier<SlotDiagnostics?>(null);

  /// 本个 bridge 是否已经问过一次 `slots`。bridge 换了进程（服务被系统重启）
  /// 之后应该再问一次 —— 缓存还在 Node 侧，重复问的代价是一次 IPC 往返。
  UnixHarnessBridge? _slotsBridge;

  @override
  void initState() {
    super.initState();
    widget.host.addListener(_onHostChanged);
    _maybeFetchSlots();
  }

  @override
  void dispose() {
    // The notifier itself is created by `main` and outlives this widget; only
    // the socket inside it belongs to the widget tree.
    widget.host.removeListener(_onHostChanged);
    // 路由器的生命周期跟桥走：桥没了（开始 dispose）就不该再有返回键往它上面发帧。
    setWebviewBackRouter(null);
    widget.host.value?.dispose();
    super.dispose();
  }

  void _onHostChanged() => _maybeFetchSlots();

  /// bridge 就绪后异步拉一次运行期插槽导出。拉取**不阻塞首屏**：首屏先按
  /// assets 快照渲染，拉到再替换。
  void _maybeFetchSlots() {
    // 桌面/测试没有内嵌运行时，bridge 也永远不会出现；这道闸只是把
    // 「测试里塞进来的假 bridge」挡在外面 —— flutter_test 对测试结束时
    // 还挂着的 Timer 会报错，slots 请求不该在那种环境里发出去。
    if (!HostBootstrap.isSupported) return;
    final bridge = widget.host.value;
    if (bridge == null || identical(bridge, _slotsBridge)) return;
    _slotsBridge = bridge;
    // 返回键的出口：原生 → 这里 → Node 的插件后退（见 webview_back.dart）。
    // 在同一个地方挂，是因为它和 `onSlotsPatch` 一样"桥换了就要重挂"。
    setWebviewBackRouter((viewId) => _requestWebviewBack(bridge, viewId));
    unawaited(_fetchRuntimeSlots(bridge));
  }

  /// 把原生侧的一次返回转给插件自己的后退，并把结论翻成原生能直接用的分派。
  ///
  /// 回包见 `impl/src/host/bridge-server.mjs` 的 `case 'webview'`：
  /// `{t:'webview', op:'back', v:{handled, code, slot, index, stale}}`。插件接住时
  /// 那条新 IR 会通过 `slots-patch` 广播过来（与打字回传同一条路），所以这里
  /// **不需要**自己替换界面状态。
  ///
  /// 失败的默认是 `fallback: native` —— 也就是这个功能之前的行为（webView.goBack）。
  /// 只有插件明确说"我在第一页"（`at-start`）才交回 Flutter 去关面板：那种情况下
  /// 替它退一步只会让两边的历史偏差更大。映射本身在
  /// `webview_back.dart` 的 [outcomeOfBackFrame] 里（单独成函数是为了能单测）。
  Future<WebviewBackOutcome> _requestWebviewBack(UnixHarnessBridge bridge, String viewId) async {
    final Map<String, dynamic> frame;
    try {
      frame = await bridge.request(
        <String, dynamic>{'t': 'webview', 'op': 'back', 'viewId': viewId},
        // 插件那边是同步 JS（index−1 + 重建 iframe），几十毫秒的事。给 3 秒是因为
        // 用户已经按下返回键了：等到超时也只会得到"这次按键没反应"，不如早点退。
        timeout: const Duration(seconds: 3),
      );
    } catch (e) {
      debugPrint('[webview] back $viewId failed: $e');
      return WebviewBackOutcome.unhandled('request-failed', fallback: WebviewBackFallback.native);
    }
    return outcomeOfBackFrame(frame);
  }

  /// 成功且 slots 非空 → 替换；失败/超时/空 → 静默回退 assets，不弹错误。
  /// 诊断行（设置页）两种结局都要留痕，出问题时用户能自查。
  Future<void> _fetchRuntimeSlots(UnixHarnessBridge bridge) async {
    // 事件回传的补丁通道：输入框/拖拽改完之后，Node 只回那一条 slot 的新 IR。
    // 先挂上再请求 —— 请求返回前就能收到补丁（用户可能在导出完成的瞬间就开始
    // 打字），丢掉第一个补丁的表现是"第一个字符被吞"。
    bridge.onSlotsPatch = _applySlotPatch;
    try {
      // 命令侧有自己的 20s 硬超时并保证回包；45s 只是给 IPC 往返留余量。
      final frame = await bridge.request(
        const {'t': 'slots'},
        timeout: const Duration(seconds: 45),
      );
      final v = frame['v'];
      if (v is! Map) throw const FormatException('slots frame missing v');
      final bundle = SlotBundle.fromRuntimeFrame(Map<String, dynamic>.from(v));
      if (!mounted) return;
      if (bundle.hasContent) {
        _slots.value = bundle;
      }
      _slotInfo.value = bundle.diagnostics;
    } catch (e) {
      debugPrint('[slots] runtime export unavailable, keeping assets snapshot: $e');
      if (!mounted) return;
      _slotInfo.value = const SlotDiagnostics(
        fromRuntime: false,
        note: '运行期未取得（沿用构建期快照）',
      );
    }
  }

  /// `slots-patch` 的应用：只替换一个 slot 条目的 IR。
  ///
  /// 不整包重导的原因写在 `SlotBundle.withEntry` 与 unix_bridge 里：重建组件
  /// 实例会丢掉用户正在输入的内容。这里也不弹错误 —— 补丁丢了最多是显示旧
  /// 内容，下一次全量导出会自愈。
  void _applySlotPatch(Map<String, dynamic> patch) {
    final slot = patch['slot'];
    final ir = patch['ir'];
    if (slot is! String || ir is! Map) return;
    final current = _slots.value;
    if (current == null) return;
    final index = (patch['index'] as num?)?.toInt() ?? 0;
    try {
      _slots.value = current.withEntry(
        slot,
        index,
        IrNode.fromJson(Map<String, dynamic>.from(ir)),
      );
    } catch (e) {
      debugPrint('[slots] patch ignored ($slot #$index): $e');
    }
  }

  /// 把一次插件 UI 事件送回 Node（`slots-event`）。
  ///
  /// 回程不走 `slots`：整包重导会重建组件实例，用户正在输入的内容、焦点、
  /// 滚动位置全丢。Node 侧只重渲染**那一条**，然后广播一条 `slots-patch`，
  /// 由 [_applySlotPatch] 替换掉对应条目 —— 这也是网页视图导航回传之后
  /// 地址栏与前进/后退能跟着变的那条路。
  ///
  /// 失败只记日志：事件丢了最多是这一帧没更新，下一次交互会重试；把它弹成
  /// 错误条会让用户在打字时看到一堆红字。
  void _dispatchSlotEvent(String eventId, Map<String, dynamic>? payload) {
    final bridge = _slotsBridge;
    if (bridge == null) return;
    unawaited(bridge
        .request(<String, dynamic>{
          't': 'slots-event',
          'eventId': eventId,
          if (payload != null && payload.isNotEmpty) 'payload': payload,
        }, timeout: const Duration(seconds: 20))
        .catchError((Object e) {
      debugPrint('[slots] event $eventId failed: $e');
      return <String, dynamic>{'t': 'error'};
    }));
  }

  /// 主题从 `DshTokens` 生成。**主色是黑白**：桌面客户端的 `brand-primary`
  /// 在浅色下就是 `#0f1115`，蓝色只出现在链接和选中态里。用 M3 的种子色会
  /// 生成一整族紫灰色，那是另一套语言。
  ThemeData _theme(Brightness b) {
    final t = b == Brightness.dark ? DshTokens.darkTheme : DshTokens.lightTheme;
    final base = ColorScheme.fromSeed(seedColor: t.primaryFill, brightness: b);
    final scheme = base.copyWith(
      primary: t.primaryFill,
      onPrimary: t.onPrimary,
      primaryContainer: t.navActive,
      onPrimaryContainer: t.labelPrimary,
      secondary: t.labelSecondary,
      onSecondary: t.bgBase,
      secondaryContainer: t.navActive,
      onSecondaryContainer: t.labelPrimary,
      tertiary: t.link,
      surface: t.bgBase,
      onSurface: t.labelPrimary,
      background: t.bgBase,
      onBackground: t.labelPrimary,
      onSurfaceVariant: t.labelSecondary,
      inverseSurface: t.labelPrimary,
      onInverseSurface: t.bgBase,
      outline: t.borderL3,
      error: t.stateError,
      onError: t.onPrimary,
    );
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      scaffoldBackgroundColor: t.bgBase,
      appBarTheme: AppBarTheme(
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        backgroundColor: t.bgBase,
        foregroundColor: t.labelPrimary,
        surfaceTintColor: Colors.transparent,
        titleSpacing: 16,
        titleTextStyle: TextStyle(
          fontSize: 15,
          fontWeight: FontWeight.w500,
          color: t.labelPrimary,
          letterSpacing: 0,
        ),
      ),
      dividerTheme: DividerThemeData(color: t.borderL1, thickness: 1, space: 1),
      cardTheme: CardTheme(
        elevation: 0,
        color: t.bgBase,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(DshTokens.radiusMd),
          side: BorderSide(color: t.borderL2, width: DshTokens.hairline),
        ),
      ),
      dialogTheme: DialogTheme(
        backgroundColor: t.bgBase,
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(DshTokens.radiusLg)),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: t.tooltipBg,
        contentTextStyle: TextStyle(fontSize: DshTokens.fontSecondary, color: t.onPrimary),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(DshTokens.radiusSm)),
      ),
      inputDecorationTheme: InputDecorationTheme(
        isDense: true,
        filled: true,
        fillColor: t.inputFill,
        hintStyle: TextStyle(fontSize: DshTokens.fontBody, color: t.labelTertiary),
        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(DshTokens.radiusMd),
          borderSide: BorderSide(color: t.borderL3, width: DshTokens.hairline),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(DshTokens.radiusMd),
          borderSide: BorderSide(color: t.borderL3, width: DshTokens.hairline),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(DshTokens.radiusMd),
          borderSide: BorderSide(color: t.labelSecondary, width: 1),
        ),
      ),
      textTheme: const TextTheme().apply(
        bodyColor: t.labelPrimary,
        displayColor: t.labelPrimary,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      // 最近任务卡片的标题就是这一个值：`WidgetsApp` 用 `Title` widget 把它写进
      // `SystemChrome.setApplicationSwitcherDescription`，Android 侧落到
      // `Activity.setTaskDescription` —— 它会**覆盖** Activity.onCreate 里设的那个。
      // 写成 `dsh` 时华为的最近任务显示 `dsh`（本轮修的就是这个）。三处必须一致：
      // 这里是第三处，另两处是 AndroidManifest 的 activity label 与
      // `applyTaskLabel()`，见 android/.../TaskLabel.kt。
      title: 'DSH Android',
      debugShowCheckedModeBanner: false,
      theme: _theme(Brightness.light),
      darkTheme: _theme(Brightness.dark),
      themeMode: _dark ? ThemeMode.dark : ThemeMode.light,
      // The gate sits above the Navigator: every screen stays reachable while
      // the runtime boots, and none of them has to know about the boot.
      builder: (context, child) => _HostGate(
        host: widget.host,
        child: child ?? const SizedBox.shrink(),
      ),
      // 插件 UI 走 ValueNotifier 的可重建路径：运行期导出到达时这里的
      // ValueListenableBuilder 重建 HomeShell，SlotHost 拿到新的 bundle。
      home: ValueListenableBuilder<SlotBundle?>(
        valueListenable: _slots,
        builder: (context, b, _) => HomeShell(
          boot: widget.boot,
          host: widget.host,
          slots: widget.slots,
          slotInfo: widget.slotInfo,
          dark: _dark,
          onDarkChanged: (v) => setState(() => _dark = v),
          // 插件 UI 事件（输入、拖拽、网页视图的导航回传）统一从这里出去。
          onSlotEvent: _dispatchSlotEvent,
          composerLeading: b == null
              ? null
              : SlotHost(
                  bundle: b,
                  name: 'conversation.input.left',
                  // 只挂 payload 那一路：`_emit` 会同时通知两个回调，两条都挂
                  // 等于一次点击发两帧 `slots-event`（插件会把同一个动作执行两次）。
                  onEventPayload: _dispatchSlotEvent,
                ),
        ),
      ),
    );
  }
}

/// 启动闸门：运行时没就绪前，整屏交给 [BootScreen]，就绪后再把主界面换上来。
///
/// 之前的写法是"主界面先渲染 + 顶部一条横幅"，好处是首帧有内容，坏处是冷启动
/// 几分钟里用户能看到一个空会话列表，会以为 App 已经好了、只是没有会话。现在
/// 改成"加载页 → 主界面"：首次要解包时显示完整清单，平时启动只闪一下品牌态。
///
/// 桌面与测试没有内嵌运行时（`isSupported == false`），直接放行，不进加载页。
class _HostGate extends StatefulWidget {
  final ValueListenable<UnixHarnessBridge?> host;
  final Widget child;

  const _HostGate({required this.host, required this.child});

  @override
  State<_HostGate> createState() => _HostGateState();
}

class _HostGateState extends State<_HostGate> {
  /// 一旦进入主界面就不再退回加载页：后端掉线由主界面自己的空态/错误去表达，
  /// 把用户弹回启动页会丢掉正在输入的草稿。
  bool _entered = false;

  @override
  Widget build(BuildContext context) {
    if (!HostBootstrap.isSupported) return widget.child;
    if (_entered) return widget.child;
    return BootScreen(
      host: widget.host,
      onEnter: () => setState(() => _entered = true),
    );
  }
}

/// Session list + chat + settings, with the plugin manager one level down.
///
/// 这个 widget 是**唯一**把「有没有后端」翻译成界面状态的地方：bridge 为空时
/// 列表给空态，bridge 就绪后自动换成真实数据。会话页自己不知道后端在不在 ——
/// 它只拿到一个 `DshClient`，那是 Mock 还是真的由这里决定。
class HomeShell extends StatefulWidget {
  final BootData boot;
  final ValueNotifier<UnixHarnessBridge?> host;

  /// 插件 UI 当前生效的一份。null 时退回 [boot].slots（直接构造 HomeShell 的
  /// 旧测试/旧入口）。有 notifier 时读 `value`：运行期导出到达时 DshApp 的
  /// ValueListenableBuilder 会重建本 widget，build 里读到的就是新的。
  final ValueListenable<SlotBundle?>? slots;

  /// 运行期导出诊断（转给设置页）。
  final ValueListenable<SlotDiagnostics?>? slotInfo;
  final Widget? composerLeading;
  final bool dark;
  final ValueChanged<bool> onDarkChanged;

  /// 会话来源。null 表示照常由 [host] 决定（有 bridge 走真实后端，没有就是
  /// 空实现）。测试注入一个假的实现，用来验证「启动后自动进新会话」这条路径 ——
  /// 真机上这条路径依赖 socket，widget 测试里造不出来。
  final SessionSource? sessionSource;

  /// 首启权限引导读写的偏好。null = 现造一个（`filesDir/settings.json`）。
  /// 测试注入 `SettingsStore(persist: false)` 就能断言「标记写了没有」。
  final SettingsStore? settingsStore;

  /// 归档集合的数据源。null = 照常由 [host] 决定（有 bridge 新建一个
  /// `ArchiveStore`，没有就是 null）。测试注入一个指向假桥的 `ArchiveStore`
  /// 就能断言「对话页三点菜单点归档真的发出了 archiveSession」。
  final ArchiveStore? archiveStore;

  /// 插件 UI 事件的出口（送回 Node 的 `slots-event`）。
  ///
  /// 由 [DshApp] 注入：只有它持有那条 bridge。null（旧测试直接构造 HomeShell）
  /// 时退化成什么都不发 —— 界面照常渲染，只是点了没回传。
  final void Function(String eventId, Map<String, dynamic>? payload)? onSlotEvent;

  const HomeShell({
    super.key,
    required this.boot,
    required this.host,
    this.slots,
    this.slotInfo,
    required this.dark,
    required this.onDarkChanged,
    this.composerLeading,
    this.sessionSource,
    this.settingsStore,
    this.archiveStore,
    this.onSlotEvent,
  });

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  /// 本帧的插件 UI：notifier 的当前值，没有 notifier 时退回 boot 快照。
  SlotBundle? get _shellSlots => widget.slots?.value ?? widget.boot.slots;

  /// **一个**偏好存储，全壳层共用。
  ///
  /// 以前每个用它的页面各自 `SettingsStore()`：那一层每次都把**整份**
  /// `settings.json` 写回（`SettingsStore._flush` 写的是内存里的全部键），所以
  /// 两个实例先后落盘时，后写的那个会用自己那份旧快照把对方刚写的键盖掉。
  /// 侧栏的「手动排序」顺序（`sessions.manualOrder`）与设置页的 `settings.*`
  /// 正好是两个写者，共用一个实例是唯一不会互相吞键的做法。
  ///
  /// 测试注入 `SettingsStore(persist: false)` 就能拿到一份内存实现。
  late final SettingsStore _store = widget.settingsStore ?? SettingsStore();

  SessionSource _source = const EmptySessionSource();
  List<SessionSummary> _sessions = const [];
  bool _loading = true;
  String? _error;
  UnixHarnessBridge? _bridge;

  /// 归档集合（workspace registry 的 `archivedSessionIds`）。与会话列表分开：
  /// 列表本身没有归档字段，靠这份集合交叉判断。bridge 换了就重建。
  ArchiveStore? _archive;

  /// 账号状态（侧栏左下角的头像 / 菜单读它）。bridge 换了就重建。
  AccountStore? _account;

  /// 宽屏时右侧主内容区打开的面板。null = 对话区（中栏）。
  ///
  /// 原版的面板（插件 / 自动化任务）是**主区域切换**，不是压栈：侧栏保持可见，
  /// 右边那一块换成面板页（`dsh-client-ui-layout` 的 `selectPanel`）。窄屏仍然
  /// 由 `SessionListScreen` 自己 `Navigator.push` 整页。
  SessionPanel? _panel;

  /// 面板页是不是要落在「发现/市场」（「更多 → 浏览更多插件」那条路）。
  bool _panelDiscover = false;

  /// 宽屏时当前打开的会话。窄屏不用它 —— 那里的导航是压栈。
  SessionSummary? _selected;

  /// 待消费的初始草稿与「是否自动发送」（宽屏路径）：[_openChat] 在宽屏下不
  /// 压栈，草稿要等下一次 build 把它递给 [_Conversation] → ChatScreen。用一次
  /// 就清掉，避免之后的无关重建把同一句草稿又塞回去。
  _PendingComposition? _pendingInjection;

  _PendingComposition _takePendingInjection() {
    final p = _pendingInjection;
    _pendingInjection = null;
    return p ?? const _PendingComposition(null, false);
  }

  /// 侧栏是否收成 56px 的图标轨（`dsh-client-ui-layout` 的 rail）。
  bool _rail = false;

  /// 本次启动是否已经自动进过一次对话。
  ///
  /// 上游是打开就落在一个空白新会话上，这里跟着做；但窄屏是 `Navigator.push`，
  /// 用户按返回必须能停在列表上 —— 没有这个标志位，列表每次加载完（包括从对话
  /// 返回时的那次刷新）都会把人再推回去，返回键形同虚设。
  bool _autoEntered = false;

  /// 自动进入正在跑。`_load` 可能被重试/手动刷新触发多次，会重入。
  bool _autoEntering = false;

  @override
  void initState() {
    super.initState();
    _bridge = widget.host.value;
    _bind();
    widget.host.addListener(_onHostChanged);
    // 网页视图开关的 Dart 侧快照（`plugins.webview.enabled`）。读到之前是关：
    // 不知道就不创建 WebView，这比"先建一个再说"安全。
    unawaited(_store.load().then((_) {
      if (mounted) syncWebviewGateFrom(_store);
    }));
  }

  @override
  void dispose() {
    widget.host.removeListener(_onHostChanged);
    _archive?.removeListener(_onArchiveChanged);
    _account?.removeListener(_onAccountChanged);
    // 注入进来的那份归调用方（测试）所有，别在这里 dispose 掉。
    if (!identical(_archive, widget.archiveStore)) _archive?.dispose();
    _account?.dispose();
    super.dispose();
  }

  /// 账号状态变了（侧栏菜单里退出登录 / 读到了资料）：重建，头像与名字跟着换。
  void _onAccountChanged() {
    if (mounted) setState(() {});
  }

  /// 归档集合变了（基线到了 / 列表里归档 / 对话页三点菜单归档）：重建一次，
  /// 让 `_Conversation` 的 `isArchived` 跟着翻，三点菜单的文案不用等下次进来。
  ///
  /// 宽屏如果归档的正是中栏当前会话（`_selected`），把中栏清空回
  /// [_BlankConversation]（右栏随 `selected == null` 自然消失）—— 不自动选
  /// 别的会话、也不新建。归档失败不会走到这里（集合没变），所以当前对话原样
  /// 保留。重复通知是幂等的：`_selected` 已经是 null 时什么都不动。
  void _onArchiveChanged() {
    if (!mounted) return;
    final selected = _selected;
    final archive = _archive;
    if (selected != null && (archive?.isArchived(selected.id) ?? false)) {
      setState(() => _selected = null);
      return;
    }
    setState(() {});
  }

  /// bridge 只在冷启动完成后**赋值一次**，所以这里不需要防抖：两次通知之间
  /// 一定是真的换了一个连接。
  void _onHostChanged() {
    final next = widget.host.value;
    if (identical(next, _bridge)) return;
    _bridge = next;
    _bind();
  }

  void _bind() {
    final injected = widget.sessionSource;
    if (injected != null) {
      _source = injected;
    } else {
      _source = _bridge == null ? const EmptySessionSource() : HarnessSessionSource(_bridge!);
    }
    // 旧的 ArchiveStore 不在这里 dispose：会话列表可能还挂着对它的监听，等
    // 下一次重建时 didUpdateWidget 会摘掉；直接 dispose 会在摘监听时触发断言。
    _archive?.removeListener(_onArchiveChanged);
    _archive = widget.archiveStore ?? (_bridge == null ? null : ArchiveStore(_bridge!));
    // 本层也听一份：对话页三点菜单的「归档 / 恢复」文案取决于归档集合，
    // 而侧栏里归档同一个会话时本层不会自己重建。
    _archive?.addListener(_onArchiveChanged);
    // 账号状态同上：bridge 换了就换一份，并异步读一次（失败不影响主界面 ——
    // 侧栏回落成省略号 + 「更多」）。
    _account?.removeListener(_onAccountChanged);
    _account = _bridge == null ? null : AccountStore(_bridge);
    _account?.addListener(_onAccountChanged);
    unawaited(_account?.load());
    unawaited(_load());
  }

  /// 首次拉取失败**不等于**后端坏了。
  ///
  /// 真机上 socket 比 dsh 早 listening：Flutter 拿到连接马上去问 `sessions`，
  /// 而后端还要 boot 十秒上下。以前一次失败就把侧栏钉在「连不上运行时 fetch
  /// failed」，用户只会认为应用坏了。现在退避重试三次（2/4/8 秒），仍失败才
  /// 报错 —— 那时候的错误是真的，点「重试」也知道自己在等什么。
  ///
  /// **重试只对"可能有救"的错误**：见 [_worthRetrying]。
  Future<void> _load({int attempt = 0, bool autoRetry = true}) async {
    // 归档基线与会话列表并行读；失败不阻塞主流程（ArchiveStore 自己吞错并记
    // loadError，列表照常显示）。
    final archive = _archive;
    if (archive != null) {
      unawaited(archive.load().then((_) {}));
    }
    try {
      final list = await _source.list();
      if (!mounted) return;
      setState(() {
        _sessions = list;
        _loading = false;
        _error = null;
      });
      // 列表到手才知道有没有可复用的空白会话，所以自动进入挂在加载完成之后。
      unawaited(_autoEnterNewChat());
    } catch (e) {
      if (!mounted) return;
      if (autoRetry && attempt < 3 && _worthRetrying(e)) {
        // 先不显示错误：闪一下红字再自己消失，比一直转圈更让人不安。
        setState(() {
          _error = null;
          _loading = true;
        });
        await Future<void>.delayed(Duration(seconds: 2 << attempt));
        if (!mounted) return;
        return _load(attempt: attempt + 1);
      }
      // 错误原文直接显示：`[sessions] ...` 这样的 code 前缀比「加载失败」更能
      // 指向问题（是桥没起、还是后端拒绝了）。
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  /// 这个错误退避重试**有没有意义**。
  ///
  /// 重试要解决的是「socket 已经 listening、后端的 gateway 还没 attach」——
  /// 那期间 `sessions` 会被 harness 挂住等到超时，两秒后再问就有答案了。这种
  /// 情况表现为 `TimeoutException`（连上了，只是慢）或 `disconnected`（连上过，
  /// 中途断了，重连可能成功）。
  ///
  /// 反过来，桥自己判定「连不上一个能用的运行时」时（`bridge-down`：socket 不
  /// 存在 / ECONNREFUSED / 对端不应答握手；`harness-handshake`：token 不匹配），
  /// 再等三轮只是把同一个答案推迟 14 秒 —— 那正是侧栏卡 194 秒的那条路径。
  /// 这类错误立即报，界面直接给「重试」按钮。
  static bool _worthRetrying(Object e) {
    if (e is HarnessCommandError) {
      return e.code != UnixHarnessBridge.bridgeDownCode && e.code != 'harness-handshake';
    }
    return true;
  }

  /// 新建会话。[cwd] 非 null 时在**用户选定的目录**里建（「添加工作区」那条路），
  /// 否则沿用后端自己的工作目录（`session/create` 的默认行为）。
  Future<void> _newChat({
    bool announce = true,
    String? draft,
    bool sendInitialDraft = false,
    String? cwd,
    bool replace = false,
  }) async {
    // 手动点「新建会话」= 已经在对话里了，之后不该再被自动推一次。
    _autoEntered = true;
    try {
      final s = await _createSession(cwd);
      if (!mounted) return;
      if (s == null) {
        // 自动进入时静默返回：用户没点任何东西，弹一句"运行时还没准备好"
        // 只会让人以为出错了。
        if (announce) _toast('运行时还没准备好，稍后再试');
        return;
      }
      setState(() => _sessions = [s, ..._sessions]);
      _openChat(
        s,
        initialDraft: draft,
        sendInitialDraft: sendInitialDraft,
        replace: replace,
      );
    } catch (e) {
      if (!mounted) return;
      if (announce) _toast('新建会话失败：$e');
      debugPrint('[session] create failed: $e');
    }
  }

  /// 「添加工作区」的落点：选中的目录当作新会话的 `cwd`，建完直接进对话。
  ///
  /// 不新造路由：与 [_newChat] 同一条路径（窄屏 `Navigator.push`、宽屏切中栏），
  /// 所以「新建会话」和「新建工作区」之后看到的是同一种对话页。
  Future<void> _newChatInDirectory(String cwd) => _newChat(cwd: cwd);

  /// 按「要不要指定目录」选择建会话的入口。
  ///
  /// 不支持 [SessionSourceWithCwd] 的数据源（`EmptySessionSource` 与测试里的假
  /// 数据源）退回普通 `create()`：会话落在默认目录，界面照常进对话 —— 比抛一个
  /// 用户看不懂的错好。这条分支只在没有内嵌运行时的环境里走到。
  Future<SessionSummary?> _createSession(String? cwd) {
    final source = _source;
    if (cwd == null) return source.create();
    if (source is SessionSourceWithCwd) return source.createIn(cwd);
    return source.create();
  }

  /// 「让 Agent 帮我创建预设模式」/「创建你的插件」的落地路径：回到主界面，
  /// 新建一个会话，并把提示词预填到输入框（**不自动发送** —— 预设与插件都是
  /// 要用户看过草稿再确认的东西，替用户按发送等于跳过了确认）。
  ///
  /// 先 `popUntil` 回根再建会话：调用方（设置页/侧栏面板）都压在导航栈上，
  /// 直接 push 会让返回键先落回设置页，行为变成「改完预设又回到设置」。
  /// 宽屏三栏没有压栈问题，popUntil 是无害的空操作。
  Future<void> _newChatWithDraft(String draft) async {
    if (!mounted) return;
    Navigator.of(context).popUntil((route) => route.isFirst);
    await _newChat(announce: true, draft: draft);
  }

  /// 对齐桌面客户端：启动完成后**直接进一个空白新会话**，而不是停在列表页
  /// 等用户点「新建会话」。
  ///
  /// 这里必须守住一条：**不能让列表里堆一堆空会话**。`session.list` 的每一行
  /// 都带 `blank`（从没发过消息就是 true），所以先复用最新的那个 blank 会话，
  /// 一个都没有时才真的 create。每次启动都新建一个，用几次列表里就全是"新会话"。
  ///
  /// 没有后端时（`EmptySessionSource`）`create()` 返回 null：静默结束，
  /// 标志位已经置上，不会重试成死循环。
  Future<void> _autoEnterNewChat() async {
    if (_autoEntered || _autoEntering) return;
    if (_loading || _error != null) return;
    if (_selected != null) return; // 宽屏已经选中会话了
    _autoEntering = true;
    try {
      final blank = _latestBlank();
      if (blank != null) {
        // 复用而不是新建：`create()` 会再造一个空会话，用几次列表里就全是
        // 名字一样的"新会话"。
        _openChat(blank);
        return;
      }
      await _newChat(announce: false);
    } finally {
      _autoEntering = false;
    }
  }

  /// 列表里最新的一个空白会话（`blank == true`，即从没发过消息）。
  SessionSummary? _latestBlank() {
    SessionSummary? latest;
    for (final s in _sessions) {
      if (!s.blank) continue;
      if (latest == null || s.updatedAt.isAfter(latest.updatedAt)) latest = s;
    }
    return latest;
  }

  void _toast(String text) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text, style: const TextStyle(fontSize: 13))));
  }

  /// 宽屏布局的判定：**方向感知 + 平板宽度**。
  ///
  /// 满足任意一条就走三栏（左侧栏常驻，收起键收起成 rail）：
  ///   * 横屏（`Orientation.landscape`，即宽 > 高）—— 横屏手机（800×400、
  ///     732×412）宽 700–900，只看宽度会被当成窄屏，左侧栏就永远出不来；
  ///   * 或者宽度 ≥ 600 —— 600dp 是 Android 平板的标准分界。平板竖屏（800×1280、
  ///     600×960）低于 900 但明显比手机宽，同样该常驻侧栏；手机竖屏最宽 ~480，
  ///     仍走抽屉。
  ///
  /// `build` 里的 `LayoutBuilder` 用的是同一个函数（只是宽度取 `constraints`），
  /// 两处判断不会漂。
  static bool _isWideLayout(double width, Orientation orientation) =>
      width >= 600 || orientation == Orientation.landscape;

  bool get _wide => _isWideLayout(
        MediaQuery.of(context).size.width,
        MediaQuery.of(context).orientation,
      );

  /// 会话归档 / 恢复：对话页三点菜单与侧栏行内归档共用同一份 [_archive]。
  ///
  /// 写成功之后服务端返回完整集合，`ArchiveStore` 整体替换并通知监听者 ——
  /// 侧栏按「仅未归档」立刻把该行藏起来。这里返回是否成功，聊天页拿它决定
  /// 菜单文案要不要翻成「恢复会话」。失败原因原样弹出来，不静默吞掉。
  Future<bool> _archiveSession(SessionSummary session, bool stopActivity) async {
    final archive = _archive;
    if (archive == null) {
      _toast('这个界面没有连接运行时，无法归档');
      return false;
    }
    final result = await archive.archive(session.id, stopActivity: stopActivity);
    if (!mounted) return false;
    if (!result.ok) {
      _toast('归档失败：${result.error ?? '未知原因'}');
      return false;
    }
    return true;
  }

  Future<bool> _unarchiveSession(SessionSummary session) async {
    final archive = _archive;
    if (archive == null) {
      _toast('这个界面没有连接运行时，无法恢复');
      return false;
    }
    final result = await archive.unarchive(session.id);
    if (!mounted) return false;
    if (!result.ok) {
      _toast('恢复失败：${result.error ?? '未知原因'}');
      return false;
    }
    return true;
  }

  /// 窄屏对话页的侧边栏抽屉。
  ///
  /// 内容就是外壳那份 [SessionListScreen]（embedded 形态）：筛选、搜索、排序、
  /// 归档与宽屏左栏完全同一条路，不是第二套列表。`onCollapse` 不传 —— 抽屉本
  /// 来就能划走，多一颗「收起」只会让人以为它还能收成 rail。
  ///
  /// [onActiveArchived]：抽屉里归档的正好是当前对话页那条会话时，由外壳把
  /// 抽屉和对话页一起收掉（见 [_openChat] 里传进来的收尾动作）。
  Widget _narrowSidebarDrawer(
    SessionSummary current, {
    VoidCallback? onActiveArchived,
  }) {
    final t = DshTokens.of(context);
    return Drawer(
      key: const Key('sidebar-drawer'),
      width: DshTokens.sidebarWidth,
      backgroundColor: t.sidebarFill,
      child: SafeArea(
        child: SessionListScreen(
          sessions: _sessions,
          loading: _loading,
          error: _error,
          onRefresh: () => _load(autoRetry: false),
          onOpen: (s) {
            // 关抽屉：Scaffold 打开抽屉时在当前路由上挂了一个 LocalHistoryEntry，
            // pop 一下就是关抽屉，不会把对话页本身弹掉。
            Navigator.of(context).pop();
            // 对话页压在会话列表之上：换成新选中的那一页，不在栈里堆第二层。
            _openChat(s, replace: true);
          },
          onCreate: _newChat,
          onCreateWithDraft: _newChatWithDraft,
          onCreateInDirectory: _newChatInDirectory,
          onOpenSettings: _openSettings,
          onOpenAccount: _openAccountSettings,
          bridge: _bridge,
          registry: widget.boot.plugins,
          slotInfo: widget.slotInfo,
          store: _store,
          archive: _archive,
          account: _account,
          embedded: true,
          activeId: current.id,
          onActiveArchived: onActiveArchived,
          header: _shellSlots == null
              ? null
              : Padding(
                  padding: const EdgeInsets.fromLTRB(12, 2, 12, 4),
                  child: SlotHost(
                    bundle: _shellSlots!,
                    name: 'app.status',
                    onEventPayload: (id, data) => widget.onSlotEvent?.call(id, data),
                  ),
                ),
        ),
      ),
    );
  }

  void _openChat(
    SessionSummary s, {
    String? initialDraft,
    bool sendInitialDraft = false,
    bool replace = false,
  }) {
    // 只要打开过任何会话，本次启动就不该再自动进入了 —— 包括用户手动点了
    // 列表里的一行：从对话返回时 `_load` 会刷新列表，那时再把人推进另一个
    // 新会话，等于返回键没用。
    _autoEntered = true;
    if (_wide) {
      setState(() {
        _selected = s;
        // 点会话行 = 回对话区：主区域上的面板让位（原版 `selectPanel(null)`）。
        _panel = null;
        _panelDiscover = false;
      });
      // 宽屏的中栏由 [_Conversation] 建 ChatScreen，草稿与「自动发送」要绕一层
      // 传下去（空白页直发路径）。
      _pendingInjection = _PendingComposition(initialDraft, sendInitialDraft);
      return;
    }
    final bridge = _bridge;
    // 没有后端时用 Mock：桌面调试要看完整交互，而 Mock 是唯一能给出「流式
    // 回复 + 工具卡 + 审批」的东西。真机一定有 bridge，走不到这个分支。
    final client = bridge == null
        ? MockDshClient()
        : HarnessDshClient(bridge, sessionId: s.id);
    final store = SessionStore();
    final nav = Navigator.of(context);
    // 关掉这次压栈的对话页回列表：只 pop 这一页（不是再 push 一层列表），
    // 且只在这页仍是当前页时才动导航栈 —— 避免重复回调把根路由也弹掉。
    late final MaterialPageRoute<void> route;
    void closeChat() {
      if (route.isCurrent) nav.pop();
    }

    route = MaterialPageRoute<void>(
      builder: (_) => ChatScreen(
        store: store,
        client: client,
        title: s.title,
        composerLeading: widget.composerLeading,
        initialDraft: initialDraft,
        sendInitialDraft: sendInitialDraft,
        cwd: s.cwd,
        // 工作台要这两个才有入口：bridge 决定「能不能开终端」，sessionId 决定
        // 终端 cwd 落在哪个工作区。漏传过一次，表现是手机上终端按钮永远不出现。
        bridge: bridge,
        sessionId: s.id,
        // 窄屏右栏：插件 UI 那一份 + 事件出口。没有它右栏按钮永远是禁用态。
        slots: _shellSlots,
        onSlotEvent: widget.onSlotEvent,
        // 窄屏左上角的菜单按钮 + 抽屉（侧栏）。宽屏侧栏常驻，不走这条。
        sidebarDrawer: _narrowSidebarDrawer(
          s,
          onActiveArchived: () {
            // 抽屉里归档的就是当前对话页的会话：抽屉本身是对话页路由上的
            // LocalHistoryEntry —— 先 pop 一下关抽屉，再把对话页出栈回列表。
            if (nav.canPop()) nav.pop();
            closeChat();
          },
        ),
        // 三点菜单：归档 / 恢复 / 新建会话 / 设置。
        isArchived: _archive?.isArchived(s.id) ?? false,
        sessionRunning: s.running,
        onArchive: (stopActivity) => _archiveSession(s, stopActivity),
        // 窄屏归档成功就关掉对话页回到列表（默认「仅未归档」下该行已经消失）；
        // 宽屏不传这个回调，中栏由 [_onArchiveChanged] 清空。
        onArchived: closeChat,
        onRestore: () => _unarchiveSession(s),
        onNewChat: () => _newChat(replace: true),
        onOpenSettings: _openSettings,
        onDispose: () {
          client.dispose();
          store.dispose();
        },
      ),
    );
    // replace：从抽屉里换会话或在对话页里新建会话时，把当前这页换掉而不是
    // 再压一层（返回键一次就回到列表，而不是回到上一个会话）。
    final pushed = replace ? nav.pushReplacement(route) : nav.push(route);
    unawaited(pushed.then((_) {
      if (!mounted) return;
      // 回到列表时刷新一次：标题可能刚被首个 prompt 生成，`running` 也可能变了。
      unawaited(_load());
    }));
  }

  void _openSettings({String? section}) {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => SettingsScreen(
        registry: widget.boot.plugins,
        darkMode: widget.dark,
        onDarkModeChanged: widget.onDarkChanged,
        // 「让 Agent 帮我创建预设模式」的落点：关闭设置页 → 新建会话 →
        // 把草稿提示词预填进输入框。
        onCreateSessionWithDraft: _newChatWithDraft,
        // 桌面/测试没有内嵌运行时：那一行显示「未接入」而不是抄一句假状态。
        runtimeStatus: HostBootstrap.isSupported ? HostBootstrap.status : null,
        // 插件列表 / 安装入口的数据源。空的时候设置页会说明「运行时未连接」，
        // 而不是显示一份空的「已安装插件」——后者看起来像插件被删光了。
        bridge: _bridge,
        // 运行期 UI 导出诊断：出问题时用户能自查「到底导没导出」。
        slotInfo: widget.slotInfo,
        // 与侧栏共用一份偏好存储（见 _store 的注释）。
        store: _store,
        // 侧栏账号菜单的「登录 DeepSeek 账号」直接落到账号分区；其余入口照旧
        // 从「通用设置」开始。
        initialSection: section,
      ),
    )).then((_) {
      // 设置页里可能登录 / 退出了账号：回来后把侧栏左下角那一份刷新一下。
      if (!mounted) return;
      // 设置页与侧栏共用 `_store`：用户可能在「沙箱设置 → 侧栏入口」里改了
      // 「沙箱文件」摆在哪 —— 回到主界面立刻重绘，让侧栏读到的偏好生效。
      setState(() {});
      unawaited(_account?.load());
    });
  }

  /// 「登录 DeepSeek 账号」：打开设置页并直接落在账号分区。
  void _openAccountSettings() => _openSettings(section: 'account');

  /// 宽屏主区域切到某个全局面板（不压栈 —— 侧栏保持可见）。
  void _openPanel(SessionPanel panel, {bool focusDiscover = false}) {
    setState(() {
      _panel = panel;
      _panelDiscover = panel == SessionPanel.plugins && focusDiscover;
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final list = SessionListScreen(
      sessions: _sessions,
      loading: _loading,
      error: _error,
      // 手动重试就是「我现在要看」，不再走退避：立刻给结果，失败就报失败。
      onRefresh: () => _load(autoRetry: false),
      onOpen: _openChat,
      onCreate: _newChat,
      onCreateWithDraft: _newChatWithDraft,
      // 「添加工作区」：选目录 → 用该 cwd 建会话 → 进对话（与新建会话同一条路由）。
      onCreateInDirectory: _newChatInDirectory,
      onOpenSettings: _openSettings,
      // 面板行「插件」压栈的那一页要这两个：bridge 决定能不能读列表/启停，
      // registry 是它每张卡片展开区里的构建期兼容性快照。
      bridge: _bridge,
      registry: widget.boot.plugins,
      slotInfo: widget.slotInfo,
      // 手动排序的顺序存这一份（`sessions.manualOrder`），与设置页共用同一个实例。
      store: _store,
      archive: _archive,
      header: _shellSlots == null
          ? null
          : Padding(
              padding: const EdgeInsets.fromLTRB(12, 2, 12, 4),
              child: SlotHost(
                bundle: _shellSlots!,
                name: 'app.status',
                onEventPayload: (id, data) => widget.onSlotEvent?.call(id, data),
              ),
            ),
    );

    // 首启权限引导：包在主界面外面，需要时压栈一页。
    //
    // `autoShow` 跟着 `HostBootstrap.isSupported` 走：桌面与 widget 测试没有这些
    // 系统授权，弹出来只会让每一个无关测试都多一页、让桌面用户看到一堆点不动的行。
    return PermissionOnboardingGate(
      autoShow: HostBootstrap.isSupported,
      store: _store,
      child: LayoutBuilder(builder: (context, constraints) {
        // 与 `_wide` 同一个判定（方向感知）：横屏手机宽 700–900，只看宽度会把它
        // 当窄屏，左侧栏永远出不来。
        final wide = _isWideLayout(constraints.maxWidth, MediaQuery.of(context).orientation);
        if (!wide) return list;

        // 右侧栏（`sidebar.right`）：宽度按上游 `computeColumns` 算（见
        // `right_sidebar.dart` 的 RightbarMetrics），0 = **这一列不存在**。
        //
        // 两条闸门都要过才建列：
        //   * 得有选中会话 —— 上游右栏是"会话绑定"的（`rightbar.session`）；
        //   * 得真的有 tab —— 上游没有 tab 时 `cols.rightbar` 也是 0
        //     （client.js:359 的 `data-rightbar-collapsed`），整列消失而不是留空。
        //
        // 面板（插件 / 自动化任务）占着主区域时右栏也藏起来：那时中间那一块是
        // 整页内容，再挤一列 576 宽的右栏会把它压得没法用。
        final panel = _panel;
        final rightTabs = RightPanelTabs.of(_shellSlots);
        final selected = _selected;
        final rightWidth = panel != null || selected == null || rightTabs.isEmpty
            ? 0.0
            // 收起成 rail 时左栏只占 56（上游 `computeColumns` 的 collapsedWidth），
            // 传 0 让它自己取这个值 —— 传 56 会被夹到 264，右栏白少 200 宽。
            : RightbarMetrics.widthFor(
                constraints.maxWidth,
                sidebar: _rail ? 0 : DshTokens.sidebarWidth,
              );

        final pending = _takePendingInjection();
        final Widget conversation = selected == null
            ? _BlankConversation(
                // 空白页（无选中会话）就是新会话页：发送时建一个会话并把用户
                // 输入带过去自动发出。
                onSend: (text) => _newChat(draft: text, sendInitialDraft: true),
              )
            : _Conversation(
                key: ValueKey(selected.id),
                session: selected,
                bridge: _bridge,
                composerLeading: widget.composerLeading,
                initialDraft: pending.draft,
                sendInitialDraft: pending.send,
                slots: _shellSlots,
                onSlotEvent: widget.onSlotEvent,
                // 右栏由本层负责时，聊天页顶部不再给"打开面板"的按钮
                // （宽屏已经看得见，多一个入口只会让人以为能开第二个）。
                rightPanelInShell: rightWidth > 0,
                // 三点菜单的归档 / 恢复 / 新建会话 / 设置。宽屏没有抽屉和左上
                // 菜单按钮（侧栏本来就常驻），所以 sidebarDrawer 不传。
                isArchived: _archive?.isArchived(selected.id) ?? false,
                sessionRunning: selected.running,
                onArchive: (stopActivity) => _archiveSession(selected, stopActivity),
                onRestore: () => _unarchiveSession(selected),
                onNewChat: () => _newChat(),
                onOpenSettings: _openSettings,
              );

        // 主区域：有面板就换成面板页，没有就是对话区。
        //
        // 对话区**不卸载**（`Offstage` + `TickerMode`）：ChatScreen 里挂着这一轮
        // 已渲染的消息和输入框里的草稿，直接换掉会让用户从插件页回来发现"对话
        // 空了"（历史没回读的接口，`SessionStore` 是空的）。`_selected` 不动，
        // 所以关掉面板回到的就是原来那条会话。
        final Widget center = panel == null
            ? conversation
            : Stack(
                fit: StackFit.expand,
                children: [
                  Offstage(
                    offstage: true,
                    child: TickerMode(enabled: false, child: conversation),
                  ),
                  _panelPage(panel),
                ],
              );

        // 第三列本体：底色 bg-base + 左侧 0.5 描边，照上游
        // `.pI_x6G_rightbarCol{background:bg-base}` 与
        // `._tabHost{border-left:.5px solid border-l4}`。
        final right = <Widget>[
          if (rightWidth > 0)
            Container(
              key: const Key('right-column'),
              width: rightWidth,
              decoration: BoxDecoration(
                color: t.bgBase,
                border: Border(
                  left: BorderSide(color: t.borderL4, width: DshTokens.hairline),
                ),
              ),
              child: RightSidebarPanel(
                bundle: _shellSlots,
                onEventPayload: widget.onSlotEvent,
              ),
            ),
        ];

        // 三栏：侧栏 / 竖线 / 中栏（对话或面板） / 右栏。
        if (_rail) {
          return Scaffold(
            body: Row(
              children: [
                _Rail(
                  onExpand: () => setState(() => _rail = false),
                  onCreate: _newChat,
                  onSettings: _openSettings,
                  onOpenAccount: _openAccountSettings,
                  account: _account,
                ),
                VerticalDivider(width: DshTokens.hairline, thickness: DshTokens.hairline, color: t.borderL1),
                Expanded(child: center),
                ...right,
              ],
            ),
          );
        }
        return Scaffold(
          body: Row(
            children: [
              SizedBox(
                width: DshTokens.sidebarWidth,
                child: SessionListScreen(
                  sessions: _sessions,
                  loading: _loading,
                  error: _error,
                  // 手动重试就是「我现在要看」，不再走退避：立刻给结果，失败就报失败。
                  onRefresh: () => _load(autoRetry: false),
                  onOpen: _openChat,
                  onCreate: _newChat,
                  onCreateWithDraft: _newChatWithDraft,
                  onCreateInDirectory: _newChatInDirectory,
                  onOpenSettings: _openSettings,
                  onOpenAccount: _openAccountSettings,
                  // 宽屏接管面板切换：点「插件 / 自动化任务」不压栈，右侧主区域
                  // 换页、侧栏保持可见（原版行为）。窄屏不传，走压栈。
                  onOpenPanel: _openPanel,
                  activePanel: _panel,
                  bridge: _bridge,
                  registry: widget.boot.plugins,
                  slotInfo: widget.slotInfo,
                  // 窄屏侧栏也拿同一份：顺序在宽窄两种形态之间是同一个。
                  store: _store,
                  archive: _archive,
                  account: _account,
                  embedded: true,
                  activeId: _selected?.id,
                  onCollapse: () => setState(() => _rail = true),
                  header: _shellSlots == null
                      ? null
                      : Padding(
                          padding: const EdgeInsets.fromLTRB(12, 2, 12, 4),
                          child: SlotHost(
                            bundle: _shellSlots!,
                            name: 'app.status',
                            onEventPayload: (id, data) => widget.onSlotEvent?.call(id, data),
                          ),
                        ),
                ),
              ),
              VerticalDivider(width: DshTokens.hairline, thickness: DshTokens.hairline, color: t.borderL1),
              Expanded(child: center),
              ...right,
            ],
          ),
        );
      }),
    );
  }

  /// 主区域上的面板页（插件 / 自动化任务）。
  ///
  /// key 带面板名与「是否落发现页」：从「更多 → 浏览更多插件」进来时换一个 key，
  /// [PluginCenterScreen] 才会按 `focusDiscover: true` 重建并直接打开市场页。
  Widget _panelPage(SessionPanel panel) {
    switch (panel) {
      case SessionPanel.plugins:
        return PluginCenterScreen(
          key: ValueKey('main-panel-plugins-${_panelDiscover ? 'discover' : 'default'}'),
          bridge: _bridge,
          registry: widget.boot.plugins,
          slotInfo: widget.slotInfo,
          focusDiscover: _panelDiscover,
          // 同一份偏好存储：插件页的「网页视图」开关写 settings.json，自造实例
          // 会用旧快照盖掉这里刚写的手动排序。
          settingsStore: _store,
        );
      case SessionPanel.schedules:
        return SchedulesPage(
          key: const ValueKey('main-panel-schedules'),
          bridge: _bridge,
          // 主区域里的这一页不是一个路由：没有栈可退，返回箭头会把整个主界面
          // 弹掉。离开面板的方式是点侧栏的会话行或另一个面板。
          showBack: false,
        );
      case SessionPanel.sandboxFiles:
        return const SandboxFilesScreen(
          key: ValueKey('main-panel-sandbox-files'),
          // 同 schedules：主区域里没有栈可退。
          showBack: false,
        );
    }
  }
}

/// 宽屏但没有选中会话时的中栏 —— 就是桌面端那个「新会话」空页。
///
/// 之前这里只给一句「选一个会话，或新建一个」是因为没有从空白页直接建会话的
/// 接口；现在发送回调走 `_newChat(draft: text, sendInitialDraft: true)`，视觉与
/// 交互都和 [ChatScreen] 的 hero 完全一致（共用 [NewSessionView]）。
class _BlankConversation extends StatefulWidget {
  /// 用户在输入框点发送时回调（text 已 trim，非空）。
  final Future<void> Function(String text) onSend;

  const _BlankConversation({required this.onSend});

  @override
  State<_BlankConversation> createState() => _BlankConversationState();
}

class _BlankConversationState extends State<_BlankConversation> {
  final _input = TextEditingController();
  final _focus = FocusNode();
  final _client = MockDshClient();
  String? _model;
  bool _sending = false;

  @override
  void dispose() {
    _input.dispose();
    _focus.dispose();
    _client.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final text = _input.text.trim();
    if (text.isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      await widget.onSend(text);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return NewSessionView(
      controller: _input,
      focus: _focus,
      cwd: null,
      busy: _sending,
      onSend: _submit,
      models: _client.models,
      model: _model,
      onModelChange: (v) => setState(() => _model = v),
    );
  }
}

/// 宽屏路径里「草稿 + 是否自动发送」的临时携带物（见 [_MainState._pendingInjection]）。
class _PendingComposition {
  final String? draft;
  final bool send;

  const _PendingComposition(this.draft, this.send);
}

/// 一个已经在对话区里的会话。client/store 跟着这一栏活着：换会话时
/// `ValueKey` 变，旧的一份被 dispose，不会把上一个会话的订阅带过来。
class _Conversation extends StatefulWidget {
  final SessionSummary session;
  final UnixHarnessBridge? bridge;
  final Widget? composerLeading;

  /// 建好后预填进输入框的草稿（见 ChatScreen.initialDraft）。
  final String? initialDraft;

  /// 预填草稿后是否自动发送（见 ChatScreen.sendInitialDraft）。
  final bool sendInitialDraft;

  /// 插件 UI 那一份：右栏从它取 `sidebar.right.pane.tab`。
  final SlotBundle? slots;

  /// 插件事件回 Node 的出口（右栏里的按钮 / 输入 / 网页视图导航都走它）。
  final void Function(String eventId, Map<String, dynamic>? data)? onSlotEvent;

  /// 宽屏右栏由外壳（本文件的三栏）负责；false 时聊天页顶部要自己给入口。
  final bool rightPanelInShell;

  /// 三点菜单：归档 / 恢复 / 新建会话 / 设置（详见 [ChatScreen] 的同名字段）。
  final bool isArchived;
  final bool sessionRunning;
  final Future<bool> Function(bool stopActivity)? onArchive;
  final Future<bool> Function()? onRestore;
  final Future<void> Function()? onNewChat;
  final VoidCallback? onOpenSettings;

  const _Conversation({
    super.key,
    required this.session,
    this.bridge,
    this.composerLeading,
    this.initialDraft,
    this.sendInitialDraft = false,
    this.slots,
    this.onSlotEvent,
    this.rightPanelInShell = false,
    this.isArchived = false,
    this.sessionRunning = false,
    this.onArchive,
    this.onRestore,
    this.onNewChat,
    this.onOpenSettings,
  });

  @override
  State<_Conversation> createState() => _ConversationState();
}

class _ConversationState extends State<_Conversation> {
  late final SessionStore _store = SessionStore();
  late final DshClient _client = widget.bridge == null
      ? MockDshClient()
      : HarnessDshClient(widget.bridge!, sessionId: widget.session.id);

  @override
  void dispose() {
    _client.dispose();
    _store.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ChatScreen(
      store: _store,
      client: _client,
      title: widget.session.title,
      composerLeading: widget.composerLeading,
      initialDraft: widget.initialDraft,
      sendInitialDraft: widget.sendInitialDraft,
      cwd: widget.session.cwd,
      bridge: widget.bridge,
      sessionId: widget.session.id,
      slots: widget.slots,
      onSlotEvent: widget.onSlotEvent,
      rightPanelInShell: widget.rightPanelInShell,
      isArchived: widget.isArchived,
      sessionRunning: widget.sessionRunning,
      onArchive: widget.onArchive,
      onRestore: widget.onRestore,
      onNewChat: widget.onNewChat,
      onOpenSettings: widget.onOpenSettings,
    );
  }
}

/// 收起后的侧栏：56px，只有图标。
///
/// 原版在 768px 以上保留这条轨，而不是把侧栏整个藏掉 —— 打开新会话和回设置
/// 这两个动作不该因为「屏幕窄了一点」而变成两次点击。
///
/// 几何与配色都照上游 `dsh-client-ui-sidebar/lib/client.js` 的 `.collapsed` 规则：
///
///   * 收起态第一颗按钮**不是闪电图标**，而是品牌鲸鱼：
///     `renderSlot("sidebar.brand.mark", {size:24}, {fallback: <FishLogo size:24>})`
///     包在 `.railMark{display:inline-flex;justify-content:center;align-items:center}` 里；
///   * 没有实心底、没有描边：`.iconButton{background:0 0;border:none}`，只有
///     hover 才上底色（`@media (hover:hover){.iconButton:hover{background-color:
///     var(--dsw-alias-interactive-bg-hover)}}`）；之前那个「黑底白闪电」是自创的；
///   * 尺寸是 36×36、圆角 `--dsw-radius-md`：
///     `.collapsed .iconButton{border-radius:var(--dsw-radius-md);width:36px;height:36px}`；
///   * 图标色是主文字色而不是次级色：`.collapsed .iconButton{color:
///     var(--dsw-alias-label-primary)}`；
///   * 收起态的根内边距单独一条：`.root.collapsed{padding:18px 10px 6px}`
///     —— 56 − 10 − 10 = 36，正好是一颗方块的宽度，所以方块贴满内容区、靠左排。
class _Rail extends StatelessWidget {
  final VoidCallback onExpand;
  final Future<void> Function()? onCreate;
  final VoidCallback? onSettings;
  final VoidCallback? onOpenAccount;
  final AccountStore? account;

  const _Rail({
    required this.onExpand,
    this.onCreate,
    this.onSettings,
    this.onOpenAccount,
    this.account,
  });

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Container(
      width: DshTokens.sidebarRail,
      color: t.sidebarFill,
      // 上游收起态是 `padding:18px 10px 6px`（不是展开态的 `6px 8px`）。
      padding: const EdgeInsets.fromLTRB(10, 18, 10, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _RailButton(
            key: const Key('rail-expand'),
            tooltip: '展开侧栏',
            onTap: onExpand,
            // 24 的官方鲸鱼标，颜色跟 `--dsw-alias-label-primary`（= currentColor）。
            child: FishLogo(size: 24, color: t.labelPrimary),
          ),
          // 上游 `.collapsed .newSession{margin:0 0 12px}` + logoRow 的
          // `margin-bottom:12px`：两颗方块之间就是 12。
          const SizedBox(height: 12),
          _RailButton(
            key: const Key('rail-new'),
            tooltip: '新建会话',
            onTap: onCreate == null ? null : () => unawaited(onCreate!()),
            // 收起态侧栏的新会话键是 `IconNewChatOutlineRegular size:18`
            // （dsh-client-ui-sidebar/lib/client.js:495 的非 wide 分支）。
            child: DshIcon(DshGlyphs.newChat, size: 18, color: t.labelPrimary),
          ),
          const Spacer(),
          // 底部的「设置」在收起态也是账号启动器：已登录是头像，未登录是省略号
          // （原版 `AccountMenu` 的 `data-collapsed=true` 形态）。
          KeyedSubtree(
            key: const Key('rail-account'),
            child: AccountLauncher(
              expanded: false,
              account: account,
              onOpenSettings: onSettings,
              onOpenAccount: onOpenAccount,
            ),
          ),
        ],
      ),
    );
  }
}

/// 轨上一颗 36×36 的图标按钮（上游 `.collapsed .iconButton`）。
///
/// 收一个 widget 而不是 `IconData`：收起态第一颗是鲸鱼标（`FishLogo`），不是
/// Material 图标，两者没法用同一个 `IconData` 表达。
class _RailButton extends StatelessWidget {
  final Widget child;
  final String tooltip;
  final VoidCallback? onTap;

  const _RailButton({super.key, required this.child, required this.tooltip, this.onTap});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(DshTokens.radiusMd),
        // 上游只在 hover 给底色，静息态是透明的。
        hoverColor: t.interactiveHover,
        child: SizedBox(
          width: 36,
          height: 36,
          child: Center(child: child),
        ),
      ),
    );
  }
}
