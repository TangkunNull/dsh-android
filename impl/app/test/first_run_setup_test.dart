/// 首次启动界面（`boot_screen.dart`）：系统能力检测 + Linux 沙箱下载安装 +
/// 解包清单一体；权限引导页只留权限。
///
/// 这些用例直接 pump [BootScreen]，注入内存 `SettingsStore(persist: false)` 与
/// 假 `SandboxClient`，宿主通道（`ai.dsh/host`）mock 出 `bootInfo` / `log` /
/// `status`。断言的是用户能看见的状态与真实发出的调用：
///
///   * 首次启动显示完整清单（含「安装 Linux 沙箱」）并自动 install 一次；
///   * 启动快照完成但沙箱仍在下载 → 不提前进主界面；
///   * 沙箱就绪后写 `onboarding.firstRunSetupDone` 并进入；
///   * 沙箱失败 → 显示错误原文 + 重试 / 稍后再说；
///   * 日常启动（标记已写）→ slim splash，不碰沙箱，桥一通就进。
library first_run_setup_test;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dsh_native/boot_screen.dart';
import 'package:dsh_native/host_boot.dart';
import 'package:dsh_native/sandbox_client.dart';
import 'package:dsh_native/settings_prefs.dart';
import 'package:dsh_native/unix_bridge.dart';

/// 假沙箱 client：记录 `status` / `install` 次数并回固定状态，不碰 MethodChannel。
class _FakeSandboxClient extends SandboxClient {
  _FakeSandboxClient({SandboxStatus? status}) : current = status ?? makeStatus();

  SandboxStatus current;
  int installCount = 0;
  int statusCount = 0;

  static SandboxStatus makeStatus({
    bool available = true,
    bool ready = false,
    String phase = 'idle',
    int progress = 0,
    String error = '',
  }) =>
      SandboxStatus(
        available: available,
        ready: ready,
        phase: phase,
        progress: progress,
        error: error,
        sizeBytes: 0,
        receivedBytes: 0,
        totalBytes: 28311376,
        rootfsPath: '/data/user/0/com.dshandroid.ai/files/sandbox/rootfs',
        version: 'bookworm',
      );

  @override
  Future<SandboxStatus> status() async {
    statusCount += 1;
    return current;
  }

  @override
  Future<SandboxStatus> install() async {
    installCount += 1;
    return current;
  }
}

/// 一份能让 `parseBoot` 判定「启动全部完成」的日志：九步全 done（且无失败）。
const String _completeLog = '[sandbox] usable=true\n'
    '[runtime] unpack start\n'
    'progress 16433/16433\n'
    '[runtime] unpacked buildId=b1 files=16433 bytes=1024 ms=5000\n'
    '[harness] listening unix transport pid 4242\n'
    'narb selfcheck ok\n'
    'intl native present\n'
    'intl zh patch { enabled: true }\n'
    '[harness] booting dsh\n'
    '[harness] gateway attached\n'
    '[harness] dsh attached { ms: 120 }\n'
    '[harness] plugins { plugins: 141, fibers: 142, pending: 2, active: 140 }\n';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance!.defaultBinaryMessenger;

  /// 原生侧喂给 BootScreen 的内容；测例按需改这两个变量。
  var hostLog = '';
  var needsUnpack = false;
  var hostStatus = <String, dynamic>{'state': 'starting'};

  void mockHost() {
    messenger.setMockMethodCallHandler(HostBootstrap.channel, (call) async {
      switch (call.method) {
        case 'bootInfo':
          return <String, dynamic>{'needsUnpack': needsUnpack};
        case 'log':
          return hostLog;
        case 'status':
          return hostStatus;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(HostBootstrap.channel, null),
    );
  }

  setUp(() {
    HostBootstrap.status.value = 'Loading plugins...';
    hostLog = '';
    needsUnpack = false;
    hostStatus = <String, dynamic>{'state': 'starting'};
  });

  /// 平台固定成 Android：`HostBootstrap.needsUnpack` / `readLog` 在非 Android
  /// 上直接返回 null / 空串（桌面没有内嵌运行时），这里要测的是 Android 行为。
  Future<void> asAndroid(Future<void> Function() body) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      await body();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  }

  Future<void> pumpBoot(
    WidgetTester tester, {
    required ValueNotifier<UnixHarnessBridge?> host,
    required _FakeSandboxClient sandbox,
    required VoidCallback onEnter,
    SettingsStore? store,
  }) async {
    await tester.binding.setSurfaceSize(const Size(400, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      home: BootScreen(
        host: host,
        onEnter: onEnter,
        store: store ?? SettingsStore(persist: false),
        sandboxClient: sandbox,
      ),
    ));
    // 首帧 slim splash → 三项事实读完 → 首次启动清单。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
  }

  testWidgets('首次启动：显示能力检测与沙箱步骤，自动 install 一次；等沙箱就绪后才进入', (tester) async {
    mockHost();
    await asAndroid(() async {
      final host = ValueNotifier<UnixHarnessBridge?>(null);
      final store = SettingsStore(persist: false);
      final sandbox = _FakeSandboxClient();
      var entered = 0;

      await pumpBoot(tester, host: host, sandbox: sandbox, onEnter: () => entered += 1, store: store);

      // 完整清单：九步第 1 步 + 追加的沙箱步骤。
      expect(find.text('检测系统能力'), findsOneWidget);
      expect(find.text('安装 Linux 沙箱'), findsOneWidget);
      expect(find.byKey(const Key('boot-step-sandbox')), findsOneWidget);
      // 自动触发一次安装（idle + available + !ready）。
      expect(sandbox.installCount, 1);
      expect(store.value(SettingsKeys.firstRunSetupDone), isNull);

      // 原生进入下载阶段 → 行内显示进度。
      sandbox.current =
          _FakeSandboxClient.makeStatus(phase: 'downloading', progress: 42);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(find.text('下载中 42%'), findsOneWidget);

      // 启动快照完成 + 桥连上，但沙箱还在下载 → 不进主界面，继续停在清单页。
      hostLog = _completeLog;
      host.value = UnixHarnessBridge(
          socketPath: '/tmp/dsh-test.sock', token: 'test-token');
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      expect(entered, 0, reason: '沙箱没就绪不能提前进主界面');
      expect(store.value(SettingsKeys.firstRunSetupDone), isNull);

      // 沙箱就绪 → 写标记并进入主界面。
      sandbox.current = _FakeSandboxClient.makeStatus(ready: true, phase: 'ready');
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      await tester.pump();

      expect(entered, 1);
      expect(store.boolOf(SettingsKeys.firstRunSetupDone), isTrue);
      expect(sandbox.installCount, 1, reason: '自动安装补一次；不因轮询重复发');

      await unmount(tester);
    });
  });

  testWidgets('沙箱失败：显示错误原文与重试/稍后再说；重试再调 install，稍后再说写标记并进入',
      (tester) async {
    mockHost();
    await asAndroid(() async {
      final host = ValueNotifier<UnixHarnessBridge?>(null);
      final store = SettingsStore(persist: false);
      final sandbox = _FakeSandboxClient(
        status: _FakeSandboxClient.makeStatus(
          phase: 'failed',
          error: '安装 git / Python 失败：E: dpkg was interrupted, you must manually run dpkg --configure -a',
        ),
      );
      var entered = 0;

      await pumpBoot(tester, host: host, sandbox: sandbox, onEnter: () => entered += 1, store: store);

      expect(find.byKey(const Key('boot-sandbox-error')), findsOneWidget);
      expect(find.textContaining('dpkg was interrupted'), findsOneWidget);
      expect(find.byKey(const Key('boot-sandbox-retry')), findsOneWidget);
      expect(find.byKey(const Key('boot-sandbox-skip')), findsOneWidget);
      expect(find.byKey(const Key('boot-step-sandbox')), findsOneWidget);
      // 进入 setup 时的那次自动尝试（失败后不再自动重试）。
      final attemptsAfterAuto = sandbox.installCount;
      expect(attemptsAfterAuto, 1);

      // 点「重试」→ 再调一次 install。
      await tester.ensureVisible(find.byKey(const Key('boot-sandbox-retry')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('boot-sandbox-retry')));
      await tester.pump();
      expect(sandbox.installCount, attemptsAfterAuto + 1);
      expect(find.byKey(const Key('boot-sandbox-error')), findsOneWidget,
          reason: '假实现仍回 failed，失败面板继续显示');

      // 点「稍后再说」→ 写 firstRunSetupDone 并进入主界面。
      await tester.ensureVisible(find.byKey(const Key('boot-sandbox-skip')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('boot-sandbox-skip')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      await tester.pump();

      expect(entered, 1);
      expect(store.boolOf(SettingsKeys.firstRunSetupDone), isTrue);

      await unmount(tester);
    });
  });

  testWidgets('日常启动（标记已写，needsUnpack=false）：slim splash，不碰沙箱，桥一通就进',
      (tester) async {
    mockHost();
    hostLog = _completeLog;
    await asAndroid(() async {
      final host = ValueNotifier<UnixHarnessBridge?>(null);
      final store = SettingsStore(persist: false);
      store.putBool(SettingsKeys.firstRunSetupDone, true);
      final sandbox = _FakeSandboxClient();
      var entered = 0;

      await pumpBoot(tester, host: host, sandbox: sandbox, onEnter: () => entered += 1, store: store);

      expect(find.text('HARNESS ANDROID'), findsOneWidget);
      expect(find.text('检测系统能力'), findsNothing);
      expect(find.text('安装 Linux 沙箱'), findsNothing);
      expect(sandbox.installCount, 0);
      expect(entered, 0);
      // init 读一次状态用于判定形态；之后日常启动不再轮询。
      final readsAtInit = sandbox.statusCount;
      expect(readsAtInit, 1);

      host.value = UnixHarnessBridge(
          socketPath: '/tmp/dsh-test.sock', token: 'test-token');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(entered, 1);
      // 标记已写，不再重写/重装。
      expect(sandbox.installCount, 0);
      expect(sandbox.statusCount, readsAtInit, reason: '日常启动不轮询沙箱状态');

      await unmount(tester);
    });
  });

  testWidgets('沙箱已就绪的首次启动：直接完成并进入（不重复 install）', (tester) async {
    mockHost();
    hostLog = _completeLog;
    await asAndroid(() async {
      final host = ValueNotifier<UnixHarnessBridge?>(
          UnixHarnessBridge(socketPath: '/tmp/dsh-test.sock', token: 'test-token'));
      final store = SettingsStore(persist: false);
      final sandbox = _FakeSandboxClient(
        status: _FakeSandboxClient.makeStatus(ready: true, phase: 'ready'),
      );
      var entered = 0;

      await pumpBoot(tester, host: host, sandbox: sandbox, onEnter: () => entered += 1, store: store);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      // 九步完成 + 沙箱 ready → 整体进度 100%（boot * 0.9 + sandbox * 0.1）。
      expect(find.text('100%'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 800));
      await tester.pump();

      expect(find.byKey(const Key('boot-step-sandbox')), findsOneWidget);
      expect(sandbox.installCount, 0, reason: '已就绪不再安装');
      expect(entered, 1);
      expect(store.boolOf(SettingsKeys.firstRunSetupDone), isTrue);

      await unmount(tester);
    });
  });
}
