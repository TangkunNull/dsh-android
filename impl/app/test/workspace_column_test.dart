/// 工作台列（终端 + 状态）的默认状态与开关。
///
/// 用户原话：「新对话的右边工作区不要默认开启默认就收回去」，以及「主界面右边
/// 打不开」—— 后者是因为宽屏下那颗键原来调的是底部抽屉（在 ≥720 的宽屏是 no-op），
/// 根本没接右边的列。
///
/// 这一组钉死三件事：
///   1. **默认收起**：新对话一进来右边不占位（没有 340 的列）；
///   2. **宽屏点一下开、再点一下收**：列宽 340 + 左侧 hairline，按钮有选中底；
///   3. **窄屏（<720）仍走底部抽屉**：那里放不下一列 340。
library workspace_column_test;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dsh_native/chat_screen.dart';
import 'package:dsh_native/client.dart';
import 'package:dsh_native/harness_client.dart';
import 'package:dsh_native/session.dart';

/// 只回 ok 的假桥：终端会尝试 `pty.open`，失败也只是面板里一句提示。
class _FakeBridge implements HarnessBridge {
  final List<Map<String, dynamic>> requests = <Map<String, dynamic>>[];

  @override
  Stream<Map<String, dynamic>> get events => const Stream.empty();

  @override
  void send(Map<String, dynamic> command) {}

  @override
  Future<Map<String, dynamic>> request(
    Map<String, dynamic> command, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    requests.add(Map<String, dynamic>.of(command));
    return <String, dynamic>{'t': 'ok', 'v': null};
  }

  @override
  void dispose() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpChat(
    WidgetTester tester,
    Size size, {
    HarnessBridge? bridge,
    String? sessionId,
  }) async {
    tester.binding.window.physicalSizeTestValue = size;
    tester.binding.window.devicePixelRatioTestValue = 1;
    addTearDown(tester.binding.window.clearPhysicalSizeTestValue);
    addTearDown(tester.binding.window.clearDevicePixelRatioTestValue);
    final store = SessionStore();
    final client = MockDshClient();
    addTearDown(store.dispose);
    addTearDown(client.dispose);
    await tester.pumpWidget(MaterialApp(
      home: ChatScreen(
        store: store,
        client: client,
        title: '新会话',
        bridge: bridge,
        sessionId: sessionId,
      ),
    ));
    await tester.pump();
  }

  testWidgets('宽屏（≥720）：默认收起，右边没有 340 的列', (tester) async {
    await pumpChat(tester, const Size(900, 700), bridge: _FakeBridge());
    expect(find.byKey(const Key('workspace-column')), findsNothing);
    expect(find.byKey(const Key('open-workspace')), findsOneWidget);
    // 收起态：按钮没有选中底。
    final toggle = tester.widget<Container>(find.byKey(const Key('open-workspace-toggle')));
    expect(toggle.decoration, isNull);
    // 没有列 → 对话区占满，输入框照常可用。
    expect(find.byKey(const Key('composer-input')), findsOneWidget);
  });

  testWidgets('宽屏：点一下展开 340 宽的列，再点一下收起', (tester) async {
    await pumpChat(tester, const Size(900, 700), bridge: _FakeBridge());

    await tester.tap(find.byKey(const Key('open-workspace')));
    await tester.pump();
    final column = find.byKey(const Key('workspace-column'));
    expect(column, findsOneWidget);
    expect(tester.getSize(column).width, workspaceColumnWidth);
    // 按钮亮起（选中底）：再点一次就是收起。
    expect(
      tester.widget<Container>(find.byKey(const Key('open-workspace-toggle'))).decoration,
      isNotNull,
    );
    expect(find.text('工作台'), findsOneWidget, reason: '列头');
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('open-workspace')));
    await tester.pump();
    expect(find.byKey(const Key('workspace-column')), findsNothing);
    expect(
      tester.widget<Container>(find.byKey(const Key('open-workspace-toggle'))).decoration,
      isNull,
    );
  });

  testWidgets('每个新会话实例都从收起开始（切会话不带着上一个的开合状态）', (tester) async {
    final bridge = _FakeBridge();
    await pumpChat(tester, const Size(900, 700), bridge: bridge, sessionId: 's1');
    await tester.tap(find.byKey(const Key('open-workspace')));
    await tester.pump();
    expect(find.byKey(const Key('workspace-column')), findsOneWidget);

    // 换一条会话（同一个 ChatScreen 实例换了 sessionId）。
    await pumpChat(tester, const Size(900, 700), bridge: bridge, sessionId: 's2');
    expect(find.byKey(const Key('workspace-column')), findsNothing);
  });

  testWidgets('窄屏（<720）：那颗键仍然拉底部抽屉，不建列', (tester) async {
    await pumpChat(tester, const Size(400, 800), bridge: _FakeBridge());

    await tester.tap(find.byKey(const Key('open-workspace')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('workspace-column')), findsNothing);
    expect(find.byKey(const Key('workspace-close')), findsOneWidget, reason: '底部抽屉里的面板');
  });

  testWidgets('没有 bridge（桌面 / 测试）时不显示工作台入口', (tester) async {
    await pumpChat(tester, const Size(900, 700));
    expect(find.byKey(const Key('open-workspace')), findsNothing);
    expect(find.byKey(const Key('workspace-column')), findsNothing);
  });
}
