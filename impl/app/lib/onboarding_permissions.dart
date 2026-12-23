// SPDX-License-Identifier: AGPL-3.0-only
/// 首启权限引导：通知、无障碍（手机助手）、忽略电池优化，外加一条「后台运行」说明。
///
/// 为什么要有这一页：这三项授权缺任何一项，App 的行为都会变得**看起来像坏了** ——
/// 通知不开，解包三分钟里屏幕上没有任何「它在干活」的信号；无障碍不开，模型能看见
/// 手机助手工具但每次调用都返回 `phone-a11y-disabled`；电池优化不管，「划掉」「息屏
/// 太久」都会让本地运行时被系统收走。三项都要用户自己去系统设置里点，所以这一页的
/// 每一行都必须是**能直接跳过去**的按钮，而不是一段说明。
///
/// 三条硬规则：
///
///   1. **不用 Material 默认 Dialog**。默认对话框是 M3 的紫色标题 + 圆角阴影，和这个
///      壳层用 [DshTokens] 搭出来的黑白界面完全是两套语言。这里是一整页，与设置页
///      同底色、同卡片、同 hairline。
///   2. **状态是真的**。每一行右侧显示的是现查的系统状态（[PermissionSnapshot]），
///      跳出去再从系统设置回来会重新查一次（`resumed`）。不做「点过就当开了」。
///   3. **只出现一次**。写完 [SettingsKeys.onboardingPermissionsDone] 就不再自动弹；
///      设置 → 通用设置 → 权限 里可以随时再看一遍（那一行以前是禁用行）。
///
/// 版本分支是这一页最容易写错的地方，单独说明：
///
///   * 通知：API 33（Android 13）起 `POST_NOTIFICATIONS` 是**运行时权限**，能弹系统
///     授权框，但只能由 Activity 发（[PermissionsClient.requestNotificationPermission]
///     → 原生 `requestPermissions`）；API 28-32 装了就有权限，用户关掉过只能去设置页
///     （`ACTION_APP_NOTIFICATION_SETTINGS`，带 `EXTRA_APP_PACKAGE`）。minSdk 是 28，
///     两条都必须有，缺一条就有一大半设备点了没反应。
///   * 无障碍：`ACTION_ACCESSIBILITY_SETTINGS` 全版本一致，失败回退应用详情页。
///   * 电池优化：`ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` 从 API 23 起有，
///     需要清单里声明 `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`；查询用
///     `PowerManager.isIgnoringBatteryOptimizations`，已授权时这一行显示「已允许」
///     并收起按钮 —— 再跳一次只会让用户以为没生效。
library onboarding_permissions;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'dsh_tokens.dart';
import 'sandbox_client.dart';
import 'settings_prefs.dart';

/// 一次读取的系统授权状态。
///
/// [supported] 是「这个构建有没有原生实现」：桌面与 `flutter test` 拿不到通道时为
/// false，页面据此显示一行「当前平台没有这些系统授权」而不是四个假状态。
class PermissionSnapshot {
  /// 当前平台是否有原生实现（Android 上恒为 true）。
  final bool supported;

  /// `Build.VERSION.SDK_INT`。**只用于分支**，不显示给用户 —— 用户不知道自己的
  /// 设备是 API 33 还是 34，写上去只会让人来问「我这是几」。
  final int sdkInt;

  /// 通知是否**会显示**（原生 `NotificationManager.areNotificationsEnabled`）。
  final bool notification;

  /// 手机助手的无障碍服务是否已在系统里打开。
  final bool a11y;

  /// 是否已被排除在电池优化之外（`isIgnoringBatteryOptimizations`）。
  final bool batteryUnrestricted;

  const PermissionSnapshot({
    required this.supported,
    required this.sdkInt,
    required this.notification,
    required this.a11y,
    required this.batteryUnrestricted,
  });

  /// 通道不可用时的「未知」：三项都不假装已开启。
  static const PermissionSnapshot unavailable = PermissionSnapshot(
    supported: false,
    sdkInt: 0,
    notification: false,
    a11y: false,
    batteryUnrestricted: false,
  );

  /// 原生侧回的是 `Map<String, dynamic>`；缺字段按未授权处理，**不抛** ——
  /// 一个字段缺失让引导页白屏，比显示一个保守的「未开启」糟得多。
  factory PermissionSnapshot.fromMap(Map<String, dynamic> map) {
    return PermissionSnapshot(
      supported: map['supported'] == true,
      sdkInt: map['sdkInt'] is int ? map['sdkInt'] as int : 0,
      notification: map['notification'] == true,
      a11y: map['a11y'] == true,
      batteryUnrestricted: map['batteryUnrestricted'] == true,
    );
  }

  PermissionSnapshot copyWith({
    bool? supported,
    int? sdkInt,
    bool? notification,
    bool? a11y,
    bool? batteryUnrestricted,
  }) {
    return PermissionSnapshot(
      supported: supported ?? this.supported,
      sdkInt: sdkInt ?? this.sdkInt,
      notification: notification ?? this.notification,
      a11y: a11y ?? this.a11y,
      batteryUnrestricted: batteryUnrestricted ?? this.batteryUnrestricted,
    );
  }
}

/// `ai.dsh/host` 上引导页要用的几个方法。
///
/// 与 [PhoneControlClient] 同一个通道、同一种写法：只做调用 + 类型收窄，业务判断
/// 全在页面里。抛出的异常原样交给调用方 —— 跳转失败必须让用户看到原因。
class PermissionsClient {
  const PermissionsClient({this.channel = hostChannel});

  /// `ai.dsh/host` —— 与 `host_boot.dart` / `settings_prefs.dart` 同一个通道。
  /// 写成静态常量是为了让测试能挂假 handler 而不用先造一个实例。
  static const MethodChannel hostChannel = MethodChannel('ai.dsh/host');

  final MethodChannel channel;

  /// 读一次三项状态。
  ///
  /// 超时是必须的（与 [PhoneControlClient.read] 同一个理由）：通道没实现时
  /// `MethodChannel` 的 Future 在某些环境里永远不会完成，页面就停在一个转圈上。
  Future<PermissionSnapshot> read() async {
    try {
      final map = await channel
          .invokeMapMethod<String, dynamic>('permissionStatus')
          .timeout(const Duration(seconds: 3));
      if (map == null) return PermissionSnapshot.unavailable;
      return PermissionSnapshot.fromMap(map);
    } on MissingPluginException {
      return PermissionSnapshot.unavailable;
    } on TimeoutException {
      return PermissionSnapshot.unavailable;
    } on PlatformException {
      return PermissionSnapshot.unavailable;
    } catch (_) {
      return PermissionSnapshot.unavailable;
    }
  }

  /// 只回答「这个构建有没有原生实现」，**不带超时**。
  ///
  /// 与 [read] 分开是刻意的：超时会创建一个 `Timer`，而探测发生在还没有页面的
  /// 时候 —— 在一个没有原生实现的环境里（桌面、`flutter test`）那个计时器会一直
  /// 挂到进程结束，在测试里表现为「widget 树拆了还有 Timer 在跑」。探测不需要
  /// 超时：它的失败形态是「不弹这一页」，慢一点没有代价。
  Future<bool> hasNativeSupport() async {
    try {
      final map = await channel.invokeMapMethod<String, dynamic>('permissionStatus');
      return map != null && map['supported'] == true;
    } catch (_) {
      return false;
    }
  }

  /// API 33+：请原生侧发 `POST_NOTIFICATIONS` 运行时授权请求。
  Future<void> requestNotificationPermission() async {
    await channel
        .invokeMethod<bool>('requestNotificationPermission')
        .timeout(const Duration(seconds: 5));
  }

  /// API < 33（以及用户拒绝过、系统不再弹窗的任何版本）：跳本应用的通知设置页。
  Future<void> openNotificationSettings() async {
    await channel
        .invokeMethod<bool>('openNotificationSettings')
        .timeout(const Duration(seconds: 5));
  }

  /// 无障碍设置页（失败时原生会退到应用详情页，两者都失败才抛）。
  Future<void> openAccessibilitySettings() async {
    await channel
        .invokeMethod<bool>('openAccessibilitySettings')
        .timeout(const Duration(seconds: 5));
  }

  /// 电池优化白名单请求。
  Future<void> openBatteryOptimizationSettings() async {
    await channel
        .invokeMethod<bool>('openBatteryOptimizationSettings')
        .timeout(const Duration(seconds: 5));
  }
}

/// 这一页的「要不要展示」判定：读一次偏好，没标记过就要展示。
///
/// 单独抽出来是因为有两个调用方（首启的 [PermissionOnboardingGate] 与测试），
/// 而且「什么算看过」这个判定不该散落在两处。
Future<bool> needsPermissionOnboarding(SettingsStore store) async {
  await store.load();
  return !store.boolOf(SettingsKeys.onboardingPermissionsDone);
}

/// 首启挂载点：包住主界面，需要时把引导页压栈。
///
/// 为什么是 `push` 而不是替换 `home`：主界面已经在跑（会话列表在加载、运行时在
/// 解包），替换根 widget 会把它们全部重建一遍；压栈只是盖一层，返回后原样还在。
class PermissionOnboardingGate extends StatefulWidget {
  /// 主界面。
  final Widget child;

  /// 偏好存储。null = 现造一个（走 `ai.dsh/host` 的 `paths`）。
  final SettingsStore? store;

  /// 注入点：测试里传一个假 client，就能断言「点了哪一行发了哪个通道调用」。
  final PermissionsClient? client;

  /// 注入点：Linux 沙箱的通道封装。测试传个假实现，就能断言首启自动安装。
  final SandboxClient sandboxClient;

  /// 是否自动检查并弹出。桌面 / widget 测试传 false：那里没有这些系统授权，
  /// 弹出来只会让每一个无关测试都多出一页。
  final bool autoShow;

  const PermissionOnboardingGate({
    super.key,
    required this.child,
    this.store,
    this.client,
    this.sandboxClient = const SandboxClient(),
    this.autoShow = true,
  });

  @override
  State<PermissionOnboardingGate> createState() => _PermissionOnboardingGateState();
}

class _PermissionOnboardingGateState extends State<PermissionOnboardingGate> {
  /// 只检查一次。build 会跑很多遍（主题、字号、slot 更新都会触发），
  /// 没有这个标志位，一次「完成」之后返回主界面就会再弹一遍。
  bool _checked = false;

  @override
  void initState() {
    super.initState();
    if (!widget.autoShow) return;
    // 首帧之后才 push：initState 里拿不到 Navigator（这个 widget 的位置在
    // MaterialApp.home 下面，此时还没被挂到 Overlay 上）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_maybeShow());
    });
  }

  Future<void> _maybeShow() async {
    if (_checked || !mounted) return;
    _checked = true;
    final store = widget.store ?? SettingsStore();
    if (!await needsPermissionOnboarding(store)) {
      // 老用户（引导已经过）升级后的首次启动：不再弹引导页，但沙箱仍然要自动
      // 装一次。fire-and-forget —— 它不阻塞主界面展示，任何异常也不影响启动。
      unawaited(_maybeAutoInstallSandbox(store));
      return;
    }
    if (!mounted) return;

    // 第二道闸：**真的有原生实现**才弹。
    //
    // 这一页每一项都只能跳系统页，没有通道时它是一屏点不动的行。桌面版与
    // widget 测试都走到这里（它们没有 `ai.dsh/host`），所以先探一次再决定。
    // 探测失败时**不写标记** —— 真机第一次启动仍然会正常出现。
    final client = widget.client ?? const PermissionsClient();
    if (!await client.hasNativeSupport()) return;
    if (!mounted) return;

    await Navigator.of(context).push<void>(MaterialPageRoute(
      builder: (_) => OnboardingPermissionsScreen(
        store: store,
        client: client,
        sandboxClient: widget.sandboxClient,
      ),
    ));
  }

  /// 老用户升级后的「首启自动装一次 Linux 沙箱」。
  ///
  /// 只在 [SettingsKeys.sandboxFirstRunHandled] 还没写过时跑一次：先写标记，
  /// 再去问状态。写标记在询问之前是刻意的 —— 即使没有通道（桌面 / 测试）或
  /// 读取失败，也标记成「处理过」，避免以后每次启动都反复尝试。
  ///
  /// 条件 `available && !ready && !busy`：已经装好、正在装、或这台设备不支持
  /// 都不该再发一次安装请求；失败后不自动重试，用户可在 设置 → 通用设置 →
  /// Linux 沙箱 里手动重试。
  Future<void> _maybeAutoInstallSandbox(SettingsStore store) async {
    if (store.boolOf(SettingsKeys.sandboxFirstRunHandled)) return;
    store.putBool(SettingsKeys.sandboxFirstRunHandled, true);
    // 立刻等落盘：进程在这一刻被强杀时，内存里的标记还没写进文件，下次启动
    // 又会当成「没处理过」重跑一遍。测试用内存 store，flush 是空实现。
    await store.flush();
    try {
      final status = await widget.sandboxClient.status();
      if (status.available && !status.ready && !status.busy) {
        unawaited(
          widget.sandboxClient.install().catchError((_) => SandboxStatus.unavailable),
        );
      }
    } catch (_) {
      // 没有通道（桌面 / 测试）或平台异常：静默跳过，不影响正常启动。
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// 一行的动作结果。[_OnboardingPermissionsScreenState._run] 用它决定错误文案。
class _ActionOutcome {
  final bool ok;
  final String? message;

  const _ActionOutcome.ok() : ok = true, message = null;
  const _ActionOutcome.failed(this.message) : ok = false;
}

/// 权限引导整页。
class OnboardingPermissionsScreen extends StatefulWidget {
  /// 注入点：测试传假 client / 假 store。
  final PermissionsClient? client;
  final SettingsStore? store;

  /// 注入点：Linux 沙箱的通道封装（测试传假实现）。
  final SandboxClient sandboxClient;

  /// 结束回调（两个按钮都会调）。测试靠它断言「点了确实收尾了」。
  final VoidCallback? onFinished;

  const OnboardingPermissionsScreen({
    super.key,
    this.client,
    this.store,
    this.sandboxClient = const SandboxClient(),
    this.onFinished,
  });

  @override
  State<OnboardingPermissionsScreen> createState() => _OnboardingPermissionsScreenState();
}

class _OnboardingPermissionsScreenState extends State<OnboardingPermissionsScreen>
    with WidgetsBindingObserver {
  late final PermissionsClient _client = widget.client ?? const PermissionsClient();
  late final SettingsStore _store = widget.store ?? SettingsStore();

  PermissionSnapshot _status = PermissionSnapshot.unavailable;
  SandboxStatus _sandbox = SandboxStatus.unavailable;

  /// 沙箱状态是否已经读到过一次（成功或异常都算读过）。
  ///
  /// 没有这一个标志位的话，[_sandbox] 的初值 `unavailable` 与「真的不支持」长得
  /// 一模一样：用户在 [_refreshSandbox] 返回之前就点了「完成 / 稍后再说 / 关闭」，
  /// [_triggerSandboxInstall] 会看到 `available == false` 而跳过安装，而 handled
  /// 标记此时已经写下去了 —— 默认下载就这么漏掉了，之后再也不会自动补。
  bool _sandboxLoaded = false;

  /// 引导页上的 Linux 沙箱开关。默认 **打开**：新装用户完成引导即开始下载安装。
  bool _sandboxEnabled = true;

  bool _loading = true;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
    // 沙箱状态单独读、不挡页面：读不到 / 通道抛异常时按 unavailable 处理。
    unawaited(_refreshSandbox());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// 从系统设置 / 系统授权框回来时重查三项状态。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_refresh());
      unawaited(_refreshSandbox());
    }
  }

  Future<void> _refresh() async {
    final status = await _client.read();
    if (!mounted) return;
    setState(() {
      _status = status;
      _loading = false;
    });
  }

  /// 顺带读一次沙箱状态。任何异常（无通道 / 平台错误 / 回包不对）都按
  /// [SandboxStatus.unavailable] 处理：引导页不能因为沙箱读不到而白屏。
  Future<void> _refreshSandbox() async {
    SandboxStatus sandbox;
    try {
      sandbox = await widget.sandboxClient.status();
    } catch (_) {
      sandbox = SandboxStatus.unavailable;
    }
    // 无论读到的是状态还是异常，这一次读取都算「有结果了」。
    _sandboxLoaded = true;
    if (!mounted) return;
    setState(() => _sandbox = sandbox);
  }

  /// 执行一次跳转，失败就把原生给的原因显示出来（页面顶部一行，不是 SnackBar：
  /// 用户可能正盯着中间那一行按钮，SnackBar 在底部一闪而过）。
  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    _ActionOutcome outcome;
    try {
      await action();
      outcome = const _ActionOutcome.ok();
    } on MissingPluginException {
      outcome = const _ActionOutcome.failed('当前平台没有系统授权实现');
    } on PlatformException catch (e) {
      outcome = _ActionOutcome.failed(e.message ?? '跳转失败');
    } catch (e) {
      outcome = _ActionOutcome.failed('跳转失败：$e');
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = outcome.message;
    });
    // 系统授权框弹出时 Activity 会 pause；有些 ROM 的「设置页」其实是同一个进程内
    // 的 Activity，`resumed` 不会来。刷新一次是为了让这一行别停在旧状态上 ——
    // 读的是同步的小文件/系统服务，多读一次没有代价。
    if (outcome.ok) unawaited(_refresh());
  }

  Future<void> _onNotificationTap() async {
    // API 33 起 POST_NOTIFICATIONS 是运行时权限：系统弹窗由 Activity 发（原生侧
    // `requestPermissions`）。28-32 装了就有，用户手动关掉过只能去设置页开回来。
    if (_status.sdkInt >= 33) {
      await _run(_client.requestNotificationPermission);
      return;
    }
    await _run(_client.openNotificationSettings);
  }

  Future<void> _onA11yTap() => _run(_client.openAccessibilitySettings);

  Future<void> _onBatteryTap() => _run(_client.openBatteryOptimizationSettings);

  /// 收尾：写标记（两个按钮都写）→ 落盘 → 返回。
  ///
  /// 「稍后再说」也写 `true`：这一页是首启引导，不是每次启动的提醒。用户明确说
  /// 「稍后」之后每次启动都再弹一遍，那不叫稍后，那叫纠缠。想看可以自己进设置。
  Future<void> _finish() async {
    if (_busy) return;
    setState(() => _busy = true);
    _store.putBool(SettingsKeys.onboardingPermissionsDone, true);
    // 沙箱首启标记与权限引导标记一起写：写完就不再自动处理（删掉后保持删除）。
    _store.putBool(SettingsKeys.sandboxFirstRunHandled, true);
    // 等落盘：用户点了「完成」之后可能立刻在最近任务里划掉应用。
    await _store.flush();
    // 用户没关掉沙箱开关、且当前既没装好也没在跑 → 立刻开始后台安装。
    // fire-and-forget：不阻塞 pop，异常吞掉（失败可由设置页重试）。
    if (_sandboxEnabled) _triggerSandboxInstall();
    if (!mounted) return;
    widget.onFinished?.call();
    Navigator.of(context).maybePop();
  }

  /// 该不该在收尾时开始安装：设备支持、尚未就绪、当前没有在跑。
  ///
  /// 状态还没读回来（[_sandboxLoaded] 为 false）时**不看 status**，直接按开关发一次：
  /// 此刻 [_sandbox] 还是初值 `unavailable`，按它判断会把新装用户的默认下载漏掉。
  /// 多发一次是安全的 —— `install` 是幂等的（已就绪 / 已在跑时原生侧直接返回），
  /// 异常也已在下面吞掉。
  void _triggerSandboxInstall() {
    if (_sandboxLoaded) {
      final s = _sandbox;
      if (!s.available || s.ready || s.busy) return;
    }
    try {
      unawaited(widget.sandboxClient.install().catchError((_) => SandboxStatus.unavailable));
    } catch (_) {
      // 同步抛出的假实现 / 通道异常同样忽略：收尾不能被它挡住。
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Scaffold(
      backgroundColor: t.bgOverlay,
      appBar: AppBar(
        title: const Text('权限引导', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w500)),
        backgroundColor: t.bgLayer2,
        foregroundColor: t.labelPrimary,
        elevation: 0,
        scrolledUnderElevation: 0,
        automaticallyImplyLeading: false,
        actions: [
          IconButton(
            key: const Key('onboarding-close'),
            tooltip: '关闭',
            icon: Icon(Icons.close, size: 18, color: t.labelSecondary),
            onPressed: _busy ? null : _finish,
            visualDensity: VisualDensity.compact,
          ),
        ],
      ),
      body: SafeArea(
        child: _loading
            // 首帧还没读到状态：先转圈，别先闪一下「当前平台没有这些系统授权」——
            // 那一行对 Android 用户是假的（真机上读一次是毫秒级）。
            ? Center(
                child: SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 1.8, color: t.labelTertiary),
                ),
              )
            : ListView(
          key: const Key('onboarding-page'),
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
          children: [
            _intro(t),
            if (_status.supported) ...[
              _permissionCard(
                t,
                key: const Key('onboarding-notification'),
                icon: _status.notification ? Icons.notifications_active_outlined : Icons.notifications_none,
                title: '通知',
                body: '任务完成、出错、运行时状态都靠通知栏告诉你。不开的话，首次启动解压的几分钟里屏幕上没有任何「它还在干活」的信号。',
                granted: _status.notification,
                grantedLabel: '已开启',
                actionLabel: _status.sdkInt >= 33 ? '去授权' : '去设置',
                actionKey: const Key('onboarding-notification-action'),
                onTap: _onNotificationTap,
              ),
              _permissionCard(
                t,
                key: const Key('onboarding-a11y'),
                icon: _status.a11y ? Icons.accessibility_new : Icons.accessibility,
                title: '无障碍（手机助手）',
                body: '手机助手要靠这条系统服务才能读屏、点击、滑动和截图。不开的时候模型仍然看得见工具，但每次调用都会返回「未启用」。',
                granted: _status.a11y,
                grantedLabel: '已开启',
                actionLabel: '去开启',
                actionKey: const Key('onboarding-a11y-action'),
                onTap: _onA11yTap,
              ),
              _permissionCard(
                t,
                key: const Key('onboarding-battery'),
                icon: _status.batteryUnrestricted ? Icons.battery_charging_full : Icons.battery_alert_outlined,
                title: '忽略电池优化',
                body: '系统的省电策略会在息屏后冻结后台。本地运行时被冻结，正在跑的任务会一直卡住，直到你回到应用。',
                granted: _status.batteryUnrestricted,
                grantedLabel: '已允许',
                actionLabel: '去允许',
                actionKey: const Key('onboarding-battery-action'),
                onTap: _onBatteryTap,
              ),
              _backgroundNote(t),
            ] else
              _notice(
                t,
                key: const Key('onboarding-unsupported'),
                text: '当前平台没有这些系统授权（只有 Android 构建需要通知、无障碍与电池优化）。',
              ),
            _sandboxCard(t),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Text(
                  _error!,
                  key: const Key('onboarding-error'),
                  style: TextStyle(fontSize: 12, height: 1.5, color: t.stateError),
                ),
              ),
            const SizedBox(height: 20),
            _actions(t),
          ],
              ),
      ),
    );
  }

  Widget _intro(DshTokens t) {
    return Padding(
      padding: const EdgeInsets.only(top: 6, bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '先把这几项开了',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w500, color: t.labelPrimary),
          ),
          const SizedBox(height: 4),
          Text(
            '每一项都可以在这里直接跳到系统页面，回来时这一行的状态会重新读一次。'
            '不想现在弄就选「稍后再说」，之后在设置 → 通用设置 → 权限 里还能找到这一页。',
            style: TextStyle(fontSize: 12, height: 1.65, color: t.labelTertiary),
          ),
        ],
      ),
    );
  }

  /// 一行授权项：图标 + 标题 + 一句为什么 + 右侧按钮/状态。
  Widget _permissionCard(
    DshTokens t, {
    required Key key,
    required IconData icon,
    required String title,
    required String body,
    required bool granted,
    required String grantedLabel,
    required String actionLabel,
    required Key actionKey,
    required VoidCallback onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Container(
        key: key,
        padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
        decoration: BoxDecoration(
          color: t.bgLayer2,
          borderRadius: BorderRadius.circular(DshTokens.radiusMd),
          border: Border.all(color: t.borderL2, width: DshTokens.hairline),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(icon, size: 18, color: granted ? t.stateSuccess : t.labelSecondary),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          title,
                          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: t.labelPrimary),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        granted ? grantedLabel : '未开启',
                        style: TextStyle(fontSize: 11, color: granted ? t.stateSuccess : t.stateWarn),
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    body,
                    style: TextStyle(fontSize: 11.5, height: 1.6, color: t.labelTertiary),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            // 已授权时**不给按钮**，只留一个勾：再跳一次系统页只会让用户以为刚才
            // 那一下没生效；而一个灰掉的按钮又会被当成「没点成功」。
            if (granted)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Icon(
                  Icons.check_circle_outline,
                  key: actionKey,
                  size: 18,
                  color: t.stateSuccess,
                ),
              )
            else
              _actionButton(
                t,
                key: actionKey,
                label: actionLabel,
                enabled: !_busy,
                onTap: onTap,
              ),
          ],
        ),
      ),
    );
  }

  /// 未授权时的跳转按钮。
  Widget _actionButton(
    DshTokens t, {
    required Key key,
    required String label,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    return Material(
      color: enabled ? t.navActive : Colors.transparent,
      borderRadius: BorderRadius.circular(DshTokens.radiusSm),
      child: InkWell(
        key: key,
        borderRadius: BorderRadius.circular(DshTokens.radiusSm),
        onTap: enabled ? onTap : null,
        child: Container(
          constraints: const BoxConstraints(minHeight: 32),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(DshTokens.radiusSm),
            border: Border.all(
              color: enabled ? t.borderL3 : t.borderL2,
              width: DshTokens.hairline,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w500,
              color: enabled ? t.labelPrimary : t.labelTertiary,
            ),
          ),
        ),
      ),
    );
  }

  /// Linux 沙箱卡片：与上面几张权限卡同一套白底 / 细边框 token。
  ///
  /// 三种形态：
  ///   * `ready`：显示「已安装」+ 勾，没有开关；
  ///   * `downloading / extracting / installing`：只读显示阶段 / 进度，没有开关
  ///     （正在跑的时候让用户点「关」只会得到一句「无法取消」）；
  ///   * `idle / failed / unavailable`：显示开关（默认 ON），用户不想要可以关掉。
  Widget _sandboxCard(DshTokens t) {
    final s = _sandbox;
    final String? statusLabel;
    if (s.ready) {
      statusLabel = '已安装';
    } else if (s.phase == 'downloading') {
      statusLabel = s.progress > 0 ? '正在下载 ${s.progress}%' : '正在连接';
    } else if (s.phase == 'extracting') {
      statusLabel = '正在解压…';
    } else if (s.phase == 'installing') {
      statusLabel = '正在安装 git / Python…';
    } else {
      statusLabel = null;
    }

    final Widget trailing;
    if (s.ready) {
      trailing = Padding(
        padding: const EdgeInsets.only(top: 2),
        child: Icon(
          Icons.check_circle_outline,
          key: const Key('onboarding-sandbox-check'),
          size: 18,
          color: t.stateSuccess,
        ),
      );
    } else if (s.busy) {
      trailing = const SizedBox.shrink();
    } else {
      trailing = Switch(
        key: const Key('onboarding-sandbox-toggle'),
        value: _sandboxEnabled,
        onChanged: _busy ? null : (v) => setState(() => _sandboxEnabled = v),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 8),
      child: Container(
        key: const Key('onboarding-sandbox'),
        padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
        decoration: BoxDecoration(
          color: t.bgLayer2,
          borderRadius: BorderRadius.circular(DshTokens.radiusMd),
          border: Border.all(color: t.borderL2, width: DshTokens.hairline),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(
                Icons.terminal,
                size: 18,
                color: s.ready ? t.stateSuccess : t.labelSecondary,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          'Linux 沙箱',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w500,
                            color: t.labelPrimary,
                          ),
                        ),
                      ),
                      if (statusLabel != null) ...[
                        const SizedBox(width: 6),
                        Text(
                          statusLabel,
                          key: const Key('onboarding-sandbox-status'),
                          style: TextStyle(
                            fontSize: 11,
                            color: s.ready ? t.stateSuccess : t.labelSecondary,
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    '首次启动会自动下载约 27 MB 的 Debian 基础环境，并安装 git / Python；'
                    '终端和 AI 命令在 Linux 沙箱中运行，不想要可关闭，之后可在 '
                    '设置 → 通用设置 → Linux 沙箱 安装。',
                    style: TextStyle(fontSize: 11.5, height: 1.6, color: t.labelTertiary),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            trailing,
          ],
        ),
      ),
    );
  }

  /// 唯一不可跳转的一项：它没有对应的系统开关，只能如实说明。
  Widget _backgroundNote(DshTokens t) {
    return Container(
      key: const Key('onboarding-background-note'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: t.bgLayer3,
        borderRadius: BorderRadius.circular(DshTokens.radiusMd),
        border: Border.all(color: t.borderL2, width: DshTokens.hairline),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.layers_clear_outlined, size: 16, color: t.labelSecondary),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '后台运行',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: t.labelPrimary),
                ),
                const SizedBox(height: 3),
                Text(
                  '从最近任务里把应用划掉，本地运行时会被一起停掉，正在跑的任务会中断；'
                  '息屏后长时间不动也可能被系统收走。这一项没有系统开关可以跳，'
                  '记住「划掉 = 停掉」就够了。',
                  style: TextStyle(fontSize: 11.5, height: 1.65, color: t.labelTertiary),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _notice(DshTokens t, {required Key key, required String text}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 14),
      child: Text(text, key: key, style: TextStyle(fontSize: 12.5, height: 1.6, color: t.labelTertiary)),
    );
  }

  /// 底部两个按钮：都写标记、都返回。并排而不是上下：窄屏 360 也放得下两个
  /// 中文短语，竖排会让这一屏无谓地变长。
  Widget _actions(DshTokens t) {
    return Row(
      children: [
        Expanded(
          child: SizedBox(
            height: 42,
            child: TextButton(
              key: const Key('onboarding-later'),
              onPressed: _busy ? null : _finish,
              style: TextButton.styleFrom(
                primary: t.labelSecondary,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(DshTokens.radiusMd),
                  side: BorderSide(color: t.borderL3, width: DshTokens.hairline),
                ),
              ),
              child: const Text('稍后再说', style: TextStyle(fontSize: 13.5)),
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: SizedBox(
            height: 42,
            child: ElevatedButton(
              key: const Key('onboarding-done'),
              onPressed: _busy ? null : _finish,
              style: ElevatedButton.styleFrom(
                elevation: 0,
                primary: t.primaryFill,
                onPrimary: t.onPrimary,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(DshTokens.radiusMd)),
              ),
              child: const Text('完成', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500)),
            ),
          ),
        ),
      ],
    );
  }
}
