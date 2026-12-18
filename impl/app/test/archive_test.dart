/// 会话归档：ArchiveStore 的 payload / 错误处理，以及列表页的筛选、归档、
/// 恢复与运行中确认。
library archive_test;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dsh_native/archive_store.dart';
import 'package:dsh_native/harness_client.dart';
import 'package:dsh_native/session_list.dart';
import 'package:dsh_native/unix_bridge.dart';

/// 只记账 + 维护一份归档集合的假桥。
class FakeArchiveBridge implements HarnessBridge {
  final List<Map<String, dynamic>> requests = <Map<String, dynamic>>[];

  /// 服务端当前的归档集合（写操作会改它，并整体回传）。
  List<String> archived = <String>[];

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

SessionSummary s(String id, String title, {bool running = false}) => SessionSummary(
      id: id,
      title: title,
      updatedAt: DateTime(2026, 4, 25, 12),
      running: running,
    );

void main() {
  group('ArchiveStore', () {
    test('load 调 workspace-state 并把 archivedSessionIds 收进集合', () async {
      final bridge = FakeArchiveBridge()..archived = <String>['s2', 's4'];
      final store = ArchiveStore(bridge);

      final ok = await store.load();

      expect(ok, isTrue);
      expect(store.archivedIds, <String>{'s2', 's4'});
      expect(store.loadError, isNull);
      expect(bridge.requests, hasLength(1));
      expect(bridge.requests.single, <String, dynamic>{'t': 'workspace-state'});
    });

    test('load 失败不抛、记录可读原因、集合为空', () async {
      final bridge = FakeArchiveBridge()
        ..errorCode = 'workspace-state-unsupported'
        ..errorMessage = 'workspace-state 需要同进程 gateway';
      final store = ArchiveStore(bridge);

      final ok = await store.load();

      expect(ok, isFalse);
      expect(store.archivedIds, isEmpty);
      expect(store.loadError, contains('workspace-state-unsupported'));
      expect(store.loadError, contains('同进程 gateway'));
    });

    test('archive 的 payload：ns=workspace / method / args.request.sessionId', () async {
      final bridge = FakeArchiveBridge();
      final store = ArchiveStore(bridge);

      final result = await store.archive('s1');

      expect(result.ok, isTrue);
      final command = bridge.requests.single;
      expect(command['t'], 'rpc');
      expect(command['ns'], 'workspace');
      expect(command['method'], 'archiveSession');
      final args = command['args'] as Map;
      expect(args['request'], <String, dynamic>{'sessionId': 's1'});
      expect((args['request'] as Map).containsKey('stopActivity'), isFalse,
          reason: '非运行中会话不该带 stopActivity');
      expect(store.archivedIds, <String>{'s1'});
    });

    test('运行中会话带 stopActivity:true，返回集合整体替换本地集合', () async {
      final bridge = FakeArchiveBridge()..archived = <String>['s0'];
      final store = ArchiveStore(bridge);
      await store.load();

      final result = await store.archive('s2', stopActivity: true);

      expect(result.ok, isTrue);
      final command = bridge.requests.last;
      expect(command['method'], 'archiveSession');
      expect((command['args'] as Map)['request'],
          <String, dynamic>{'sessionId': 's2', 'stopActivity': true});
      expect(store.archivedIds, <String>{'s0', 's2'},
          reason: '用服务端返回的完整集合替换，而不是本地追加');
    });

    test('unarchive 的 payload 与集合回位', () async {
      final bridge = FakeArchiveBridge()..archived = <String>['s1', 's2'];
      final store = ArchiveStore(bridge);
      await store.load();

      final result = await store.unarchive('s1');

      expect(result.ok, isTrue);
      final command = bridge.requests.last;
      expect(command['t'], 'rpc');
      expect(command['ns'], 'workspace');
      expect(command['method'], 'unarchiveSession');
      expect((command['args'] as Map)['request'], <String, dynamic>{'sessionId': 's1'});
      expect(store.archivedIds, <String>{'s2'});
    });

    test('写失败返回 gateway/... 码 + message，本地集合不变', () async {
      final bridge = FakeArchiveBridge()..archived = <String>['s1'];
      final store = ArchiveStore(bridge);
      await store.load();
      bridge.errorCode = 'workspace/session-active';
      bridge.errorMessage = 'Session has running work';

      final result = await store.archive('s1');

      expect(result.ok, isFalse);
      expect(result.error, contains('workspace/session-active'));
      expect(result.error, contains('Session has running work'));
      expect(store.archivedIds, <String>{'s1'});
    });
  });

  group('归档 UI', () {
    Widget wrap(Widget child) => MaterialApp(home: child);

    Future<ArchiveStore> seededStore(FakeArchiveBridge bridge, List<String> ids) async {
      bridge.archived = List<String>.of(ids);
      final store = ArchiveStore(bridge);
      await store.load();
      return store;
    }

    Future<void> pickFilter(WidgetTester tester, String label) async {
      await tester.tap(find.byKey(const Key('workspace-view-options')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(label).last);
      await tester.pumpAndSettle();
    }

    Finder menuItemOf(String label) => find
        .ancestor(of: find.text(label), matching: find.byType(PopupMenuItem<String>))
        .first;

    testWidgets('默认隐藏已归档；切全部出现；切仅归档只剩归档的', (tester) async {
      final bridge = FakeArchiveBridge();
      final store = await seededStore(bridge, <String>['s2']);
      final sessions = <SessionSummary>[s('s1', '一'), s('s2', '二'), s('s3', '三')];

      await tester.pumpWidget(wrap(SessionListScreen(sessions: sessions, archive: store)));
      await tester.pumpAndSettle();

      // 默认「仅未归档」：s2 被藏起来。
      expect(find.byKey(const Key('session-s1')), findsOneWidget);
      expect(find.byKey(const Key('session-s2')), findsNothing);
      expect(find.byKey(const Key('session-s3')), findsOneWidget);

      // 筛选状态参与选中打勾：默认勾在「仅未归档」。
      await tester.tap(find.byKey(const Key('workspace-view-options')));
      await tester.pumpAndSettle();
      expect(find.descendant(of: menuItemOf('仅未归档'), matching: find.byIcon(Icons.check)),
          findsOneWidget);
      expect(find.descendant(of: menuItemOf('全部'), matching: find.byIcon(Icons.check)),
          findsNothing);
      expect(find.descendant(of: menuItemOf('仅归档'), matching: find.byIcon(Icons.check)),
          findsNothing);
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();

      await pickFilter(tester, '全部');
      expect(find.byKey(const Key('session-s1')), findsOneWidget);
      expect(find.byKey(const Key('session-s2')), findsOneWidget);
      expect(find.byKey(const Key('session-s3')), findsOneWidget);

      await pickFilter(tester, '仅归档');
      expect(find.byKey(const Key('session-s1')), findsNothing);
      expect(find.byKey(const Key('session-s2')), findsOneWidget);
      expect(find.byKey(const Key('session-s3')), findsNothing);
      // 仅归档时每行有可见的「恢复」入口。
      expect(find.byKey(const Key('session-restore-s2')), findsOneWidget);
    });

    testWidgets('长按行归档：发 archiveSession，行从默认列表消失', (tester) async {
      final bridge = FakeArchiveBridge();
      final store = await seededStore(bridge, <String>[]);
      await tester.pumpWidget(wrap(SessionListScreen(
        sessions: <SessionSummary>[s('s1', '一'), s('s2', '二')],
        archive: store,
      )));
      await tester.pumpAndSettle();

      await tester.longPress(find.byKey(const Key('session-s1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('session-menu-s1')));
      await tester.pumpAndSettle();

      final command = bridge.requests.last;
      expect(command['t'], 'rpc');
      expect(command['ns'], 'workspace');
      expect(command['method'], 'archiveSession');
      expect((command['args'] as Map)['request'], <String, dynamic>{'sessionId': 's1'});
      expect(find.byKey(const Key('session-s1')), findsNothing);
      expect(find.byKey(const Key('session-s2')), findsOneWidget);
    });

    testWidgets('运行中会话：弹确认；取消不发请求；确认带 stopActivity:true', (tester) async {
      final bridge = FakeArchiveBridge();
      final store = await seededStore(bridge, <String>[]);
      await tester.pumpWidget(wrap(SessionListScreen(
        sessions: <SessionSummary>[s('run', '在跑的', running: true), s('idle', '闲的')],
        archive: store,
      )));
      await tester.pumpAndSettle();
      bridge.requests.clear();

      await tester.longPress(find.byKey(const Key('session-run')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('session-menu-run')));
      await tester.pumpAndSettle();

      expect(find.text('该会话正在运行，归档会停止它的任务'), findsOneWidget);
      await tester.tap(find.byKey(const Key('archive-cancel')));
      await tester.pumpAndSettle();
      expect(bridge.requests, isEmpty, reason: '取消不该发任何归档请求');
      expect(find.byKey(const Key('session-run')), findsOneWidget);

      await tester.longPress(find.byKey(const Key('session-run')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('session-menu-run')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('archive-confirm')));
      await tester.pumpAndSettle();

      expect(bridge.requests, hasLength(1));
      final command = bridge.requests.single;
      expect(command['ns'], 'workspace');
      expect(command['method'], 'archiveSession');
      expect((command['args'] as Map)['request'],
          <String, dynamic>{'sessionId': 'run', 'stopActivity': true});
      expect(find.byKey(const Key('session-run')), findsNothing);
    });

    testWidgets('仅归档里点「恢复」：unarchive 调用与列表回位', (tester) async {
      final bridge = FakeArchiveBridge();
      final store = await seededStore(bridge, <String>['s2']);
      await tester.pumpWidget(wrap(SessionListScreen(
        sessions: <SessionSummary>[s('s1', '一'), s('s2', '二')],
        archive: store,
      )));
      await tester.pumpAndSettle();

      await pickFilter(tester, '仅归档');
      expect(find.byKey(const Key('session-s2')), findsOneWidget);
      await tester.tap(find.byKey(const Key('session-restore-s2')));
      await tester.pumpAndSettle();

      final command = bridge.requests.last;
      expect(command['ns'], 'workspace');
      expect(command['method'], 'unarchiveSession');
      expect((command['args'] as Map)['request'], <String, dynamic>{'sessionId': 's2'});
      // 恢复后已不在「仅归档」里。
      expect(find.byKey(const Key('session-s2')), findsNothing);

      await pickFilter(tester, '仅未归档');
      expect(find.byKey(const Key('session-s2')), findsOneWidget,
          reason: '恢复后会话回到未归档列表');
    });

    testWidgets('归档失败显示 SnackBar 可读原因，行不消失', (tester) async {
      final bridge = FakeArchiveBridge();
      final store = await seededStore(bridge, <String>[]);
      await tester.pumpWidget(wrap(SessionListScreen(
        sessions: <SessionSummary>[s('s1', '一')],
        archive: store,
      )));
      await tester.pumpAndSettle();
      bridge.errorCode = 'workspace/session-active';
      bridge.errorMessage = 'Session is active';

      await tester.longPress(find.byKey(const Key('session-s1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('session-menu-s1')));
      await tester.pumpAndSettle();

      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.textContaining('workspace/session-active'), findsOneWidget);
      expect(find.byKey(const Key('session-s1')), findsOneWidget,
          reason: '失败不该把行从列表里删掉');
    });

    testWidgets('workspace-state 失败不阻塞列表，并在筛选菜单里显示原因', (tester) async {
      final bridge = FakeArchiveBridge()
        ..errorCode = 'workspace-state-unsupported'
        ..errorMessage = '没有同进程 gateway';
      final store = ArchiveStore(bridge);
      final ok = await store.load();
      expect(ok, isFalse);

      await tester.pumpWidget(wrap(SessionListScreen(
        sessions: <SessionSummary>[s('s1', '一'), s('s2', '二')],
        archive: store,
      )));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('session-s1')), findsOneWidget);
      expect(find.byKey(const Key('session-s2')), findsOneWidget);

      await tester.tap(find.byKey(const Key('workspace-view-options')));
      await tester.pumpAndSettle();
      expect(find.textContaining('归档状态读取失败'), findsOneWidget);
      expect(find.textContaining('workspace-state-unsupported'), findsOneWidget);
    });
  });
}
