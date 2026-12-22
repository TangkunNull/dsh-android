/// 宽屏下的面板切换：**侧栏保持可见、右侧主内容区换页**（原版行为），
/// 不是压栈一个新页面。
///
/// 窄屏（手机竖屏抽屉）保持原样：点面板行 `Navigator.push` 一整页，盖住侧栏。
///
/// 还钉住两件跟着这条路径走的事：
///   * 面板打开时右栏（`sidebar.right`）让位 —— 中间那块是整页面板；
///   * 点会话行 / 新建会话回对话区（`_panel = null`），对话页没有被卸载
///     （`Offstage` 保留状态，草稿与已渲染的消息不丢）。
library wide_panel_test;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dsh_native/chat_screen.dart';
import 'package:dsh_native/dsh_tokens.dart';
import 'package:dsh_native/main.dart';
import 'package:dsh_native/market_page.dart';
import 'package:dsh_native/plugin_center.dart';
import 'package:dsh_native/plugin_manager.dart';
import 'package:dsh_native/schedule_page.dart';
import 'package:dsh_native/session_list.dart';
import 'package:dsh_native/session_repository.dart';
import 'package:dsh_native/slots.dart';
import 'package:dsh_native/unix_bridge.dart';

class _StaticSource implements SessionSource {
  _StaticSource(this.rows);
  final List<SessionSummary> rows;

  @override
  Future<List<SessionSummary>> list() async => rows;

  @override
  Future<SessionSummary?> create() async => null;
}

/// `create()` 会真的造出一条会话的数据源（测「新建会话 = 回对话区」）。
class _CreateSource extends _StaticSource {
  _CreateSource(super.rows);

  @override
  Future<SessionSummary?> create() async => _s('new-1', '新会话', blank: true);
}

SessionSummary _s(String id, String title, {bool blank = false}) => SessionSummary(
      id: id,
      title: title,
      updatedAt: DateTime(2026, 4, 25, 12),
      blank: blank,
    );

/// 一条 `sidebar.right` tab（只为让右栏真的建出列）。
SlotBundle _rightTabs() => SlotBundle.fromJson({
      'plugin': 'runtime',
      'slots': {
        'sidebar.right.pane.tab': [
          {
            'id': 'body0',
            't': 'box',
            'layout': {'display': 'flex', 'flexDirection': 'column'},
            'children': [
              {'id': 'bodyText0', 't': 'text', 'text': '正文 0'},
            ],
          },
        ],
      },
    });

void _setSurface(WidgetTester tester, Size size) {
  tester.binding.window.physicalSizeTestValue = size;
  tester.binding.window.devicePixelRatioTestValue = 1;
  addTearDown(tester.binding.window.clearPhysicalSizeTestValue);
  addTearDown(tester.binding.window.clearDevicePixelRatioTestValue);
}

Future<void> _pumpShell(
  WidgetTester tester,
  Size size,
  SessionSource source, {
  SlotBundle? slots,
}) async {
  _setSurface(tester, size);
  await tester.pumpWidget(MaterialApp(
    home: HomeShell(
      boot: BootData(plugins: PluginRegistry.empty(), slots: slots),
      host: ValueNotifier<UnixHarnessBridge?>(null),
      dark: false,
      onDarkChanged: (_) {},
      sessionSource: source,
    ),
  ));
  await tester.pump(); // list() 落地
  await tester.pump(); // 自动进入
  await tester.pumpAndSettle();
}

/// 面板行当前的底色（选中态 = `interactiveHover`）。
Color? _rowColor(WidgetTester tester, Key key) {
  final material = tester.widget<Material>(
    find.descendant(of: find.byKey(key), matching: find.byType(Material)).first,
  );
  return material.color;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('宽屏：面板在主区域换页', () {
    testWidgets('1280×800 点「插件」：主区域是插件页，侧栏还在，对话页让位', (tester) async {
      await _pumpShell(tester, const Size(1280, 800), _StaticSource([_s('b1', '新会话', blank: true)]));
      expect(find.byType(ChatScreen), findsOneWidget);

      await tester.tap(find.byKey(const Key('panel-plugins')));
      await tester.pumpAndSettle();

      expect(find.byType(PluginCenterScreen), findsOneWidget);
      expect(find.byKey(const Key('session-list')), findsOneWidget, reason: '侧栏保持可见（不压栈）');
      expect(find.byKey(const Key('panel-plugins')), findsOneWidget, reason: '面板行还在侧栏上');
      expect(find.byType(ChatScreen), findsNothing, reason: '对话区让位（Offstage，默认 finder 跳过）');
      expect(find.byKey(const Key('chat-more')), findsNothing);

      // 选中高亮由主壳的 `_panel` 驱动。
      expect(_rowColor(tester, const Key('panel-plugins')), DshTokens.lightTheme.interactiveHover);
      expect(_rowColor(tester, const Key('panel-schedules')), Colors.transparent);
    });

    testWidgets('1280×800 点「自动化任务」：主区域换成任务页，且没有返回箭头', (tester) async {
      await _pumpShell(tester, const Size(1280, 800), _StaticSource([_s('b1', '新会话', blank: true)]));

      await tester.tap(find.byKey(const Key('panel-schedules')));
      await tester.pumpAndSettle();

      expect(find.byType(SchedulesPage), findsOneWidget);
      expect(find.byKey(const Key('schedules-offline')), findsOneWidget);
      // 主区域里的任务页不是一个路由：返回箭头会把整个主界面弹掉，所以不画。
      expect(find.byKey(const Key('schedules-back')), findsNothing);
      expect(find.byKey(const Key('session-list')), findsOneWidget);
    });

    testWidgets('面板打开时点会话行：回对话区，会话页重新出现', (tester) async {
      await _pumpShell(
        tester,
        const Size(1280, 800),
        _StaticSource([_s('b1', '新会话', blank: true), _s('s2', '另一个会话')]),
      );

      await tester.tap(find.byKey(const Key('panel-plugins')));
      await tester.pumpAndSettle();
      expect(find.byType(PluginCenterScreen), findsOneWidget);

      await tester.tap(find.byKey(const Key('session-s2')));
      await tester.pumpAndSettle();

      expect(find.byType(PluginCenterScreen), findsNothing);
      expect(find.byType(ChatScreen), findsOneWidget);
      // 会话标题一处在对话页 AppBar、一处在侧栏那一行（侧栏常驻）。
      expect(find.text('另一个会话'), findsNWidgets(2));
      expect(_rowColor(tester, const Key('panel-plugins')), Colors.transparent);
    });

    testWidgets('面板打开时新建会话：一样回对话区（面板让位）', (tester) async {
      await _pumpShell(tester, const Size(1280, 800), _CreateSource([_s('b1', '新会话', blank: true)]));

      await tester.tap(find.byKey(const Key('panel-plugins')));
      await tester.pumpAndSettle();
      expect(find.byType(PluginCenterScreen), findsOneWidget);

      await tester.tap(find.byKey(const Key('new-session')));
      await tester.pumpAndSettle();

      expect(find.byType(PluginCenterScreen), findsNothing);
      expect(find.byType(ChatScreen), findsOneWidget);
    });

    testWidgets('「更多 → 浏览更多插件」也落在主区域的插件页（并直接到市场）', (tester) async {
      await _pumpShell(tester, const Size(1280, 800), _StaticSource([_s('b1', '新会话', blank: true)]));

      await tester.tap(find.byKey(const Key('panel-more')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('浏览更多插件'));
      await tester.pumpAndSettle();

      expect(find.byType(PluginMarketPage), findsOneWidget);
      expect(find.byKey(const Key('market-offline')), findsOneWidget);
      expect(find.byKey(const Key('session-list')), findsNothing, reason: '市场页是插件页自己压的整页路由');
    });

    testWidgets('面板打开时右栏让位：没有第三列', (tester) async {
      await _pumpShell(
        tester,
        const Size(1280, 800),
        _StaticSource([_s('b1', '新会话', blank: true)]),
        slots: _rightTabs(),
      );
      expect(find.byKey(const Key('right-column')), findsOneWidget);

      await tester.tap(find.byKey(const Key('panel-plugins')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('right-column')), findsNothing);
      expect(find.byType(PluginCenterScreen), findsOneWidget);
    });
  });

  group('窄屏：抽屉里点面板行仍是压栈整页', () {
    testWidgets('360×800：抽屉 → 插件 → 一整页插件页（侧栏被盖住）', (tester) async {
      await _pumpShell(tester, const Size(360, 800), _StaticSource([_s('b1', '新会话', blank: true)]));

      await tester.tap(find.byKey(const Key('open-sidebar')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('sidebar-drawer')), findsOneWidget);

      await tester.tap(find.byKey(const Key('panel-plugins')));
      await tester.pumpAndSettle();

      expect(find.byType(PluginCenterScreen), findsOneWidget);
      // 压栈的整页盖住了抽屉：抽屉（连同侧栏）不在屏上。
      expect(find.byKey(const Key('sidebar-drawer')), findsNothing);
      expect(find.byKey(const Key('session-list')), findsNothing);
    });
  });
}
