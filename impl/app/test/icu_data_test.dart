/// 设置页「完整国际化数据」那一行：状态文案、按钮、失败原因。
///
/// 这一组断言的是**用户能看到的真相**，不是控件树：
///
///   * 未装 → 「未安装（约 31 MB）」+「下载安装」；
///   * 装好且校验通过 → 「已安装（31.6 MB）」+「删除」；
///   * 装了但校验不过 → 「数据无效」+ 原生侧给的原因 +「重新下载」
///     （运行时**不会**用它，界面不能显示成「已安装」）；
///   * 下载中 → 阶段 + 百分比 + 「取消」，且百分比来自轮询而不是本地猜；
///   * 失败 → 「安装失败：<原因>」；
///   * 没有通道（桌面 / 测试）→「未接入」，不是假的「未安装」。
///
/// 数字用的是真机上的真值：解出来的 `icudt78l.dat` 是 33 107 232 B = 31.6 MiB。
library icu_data_test;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/icu_data_client.dart';
import 'package:dsh_native/plugin_manager.dart';
import 'package:dsh_native/settings_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger = TestDefaultBinaryMessengerBinding.instance!.defaultBinaryMessenger;
  const channel = MethodChannel('ai.dsh/host');

  /// 真机实测：`icu4c-78.3-data-bin-l.zip` 里的 `icudt78l.dat` 长度。
  const int realDatBytes = 33107232;

  PluginRegistry registry() => PluginRegistry.fromJsonString('[]');

  Map<String, dynamic> statusMap({
    bool installed = false,
    bool valid = false,
    int sizeBytes = 0,
    String phase = 'idle',
    int progress = 0,
    String error = '',
    String reason = '',
    String version = '',
  }) =>
      <String, dynamic>{
        'installed': installed,
        'valid': valid,
        'sizeBytes': sizeBytes,
        'path': installed ? '/data/user/0/com.dshandroid.ai/files/icu/icudt78l.dat' : '',
        'dir': '/data/user/0/com.dshandroid.ai/files/icu',
        'phase': phase,
        'progress': progress,
        'receivedBytes': 0,
        'totalBytes': 12836659,
        'error': error,
        'reason': reason,
        'version': version,
        'expectedVersion': '78.3',
      };

  late List<MethodCall> calls;
  late Map<String, dynamic> current;

  void mockHost() {
    calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'icuStatus':
          return current;
        case 'icuInstall':
          return current;
        case 'icuRemove':
          current = statusMap();
          return current;
        case 'icuCancel':
          current = statusMap();
          return <String, dynamic>{'cancelled': true, 'status': current};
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

  /// 把 ICU 那一行滚进视口（内容区是懒构建的列表，先回顶再往下找）。
  Future<void> revealIcuRow(WidgetTester tester) async {
    final row = find.byKey(const Key('settings-row-icu-data'));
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
  }

  String statusText(WidgetTester tester) =>
      tester.widget<Text>(find.byKey(const Key('settings-icu-status'))).data ?? '';

  testWidgets('未安装：显示「约 31 MB」与下载按钮，点了就发 icuInstall', (tester) async {
    current = statusMap();
    mockHost();
    await pumpSettings(tester);
    await revealIcuRow(tester);

    expect(statusText(tester), '未安装 · 约 31 MB');
    expect(find.byKey(const Key('settings-icu-install')), findsOneWidget);
    expect(find.text('下载安装'), findsOneWidget);
    // 说明文案必须写实：装完能得到什么 + 什么时候生效。
    expect(find.textContaining('日期、数字、排序'), findsOneWidget);
    expect(find.textContaining('重启运行时'), findsOneWidget);

    // 下载中：安装回包立刻变成 busy，随后的百分比来自 icuStatus 轮询。
    current = statusMap(phase: 'downloading', progress: 42);
    await tester.tap(find.byKey(const Key('settings-icu-install')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));

    expect(calls.map((c) => c.method), contains('icuInstall'));
    expect(statusText(tester), '正在下载 42%');
    expect(find.byKey(const Key('settings-icu-cancel')), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);

    // 收尾：状态走到「已装好」之后轮询自己停 —— 这里必须让它停，否则测试结束
    // 时会留下 pending Timer（flutter_test 会直接判失败）。
    current = statusMap(installed: true, valid: true, sizeBytes: realDatBytes);
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump();
    expect(statusText(tester), '已安装 · 31.6 MB');
  });

  testWidgets('已安装且校验通过：显示真实体积与删除按钮', (tester) async {
    current = statusMap(
      installed: true,
      valid: true,
      sizeBytes: realDatBytes,
      version: '78.3',
    );
    mockHost();
    await pumpSettings(tester);
    await revealIcuRow(tester);

    // 33 107 232 B = 31.6 MiB —— 显示的是真实字节数，不是一个写死的常量。
    expect(statusText(tester), '已安装 · 31.6 MB');
    expect(find.byKey(const Key('settings-icu-remove')), findsOneWidget);

    await tester.tap(find.byKey(const Key('settings-icu-remove')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(calls.map((c) => c.method), contains('icuRemove'));
    expect(statusText(tester), '未安装 · 约 31 MB');
  });

  testWidgets('装了但校验不过：显示「数据无效」+ 原因 + 重新下载', (tester) async {
    current = statusMap(
      installed: true,
      valid: false,
      sizeBytes: realDatBytes,
      reason: '数据包里没有「icudt78l/」条目，不是为 ICU 78 构建的数据',
    );
    mockHost();
    await pumpSettings(tester);
    await revealIcuRow(tester);

    expect(statusText(tester), '数据无效 · 31.6 MB');
    expect(find.textContaining('无法使用'), findsOneWidget);
    expect(find.textContaining('icudt78l/'), findsOneWidget);
    expect(find.text('重新下载'), findsOneWidget);
  });

  testWidgets('安装失败：原因直接显示在副标题里', (tester) async {
    current = statusMap(phase: 'failed', error: '服务器返回 HTTP 403');
    mockHost();
    await pumpSettings(tester);
    await revealIcuRow(tester);

    expect(find.textContaining('安装失败：服务器返回 HTTP 403'), findsOneWidget);
    expect(statusText(tester), '未安装 · 约 31 MB');
    expect(find.text('下载安装'), findsOneWidget);
  });

  testWidgets('没有宿主通道（桌面 / 测试）：显示「当前平台不适用」而不是「未安装」', (tester) async {
    // 不设 mock handler：桌面 / 测试里没有 `ai.dsh/host`。
    await pumpSettings(tester);
    await revealIcuRow(tester);

    expect(find.byKey(const Key('settings-disabled-icu-data')), findsOneWidget);
    expect(find.text('当前平台不适用'), findsOneWidget);
    expect(find.byKey(const Key('settings-icu-status')), findsNothing);
    expect(find.byKey(const Key('settings-icu-install')), findsNothing);
  });

  // ── 纯数据层 ──────────────────────────────────────────────────────────

  test('体积按 1 MiB = 1048576 格式化（与设置页其它体积同口径）', () {
    expect(formatIcuBytes(0), '0 MB');
    expect(formatIcuBytes(512 * 1024), '512 KB');
    expect(formatIcuBytes(realDatBytes), '31.6 MB');
    expect(formatIcuBytes(12836659), '12.2 MB');
  });

  test('阶段文案：下载报百分比，解包/校验报阶段名', () {
    IcuStatus of(String phase, int progress) => IcuStatus.fromMap(
          statusMap(phase: phase, progress: progress),
        );

    expect(of('downloading', 0).phaseLabel, '正在连接');
    expect(of('downloading', 7).phaseLabel, '正在下载 7%');
    expect(of('extracting', 100).phaseLabel, '正在解包');
    expect(of('verifying', 100).phaseLabel, '正在校验');
    expect(of('idle', 0).phaseLabel, isNull);
    expect(of('failed', 0).phaseLabel, isNull);
    expect(of('downloading', 5).busy, isTrue);
    expect(of('idle', 100).busy, isFalse);
  });

  test('缺字段的回包不会让状态变成「已安装」', () {
    final status = IcuStatus.fromMap(<String, dynamic>{});
    expect(status.installed, isFalse);
    expect(status.valid, isFalse);
    expect(status.phase, 'idle');
    expect(status.available, isTrue);
    expect(IcuStatus.unavailable.available, isFalse);
  });
}
