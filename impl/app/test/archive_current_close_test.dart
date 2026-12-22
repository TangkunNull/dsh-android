/// B1：归档当前会话时对话页联动关闭。
///
/// 覆盖两条形态：
///   * 宽屏：中栏当前会话被归档（对话页三点菜单 / 侧栏行内）→ 中栏回到空白态，
///     右栏随 `_selected == null` 消失；归档非当前会话 / 归档失败不动中栏；
///   * 窄屏：对话页三点菜单归档成功 → 对话页出栈回列表（不自动再进空白会话）；
///     抽屉里归档当前会话 → 抽屉和对话页一起收掉；取消 / 失败仍留在对话页；
///     恢复已归档会话不会自动进入它。
library archive_current_close_test;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dsh_native/archive_store.dart';
import 'package:dsh_native/chat_screen.dart';
import 'package:dsh_native/harness_client.dart';
import 'package:dsh_native/main.dart';
import 'package:dsh_native/plugin_manager.dart';
import 'package:dsh_native/session_list.dart';
import 'package:dsh_native/session_repository.dart';
import 'package:dsh_native/slots.dart';
import 'package:dsh_native/unix_bridge.dart';

/// 只记账 + 维护一份归档集合的假桥（与 archive_test.dart 同一套契约）。
class _FakeArchiveBridge implements HarnessBridge {
  final List<Map<String, dynamic>> requests = <Map<String, dynamic>>[];
  List<String> archived = <String>[];

  /// 非 null 时所有请求都抛这个错误（用来模拟归档失败）。
  String? errorCode;
  String? errorMessage;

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
    final code = errorCode;
    if (code != null) {
      throw HarnessCommandError(code, errorMessage ?? 'failed');
    }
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

SessionSummary _s(
  String id,
  String title, {
  bool blank = false,
  bool running = false,
  DateTime? updatedAt,
}) =>
    SessionSummary(
      id: id,
      title: title,
      updatedAt: updatedAt ?? DateTime(2026, 4, 25, 12),
      blank: blank,
      running: running,
    );

/// 两条右栏 tab（与 right_sidebar_test 的夹具同形）。
SlotBundle _twoTabs() => SlotBundle.fromJson({
      'plugin': 'runtime',
      'slots': {
        'sidebar.right.pane.tab': [
          {
            'id': 'body0',
            't': 'box',
            'children': [
              {'id': 'bodyText0', 't': 'text', 'text': '正文 0'},
            ],
          },
          {
            'id': 'body1',
            't': 'box',
            'children': [
              {'id': 'bodyText1', 't': 'text', 'text': '正文 1'},
            ],
          },
        ],
      },
    });

Future<void> _pumpShell(
  WidgetTester tester,
  Size size, {
  required SessionSource source,
  ArchiveStore? archive,
  SlotBundle? slots,
}) async {
  tester.binding.window.physicalSizeTestValue = size;
  tester.binding.window.devicePixelRatioTestValue = 1;
  addTearDown(tester.binding.window.clearPhysicalSizeTestValue);
  addTearDown(tester.binding.window.clearDevicePixelRatioTestValue);

  await tester.pumpWidget(MaterialApp(
    home: HomeShell(
      boot: BootData(plugins: PluginRegistry.empty()),
      host: ValueNotifier<UnixHarnessBridge?>(null),
      slots: slots == null ? null : ValueNotifier<SlotBundle?>(slots),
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

  group('宽屏：归档当前会话 → 中栏清空、右栏消失', () {
    testWidgets('三点菜单归档当前会话：中栏空白、右栏消失（先收起/展开侧栏）', (tester) async {
      final bridge = _FakeArchiveBridge();
      final archive = ArchiveStore(bridge);
      await archive.load();

      await _pumpShell(
        tester,
        const Size(1280, 800),
        source: _StaticSource([_s('b1', '新会话', blank: true), _s('s2', '另一个会话')]),
        archive: archive,
        slots: _twoTabs(),
      );

      expect(find.byType(ChatScreen), findsOneWidget);
      expect(find.byKey(const Key('composer-input')), findsOneWidget);
      expect(find.byKey(const Key('right-column')), findsOneWidget);

      // 侧栏收起成 rail 再展开：当前会话与右栏都还在。
      await tester.tap(find.byKey(const Key('sidebar-collapse')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('rail-expand')), findsOneWidget);
      expect(find.byType(ChatScreen), findsOneWidget);
      expect(find.byKey(const Key('right-column')), findsOneWidget);
      await tester.tap(find.byKey(const Key('rail-expand')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('session-list')), findsOneWidget);

      await tester.tap(find.byKey(const Key('chat-more')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('chat-archive')));
      await tester.pumpAndSettle();

      expect(archive.isArchived('b1'), isTrue);
      expect(find.byType(ChatScreen), findsNothing);
      // 空白页现在就是新会话 hero，自带同一张输入卡。
      expect(find.byKey(const Key('composer-input')), findsOneWidget);
      expect(find.text('探索未至之境'), findsOneWidget, reason: '中栏回到 _BlankConversation 的新会话 hero');
      expect(find.byKey(const Key('right-column')), findsNothing, reason: '没有选中会话，右栏随 _selected == null 消失');
      expect(find.byKey(const Key('session-b1')), findsNothing, reason: '默认「仅未归档」把该行藏起来');
    });

    testWidgets('侧栏行内归档当前会话：中栏同样清空', (tester) async {
      final bridge = _FakeArchiveBridge();
      final archive = ArchiveStore(bridge);
      await archive.load();

      await _pumpShell(
        tester,
        const Size(1280, 800),
        source: _StaticSource([_s('b1', '新会话', blank: true), _s('s2', '另一个会话')]),
        archive: archive,
      );
      expect(find.byType(ChatScreen), findsOneWidget);

      await tester.longPress(find.byKey(const Key('session-b1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('session-menu-b1')));
      await tester.pumpAndSettle();

      expect(archive.isArchived('b1'), isTrue);
      expect(find.byType(ChatScreen), findsNothing);
      expect(find.byKey(const Key('composer-input')), findsOneWidget);
      expect(find.text('探索未至之境'), findsOneWidget);
      expect(find.byKey(const Key('session-b1')), findsNothing);
    });

    testWidgets('侧栏行内归档非当前会话：当前对话仍在', (tester) async {
      final bridge = _FakeArchiveBridge();
      final archive = ArchiveStore(bridge);
      await archive.load();

      await _pumpShell(
        tester,
        const Size(1280, 800),
        source: _StaticSource([_s('b1', '新会话', blank: true), _s('s2', '另一个会话')]),
        archive: archive,
      );
      expect(find.byType(ChatScreen), findsOneWidget);

      await tester.longPress(find.byKey(const Key('session-s2')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('session-menu-s2')));
      await tester.pumpAndSettle();

      expect(archive.isArchived('s2'), isTrue);
      expect(find.byKey(const Key('session-s2')), findsNothing);
      expect(find.byType(ChatScreen), findsOneWidget, reason: '归档的不是当前会话，中栏不动');
      expect(find.byKey(const Key('composer-input')), findsOneWidget);
      expect(find.text('探索未至之境'), findsOneWidget);
    });

    testWidgets('归档失败：当前对话仍在，错误提示出现', (tester) async {
      final bridge = _FakeArchiveBridge();
      final archive = ArchiveStore(bridge);
      await archive.load();

      await _pumpShell(
        tester,
        const Size(1280, 800),
        source: _StaticSource([_s('b1', '新会话', blank: true)]),
        archive: archive,
      );
      expect(find.byType(ChatScreen), findsOneWidget);

      bridge.errorCode = 'workspace/session-active';
      bridge.errorMessage = 'Session has running work';

      await tester.tap(find.byKey(const Key('chat-more')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('chat-archive')));
      await tester.pumpAndSettle();

      expect(archive.isArchived('b1'), isFalse);
      expect(find.byType(ChatScreen), findsOneWidget, reason: '归档失败不能清中栏');
      expect(find.byKey(const Key('composer-input')), findsOneWidget);
      expect(find.textContaining('归档失败'), findsOneWidget);
      expect(find.text('探索未至之境'), findsOneWidget);
    });
  });

  group('窄屏：归档当前会话 → 关闭对话页回列表', () {
    testWidgets('三点菜单归档当前会话：出栈回列表，不自动再进新会话', (tester) async {
      final bridge = _FakeArchiveBridge();
      final archive = ArchiveStore(bridge);
      await archive.load();
      final now = DateTime(2026, 4, 25, 12);

      await _pumpShell(
        tester,
        const Size(360, 800),
        source: _StaticSource([
          _s('b1', '新会话', blank: true, updatedAt: now),
          _s('b2', '备用空会话', blank: true, updatedAt: now.subtract(const Duration(hours: 1))),
          _s('s2', '另一个会话'),
        ]),
        archive: archive,
      );
      expect(find.byType(ChatScreen), findsOneWidget);
      expect(find.text('新会话'), findsWidgets, reason: '自动进入最新的空白会话 b1');

      await tester.tap(find.byKey(const Key('chat-more')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('chat-archive')));
      await tester.pumpAndSettle();

      // 出栈后 .then(_load()) 还会再刷新一次；_autoEntered 应挡住自动进入 b2。
      await tester.pump();
      await tester.pumpAndSettle();

      expect(archive.isArchived('b1'), isTrue);
      expect(find.byType(ChatScreen), findsNothing);
      expect(find.byType(SessionListScreen), findsOneWidget);
      expect(find.byKey(const Key('session-list')), findsOneWidget);
      expect(find.byKey(const Key('session-b1')), findsNothing, reason: '默认「仅未归档」藏起来');
      expect(find.byKey(const Key('session-b2')), findsOneWidget);
      expect(find.byKey(const Key('session-s2')), findsOneWidget);
    });

    testWidgets('三点菜单归档运行中会话：取消确认 → 对话页仍在，不发请求', (tester) async {
      final bridge = _FakeArchiveBridge();
      final archive = ArchiveStore(bridge);
      await archive.load();

      await _pumpShell(
        tester,
        const Size(360, 800),
        source: _StaticSource([_s('r1', '在跑的', running: true)]),
        archive: archive,
      );
      // 没有可复用空白会话，先在列表上；点这一行进对话页。
      expect(find.byType(ChatScreen), findsNothing);
      await tester.tap(find.byKey(const Key('session-r1')));
      await tester.pumpAndSettle();
      expect(find.byType(ChatScreen), findsOneWidget);
      bridge.requests.clear();

      await tester.tap(find.byKey(const Key('chat-more')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('chat-archive')));
      await tester.pumpAndSettle();
      expect(find.text('该会话正在运行，归档会停止它的任务'), findsOneWidget);

      await tester.tap(find.byKey(const Key('archive-cancel')));
      await tester.pumpAndSettle();

      expect(bridge.requests, isEmpty, reason: '取消不该发任何归档请求');
      expect(find.byType(ChatScreen), findsOneWidget, reason: '取消确认不能关掉对话页');
      expect(find.byKey(const Key('composer-input')), findsOneWidget);
      expect(archive.isArchived('r1'), isFalse);
    });

    testWidgets('三点菜单归档请求失败：对话页仍在，错误提示出现', (tester) async {
      final bridge = _FakeArchiveBridge();
      final archive = ArchiveStore(bridge);
      await archive.load();

      await _pumpShell(
        tester,
        const Size(360, 800),
        source: _StaticSource([_s('b1', '新会话', blank: true)]),
        archive: archive,
      );
      expect(find.byType(ChatScreen), findsOneWidget);
      bridge.errorCode = 'workspace-state-timeout';
      bridge.errorMessage = 'timed out';

      await tester.tap(find.byKey(const Key('chat-more')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('chat-archive')));
      await tester.pumpAndSettle();

      expect(archive.isArchived('b1'), isFalse);
      expect(find.byType(ChatScreen), findsOneWidget, reason: '失败不能关掉对话页');
      expect(find.byKey(const Key('composer-input')), findsOneWidget);
      expect(find.textContaining('归档失败'), findsOneWidget);
    });

    testWidgets('抽屉里归档当前会话：抽屉和对话页一起收掉，回到列表', (tester) async {
      final bridge = _FakeArchiveBridge();
      final archive = ArchiveStore(bridge);
      await archive.load();

      await _pumpShell(
        tester,
        const Size(360, 800),
        source: _StaticSource([_s('b1', '新会话', blank: true), _s('s2', '另一个会话')]),
        archive: archive,
      );
      expect(find.byType(ChatScreen), findsOneWidget);

      await tester.tap(find.byKey(const Key('open-sidebar')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('sidebar-drawer')), findsOneWidget);

      await tester.longPress(find.byKey(const Key('session-b1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('session-menu-b1')));
      await tester.pumpAndSettle();

      expect(archive.isArchived('b1'), isTrue);
      expect(find.byKey(const Key('sidebar-drawer')), findsNothing, reason: '抽屉收起');
      expect(find.byType(ChatScreen), findsNothing, reason: '对话页出栈回列表');
      expect(find.byType(SessionListScreen), findsOneWidget);
      expect(find.byKey(const Key('session-b1')), findsNothing);
      expect(find.byKey(const Key('session-s2')), findsOneWidget);
    });

    testWidgets('恢复已归档会话：不会自动进入该会话', (tester) async {
      final bridge = _FakeArchiveBridge()..archived = <String>['s2'];
      final archive = ArchiveStore(bridge);
      await archive.load();

      await _pumpShell(
        tester,
        const Size(360, 800),
        source: _StaticSource([_s('s2', '已归档会话')]),
        archive: archive,
      );
      // 非 blank + create() 返回 null：停在列表上，且默认筛选把 s2 藏起来。
      expect(find.byType(ChatScreen), findsNothing);
      expect(find.byKey(const Key('session-s2')), findsNothing);

      // 切到「仅归档」看见这一行，点「恢复」。
      await tester.tap(find.byKey(const Key('workspace-view-options')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('仅归档').last);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('session-s2')), findsOneWidget);

      await tester.tap(find.byKey(const Key('session-restore-s2')));
      await tester.pumpAndSettle();

      expect(archive.isArchived('s2'), isFalse);
      expect(find.byType(ChatScreen), findsNothing, reason: '恢复不该自动进入 / 切回该会话');
      expect(find.byType(SessionListScreen), findsOneWidget);
    });
  });
}
