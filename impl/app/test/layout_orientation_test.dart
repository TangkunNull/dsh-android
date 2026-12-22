/// 方向/宽度感知布局：横屏与平板竖屏（三栏常驻侧栏，可收起）、手机竖屏（展开
/// 侧边栏按钮 + 抽屉）与
/// 对话页三点菜单（归档 / 恢复 / 新建会话 / 设置）。
library layout_orientation_test;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dsh_native/archive_store.dart';
import 'package:dsh_native/chat_screen.dart';
import 'package:dsh_native/client.dart';
import 'package:dsh_native/dsh_icons.dart';
import 'package:dsh_native/harness_client.dart';
import 'package:dsh_native/main.dart';
import 'package:dsh_native/plugin_manager.dart';
import 'package:dsh_native/session.dart';
import 'package:dsh_native/session_list.dart';
import 'package:dsh_native/session_repository.dart';
import 'package:dsh_native/unix_bridge.dart';

/// 只记账 + 维护一份归档集合的假桥（与 archive_test.dart 同一套契约）。
class _FakeArchiveBridge implements HarnessBridge {
  final List<Map<String, dynamic>> requests = <Map<String, dynamic>>[];
  List<String> archived = <String>[];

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
    requests.add(Map<String, dynamic>.of(command));
    if (command['t'] == 'workspace-state') {
      return <String, dynamic>{
        't': 'workspace-state',
        'v': <String, dynamic>{
          'archivedSessionIds': List<String>.of(archived),
          'pinnedSessionIds': const <String>[],
        },
      };
    }
    if (command['t'] == 'rpc') {
      final method = command['method'] as String?;
      final args = (command['args'] as Map?)?.cast<String, dynamic>() ?? const {};
      final request = (args['request'] as Map?)?.cast<String, dynamic>() ?? const {};
      final id = request['sessionId'] as String?;
      if (method == 'archiveSession' && id != null && !archived.contains(id)) {
        archived = <String>[...archived, id];
      } else if (method == 'unarchiveSession' && id != null) {
        archived = archived.where((x) => x != id).toList();
      }
      return <String, dynamic>{
        't': 'rpc',
        'ns': 'workspace',
        'method': method,
        'v': <String, dynamic>{'archivedSessionIds': List<String>.of(archived)},
      };
    }
    return <String, dynamic>{'t': 'ok', 'v': null};
  }
}

class _StaticSource implements SessionSource {
  _StaticSource(this.rows);
  final List<SessionSummary> rows;

  @override
  Future<List<SessionSummary>> list() async => rows;

  @override
  Future<SessionSummary?> create() async => null;
}

SessionSummary _s(String id, String title, {bool blank = false, bool running = false}) =>
    SessionSummary(
      id: id,
      title: title,
      updatedAt: DateTime(2026, 4, 25, 12),
      blank: blank,
      running: running,
    );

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
  ArchiveStore? archive,
}) async {
  _setSurface(tester, size);
  await tester.pumpWidget(MaterialApp(
    home: HomeShell(
      boot: BootData(plugins: PluginRegistry.empty()),
      host: ValueNotifier<UnixHarnessBridge?>(null),
      dark: false,
      onDarkChanged: (_) {},
      sessionSource: source,
      archiveStore: archive,
    ),
  ));
  await tester.pump(); // list() 落地
  await tester.pump(); // 自动进入
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('横屏：左侧栏常驻', () {
    testWidgets('800×400：侧栏可见（默认展开不是 rail）、无 overflow、有三点按钮', (tester) async {
      await _pumpShell(tester, const Size(800, 400), _StaticSource([_s('b1', '新会话', blank: true)]));

      expect(find.byKey(const Key('session-list')), findsOneWidget, reason: '横屏左侧栏常驻');
      expect(find.byKey(const Key('sidebar-collapse')), findsOneWidget, reason: '默认展开，不是 rail');
      expect(find.byKey(const Key('rail-expand')), findsNothing);
      expect(find.byType(ChatScreen), findsOneWidget);
      expect(find.byKey(const Key('chat-more')), findsOneWidget);
      expect(find.byKey(const Key('open-sidebar')), findsNothing, reason: '宽屏不再给左上角展开入口');
      expect(tester.takeException(), isNull, reason: '800×400 不能 overflow');
    });

    testWidgets('732×412：同样走三栏，不 overflow', (tester) async {
      await _pumpShell(tester, const Size(732, 412), _StaticSource([_s('b1', '新会话', blank: true)]));

      expect(find.byKey(const Key('session-list')), findsOneWidget);
      expect(find.byKey(const Key('chat-more')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('1280×800：宽屏不显示左上展开按钮，三点按钮仍在', (tester) async {
      await _pumpShell(tester, const Size(1280, 800), _StaticSource([_s('b1', '新会话', blank: true)]));

      expect(find.byKey(const Key('session-list')), findsOneWidget);
      expect(find.byKey(const Key('open-sidebar')), findsNothing);
      expect(find.byKey(const Key('chat-more')), findsOneWidget);
    });
  });

  group('平板竖屏（宽 ≥ 600）：侧栏常驻 + 可收起', () {
    testWidgets('800×1280：左侧栏可见（不是抽屉），有收起键，不显示 open-sidebar', (tester) async {
      await _pumpShell(tester, const Size(800, 1280), _StaticSource([_s('b1', '新会话', blank: true)]));

      expect(find.byKey(const Key('session-list')), findsOneWidget, reason: '平板竖屏左侧栏常驻');
      expect(find.byKey(const Key('sidebar-collapse')), findsOneWidget, reason: '有收起键');
      expect(find.byKey(const Key('open-sidebar')), findsNothing, reason: '侧栏已在场，不给展开入口');
      expect(find.byType(ChatScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('600×960（最窄的平板竖屏）：同样三栏、可收起成 rail 再展开', (tester) async {
      await _pumpShell(tester, const Size(600, 960), _StaticSource([_s('b1', '新会话', blank: true)]));

      expect(find.byKey(const Key('session-list')), findsOneWidget);
      expect(find.byKey(const Key('open-sidebar')), findsNothing);

      // 收起键 → rail。
      await tester.tap(find.byKey(const Key('sidebar-collapse')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('rail-expand')), findsOneWidget);
      expect(find.byKey(const Key('session-list')), findsNothing);
      expect(find.byType(ChatScreen), findsOneWidget, reason: '收起侧栏不影响中栏会话');

      // rail 再展开回侧栏。
      await tester.tap(find.byKey(const Key('rail-expand')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('session-list')), findsOneWidget);
      expect(find.byKey(const Key('sidebar-collapse')), findsOneWidget);
    });
  });

  group('手机竖屏（宽 < 600）：展开侧边栏按钮 → 抽屉', () {
    testWidgets('360×800：没有常驻侧栏；对话页有展开侧边栏按钮与三点按钮；点它显示侧栏', (tester) async {
      await _pumpShell(tester, const Size(360, 800), _StaticSource([
        _s('b1', '新会话', blank: true),
        _s('s2', '另一个会话'),
      ]));

      // 窄屏：对话页是压栈的一页，根列表在下面（offstage），屏幕上没有常驻侧栏。
      expect(find.byType(ChatScreen), findsOneWidget);
      expect(find.byKey(const Key('session-list')), findsNothing);
      final open = find.byKey(const Key('open-sidebar'));
      expect(open, findsOneWidget);
      expect(find.byKey(const Key('chat-more')), findsOneWidget);

      // 按钮是「展开侧边栏」（与侧栏收起键同一枚 glyph、水平镜像），不是「菜单」。
      final button = tester.widget<IconButton>(open);
      final icon = button.icon as DshIcon;
      expect(icon.glyph.name, DshGlyphs.panelLeft.name);
      expect(icon.mirrored, isTrue);
      expect(button.tooltip, '展开侧边栏');

      await tester.tap(open);
      await tester.pumpAndSettle();

      // 方案 B：侧栏从抽屉滑出来，内容就是同一份 SessionListScreen。
      expect(find.byKey(const Key('sidebar-drawer')), findsOneWidget);
      expect(find.byKey(const Key('session-list')), findsOneWidget);
      expect(find.byKey(const Key('session-b1')), findsOneWidget);
      expect(find.byKey(const Key('session-s2')), findsOneWidget);
    });

    testWidgets('抽屉里点另一个会话：切过去、抽屉关闭、栈里不堆第二层', (tester) async {
      await _pumpShell(tester, const Size(360, 800), _StaticSource([
        _s('b1', '新会话', blank: true),
        _s('s2', '另一个会话'),
      ]));

      await tester.tap(find.byKey(const Key('open-sidebar')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('session-s2')));
      await tester.pumpAndSettle();

      expect(find.byType(ChatScreen), findsOneWidget);
      expect(find.text('另一个会话'), findsOneWidget);
      expect(find.byKey(const Key('session-list')), findsNothing, reason: '抽屉已经关闭');
    });

    testWidgets('窄屏返回键仍能回到会话列表（换成展开按钮没有把返回弄丢）', (tester) async {
      await _pumpShell(tester, const Size(360, 800), _StaticSource([_s('b1', '新会话', blank: true)]));
      expect(find.byType(ChatScreen), findsOneWidget);

      // 系统返回（与真机返回键同一条路）。
      await tester.state<NavigatorState>(find.byType(Navigator).first).maybePop();
      await tester.pumpAndSettle();

      expect(find.byType(ChatScreen), findsNothing);
      expect(find.byKey(const Key('session-list')), findsOneWidget);
    });
  });

  group('三点菜单', () {
    testWidgets('菜单条目：归档会话 / 新建会话 / 设置', (tester) async {
      await _pumpShell(tester, const Size(360, 800), _StaticSource([_s('b1', '新会话', blank: true)]));

      await tester.tap(find.byKey(const Key('chat-more')));
      await tester.pumpAndSettle();

      expect(find.text('归档会话'), findsOneWidget);
      expect(find.text('新建会话'), findsOneWidget);
      expect(find.text('设置'), findsOneWidget);
    });

    testWidgets('点归档：发出 archiveSession（带 sessionId），窄屏归档后对话页出栈', (tester) async {
      final bridge = _FakeArchiveBridge();
      final archive = ArchiveStore(bridge);
      await archive.load();

      await _pumpShell(
        tester,
        const Size(360, 800),
        _StaticSource([_s('b1', '新会话', blank: true)]),
        archive: archive,
      );
      bridge.requests.clear();

      await tester.tap(find.byKey(const Key('chat-more')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('chat-archive')));
      await tester.pumpAndSettle();

      // 出栈后列表会刷新并重读基线（workspace-state），这里只看归档那条 rpc。
      final command = bridge.requests.lastWhere((c) => c['t'] == 'rpc');
      expect(command['t'], 'rpc');
      expect(command['ns'], 'workspace');
      expect(command['method'], 'archiveSession');
      expect((command['args'] as Map)['request'], <String, dynamic>{'sessionId': 'b1'});
      expect(archive.isArchived('b1'), isTrue);

      // 归档成功后窄屏对话页自动出栈回列表（默认「仅未归档」下该行已隐藏）。
      expect(find.byType(ChatScreen), findsNothing);
      expect(find.byType(SessionListScreen), findsOneWidget);
      expect(find.byKey(const Key('session-b1')), findsNothing);
    });

    testWidgets('点恢复：发出 unarchiveSession（带 sessionId）', (tester) async {
      final bridge = _FakeArchiveBridge()..archived = <String>['b1'];
      final archive = ArchiveStore(bridge);
      await archive.load();

      await _pumpShell(
        tester,
        const Size(360, 800),
        _StaticSource([_s('b1', '新会话', blank: true)]),
        archive: archive,
      );
      bridge.requests.clear();

      await tester.tap(find.byKey(const Key('chat-more')));
      await tester.pumpAndSettle();
      expect(find.text('恢复会话'), findsOneWidget);
      await tester.tap(find.byKey(const Key('chat-restore')));
      await tester.pumpAndSettle();

      final command = bridge.requests.last;
      expect(command['method'], 'unarchiveSession');
      expect((command['args'] as Map)['request'], <String, dynamic>{'sessionId': 'b1'});
      expect(archive.isArchived('b1'), isFalse);
    });

    testWidgets('运行中会话归档：先确认；取消不发请求，确认带 stopActivity:true', (tester) async {
      final bridge = _FakeArchiveBridge()..archived = <String>[];
      final archive = ArchiveStore(bridge);
      await archive.load();

      await _pumpShell(
        tester,
        const Size(360, 800),
        _StaticSource([_s('r1', '在跑的', running: true)]),
        archive: archive,
      );
      // 没有可复用的空白会话（`create()` 返回 null），停在列表上：点这一行进对话。
      await tester.tap(find.byKey(const Key('session-r1')));
      await tester.pumpAndSettle();
      bridge.requests.clear();

      await tester.tap(find.byKey(const Key('chat-more')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('chat-archive')));
      await tester.pumpAndSettle();
      expect(find.text('该会话正在运行，归档会停止它的任务'), findsOneWidget);
      await tester.tap(find.byKey(const Key('archive-cancel')));
      await tester.pumpAndSettle();
      expect(bridge.requests, isEmpty, reason: '取消不该发任何归档请求');

      await tester.tap(find.byKey(const Key('chat-more')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('chat-archive')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('archive-confirm')));
      await tester.pumpAndSettle();

      final command = bridge.requests.lastWhere((c) => c['t'] == 'rpc');
      expect(command['method'], 'archiveSession');
      expect((command['args'] as Map)['request'],
          <String, dynamic>{'sessionId': 'r1', 'stopActivity': true});
    });

    testWidgets('窄屏从对话页归档后，返回列表时该行已被隐藏', (tester) async {
      final bridge = _FakeArchiveBridge();
      final archive = ArchiveStore(bridge);
      await archive.load();

      await _pumpShell(
        tester,
        const Size(360, 800),
        _StaticSource([_s('b1', '新会话', blank: true), _s('s2', '另一个会话')]),
        archive: archive,
      );
      // 先确认列表里两行都在（打开抽屉看一眼就关）。
      await tester.tap(find.byKey(const Key('open-sidebar')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('session-b1')), findsOneWidget);
      await tester.tapAt(const Offset(350, 400)); // 点遮罩关抽屉
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('chat-more')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('chat-archive')));
      await tester.pumpAndSettle();

      await tester.state<NavigatorState>(find.byType(Navigator).first).maybePop();
      await tester.pumpAndSettle();

      expect(find.byType(ChatScreen), findsNothing);
      expect(find.byKey(const Key('session-b1')), findsNothing, reason: '已归档 → 默认筛选藏起来');
      expect(find.byKey(const Key('session-s2')), findsOneWidget);
    });

    testWidgets('缺回调时条目禁用（置灰，不是点不动也没反应的假按钮）', (tester) async {
      final store = SessionStore();
      final client = MockDshClient();
      await tester.pumpWidget(MaterialApp(home: ChatScreen(store: store, client: client)));
      await tester.pump();

      await tester.tap(find.byKey(const Key('chat-more')));
      await tester.pumpAndSettle();

      for (final key in const <String>['chat-archive', 'chat-new', 'chat-settings']) {
        final item = tester.widget<PopupMenuItem<String>>(find.byKey(Key(key)));
        expect(item.enabled, isFalse, reason: '$key 没有回调时应禁用');
      }
      store.dispose();
      client.dispose();
    });
  });
}
