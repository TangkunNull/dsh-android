// SPDX-License-Identifier: AGPL-3.0-only
/// 虚拟屏页面：引导、配对校验、打开/关闭、错误显示、点按坐标换算。
///
/// 这一组全部用假通道（`ai.dsh/host`），因为原生侧的虚拟屏没有设备就跑不起来，
/// 而**能在这里断言的都是真值**：
///
///   * 没有通道时不会去调 `virtualOpen`（否则就是假动作）；
///   * 端口/配对码不合法时**不发起**配对请求（用户不用等 20 秒才知道填错了）；
///   * 打开小窗传的是包名而不是显示名（原生侧按同一套规则解析，但显示名会被
///     当成包名去找，找不到就失败）；
///   * 点按换算：View 局部坐标 → 虚拟屏像素，这条算错的表现是「点了没反应」。
library virtual_screen_screen_test;

import 'package:dsh_native/virtual_screen_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger = TestDefaultBinaryMessengerBinding.instance!.defaultBinaryMessenger;
  const channel = MethodChannel('ai.dsh/host');
  late List<MethodCall> calls;

  /// 假通道。[available] 决定有没有 shell 通道；[openFailure] 用来模拟打开失败。
  void mockChannel({
    bool Function()? available,
    PlatformException? Function(String method)? failure,
  }) {
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      final f = failure?.call(call.method);
      if (f != null) throw f;
      switch (call.method) {
        case 'shellStatus':
        case 'shizukuRequest':
        case 'adbPair':
        case 'adbReset':
          final ok = available?.call() ?? false;
          return <String, dynamic>{
            'kind': ok ? 'shizuku' : 'none',
            'available': ok,
            'hint': ok ? '' : '装 Shizuku 并授权，或用无线调试配对',
            'shizuku': <String, dynamic>{
              'running': ok,
              'granted': ok,
              'rationale': false,
            },
            'adb': <String, dynamic>{
              'paired': false,
              'connected': ok,
              'connectPort': 0,
            },
          };
        case 'phoneApps':
          return <String, dynamic>{
            'apps': <Map<String, dynamic>>[
              <String, dynamic>{'name': '记事本', 'package': 'com.example.notes'},
              <String, dynamic>{'name': '计算器', 'package': 'com.example.calc'},
            ],
            'count': 2,
          };
        case 'virtualStatus':
          return <String, dynamic>{'open': false};
        case 'virtualOpen':
          return <String, dynamic>{
            'open': true,
            'package': (call.arguments as Map)['app'],
            'displayId': 7,
            'width': 1080,
            'height': 1920,
            'dpi': 420,
            'displayPath': 'public',
            'hasFrame': true,
          };
        case 'virtualScreenshot':
          return <String, dynamic>{
            'path': '图片/DSH Android/shot.png',
            'bytes': 2048,
            'width': 1080,
            'height': 1920,
          };
        default:
          return true;
      }
    });
  }

  setUp(() => calls = <MethodCall>[]);

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  int countOf(String method) => calls.where((c) => c.method == method).length;

  MethodCall lastCall(String method) => calls.lastWhere((c) => c.method == method);

  Future<void> pumpPage(WidgetTester tester, {Size size = const Size(400, 1400)}) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: VirtualScreenPanel(
          // 假预览：真 AndroidView 需要引擎，测试环境里没有。
          previewBuilder: (context, info) => Container(
            key: const Key('fake-preview'),
            color: Colors.black,
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('没有 shell 通道：显示两条引导，且不会去开小窗', (tester) async {
    mockChannel(available: () => false);
    await pumpPage(tester);

    expect(find.byKey(const Key('virtual-guide')), findsOneWidget);
    expect(find.byKey(const Key('virtual-shizuku-auth')), findsOneWidget);
    expect(find.byKey(const Key('virtual-adb-code')), findsOneWidget);
    expect(find.byKey(const Key('virtual-adb-pair-port')), findsOneWidget);
    expect(find.byKey(const Key('virtual-adb-connect-port')), findsOneWidget);
    // 没有通道时不该出现「打开小窗」——那会是一个点了必然失败的按钮。
    expect(find.byKey(const Key('virtual-open')), findsNothing);
    expect(countOf('virtualOpen'), 0);
  });

  testWidgets('配对表单：配对码不合法时不发请求，合法时把两个端口都带上', (tester) async {
    mockChannel(available: () => false);
    await pumpPage(tester);

    await tester.enterText(find.byKey(const Key('virtual-adb-code')), '12ab');
    await tester.enterText(find.byKey(const Key('virtual-adb-pair-port')), '37123');
    await tester.enterText(find.byKey(const Key('virtual-adb-connect-port')), '41234');
    await tester.tap(find.byKey(const Key('virtual-adb-submit')));
    await tester.pumpAndSettle();

    expect(countOf('adbPair'), 0, reason: '配对码不合法就不该发起配对');
    expect(find.byKey(const Key('virtual-error')), findsOneWidget);
    expect(find.textContaining('配对码应为 6 位数字'), findsOneWidget);

    // 端口填错（连接端口填成 0）同样不该发请求。
    await tester.enterText(find.byKey(const Key('virtual-adb-code')), '123456');
    await tester.enterText(find.byKey(const Key('virtual-adb-connect-port')), '0');
    await tester.tap(find.byKey(const Key('virtual-adb-submit')));
    await tester.pumpAndSettle();
    expect(countOf('adbPair'), 0);
    expect(find.textContaining('连接端口不合法'), findsOneWidget);

    // 两者合法：一次调用，参数是「配对码 + 配对端口 + 连接端口」。
    await tester.enterText(find.byKey(const Key('virtual-adb-connect-port')), '41234');
    await tester.tap(find.byKey(const Key('virtual-adb-submit')));
    await tester.pumpAndSettle();

    expect(countOf('adbPair'), 1);
    final args = lastCall('adbPair').arguments as Map;
    expect(args['code'], '123456');
    expect(args['pairPort'], 37123);
    expect(args['connectPort'], 41234);
  });

  testWidgets('有通道：选中应用后打开小窗，传的是包名', (tester) async {
    mockChannel(available: () => true);
    await pumpPage(tester);

    expect(find.byKey(const Key('virtual-open')), findsOneWidget);
    expect(find.byKey(const Key('virtual-guide')), findsNothing);

    await tester.tap(find.byKey(const Key('virtual-pick-app')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('virtual-app-list')), findsOneWidget);

    await tester.tap(find.text('计算器').last);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('virtual-open')));
    await tester.pumpAndSettle();

    expect(countOf('virtualOpen'), 1);
    final args = lastCall('virtualOpen').arguments as Map;
    expect(args['app'], 'com.example.calc', reason: '必须传包名：显示名在原生侧会被当成包名解析');
    // 预览切到有画面态，并且提示里带上 display id。
    expect(find.byKey(const Key('virtual-preview')), findsOneWidget);
    expect(find.textContaining('display 7'), findsOneWidget);
  });

  testWidgets('关掉小窗：调一次 virtualClose，预览回到空态', (tester) async {
    mockChannel(available: () => true);
    await pumpPage(tester);

    await tester.tap(find.byKey(const Key('virtual-open')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('virtual-preview')), findsOneWidget);

    await tester.tap(find.byKey(const Key('virtual-close')));
    await tester.pumpAndSettle();

    expect(countOf('virtualClose'), 1);
    expect(find.byKey(const Key('virtual-preview-empty')), findsOneWidget);
    expect(find.text('小窗已关闭'), findsOneWidget);
  });

  testWidgets('打开失败：把原生给的原因显示在页面上，不留假成功', (tester) async {
    mockChannel(
      available: () => true,
      failure: (method) => method == 'virtualOpen'
          ? PlatformException(
              code: 'phone-shell-unavailable',
              message: '没有可用的 shell 通道：请到「设置 → 手机助手 → 虚拟屏」配置',
            )
          : null,
    );
    await pumpPage(tester);

    await tester.tap(find.byKey(const Key('virtual-open')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('virtual-error')), findsOneWidget);
    expect(find.textContaining('没有可用的 shell 通道'), findsOneWidget);
    // 失败时不能有预览 —— 否则用户会以为已经开好了。
    expect(find.byKey(const Key('virtual-preview')), findsNothing);
  });

  testWidgets('点按换算：预览中心点对应虚拟屏中心像素', (tester) async {
    mockChannel(available: () => true);
    await pumpPage(tester);

    await tester.tap(find.byKey(const Key('virtual-open')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('fake-preview')));
    await tester.pumpAndSettle();

    expect(countOf('virtualTap'), 1);
    final args = lastCall('virtualTap').arguments as Map;
    // 预览按 1080:1920 等比铺在 368 宽的容器里，中心点就是虚拟屏中心。
    expect((args['x'] as double), closeTo(540, 1));
    expect((args['y'] as double), closeTo(960, 1));
  });

  testWidgets('截图：保存成功后把路径显示出来', (tester) async {
    mockChannel(available: () => true);
    await pumpPage(tester);

    await tester.tap(find.byKey(const Key('virtual-open')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('virtual-screenshot')));
    await tester.pumpAndSettle();

    expect(countOf('virtualScreenshot'), 1);
    expect(find.textContaining('图片/DSH Android/shot.png'), findsOneWidget);
  });
}
