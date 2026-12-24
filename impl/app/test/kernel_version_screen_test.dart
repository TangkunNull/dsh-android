/// 「DSH 内核版本」界面：当前版本卡、镜像/版本列表、更新/回退/替换、
/// 降级二次确认、离线导入、任务面板，以及设置页入口与分区。
library kernel_version_screen_test;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/kernel_client.dart';
import 'package:dsh_native/kernel_version_screen.dart';
import 'package:dsh_native/plugin_manager.dart';
import 'package:dsh_native/settings_screen.dart';

/// 注入式假客户端：不碰真实 MethodChannel，记录所有动作调用。
class FakeKernelClient extends KernelClient {
  final List<String> calls = <String>[];
  final List<Map<String, dynamic>> startArgs = <Map<String, dynamic>>[];
  final List<String> importedUris = <String>[];

  KernelStatus statusReply;
  KernelProbeResult probeReply;
  KernelActionResult actionReply;
  String? pickedUri;
  String logReply;

  FakeKernelClient({
    this.statusReply = const KernelStatus(
      currentVersion: '0.3.0-rc.4',
      currentBuildId: '1e8afb6c4568ea37',
      source: 'asset',
      canRollback: true,
    ),
    this.probeReply = const KernelProbeResult(ok: true),
    this.actionReply = const KernelActionResult(accepted: true, jobId: 'u-1'),
    this.pickedUri = 'content://picker/document/0.3.0-rc.4.zip',
    this.logReply = '[kernel] full log line\n',
  }) : super(pollInterval: const Duration(hours: 1));

  @override
  Future<KernelStatus> status() async {
    calls.add('status');
    return statusReply;
  }

  @override
  Future<KernelProbeResult> probe() async {
    calls.add('probe');
    return probeReply;
  }

  @override
  Future<KernelActionResult> startUpdate({
    String? version,
    String? mirror,
    bool confirmDowngrade = false,
  }) async {
    calls.add('startUpdate');
    startArgs.add(<String, dynamic>{
      'version': version ?? '',
      'mirror': mirror ?? '',
      'confirmDowngrade': confirmDowngrade,
    });
    return actionReply;
  }

  @override
  Future<String?> pickLayerFile() async {
    calls.add('pickLayerFile');
    return pickedUri;
  }

  @override
  Future<KernelActionResult> importLayer(String uri) async {
    calls.add('importLayer');
    importedUris.add(uri);
    return actionReply;
  }

  @override
  Future<KernelActionResult> cancel() async {
    calls.add('cancel');
    return actionReply;
  }

  @override
  Future<KernelActionResult> rollback() async {
    calls.add('rollback');
    return actionReply;
  }

  @override
  Future<KernelActionResult> cleanup() async {
    calls.add('cleanup');
    return actionReply;
  }

  @override
  Future<String> log() async {
    calls.add('log');
    return logReply;
  }
}

KernelProbeResult _probedMirrors({bool ok = true}) => KernelProbeResult(
      ok: ok,
      cachedAt: 1700000000000,
      versions: const <String>['0.4.0-alpha.1', '0.3.0-rc.6', '0.3.0-rc.5', '0.3.0-rc.4', '0.2.2-rc.1'],
      distTags: const <String, String>{
        'latest': '0.3.0-rc.4',
        'next': '0.3.0-rc.6',
        'alpha': '0.4.0-alpha.1',
      },
      mirrors: <KernelMirror>[
        KernelMirror(
          id: 'npmjs',
          name: 'npm 官方',
          url: 'https://registry.npmjs.org/',
          latencyMs: 0,
          ok: false,
          error: '连接超时',
        ),
        KernelMirror(
          id: 'npmmirror',
          name: 'npmmirror',
          url: 'https://registry.npmmirror.com/',
          latencyMs: 320,
          ok: ok,
          error: ok ? '' : '404 Not Found',
          versions: <String>['0.4.0-alpha.1', '0.3.0-rc.6', '0.3.0-rc.5', '0.3.0-rc.4', '0.2.2-rc.1'],
          distTags: const <String, String>{
            'latest': '0.3.0-rc.4',
            'next': '0.3.0-rc.6',
            'alpha': '0.4.0-alpha.1',
          },
        ),
      ],
    );

Future<void> tapKey(WidgetTester tester, Key key) async {
  final finder = find.byKey(key);
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Widget _wrap(Widget child) => MaterialApp(home: child);

void main() {
  testWidgets('当前版本卡：版本/buildId/来源、检查更新、回退与清理', (tester) async {
    final client = FakeKernelClient();
    await tester.pumpWidget(_wrap(KernelVersionScreen(client: client)));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('kernel-version-title')), findsOneWidget);
    expect(find.byKey(const Key('kernel-current-version')), findsOneWidget);
    expect(find.text('0.3.0-rc.4'), findsWidgets);
    expect(find.byKey(const Key('kernel-current-build-id')), findsOneWidget);
    expect(find.text('1e8afb6c4568ea37'), findsWidgets);
    expect(find.byKey(const Key('kernel-current-source')), findsOneWidget);
    expect(find.text('内置'), findsWidgets);

    expect(find.byKey(const Key('kernel-rollback-button')), findsOneWidget);
    expect(tester.widget<OutlinedButton>(find.byKey(const Key('kernel-rollback-button'))).onPressed,
        isNotNull);

    await tapKey(tester, const Key('kernel-probe-button'));
    expect(client.calls, contains('probe'));

    await tapKey(tester, const Key('kernel-rollback-button'));
    expect(client.calls, contains('rollback'));

    await tapKey(tester, const Key('kernel-cleanup-button'));
    expect(client.calls, contains('cleanup'));
  });

  testWidgets('无上一版本时回退按钮禁用', (tester) async {
    final client = FakeKernelClient(
      statusReply: const KernelStatus(currentVersion: '0.3.0-rc.4', canRollback: false),
    );
    await tester.pumpWidget(_wrap(KernelVersionScreen(client: client)));
    await tester.pumpAndSettle();
    expect(
      tester.widget<OutlinedButton>(find.byKey(const Key('kernel-rollback-button'))).onPressed,
      isNull,
    );
  });

  testWidgets('镜像延迟/失败原因与版本徽章、更新/回退/替换按钮', (tester) async {
    final client = FakeKernelClient(probeReply: _probedMirrors());
    await tester.pumpWidget(_wrap(KernelVersionScreen(client: client)));
    await tester.pumpAndSettle();
    await tapKey(tester, const Key('kernel-probe-button'));

    expect(find.byKey(const Key('kernel-mirror-npmmirror')), findsOneWidget);
    expect(find.text('320 ms'), findsOneWidget);
    expect(find.text('连接超时'), findsOneWidget);
    expect(find.text('不可用'), findsOneWidget);

    await tapKey(tester, const Key('kernel-mirror-npmmirror'));

    expect(find.byKey(const Key('kernel-version-row-0.3.0-rc.4')), findsOneWidget);
    expect(find.text('当前使用'), findsWidgets);
    expect(find.byKey(const Key('kernel-version-compat-0.2.2-rc.1')), findsOneWidget);
    expect(find.text('已适配'), findsWidgets);
    expect(find.byKey(const Key('kernel-version-compat-0.4.0-alpha.1')), findsOneWidget);
    expect(find.text('实验性'), findsWidgets);
    expect(find.byKey(const Key('kernel-version-tag-0.3.0-rc.4-latest')), findsOneWidget);
    expect(find.byKey(const Key('kernel-version-tag-0.3.0-rc.6-next')), findsOneWidget);
    expect(find.byKey(const Key('kernel-version-tag-0.4.0-alpha.1-alpha')), findsOneWidget);

    expect(find.byKey(const Key('kernel-version-action-0.3.0-rc.5')), findsOneWidget);
    expect(find.text('更新'), findsWidgets);
    expect(find.byKey(const Key('kernel-version-row-0.2.2-rc.1')), findsOneWidget);
    expect(find.text('回退'), findsWidgets);
  });

  testWidgets('更新直接调用 startUpdate 且带上所选镜像', (tester) async {
    final client = FakeKernelClient(
      statusReply: const KernelStatus(currentVersion: '0.2.2-rc.1', canRollback: true),
      probeReply: _probedMirrors(),
    );
    await tester.pumpWidget(_wrap(KernelVersionScreen(client: client)));
    await tester.pumpAndSettle();
    await tapKey(tester, const Key('kernel-probe-button'));
    await tapKey(tester, const Key('kernel-mirror-npmmirror'));

    await tapKey(tester, const Key('kernel-version-action-0.3.0-rc.4'));
    expect(client.startArgs.single, <String, dynamic>{
      'version': '0.3.0-rc.4',
      'mirror': 'https://registry.npmmirror.com/',
      'confirmDowngrade': false,
    });
  });

  testWidgets('降级二次确认：未勾选不可确认，勾选后确认并带 confirmDowngrade', (tester) async {
    final client = FakeKernelClient();
    await tester.pumpWidget(_wrap(KernelVersionScreen(client: client)));
    await tester.pumpAndSettle();

    await tapKey(tester, const Key('kernel-version-action-0.2.2-rc.1'));
    expect(find.byKey(const Key('kernel-downgrade-dialog')), findsOneWidget);
    expect(find.textContaining('会保留当前版本为上一版本，运行时将自动重启'), findsOneWidget);
    expect(find.byKey(const Key('kernel-downgrade-ack')), findsOneWidget);
    expect(
      tester.widget<ElevatedButton>(find.byKey(const Key('kernel-downgrade-confirm'))).onPressed,
      isNull,
    );
    expect(client.startArgs, isEmpty);

    await tapKey(tester, const Key('kernel-downgrade-ack'));
    expect(
      tester.widget<ElevatedButton>(find.byKey(const Key('kernel-downgrade-confirm'))).onPressed,
      isNotNull,
    );
    await tapKey(tester, const Key('kernel-downgrade-confirm'));
    expect(client.startArgs.single, <String, dynamic>{
      'version': '0.2.2-rc.1',
      'mirror': '',
      'confirmDowngrade': true,
    });
  });

  testWidgets('实验性版本也需要勾选确认', (tester) async {
    final client = FakeKernelClient();
    await tester.pumpWidget(_wrap(KernelVersionScreen(client: client)));
    await tester.pumpAndSettle();
    await tapKey(tester, const Key('kernel-version-action-0.4.0-alpha.1'));
    expect(find.byKey(const Key('kernel-downgrade-dialog')), findsOneWidget);
    await tapKey(tester, const Key('kernel-downgrade-cancel'));
    expect(client.startArgs, isEmpty);
  });

  testWidgets('离线导入：选文件显示文件名并走导入通道', (tester) async {
    final client = FakeKernelClient();
    await tester.pumpWidget(_wrap(KernelVersionScreen(client: client)));
    await tester.pumpAndSettle();
    expect(find.textContaining('.tar.zst'), findsOneWidget);

    await tapKey(tester, const Key('kernel-import-button'));
    expect(find.byKey(const Key('kernel-import-file-label')), findsOneWidget);
    expect(find.text('已选择：0.3.0-rc.4.zip'), findsOneWidget);
    expect(client.importedUris.single, 'content://picker/document/0.3.0-rc.4.zip');
  });

  testWidgets('任务面板：进度/字节/日志尾/取消与完整日志', (tester) async {
    final client = FakeKernelClient(
      statusReply: const KernelStatus(
        phase: 'downloading',
        progress: 64,
        bytesDownloaded: 64 * 1024 * 1024,
        bytesTotal: 100 * 1024 * 1024,
        logTail: <String>['[kernel] downloading', '[kernel] 64%'],
        currentVersion: '0.3.0-rc.4',
        targetVersion: '0.3.0-rc.5',
      ),
    );
    await tester.pumpWidget(_wrap(KernelVersionScreen(client: client)));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('kernel-task-panel')), findsOneWidget);
    expect(find.text('正在下载内核层包'), findsOneWidget);
    expect(find.byKey(const Key('kernel-task-progress')), findsOneWidget);
    expect(find.byKey(const Key('kernel-task-bytes')), findsOneWidget);
    expect(find.text('64.0 MB / 100.0 MB'), findsOneWidget);
    expect(find.byKey(const Key('kernel-task-log')), findsOneWidget);
    expect(find.textContaining('[kernel] 64%'), findsOneWidget);

    await tapKey(tester, const Key('kernel-task-cancel'));
    expect(client.calls, contains('cancel'));

    await tapKey(tester, const Key('kernel-task-log-button'));
    expect(find.byKey(const Key('kernel-log-dialog')), findsOneWidget);
    expect(find.byKey(const Key('kernel-log-content')), findsOneWidget);
    expect(
      tester.widget<SelectableText>(find.byKey(const Key('kernel-log-content'))).data,
      contains('[kernel] full log line'),
    );
  });

  testWidgets('失败态显示中文原因、已保留原版本与完整日志入口', (tester) async {
    final client = FakeKernelClient(
      statusReply: const KernelStatus(
        phase: 'failed',
        error: '新内核真机启动校验未通过',
        logTail: <String>['[kernel] boot gate failed'],
        currentVersion: '0.3.0-rc.4',
        canRollback: true,
      ),
    );
    await tester.pumpWidget(_wrap(KernelVersionScreen(client: client)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('kernel-task-error')), findsOneWidget);
    expect(find.textContaining('新内核真机启动校验未通过'), findsOneWidget);
    expect(find.text('已保留原版本（必要时已自动回退）'), findsOneWidget);
    expect(find.byKey(const Key('kernel-task-log-button')), findsOneWidget);
  });

  testWidgets('平台不支持时不渲染假开关', (tester) async {
    final client = FakeKernelClient(statusReply: KernelStatus.unavailable);
    await tester.pumpWidget(_wrap(KernelVersionScreen(client: client)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('kernel-unavailable')), findsOneWidget);
    expect(find.byKey(const Key('kernel-probe-button')), findsNothing);
  });

  testWidgets('probe 返回真实版本列表与 dist-tags，镜像不一致时提示同步延迟', (tester) async {
    final client = FakeKernelClient(
      probeReply: KernelProbeResult(
        ok: true,
        cachedAt: 1700000000000,
        versions: const <String>['0.3.0-rc.6', '0.3.0-rc.4'],
        distTags: const <String, String>{'latest': '0.3.0-rc.4', 'next': '0.3.0-rc.6'},
        mirrors: <KernelMirror>[
          KernelMirror(
            id: 'npmmirror', name: 'npmmirror', url: 'https://registry.npmmirror.com/',
            latencyMs: 200, ok: true,
            versions: const <String>['0.3.0-rc.6', '0.3.0-rc.4'],
            distTags: const <String, String>{'latest': '0.3.0-rc.4', 'next': '0.3.0-rc.6'},
          ),
          KernelMirror(
            id: 'npmjs', name: 'npm 官方', url: 'https://registry.npmjs.org/',
            latencyMs: 400, ok: true,
            versions: const <String>['0.3.0-rc.6', '0.3.0-rc.4'],
            distTags: const <String, String>{'latest': '0.3.0-rc.4', 'next': '0.3.0-rc.5'},
          ),
        ],
      ),
    );
    await tester.pumpWidget(_wrap(KernelVersionScreen(client: client)));
    await tester.pumpAndSettle();
    await tapKey(tester, const Key('kernel-probe-button'));

    expect(find.byKey(const Key('kernel-version-row-0.3.0-rc.6')), findsOneWidget);
    expect(find.byKey(const Key('kernel-version-tag-0.3.0-rc.6-next')), findsOneWidget);
    expect(find.byKey(const Key('kernel-mirror-sync-hint')), findsOneWidget);
    expect(find.textContaining('镜像同步延迟'), findsOneWidget);
  });

  testWidgets('当前版本卡显示层占用/上一版本/可用空间，缺省回落由系统管理', (tester) async {
    final withBytes = FakeKernelClient(
      statusReply: const KernelStatus(
        currentVersion: '0.3.0-rc.4',
        currentBuildId: '1e8afb6c4568ea37',
        activeBytes: 189359104,
        previousBytes: 188000000,
        freeBytes: 2469629952,
        canRollback: true,
      ),
    );
    await tester.pumpWidget(_wrap(KernelVersionScreen(key: const Key('with-bytes'), client: withBytes)));
    await tester.pumpAndSettle();
    expect(
      tester.widget<Text>(find.byKey(const Key('kernel-current-size'))).data,
      '当前层 180.6 MB · 上一版本 179.3 MB · 可用 2.3 GB',
    );

    final withoutBytes = FakeKernelClient(statusReply: const KernelStatus(currentVersion: '0.3.0-rc.4'));
    await tester.pumpWidget(_wrap(KernelVersionScreen(key: const Key('without-bytes'), client: withoutBytes)));
    await tester.pumpAndSettle();
    expect(
      tester.widget<Text>(find.byKey(const Key('kernel-current-size'))).data,
      '由系统管理',
    );
  });

  testWidgets('设置页：通用设置入口 push 内核版本页，kernel 分区直接嵌入面板', (tester) async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final messenger = TestDefaultBinaryMessengerBinding.instance!.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('ai.dsh/host'), (call) async {
      if (call.method == 'kernelStatus') {
        return <String, dynamic>{
          'available': true,
          'phase': 'idle',
          'currentVersion': '0.3.0-rc.4',
          'currentBuildId': '1e8afb6c4568ea37',
          'canRollback': true,
        };
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(const MethodChannel('ai.dsh/host'), null));

    final client = FakeKernelClient();
    await tester.binding.setSurfaceSize(const Size(800, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_wrap(SettingsScreen(
      registry: PluginRegistry.fromJsonString('[]'),
      kernelClient: client,
      initialSection: 'general',
    )));
    await tester.pumpAndSettle();

    final row = find.byKey(const Key('settings-row-kernel-version'));
    final list = find
        .descendant(
          of: find.byKey(const Key('settings-list')),
          matching: find.byType(Scrollable),
        )
        .first;
    await tester.drag(list, const Offset(0, 2400));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(row, 140, scrollable: list);
    await tester.pumpAndSettle();
    expect(row, findsOneWidget);

    await tapKey(tester, const Key('settings-tap-kernel-version'));
    expect(find.byKey(const Key('kernel-version-title')), findsOneWidget);
    expect(find.byKey(const Key('kernel-current-card')), findsOneWidget);
    await tester.pumpAndSettle();

    await tester.pageBack();
    await tester.pumpAndSettle();
    await tapKey(tester, const Key('settings-tab-kernel'));
    expect(find.byKey(const Key('settings-kernel-section')), findsOneWidget);
    expect(find.byKey(const Key('kernel-current-card')), findsOneWidget);
  });
}
