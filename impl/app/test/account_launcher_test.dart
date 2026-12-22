/// 侧栏左下角的账号启动器（上游 `settings.launcher` 位置的 `AccountMenu`）。
///
/// 原版那个位置不是一行「设置」，是**账号头像**：
///   * 已登录 → 24×24 圆形头像（失败回落用户轮廓）+ 名字（`profile.name ??
///     contact ?? '已登录'`）；
///   * 未登录 → 省略号 glyph + 「更多」；
///   * 点开才是菜单：设置 / 登录 DeepSeek 账号 或 退出登录。
///
/// 数据来自 [AccountStore]（`account/getState` + `account/getProfile`）。测试里
/// **不给 avatarUrl**：`Image.network` 在 flutter_test 里会去发 HTTP 请求，那是
/// 一条测试不该依赖的路。
library account_launcher_test;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dsh_native/account_menu.dart';
import 'package:dsh_native/account_store.dart';
import 'package:dsh_native/dsh_icons.dart';
import 'package:dsh_native/harness_client.dart';
import 'package:dsh_native/session_list.dart';

/// 只回账号相关的假桥：`account/getState` / `account/getProfile` / `account/signOut`。
class _AccountBridge implements HarnessBridge {
  _AccountBridge({this.status = 'credential-stored', this.profile = const {'name': '张三'}});

  String status;
  Map<String, dynamic>? profile;
  final List<String> methods = <String>[];

  @override
  Stream<Map<String, dynamic>> get events => const Stream.empty();

  @override
  void send(Map<String, dynamic> command) {}

  @override
  void dispose() {}

  @override
  Future<Map<String, dynamic>> request(
    Map<String, dynamic> command, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    if (command['t'] == 'rpc' && command['ns'] == 'account') {
      final method = command['method'] as String? ?? '';
      methods.add(method);
      switch (method) {
        case 'getState':
          return <String, dynamic>{
            't': 'rpc',
            'v': <String, dynamic>{'status': status},
          };
        case 'getProfile':
          final p = profile;
          return <String, dynamic>{
            't': 'rpc',
            'v': p == null ? null : <String, dynamic>{'status': 'ok', 'value': p},
          };
        case 'signOut':
          status = 'signed-out';
          profile = null;
          return <String, dynamic>{
            't': 'rpc',
            'v': <String, dynamic>{'status': status},
          };
      }
    }
    return <String, dynamic>{'t': 'ok', 'v': null};
  }
}

SessionSummary _s(String id, String title) =>
    SessionSummary(id: id, title: title, updatedAt: DateTime(2026, 4, 25, 12));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget wrap(Widget child) => MaterialApp(home: Scaffold(body: child));

  // ── 状态层 ──────────────────────────────────────────────────────────────

  group('AccountStore', () {
    test('已登录：读状态 + 资料，名字取 profile.name', () async {
      final bridge = _AccountBridge(profile: const {'name': '张三', 'contact': 'zh***@example.com'});
      final store = AccountStore(bridge);
      await store.load();
      expect(store.signedIn, isTrue);
      expect(store.displayName, '张三');
      expect(store.avatarUrl, isNull, reason: '没给 avatarUrl 时不能编一个 URL 出来');
      expect(bridge.methods, <String>['getState', 'getProfile']);
    });

    test('profile 没名字：退回 contact，再退回「已登录」', () async {
      final store = AccountStore(_AccountBridge(profile: const {'contact': 'zh***@example.com'}));
      await store.load();
      expect(store.displayName, 'zh***@example.com');

      final bare = AccountStore(_AccountBridge(profile: null));
      await bare.load();
      expect(bare.signedIn, isTrue);
      expect(bare.displayName, '已登录');
      expect(bare.avatarUrl, isNull);
    });

    test('未登录：不读资料', () async {
      final bridge = _AccountBridge(status: 'signed-out');
      final store = AccountStore(bridge);
      await store.load();
      expect(store.signedIn, isFalse);
      expect(bridge.methods, <String>['getState']);
    });

    test('没有后端：当成未登录，且 supported 为 false', () async {
      final store = AccountStore(null);
      await store.load();
      expect(store.supported, isFalse);
      expect(store.signedIn, isFalse);
      expect(store.displayName, '已登录');
    });

    test('signOut 成功：状态整体替换成平台回包', () async {
      final bridge = _AccountBridge();
      final store = AccountStore(bridge);
      await store.load();
      expect(store.signedIn, isTrue);

      final result = await store.signOut();
      expect(result.ok, isTrue);
      expect(store.signedIn, isFalse, reason: '退出成功当场翻成未登录，不等下一次 load');
    });

    test('读状态失败：不抛，记原因并按未登录显示', () async {
      final store = AccountStore(_ThrowingBridge());
      await store.load();
      expect(store.signedIn, isFalse);
      expect(store.loadError, isNotNull);
    });
  });

  // ── 界面 ────────────────────────────────────────────────────────────────

  group('会话列表左下角', () {
    testWidgets('未登录：省略号 glyph + 「更多」，菜单里只有「设置」可点', (tester) async {
      var settings = 0;
      await tester.pumpWidget(wrap(SessionListScreen(
        sessions: <SessionSummary>[_s('s1', '重构渲染器')],
        embedded: true,
        onOpenSettings: () => settings++,
      )));
      await tester.pumpAndSettle();

      final launcher = find.byKey(const Key('account-launcher'));
      expect(launcher, findsOneWidget);
      expect(
        find.descendant(of: launcher, matching: find.text('更多')),
        findsOneWidget,
        reason: '未登录那一行写的是「更多」，不是「设置」',
      );
      final glyph = tester.widget<DshIcon>(
        find.descendant(of: launcher, matching: find.byType(DshIcon)),
      );
      expect(glyph.glyph.name, DshGlyphs.ellipsis.name);

      await tester.tap(launcher);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('account-menu-settings')), findsOneWidget);
      final signIn = tester.widget<PopupMenuItem<String>>(find.byKey(const Key('account-menu-signin')));
      expect(signIn.enabled, isFalse, reason: '没给 onOpenAccount 时「登录」置灰，而不是点了没反应');
      expect(find.byKey(const Key('account-menu-signout')), findsNothing);

      await tester.tap(find.byKey(const Key('account-menu-settings')));
      await tester.pumpAndSettle();
      expect(settings, 1);
    });

    testWidgets('未登录：点「登录 DeepSeek 账号」走 onOpenAccount', (tester) async {
      var openedAccount = 0;
      await tester.pumpWidget(wrap(SessionListScreen(
        sessions: <SessionSummary>[_s('s1', '重构渲染器')],
        embedded: true,
        onOpenSettings: () {},
        onOpenAccount: () => openedAccount++,
      )));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('account-launcher')));
      await tester.pumpAndSettle();
      final signIn = tester.widget<PopupMenuItem<String>>(find.byKey(const Key('account-menu-signin')));
      expect(signIn.enabled, isTrue);
      expect(find.text('登录 DeepSeek 账号'), findsOneWidget);

      await tester.tap(find.byKey(const Key('account-menu-signin')));
      await tester.pumpAndSettle();
      expect(openedAccount, 1);
    });

    testWidgets('已登录：名字 + 头像（无 URL → 用户轮廓），菜单是「退出登录」', (tester) async {
      final bridge = _AccountBridge(profile: const {'name': '张三'});
      final store = AccountStore(bridge);
      await store.load();

      await tester.pumpWidget(wrap(SessionListScreen(
        sessions: <SessionSummary>[_s('s1', '重构渲染器')],
        embedded: true,
        account: store,
        onOpenSettings: () {},
      )));
      await tester.pumpAndSettle();

      final launcher = find.byKey(const Key('account-launcher'));
      expect(find.descendant(of: launcher, matching: find.text('张三')), findsOneWidget);
      // 头像框在，里面是回落 glyph（没有 URL，不发网络请求）。
      expect(find.byKey(const Key('account-avatar')), findsOneWidget);
      final glyph = tester.widget<DshIcon>(
        find.descendant(of: find.byKey(const Key('account-avatar')), matching: find.byType(DshIcon)),
      );
      expect(glyph.glyph.name, DshGlyphs.user.name);

      await tester.tap(launcher);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('account-menu-signout')), findsOneWidget);
      expect(find.byKey(const Key('account-menu-signin')), findsNothing);
    });

    testWidgets('退出登录：先二次确认；取消不发请求，确认才发 signOut', (tester) async {
      final bridge = _AccountBridge(profile: const {'name': '张三'});
      final store = AccountStore(bridge);
      await store.load();

      await tester.pumpWidget(wrap(SessionListScreen(
        sessions: <SessionSummary>[_s('s1', '重构渲染器')],
        embedded: true,
        account: store,
        onOpenSettings: () {},
      )));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('account-launcher')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('account-menu-signout')));
      await tester.pumpAndSettle();

      expect(find.text('退出登录'), findsWidgets);
      await tester.tap(find.byKey(const Key('signout-cancel')));
      await tester.pumpAndSettle();
      expect(bridge.methods, isNot(contains('signOut')), reason: '取消不该发任何请求');
      expect(store.signedIn, isTrue);

      await tester.tap(find.byKey(const Key('account-launcher')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('account-menu-signout')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('signout-confirm')));
      await tester.pumpAndSettle();

      expect(bridge.methods, contains('signOut'));
      expect(store.signedIn, isFalse);
      // 侧栏跟着翻回「更多」。
      expect(
        find.descendant(of: find.byKey(const Key('account-launcher')), matching: find.text('更多')),
        findsOneWidget,
      );
    });

    testWidgets('收起态（rail）：只画图标、没有名字', (tester) async {
      await tester.pumpWidget(wrap(const Center(
        child: SizedBox(width: 56, child: AccountLauncher(expanded: false)),
      )));
      await tester.pumpAndSettle();
      expect(find.text('更多'), findsNothing);
      expect(find.byType(DshIcon), findsOneWidget);
      expect(find.byKey(const Key('account-launcher')), findsNothing,
          reason: 'rail 那一颗不带会话列表的 triggerKey（那边有自己的 rail-account key）');
    });
  });
}

class _ThrowingBridge implements HarnessBridge {
  @override
  Stream<Map<String, dynamic>> get events => const Stream.empty();

  @override
  void send(Map<String, dynamic> command) {}

  @override
  void dispose() {}

  @override
  Future<Map<String, dynamic>> request(
    Map<String, dynamic> command, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    throw StateError('bridge is down');
  }
}
