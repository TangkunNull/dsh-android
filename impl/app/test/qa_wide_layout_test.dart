/// QA 独立验证：改动 `main.dart` 的自动进入逻辑之后，宽屏（≥900）三栏路径有没有被带坏。
///
/// 关注点：
///   * 宽屏下自动进入要靠 `_selected` 落到中栏，而不是压栈；
///   * 没有后端时 `_BlankConversation` 仍要出现在中栏（不然中栏是空白）；
///   * 收起成 rail 之后，中栏的会话不能丢。
library qa_wide_layout;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dsh_native/chat_screen.dart';
import 'package:dsh_native/main.dart';
import 'package:dsh_native/plugin_manager.dart';
import 'package:dsh_native/session_list.dart';
import 'package:dsh_native/session_repository.dart';
import 'package:dsh_native/unix_bridge.dart';

class _StaticSource implements SessionSource {
  _StaticSource(this.rows);
  final List<SessionSummary> rows;

  @override
  Future<List<SessionSummary>> list() async => rows;

  @override
  Future<SessionSummary?> create() async => null;
}

/// 空白页直发要用：`create()` 真的给出一个新会话。
///
/// 默认 `enabled = false`：启动的自动进入会先尝试 `create()`，那时返回 null 才
/// 能停在没有选中会话的空白页上（不然自动进入会直接建出一个会话）。
class _CreatingSource implements SessionSource {
  bool enabled = false;

  @override
  Future<List<SessionSummary>> list() async => const [];

  @override
  Future<SessionSummary?> create() async => enabled
      ? SessionSummary(
          id: 's-new',
          title: '新会话',
          updatedAt: DateTime.now(),
          blank: true,
        )
      : null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpWide(WidgetTester tester, SessionSource source) async {
    tester.binding.window.physicalSizeTestValue = const Size(1180, 820);
    tester.binding.window.devicePixelRatioTestValue = 1;
    addTearDown(tester.binding.window.clearPhysicalSizeTestValue);

    await tester.pumpWidget(MaterialApp(
      home: HomeShell(
        boot: BootData(plugins: PluginRegistry.empty()),
        host: ValueNotifier<UnixHarnessBridge?>(null),
        dark: false,
        onDarkChanged: (_) {},
        sessionSource: source,
      ),
    ));
    await tester.pump(); // list() 落地
    await tester.pump(); // 自动进入
    await tester.pump(const Duration(milliseconds: 50));
  }

  Future<void> pumpWideFrames(WidgetTester tester, {int frames = 60}) async {
    // 60 × 5ms 足够让 MockDshClient 的流式输出跑完（每字符 10ms）并停在审批
    // 等待上（那时没有 pending timer，测试收尾不会报「A Timer is still pending」）。
    for (var i = 0; i < frames; i++) {
      await tester.pump(const Duration(milliseconds: 5));
    }
  }

  testWidgets('宽屏：自动进入把会话放进中栏，不是压栈', (tester) async {
    final blank = SessionSummary(
      id: 'blank-1',
      title: '新会话',
      updatedAt: DateTime.now(),
      blank: true,
    );
    await pumpWide(tester, _StaticSource([blank]));

    expect(find.byType(ChatScreen), findsOneWidget, reason: '中栏应该是会话');
    expect(find.text('探索未至之境'), findsOneWidget);
    // 侧栏还在（宽屏是常驻左栏，不是压栈后的新页面）
    expect(find.byKey(const Key('sidebar-collapse')), findsOneWidget);
    expect(find.byKey(const Key('session-list')), findsOneWidget);
    print('[qa] wide auto-enter ok');
  });

  testWidgets('宽屏 + 没有后端：中栏仍是 _BlankConversation 的文案', (tester) async {
    await pumpWide(tester, const EmptySessionSource());

    expect(find.byType(ChatScreen), findsNothing);
    expect(find.text('探索未至之境'), findsOneWidget,
        reason: '没有可选会话时中栏是新会话 hero，不能是空白');
    expect(find.text('暂无会话'), findsOneWidget);
  });

  testWidgets('宽屏：收起成 rail 之后会话不丢', (tester) async {
    final blank = SessionSummary(
      id: 'blank-1',
      title: '新会话',
      updatedAt: DateTime.now(),
      blank: true,
    );
    await pumpWide(tester, _StaticSource([blank]));

    await tester.tap(find.byKey(const Key('sidebar-collapse')));
    await tester.pump();

    expect(find.byKey(const Key('rail-expand')), findsOneWidget);
    expect(find.byType(ChatScreen), findsOneWidget,
        reason: '收起侧栏不该把中栏的会话换成空态');
  });

  testWidgets('宽屏空白页发送：建会话并把输入带过去自动发出（只发一次）', (tester) async {
    final source = _CreatingSource();
    await pumpWide(tester, source);
    expect(find.byType(ChatScreen), findsNothing);
    expect(find.text('探索未至之境'), findsOneWidget);

    source.enabled = true;
    await tester.enterText(find.byKey(const Key('composer-input')), '建一个插件');
    await tester.tap(find.byKey(const Key('send-button')));
    await tester.pump(); // _submit → _newChat 异步建会话
    await tester.pump(); // _openChat 落 _selected，build 把草稿递给新 ChatScreen
    await tester.pump(); // ChatScreen postFrame 自动发送
    await tester.pump();
    await pumpWideFrames(tester);

    expect(find.byType(ChatScreen), findsOneWidget, reason: '应进入新会话');
    expect(find.text('建一个插件'), findsOneWidget, reason: '输入要随新会话带上并自动发出');
    expect(find.text('探索未至之境'), findsNothing, reason: '已有消息后不再是 hero');
  });
}
