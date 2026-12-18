// SPDX-License-Identifier: AGPL-3.0-only
/// 右侧栏（`sidebar.right`）的契约。
///
/// 这一组用例钉的是五件事：
///
///   1. **列宽**：`RightbarMetrics.widthFor` 与上游
///      `dsh-client-ui-layout/lib/client.js` 的 `computeColumns` 逐分支一致
///      （1280 → 576、900 → 0、1600 → 720），"放不下就不建列"也是上游行为；
///   2. **宽屏**：1280 时真的多出第三列，宽度等于常量，内容是"tab 条 + 当前 tab"；
///   3. **窄屏**：聊天页顶部按钮打开整页面板，返回键回来，面板打开时输入框不可见；
///      没有 tab 时按钮禁用并说明原因；
///   4. **空态**：没有 tab 时宽屏**没有**空列；导出里的空壳条目也不占 tab 位；
///   5. **真导出的 IR**：`sidebar-browser` 那条 tab 的工具栏与网页视图能渲染出来，
///      网页视图开关两种状态各一条（`t:'iframe'` + 零 WebView 占位 / `t:'webview'`
///      交给 PlatformView）。夹具是 `node` 侧 `exportSlots` + `mergeSlotsInto`
///      产出的真 IR，不是手写的。
library right_sidebar_test;

import 'dart:convert';
import 'dart:io';

import 'package:dsh_native/chat_screen.dart';
import 'package:dsh_native/client.dart';
import 'package:dsh_native/dsh_tokens.dart';
import 'package:dsh_native/main.dart';
import 'package:dsh_native/plugin_manager.dart';
import 'package:dsh_native/right_sidebar.dart';
import 'package:dsh_native/renderer.dart';
import 'package:dsh_native/session.dart';
import 'package:dsh_native/session_list.dart';
import 'package:dsh_native/session_repository.dart';
import 'package:dsh_native/slots.dart';
import 'package:dsh_native/unix_bridge.dart';
import 'package:dsh_native/webview_gate.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 一个 tab 的正文：一段可辨认的文字，测试靠它断言"切到了哪一条"。
Map<String, dynamic> bodyNode(int i) => {
      'id': 'body$i',
      't': 'box',
      'layout': {'display': 'flex', 'flexDirection': 'column'},
      'children': [
        {'id': 'bodyText$i', 't': 'text', 'text': '正文 $i'},
      ],
    };

Map<String, dynamic> titleNode(int i) => {
      'id': 'title$i',
      't': 'box',
      'children': [
        {'id': 'titleText$i', 't': 'text', 'text': '标签 $i'},
      ],
    };

/// 两条 tab 的 bundle（正文 + 同序标题）。
SlotBundle twoTabs({bool withTitles = true}) => SlotBundle.fromJson({
      'plugin': 'runtime',
      'slots': {
        'sidebar.right.pane.tab': [bodyNode(0), bodyNode(1)],
        if (withTitles) 'sidebar.right.pane.tab.title': [titleNode(0), titleNode(1)],
      },
    });

SlotBundle emptyBundle() => SlotBundle.fromJson({'plugin': 'runtime', 'slots': const {}});

class _StaticSource implements SessionSource {
  _StaticSource(this.rows);
  final List<SessionSummary> rows;

  @override
  Future<List<SessionSummary>> list() async => rows;

  @override
  Future<SessionSummary?> create() async => null;
}

/// 面板的单体挂载：给足宽高，免得 IR 里的 `flexGrow` 在无界约束里报错。
Widget panelHost(Widget panel) => MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(width: 900, height: 700, child: panel),
        ),
      ),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('RightbarMetrics：上游 computeColumns 的移植', () {
    test('1280 视口：45% 偏好被中栏最小 400 收住 → 576', () {
      // available = 1280 - 280 - 400 = 600；preference = 1280*0.45 = 576；
      // clamp(576, 300, 896) = 576；min(600, 576) = 576。
      expect(RightbarMetrics.widthFor(1280), 576);
    });

    test('1600 视口：偏好 720 没有触到任何上限', () {
      // available = 1600 - 280 - 400 = 920；preference = 720；min(920, 720) = 720。
      expect(RightbarMetrics.widthFor(1600), 720);
    });

    test('900 视口：中栏留不够 400，右栏宽度是 0（不建列）', () {
      // available = 900 - 280 - 400 = 220 < 300 → 0，与上游 `data-rightbar-collapsed` 同义。
      expect(RightbarMetrics.widthFor(900), 0);
    });

    test('1024 视口：按剩余空间收窄到 344，不是按偏好 461', () {
      // available = 1024 - 280 - 400 = 344；preference = 460.8 → 461；
      // min(344, 461) = 344。
      expect(RightbarMetrics.widthFor(1024), 344);
    });

    test('侧栏收起成 56：传 sidebar=0 才会用 collapsedWidth（56）', () {
      // 传 0 = 收起态（上游 `computeColumns` 的 `collapsedWidth` 默认 56）：
      // 1280 时 available = 1280 - 56 - 400 = 824；min(824, 576) = 576。
      expect(RightbarMetrics.widthFor(1280, sidebar: 0), 576);
      // 900 收起后：available = 444，偏好 405，min(444, 405) = 405。
      expect(RightbarMetrics.widthFor(900, sidebar: 0), 405);
      // 反过来，把 56 当"展开宽度"传进去会被上游的 [264,420] 夹到 264：
      // available = 900 - 264 - 400 = 236 < 300 → 0。这是上游行为，不是笔误。
      expect(RightbarMetrics.widthFor(900, sidebar: DshTokens.sidebarRail), 0);
    });

    test('显式偏好被夹到 [300, viewport*0.7]', () {
      expect(RightbarMetrics.widthFor(1600, preference: 100), 300, reason: '低于 300 抬到 300');
      expect(RightbarMetrics.widthFor(1600, preference: 1500), 920,
          reason: '上限先被 viewport*0.7=1120 夹，再被 available=920 夹');
    });
  });

  group('宽屏（≥900）', () {
    Future<void> pumpWide(WidgetTester tester, SlotBundle? bundle, {Size size = const Size(1280, 800)}) async {
      tester.binding.window.physicalSizeTestValue = size;
      tester.binding.window.devicePixelRatioTestValue = 1;
      addTearDown(tester.binding.window.clearPhysicalSizeTestValue);
      await tester.pumpWidget(MaterialApp(
        home: HomeShell(
          boot: BootData(plugins: PluginRegistry.empty()),
          host: ValueNotifier<UnixHarnessBridge?>(null),
          slots: ValueNotifier<SlotBundle?>(bundle),
          dark: false,
          onDarkChanged: (_) {},
          sessionSource: _StaticSource([
            SessionSummary(id: 'blank-1', title: '新会话', updatedAt: DateTime.now(), blank: true),
          ]),
        ),
      ));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
    }

    testWidgets('1280：出现第三列，宽度等于常量（576）', (tester) async {
      await pumpWide(tester, twoTabs());
      final column = find.byKey(const Key('right-column'));
      expect(column, findsOneWidget, reason: '有 tab 就必须有右列');
      expect(tester.getSize(column).width, 576);
      expect(find.byKey(const Key('right-panel-strip')), findsOneWidget);
      expect(find.text('正文 0'), findsOneWidget, reason: '默认选中第一条 tab');
    });

    testWidgets('宽屏不再给"打开面板"的按钮（右栏已经可见）', (tester) async {
      await pumpWide(tester, twoTabs());
      expect(find.byKey(const Key('open-right-panel')), findsNothing);
    });

    testWidgets('没有 tab：宽屏没有空列', (tester) async {
      await pumpWide(tester, emptyBundle());
      expect(find.byKey(const Key('right-column')), findsNothing);
      expect(find.byType(ChatScreen), findsOneWidget, reason: '中栏照旧是会话');
    });

    testWidgets('切 tab：渲染的是另一棵子树', (tester) async {
      await pumpWide(tester, twoTabs());
      expect(find.text('正文 0'), findsOneWidget);
      expect(find.text('正文 1'), findsNothing);
      await tester.tap(find.byKey(const Key('right-tab-1')));
      await tester.pump();
      expect(find.text('正文 1'), findsOneWidget);
      expect(find.text('正文 0'), findsNothing);
    });

    testWidgets('关 tab：本地状态，关掉后不再出现，选择落到邻居', (tester) async {
      await pumpWide(tester, twoTabs());
      expect(find.text('标签 0'), findsOneWidget);
      // 关掉当前选中的第 0 条（关闭键只在选中/hover 时可见，这里它是可见的）。
      await tester.tap(find.byKey(const Key('right-tab-close-0')));
      await tester.pump();
      expect(find.byKey(const Key('right-tab-0')), findsNothing);
      expect(find.text('正文 1'), findsOneWidget, reason: '关掉选中项后落到剩下的那条');
      // 只剩一条时再关 → 面板进入空态（列还在，因为列的存在由 bundle 决定）。
      await tester.tap(find.byKey(const Key('right-tab-close-1')));
      await tester.pump();
      expect(find.byKey(const Key('right-panel-empty')), findsOneWidget);
    });

    testWidgets('900 宽：放不下右栏就不建列，改由聊天页顶部按钮进入', (tester) async {
      await pumpWide(tester, twoTabs(), size: const Size(900, 800));
      expect(find.byKey(const Key('right-column')), findsNothing);
      expect(find.byKey(const Key('open-right-panel')), findsOneWidget, reason: '窄形态的入口必须还在');
    });
  });

  group('窄屏（<900）', () {
    Future<void> pumpPhone(WidgetTester tester, SlotBundle? bundle) async {
      tester.binding.window.physicalSizeTestValue = const Size(400, 800);
      tester.binding.window.devicePixelRatioTestValue = 1;
      addTearDown(tester.binding.window.clearPhysicalSizeTestValue);
      await tester.pumpWidget(MaterialApp(
        home: ChatScreen(
          store: SessionStore(),
          client: MockDshClient(),
          title: '新会话',
          slots: bundle,
        ),
      ));
      await tester.pump();
    }

    testWidgets('按钮打开整页面板，输入框随之不可见', (tester) async {
      await pumpPhone(tester, twoTabs());
      expect(find.byKey(const Key('composer-input')), findsOneWidget);
      final button = tester.widget<IconButton>(find.byKey(const Key('open-right-panel')));
      expect(button.onPressed, isNotNull);
      await tester.tap(find.byKey(const Key('open-right-panel')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('right-panel-screen')), findsOneWidget);
      expect(find.text('正文 0'), findsOneWidget);
      expect(find.byKey(const Key('composer-input')), findsNothing,
          reason: '整页覆盖，输入框不该还留在下面可见');
    });

    testWidgets('返回键回到对话页', (tester) async {
      await pumpPhone(tester, twoTabs());
      await tester.tap(find.byKey(const Key('open-right-panel')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('right-panel-back')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('right-panel-screen')), findsNothing);
      expect(find.byKey(const Key('composer-input')), findsOneWidget);
    });

    testWidgets('没有 tab：按钮禁用，提示「当前没有可显示的面板」', (tester) async {
      await pumpPhone(tester, emptyBundle());
      final button = tester.widget<IconButton>(find.byKey(const Key('open-right-panel')));
      expect(button.onPressed, isNull);
      expect(button.tooltip, RightPanelTabs.emptyHint);
    });
  });

  group('tab 列表的取法', () {
    test('空壳条目（{id:root,t:box}）不占 tab 位', () {
      final b = SlotBundle.fromJson({
        'plugin': 'runtime',
        'slots': {
          'sidebar.right.pane.tab': [
            {'id': 'root', 't': 'box'},
            bodyNode(1),
          ],
          'sidebar.right.pane.tab.title': [
            {'id': 'root', 't': 'box'},
            titleNode(1),
          ],
        },
      });
      final tabs = RightPanelTabs.of(b);
      expect(tabs.length, 1);
      expect(tabs.first.index, 1, reason: '序号保留原下标，标题才对得上');
      expect(tabs.first.label, '标签 1');
    });

    test('没有标题座位时退回正文第一段文字', () {
      final tabs = RightPanelTabs.of(twoTabs(withTitles: false));
      expect(tabs.length, 2);
      expect(tabs[0].label, '正文 0');
    });

    test('标题数量比正文少：多出来的按正文兜底，不越界', () {
      final b = SlotBundle.fromJson({
        'plugin': 'runtime',
        'slots': {
          'sidebar.right.pane.tab': [bodyNode(0), bodyNode(1)],
          'sidebar.right.pane.tab.title': [titleNode(0)],
        },
      });
      final tabs = RightPanelTabs.of(b);
      expect(tabs.length, 2);
      expect(tabs[0].label, '标签 0');
      expect(tabs[1].label, '正文 1');
    });

    test('bundle 为 null / 空 slots 都是空列表，不抛', () {
      expect(RightPanelTabs.of(null), isEmpty);
      expect(RightPanelTabs.of(emptyBundle()), isEmpty);
    });
  });

  group('真导出 IR：sidebar-browser（网页视图关）', () {
    setUp(resetWebviewGate);
    tearDown(resetWebviewGate);

    late SlotBundle bundle;
    setUpAll(() {
      final raw = File('test/fixtures/sidebar_right.json').readAsStringSync();
      bundle = SlotBundle.fromString(raw);
    });

    test('夹具来自真导出：7 条 pane.tab / 7 条 title，其中 4 条有正文', () {
      final j = jsonDecode(File('test/fixtures/sidebar_right.json').readAsStringSync()) as Map<String, dynamic>;
      final slots = j['slots'] as Map<String, dynamic>;
      expect((slots['sidebar.right.pane.tab'] as List).length, 7);
      expect((slots['sidebar.right.pane.tab.title'] as List).length, 7);
      final tabs = RightPanelTabs.of(bundle);
      expect(tabs.length, 4, reason: '3 条没有正文的条目（含 olTFqa_root 那条）不占位');
      expect(tabs.map((t) => t.label).toList(),
          ['正在读取计划…', '任务详情', 'example.com', '这个会话没有工作区目录。']);
    });

    testWidgets('真 IR 在 1280 三栏里逐条切 tab 都不溢出', (tester) async {
      // 真导出的浏览器 tab 在 576 宽的列里最容易溢出（工具栏里 5 个 28 宽的图标 +
      // 地址栏 + 关闭键）。这条把"宽度常量"和"真内容"放在一起跑一遍。
      tester.binding.window.physicalSizeTestValue = const Size(1280, 800);
      tester.binding.window.devicePixelRatioTestValue = 1;
      addTearDown(tester.binding.window.clearPhysicalSizeTestValue);
      await tester.pumpWidget(MaterialApp(
        home: HomeShell(
          boot: BootData(plugins: PluginRegistry.empty()),
          host: ValueNotifier<UnixHarnessBridge?>(null),
          slots: ValueNotifier<SlotBundle?>(bundle),
          dark: false,
          onDarkChanged: (_) {},
          sessionSource: _StaticSource([
            SessionSummary(id: 'blank-1', title: '新会话', updatedAt: DateTime.now(), blank: true),
          ]),
        ),
      ));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byKey(const Key('right-column')), findsOneWidget);
      expect(tester.getSize(find.byKey(const Key('right-column'))).width, 576);
      for (final tab in RightPanelTabs.of(bundle)) {
        await tester.tap(find.byKey(Key('right-tab-${tab.index}')));
        await tester.pump();
        expect(tester.takeException(), isNull, reason: 'tab ${tab.index}（${tab.label}）在 576 宽里溢出');
      }
    });

    testWidgets('浏览器那条 tab：工具栏（地址栏）与零 WebView 占位都渲染出来', (tester) async {
      await tester.pumpWidget(panelHost(RightSidebarPanel(bundle: bundle)));
      await tester.pump();
      // 第 2 条 tab 就是浏览器（导出顺序：plan / schedule / sidebar-browser / files）
      await tester.tap(find.byKey(const Key('right-tab-2')));
      await tester.pump();

      // 工具栏：地址栏输入框带着上流地址与占位文案（SB_kFW_address）。
      final fields = tester.widgetList<TextField>(find.byType(TextField)).toList();
      final address = fields.firstWhere(
        (f) => f.decoration?.hintText == '输入 HTTP(S) 地址',
        orElse: () => throw StateError('没找到浏览器地址栏：${fields.map((f) => f.decoration?.hintText).toList()}'),
      );
      expect(address.controller?.text, 'https://example.com/');

      // 工具栏的按钮（后退/前进/刷新/在系统浏览器中打开）都是 28×28 的图标键：
      // 开关关着时导出的是 `t:'iframe'` + `frameError:zero_webview`，落到占位块。
      expect(find.textContaining('零 WebView 策略'), findsOneWidget);
      expect(find.textContaining('来源：example.com'), findsOneWidget);
      expect(find.byKey(const Key('ir-iframe-placeholder-n162')), findsOneWidget);
    });
  });

  group('真导出 IR：sidebar-browser（网页视图开）', () {
    setUp(resetWebviewGate);
    tearDown(resetWebviewGate);

    late SlotBundle bundle;
    setUpAll(() {
      bundle = SlotBundle.fromString(File('test/fixtures/sidebar_right_webview.json').readAsStringSync());
    });

    testWidgets('`t:webview` 交给 PlatformView，带 url / 稳定 viewId', (tester) async {
      final requests = <WebviewRequest>[];
      await tester.pumpWidget(panelHost(RightSidebarPanel(
        bundle: bundle,
        webviewAllowed: true,
        webviewBuilder: (req) {
          requests.add(req);
          return const SizedBox(key: Key('fake-webview'), width: 10, height: 10);
        },
      )));
      await tester.pump();
      await tester.tap(find.byKey(const Key('right-tab-2')));
      await tester.pump();

      expect(find.byKey(const Key('fake-webview')), findsOneWidget);
      expect(requests.single.url, 'https://example.com/');
      // viewId 来自导出时的结构桥（`n156/0`），不是节点 id —— 导航重建也不换 WebView。
      expect(requests.single.viewId, isNotEmpty);
      expect(find.textContaining('零 WebView 策略'), findsNothing);
    });

    testWidgets('闸门关掉时同一份 IR 不建实例，只画「已关闭」', (tester) async {
      await tester.pumpWidget(panelHost(RightSidebarPanel(
        bundle: bundle,
        webviewAllowed: false,
        webviewBuilder: (req) => const SizedBox(key: Key('fake-webview')),
      )));
      await tester.pump();
      await tester.tap(find.byKey(const Key('right-tab-2')));
      await tester.pump();
      expect(find.byKey(const Key('fake-webview')), findsNothing);
      expect(find.text('网页视图已关闭'), findsOneWidget);
    });
  });
}
