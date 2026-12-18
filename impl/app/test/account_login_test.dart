// SPDX-License-Identifier: AGPL-3.0-only
/// DeepSeek 账号：浏览器授权（零 WebView）的设置页接线。
///
/// 这一组测的是**接线真的接上了**，不是状态机内部每个分支：
///
///   * 未登录态给出一个真能点的「登录 DeepSeek 账号」；
///   * 点下去发的是 `account/startSignIn`，且三个字段一个不少（typert 严格校验，
///     少一个平台就回 `arguments-invalid`，用户只会看到「登录失败」）；
///   * 轮询到已登录后，用户名与两个余额**来自 RPC 的返回值**，登录按钮消失；
///   * 取消与超时都给出可读原因，并且都调 `cancelSignIn` 收尾（不留下一个
///     占着 attempt 的后台循环）；
///   * 退出登录要二次确认，确认后发 `account/signOut`。
///
/// **发不出真实网络请求**，所以这里用假桥：断言的是「App 发了什么、收到什么
/// 之后画了什么」。真实授权（浏览器里输密码 → 平台回调 7020 → 凭证落盘）只能
/// 真机验，见 out/RELEASE.md 的「只能真机验」一节。
library account_login_test;

import 'package:dsh_native/account_client.dart';
import 'package:dsh_native/app_info.dart' as info;
import 'package:dsh_native/harness_client.dart';
import 'package:dsh_native/plugin_manager.dart';
import 'package:dsh_native/settings_prefs.dart';
import 'package:dsh_native/settings_screen.dart';
import 'package:dsh_native/unix_bridge.dart' show HarnessCommandError;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// 按方法名取回复的假账号桥。回复列表按调用次序消费，用完之后一直取最后一个
/// （「一直是未登录」这类循环场景不用写 180 份回复）。
class _AccountBridge implements HarnessBridge {
  final Map<String, List<Object>> _script = <String, List<Object>>{};
  final Map<String, int> _calls = <String, int>{};
  final List<Map<String, dynamic>> commands = <Map<String, dynamic>>[];

  void on(String method, List<Object> replies) => _script[method] = List<Object>.of(replies);

  int count(String method) => _calls[method] ?? 0;

  Map<String, dynamic>? lastCall(String method) {
    for (final c in commands.reversed) {
      if (c['method'] == method) return c;
    }
    return null;
  }

  @override
  Stream<Map<String, dynamic>> get events => const Stream<Map<String, dynamic>>.empty();

  @override
  void send(Map<String, dynamic> command) => commands.add(command);

  @override
  void dispose() {}

  @override
  Future<Map<String, dynamic>> request(
    Map<String, dynamic> command, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    commands.add(command);
    final method = '${command['method']}';
    final index = _calls[method] ?? 0;
    _calls[method] = index + 1;
    final replies = _script[method] ?? const <Object>[];
    if (replies.isEmpty) {
      throw HarnessCommandError('unknown', 'no canned reply for $method');
    }
    final reply = replies[index < replies.length ? index : replies.length - 1];
    if (reply is Exception) throw reply;
    return <String, dynamic>{'t': 'rpc', 'ns': command['ns'], 'method': method, 'v': reply};
  }
}

const Map<String, dynamic> _links = <String, dynamic>{
  'usageUrl': 'https://platform.deepseek.example/usage',
  'topUpUrl': 'https://platform.deepseek.example/top_up',
};

/// 未登录 + 一次登录尝试。
Map<String, dynamic> signedOutView({
  String phase = 'initializing',
  String? authorizeUrl,
  String? errorCode,
  int? expiresAt,
  String attemptId = 'attempt-1',
}) =>
    <String, dynamic>{
      'status': 'signed-out',
      'links': _links,
      'attempt': <String, dynamic>{
        'id': attemptId,
        'phase': phase,
        if (authorizeUrl != null) 'authorizeUrl': authorizeUrl,
        if (errorCode != null) 'errorCode': errorCode,
        if (expiresAt != null) 'expiresAt': expiresAt,
      },
    };

/// 已登录。平台实际回的是 `credential-stored`；测试里两种字面值都覆盖 ——
/// 归一逻辑（[AccountView.signedIn]）必须都认。
Map<String, dynamic> signedInView({String status = 'credential-stored'}) => <String, dynamic>{
      'status': status,
      'links': _links,
      'attempt': null,
    };

const Map<String, dynamic> _profileReply = <String, dynamic>{
  'status': 'ready',
  'value': <String, dynamic>{
    'id': 'u-1',
    'name': '张三',
    'contact': 'z***@example.com',
    'avatarUrl': null,
  },
};

const Map<String, dynamic> _balanceReply = <String, dynamic>{
  'status': 'ready',
  'value': <Map<String, String>>[
    <String, String>{'currency': 'CNY', 'balance': '12.34'},
  ],
  'bonusWallets': <Map<String, String>>[
    <String, String>{'currency': 'CNY', 'balance': '5.00'},
  ],
};

/// 测试节奏：50 ms 一次、5 次到顶（= 250 ms 超时）。生产值是 1 s / 3 min。
const AccountFlowTimings _fastTimings = AccountFlowTimings(
  pollInterval: Duration(milliseconds: 50),
  timeout: Duration(milliseconds: 250),
  urlHintAfter: Duration(milliseconds: 100),
);

/// 「一直停在某个中间态」的用例要更长的上限：否则还没断言到就超时收尾了。
const AccountFlowTimings _longTimings = AccountFlowTimings(
  pollInterval: Duration(milliseconds: 50),
  timeout: Duration(seconds: 2),
  urlHintAfter: Duration(milliseconds: 100),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  PluginRegistry registry() => PluginRegistry.fromJsonString('[]');

  final messenger = TestDefaultBinaryMessengerBinding.instance!.defaultBinaryMessenger;
  const hostChannel = MethodChannel('ai.dsh/host');
  late List<MethodCall> hostCalls;

  /// `ai.dsh/host`：只关心 `openUrl`（登录时要把授权 URL 交给系统浏览器）。
  void mockHost({bool openUrlOk = true, String? openUrlError}) {
    hostCalls = <MethodCall>[];
    messenger.setMockMethodCallHandler(hostChannel, (call) async {
      hostCalls.add(call);
      if (call.method == 'openUrl') {
        if (!openUrlOk) {
          throw PlatformException(code: 'open-url', message: openUrlError ?? '没有浏览器');
        }
        return true;
      }
      // llmConfig / setLlmConfig 等：给空配置，别让设置页初始化时分心。
      if (call.method == 'llmConfig') return <String, dynamic>{};
      return null;
    });
  }

  List<MethodCall> openUrlCalls() =>
      hostCalls.where((c) => c.method == 'openUrl').toList(growable: false);

  tearDown(() => messenger.setMockMethodCallHandler(hostChannel, null));

  Future<void> pumpAccount(
    WidgetTester tester,
    _AccountBridge bridge, {
    AccountFlowTimings timings = _fastTimings,
  }) async {
    await tester.binding.setSurfaceSize(const Size(800, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      home: SettingsScreen(
        registry: registry(),
        bridge: bridge,
        store: SettingsStore(persist: false),
        accountTimings: timings,
      ),
    ));
    await tester.pump();
    // 切到「账号与余额」。分区条与内容区都是懒列表，先滚进来再点。
    final tab = find.byKey(const Key('settings-tab-account'));
    final bar = find
        .descendant(of: find.byKey(const Key('settings-tabs')), matching: find.byType(Scrollable))
        .first;
    if (tab.evaluate().isEmpty) {
      await tester.scrollUntilVisible(tab, 120, scrollable: bar);
    }
    await tester.ensureVisible(tab);
    await tester.pumpAndSettle();
    await tester.tap(tab);
    await tester.pumpAndSettle();
  }

  /// 推进登录状态机：50 ms 一跳，最多 [steps] 跳。
  ///
  /// **不能用 pumpAndSettle**：它每步推 100 ms 直到「没有待调度的帧」，而登录
  /// 循环每次轮询都会 setState 一次 —— 等于把整条状态机一口气跑到超时，中间态
  /// （「已在浏览器中打开」）永远看不到。
  Future<void> advance(WidgetTester tester, {int steps = 12}) async {
    for (var i = 0; i < steps; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    await tester.pump();
  }

  String statusText(WidgetTester tester) =>
      tester.widget<Text>(find.byKey(const Key('account-status'))).data ?? '';

  /// 控件行里的文本：key 挂在 `_Value` 上，真正显示的是它里面的 Text。
  String valueText(WidgetTester tester, String key) => tester
          .widget<Text>(find.descendant(of: find.byKey(Key(key)), matching: find.byType(Text)))
          .data ??
      '';

  /// 内容区是懒列表：靠下的行（余额/退出登录）在 800 高的面板外，得滚进来。
  Future<void> revealAccountRow(WidgetTester tester, String id) async {
    final row = find.byKey(Key('settings-row-$id'));
    if (row.evaluate().isNotEmpty) return;
    final list = find
        .descendant(of: find.byKey(const Key('settings-list')), matching: find.byType(Scrollable))
        .first;
    await tester.scrollUntilVisible(row, 120, scrollable: list);
    await tester.pumpAndSettle();
  }

  // ── 未登录态 ─────────────────────────────────────────────────────────────

  testWidgets('未登录：头像占位 + 未登录 + 「登录 DeepSeek 账号」+ 「使用 API Key」', (tester) async {
    mockHost();
    final bridge = _AccountBridge()..on('getState', <Object>[signedOutView()]);
    await pumpAccount(tester, bridge);

    expect(find.byKey(const Key('account-avatar')), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const Key('account-name'))).data,
      '未登录',
      reason: '未登录态必须直说，不要显示一个假用户名',
    );
    expect(find.byKey(const Key('account-sign-in')), findsOneWidget);
    expect(find.text('登录 DeepSeek 账号'), findsOneWidget);
    expect(find.byKey(const Key('account-api-key')), findsOneWidget);
    expect(find.text('使用 API Key'), findsOneWidget);
    // 未登录时四个钱 / 账号入口是禁用行 + 原因，不是 ¥0.00。
    for (final id in <String>['balance-grant', 'balance-topup', 'topup', 'more-account', 'logout']) {
      await revealAccountRow(tester, id);
      expect(find.byKey(Key('settings-disabled-$id')), findsOneWidget, reason: id);
    }
    expect(find.text('登录后可见'), findsWidgets);
    // 副标题如实说密码去哪了。
    expect(find.textContaining('密码在浏览器里输入'), findsOneWidget);
  });

  testWidgets('页面里不出现「下一轮接入」', (tester) async {
    mockHost();
    final bridge = _AccountBridge()..on('getState', <Object>[signedOutView()]);
    await pumpAccount(tester, bridge);

    expect(find.textContaining('下一轮接入'), findsNothing);
    expect(find.textContaining('下一轮'), findsNothing);
  });

  // ── 发起登录：RPC 载荷 ───────────────────────────────────────────────────

  testWidgets('点登录 → 发 account/startSignIn，三个字段齐全且 callbackOrigin 是常量', (tester) async {
    mockHost();
    final bridge = _AccountBridge()
      ..on('getState', <Object>[signedOutView()])
      ..on('startSignIn', <Object>[
        signedOutView(phase: 'waiting-browser', authorizeUrl: 'https://platform.deepseek.example/auth?x=1'),
      ]);
    await pumpAccount(tester, bridge);

    await tester.tap(find.byKey(const Key('account-sign-in')));
    await tester.pump();

    final call = bridge.lastCall('startSignIn');
    expect(call, isNotNull, reason: '按钮点了必须真的发 RPC');
    expect(call!['t'], 'rpc');
    expect(call['ns'], 'account');

    final args = call['args'] as Map<String, dynamic>;
    expect(args.keys.toSet(), <String>{'client', 'callbackOrigin', 'loginSource'},
        reason: 'typert 严格校验，多一个少一个都是 arguments-invalid');

    final client = args['client'] as Map<String, dynamic>;
    expect(client.keys.toSet(), <String>{'version', 'locale', 'timezoneOffsetSeconds'});
    expect(client['version'], info.appVersion);
    expect(client['locale'], 'zh');
    expect(client['timezoneOffsetSeconds'], isA<int>(),
        reason: '必须是设备真实时区偏移，不能写死');

    // callbackOrigin 只有一处定义，且就是 webServer 的固定端口。
    expect(kAccountCallbackOrigin, 'http://127.0.0.1:7020');
    expect(args['callbackOrigin'], kAccountCallbackOrigin);
    expect(args['loginSource'], 'web');
  });

  testWidgets('登录中：按钮转圈、状态行有字、可取消（不会点了没反应）', (tester) async {
    mockHost();
    final bridge = _AccountBridge()
      ..on('getState', <Object>[signedOutView()])
      ..on('startSignIn', <Object>[signedOutView()]);
    await pumpAccount(tester, bridge);

    await tester.tap(find.byKey(const Key('account-sign-in')));
    await tester.pump();

    expect(
      tester.widget<ElevatedButton>(find.byKey(const Key('account-sign-in'))).onPressed,
      isNull,
      reason: '登录中再点一次只会让平台多一个 attempt',
    );
    expect(find.text('登录中…'), findsOneWidget);
    expect(find.byKey(const Key('account-status')), findsOneWidget);
    expect(statusText(tester), isNotEmpty);
    expect(find.byKey(const Key('account-cancel')), findsOneWidget);
    // 有活动状态行 = 「在等」，不是空白。
    expect(find.byKey(const Key('account-status-line')), findsOneWidget);
  });

  // ── 授权 URL → 系统浏览器 ────────────────────────────────────────────────

  testWidgets('轮询到 authorizeUrl → 用 ACTION_VIEW 通道打开（零 WebView）', (tester) async {
    mockHost();
    const url = 'https://platform.deepseek.example/dsh/authorize?state=abc';
    final bridge = _AccountBridge()
      ..on('getState', <Object>[
        signedOutView(phase: 'initializing'),
        signedOutView(phase: 'waiting-browser', authorizeUrl: url),
      ])
      ..on('startSignIn', <Object>[signedOutView(phase: 'initializing')]);
    await pumpAccount(tester, bridge, timings: _longTimings);

    await tester.tap(find.byKey(const Key('account-sign-in')));
    await advance(tester, steps: 4);

    final opened = openUrlCalls();
    expect(opened, isNotEmpty, reason: '拿到 URL 必须交给浏览器，否则用户没法授权');
    expect((opened.first.arguments as Map<Object?, Object?>)['url'], url);
    // 同一条 URL 只弹一次浏览器。
    expect(opened.length, 1);
    expect(find.textContaining('已在浏览器中打开'), findsOneWidget);
    // 页面里没有任何 WebView 组件（本工程根本不依赖 webview_flutter）。
    expect(find.byType(AndroidView), findsNothing);
  });

  testWidgets('浏览器打不开：状态行给出可读原因，登录流程不假装成功', (tester) async {
    mockHost(openUrlOk: false, openUrlError: '这台设备没有能打开网页的浏览器');
    const url = 'https://platform.deepseek.example/dsh/authorize?state=abc';
    final bridge = _AccountBridge()
      ..on('getState', <Object>[
        signedOutView(phase: 'waiting-browser', authorizeUrl: url),
      ])
      ..on('startSignIn', <Object>[
        signedOutView(phase: 'waiting-browser', authorizeUrl: url),
      ]);
    await pumpAccount(tester, bridge, timings: _longTimings);

    await tester.tap(find.byKey(const Key('account-sign-in')));
    await tester.pump();
    await tester.pump();

    expect(statusText(tester), contains('浏览器没打开'));
    expect(statusText(tester), contains('没有能打开网页的浏览器'));
    // 打不开浏览器 = 这一轮不可能完成：立刻收尾而不是让用户对着转圈等满 3 分钟。
    expect(
      tester.widget<ElevatedButton>(find.byKey(const Key('account-sign-in'))).onPressed,
      isNotNull,
      reason: '失败后按钮必须恢复可点',
    );
    expect(bridge.count('cancelSignIn'), greaterThanOrEqualTo(1));
  });

  // ── 登录成功 ─────────────────────────────────────────────────────────────

  testWidgets('轮询到 signed-in → 显示用户名与两个余额，登录按钮消失', (tester) async {
    mockHost();
    final bridge = _AccountBridge()
      ..on('getState', <Object>[
        signedOutView(phase: 'initializing'),
        signedInView(status: 'signed-in'),
      ])
      ..on('startSignIn', <Object>[signedOutView(phase: 'initializing')])
      ..on('getProfile', <Object>[_profileReply])
      ..on('getBalance', <Object>[_balanceReply]);
    await pumpAccount(tester, bridge);

    await tester.tap(find.byKey(const Key('account-sign-in')));
    await advance(tester, steps: 6);

    expect(tester.widget<Text>(find.byKey(const Key('account-name'))).data, '张三');
    expect(find.text('z***@example.com'), findsOneWidget, reason: '副标题用平台回的脱敏联系方式');
    await revealAccountRow(tester, 'balance-grant');
    expect(
      valueText(tester, 'account-balance-grant'),
      '¥5.00',
      reason: '赠金余额来自 bonusWallets',
    );
    await revealAccountRow(tester, 'balance-topup');
    expect(
      valueText(tester, 'account-balance-topup'),
      '¥12.34',
      reason: '充值余额来自 value',
    );
    expect(find.byKey(const Key('account-sign-in')), findsNothing, reason: '已登录不该再有登录按钮');
    expect(find.byKey(const Key('account-api-key')), findsNothing);
    await revealAccountRow(tester, 'topup');
    expect(find.byKey(const Key('account-topup')), findsOneWidget);
    await revealAccountRow(tester, 'more-account');
    expect(find.byKey(const Key('account-usage')), findsOneWidget);
    await revealAccountRow(tester, 'logout');
    expect(find.byKey(const Key('account-signout')), findsOneWidget);
    expect(find.byKey(const Key('settings-disabled-logout')), findsNothing);
  });

  testWidgets('平台回 credential-stored（真实字面值）同样算已登录', (tester) async {
    mockHost();
    final bridge = _AccountBridge()
      ..on('getState', <Object>[signedInView()])
      ..on('getProfile', <Object>[_profileReply])
      ..on('getBalance', <Object>[_balanceReply]);
    await pumpAccount(tester, bridge);

    expect(tester.widget<Text>(find.byKey(const Key('account-name'))).data, '张三');
    expect(find.byKey(const Key('account-sign-in')), findsNothing);
  });

  testWidgets('已登录但余额读不到：显示「暂时读不到」，不编 ¥0.00', (tester) async {
    mockHost();
    final bridge = _AccountBridge()
      ..on('getState', <Object>[signedInView()])
      ..on('getProfile', <Object>[_profileReply])
      ..on('getBalance', <Object>[const HarnessCommandError('network', 'boom')]);
    await pumpAccount(tester, bridge);
    await revealAccountRow(tester, 'balance-grant');

    expect(
      valueText(tester, 'account-balance-grant'),
      '暂时读不到',
    );
    expect(find.byKey(const Key('account-error')), findsOneWidget);
    // 用户名照旧能用：余额接口挂了不该让整块变成「账号」。
    expect(tester.widget<Text>(find.byKey(const Key('account-name'))).data, '张三');
  });

  testWidgets('充值 / 更多账号信息：打开平台给的 links 地址', (tester) async {
    mockHost();
    final bridge = _AccountBridge()
      ..on('getState', <Object>[signedInView()])
      ..on('getProfile', <Object>[_profileReply])
      ..on('getBalance', <Object>[_balanceReply]);
    await pumpAccount(tester, bridge);

    await revealAccountRow(tester, 'topup');
    await tester.tap(find.byKey(const Key('account-topup')));
    await tester.pumpAndSettle();
    expect(
      (openUrlCalls().last.arguments as Map<Object?, Object?>)['url'],
      'https://platform.deepseek.example/top_up',
    );

    await revealAccountRow(tester, 'more-account');
    await tester.tap(find.byKey(const Key('account-usage')));
    await tester.pumpAndSettle();
    expect(
      (openUrlCalls().last.arguments as Map<Object?, Object?>)['url'],
      'https://platform.deepseek.example/usage',
    );
  });

  // ── 取消 / 超时 / 失败 ───────────────────────────────────────────────────

  testWidgets('用户取消 → 「登录已取消」，并调 cancelSignIn 收尾', (tester) async {
    mockHost();
    final bridge = _AccountBridge()
      ..on('getState', <Object>[signedOutView()])
      ..on('startSignIn', <Object>[signedOutView()])
      ..on('cancelSignIn', <Object>[signedOutView(phase: 'cancelled')]);
    await pumpAccount(tester, bridge);

    await tester.tap(find.byKey(const Key('account-sign-in')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('account-cancel')));
    await tester.pump();
    await tester.pump();

    expect(statusText(tester), '登录已取消');
    final cancel = bridge.lastCall('cancelSignIn');
    expect(cancel, isNotNull, reason: '取消必须在平台侧释放 attempt');
    expect((cancel!['args'] as Map<String, dynamic>)['attemptId'], 'attempt-1');
    // 按钮恢复可点。
    expect(
      tester.widget<ElevatedButton>(find.byKey(const Key('account-sign-in'))).onPressed,
      isNotNull,
    );
    // 循环真的停了：再过几个轮询周期也不该有新状态。
    await advance(tester, steps: 3);
    expect(statusText(tester), '登录已取消');
  });

  testWidgets('等不到授权 URL（一直 initializing）→ 「登录超时，请重试」+ cancelSignIn', (tester) async {
    mockHost();
    final bridge = _AccountBridge()
      ..on('getState', <Object>[signedOutView()])
      ..on('startSignIn', <Object>[signedOutView()]);
    await pumpAccount(tester, bridge);

    await tester.tap(find.byKey(const Key('account-sign-in')));
    // 5 跳 × 50 ms = 250 ms 上限，留足余量。
    await advance(tester, steps: 10);

    expect(statusText(tester), '登录超时，请重试');
    expect(bridge.count('cancelSignIn'), greaterThanOrEqualTo(1));
    expect(
      tester.widget<ElevatedButton>(find.byKey(const Key('account-sign-in'))).onPressed,
      isNotNull,
      reason: '超时后必须能重试',
    );
    expect(find.byKey(const Key('account-cancel')), findsNothing);
  });

  testWidgets('平台回 failed + errorCode → 显示可懂原因，并带上原始错误码可查', (tester) async {
    mockHost();
    final bridge = _AccountBridge()
      ..on('getState', <Object>[signedOutView()])
      ..on('startSignIn', <Object>[signedOutView()]);
    await pumpAccount(tester, bridge);

    // 第二次 getState 起变 failed（网络）。
    bridge.on('getState', <Object>[
      signedOutView(),
      signedOutView(phase: 'failed', errorCode: 'network'),
    ]);
    await tester.tap(find.byKey(const Key('account-sign-in')));
    await advance(tester, steps: 4);

    expect(statusText(tester), kAccountErrorReasons['network']);
    expect(statusText(tester), contains('网络'));
    expect(bridge.count('cancelSignIn'), greaterThanOrEqualTo(1));
  });

  testWidgets('未知错误码不吞：原样显示，用户能拿去搜', (tester) async {
    mockHost();
    final bridge = _AccountBridge()
      ..on('getState', <Object>[signedOutView()])
      ..on('startSignIn', <Object>[signedOutView()]);
    await pumpAccount(tester, bridge);

    bridge.on('getState', <Object>[
      signedOutView(),
      signedOutView(phase: 'failed', errorCode: 'weird-code'),
    ]);
    await tester.tap(find.byKey(const Key('account-sign-in')));
    await advance(tester, steps: 4);

    expect(statusText(tester), contains('weird-code'));
  });

  // ── 退出登录 ─────────────────────────────────────────────────────────────

  testWidgets('退出登录：二次确认后发 account/signOut，回到未登录态', (tester) async {
    mockHost();
    final bridge = _AccountBridge()
      ..on('getState', <Object>[signedInView()])
      ..on('getProfile', <Object>[_profileReply])
      ..on('getBalance', <Object>[_balanceReply])
      ..on('signOut', <Object>[signedOutView()]);
    await pumpAccount(tester, bridge);

    expect(tester.widget<Text>(find.byKey(const Key('account-name'))).data, '张三');

    await revealAccountRow(tester, 'logout');
    await tester.tap(find.byKey(const Key('account-signout')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('signout-dialog')), findsOneWidget);
    expect(find.textContaining('下次登录需要重新在浏览器里授权'), findsOneWidget);

    // 先确认一次「取消」不发请求。
    await tester.tap(find.byKey(const Key('signout-cancel')));
    await tester.pumpAndSettle();
    expect(bridge.count('signOut'), 0, reason: '取消确认框不能退出登录');

    await revealAccountRow(tester, 'logout');
    await tester.tap(find.byKey(const Key('account-signout')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('signout-confirm')));
    await tester.pumpAndSettle();

    final signOut = bridge.lastCall('signOut');
    expect(signOut, isNotNull);
    final args = signOut!['args'] as Map<String, dynamic>;
    expect((args['client'] as Map<String, dynamic>).keys.toSet(),
        <String>{'version', 'locale', 'timezoneOffsetSeconds'});

    // 回到未登录态：登录按钮回来，余额入口重新变成禁用行。
    expect(tester.widget<Text>(find.byKey(const Key('account-name'))).data, '未登录');
    expect(find.byKey(const Key('account-sign-in')), findsOneWidget);
    expect(find.byKey(const Key('settings-disabled-logout')), findsOneWidget);
  });

  // ── 解析：RPC 形状 → 领域对象 ────────────────────────────────────────────

  group('解析', () {
    test('AccountView：credential-stored / signed-in 都算已登录，signed-out 不算', () {
      expect(AccountView.fromJson(signedInView()).signedIn, isTrue);
      expect(AccountView.fromJson(signedInView(status: 'signed-in')).signedIn, isTrue);
      expect(AccountView.fromJson(signedOutView()).signedIn, isFalse);
      expect(AccountView.fromJson(null).signedIn, isFalse);
      expect(AccountView.fromJson(<String, dynamic>{'status': 'something-new'}).signedIn, isTrue,
          reason: '未知状态按已登录处理：多显示一个空余额，好过静默掉登录');
    });

    test('SignInAttempt：authorizeUrl 只在平台给出时才有，expiresAt 转 int', () {
      final withUrl = AccountView.fromJson(signedOutView(
        phase: 'waiting-browser',
        authorizeUrl: 'https://x/authorize',
        expiresAt: 1700000000000,
      )).attempt!;
      expect(withUrl.authorizeUrl, 'https://x/authorize');
      expect(withUrl.expiresAt, 1700000000000);
      expect(withUrl.waitingBrowser, isTrue);

      final init = AccountView.fromJson(signedOutView()).attempt!;
      expect(init.authorizeUrl, isNull);
      expect(init.waitingBrowser, isFalse);
      expect(init.terminal, isFalse);
    });

    test('AccountBalance：赠金来自 bonusWallets、充值来自 value，空列表是 0 元', () {
      final balance = AccountBalance.fromJson(_balanceReply);
      expect(balance.bonusText, '¥5.00');
      expect(balance.topUpText, '¥12.34');

      const empty = AccountBalance();
      expect(empty.bonusText, '¥0.00');
      expect(empty.topUpText, '¥0.00');

      expect(AccountBalance.fromJson(<String, dynamic>{'status': 'failed'}).bonusText, '暂时读不到');
      expect(AccountBalance.fromJson(null).topUpText, '暂时读不到');
    });

    test('多币种：两个钱包各带自己的符号，不合并成一个数', () {
      final balance = AccountBalance.fromJson(<String, dynamic>{
        'status': 'ready',
        'value': <Map<String, String>>[
          <String, String>{'currency': 'CNY', 'balance': '1.00'},
          <String, String>{'currency': 'USD', 'balance': '2.00'},
        ],
        'bonusWallets': <Map<String, String>>[],
      });
      expect(balance.topUpText, '¥1.00 / \$2.00');
      expect(balance.bonusText, '¥0.00');
    });

    test('AccountProfile.initial：中文名取首字，无名给 D', () {
      expect(const AccountProfile(name: '张三').initial, '张');
      expect(const AccountProfile().initial, 'D');
    });

    test('AccountFlowTimings.maxPolls：间隔×次数，不依赖挂钟（假时钟下也能超时）', () {
      expect(const AccountFlowTimings().maxPolls, 180, reason: '1 s × 180 = 3 min');
      expect(
        const AccountFlowTimings(pollInterval: Duration(milliseconds: 50), timeout: Duration(milliseconds: 250))
            .maxPolls,
        5,
      );
    });
  });
}
