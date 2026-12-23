/// 首启权限引导：出现条件、完成标记、三条版本分支、状态刷新、窄屏几何。
///
/// 这一页的价值全在「点了真的跳对地方」和「状态是真的」两件事上，所以测试刻意
/// 用一条假通道记录**方法名顺序**（`calls`），而不是只断言按钮画出来了：
///
///   * 通知在 API 33+ 与 28-32 上是**两条不同的路径**，写错一条就有一半设备点了
///     没反应 —— 这里两条各一条测试；
///   * 无障碍与电池优化是两条独立的 Intent，名字错了就跳到别处。
///
/// 真机才能验的部分（系统的授权框长什么样、ROM 有没有那个设置页）在这里测不到，
/// 报告里单独列。
library onboarding_permissions_test;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/onboarding_permissions.dart';
import 'package:dsh_native/sandbox_client.dart';
import 'package:dsh_native/settings_prefs.dart';

/// 假沙箱 client：只记录 `install` 次数并回固定状态，不碰任何 MethodChannel。
class _FakeSandboxClient extends SandboxClient {
  _FakeSandboxClient({SandboxStatus? status})
      : current = status ?? _status();

  SandboxStatus current;
  int installCount = 0;

  static SandboxStatus _status({
    bool available = true,
    bool ready = false,
    String phase = 'idle',
    int progress = 0,
  }) =>
      SandboxStatus(
        available: available,
        ready: ready,
        phase: phase,
        progress: progress,
        error: '',
        sizeBytes: 0,
        receivedBytes: 0,
        totalBytes: 28311376,
        rootfsPath: '/data/user/0/com.dshandroid.ai/files/sandbox/rootfs',
        version: 'bookworm',
      );

  @override
  Future<SandboxStatus> status() async => current;

  @override
  Future<SandboxStatus> install() async {
    installCount += 1;
    return current;
  }
}

/// 假沙箱 client：`status()` 挂在 [gate] 上，模拟「状态还没读回来」的时序。
///
/// 用来钉住首启时序风险：页面在 `_refreshSandbox()` 返回之前就被收尾时，不能因为
/// 状态还是初值 `unavailable` 就把默认下载漏掉。
class _DeferredSandboxClient extends SandboxClient {
  _DeferredSandboxClient(this.gate);

  /// 由测试控制何时完成 / 以什么状态完成。
  final Completer<SandboxStatus> gate;

  int installCount = 0;

  @override
  Future<SandboxStatus> status() => gate.future;

  @override
  Future<SandboxStatus> install() async {
    installCount += 1;
    return _FakeSandboxClient._status(phase: 'downloading');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger = TestDefaultBinaryMessengerBinding.instance!.defaultBinaryMessenger;
  late List<String> calls;

  /// 假通道：`permissionStatus` 回 [status]，其余方法只记录。
  void mockChannel(Map<String, dynamic> Function() status) {
    messenger.setMockMethodCallHandler(PermissionsClient.hostChannel, (call) async {
      calls.add(call.method);
      if (call.method == 'permissionStatus') return status();
      return true;
    });
  }

  setUp(() => calls = <String>[]);

  tearDown(() => messenger.setMockMethodCallHandler(PermissionsClient.hostChannel, null));

  Map<String, dynamic> snapshot({
    bool notification = false,
    bool a11y = false,
    bool batteryUnrestricted = false,
    int sdkInt = 33,
  }) =>
      <String, dynamic>{
        'supported': true,
        'sdkInt': sdkInt,
        'notification': notification,
        'a11y': a11y,
        'batteryUnrestricted': batteryUnrestricted,
      };

  /// 同一个测试里连着铺两次时，必须换 key：没有 key 时 Element 会被复用，
  /// State 不重建 → `initState` 里的那次读取不会重跑，第二份数据就永远读不到。
  var pumpCount = 0;

  Future<void> pumpPage(
    WidgetTester tester, {
    required Map<String, dynamic> state,
    SettingsStore? store,
    SandboxClient? sandboxClient,
    Size size = const Size(400, 900),
    VoidCallback? onFinished,
  }) async {
    mockChannel(() => state);
    pumpCount += 1;
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      home: OnboardingPermissionsScreen(
        key: ValueKey<int>(pumpCount),
        store: store ?? SettingsStore(persist: false),
        sandboxClient: sandboxClient ?? _FakeSandboxClient(),
        onFinished: onFinished,
      ),
    ));
    await tester.pumpAndSettle();
  }

  /// 底部按钮可能在视口外（这一页比 640 高一截），滚进来再点。
  Future<void> tapBottom(WidgetTester tester, Key key) async {
    await tester.ensureVisible(find.byKey(key));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(key));
    await tester.pumpAndSettle();
  }

  // ── 出现与收尾 ────────────────────────────────────────────────────────

  testWidgets('首次进入主界面：没有标记就自动弹出引导页', (tester) async {
    mockChannel(() => snapshot());
    final store = SettingsStore(persist: false);
    await tester.pumpWidget(MaterialApp(
      home: PermissionOnboardingGate(
        store: store,
        child: const Scaffold(body: Text('主界面')),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('onboarding-page')), findsOneWidget);
    expect(
      find.text('主界面', skipOffstage: false),
      findsOneWidget,
      reason: '主界面在下面，不是被替换掉（压栈之后它在 offstage 层）',
    );
    for (final key in <String>[
      'onboarding-notification',
      'onboarding-a11y',
      'onboarding-battery',
      'onboarding-background-note',
    ]) {
      expect(find.byKey(Key(key)), findsOneWidget, reason: key);
    }
  });

  testWidgets('已经标记过：不再自动弹出', (tester) async {
    mockChannel(() => snapshot());
    final store = SettingsStore(persist: false);
    store.putBool(SettingsKeys.onboardingPermissionsDone, true);
    await tester.pumpWidget(MaterialApp(
      home: PermissionOnboardingGate(
        store: store,
        child: const Scaffold(body: Text('主界面')),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('onboarding-page')), findsNothing);
    expect(find.text('主界面'), findsOneWidget);
  });

  testWidgets('完成 / 稍后再说都写标记并返回（标记能落盘）', (tester) async {
    final store = SettingsStore(persist: false);
    var finished = 0;
    await pumpPage(tester, state: snapshot(), store: store, onFinished: () => finished += 1);

    await tapBottom(tester, const Key('onboarding-done'));
    expect(store.value(SettingsKeys.onboardingPermissionsDone), 'true', reason: '完成要写标记');
    expect(finished, 1);

    // 「稍后再说」是同一件事：这一页只出现一次，不然每次启动都弹就成了纠缠。
    finished = 0;
    await pumpPage(tester, state: snapshot(), store: store, onFinished: () => finished += 1);
    await tapBottom(tester, const Key('onboarding-later'));
    expect(store.value(SettingsKeys.onboardingPermissionsDone), 'true');
    expect(finished, 1);
  });

  // ── 通知：两条版本分支 ────────────────────────────────────────────────

  testWidgets('通知 · API 33+：请求 POST_NOTIFICATIONS 运行时权限', (tester) async {
    await pumpPage(tester, state: snapshot(sdkInt: 33));
    expect(find.text('去授权'), findsOneWidget);

    await tester.tap(find.byKey(const Key('onboarding-notification-action')));
    await tester.pumpAndSettle();

    expect(calls, contains('requestNotificationPermission'));
    expect(calls, isNot(contains('openNotificationSettings')),
        reason: 'API 33+ 要先弹系统授权框，跳设置页是拒绝之后的事');
  });

  testWidgets('通知 · API 28-32：跳本应用的通知设置页（没有运行时权限可请求）', (tester) async {
    await pumpPage(tester, state: snapshot(sdkInt: 28));
    expect(find.text('去设置'), findsOneWidget);

    await tester.tap(find.byKey(const Key('onboarding-notification-action')));
    await tester.pumpAndSettle();

    expect(calls, contains('openNotificationSettings'));
    expect(calls, isNot(contains('requestNotificationPermission')),
        reason: '28-32 没有这个运行时权限，发请求只会得到 false');
  });

  // ── 无障碍与电池优化 ──────────────────────────────────────────────────

  testWidgets('无障碍：点「去开启」跳到系统无障碍设置页', (tester) async {
    await pumpPage(tester, state: snapshot(a11y: false));
    expect(find.text('未开启'), findsWidgets);

    await tester.tap(find.byKey(const Key('onboarding-a11y-action')));
    await tester.pumpAndSettle();

    expect(calls, contains('openAccessibilitySettings'));
  });

  testWidgets('电池优化：未允许时可跳转，已允许时显示「已允许」且按钮不可点', (tester) async {
    await pumpPage(tester, state: snapshot(batteryUnrestricted: false));
    await tester.tap(find.byKey(const Key('onboarding-battery-action')));
    await tester.pumpAndSettle();
    expect(calls, contains('openBatteryOptimizationSettings'));

    // 已允许：这一行不再给按钮，只留一个勾 —— 再跳一次系统页只会让人以为刚才
    // 那一下没生效；灰按钮又会被当成「点了没成功」。
    calls.clear();
    await pumpPage(tester, state: snapshot(batteryUnrestricted: true));
    final card = find.byKey(const Key('onboarding-battery'));
    expect(find.descendant(of: card, matching: find.text('已允许')), findsOneWidget);
    expect(
      tester.widget(find.byKey(const Key('onboarding-battery-action'))),
      isA<Icon>(),
      reason: '已允许时不该还有一个可点的按钮',
    );
    expect(calls, isNot(contains('openBatteryOptimizationSettings')));
  });

  testWidgets('从系统授权框回来（resumed）：状态重查，这一行变成已开启', (tester) async {
    var granted = false;
    mockChannel(() => snapshot(notification: granted));
    await tester.binding.setSurfaceSize(const Size(400, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      home: OnboardingPermissionsScreen(store: SettingsStore(persist: false)),
    ));
    await tester.pumpAndSettle();

    final card = find.byKey(const Key('onboarding-notification'));
    expect(find.descendant(of: card, matching: find.text('未开启')), findsOneWidget);

    // 用户在系统框里点了允许 —— 真实设备上这会 pause/resume 一次。
    granted = true;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();

    expect(find.descendant(of: card, matching: find.text('已开启')), findsOneWidget);
    expect(tester.widget(find.byKey(const Key('onboarding-notification-action'))), isA<Icon>());
  });

  // ── Linux 沙箱：首启自动下载 ──────────────────────────────────────────

  testWidgets('新装：沙箱卡片默认开关 ON，点完成触发一次 install 并写 handled', (tester) async {
    final store = SettingsStore(persist: false);
    final sandbox = _FakeSandboxClient();
    await pumpPage(tester, state: snapshot(), store: store, sandboxClient: sandbox);

    expect(find.byKey(const Key('onboarding-sandbox')), findsOneWidget);
    expect(find.text('Linux 沙箱'), findsOneWidget);
    expect(find.textContaining('27 MB'), findsOneWidget);
    expect(find.textContaining('设置 → 通用设置 → Linux 沙箱'), findsOneWidget);
    final toggle = tester.widget<Switch>(find.byKey(const Key('onboarding-sandbox-toggle')));
    expect(toggle.value, isTrue, reason: '新装默认打开，完成引导即自动下载');
    expect(sandbox.installCount, 0, reason: '还没点完成，不应提前装');

    await tapBottom(tester, const Key('onboarding-done'));
    expect(sandbox.installCount, 1);
    expect(store.value(SettingsKeys.sandboxFirstRunHandled), 'true');
  });

  testWidgets('不想要沙箱：关掉开关后完成也不触发 install，但仍写 handled', (tester) async {
    final store = SettingsStore(persist: false);
    final sandbox = _FakeSandboxClient();
    await pumpPage(tester, state: snapshot(), store: store, sandboxClient: sandbox);

    await tester.ensureVisible(find.byKey(const Key('onboarding-sandbox-toggle')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('onboarding-sandbox-toggle')));
    await tester.pumpAndSettle();
    expect(
      tester.widget<Switch>(find.byKey(const Key('onboarding-sandbox-toggle'))).value,
      isFalse,
    );

    await tapBottom(tester, const Key('onboarding-done'));
    expect(sandbox.installCount, 0);
    expect(store.value(SettingsKeys.sandboxFirstRunHandled), 'true',
        reason: '关掉也要写标记，之后不再自动询问 / 下载');
  });

  testWidgets('状态还没读回来就点了完成：仍然触发 install（不因初值 unavailable 漏掉默认下载）',
      (tester) async {
    final store = SettingsStore(persist: false);
    final gate = Completer<SandboxStatus>();
    final sandbox = _DeferredSandboxClient(gate);
    await pumpPage(tester, state: snapshot(), store: store, sandboxClient: sandbox);

    // 沙箱状态还挂着（_sandbox 仍是初值 unavailable），用户就已经点了「完成」。
    expect(find.byKey(const Key('onboarding-sandbox')), findsOneWidget);
    expect(sandbox.installCount, 0, reason: '还没点完成，不应提前装');

    await tapBottom(tester, const Key('onboarding-done'));
    expect(sandbox.installCount, 1,
        reason: '状态没读回来时不能按 unavailable 拦截，否则首启默认下载漏掉');
    expect(store.value(SettingsKeys.sandboxFirstRunHandled), 'true');

    // 迟到的状态回来之后也不该再发第二次 install。
    gate.complete(_FakeSandboxClient._status(phase: 'idle'));
    await tester.pumpAndSettle();
    expect(sandbox.installCount, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('沙箱已就绪：显示「已安装」+ 勾，不显示开关', (tester) async {
    final sandbox = _FakeSandboxClient(
      status: _FakeSandboxClient._status(ready: true, phase: 'ready'),
    );
    await pumpPage(tester, state: snapshot(), sandboxClient: sandbox);

    final card = find.byKey(const Key('onboarding-sandbox'));
    expect(find.descendant(of: card, matching: find.text('已安装')), findsOneWidget);
    expect(find.byKey(const Key('onboarding-sandbox-check')), findsOneWidget);
    expect(find.byKey(const Key('onboarding-sandbox-toggle')), findsNothing);
  });

  testWidgets('沙箱正在下载：显示进度，只读没有开关', (tester) async {
    final sandbox = _FakeSandboxClient(
      status: _FakeSandboxClient._status(phase: 'downloading', progress: 42),
    );
    await pumpPage(tester, state: snapshot(), sandboxClient: sandbox);

    expect(find.text('正在下载 42%'), findsOneWidget);
    expect(find.byKey(const Key('onboarding-sandbox-toggle')), findsNothing);
  });

  testWidgets('老用户升级：Gate 首启自动安装一次并写 handled，第二次不再触发', (tester) async {
    mockChannel(() => snapshot());
    final store = SettingsStore(persist: false);
    store.putBool(SettingsKeys.onboardingPermissionsDone, true);

    final first = _FakeSandboxClient();
    await tester.pumpWidget(MaterialApp(
      home: PermissionOnboardingGate(
        key: const ValueKey<String>('first-launch'),
        store: store,
        sandboxClient: first,
        child: const Scaffold(body: Text('主界面')),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('onboarding-page')), findsNothing);
    expect(first.installCount, 1);
    expect(store.value(SettingsKeys.sandboxFirstRunHandled), 'true');

    // 第二次启动：标记已写 → 不再自动装（用户删掉后保持删除）。
    final second = _FakeSandboxClient();
    await tester.pumpWidget(MaterialApp(
      home: PermissionOnboardingGate(
        key: const ValueKey<String>('second-launch'),
        store: store,
        sandboxClient: second,
        child: const Scaffold(body: Text('主界面')),
      ),
    ));
    await tester.pumpAndSettle();
    expect(second.installCount, 0);
  });

  testWidgets('新装首次启动：Gate 弹引导页时不会提前自动安装', (tester) async {
    mockChannel(() => snapshot());
    final store = SettingsStore(persist: false);
    final sandbox = _FakeSandboxClient();
    await tester.pumpWidget(MaterialApp(
      home: PermissionOnboardingGate(
        store: store,
        sandboxClient: sandbox,
        child: const Scaffold(body: Text('主界面')),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('onboarding-page')), findsOneWidget);
    expect(sandbox.installCount, 0, reason: '是否安装由引导页的开关在收尾时决定');
    expect(store.value(SettingsKeys.sandboxFirstRunHandled), isNull);
  });

  // ── 几何 ──────────────────────────────────────────────────────────────

  testWidgets('360×640：整页可滚动，底部两个按钮够得着，不溢出', (tester) async {
    await pumpPage(tester, state: snapshot(), size: const Size(360, 640));

    // 溢出会以 FlutterError 的形式让测试失败；这里再显式取一次，失败信息更直接。
    expect(tester.takeException(), isNull);

    // 底部按钮在视口外，滚过去（说明页面是可滚动的，而不是画到屏幕外）。
    final list = find.byKey(const Key('onboarding-page'));
    await tester.drag(list, const Offset(0, -400));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('onboarding-done')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('onboarding-done')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
