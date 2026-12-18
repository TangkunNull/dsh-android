/// 手机助手页「高级」分区：#13 中文输入（内置 DSH 输入法状态）与 #14 操作悬浮条。
///
/// 这一组测的是**状态怎么读、点了以后调什么、读不到时说什么**：
///
///   * 「高级」默认折叠（主页面不能被两个一次性设置挤满），展开后两项都出现；
///   * 中文输入三态分开说 —— 已就绪 / 需要开启 DSH 输入法 / 当前安装包不含输入法。
///     三态对应三种完全不同的用户动作，合成一个布尔值就说不清该引导他做什么；
///   * 悬浮条开关默认开，关掉时真的往原生写 `overlay:false`，并采用返回的新快照
///     （不做乐观更新：页面显示开着、原生还是关着是最坏的一种不一致）；
///   * 悬浮窗权限是**系统状态**，与开关分开显示：开关开着但没授权时，悬浮条画不出来。
library phone_advanced_test;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/phone_control_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger = TestDefaultBinaryMessengerBinding.instance!.defaultBinaryMessenger;
  const channel = MethodChannel('ai.dsh/host');
  late List<String> calls;
  late List<Map<String, dynamic>> settingsWrites;

  /// 假通道的「原生侧真值」。页面每次写完都采用返回的快照，所以这里直接改它。
  final Map<String, dynamic> settings = <String, dynamic>{
    'enabled': true,
    'a11y': true,
    'notification': true,
    'confirm': 'each',
    'screenshotMode': 'a11y',
    'screenCaptureSession': false,
    'overlay': true,
    'overlayPermission': false,
    'imeInstalled': true,
    'imeEnabled': false,
    'protectedApps': <Map<String, dynamic>>[
      {'package': 'com.android.settings', 'name': '设置', 'installed': true},
    ],
  };

  void mockChannel({PlatformException? Function(String method)? failure}) {
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      final fail = failure?.call(call.method);
      if (fail != null) throw fail;
      switch (call.method) {
        case 'phoneStatus':
        case 'phoneSettings':
          if (call.method == 'phoneSettings') {
            final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? <String, dynamic>{};
            settingsWrites.add(args);
            if (args['overlay'] is bool) settings['overlay'] = args['overlay'];
            if (args['enabled'] is bool) settings['enabled'] = args['enabled'];
            if (args['confirm'] is String) settings['confirm'] = args['confirm'];
            if (args['screenshotMode'] is String) settings['screenshotMode'] = args['screenshotMode'];
          }
          return <String, dynamic>{
            'supported': true,
            ...settings,
            'protectedCount': (settings['protectedApps'] as List).length,
          };
        case 'screenCaptureStatus':
          return <String, dynamic>{'supported': true, 'active': false};
        case 'openImeSettings':
        case 'openOverlaySettings':
        case 'openAccessibilitySettings':
        case 'openNotificationSettings':
          return true;
        default:
          return true;
      }
    });
  }

  setUp(() {
    calls = <String>[];
    settingsWrites = <Map<String, dynamic>>[];
    settings['enabled'] = true;
    settings['a11y'] = true;
    settings['overlay'] = true;
    settings['overlayPermission'] = false;
    settings['imeInstalled'] = true;
    settings['imeEnabled'] = false;
  });

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<void> pumpPanel(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: SingleChildScrollView(child: PhoneControlPanel())),
    ));
    await tester.pumpAndSettle();
  }

  /// 展开「高级」。整页在 SingleChildScrollView 里，先滚到可见再点。
  Future<void> expandAdvanced(WidgetTester tester) async {
    final toggle = find.byKey(const Key('phone-advanced-toggle'));
    await tester.ensureVisible(toggle);
    await tester.pumpAndSettle();
    await tester.tap(toggle);
    await tester.pumpAndSettle();
  }

  int countOf(String method) => calls.where((c) => c == method).length;

  testWidgets('高级默认折叠：展开后才出现中文输入与悬浮条两项', (tester) async {
    mockChannel();
    await pumpPanel(tester);

    expect(find.byKey(const Key('phone-ime-row')), findsNothing, reason: '默认折叠');
    expect(find.byKey(const Key('phone-overlay-switch')), findsNothing, reason: '默认折叠');
    expect(find.byKey(const Key('phone-advanced-toggle')), findsOneWidget);

    await expandAdvanced(tester);

    expect(find.byKey(const Key('phone-ime-row')), findsOneWidget);
    expect(find.byKey(const Key('phone-overlay-switch')), findsOneWidget);
    expect(find.byKey(const Key('phone-overlay-permission-row')), findsOneWidget);
  });

  testWidgets('中文输入已启用：显示「已就绪」，没有跳转入口', (tester) async {
    settings['imeEnabled'] = true;
    mockChannel();
    await pumpPanel(tester);
    await expandAdvanced(tester);

    final row = find.byKey(const Key('phone-ime-row'));
    expect(find.descendant(of: row, matching: find.text('中文输入')), findsOneWidget);
    expect(find.descendant(of: row, matching: find.text('已就绪')), findsOneWidget);
    expect(find.byKey(const Key('phone-ime-open')), findsNothing, reason: '已就绪就不需要再跳设置页');
  });

  testWidgets('中文输入未启用：显示「需要开启 DSH 输入法」，点它跳系统输入法设置', (tester) async {
    mockChannel();
    await pumpPanel(tester);
    await expandAdvanced(tester);

    final row = find.byKey(const Key('phone-ime-row'));
    expect(
      find.descendant(of: row, matching: find.text('需要开启 DSH 输入法')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const Key('phone-ime-open')));
    await tester.pumpAndSettle();
    expect(countOf('openImeSettings'), 1);
  });

  testWidgets('安装包不含输入法组件：文案改成「当前安装包不含输入法」且不给跳转', (tester) async {
    settings['imeInstalled'] = false;
    settings['imeEnabled'] = false;
    mockChannel();
    await pumpPanel(tester);
    await expandAdvanced(tester);

    final row = find.byKey(const Key('phone-ime-row'));
    expect(
      find.descendant(of: row, matching: find.text('当前安装包不含输入法')),
      findsOneWidget,
      reason: '没装的时候去输入法设置页没用 —— 那一页里根本没有这一项',
    );
    expect(find.byKey(const Key('phone-ime-open')), findsNothing);
  });

  testWidgets('悬浮条开关默认开：关掉时写 overlay:false 并采用返回的快照', (tester) async {
    mockChannel();
    await pumpPanel(tester);
    await expandAdvanced(tester);

    final toggle = find.byKey(const Key('phone-overlay-switch'));
    expect(tester.widget<Switch>(toggle).value, isTrue, reason: '默认开');

    await tester.tap(toggle);
    await tester.pumpAndSettle();

    expect(countOf('phoneSettings'), 1);
    expect(settingsWrites.single['overlay'], isFalse, reason: '必须真的落盘，且只改这一项');
    expect(settingsWrites.single.containsKey('enabled'), isFalse, reason: 'null = 不变，不能把其它项一起覆盖');
    expect(tester.widget<Switch>(toggle).value, isFalse, reason: '采用原生返回的新快照');
  });

  testWidgets('悬浮窗权限未授权 → 显示「未授权」+ 去授权；已授权 → 没有入口', (tester) async {
    mockChannel();
    await pumpPanel(tester);
    await expandAdvanced(tester);

    final row = find.byKey(const Key('phone-overlay-permission-row'));
    expect(find.descendant(of: row, matching: find.text('未授权')), findsOneWidget);

    await tester.tap(find.byKey(const Key('phone-overlay-permission-open')));
    await tester.pumpAndSettle();
    expect(countOf('openOverlaySettings'), 1);

    // 用户在系统页授权后回来：`resumed` 会重查状态，这一行要跟着变。
    settings['overlayPermission'] = true;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();

    expect(find.descendant(of: row, matching: find.text('已授权')), findsOneWidget);
    expect(find.byKey(const Key('phone-overlay-permission-open')), findsNothing);
  });

  testWidgets('跳系统输入法设置失败：把原生给的原因显示在页面上，不静默', (tester) async {
    mockChannel(
      failure: (method) => method == 'openImeSettings'
          ? PlatformException(
              code: 'phone-ime',
              message: '打不开系统输入法设置页，也打不开应用详情页',
            )
          : null,
    );
    await pumpPanel(tester);
    await expandAdvanced(tester);

    await tester.tap(find.byKey(const Key('phone-ime-open')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('phone-error')), findsOneWidget);
    expect(find.textContaining('打不开系统输入法设置页'), findsOneWidget);
  });
}
