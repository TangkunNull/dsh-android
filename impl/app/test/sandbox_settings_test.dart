/// 设置页「Linux 沙箱」那一行：状态文案、按钮、错误与不可用回退。
///
/// 断言的是用户能看到的真相：
///
///   * 未装（idle）→「未启用」+「下载安装（27 MB）」；点它发 `sandboxInstall`；
///   * 装好（ready）→「已启用 · 占用 xx MB」+「删除」；点删除有二次确认，确认后
///     才发 `sandboxRemove`；
///   * 后台阶段 → 下载百分比 / 解压 / 安装文案 +「取消」；
///   * 失败 → 错误原因（红色、最多 3 行）+「重试」+「删除」；
///   * 没有通道（桌面 / 测试）→「当前平台不适用」，没有按钮。
library sandbox_settings_test;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/plugin_manager.dart';
import 'package:dsh_native/sandbox_client.dart';
import 'package:dsh_native/settings_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger = TestDefaultBinaryMessengerBinding.instance!.defaultBinaryMessenger;
  const channel = MethodChannel('ai.dsh/host');

  /// 真机 rootfs 解压后的量级（约 270 MB 占用）。
  const int realRootfsBytes = 283000000;

  PluginRegistry registry() => PluginRegistry.fromJsonString('[]');

  Map<String, dynamic> statusMap({
    bool available = true,
    bool ready = false,
    String phase = 'idle',
    int progress = 0,
    String error = '',
    int sizeBytes = 0,
    int receivedBytes = 0,
    int totalBytes = 28311376,
  }) =>
      <String, dynamic>{
        'available': available,
        'ready': ready,
        'phase': phase,
        'progress': progress,
        'receivedBytes': receivedBytes,
        'totalBytes': totalBytes,
        'error': error,
        'rootfsPath': '/data/user/0/com.dshandroid.ai/files/sandbox/rootfs',
        'sizeBytes': sizeBytes,
        'version': 'bookworm',
      };

  late List<MethodCall> calls;
  late Map<String, dynamic> current;

  void mockHost() {
    calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'sandboxStatus':
          return current;
        case 'sandboxInstall':
          return current;
        case 'sandboxCancel':
          current = statusMap();
          return <String, dynamic>{'cancelled': true, 'status': current};
        case 'sandboxRemove':
          current = statusMap();
          return <String, dynamic>{'removed': true, 'status': current};
        default:
          return null;
      }
    });
  }

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<void> pumpSettings(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: SettingsScreen(registry: registry())));
    await tester.pump();
  }

  Future<void> revealSandboxRow(WidgetTester tester) async {
    final row = find.byKey(const Key('settings-row-linux-sandbox'));
    final list = find
        .descendant(
          of: find.byKey(const Key('settings-list')),
          matching: find.byType(Scrollable),
        )
        .first;
    await tester.drag(list, const Offset(0, 2600));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(row, 140, scrollable: list);
    await tester.pumpAndSettle();
  }

  String statusText(WidgetTester tester) =>
      tester.widget<Text>(find.byKey(const Key('settings-sandbox-status'))).data ?? '';

  testWidgets('idle：显示下载按钮并触发 sandboxInstall', (tester) async {
    current = statusMap();
    mockHost();
    await pumpSettings(tester);
    await revealSandboxRow(tester);

    expect(find.text('Linux 沙箱'), findsOneWidget);
    expect(statusText(tester), '未启用');
    expect(find.byKey(const Key('settings-sandbox-install')), findsOneWidget);
    expect(find.text('下载安装（27 MB）'), findsOneWidget);
    expect(find.byKey(const Key('settings-sandbox-remove')), findsNothing);
    // 说明必须写清范围（终端与 AI 命令）与得到什么（apt/git/Python）。
    expect(find.textContaining('迷你 Debian'), findsOneWidget);
    expect(find.textContaining('apt / git / Python'), findsOneWidget);

    // 安装回包进入下载阶段，进度由轮询读到。
    current = statusMap(phase: 'downloading', progress: 42);
    await tester.tap(find.byKey(const Key('settings-sandbox-install')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));

    expect(calls.map((c) => c.method), contains('sandboxInstall'));
    expect(statusText(tester), '正在下载 42%');
    expect(find.byKey(const Key('settings-sandbox-cancel')), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);

    // 让轮询走到 ready 自己停下，否则测试结束会留下 pending Timer。
    current = statusMap(ready: true, phase: 'ready', sizeBytes: realRootfsBytes);
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump();
    expect(statusText(tester), '已启用 · 占用 269.9 MB');
  });

  testWidgets('ready：显示占用与删除，二次确认后才发 sandboxRemove', (tester) async {
    current = statusMap(ready: true, phase: 'ready', sizeBytes: realRootfsBytes);
    mockHost();
    await pumpSettings(tester);
    await revealSandboxRow(tester);

    expect(statusText(tester), '已启用 · 占用 269.9 MB');
    expect(find.byKey(const Key('settings-sandbox-remove')), findsOneWidget);
    expect(find.byKey(const Key('settings-sandbox-install')), findsNothing);

    await tester.tap(find.byKey(const Key('settings-sandbox-remove')));
    await tester.pumpAndSettle();
    // 还没确认：不能已经发删除。
    expect(calls.map((c) => c.method), isNot(contains('sandboxRemove')));
    expect(find.byKey(const Key('settings-sandbox-remove-confirm')), findsOneWidget);
    expect(find.textContaining('回到系统 shell'), findsOneWidget);

    await tester.tap(find.byKey(const Key('settings-sandbox-remove-confirm')));
    await tester.pumpAndSettle();

    expect(calls.map((c) => c.method), contains('sandboxRemove'));
    expect(statusText(tester), '未启用');
    expect(find.byKey(const Key('settings-sandbox-install')), findsOneWidget);
  });

  testWidgets('失败：错误以红字显示（最多 3 行）并有重试', (tester) async {
    current = statusMap(
      phase: 'failed',
      error: '安装 git / Python 失败：E: Unable to locate package python3（检查网络后重试）',
    );
    mockHost();
    await pumpSettings(tester);
    await revealSandboxRow(tester);

    final text = tester.widget<Text>(find.byKey(const Key('settings-sandbox-status')));
    expect(text.data, contains('Unable to locate package'));
    expect(text.maxLines, 3);
    expect(text.style?.color, isNotNull);
    expect(find.byKey(const Key('settings-sandbox-install')), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(find.byKey(const Key('settings-sandbox-remove')), findsOneWidget);
  });

  testWidgets('没有宿主通道（桌面 / 测试）：显示「此平台不支持」且没有按钮', (tester) async {
    // 不设 mock handler：桌面 / 测试里没有 ai.dsh/host。
    await pumpSettings(tester);
    await revealSandboxRow(tester);

    expect(find.byKey(const Key('settings-disabled-linux-sandbox')), findsOneWidget);
    expect(find.text('此平台不支持'), findsOneWidget);
    expect(find.byKey(const Key('settings-sandbox-install')), findsNothing);
    expect(find.byKey(const Key('settings-sandbox-remove')), findsNothing);
  });

  // ── 纯数据层 ──────────────────────────────────────────────────────────

  test('SandboxStatus.fromMap：阶段、busy/failed/ready 与体积口径', () {
    final idle = SandboxStatus.fromMap(statusMap());
    expect(idle.available, isTrue);
    expect(idle.ready, isFalse);
    expect(idle.phase, 'idle');
    expect(idle.idle, isTrue);
    expect(idle.busy, isFalse);
    expect(idle.sizeLabel, '0 MB');

    final downloading = SandboxStatus.fromMap(statusMap(phase: 'downloading', progress: 30));
    expect(downloading.busy, isTrue);
    expect(downloading.idle, isFalse);
    expect(downloading.progress, 30);

    final installing = SandboxStatus.fromMap(statusMap(phase: 'installing'));
    expect(installing.busy, isTrue);

    final failed = SandboxStatus.fromMap(statusMap(phase: 'failed', error: 'boom'));
    expect(failed.failed, isTrue);
    expect(failed.error, 'boom');

    final ready = SandboxStatus.fromMap(statusMap(
      ready: true,
      phase: 'ready',
      sizeBytes: realRootfsBytes,
    ));
    expect(ready.ready, isTrue);
    expect(ready.sizeLabel, '269.9 MB');

    // 缺字段不会变成 ready；unavailable 不显示按钮。
    expect(SandboxStatus.fromMap(<String, dynamic>{}).ready, isFalse);
    expect(SandboxStatus.unavailable.available, isFalse);
    expect(SandboxStatus.unavailable.phase, 'unavailable');
  });

  test('SandboxClient：通道缺失回 unavailable，remove 的 PlatformException 原样抛', () async {
    // 没有 mock handler 的默认 messenger 在 flutter_test 里是永久 pending，所以这里
    // 显式用 MissingPluginException 模拟「通道不存在」。
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'sandboxRemove') {
        throw PlatformException(code: 'sandbox-remove', message: '删除失败：被占用');
      }
      throw MissingPluginException();
    });
    const client = SandboxClient();
    final read = await client.status();
    expect(read.available, isFalse);
    final cancelled = await client.cancel();
    expect(cancelled.available, isFalse);
    await expectLater(
      client.remove(),
      throwsA(isA<PlatformException>().having((e) => e.message, 'message', '删除失败：被占用')),
    );
  });
}
