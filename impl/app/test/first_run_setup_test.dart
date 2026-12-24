/// 首次启动界面（`boot_screen.dart` + `sandbox_install_screen.dart`）：
/// Page1 运行时加载清单（含 ICU 默认自动下载），Page2 Linux 沙箱分阶段安装。
///
/// 这些用例直接 pump [BootScreen]，注入内存 `SettingsStore(persist: false)`、
/// 假 `SandboxClient` 与假 `IcuDataClient`，宿主通道（`ai.dsh/host`）mock 出
/// `bootInfo` / `log` / `status`。断言的是用户能看见的状态与真实发出的调用：
///
///   * Page1 只显示运行时的八步（不含「检测系统能力」/「安装 Linux 沙箱」）；
///   * 快照完成后按条件进入 Page2 或直接进入主界面；
///   * Page2 自动 prepare → 下载/解压/更新源列表 → 读目录 → 选版本 →
///     开始安装 → 逐项进度 → 完成回调 / 失败重试 / 稍后再说 / 取消；
///   * Page1 自动下载完整语言数据，失败只警告不阻塞。
library first_run_setup_test;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dsh_native/boot_screen.dart';
import 'package:dsh_native/host_boot.dart';
import 'package:dsh_native/icu_data_client.dart';
import 'package:dsh_native/sandbox_client.dart';
import 'package:dsh_native/sandbox_install_screen.dart';
import 'package:dsh_native/settings_prefs.dart';
import 'package:dsh_native/unix_bridge.dart';

SandboxStatus makeStatus({
  bool available = true,
  bool ready = false,
  String phase = 'idle',
  int progress = 0,
  String error = '',
  String detail = '',
  bool baseReady = false,
  bool catalogReady = false,
  List<SandboxPackageProgress> packages = const <SandboxPackageProgress>[],
  Map<String, String> selected = const <String, String>{},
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
      detail: detail,
      baseReady: baseReady,
      catalogReady: catalogReady,
      packages: packages,
      selected: selected,
    );

List<SandboxCatalogPackage> defaultCatalog() => const <SandboxCatalogPackage>[
      SandboxCatalogPackage(
        id: 'python3',
        title: 'Python 3',
        versions: <String>['3.11.2-1+b1', '3.11.2-1'],
      ),
      SandboxCatalogPackage(
        id: 'git',
        title: 'Git',
        versions: <String>['1:2.39.5-0+deb12u3', '1:2.39.5-0+deb12u2'],
      ),
      SandboxCatalogPackage(
        id: 'curl',
        title: 'curl',
        versions: <String>['7.88.1-10+deb12u5'],
      ),
      SandboxCatalogPackage(
        id: 'openssl',
        title: 'OpenSSL',
        versions: <String>['3.0.11-1~deb12u2'],
      ),
      SandboxCatalogPackage(
        id: 'ca-certificates',
        title: 'CA 证书',
        versions: <String>['20230311'],
      ),
      SandboxCatalogPackage(
        id: 'nano',
        title: 'Nano 编辑器',
        versions: <String>['7.2-1'],
      ),
    ];

SandboxStatus baseReadyStatus({List<SandboxPackageProgress>? packages}) =>
    makeStatus(
      phase: 'ready_base',
      progress: 100,
      baseReady: true,
      catalogReady: true,
      packages: packages ?? const <SandboxPackageProgress>[],
    );

/// 假沙箱 client：记录各阶段调用次数，按测试设置的状态回包。
class _FakeSandboxClient extends SandboxClient {
  _FakeSandboxClient({SandboxStatus? status})
      : current = status ?? makeStatus();

  SandboxStatus current;
  List<SandboxCatalogPackage> catalogPackages = defaultCatalog();
  int statusCount = 0;
  int prepareCount = 0;
  int catalogCount = 0;
  int startInstallCount = 0;
  int cancelCount = 0;
  int installCount = 0;
  Map<String, String>? lastSelections;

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

  @override
  Future<SandboxStatus> prepare() async {
    prepareCount += 1;
    if (!current.ready && !current.prepared) {
      current = makeStatus(
        available: current.available,
        phase: current.baseReady ? 'preparing' : 'downloading',
        progress: 0,
        baseReady: current.baseReady,
        catalogReady: false,
      );
    }
    return current;
  }

  @override
  Future<List<SandboxCatalogPackage>> catalog() async {
    catalogCount += 1;
    return catalogPackages;
  }

  @override
  Future<SandboxStatus> startInstall(Map<String, String> selections) async {
    startInstallCount += 1;
    lastSelections = Map<String, String>.from(selections);
    if (!current.prepared) return current;
    final pkgs = <SandboxPackageProgress>[
      for (final pkg in catalogPackages)
        SandboxPackageProgress(id: pkg.id, name: pkg.title, phase: 'pending'),
    ];
    current = makeStatus(
      phase: 'installing',
      progress: 0,
      baseReady: true,
      catalogReady: true,
      packages: pkgs,
      selected: selections,
    );
    return current;
  }

  @override
  Future<SandboxStatus> cancel() async {
    cancelCount += 1;
    final pkgs = current.packages.map((p) {
      if (p.phase == 'installing') {
        return SandboxPackageProgress(id: p.id, name: p.name, phase: 'pending');
      }
      return p;
    }).toList();
    current = makeStatus(
      phase: 'ready_base',
      progress: 100,
      baseReady: true,
      catalogReady: true,
      packages: pkgs,
      selected: current.selected,
    );
    return current;
  }
}

IcuStatus makeIcu({
  bool available = true,
  bool installed = false,
  bool valid = false,
  String phase = 'idle',
  int progress = 0,
  String error = '',
}) {
  if (!available) return IcuStatus.unavailable;
  return IcuStatus(
    installed: installed,
    valid: valid,
    sizeBytes: valid ? 33107232 : 0,
    path: installed ? '/data/icu/icudt78l.dat' : '',
    phase: phase,
    progress: progress,
    error: error,
    reason: '',
    version: valid ? '78.3' : '',
  );
}

class _FakeIcuClient extends IcuDataClient {
  _FakeIcuClient({IcuStatus? status})
      : current = status ?? IcuStatus.unavailable;

  IcuStatus current;
  int reads = 0;
  int installs = 0;

  @override
  Future<IcuStatus> read() async {
    reads += 1;
    return current;
  }

  @override
  Future<IcuStatus> install() async {
    installs += 1;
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

UnixHarnessBridge bridge() =>
    UnixHarnessBridge(socketPath: '/tmp/dsh-test.sock', token: 'test-token');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance!.defaultBinaryMessenger;

  /// 原生侧喂给 BootScreen 的内容；测例按需改这两个变量。
  var hostLog = '';
  var hostStatus = <String, dynamic>{'state': 'starting'};
  var needsUnpack = false;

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
    _FakeIcuClient? icu,
    Size size = const Size(400, 900),
  }) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      home: BootScreen(
        host: host,
        onEnter: onEnter,
        store: store ?? SettingsStore(persist: false),
        sandboxClient: sandbox,
        icuClient: icu ?? _FakeIcuClient(),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }

  /// 推进到 Page2 并把 Page2 的 bootstrap（status → prepare → catalog）flush 完。
  Future<void> enterPage2(
    WidgetTester tester, {
    required ValueNotifier<UnixHarnessBridge?> host,
    required _FakeSandboxClient sandbox,
    required VoidCallback onEnter,
    SettingsStore? store,
    _FakeIcuClient? icu,
    Size size = const Size(400, 900),
  }) async {
    await pumpBoot(
      tester,
      host: host,
      sandbox: sandbox,
      onEnter: onEnter,
      store: store,
      icu: icu,
      size: size,
    );
    hostLog = _completeLog;
    if (host.value == null) host.value = bridge();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump();
  }

  Future<void> settle(WidgetTester tester, [int frames = 4]) async {
    for (var i = 0; i < frames; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.pump();
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  }

  testWidgets('Page1 只显示运行时八步；完成后进入第 2 页并自动 prepare/catalog', (tester) async {
    mockHost();
    await asAndroid(() async {
      final host = ValueNotifier<UnixHarnessBridge?>(null);
      final store = SettingsStore(persist: false);
      final sandbox = _FakeSandboxClient();
      var entered = 0;

      await pumpBoot(tester,
          host: host,
          sandbox: sandbox,
          onEnter: () => entered += 1,
          store: store,
          icu: _FakeIcuClient());

      // Page1：只有运行时清单，没有能力检测与沙箱行。
      expect(find.text('检测系统能力'), findsNothing);
      expect(find.text('安装 Linux 沙箱'), findsNothing);
      expect(find.byKey(const Key('boot-step-sandbox')), findsNothing);
      expect(find.text('解压运行时'), findsOneWidget);
      expect(find.text('装配插件'), findsOneWidget);
      // 尚未完成：没有进入主界面，也没有自动 install（新的分阶段流程）。
      expect(entered, 0);
      expect(sandbox.prepareCount, 0);
      expect(sandbox.installCount, 0);

      hostLog = _completeLog;
      host.value = bridge();
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);

      // Page2：标题 / 说明 / 能力结论 / 自动 prepare。
      expect(find.byKey(const Key('sandbox-install-title')), findsOneWidget);
      expect(find.text('Linux 沙箱安装'), findsOneWidget);
      expect(find.byKey(const Key('sandbox-install-desc')), findsOneWidget);
      expect(
        find.text('系统能力：内核沙箱可用（Landlock）'),
        findsOneWidget,
      );
      expect(sandbox.prepareCount, 1);
      expect(store.boolOf(SettingsKeys.firstRunSetupDone), isFalse);
      expect(entered, 0);

      // 下载阶段：准备文案 + 百分比。
      expect(find.text('正在准备 Debian 基础环境…'), findsOneWidget);
      expect(find.text('正在连接'), findsOneWidget);
      sandbox.current = makeStatus(phase: 'downloading', progress: 42);
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      expect(find.text('正在下载 42%'), findsOneWidget);

      // 准备阶段：更新软件源列表 + detail。
      sandbox.current = makeStatus(
        phase: 'preparing',
        progress: 100,
        baseReady: true,
        detail: 'Hit:1 http://mirrors.aliyun.com/debian bookworm InRelease',
      );
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      expect(find.text('正在更新软件源列表…'), findsOneWidget);
      expect(find.textContaining('mirrors.aliyun.com'), findsOneWidget);

      // 基础就绪 → 拉目录 → 渲染六行版本选择。
      sandbox.current = baseReadyStatus();
      await tester.pump(const Duration(milliseconds: 600));
      await settle(tester);
      expect(sandbox.catalogCount, 1);
      expect(find.text('Debian 基础环境已就绪'), findsOneWidget);
      for (final id in [
        'python3',
        'git',
        'curl',
        'openssl',
        'ca-certificates',
        'nano',
      ]) {
        expect(find.byKey(Key('sandbox-install-pkg-$id')), findsOneWidget,
            reason: id);
      }
      expect(find.text('最新（1:2.39.5-0+deb12u3）'), findsOneWidget);
      expect(find.byKey(const Key('sandbox-install-start')), findsOneWidget);
      expect(find.text('开始安装'), findsOneWidget);

      await unmount(tester);
    });
  });

  testWidgets('选旧版本后开始安装：startInstall 收到选择，逐项进度，完成后回调一次并进入', (tester) async {
    mockHost();
    await asAndroid(() async {
      final host = ValueNotifier<UnixHarnessBridge?>(null);
      final store = SettingsStore(persist: false);
      final sandbox = _FakeSandboxClient(status: baseReadyStatus());
      var entered = 0;

      await enterPage2(tester,
          host: host,
          sandbox: sandbox,
          onEnter: () => entered += 1,
          store: store);

      expect(sandbox.prepareCount, 1);
      expect(sandbox.catalogCount, 1);
      expect(find.byKey(const Key('sandbox-install-start')), findsOneWidget);

      // 打开 Git 版本下拉，选旧版（index 1 = versions[1]）。
      await tester.ensureVisible(find.byKey(const Key('sandbox-install-pkg-git')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('sandbox-install-pkg-git')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('sandbox-install-version-git-1')));
      await tester.pumpAndSettle();
      expect(find.text('1:2.39.5-0+deb12u2'), findsOneWidget);

      // 点开始安装：只带已加载的六个组件，git=旧版，其余空串（最新）。
      await tester.tap(find.byKey(const Key('sandbox-install-start')));
      await tester.pump();
      await tester.pump();
      expect(sandbox.startInstallCount, 1);
      expect(sandbox.lastSelections, <String, String>{
        'python3': '',
        'git': '1:2.39.5-0+deb12u2',
        'curl': '',
        'openssl': '',
        'ca-certificates': '',
        'nano': '',
      });
      expect(find.text('等待安装'), findsNWidgets(6));

      // 逐项状态：python3 完成、git 安装中、nano 等待。
      sandbox.current = makeStatus(
        phase: 'installing',
        progress: 50,
        baseReady: true,
        catalogReady: true,
        packages: const <SandboxPackageProgress>[
          SandboxPackageProgress(id: 'python3', name: 'Python 3', phase: 'done'),
          SandboxPackageProgress(
            id: 'git',
            name: 'Git',
            phase: 'installing',
            detail: 'Get:1 http://deb.debian.org git',
          ),
          SandboxPackageProgress(id: 'curl', name: 'curl', phase: 'pending'),
          SandboxPackageProgress(
              id: 'openssl', name: 'OpenSSL', phase: 'pending'),
          SandboxPackageProgress(
              id: 'ca-certificates', name: 'CA 证书', phase: 'pending'),
          SandboxPackageProgress(id: 'nano', name: 'Nano 编辑器', phase: 'pending'),
        ],
      );
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      expect(
        find.descendant(
          of: find.byKey(const Key('sandbox-install-pkg-status-python3')),
          matching: find.text('已完成'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('sandbox-install-pkg-status-git')),
          matching: find.text('安装中…'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('sandbox-install-pkg-status-nano')),
          matching: find.text('等待安装'),
        ),
        findsOneWidget,
      );
      // 安装中：主按钮禁用「正在安装…」+ 取消。
      expect(find.text('正在安装…'), findsOneWidget);
      expect(find.byKey(const Key('sandbox-install-cancel')), findsOneWidget);

      // 全部完成 → 完成态 + 延迟回调 → 写标记并进入主界面。
      sandbox.current = makeStatus(
        ready: true,
        phase: 'ready',
        progress: 100,
        baseReady: true,
        catalogReady: true,
        packages: const <SandboxPackageProgress>[
          SandboxPackageProgress(id: 'python3', name: 'Python 3', phase: 'done'),
          SandboxPackageProgress(id: 'git', name: 'Git', phase: 'done'),
          SandboxPackageProgress(id: 'curl', name: 'curl', phase: 'done'),
          SandboxPackageProgress(id: 'openssl', name: 'OpenSSL', phase: 'done'),
          SandboxPackageProgress(
              id: 'ca-certificates', name: 'CA 证书', phase: 'done'),
          SandboxPackageProgress(id: 'nano', name: 'Nano 编辑器', phase: 'done'),
        ],
      );
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      expect(find.byKey(const Key('sandbox-install-done')), findsOneWidget);
      expect(find.text('安装完成'), findsOneWidget);
      expect(entered, 0);
      expect(store.boolOf(SettingsKeys.firstRunSetupDone), isFalse);

      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      await tester.pump();
      expect(entered, 1);
      expect(store.boolOf(SettingsKeys.firstRunSetupDone), isTrue);

      // 不重复回调。
      await tester.pump(const Duration(seconds: 1));
      expect(entered, 1);

      await unmount(tester);
    });
  });

  testWidgets('安装失败：显示错误卡与重试/稍后再说；重试再调 startInstall，稍后再说写标记进入', (tester) async {
    mockHost();
    await asAndroid(() async {
      final host = ValueNotifier<UnixHarnessBridge?>(null);
      final store = SettingsStore(persist: false);
      final sandbox = _FakeSandboxClient(status: baseReadyStatus());
      var entered = 0;

      await enterPage2(tester,
          host: host,
          sandbox: sandbox,
          onEnter: () => entered += 1,
          store: store);
      expect(find.byKey(const Key('sandbox-install-start')), findsOneWidget);

      await tester.tap(find.byKey(const Key('sandbox-install-start')));
      await tester.pump();
      await tester.pump();
      expect(sandbox.startInstallCount, 1);

      sandbox.current = makeStatus(
        phase: 'failed',
        progress: 50,
        baseReady: true,
        catalogReady: true,
        error: '安装「Git」失败：E: Unable to locate package git',
        packages: const <SandboxPackageProgress>[
          SandboxPackageProgress(id: 'python3', name: 'Python 3', phase: 'done'),
          SandboxPackageProgress(id: 'git', name: 'Git', phase: 'failed'),
          SandboxPackageProgress(id: 'curl', name: 'curl', phase: 'pending'),
          SandboxPackageProgress(
              id: 'openssl', name: 'OpenSSL', phase: 'pending'),
          SandboxPackageProgress(
              id: 'ca-certificates', name: 'CA 证书', phase: 'pending'),
          SandboxPackageProgress(id: 'nano', name: 'Nano 编辑器', phase: 'pending'),
        ],
      );
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();

      expect(find.byKey(const Key('sandbox-install-error')), findsOneWidget);
      expect(find.textContaining('Unable to locate package git'), findsOneWidget);
      expect(find.byKey(const Key('sandbox-install-retry')), findsOneWidget);
      expect(find.byKey(const Key('sandbox-install-skip')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('sandbox-install-pkg-status-git')),
          matching: find.text('失败'),
        ),
        findsOneWidget,
      );

      // 点重试：按当前选择再发一次 startInstall。
      await tester.tap(find.byKey(const Key('sandbox-install-retry')));
      await tester.pump();
      await tester.pump();
      expect(sandbox.startInstallCount, 2);
      expect(sandbox.lastSelections?['git'], '');

      // 又失败 → 点「稍后再说」→ 写标记并进入主界面。
      sandbox.current = makeStatus(
        phase: 'failed',
        progress: 0,
        baseReady: true,
        catalogReady: true,
        error: '安装「Git」失败：超时（180 秒）',
      );
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      expect(find.byKey(const Key('sandbox-install-skip')), findsOneWidget);

      await tester.tap(find.byKey(const Key('sandbox-install-skip')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      await tester.pump();

      expect(entered, 1);
      expect(store.boolOf(SettingsKeys.firstRunSetupDone), isTrue);

      await unmount(tester);
    });
  });

  testWidgets('failed + prepared/readyBase 同时为真：错误与重试/稍后再说优先于「基础环境已就绪」',
      (tester) async {
    mockHost();
    await asAndroid(() async {
      final host = ValueNotifier<UnixHarnessBridge?>(null);
      final store = SettingsStore(persist: false);
      final sandbox = _FakeSandboxClient(status: makeStatus(
        phase: 'failed',
        baseReady: true,
        catalogReady: true,
        error: '下载校验失败：SHA-256 不匹配',
      ));
      var entered = 0;

      await enterPage2(tester,
          host: host,
          sandbox: sandbox,
          onEnter: () => entered += 1,
          store: store);

      expect(find.text('Debian 基础环境已就绪'), findsNothing);
      expect(find.byKey(const Key('sandbox-install-prepare-error')), findsOneWidget);
      expect(find.textContaining('SHA-256'), findsOneWidget);
      expect(find.byKey(const Key('sandbox-install-prepare-retry')), findsOneWidget);
      expect(find.byKey(const Key('sandbox-install-skip')), findsOneWidget);
      expect(find.byKey(const Key('sandbox-install-start')), findsNothing);

      // 重试按钮必须可点：点击后重新发 prepare。
      final retry = tester.widget<TextButton>(
          find.byKey(const Key('sandbox-install-prepare-retry')));
      expect(retry.onPressed, isNotNull);
      await tester.tap(find.byKey(const Key('sandbox-install-prepare-retry')));
      await settle(tester);
      expect(sandbox.prepareCount, 2);

      // 原生 startInstall 校验失败会保留 ready_base 相位、只写 error：同样不能误显就绪。
      sandbox.current = makeStatus(
        phase: 'ready_base',
        baseReady: true,
        catalogReady: true,
        error: '所选版本在当前软件源中不存在',
      );
      await tester.tap(find.byKey(const Key('sandbox-install-prepare-retry')));
      await settle(tester);
      expect(sandbox.prepareCount, 3);
      expect(find.text('Debian 基础环境已就绪'), findsNothing);
      expect(find.byKey(const Key('sandbox-install-prepare-error')), findsOneWidget);
      expect(find.textContaining('所选版本'), findsOneWidget);
      expect(find.byKey(const Key('sandbox-install-prepare-retry')), findsOneWidget);
      expect(find.byKey(const Key('sandbox-install-skip')), findsOneWidget);

      // 「稍后再说」可点，写标记并进入主界面。
      final skip = tester.widget<TextButton>(find.byKey(const Key('sandbox-install-skip')));
      expect(skip.onPressed, isNotNull);
      await tester.tap(find.byKey(const Key('sandbox-install-skip')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      await tester.pump();
      expect(entered, 1);
      expect(store.boolOf(SettingsKeys.firstRunSetupDone), isTrue);

      await unmount(tester);
    });
  });

  testWidgets('准备失败可重试；preparing 文案；目录失败可重试加载', (tester) async {
    mockHost();
    await asAndroid(() async {
      final host = ValueNotifier<UnixHarnessBridge?>(null);
      final store = SettingsStore(persist: false);
      final sandbox = _FakeSandboxClient();
      var entered = 0;

      // 初始 idle → prepare() 自动进入 downloading。
      await enterPage2(tester,
          host: host,
          sandbox: sandbox,
          onEnter: () => entered += 1,
          store: store);
      expect(sandbox.prepareCount, 1);
      expect(find.text('正在准备 Debian 基础环境…'), findsOneWidget);

      // 准备失败：错误原文 + 重试 / 稍后再说（不是安装错误卡）。
      sandbox.current = makeStatus(
        phase: 'failed',
        error: '下载校验失败：SHA-256 不匹配',
      );
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      expect(find.byKey(const Key('sandbox-install-prepare-error')), findsOneWidget);
      expect(find.textContaining('SHA-256'), findsOneWidget);
      expect(find.byKey(const Key('sandbox-install-prepare-retry')), findsOneWidget);
      expect(find.byKey(const Key('sandbox-install-skip')), findsOneWidget);
      expect(find.byKey(const Key('sandbox-install-error')), findsNothing);

      // 重试 prepare → 回到下载文案。
      await tester.tap(find.byKey(const Key('sandbox-install-prepare-retry')));
      await tester.pump();
      await tester.pump();
      expect(sandbox.prepareCount, 2);
      expect(find.text('正在准备 Debian 基础环境…'), findsOneWidget);

      // preparing 阶段文案 + detail。
      sandbox.current = makeStatus(
        phase: 'preparing',
        progress: 100,
        baseReady: true,
        detail: 'Get:1 http://mirrors.aliyun.com/debian bookworm InRelease',
      );
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      expect(find.text('正在更新软件源列表…'), findsOneWidget);
      expect(find.textContaining('mirrors.aliyun.com'), findsOneWidget);
      expect(sandbox.catalogCount, 0);

      // 目录为空（失败）→ 错误卡 + 重试加载目录；按钮不可用。
      sandbox.catalogPackages = const <SandboxCatalogPackage>[];
      sandbox.current = baseReadyStatus();
      await tester.pump(const Duration(milliseconds: 600));
      await settle(tester);
      expect(find.byKey(const Key('sandbox-install-catalog-error')), findsOneWidget);
      expect(
          find.byKey(const Key('sandbox-install-catalog-retry')), findsOneWidget);
      await tester.tap(find.byKey(const Key('sandbox-install-start')));
      await tester.pump();
      expect(sandbox.startInstallCount, 0);

      // 目录重试成功 → 六行可选。
      sandbox.catalogPackages = defaultCatalog();
      await tester.tap(find.byKey(const Key('sandbox-install-catalog-retry')));
      await settle(tester);
      expect(sandbox.catalogCount, 2);
      expect(find.byKey(const Key('sandbox-install-catalog-error')), findsNothing);
      expect(find.byKey(const Key('sandbox-install-pkg-git')), findsOneWidget);

      await unmount(tester);
    });
  });

  testWidgets('安装中取消：回 ready_base 选择态，不调用 onFinished', (tester) async {
    mockHost();
    await asAndroid(() async {
      final host = ValueNotifier<UnixHarnessBridge?>(null);
      final store = SettingsStore(persist: false);
      final sandbox = _FakeSandboxClient(status: baseReadyStatus());
      var entered = 0;

      await enterPage2(tester,
          host: host,
          sandbox: sandbox,
          onEnter: () => entered += 1,
          store: store);
      await tester.tap(find.byKey(const Key('sandbox-install-start')));
      await tester.pump();
      await tester.pump();

      sandbox.current = makeStatus(
        phase: 'installing',
        progress: 30,
        baseReady: true,
        catalogReady: true,
        packages: const <SandboxPackageProgress>[
          SandboxPackageProgress(id: 'python3', name: 'Python 3', phase: 'done'),
          SandboxPackageProgress(id: 'git', name: 'Git', phase: 'installing'),
          SandboxPackageProgress(id: 'curl', name: 'curl', phase: 'pending'),
          SandboxPackageProgress(
              id: 'openssl', name: 'OpenSSL', phase: 'pending'),
          SandboxPackageProgress(
              id: 'ca-certificates', name: 'CA 证书', phase: 'pending'),
          SandboxPackageProgress(id: 'nano', name: 'Nano 编辑器', phase: 'pending'),
        ],
      );
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      expect(find.byKey(const Key('sandbox-install-pkg-status-git')), findsOneWidget);

      await tester.tap(find.byKey(const Key('sandbox-install-cancel')));
      await tester.pump();
      await tester.pump();
      expect(sandbox.cancelCount, 1);
      expect(find.text('开始安装'), findsOneWidget);
      expect(find.byKey(const Key('sandbox-install-start')), findsOneWidget);
      expect(find.byKey(const Key('sandbox-install-pkg-status-git')), findsNothing);
      expect(entered, 0);

      // 轮询已停：等 2 秒也不会再变化。
      final readsAfterCancel = sandbox.statusCount;
      await tester.pump(const Duration(seconds: 2));
      expect(sandbox.statusCount, readsAfterCancel);

      await unmount(tester);
    });
  });

  testWidgets('日常启动（firstRunSetupDone=true, needsUnpack=false）：slim，不出现 Page2', (tester) async {
    mockHost();
    await asAndroid(() async {
      final host = ValueNotifier<UnixHarnessBridge?>(null);
      final store = SettingsStore(persist: false);
      store.putBool(SettingsKeys.firstRunSetupDone, true);
      final sandbox = _FakeSandboxClient();
      var entered = 0;

      await pumpBoot(tester,
          host: host,
          sandbox: sandbox,
          onEnter: () => entered += 1,
          store: store);

      expect(find.text('HARNESS ANDROID'), findsOneWidget);
      expect(find.text('检测系统能力'), findsNothing);
      expect(find.text('安装 Linux 沙箱'), findsNothing);
      expect(find.byKey(const Key('sandbox-install-title')), findsNothing);
      expect(sandbox.installCount, 0);
      expect(sandbox.prepareCount, 0);
      expect(entered, 0);
      final readsAtInit = sandbox.statusCount;
      expect(readsAtInit, 1);

      hostLog = _completeLog;
      host.value = bridge();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(entered, 1);
      expect(find.byKey(const Key('sandbox-install-title')), findsNothing);
      expect(sandbox.installCount, 0);
      expect(sandbox.prepareCount, 0);
      expect(sandbox.statusCount, readsAtInit, reason: '日常启动不轮询沙箱状态');

      await unmount(tester);
    });
  });

  testWidgets('老用户 needsUnpack=true：Page1 完成后直接进入，不弹 Page2', (tester) async {
    mockHost();
    await asAndroid(() async {
      needsUnpack = true;
      final host = ValueNotifier<UnixHarnessBridge?>(null);
      final store = SettingsStore(persist: false);
      store.putBool(SettingsKeys.firstRunSetupDone, true);
      final sandbox = _FakeSandboxClient();
      var entered = 0;

      await pumpBoot(tester,
          host: host,
          sandbox: sandbox,
          onEnter: () => entered += 1,
          store: store);
      expect(find.text('解压运行时'), findsOneWidget);
      expect(find.byKey(const Key('boot-step-sandbox')), findsNothing);

      hostLog = _completeLog;
      host.value = bridge();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      await tester.pump();

      expect(entered, 1);
      expect(find.byKey(const Key('sandbox-install-title')), findsNothing);
      expect(sandbox.prepareCount, 0);
      expect(sandbox.installCount, 0);
      expect(store.boolOf(SettingsKeys.firstRunSetupDone), isTrue);

      await unmount(tester);
    });
  });

  testWidgets('首次启动但沙箱不可用：不出现 Page2，写标记后直接进入', (tester) async {
    mockHost();
    await asAndroid(() async {
      final host = ValueNotifier<UnixHarnessBridge?>(null);
      final store = SettingsStore(persist: false);
      final sandbox = _FakeSandboxClient(
        status: SandboxStatus.unavailable,
      );
      var entered = 0;

      await pumpBoot(tester,
          host: host,
          sandbox: sandbox,
          onEnter: () => entered += 1,
          store: store);
      expect(find.text('HARNESS ANDROID'), findsOneWidget);
      expect(find.byKey(const Key('sandbox-install-title')), findsNothing);

      hostLog = _completeLog;
      host.value = bridge();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump();

      expect(entered, 1);
      expect(store.boolOf(SettingsKeys.firstRunSetupDone), isTrue);
      expect(find.byKey(const Key('sandbox-install-title')), findsNothing);
      expect(sandbox.prepareCount, 0);

      await unmount(tester);
    });
  });

  testWidgets('首次启动且沙箱已就绪：Page1 完成后直接写标记进入，不弹 Page2', (tester) async {
    mockHost();
    await asAndroid(() async {
      final host = ValueNotifier<UnixHarnessBridge?>(null);
      final store = SettingsStore(persist: false);
      final sandbox = _FakeSandboxClient(
        status: makeStatus(
          ready: true,
          phase: 'ready',
          progress: 100,
          baseReady: true,
          catalogReady: true,
        ),
      );
      var entered = 0;

      await pumpBoot(tester,
          host: host,
          sandbox: sandbox,
          onEnter: () => entered += 1,
          store: store);
      hostLog = _completeLog;
      host.value = bridge();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      await tester.pump();

      expect(entered, 1);
      expect(store.boolOf(SettingsKeys.firstRunSetupDone), isTrue);
      expect(find.byKey(const Key('sandbox-install-title')), findsNothing);
      expect(sandbox.prepareCount, 0);
      expect(sandbox.installCount, 0);

      await unmount(tester);
    });
  });

  testWidgets('Page1 自动下载完整语言数据：进度 / 已就绪，只触发一次 install', (tester) async {
    mockHost();
    await asAndroid(() async {
      needsUnpack = true;
      final host = ValueNotifier<UnixHarnessBridge?>(null);
      final store = SettingsStore(persist: false);
      store.putBool(SettingsKeys.firstRunSetupDone, true);
      final sandbox = _FakeSandboxClient();
      final icu = _FakeIcuClient(status: makeIcu());
      var entered = 0;

      await pumpBoot(tester,
          host: host,
          sandbox: sandbox,
          onEnter: () => entered += 1,
          store: store,
          icu: icu);
      await settle(tester);

      expect(icu.installs, 1, reason: '首次启动默认自动下载一次');
      expect(find.byKey(const Key('boot-step-icu')), findsOneWidget);
      expect(find.text('下载完整语言数据'), findsOneWidget);

      icu.current = makeIcu(phase: 'downloading', progress: 42);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(find.text('下载中 42%'), findsOneWidget);

      icu.current = makeIcu(installed: true, valid: true);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(find.text('已就绪（重启后生效）'), findsOneWidget);
      expect(icu.installs, 1, reason: '不因轮询重复 install');

      await unmount(tester);
    });
  });

  testWidgets('ICU 失败只显示 warning，不阻塞 Page1→Page2', (tester) async {
    mockHost();
    await asAndroid(() async {
      final host = ValueNotifier<UnixHarnessBridge?>(null);
      final store = SettingsStore(persist: false);
      final sandbox = _FakeSandboxClient();
      final icu = _FakeIcuClient(status: makeIcu());
      var entered = 0;

      await pumpBoot(tester,
          host: host,
          sandbox: sandbox,
          onEnter: () => entered += 1,
          store: store,
          icu: icu);
      await settle(tester);
      expect(icu.installs, 1);

      icu.current = makeIcu(phase: 'failed', error: '服务器返回 HTTP 403');
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(find.text('稍后可在设置重试'), findsOneWidget);

      // 仍按原流程进入 Page2。
      hostLog = _completeLog;
      host.value = bridge();
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);

      expect(find.byKey(const Key('sandbox-install-title')), findsOneWidget);
      expect(sandbox.prepareCount, 1);
      expect(entered, 0);

      await unmount(tester);
    });
  });

  testWidgets('ICU 通道不可用：不显示该行、不调 install', (tester) async {
    mockHost();
    await asAndroid(() async {
      needsUnpack = true;
      final host = ValueNotifier<UnixHarnessBridge?>(null);
      final store = SettingsStore(persist: false);
      store.putBool(SettingsKeys.firstRunSetupDone, true);
      final sandbox = _FakeSandboxClient();
      final icu = _FakeIcuClient(status: IcuStatus.unavailable);
      var entered = 0;

      await pumpBoot(tester,
          host: host,
          sandbox: sandbox,
          onEnter: () => entered += 1,
          store: store,
          icu: icu);
      await settle(tester);

      expect(find.byKey(const Key('boot-step-icu')), findsNothing);
      expect(find.text('下载完整语言数据'), findsNothing);
      expect(icu.installs, 0);

      await unmount(tester);
    });
  });

  testWidgets('日常启动（slim）：不自动下载 ICU，也不读 ICU 状态', (tester) async {
    mockHost();
    await asAndroid(() async {
      final host = ValueNotifier<UnixHarnessBridge?>(null);
      final store = SettingsStore(persist: false);
      store.putBool(SettingsKeys.firstRunSetupDone, true);
      final sandbox = _FakeSandboxClient();
      final icu = _FakeIcuClient(status: makeIcu());
      var entered = 0;

      await pumpBoot(tester,
          host: host,
          sandbox: sandbox,
          onEnter: () => entered += 1,
          store: store,
          icu: icu);
      await settle(tester);
      expect(icu.reads, 0);
      expect(icu.installs, 0);
      expect(find.byKey(const Key('boot-step-icu')), findsNothing);

      await unmount(tester);
    });
  });

  testWidgets('360×640 窄屏：Page2 不溢出（列表 + 固定底栏）', (tester) async {
    mockHost();
    await asAndroid(() async {
      final host = ValueNotifier<UnixHarnessBridge?>(null);
      final store = SettingsStore(persist: false);
      final sandbox = _FakeSandboxClient(status: baseReadyStatus());
      var entered = 0;

      await enterPage2(tester,
          host: host,
          sandbox: sandbox,
          onEnter: () => entered += 1,
          store: store,
          size: const Size(360, 640));
      expect(tester.takeException(), isNull);
      expect(find.byType(SandboxInstallScreen), findsOneWidget);

      // 滚到底部也不能溢出。
      final scroll = find.byType(SingleChildScrollView).first;
      await tester.drag(scroll, const Offset(0, -500));
      await tester.pump();
      expect(tester.takeException(), isNull);
      await tester.drag(scroll, const Offset(0, 500));
      await tester.pump();

      // 开始安装 → 逐项状态与底栏（禁用主按钮 + 取消）都不溢出。
      await tester.tap(find.byKey(const Key('sandbox-install-start')));
      await tester.pump();
      await tester.pump();
      expect(tester.takeException(), isNull);

      await unmount(tester);
    });
  });
}
