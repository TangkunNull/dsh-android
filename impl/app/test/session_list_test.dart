/// Session list: the landing screen. Search has to work on both title and
/// preview, and "新建会话" has to be reachable without scrolling.
///
/// 侧栏的面板行 / 工作区头是原版结构（`dsh-client-ui-sidebar` 的 `panelRow`、
/// `dsh-client-ui-workspace` 的 `sectionHeader`），所以除了「能用」之外还断言
/// 几何值：这些数字是逐条从上游 CSS 抄来的，改了就说明和桌面版分了叉。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/brand_mark.dart';
import 'package:dsh_native/market_page.dart';
import 'package:dsh_native/plugin_center.dart';
import 'package:dsh_native/sandbox_files_screen.dart';
import 'package:dsh_native/sandbox_fs_client.dart';
import 'package:dsh_native/schedule_page.dart';
import 'package:dsh_native/session_list.dart';
import 'package:dsh_native/settings_prefs.dart';

SessionSummary s(String id, String title, {String preview = '', DateTime? at}) => SessionSummary(
      id: id,
      title: title,
      preview: preview,
      updatedAt: at ?? DateTime.now(),
    );

/// 搜索框默认是收起的（上游点放大镜才撑开），所以测试要先点一下那颗按钮。
Future<void> openSearch(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('workspace-search')));
  await tester.pumpAndSettle();
}

void main() {
  group('relativeTime', () {
    final now = DateTime(2026, 4, 25, 12, 0);

    test('under a minute reads 刚刚', () {
      expect(relativeTime(now.subtract(const Duration(seconds: 30)), now), '刚刚');
    });

    test('minutes and hours', () {
      expect(relativeTime(now.subtract(const Duration(minutes: 12)), now), '12 分钟前');
      expect(relativeTime(now.subtract(const Duration(hours: 5)), now), '5 小时前');
    });

    test('yesterday is called out, then days, then a date', () {
      expect(relativeTime(DateTime(2026, 4, 24, 9), now), '昨天');
      expect(relativeTime(DateTime(2026, 4, 22, 9), now), '3 天前');
      expect(relativeTime(DateTime(2026, 3, 4, 9), now), '3 月 4 日');
    });

    test('a future timestamp degrades to 刚刚 rather than a negative count', () {
      expect(relativeTime(now.add(const Duration(minutes: 5)), now), '刚刚');
    });
  });

  group('SessionListScreen', () {
    final sessions = [
      s('s1', '重构渲染器', preview: '把 CSS 转成 Widget IR'),
      s('s2', '排查崩溃', preview: 'plugin quarantine'),
      s('s3', '写文档'),
    ];

    Widget wrap(Widget child) => MaterialApp(home: child);

    testWidgets('renders every session with preview and time', (tester) async {
      await tester.pumpWidget(wrap(SessionListScreen(sessions: sessions)));
      for (final x in sessions) {
        expect(find.byKey(Key('session-${x.id}')), findsOneWidget, reason: x.id);
      }
      // 侧栏行是单行的（对齐桌面客户端的会话列表）：标题 + 时间。
      // preview 仍然参与搜索，只是不占一行版面。
      expect(find.text('重构渲染器'), findsOneWidget);
      expect(find.text('刚刚'), findsNWidgets(3));
    });

    testWidgets('search filters on title', (tester) async {
      await tester.pumpWidget(wrap(SessionListScreen(sessions: sessions)));
      await openSearch(tester);
      await tester.enterText(find.byKey(const Key('session-search')), '崩溃');
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('session-s2')), findsOneWidget);
      expect(find.byKey(const Key('session-s1')), findsNothing);
    });

    testWidgets('search filters on preview too', (tester) async {
      await tester.pumpWidget(wrap(SessionListScreen(sessions: sessions)));
      await openSearch(tester);
      await tester.enterText(find.byKey(const Key('session-search')), 'quarantine');
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('session-s2')), findsOneWidget);
      expect(find.byKey(const Key('session-s1')), findsNothing);
    });

    testWidgets('an unmatched query explains itself and clears again', (tester) async {
      await tester.pumpWidget(wrap(SessionListScreen(sessions: sessions)));
      await openSearch(tester);
      await tester.enterText(find.byKey(const Key('session-search')), 'zzz');
      await tester.pumpAndSettle();
      // 上游 `empty.noMatches`（无匹配结果）与 `empty.none`（暂无会话）是两句
      // 不同的话：搜不到时不能说「暂无会话」，那听起来像会话被删了。
      expect(find.text('无匹配结果'), findsOneWidget);
      expect(find.text('暂无会话'), findsNothing);

      await tester.tap(find.byKey(const Key('session-search-clear')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('session-s1')), findsOneWidget);
    });

    testWidgets('an empty list says so instead of looking broken', (tester) async {
      await tester.pumpWidget(wrap(const SessionListScreen(sessions: [])));
      // 上游 `empty.none` = 「暂无会话」。
      expect(find.text('暂无会话'), findsOneWidget);
    });

    testWidgets('tapping a row opens it, FAB creates, gear opens settings', (tester) async {
      SessionSummary? opened;
      var created = 0;
      var settings = 0;
      await tester.pumpWidget(wrap(SessionListScreen(
        sessions: sessions,
        onOpen: (x) => opened = x,
        onCreate: () async => created++,
        onOpenSettings: () => settings++,
      )));

      await tester.tap(find.byKey(const Key('session-s1')));
      await tester.pumpAndSettle();
      expect(opened?.id, 's1');

      await tester.tap(find.byKey(const Key('new-session')));
      await tester.pumpAndSettle();
      expect(created, 1);

      await tester.tap(find.byKey(const Key('open-settings')));
      await tester.pumpAndSettle();
      expect(settings, 1);
    });

    testWidgets('a header slot renders above the search field', (tester) async {
      await tester.pumpWidget(wrap(SessionListScreen(
        sessions: sessions,
        header: const Text('BANNER'),
      )));
      expect(find.text('BANNER'), findsOneWidget);
    });

    testWidgets('品牌行的鲸鱼落在 16px（上游 root 8 + logoRow 8）', (tester) async {
      // 上游：`.hHd-Xa_root{padding:6px var(--dsh-sidebar-inline-padding)}`（8px）
      //       + `.hHd-Xa_logoRow{padding:8px 0 8px 8px}` → 鲸鱼左缘 16px。
      // 这条断言是几何契约的一部分：之前放在 8px（和列表项共线）就是错的，
      // 原版本来就不共线。
      await tester.pumpWidget(wrap(SessionListScreen(sessions: sessions)));

      final logo = find.byType(FishLogo);
      expect(logo, findsOneWidget);
      expect(tester.getTopLeft(logo).dx, 16);
    });
  });

  group('侧栏面板列表（上游 sidebar.panellist）', () {
    final sessions = [s('s1', '重构渲染器')];

    Widget wrap(Widget child) => MaterialApp(home: child);

    testWidgets('四个面板行都在，顺序是插件 → 自动化任务 → 沙箱文件 → 更多', (tester) async {
      await tester.pumpWidget(wrap(SessionListScreen(sessions: sessions)));

      for (final key in [
        'panel-plugins',
        'panel-schedules',
        'panel-sandbox-files',
        'panel-more',
      ]) {
        expect(find.byKey(Key(key)), findsOneWidget, reason: key);
      }
      expect(find.text('插件'), findsOneWidget);
      expect(find.text('自动化任务'), findsOneWidget);
      expect(find.text('沙箱文件'), findsOneWidget);
      expect(find.text('更多'), findsOneWidget);

      final plugins = tester.getTopLeft(find.byKey(const Key('panel-plugins'))).dy;
      final schedules = tester.getTopLeft(find.byKey(const Key('panel-schedules'))).dy;
      final sandbox = tester.getTopLeft(find.byKey(const Key('panel-sandbox-files'))).dy;
      final more = tester.getTopLeft(find.byKey(const Key('panel-more'))).dy;
      expect(plugins, lessThan(schedules));
      expect(schedules, lessThan(sandbox));
      expect(sandbox, lessThan(more));
    });

    testWidgets('面板行是 36 高、hover 底色内缩 3px（上游 panelRow 的几何）', (tester) async {
      await tester.pumpWidget(wrap(SessionListScreen(sessions: sessions)));

      // `min-height:36px` + `padding:7px` + `line-height:22px` → 行框正好 36。
      final size = tester.getSize(find.byKey(const Key('panel-plugins')));
      expect(size.height, moreOrLessEquals(36, epsilon: 0.5));

      // 侧栏根的 8px 内边距 + 面板列表的 3px（`--dsh-sidebar-paint-inset`）：
      // 行框左缘落在 11px，文字再往里 9px，即 20px —— 与上游一致。
      final rowLeft = tester.getTopLeft(find.byKey(const Key('panel-plugins'))).dx;
      expect(rowLeft, moreOrLessEquals(11, epsilon: 0.5));
    });

    testWidgets('点「插件」进的是顶层插件页（不是设置里的分区）', (tester) async {
      // 插件页三组是竖排的，默认 800×600 的测试窗口放不下第三组（ListView 的
      // cacheExtent 之外不会 build）。这里给足高度，断言的是结构不是滚动。
      await tester.binding.setSurfaceSize(const Size(820, 1600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(wrap(SessionListScreen(sessions: sessions)));

      await tester.tap(find.byKey(const Key('panel-plugins')));
      await tester.pumpAndSettle();

      expect(find.byType(PluginCenterScreen), findsOneWidget);
      expect(find.text('安装、启用和配置插件'), findsOneWidget);
      // 三组标题是插件页的骨架，缺一组就等于那一类插件在手机上不存在。
      expect(find.text('内置插件配置'), findsOneWidget);
      expect(find.text('实验性插件'), findsOneWidget);
      expect(find.text('已安装插件'), findsOneWidget);
    });

    testWidgets('点「自动化任务」进真列表页：没有运行时就说未连接，不给假数据', (tester) async {
      // 这一页以前是一句「桌面端的定时任务在手机端尚未接入」。现在 `schedule/*`
      // 已被桥的通用直通暴露，页面是**真列表**；没有 bridge 时如实说未连接。
      await tester.pumpWidget(wrap(SessionListScreen(sessions: sessions)));

      await tester.tap(find.byKey(const Key('panel-schedules')));
      await tester.pumpAndSettle();

      expect(find.byType(SchedulesPage), findsOneWidget);
      expect(find.byKey(const Key('schedules-offline')), findsOneWidget);
      expect(find.textContaining('运行时未连接'), findsOneWidget);
      // 旧的说明页文案不许再出现。
      expect(find.textContaining('尚未接入'), findsNothing);
    });

    testWidgets('「更多」是菜单：两项，创建项把插件起草提示词交给回调预填', (tester) async {
      String? draft;
      await tester.pumpWidget(wrap(SessionListScreen(
        sessions: sessions,
        onCreateWithDraft: (d) async => draft = d,
      )));

      await tester.tap(find.byKey(const Key('panel-more')));
      await tester.pumpAndSettle();
      expect(find.text('浏览更多插件'), findsOneWidget);
      expect(find.text('创建你的插件'), findsOneWidget);

      await tester.tap(find.text('创建你的插件'));
      await tester.pumpAndSettle();
      expect(draft, kCreatePluginDraft,
          reason: '创建插件不再弹「桌面端完成」的说明：提示词要预填进新会话');
    });

    testWidgets('「更多 → 浏览更多插件」落到插件市场（Discover），不是安装输入框', (tester) async {
      await tester.pumpWidget(wrap(SessionListScreen(sessions: sessions)));

      await tester.tap(find.byKey(const Key('panel-more')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('浏览更多插件'));
      await tester.pumpAndSettle();

      // 插件页被市场页盖住了（上一层的路由此时是 offstage），所以只断言当前层。
      expect(find.byType(PluginMarketPage), findsOneWidget);
      // 没有 bridge：市场页说未连接，而不是弹一个空输入框。
      expect(find.byKey(const Key('market-offline')), findsOneWidget);
    });
  });

  group('侧栏「沙箱文件」入口（可收进「更多」）', () {
    final sessions = [s('s1', '重构渲染器')];

    Widget wrap(Widget child) => MaterialApp(home: child);

    testWidgets('默认在「自动化任务」与「更多」之间，点击压栈打开沙箱文件页', (tester) async {
      await tester.pumpWidget(wrap(SessionListScreen(
        sessions: sessions,
        sandboxFs: _EmptyFs(),
      )));

      expect(find.byKey(const Key('panel-sandbox-files')), findsOneWidget);
      await tester.tap(find.byKey(const Key('panel-sandbox-files')));
      await tester.pumpAndSettle();

      expect(find.byType(SandboxFilesScreen), findsOneWidget);
      expect(find.text('沙箱文件'), findsWidgets);
    });

    testWidgets('有 onOpenPanel（宽屏）：回调 SessionPanel.sandboxFiles，不压栈', (tester) async {
      SessionPanel? picked;
      await tester.pumpWidget(wrap(SessionListScreen(
        sessions: sessions,
        sandboxFs: _EmptyFs(),
        onOpenPanel: (panel, {bool focusDiscover = false}) => picked = panel,
      )));

      await tester.tap(find.byKey(const Key('panel-sandbox-files')));
      await tester.pumpAndSettle();

      expect(picked, SessionPanel.sandboxFiles);
      expect(find.byType(SandboxFilesScreen), findsNothing);
    });

    testWidgets('偏好设为收进「更多」：行隐藏，菜单第一项是「沙箱文件」并触发回调', (tester) async {
      final store = SettingsStore(persist: false);
      store.putBool(SettingsKeys.sidebarSandboxFilesInMore, true);
      SessionPanel? picked;
      await tester.pumpWidget(wrap(SessionListScreen(
        sessions: sessions,
        store: store,
        sandboxFs: _EmptyFs(),
        onOpenPanel: (panel, {bool focusDiscover = false}) => picked = panel,
      )));

      expect(find.byKey(const Key('panel-sandbox-files')), findsNothing);

      await tester.tap(find.byKey(const Key('panel-more')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('more-sandbox-files')), findsOneWidget);
      // 上游两项仍在（key 不变）。
      expect(find.byKey(const Key('more-browse')), findsOneWidget);
      expect(find.byKey(const Key('more-create')), findsOneWidget);

      await tester.tap(find.byKey(const Key('more-sandbox-files')));
      await tester.pumpAndSettle();
      expect(picked, SessionPanel.sandboxFiles);
    });
  });

  group('工作区分组头（上游 WorkspaceBrowser.sectionHeader）', () {
    Widget wrap(Widget child) => MaterialApp(home: child);

    testWidgets('头上有「工作区」和三颗按钮：搜索 / 视图选项 / 添加工作区', (tester) async {
      await tester.pumpWidget(wrap(SessionListScreen(sessions: [s('s1', '重构渲染器')])));

      expect(find.text('工作区'), findsOneWidget);
      expect(find.byKey(const Key('workspace-search')), findsOneWidget);
      expect(find.byKey(const Key('workspace-view-options')), findsOneWidget);
      expect(find.byKey(const Key('workspace-add')), findsOneWidget);

      // 三颗按钮在同一行、从左到右排列（gap 4）。
      final xs = [
        tester.getCenter(find.byKey(const Key('workspace-search'))).dx,
        tester.getCenter(find.byKey(const Key('workspace-view-options'))).dx,
        tester.getCenter(find.byKey(const Key('workspace-add'))).dx,
      ];
      expect(xs[0], lessThan(xs[1]));
      expect(xs[1], lessThan(xs[2]));
    });

    testWidgets('搜索按钮撑开的是输入框，清空按钮把它收回去', (tester) async {
      await tester.pumpWidget(wrap(SessionListScreen(sessions: [s('s1', '重构渲染器')])));

      expect(find.byKey(const Key('session-search')), findsNothing);
      await openSearch(tester);
      expect(find.byKey(const Key('session-search')), findsOneWidget);

      await tester.enterText(find.byKey(const Key('session-search')), '渲染');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('session-search-clear')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('session-search')), findsNothing);
    });

    testWidgets('视图选项菜单：分组 / 排序 / 归档筛选都可用', (tester) async {
      await tester.pumpWidget(wrap(SessionListScreen(sessions: [s('s1', '重构渲染器')])));

      await tester.tap(find.byKey(const Key('workspace-view-options')));
      await tester.pumpAndSettle();

      expect(find.text('分组方式'), findsOneWidget);
      expect(find.text('排序方式'), findsOneWidget);
      expect(find.text('单列表'), findsOneWidget);
      expect(find.text('按工作区'), findsOneWidget);
      // 「手动排序」现在能用（拖动 + 存本地），不再是禁用项。
      expect(find.text('手动排序'), findsOneWidget);
      // 「按工作区」也不再是禁用项：`session/list` 的每一行都带 `cwd`，
      // 分组按它做。旧的「会话列表没有返回工作区信息」是错的判断，不该再出现。
      expect(find.text('按会话的工作目录分组，可折叠'), findsOneWidget);
      expect(find.textContaining('没有返回工作区信息'), findsNothing);
    });

    testWidgets('窄屏 360×640：一整列面板 + 工作区头不溢出', (tester) async {
      // 侧栏现在多了三行面板和一个 36 的分组头，手机竖屏是它们的主场。
      // 这里量的是「不溢出」，不是像素：480×800 以下一旦溢出，Flutter 会在
      // 发布版里画黄黑条，用户看到的就是一条故障纹理。
      await tester.binding.setSurfaceSize(const Size(360, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(wrap(SessionListScreen(sessions: [s('s1', '重构渲染器')])));
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('panel-plugins')), findsOneWidget);
      expect(find.byKey(const Key('workspace-add')), findsOneWidget);
    });

    testWidgets('添加工作区：没有目录选择器时说清楚入口在哪', (tester) async {
      await tester.pumpWidget(wrap(SessionListScreen(sessions: [s('s1', '重构渲染器')])));

      await tester.tap(find.byKey(const Key('workspace-add')));
      await tester.pumpAndSettle();
      expect(find.text('这个界面没有新建工作区的入口'), findsOneWidget);
    });
  });

  // ── #12 三项：手动排序 / 工作区分组 / 归档筛选 ─────────────────────────

  group('reconcileManualOrder（新会话插最前，其余按更新时间追加在后）', () {
    SessionSummary x(String id, {required int minute, bool blank = false}) =>
        SessionSummary(
          id: id,
          title: id,
          updatedAt: DateTime(2026, 4, 25, 12, minute),
          blank: blank,
        );

    test('保存过的相对顺序不动', () {
      final sessions = [x('a', minute: 30), x('b', minute: 20), x('c', minute: 10)];
      expect(reconcileManualOrder(sessions, <String>['c', 'a', 'b']), <String>['c', 'a', 'b']);
    });

    test('新会话（blank）插到最前', () {
      final sessions = [x('a', minute: 10), x('b', minute: 20), x('new', minute: 30, blank: true)];
      expect(reconcileManualOrder(sessions, <String>['b', 'a']), <String>['new', 'b', 'a']);
    });

    test('不在顺序里的其他会话按更新时间追加在后', () {
      final sessions = [
        x('a', minute: 10),
        x('b', minute: 20),
        x('old', minute: 5),
        x('mid', minute: 15),
      ];
      expect(
        reconcileManualOrder(sessions, <String>['b', 'a']),
        <String>['b', 'a', 'mid', 'old'],
      );
    });

    test('顺序里已经删掉的会话会被跳过', () {
      final sessions = [x('a', minute: 10)];
      expect(reconcileManualOrder(sessions, <String>['gone', 'a']), <String>['a']);
    });
  });

  group('manual 排序：按本地顺序渲染、恢复默认', () {
    Widget wrap(Widget child) => MaterialApp(home: child);

    /// 三条会话，更新时间顺序是 s3 > s2 > s1。
    List<SessionSummary> three() => <SessionSummary>[
          SessionSummary(id: 's1', title: '一', updatedAt: DateTime(2026, 4, 25, 9)),
          SessionSummary(id: 's2', title: '二', updatedAt: DateTime(2026, 4, 25, 10)),
          SessionSummary(id: 's3', title: '三', updatedAt: DateTime(2026, 4, 25, 11)),
        ];

    Future<void> pickViewOption(WidgetTester tester, String label) async {
      await tester.tap(find.byKey(const Key('workspace-view-options')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(label).last);
      await tester.pumpAndSettle();
    }

    double rowTop(WidgetTester tester, String id) =>
        tester.getTopLeft(find.byKey(Key('session-$id'))).dy;

    testWidgets('本地存着顺序：按它渲染，与新会话/更新时间都无关', (tester) async {
      final store = SettingsStore(persist: false);
      store.putStringList(SettingsKeys.sessionsManualOrder, <String>['s1', 's3', 's2']);
      final screen = SessionListScreen(sessions: three(), store: store);
      await tester.pumpWidget(wrap(screen));
      await tester.pumpAndSettle();

      await pickViewOption(tester, '手动排序');

      expect(rowTop(tester, 's1'), lessThan(rowTop(tester, 's3')));
      expect(rowTop(tester, 's3'), lessThan(rowTop(tester, 's2')));
      // 三行都在（没有因为顺序表只覆盖一部分就丢行）。
      expect(find.byKey(const Key('session-s1')), findsOneWidget);
      expect(find.byKey(const Key('session-s2')), findsOneWidget);
      expect(find.byKey(const Key('session-s3')), findsOneWidget);
    });

    testWidgets('进入手动排序时把当前列表收进顺序并存成 JSON 数组', (tester) async {
      final store = SettingsStore(persist: false);
      await tester.pumpWidget(wrap(SessionListScreen(sessions: three(), store: store)));
      await tester.pumpAndSettle();

      // 进来之前没有顺序。
      expect(store.value(SettingsKeys.sessionsManualOrder), isNull);

      await pickViewOption(tester, '手动排序');

      // 落盘的是 sessionId 数组（JSON），顺序 = 进手动排序那一刻的「最近更新」。
      expect(store.value(SettingsKeys.sessionsManualOrder), '["s3","s2","s1"]');
      expect(store.stringListOf(SettingsKeys.sessionsManualOrder), <String>['s3', 's2', 's1']);
    });

    testWidgets('新会话插最前：blank 的那条排到第一', (tester) async {
      final store = SettingsStore(persist: false);
      store.putStringList(SettingsKeys.sessionsManualOrder, <String>['s1', 's2']);
      final screen = SessionListScreen(sessions: three(), store: store);
      await tester.pumpWidget(wrap(screen));
      await tester.pumpAndSettle();
      await pickViewOption(tester, '手动排序');
      expect(rowTop(tester, 's3'), greaterThan(rowTop(tester, 's2')), reason: 's3 不在顺序里、不是 blank → 追加在后');

      // 后端推来一条新的空白会话：它要插到最前。
      await tester.pumpWidget(wrap(SessionListScreen(
        sessions: <SessionSummary>[
          ...three(),
          SessionSummary(
            id: 'n1',
            title: '新会话',
            updatedAt: DateTime(2026, 4, 25, 12),
            blank: true,
          ),
        ],
        store: store,
      )));
      await tester.pumpAndSettle();

      expect(rowTop(tester, 'n1'), lessThan(rowTop(tester, 's1')));
      expect(store.stringListOf(SettingsKeys.sessionsManualOrder).first, 'n1');
    });

    testWidgets('恢复默认排序：清掉本地顺序并回到「最近更新」', (tester) async {
      final store = SettingsStore(persist: false);
      store.putStringList(SettingsKeys.sessionsManualOrder, <String>['s1', 's3', 's2']);
      await tester.pumpWidget(wrap(SessionListScreen(sessions: three(), store: store)));
      await tester.pumpAndSettle();
      await pickViewOption(tester, '手动排序');
      expect(rowTop(tester, 's1'), lessThan(rowTop(tester, 's3')));

      await pickViewOption(tester, '恢复默认排序');

      // 顺序被清空（写空数组，不是不写 —— 不写旧顺序会复活）。
      expect(store.value(SettingsKeys.sessionsManualOrder), '[]');
      // 回到最近更新：s3 在最上面。
      expect(rowTop(tester, 's3'), lessThan(rowTop(tester, 's2')));
      expect(rowTop(tester, 's2'), lessThan(rowTop(tester, 's1')));
    });

    testWidgets('拖动柄真的能改顺序，并落盘', (tester) async {
      final store = SettingsStore(persist: false);
      store.putStringList(SettingsKeys.sessionsManualOrder, <String>['s1', 's2', 's3']);
      await tester.pumpWidget(wrap(SessionListScreen(sessions: three(), store: store)));
      await tester.pumpAndSettle();
      await pickViewOption(tester, '手动排序');

      // 拖第一行（s1）往下两行。
      final handle = find.byIcon(Icons.drag_indicator).first;
      final start = tester.getCenter(handle);
      final gesture = await tester.startGesture(start);
      await tester.pump(const Duration(milliseconds: 50));
      await gesture.moveBy(const Offset(0, 100));
      await tester.pump(const Duration(milliseconds: 50));
      await gesture.up();
      await tester.pumpAndSettle();

      // 顺序变了，而且变了的那一份就是落盘的那一份。
      final saved = store.stringListOf(SettingsKeys.sessionsManualOrder);
      expect(saved, isNot(<String>['s1', 's2', 's3']));
      expect(saved.length, 3);
      expect(saved.toSet(), <String>{'s1', 's2', 's3'});
    });
  });

  // ── 按工作区分组：`cwd` 就是分组依据（不是 workspaceId，那个字段不存在） ──

  group('workspaceGroupTitle / workspaceGroupKey：分组键就是 cwd', () {
    test('组标题取目录名，键是全路径', () {
      // 真机上的 cwd 长这样（`/tmp/probe-ws` 是 fixture 里的那一条的更短版本）。
      expect(workspaceGroupTitle('/storage/emulated/0/foo/bar'), 'bar');
      expect(workspaceGroupKey('/storage/emulated/0/foo/bar'), '/storage/emulated/0/foo/bar');
    });

    test('尾部斜杠不另起一组：`/a/b/` 与 `/a/b` 是同一个目录', () {
      expect(workspaceGroupKey('/a/b/'), '/a/b');
      expect(workspaceGroupTitle('/a/b/'), 'b');
    });

    test('根目录 / 空串说「默认位置」，不是空标题', () {
      expect(workspaceGroupTitle('/'), kDefaultWorkspaceLabel);
      expect(workspaceGroupTitle(''), kDefaultWorkspaceLabel);
      // 两者归一成同一个键：混成一组，不会出现两个「默认位置」。
      expect(workspaceGroupKey('/'), '/');
      expect(workspaceGroupKey(''), '/');
    });

    test('null（后端没记录）说「未指定工作区」', () {
      expect(workspaceGroupTitle(null), kUngroupedWorkspace);
      expect(workspaceGroupKey(null), kNoWorkspaceGroupKey);
    });
  });

  group('groupSessionsByWorkspace：组内保序、组间按最新、未指定工作区最后', () {
    SessionSummary c(String id, String? cwd, {required int minute}) => SessionSummary(
          id: id,
          title: id,
          cwd: cwd,
          updatedAt: DateTime(2026, 4, 25, 12, minute),
        );

    test('3 个不同 cwd + 1 个 null → 4 组，标题与顺序都对', () {
      final ordered = <SessionSummary>[
        c('a1', '/w/alpha', minute: 30),
        c('b1', '/w/beta', minute: 40),
        c('c1', '/w/gamma', minute: 20),
        c('n1', null, minute: 50),
        c('a2', '/w/alpha', minute: 10),
      ];

      final groups = groupSessionsByWorkspace(ordered);

      expect(groups.length, 4);
      // 组标题只有目录名：手机侧栏放不下全路径。
      expect(groups.map((g) => g.title).toList(), <String>[
        'beta', // 40
        'alpha', // 30
        'gamma', // 20
        kUngroupedWorkspace, // null 组永远最后，哪怕它最新（50）
      ]);
      expect(groups.map((g) => g.key).toList(), <String>[
        '/w/beta',
        '/w/alpha',
        '/w/gamma',
        kNoWorkspaceGroupKey,
      ]);
      expect(groups.last.isUngrouped, isTrue);
      expect(groups.last.sessions.single.id, 'n1');
    });

    test('组内顺序就是传进来的顺序（不改排序口径）', () {
      // 传进来是「手动排序」的结果：先 a2 后 a1，两者都在同一组。
      final groups = groupSessionsByWorkspace(<SessionSummary>[
        c('a2', '/w/alpha', minute: 10),
        c('a1', '/w/alpha', minute: 30),
      ]);
      expect(groups.single.sessions.map((s) => s.id).toList(), <String>['a2', 'a1']);
      // 组内存页按它算「最新」。
      expect(groups.single.latest, DateTime(2026, 4, 25, 12, 30));
    });

    test('同一目录的两种写法合成一组', () {
      final groups = groupSessionsByWorkspace(<SessionSummary>[
        c('x', '/w/alpha', minute: 10),
        c('y', '/w/alpha/', minute: 20),
      ]);
      expect(groups.length, 1);
      expect(groups.single.sessions.map((s) => s.id).toList(), <String>['x', 'y']);
    });

    test('空列表：一个组也没有（不是空分组头）', () {
      expect(groupSessionsByWorkspace(const <SessionSummary>[]), isEmpty);
    });
  });

  group('按工作区分组的渲染：单组不显示组头，折叠存本机', () {
    Widget wrap(Widget child) => MaterialApp(home: child);

    SessionSummary c(String id, String? cwd, {required int minute}) => SessionSummary(
          id: id,
          title: id,
          cwd: cwd,
          updatedAt: DateTime(2026, 4, 25, 12, minute),
        );

    /// 4 组：beta(40) → alpha(30) → gamma(20) → 未指定(50，但排最后)。
    List<SessionSummary> four() => <SessionSummary>[
          c('a1', '/w/alpha', minute: 30),
          c('b1', '/w/beta', minute: 40),
          c('c1', '/w/gamma', minute: 20),
          c('n1', null, minute: 50),
        ];

    Future<void> pickGrouping(WidgetTester tester) async {
      await tester.tap(find.byKey(const Key('workspace-view-options')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('按工作区'));
      await tester.pumpAndSettle();
    }

    double top(WidgetTester tester, Finder f) => tester.getTopLeft(f).dy;

    testWidgets('4 个 cwd：四个组头，组间按组内最新排序，未指定工作区在最后', (tester) async {
      await tester.pumpWidget(wrap(SessionListScreen(sessions: four())));
      await pickGrouping(tester);

      for (final key in ['/w/beta', '/w/alpha', '/w/gamma', kNoWorkspaceGroupKey]) {
        expect(find.byKey(Key('session-group-$key')), findsOneWidget, reason: key);
      }
      expect(find.text('beta'), findsOneWidget);
      expect(find.text('alpha'), findsOneWidget);
      expect(find.text('gamma'), findsOneWidget);
      expect(find.text(kUngroupedWorkspace), findsOneWidget);

      // 组头顺序 = 组内最新降序；null 组最后。
      final beta = top(tester, find.byKey(const Key('session-group-/w/beta')));
      final alpha = top(tester, find.byKey(const Key('session-group-/w/alpha')));
      final gamma = top(tester, find.byKey(const Key('session-group-/w/gamma')));
      final none = top(tester, find.byKey(Key('session-group-$kNoWorkspaceGroupKey')));
      expect(beta, lessThan(alpha));
      expect(alpha, lessThan(gamma));
      expect(gamma, lessThan(none), reason: 'null 组最新（50）也排在最后');

      // 会话行都还在，且各自挂在自己的组头下面。
      expect(top(tester, find.byKey(const Key('session-b1'))), greaterThan(beta));
      expect(top(tester, find.byKey(const Key('session-b1'))), lessThan(alpha));
    });

    testWidgets('组头带条数', (tester) async {
      await tester.pumpWidget(wrap(SessionListScreen(sessions: <SessionSummary>[
        ...four(),
        c('a2', '/w/alpha', minute: 10),
      ])));
      await pickGrouping(tester);
      expect(find.text('2'), findsOneWidget, reason: 'alpha 组两条');
    });

    testWidgets('所有会话都在同一个 cwd：不渲染孤零零的组头', (tester) async {
      await tester.pumpWidget(wrap(SessionListScreen(sessions: <SessionSummary>[
        c('s1', '/w/solo', minute: 10),
        c('s2', '/w/solo', minute: 20),
      ])));
      await pickGrouping(tester);

      // 单组时按「单列表」渲染：一行组头都没有，会话行照样在。
      expect(find.byKey(const Key('session-group-/w/solo')), findsNothing);
      expect(find.text('solo'), findsNothing);
      expect(find.byKey(const Key('session-s1')), findsOneWidget);
      expect(find.byKey(const Key('session-s2')), findsOneWidget);
    });

    testWidgets('单组 + 手动排序仍然能拖（分组不吞掉拖动柄）', (tester) async {
      final store = SettingsStore(persist: false);
      await tester.pumpWidget(wrap(SessionListScreen(
        sessions: <SessionSummary>[
          c('s1', '/w/solo', minute: 10),
          c('s2', '/w/solo', minute: 20),
        ],
        store: store,
      )));
      await tester.pumpAndSettle();
      await pickGrouping(tester);
      await tester.tap(find.byKey(const Key('workspace-view-options')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('手动排序'));
      await tester.pumpAndSettle();

      expect(find.byIcon(Icons.drag_indicator), findsNWidgets(2));
    });

    testWidgets('折叠：会话行消失，键（cwd 数组）写进 settings.json，重启后仍然收起', (tester) async {
      final store = SettingsStore(persist: false);
      await tester.pumpWidget(wrap(SessionListScreen(sessions: four(), store: store)));
      await tester.pumpAndSettle();
      await pickGrouping(tester);

      await tester.tap(find.byKey(const Key('session-group-/w/alpha')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('session-a1')), findsNothing);
      expect(find.byKey(const Key('session-b1')), findsOneWidget, reason: '别的组不受影响');
      // 落盘的是 cwd 数组，不是下标、不是标题。
      expect(store.stringListOf(SettingsKeys.sessionsCollapsedGroups), <String>['/w/alpha']);
      expect(store.value(SettingsKeys.sessionsCollapsedGroups), '["/w/alpha"]');

      // 「重启」：同一份 store 新建一个页面，读回折叠状态。
      await tester.pumpWidget(wrap(const SizedBox.shrink()));
      await tester.pumpWidget(wrap(SessionListScreen(sessions: four(), store: store)));
      await tester.pumpAndSettle();
      await pickGrouping(tester);

      expect(find.byKey(const Key('session-a1')), findsNothing, reason: '折叠状态重启后保持');
      expect(find.byKey(const Key('session-b1')), findsOneWidget);

      // 再点开：从数组里移除，落盘也同步。
      await tester.tap(find.byKey(const Key('session-group-/w/alpha')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('session-a1')), findsOneWidget);
      expect(store.stringListOf(SettingsKeys.sessionsCollapsedGroups), isEmpty);
      expect(store.value(SettingsKeys.sessionsCollapsedGroups), '[]');
    });

    testWidgets('没有 store：折叠照样生效，只是这次不保存', (tester) async {
      await tester.pumpWidget(wrap(SessionListScreen(sessions: four())));
      await pickGrouping(tester);
      await tester.tap(find.byKey(const Key('session-group-/w/alpha')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('session-a1')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('360×640：四组 + 四个组头不溢出', (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(wrap(SessionListScreen(sessions: four())));
      await pickGrouping(tester);

      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('session-group-/w/beta')), findsOneWidget);
      expect(find.byKey(const Key('session-n1')), findsOneWidget);
    });
  });

  group('归档筛选菜单', () {
    Widget wrap(Widget child) => MaterialApp(home: child);

    testWidgets('三项已启用，旧的「由桌面端维护」禁用文案已删除', (tester) async {
      await tester.pumpWidget(wrap(SessionListScreen(sessions: [s('s1', '重构渲染器')])));

      await tester.tap(find.byKey(const Key('workspace-view-options')));
      await tester.pumpAndSettle();

      expect(find.text('归档'), findsOneWidget);
      expect(find.text('归档状态由桌面端维护，手机端不显示'), findsNothing);

      for (final label in <String>['全部', '仅未归档', '仅归档']) {
        expect(find.text(label), findsOneWidget, reason: label);
        final item = tester.widget<PopupMenuItem<String>>(
          find.ancestor(of: find.text(label), matching: find.byType(PopupMenuItem<String>)).first,
        );
        expect(item.enabled, isTrue, reason: '$label 必须可用');
      }
    });
  });
}

/// 空文件系统：只让「沙箱文件」页能打开（不关心它读到什么）。
class _EmptyFs extends SandboxFsClient {
  @override
  Future<SandboxListing> list(SandboxRoot root, String path) async {
    return SandboxListing(path: path, entries: const <SandboxFsEntry>[]);
  }
}
