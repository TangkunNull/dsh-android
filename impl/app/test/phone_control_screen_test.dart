/// 手机助手页面：自动跳无障碍 + 失败回退的显示 + 截图三模式 + 受保护名单。
///
/// 这一组测「跳不跳、跳几次、失败说什么」和本轮接上的三块真功能：
///
///   * 截图方式三项都已生效，没有「下一轮接入」角标；选 projection-session
///     时出现「录屏授权」行，状态与动作跟着原生返回的真值走；
///   * 确认方式的说明写的是**真的**会拦的三档语义（实现见 src/phone/approval.mjs）；
///   * 受保护应用：列出、移除、从已安装应用勾选添加，写回都是整体覆盖。
///
/// 用假通道记录方法名顺序：`phoneSettings` 必须**排在** `openAccessibilitySettings`
/// 之前（先落盘再跳转），顺序反了会导致用户开完无障碍回来、总开关还是关的。
library phone_control_screen_test;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/phone_control_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger = TestDefaultBinaryMessengerBinding.instance!.defaultBinaryMessenger;
  const channel = MethodChannel('ai.dsh/host');
  late List<String> calls;
  late List<String> protectedWrites;

  /// 假通道。`settings` 是「原生侧的真值」，可以在测试中途改 —— 页面每次写完
  /// 都要采用返回的新快照，所以 mock 直接改这份 map 再回。
  final Map<String, dynamic> settings = <String, dynamic>{
    'enabled': false,
    'a11y': false,
    'confirm': 'each',
    'screenshotMode': 'a11y',
    'screenCaptureSession': false,
    'notification': true,
    'protectedApps': <Map<String, dynamic>>[
      {'package': 'com.android.settings', 'name': '设置', 'installed': true},
      {'package': 'com.eg.android.AlipayGphone', 'name': '支付宝', 'installed': true},
      {'package': 'com.not.installed.bank', 'name': 'com.not.installed.bank', 'installed': false},
    ],
  };

  /// 已安装应用列表（「添加」选择器的数据源）。
  final List<Map<String, String>> installedApps = <Map<String, String>>[
    {'package': 'com.example.notes', 'name': '笔记'},
    {'package': 'com.example.maps', 'name': '地图'},
  ];

  void mockChannel({Object? Function(String method)? failure}) {
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      final f = failure?.call(call.method);
      if (f is PlatformException) throw f;
      switch (call.method) {
        case 'phoneStatus':
        case 'phoneSettings':
          if (call.method == 'phoneSettings') {
            final args = (call.arguments as Map?) ?? const <String, dynamic>{};
            if (args['enabled'] is bool) settings['enabled'] = args['enabled'];
            if (args['confirm'] is String) settings['confirm'] = args['confirm'];
            if (args['screenshotMode'] is String) settings['screenshotMode'] = args['screenshotMode'];
            if (args['protectedApps'] is List) settings['protectedApps'] = [
              for (final p in (args['protectedApps'] as List)) p as String,
            ].map((p) => <String, dynamic>{'package': p, 'name': p, 'installed': true}).toList();
          }
          return <String, dynamic>{
            'supported': true,
            ...settings,
            'protectedCount': (settings['protectedApps'] as List).length,
          };
        case 'screenCaptureStatus':
          return <String, dynamic>{
            'supported': true,
            'active': settings['screenCaptureSession'] == true,
          };
        case 'screenCaptureStart':
          settings['screenCaptureSession'] = true;
          return <String, dynamic>{'supported': true, 'active': true};
        case 'screenCaptureStop':
          settings['screenCaptureSession'] = false;
          return <String, dynamic>{'supported': true, 'active': false};
        case 'phoneProtectedSet':
          final args = (call.arguments as Map?) ?? const <String, dynamic>{};
          final packages = [
            for (final p in (args['packages'] as List? ?? const <dynamic>[])) p as String,
          ];
          protectedWrites.add(List<String>.of(packages).join('|'));
          settings['protectedApps'] = [
            for (final p in packages)
              <String, dynamic>{'package': p, 'name': p, 'installed': true},
          ];
          return <String, dynamic>{
            'supported': true,
            ...settings,
            'protectedCount': (settings['protectedApps'] as List).length,
          };
        case 'phoneApps':
          return <String, dynamic>{'apps': installedApps, 'count': installedApps.length};
        default:
          return true;
      }
    });
  }

  setUp(() {
    calls = <String>[];
    protectedWrites = <String>[];
    settings['enabled'] = false;
    settings['a11y'] = false;
    settings['confirm'] = 'each';
    settings['screenshotMode'] = 'a11y';
    settings['screenCaptureSession'] = false;
    settings['protectedApps'] = <Map<String, dynamic>>[
      {'package': 'com.android.settings', 'name': '设置', 'installed': true},
      {'package': 'com.eg.android.AlipayGphone', 'name': '支付宝', 'installed': true},
      {'package': 'com.not.installed.bank', 'name': 'com.not.installed.bank', 'installed': false},
    ];
  });

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<void> pumpPanel(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: SingleChildScrollView(child: PhoneControlPanel())),
    ));
    await tester.pumpAndSettle();
  }

  /// 「录屏授权」行内的状态文本。「已授权/未授权」在通知行里也会出现，
  /// 全局 find 会撞车，所以断言都收在这一行里。
  Finder captureState(String text) => find.descendant(
        of: find.byKey(const Key('phone-capture-row')),
        matching: find.text(text),
      );

  int countOf(String method) => calls.where((c) => c == method).length;

  testWidgets('打开总开关且无障碍未开启：先写设置，再自动跳系统无障碍页', (tester) async {
    mockChannel();
    settings['enabled'] = false;
    settings['a11y'] = false;
    await pumpPanel(tester);
    calls.clear();

    await tester.tap(find.byKey(const Key('phone-enabled-switch')));
    await tester.pumpAndSettle();

    expect(countOf('phoneSettings'), 1);
    expect(countOf('openAccessibilitySettings'), 1, reason: '开启后要自动跳一次');
    expect(
      calls.indexOf('phoneSettings'),
      lessThan(calls.indexOf('openAccessibilitySettings')),
      reason: '先落盘再跳转，否则用户开完无障碍回来开关还是关的',
    );
  });

  testWidgets('无障碍已经开着：打开总开关不跳系统页', (tester) async {
    mockChannel();
    settings['a11y'] = true;
    await pumpPanel(tester);
    calls.clear();

    await tester.tap(find.byKey(const Key('phone-enabled-switch')));
    await tester.pumpAndSettle();

    expect(countOf('phoneSettings'), 1);
    expect(countOf('openAccessibilitySettings'), 0, reason: '已经开好了，不该再跳');
  });

  testWidgets('进入页面时总开关已开但无障碍没开：自动跳一次，返回后不再跳', (tester) async {
    mockChannel();
    settings['enabled'] = true;
    settings['a11y'] = false;
    await pumpPanel(tester);
    expect(countOf('openAccessibilitySettings'), 1, reason: '进页面就该跳一次');

    // 用户从系统页返回（还没开开关）：`resumed` 会重查状态，但不能二次跳转，
    // 否则他按返回键会被一直送回去。
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(countOf('openAccessibilitySettings'), 1, reason: '每个页面生命周期只跳一次');
  });

  testWidgets('跳转失败：把原生给的原因显示在页面上，不静默', (tester) async {
    mockChannel(
      failure: (method) => method == 'openAccessibilitySettings'
          ? PlatformException(
              code: 'phone-settings',
              message: '这台设备既没有系统无障碍设置页，也打不开应用详情页',
            )
          : null,
    );
    settings['enabled'] = true;
    settings['a11y'] = false;
    await pumpPanel(tester);

    expect(find.byKey(const Key('phone-error')), findsOneWidget);
    expect(find.textContaining('打不开应用详情页'), findsOneWidget);
  });

  group('截图方式三档（全部生效，没有「下一轮接入」）', () {
    testWidgets('三个选项的文案如实描述行为，不再标「下一轮接入」', (tester) async {
      mockChannel();
      settings['enabled'] = true;
      settings['a11y'] = true;
      await pumpPanel(tester);

      expect(find.byKey(const Key('phone-shot-a11y')), findsOneWidget);
      expect(find.byKey(const Key('phone-shot-projection-each')), findsOneWidget);
      expect(find.byKey(const Key('phone-shot-projection-session')), findsOneWidget);
      // 三个选项的描述要写实：每次=每次弹系统框；会话=授权一次保持到停止。
      expect(find.textContaining('每次截图都弹一次系统录屏授权框'), findsOneWidget);
      expect(find.textContaining('授权一次'), findsOneWidget);
      expect(find.textContaining('停止授权'), findsOneWidget,
          reason: '会话模式的描述里要说明「保持到停止授权」');
      expect(find.text('下一轮接入'), findsNothing, reason: '三项都已接入，角标必须删掉');
    });

    testWidgets('选 projection-each：写入设置，不出现「录屏授权」行', (tester) async {
      mockChannel();
      settings['enabled'] = true;
      settings['a11y'] = true;
      await pumpPanel(tester);
      calls.clear();

      await tester.tap(find.byKey(const Key('phone-shot-projection-each')));
      await tester.pumpAndSettle();

      expect(countOf('phoneSettings'), 1);
      expect(find.byKey(const Key('phone-capture-row')), findsNothing,
          reason: '每次授权模式自己弹框，不需要常驻授权按钮');
    });

    testWidgets('选 projection-session：出现「录屏授权」行，未授权 → 点「立即授权」变已授权', (tester) async {
      mockChannel();
      settings['enabled'] = true;
      settings['a11y'] = true;
      await pumpPanel(tester);

      await tester.tap(find.byKey(const Key('phone-shot-projection-session')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('phone-capture-row')), findsOneWidget);
      expect(captureState('未授权'), findsOneWidget);
      expect(captureState('已授权'), findsNothing);

      await tester.tap(find.byKey(const Key('phone-capture-start')));
      await tester.pumpAndSettle();

      expect(countOf('screenCaptureStart'), 1);
      expect(captureState('已授权'), findsOneWidget);
      // 授权后按钮变成「停止授权」，key 也换。
      expect(find.byKey(const Key('phone-capture-stop')), findsOneWidget);
    });

    testWidgets('已授权状态点「停止授权」：写回后回到未授权', (tester) async {
      mockChannel();
      settings['enabled'] = true;
      settings['a11y'] = true;
      settings['screenshotMode'] = 'projection-session';
      settings['screenCaptureSession'] = true;
      await pumpPanel(tester);

      expect(captureState('已授权'), findsOneWidget);
      await tester.tap(find.byKey(const Key('phone-capture-stop')));
      await tester.pumpAndSettle();

      expect(countOf('screenCaptureStop'), 1);
      expect(captureState('未授权'), findsOneWidget);
    });

    testWidgets('授权失败（projection-denied）：把原因显示出来，状态保持未授权', (tester) async {
      mockChannel(
        failure: (method) => method == 'screenCaptureStart'
            ? PlatformException(code: 'projection-denied', message: '用户拒绝了录屏授权')
            : null,
      );
      settings['enabled'] = true;
      settings['a11y'] = true;
      settings['screenshotMode'] = 'projection-session';
      await pumpPanel(tester);

      await tester.tap(find.byKey(const Key('phone-capture-start')));
      await tester.pumpAndSettle();

      expect(find.textContaining('用户拒绝了录屏授权'), findsOneWidget);
      expect(captureState('未授权'), findsOneWidget, reason: '失败后不能假装已授权');
    });
  });

  group('确认方式（三档真的会拦，说明不再写「只记录」）', () {
    testWidgets('分区说明写实际行为，三个选项可写回', (tester) async {
      mockChannel();
      settings['enabled'] = true;
      settings['a11y'] = true;
      await pumpPanel(tester);

      expect(find.textContaining('每次动手前要不要先问你'), findsOneWidget);
      expect(find.textContaining('只记录'), findsNothing,
          reason: '审批已经接上，旧的「只记录」说明必须删掉');
      expect(find.byKey(const Key('phone-confirm-each')), findsOneWidget);
      expect(find.byKey(const Key('phone-confirm-session')), findsOneWidget);
      expect(find.byKey(const Key('phone-confirm-always')), findsOneWidget);
    });
  });

  group('受保护应用名单', () {
    testWidgets('列出名单（包名 + 应用名），未安装的包如实标注', (tester) async {
      mockChannel();
      settings['enabled'] = true;
      settings['a11y'] = true;
      await pumpPanel(tester);

      expect(find.text('受保护应用'), findsOneWidget);
      expect(find.textContaining('不会被启动、读取或操作'), findsOneWidget);
      expect(find.text('设置'), findsOneWidget);
      expect(find.text('com.android.settings'), findsOneWidget);
      expect(find.textContaining('（未安装）'), findsOneWidget);
      expect(find.byKey(const Key('phone-protected-remove-com.android.settings')), findsOneWidget);
    });

    testWidgets('移除一条：整体写入剩下的名单', (tester) async {
      mockChannel();
      settings['enabled'] = true;
      settings['a11y'] = true;
      await pumpPanel(tester);

      await tester.tap(find.byKey(const Key('phone-protected-remove-com.eg.android.AlipayGphone')));
      await tester.pumpAndSettle();

      expect(countOf('phoneProtectedSet'), 1);
      expect(protectedWrites.single,
          'com.android.settings|com.not.installed.bank',
          reason: '写入是整体覆盖：发回去的是去掉这一条之后的完整名单');
      expect(find.text('支付宝'), findsNothing);
    });

    testWidgets('添加：从已安装应用勾选，并回写完整名单', (tester) async {
      mockChannel();
      settings['enabled'] = true;
      settings['a11y'] = true;
      await pumpPanel(tester);

      await tester.tap(find.byKey(const Key('phone-protected-add')));
      await tester.pumpAndSettle();

      // 选择器列出已安装且不在名单里的应用。
      expect(find.byKey(const Key('protected-pick-com.example.notes')), findsOneWidget);
      expect(find.byKey(const Key('protected-pick-com.android.settings')), findsNothing,
          reason: '已在名单里的应用不出现（原生 phoneApps 已滤掉受保护包）');

      await tester.tap(find.byKey(const Key('protected-pick-com.example.notes')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('protected-pick-confirm')));
      await tester.pumpAndSettle();

      expect(countOf('phoneProtectedSet'), 1);
      expect(
        protectedWrites.single.split('|').toSet(),
        containsAll(<String>['com.android.settings', 'com.example.notes']),
        reason: '并入现有名单后整体写回，不是只发勾选的那一个',
      );
    });
  });
}
