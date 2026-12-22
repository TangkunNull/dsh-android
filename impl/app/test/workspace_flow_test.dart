/// 「添加工作区」这条路的接线：会话列表 → 目录选择器 → 建会话（带 cwd）。
///
/// 真机才能验的是「系统选择器长什么样、选中的目录能不能读」；这里钉的是三段
/// 契约，三段任一段错了整条路都是坏的：
///
///   1. 选到目录 ⇒ 把**路径**（不是 URI）交给 `onCreateInDirectory`；
///   2. 用户取消 ⇒ 静默返回，**不**弹提示、**不**建会话；
///   3. 解析不出来 ⇒ 一句可读原因（`path-unresolvable` 的文案是写死的：
///      「该位置无法被应用直接访问，请选择内部存储下的目录，或授予「所有文件访问权限」」）。
///
/// 另外钉住 `SessionSource.createIn` 真的把 `cwd` 放进 `session/create` 的
/// `request` 里 —— 这条如果漏了，界面一切正常，会话却落在运行时自己的工作目录，
/// 用户选的工作区等于没生效。
library workspace_flow_test;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/harness_client.dart';
import 'package:dsh_native/session_list.dart';
import 'package:dsh_native/session_repository.dart';

/// 只记录「发了什么、回了什么」的桥。
class _FakeBridge implements HarnessBridge {
  final List<Map<String, dynamic>> requests = <Map<String, dynamic>>[];
  Map<String, dynamic> reply = <String, dynamic>{
    'v': <String, dynamic>{'sessionId': 'session-new'},
  };

  @override
  Stream<Map<String, dynamic>> get events => const Stream.empty();

  @override
  void send(Map<String, dynamic> command) {}

  @override
  Future<Map<String, dynamic>> request(
    Map<String, dynamic> command, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    requests.add(command);
    return reply;
  }

  @override
  void dispose() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger = TestDefaultBinaryMessengerBinding.instance!.defaultBinaryMessenger;
  const channel = MethodChannel('ai.dsh/host');

  late List<String> picks;
  late Object? pickReply;

  void mockHost() {
    picks = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      picks.add(call.method);
      if (call.method == 'pickDirectory') return pickReply;
      return null;
    });
  }

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  /// 铺开会话列表并点「添加工作区」。
  Future<List<String>> tapAddWorkspace(
    WidgetTester tester, {
    Future<void> Function(String cwd)? onCreateInDirectory,
    List<SessionSummary> sessions = const <SessionSummary>[],
  }) async {
    final created = <String>[];
    await tester.pumpWidget(MaterialApp(
      home: SessionListScreen(
        sessions: sessions,
        onCreateInDirectory: onCreateInDirectory ??
            (cwd) async {
              created.add(cwd);
            },
      ),
    ));
    await tester.pump();
    await tester.tap(find.byKey(const Key('workspace-add')));
    await tester.pumpAndSettle();
    return created;
  }

  testWidgets('选到目录：把真实路径交给 onCreateInDirectory', (tester) async {
    mockHost();
    pickReply = <String, dynamic>{
      'ok': true,
      'cancelled': false,
      'path': '/storage/emulated/0/Documents/foo',
      'treeId': 'primary:Documents/foo',
      'persisted': true,
    };
    final created = await tapAddWorkspace(tester);
    expect(created, <String>['/storage/emulated/0/Documents/foo']);
    expect(picks, contains('pickDirectory'));
    // 成功不该有提示：`_toast` 只在出问题时出现，建完直接进对话就是反馈。
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('用户取消：静默返回，不建会话也不弹提示', (tester) async {
    mockHost();
    pickReply = <String, dynamic>{'ok': false, 'cancelled': true};
    final created = await tapAddWorkspace(tester);
    expect(created, isEmpty);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('路径解析不出来：显示「请选择内部存储下的目录」', (tester) async {
    mockHost();
    pickReply = <String, dynamic>{
      'ok': false,
      'cancelled': false,
      'treeId': 'primary:Documents/foo',
      'reason': 'path-unresolvable',
      'message': '',
    };
    final created = await tapAddWorkspace(tester);
    expect(created, isEmpty);
    expect(
      find.text('该位置无法被应用直接访问，请选择内部存储下的目录，或授予「所有文件访问权限」'),
      findsOneWidget,
    );
  });

  testWidgets('卷没挂载：说的是网络盘/云盘，而不是「未知错误」', (tester) async {
    mockHost();
    pickReply = <String, dynamic>{
      'ok': false,
      'cancelled': false,
      'treeId': 'drive:abc',
      'reason': 'unknown-volume',
      'message': '',
    };
    await tapAddWorkspace(tester);
    expect(find.textContaining('网络盘'), findsOneWidget);
  });

  testWidgets('没有落点时给一句实话，且不去弹选择器', (tester) async {
    mockHost();
    pickReply = null;
    // 不传 onCreateInDirectory：这个形态没有新建工作区的能力。
    await tester.pumpWidget(const MaterialApp(
      home: SessionListScreen(sessions: <SessionSummary>[]),
    ));
    await tester.pump();
    await tester.tap(find.byKey(const Key('workspace-add')));
    await tester.pumpAndSettle();
    expect(find.text('这个界面没有新建工作区的入口'), findsOneWidget);
    expect(picks, isNot(contains('pickDirectory')));
  });

  // ── 全盘文件访问权限：选目录失败 → 引导去开启 → 回来自动重试 ───────────

  group('所有文件访问权限', () {
    late List<String> calls;
    late bool granted;
    late Object? pick;

    /// 一个会记账的 `ai.dsh/host`：`granted` 是「现在有没有全盘权限」，调过
    /// `requestAllFilesAccess` 之后模拟用户在系统页里把它打开了。
    void mockHostWithAccess({required bool initialGranted}) {
      calls = <String>[];
      granted = initialGranted;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        switch (call.method) {
          case 'pickDirectory':
            return pick;
          case 'allFilesAccess':
            return <String, dynamic>{'granted': granted, 'mode': 'manager', 'api': 34};
          case 'requestAllFilesAccess':
            // 真机上这里只是拉起系统页；「用户按了开关」发生在下一页，
            // 由测试在 resume 之前把 granted 翻过去。
            return true;
          default:
            return null;
        }
      });
    }

    Future<List<String>> tapAdd(WidgetTester tester) async {
      final created = <String>[];
      await tester.pumpWidget(MaterialApp(
        home: SessionListScreen(
          sessions: const <SessionSummary>[],
          onCreateInDirectory: (cwd) async => created.add(cwd),
        ),
      ));
      await tester.pump();
      await tester.tap(find.byKey(const Key('workspace-add')));
      await tester.pumpAndSettle();
      return created;
    }

    testWidgets('已经授予：不弹权限框，直接说清这个目录为什么不行', (tester) async {
      mockHostWithAccess(initialGranted: true);
      pick = <String, dynamic>{
        'ok': false,
        'cancelled': false,
        'treeId': 'primary:Documents/foo',
        'reason': 'path-unresolvable',
        'message': '',
      };
      final created = await tapAdd(tester);
      expect(created, isEmpty);
      expect(find.byKey(const Key('all-files-access-dialog')), findsNothing);
      expect(calls, contains('allFilesAccess'));
      expect(calls, isNot(contains('requestAllFilesAccess')));
      expect(
        find.text('该位置无法被应用直接访问，请选择内部存储下的目录，或授予「所有文件访问权限」'),
        findsOneWidget,
      );
    });

    testWidgets('未授予 + 路径读不了：弹「需要所有文件访问权限」，取消不重试', (tester) async {
      mockHostWithAccess(initialGranted: false);
      pick = <String, dynamic>{
        'ok': false,
        'cancelled': false,
        'treeId': 'primary:Documents/foo',
        'reason': 'path-unresolvable',
        'message': '',
      };
      final created = await tapAdd(tester);

      expect(find.byKey(const Key('all-files-access-dialog')), findsOneWidget);
      expect(find.text('需要所有文件访问权限'), findsOneWidget);
      expect(
        find.text('Android 10 及以上默认只允许访问应用自己的目录。授予「所有文件访问权限」后即可选择存储里的任意文件夹作为工作区。'),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('all-files-access-cancel')));
      await tester.pumpAndSettle();

      expect(created, isEmpty);
      expect(calls, isNot(contains('requestAllFilesAccess')), reason: '取消不该去拉系统页');
      expect(calls.where((c) => c == 'pickDirectory').length, 1, reason: '取消不重试选目录');
      // 取消之后也没有把「读不了」这句甩给用户 —— 他刚刚选了「不去开权限」。
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('点「去开启」→ 拉起系统页 → 回来已授权 → 自动重试并建会话', (tester) async {
      calls = <String>[];
      granted = false;
      var picks = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        switch (call.method) {
          case 'pickDirectory':
            picks++;
            if (picks == 1) {
              return <String, dynamic>{
                'ok': false,
                'cancelled': false,
                'treeId': 'primary:Documents/foo',
                'reason': 'path-unresolvable',
                'message': '',
              };
            }
            return <String, dynamic>{
              'ok': true,
              'cancelled': false,
              'path': '/storage/emulated/0/Documents/foo',
              'treeId': 'primary:Documents/foo',
            };
          case 'allFilesAccess':
            return <String, dynamic>{'granted': granted, 'mode': 'manager', 'api': 34};
          case 'requestAllFilesAccess':
            return true;
          default:
            return null;
        }
      });

      final created = <String>[];
      await tester.pumpWidget(MaterialApp(
        home: SessionListScreen(
          sessions: const <SessionSummary>[],
          onCreateInDirectory: (cwd) async => created.add(cwd),
        ),
      ));
      await tester.pump();
      await tester.tap(find.byKey(const Key('workspace-add')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('all-files-access-dialog')), findsOneWidget);

      await tester.tap(find.byKey(const Key('all-files-access-go')));
      await tester.pump();
      expect(calls, contains('requestAllFilesAccess'));

      // 用户在系统页里把开关打开了，然后按返回回到 App。
      granted = true;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();

      expect(picks, 2, reason: '授权后自动把刚才那次选择重试一遍');
      expect(created, <String>['/storage/emulated/0/Documents/foo']);
    });

    testWidgets('点「去开启」但没真的授权：不重试，但把原因说清楚', (tester) async {
      mockHostWithAccess(initialGranted: false);
      pick = <String, dynamic>{
        'ok': false,
        'cancelled': false,
        'treeId': 'primary:Documents/foo',
        'reason': 'path-unresolvable',
        'message': '',
      };
      final created = await tapAdd(tester);

      await tester.tap(find.byKey(const Key('all-files-access-go')));
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();

      // granted 还是 false：回来只是把状态又查了一遍，重试没有发生。
      expect(created, isEmpty);
      expect(find.byKey(const Key('all-files-access-dialog')), findsNothing);
      expect(calls.where((c) => c == 'pickDirectory').length, 1);
      expect(calls.where((c) => c == 'allFilesAccess').length, 2, reason: '一次在弹框前，一次在回来之后');
      expect(
        find.text('该位置无法被应用直接访问，请选择内部存储下的目录，或授予「所有文件访问权限」'),
        findsOneWidget,
        reason: '去过系统页但没授上，原因还得留在屏幕上',
      );
    });
  });



  group('createIn', () {
    test('把 cwd 放进 request，并带回到摘要行', () async {
      final bridge = _FakeBridge();
      final source = HarnessSessionSource(bridge);
      final summary = await source.createIn('/storage/emulated/0/Documents/foo');

      expect(bridge.requests, hasLength(1));
      final command = bridge.requests.single;
      expect(command['t'], 'rpc');
      expect(command['ns'], 'session');
      expect(command['method'], 'create');
      final args = command['args'] as Map;
      // key 必须是方法形参名 `request`（typert 按源码签名校验，见仓库注释）。
      expect(args['request'], <String, dynamic>{'cwd': '/storage/emulated/0/Documents/foo'});
      // 摘要行带上 cwd，新会话立刻落在对应的分组里，不用等一次刷新。
      expect(summary?.id, 'session-new');
      expect(summary?.cwd, '/storage/emulated/0/Documents/foo');
    });

    test('普通新建不带 cwd：request 是空对象，摘要 cwd 为 null', () async {
      final bridge = _FakeBridge();
      final source = HarnessSessionSource(bridge);
      final summary = await source.create();

      final args = bridge.requests.single['args'] as Map;
      expect(args['request'], <String, dynamic>{});
      expect(summary?.cwd, isNull);
    });

    test('没有后端时的空实现不支持「带目录新建」，调用方会回退到普通 create', () async {
      const SessionSource source = EmptySessionSource();
      // `implements` 不会继承默认方法，所以这里用「能力接口」而不是给 SessionSource
      // 加方法 —— 空实现只是**没有**这项能力，不是实现错了。
      expect(source is SessionSourceWithCwd, isFalse);
      expect(await source.create(), isNull);
    });
  });
}
