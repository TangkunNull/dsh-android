/// 自动化任务页（任务 #8）的界面测试。
///
/// 数据源是 `schedule` 命名空间的 RPC（`{t:'rpc', ns:'schedule', method, args}`）。
/// 这里锁四件事：
///
///   1. 列表真的渲染后端给的字段（标题 / 规则 / 状态 / 上次投递），空 / 加载 /
///      错误三态分开；
///   2. 启停发的是 `schedule/edit`，载荷是
///      `{request:{id, action:'update', patch:{active}}}` —— 上游把「暂停」表达成
///      一次带 `active:false` 的 update，没有独立的 pause 方法；
///   3. 删除要二次确认，载荷 `{request:{id, action:'delete'}}`；
///   4. 新建走 `schedule/create`：必填只有 title / prompt / timing，`target`
///      省略即后端默认的 `new_once`（首次投递自动建会话），所以手机上不需要
///      先选工作区。
library schedule_page_test;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/harness_client.dart';
import 'package:dsh_native/host_timezone.dart';
import 'package:dsh_native/schedule_api.dart';
import 'package:dsh_native/schedule_page.dart';
import 'package:dsh_native/unix_bridge.dart' show HarnessCommandError;

class FakeBridge implements HarnessBridge {
  final Map<String, Object> replies;
  final List<Map<String, dynamic>> commands = [];

  FakeBridge(this.replies);

  @override
  Stream<Map<String, dynamic>> get events => const Stream<Map<String, dynamic>>.empty();

  @override
  void send(Map<String, dynamic> command) => commands.add(command);

  @override
  void dispose() {}

  @override
  Future<Map<String, dynamic>> request(
    Map<String, dynamic> command, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    commands.add(command);
    final key = keyOf(command);
    final reply = replies[key];
    if (reply == null) throw HarnessCommandError('unknown', 'no canned reply for $key');
    if (reply is Exception) throw reply;
    if (reply is Completer) return Map<String, dynamic>.from(await reply.future as Map);
    return Map<String, dynamic>.from(reply as Map);
  }

  static String keyOf(Map<String, dynamic> command) =>
      'rpc/${command['ns']}.${command['method']}';

  Map<String, dynamic>? last(String key) {
    for (final c in commands.reversed) {
      if (keyOf(c) == key) return c;
    }
    return null;
  }

  int count(String key) => commands.where((c) => keyOf(c) == key).length;
}

Map<String, dynamic> rpcReply(String method, Object? v) => {
      't': 'rpc',
      'ns': 'schedule',
      'method': method,
      'v': v,
    };

/// 两条任务：一条 active 的 daily（带上次投递），一条 paused 的 after。
List<Map<String, dynamic>> entries() => [
      {
        'id': 'schedule-1',
        'kind': 'daily',
        'title': '每天早上汇总邮件',
        'prompt': '把昨天的邮件汇总一遍',
        'time': '08:00',
        'timeZone': 'Asia/Shanghai',
        'scheduledAt': '2099-08-12T00:00:00.000Z',
        'status': 'active',
        'createdAt': '2026-08-01T00:00:00.000Z',
        'updatedAt': '2026-08-01T00:00:00.000Z',
        'target': {'kind': 'new_once', 'sessionId': 'session-1e06db63-aaaa'},
        'involvedSessionIds': <String>[],
        'lastDelivery': {
          'scheduledAt': '2026-08-11T00:00:00.000Z',
          'deliveredAt': '2026-08-11T00:00:02.000Z',
          'messageId': 'message-1',
          'targetSessionId': 'session-1e06db63-aaaa',
        },
      },
      {
        'id': 'schedule-2',
        'kind': 'after',
        'title': '半小时后提醒我喝水',
        'prompt': '该喝水了',
        'afterSeconds': 1800,
        'scheduledAt': '2099-08-12T00:30:00.000Z',
        'status': 'paused',
        'target': {'kind': 'new_once', 'sessionId': 'session-bbbb'},
        'involvedSessionIds': <String>[],
      },
    ];

Map<String, dynamic> listReply(List<Map<String, dynamic>> items) => rpcReply('list', {
      'items': items,
      'shown': items.length,
      'total': items.length,
      'limit': 20,
      'offset': 0,
    });

Widget host(Widget child) => MaterialApp(home: child);

/// 测试里的时区。
///
/// **必须注入，不能用默认的 `HostTimezoneSource`**：它走 `ai.dsh/host` 这条
/// MethodChannel，而 `flutter test` 里那个通道没有对端 —— 请求发出去之后回包
/// 永远不到（不是抛 MissingPluginException，是**挂住**）。表现是弹层里的
/// 「读取时区…」一直停在那儿，`_zone` 永远是 null，于是所有带时区的模式都出不来。
const TimezoneSource testZone =
    FakeTimezoneSource(HostTimezone(id: 'Asia/Shanghai', offsetSeconds: 28800));

Future<void> pumpSchedules(
  WidgetTester tester,
  HarnessBridge? bridge, {
  Size size = const Size(820, 1400),
  TimezoneSource timezoneSource = testZone,
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(host(SchedulesPage(bridge: bridge, timezoneSource: timezoneSource)));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('列表渲染：标题 / 规则 / 状态 / 上次投递都来自 RPC', (tester) async {
    final bridge = FakeBridge({'rpc/schedule.list': listReply(entries())});
    await pumpSchedules(tester, bridge);

    expect(find.text('每天早上汇总邮件'), findsOneWidget);
    // daily 规则的时区与人话时间。
    expect(find.textContaining('每天 08:00'), findsOneWidget);
    expect(find.textContaining('（Asia/Shanghai）'), findsOneWidget);
    expect(find.textContaining('下次运行'), findsOneWidget);
    // 上次投递与去向。
    expect(find.textContaining('上次投递'), findsOneWidget);
    expect(find.textContaining('首次投递时新建会话'), findsWidgets);

    // 第二条是暂停态：说「已暂停」，不给「下次运行」。
    expect(find.text('半小时后提醒我喝水'), findsOneWidget);
    expect(find.textContaining('延时 30 分钟后投递'), findsOneWidget);
    expect(find.text('已暂停'), findsOneWidget);

    // 列表请求发的是 `{request:{}}`（全部任务、后端默认页大小）。
    final command = bridge.last('rpc/schedule.list');
    expect(command, isNotNull);
    expect(command!['ns'], 'schedule');
    expect(command['args'], {'request': <String, dynamic>{}});
  });

  testWidgets('启用 / 停用发 schedule/edit {request:{id, action:update, patch:{active}}}', (tester) async {
    final bridge = FakeBridge({
      'rpc/schedule.list': listReply(entries()),
      'rpc/schedule.edit': rpcReply('edit', {
        'id': 'schedule-1',
        'kind': 'daily',
        'title': '每天早上汇总邮件',
        'prompt': '把昨天的邮件汇总一遍',
        'time': '08:00',
        'timeZone': 'Asia/Shanghai',
        'scheduledAt': '2099-08-12T00:00:00.000Z',
        'status': 'paused',
        'target': {'kind': 'new_once', 'sessionId': 'session-1'},
      }),
    });
    await pumpSchedules(tester, bridge);

    await tester.tap(find.byKey(const Key('schedule-switch-schedule-1')));
    await tester.pumpAndSettle();

    final command = bridge.last('rpc/schedule.edit');
    expect(command, isNotNull, reason: '点开关必须真的发 edit');
    final args = Map<String, dynamic>.from(command!['args'] as Map);
    final request = Map<String, dynamic>.from(args['request'] as Map);
    expect(request['id'], 'schedule-1');
    expect(request['action'], 'update');
    expect(request['patch'], {'active': false});
    // 成功后要重拉列表。
    expect(bridge.count('rpc/schedule.list'), greaterThan(1));
    expect(find.textContaining('重启运行时后生效'), findsWidgets);
  });

  testWidgets('删除要二次确认，载荷是 {id, action:delete}', (tester) async {
    final bridge = FakeBridge({
      'rpc/schedule.list': listReply(entries()),
      'rpc/schedule.edit': rpcReply('edit', {'id': 'schedule-2', 'deleted': true}),
    });
    await pumpSchedules(tester, bridge);

    await tester.tap(find.byKey(const Key('schedule-menu-schedule-2')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('schedule-delete-item')));
    await tester.pumpAndSettle();

    // 二次确认：标题里带任务名。
    expect(find.textContaining('删除「半小时后提醒我喝水」？'), findsOneWidget);
    await tester.tap(find.byKey(const Key('schedule-confirm-delete')));
    await tester.pumpAndSettle();

    final command = bridge.last('rpc/schedule.edit');
    expect(command, isNotNull);
    final request = Map<String, dynamic>.from(
      Map<String, dynamic>.from(command!['args'] as Map)['request'] as Map,
    );
    expect(request['id'], 'schedule-2');
    expect(request['action'], 'delete');
    // delete 分支不带 patch（上游的联合类型里没有这个字段）。
    expect(request.containsKey('patch'), isFalse);
  });

  testWidgets('查看历史：schedule/history {request:{id, limit}} 与投递记录渲染', (tester) async {
    final bridge = FakeBridge({
      'rpc/schedule.list': listReply(entries()),
      'rpc/schedule.history': rpcReply('history', {
        'id': 'schedule-1',
        'records': [
          {
            'scheduledAt': '2026-08-11T00:00:00.000Z',
            'deliveredAt': '2026-08-11T00:00:02.000Z',
            'messageId': 'message-1',
            'targetSessionId': 'session-1e06db63-aaaa',
            'prompt': '把昨天的邮件汇总一遍',
          },
        ],
        'earlierRecordsUnavailable': false,
        'earlierRecordsPruned': true,
        'retention': {'days': 7, 'records': 100},
      }),
    });
    await pumpSchedules(tester, bridge);

    await tester.tap(find.byKey(const Key('schedule-menu-schedule-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('schedule-history-item')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('schedule-history-sheet')), findsOneWidget);
    expect(find.byKey(const Key('schedule-history-list')), findsOneWidget);
    expect(find.textContaining('把昨天的邮件汇总一遍'), findsWidgets);
    // 保留策略与「更早的记录被清理」必须说出来。
    expect(find.textContaining('保留 7 天'), findsOneWidget);
    expect(find.textContaining('已被保留策略清理'), findsOneWidget);

    final command = bridge.last('rpc/schedule.history');
    final request = Map<String, dynamic>.from(
      Map<String, dynamic>.from(command!['args'] as Map)['request'] as Map,
    );
    expect(request['id'], 'schedule-1');
    expect(request['limit'], 20);
  });

  testWidgets('新建：必填只有 title/prompt/timing，target 省略（后端默认 new_once）', (tester) async {
    final bridge = FakeBridge({
      'rpc/schedule.list': listReply(const []),
      'rpc/schedule.create': rpcReply('create', {
        'id': 'schedule-new',
        'kind': 'after',
        'title': '打个招呼',
        'prompt': '你好',
        'afterSeconds': 1800,
        'scheduledAt': '2099-08-12T00:30:00.000Z',
        'status': 'active',
        'target': {'kind': 'new_once', 'sessionId': 'session-cccc'},
      }),
    });
    await pumpSchedules(tester, bridge);

    // 空态给的是「还没有任务」+ 新建入口，不是假的列表。
    expect(find.byKey(const Key('schedules-empty')), findsOneWidget);

    await tester.tap(find.byKey(const Key('schedules-new')));
    await tester.pumpAndSettle();

    // 一开始不能提交（标题/内容为空、分钟数合法）。
    final submit = tester.widget<ElevatedButton>(find.byKey(const Key('schedule-create-submit')));
    expect(submit.onPressed, isNull);

    await tester.enterText(find.byKey(const Key('schedule-create-title')), '打个招呼');
    await tester.enterText(find.byKey(const Key('schedule-create-prompt')), '你好');
    await tester.enterText(find.byKey(const Key('schedule-create-minutes')), '30');
    await tester.pumpAndSettle();

    // 页面上写清了投递去处（不选工作区的原因）。
    expect(find.textContaining('首次投递时自动新建一个会话'), findsOneWidget);

    await tester.tap(find.byKey(const Key('schedule-create-submit')));
    await tester.pumpAndSettle();

    final command = bridge.last('rpc/schedule.create');
    expect(command, isNotNull, reason: '点创建必须真的发 create');
    final request = Map<String, dynamic>.from(
      Map<String, dynamic>.from(command!['args'] as Map)['request'] as Map,
    );
    expect(request['title'], '打个招呼');
    expect(request['prompt'], '你好');
    // 字段名是 snake_case（上游 zod schema 原样）。
    expect(request['timing'], {'kind': 'after', 'after_seconds': 1800});
    // target 省略 = 后端按 new_once 处理；手机端不该自己塞一个 workspaceId。
    expect(request.containsKey('target'), isFalse);
  });

  testWidgets('空态 / 加载态 / 错误态三态分开', (tester) async {
    // 加载中：请求挂着不动。
    final gate = Completer<Map<String, dynamic>>();
    final loadingBridge = FakeBridge({'rpc/schedule.list': gate});
    await tester.binding.setSurfaceSize(const Size(820, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(host(SchedulesPage(bridge: loadingBridge)));
    await tester.pump();
    expect(find.byKey(const Key('schedules-loading')), findsOneWidget);
    gate.complete(listReply(const []));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('schedules-empty')), findsOneWidget);
    expect(find.text(kSchedulesEmpty), findsOneWidget);

    // 错误：带 code 原文 + 重试。
    //
    // 换一个全新的树（先 pump 一个空容器）：同一个 SchedulesPage 元素换 bridge
    // 时旧列表还在，界面会走「已有数据 + 刷新失败」的分支，那是另一条断言。
    final errorBridge = FakeBridge({
      'rpc/schedule.list': HarnessCommandError('gateway/unavailable', 'no provider mounted'),
    });
    await tester.pumpWidget(host(const SizedBox.shrink()));
    await tester.pumpWidget(host(SchedulesPage(bridge: errorBridge)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('schedules-error')), findsOneWidget);
    expect(find.textContaining('gateway/unavailable'), findsOneWidget);
    expect(find.textContaining('no provider mounted'), findsOneWidget);
    expect(find.byKey(const Key('schedules-retry')), findsOneWidget);
  });

  testWidgets('没有运行时：说未连接，不给假列表', (tester) async {
    await pumpSchedules(tester, null);
    expect(find.byKey(const Key('schedules-offline')), findsOneWidget);
    expect(find.byKey(const Key('schedules-new')), findsNothing);
  });

  testWidgets('窄屏 360×640：列表与新建弹层都不溢出', (tester) async {
    final bridge = FakeBridge({
      'rpc/schedule.list': listReply(entries()),
      'rpc/schedule.create': rpcReply('create', {
        'id': 'schedule-new',
        'kind': 'after',
        'title': 'x',
        'prompt': 'y',
        'afterSeconds': 60,
        'scheduledAt': '2099-08-12T00:30:00.000Z',
        'status': 'active',
        'target': {'kind': 'new_once'},
      }),
    });
    await pumpSchedules(tester, bridge, size: const Size(360, 640));

    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('schedule-row-schedule-1')), findsOneWidget);

    await tester.tap(find.byKey(const Key('schedules-new')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('schedule-create-sheet')), findsOneWidget);
  });

  // ---- 编辑（0.1.42）──────────────────────────────────────────────────────
  //
  // 三条要钉住的东西：
  //   1. 入口在卡片菜单里，弹层**预填**现值（标题 / 内容 / 时间），不是一张空表；
  //   2. 载荷是 `{request:{id, action:'update', patch:{…}}}`，且**只发改过的字段**
  //      —— `timing` 一旦发出去后端就按新规则重算下一次触发，只改标题却传了
  //      timing，等于把触发时间悄悄挪走（`after` / `every` 从"现在"重新起算）；
  //   3. 失败不关弹层、原因可读、草稿还在。

  /// 打开某条任务的「编辑」弹层。
  Future<void> openEdit(WidgetTester tester, String id) async {
    await tester.tap(find.byKey(Key('schedule-menu-$id')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('schedule-edit-item')));
    await tester.pumpAndSettle();
  }

  /// `schedule/edit` 的 request 载荷（最后一次）。
  Map<String, dynamic> lastEditRequest(FakeBridge bridge) {
    final command = bridge.last('rpc/schedule.edit');
    expect(command, isNotNull, reason: '保存必须真的发 schedule/edit');
    return Map<String, dynamic>.from(
      Map<String, dynamic>.from(command!['args'] as Map)['request'] as Map,
    );
  }

  testWidgets('编辑：菜单里有入口，弹层预填标题 / 内容 / 时间', (tester) async {
    final bridge = FakeBridge({'rpc/schedule.list': listReply(entries())});
    await pumpSchedules(tester, bridge);

    await tester.tap(find.byKey(const Key('schedule-menu-schedule-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('schedule-edit-item')), findsOneWidget, reason: '菜单里要有「编辑」');
    await tester.tap(find.byKey(const Key('schedule-edit-item')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('schedule-edit-sheet')), findsOneWidget);
    expect(find.text('编辑任务'), findsOneWidget);
    // 预填：标题 / 内容原样回到输入框（不是空表）。
    expect(tester.widget<TextField>(find.byKey(const Key('schedule-edit-title'))).controller!.text,
        '每天早上汇总邮件');
    expect(tester.widget<TextField>(find.byKey(const Key('schedule-edit-prompt'))).controller!.text,
        '把昨天的邮件汇总一遍');
    // 时间：daily + 08:00 + 任务自己的时区（不是本机时区 —— 测试环境读不到时区，
    // 这里能显示 Asia/Shanghai 恰好证明用的是任务存着的那个）。
    expect(find.textContaining('时区 Asia/Shanghai'), findsOneWidget);
    expect(find.text('08:00:00'), findsWidgets, reason: '时间按钮上是任务的墙钟时间');
    // 提交按钮就是「保存」。
    final submit = tester.widget<ElevatedButton>(find.byKey(const Key('schedule-edit-submit')));
    expect(submit.onPressed, isNotNull, reason: '预填完整 ⇒ 可以直接保存');
  });

  testWidgets('编辑：只改标题 → patch 里没有 timing（否则会重算触发时间）', (tester) async {
    final bridge = FakeBridge({
      'rpc/schedule.list': listReply(entries()),
      'rpc/schedule.edit': rpcReply('edit', {
        'id': 'schedule-1',
        'kind': 'daily',
        'title': '每天早上汇总邮件（改）',
        'prompt': '把昨天的邮件汇总一遍',
        'time': '08:00',
        'timeZone': 'Asia/Shanghai',
        'scheduledAt': '2099-08-12T00:00:00.000Z',
        'status': 'active',
        'target': {'kind': 'new_once', 'sessionId': 'session-1'},
      }),
    });
    await pumpSchedules(tester, bridge);
    await openEdit(tester, 'schedule-1');

    await tester.enterText(find.byKey(const Key('schedule-edit-title')), '每天早上汇总邮件（改）');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('schedule-edit-submit')));
    await tester.pumpAndSettle();

    final request = lastEditRequest(bridge);
    expect(request['id'], 'schedule-1');
    expect(request['action'], 'update');
    final patch = Map<String, dynamic>.from(request['patch'] as Map);
    expect(patch['title'], '每天早上汇总邮件（改）');
    expect(patch['prompt'], '把昨天的邮件汇总一遍');
    expect(patch.containsKey('timing'), isFalse,
        reason: '没动过定时规则就不能发 timing：后端收到就重算下一次触发');
    // 没改时间 ⇒ 提示只说「已保存」，不说「下次触发按新时间」。
    expect(find.text('已保存。'), findsOneWidget);
    expect(find.textContaining('下次触发按新时间'), findsNothing);
    // 保存完要重拉列表。
    expect(bridge.count('rpc/schedule.list'), greaterThan(1));
  });

  testWidgets('编辑：改了分钟数 → patch 带 timing，提示「下次触发按新时间」', (tester) async {
    final bridge = FakeBridge({
      'rpc/schedule.list': listReply(entries()),
      'rpc/schedule.edit': rpcReply('edit', {
        'id': 'schedule-2',
        'kind': 'after',
        'title': '半小时后提醒我喝水',
        'prompt': '该喝水了',
        'afterSeconds': 2700,
        'scheduledAt': '2099-08-12T00:45:00.000Z',
        'status': 'paused',
        'target': {'kind': 'new_once', 'sessionId': 'session-bbbb'},
      }),
    });
    await pumpSchedules(tester, bridge);
    await openEdit(tester, 'schedule-2');

    // 预填的是 30 分钟。
    expect(tester.widget<TextField>(find.byKey(const Key('schedule-edit-minutes'))).controller!.text,
        '30');
    await tester.enterText(find.byKey(const Key('schedule-edit-minutes')), '45');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('schedule-edit-submit')));
    await tester.pumpAndSettle();

    final patch = Map<String, dynamic>.from(lastEditRequest(bridge)['patch'] as Map);
    expect(patch['timing'], {'kind': 'after', 'after_seconds': 2700});
    expect(find.text('已保存，下次触发按新时间。'), findsOneWidget);
  });

  testWidgets('编辑失败：给可读原因、弹层不关、草稿还在', (tester) async {
    final bridge = FakeBridge({
      'rpc/schedule.list': listReply(entries()),
      // 后端说这条任务已经被别处改过（`schedule_conflict`）。
      'rpc/schedule.edit': rpcReply('edit', {'id': 'schedule-1', 'code': 'schedule_conflict'}),
    });
    await pumpSchedules(tester, bridge);
    await openEdit(tester, 'schedule-1');

    await tester.enterText(find.byKey(const Key('schedule-edit-title')), '改了一半的标题');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('schedule-edit-submit')));
    await tester.pumpAndSettle();

    // 弹层还在（没有 pop），错误是可读的一句话。
    expect(find.byKey(const Key('schedule-edit-sheet')), findsOneWidget);
    expect(find.byKey(const Key('schedule-edit-error')), findsOneWidget);
    expect(find.textContaining('已被别处修改'), findsOneWidget);
    // 草稿保留：用户不用重打一遍。
    expect(tester.widget<TextField>(find.byKey(const Key('schedule-edit-title'))).controller!.text,
        '改了一半的标题');
    // 没重拉列表（什么都没变）。
    expect(bridge.count('rpc/schedule.list'), 1);
  });

  testWidgets('编辑 rrule 任务：时间改不了，保存只发改标题与内容', (tester) async {
    final rruleTask = <String, dynamic>{
      'id': 'schedule-r',
      'kind': 'rrule',
      'title': '按 rrule 跑',
      'prompt': '跑一次',
      'rrule': 'FREQ=DAILY;INTERVAL=2',
      'scheduledAt': '2099-08-12T00:00:00.000Z',
      'status': 'active',
      'target': {'kind': 'new_once'},
    };
    final bridge = FakeBridge({
      'rpc/schedule.list': listReply([rruleTask]),
      'rpc/schedule.edit': rpcReply('edit', {
        ...rruleTask,
        'title': '按 rrule 跑（改）',
      }),
    });
    await pumpSchedules(tester, bridge);
    await openEdit(tester, 'schedule-r');

    // 时间区整套不出现，并说明原因 —— 不是留一个改了也没用的控件。
    expect(find.byKey(const Key('schedule-edit-timing-locked')), findsOneWidget);
    expect(find.textContaining('手机上没有它的输入控件'), findsOneWidget);
    expect(find.byKey(const Key('schedule-edit-mode')), findsNothing);

    await tester.enterText(find.byKey(const Key('schedule-edit-title')), '按 rrule 跑（改）');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('schedule-edit-submit')));
    await tester.pumpAndSettle();

    final patch = Map<String, dynamic>.from(lastEditRequest(bridge)['patch'] as Map);
    expect(patch['title'], '按 rrule 跑（改）');
    expect(patch.containsKey('timing'), isFalse, reason: '表单拼不出 rrule，就不能假装能改');
    expect(find.text('已保存。'), findsOneWidget);
  });

  group('ScheduleApi 解析', () {
    test('cron / weekly / rrule 的规则文案', () {
      const cron = ScheduleEntry(
        id: 'a',
        kind: 'cron',
        expression: '0 8 * * *',
        timeZone: 'Asia/Shanghai',
      );
      expect(cron.ruleLabel, 'cron 0 8 * * *（Asia/Shanghai）');

      const weekly = ScheduleEntry(
        id: 'b',
        kind: 'weekly',
        time: '09:30',
        timeZone: 'UTC',
        weekdays: [1, 3, 5],
      );
      expect(weekly.ruleLabel, '每周 周一、周三、周五 09:30（UTC）');

      const rrule = ScheduleEntry(id: 'c', kind: 'rrule', rrule: 'FREQ=DAILY');
      expect(rrule.ruleLabel, 'rrule FREQ=DAILY');
    });

    test('edit 结果按 code 判定成败（没有统一 ok 字段）', () {
      expect(const ScheduleEditResult(code: 'schedule_conflict').ok, isFalse);
      expect(const ScheduleEditResult(code: 'schedule_not_found').failureLabel, contains('已经不存在'));
      expect(const ScheduleEditResult(deleted: true).ok, isTrue);
      final updated = ScheduleEditResult.fromJson({
        'id': 'schedule-1',
        'kind': 'after',
        'title': 't',
        'prompt': 'p',
        'afterSeconds': 60,
        'scheduledAt': '2099-01-01T00:00:00.000Z',
        'status': 'active',
        'target': {'kind': 'new_once'},
      });
      expect(updated.ok, isTrue);
      expect(updated.entry?.id, 'schedule-1');
    });

    test('history 的 miss 形态带 code', () {
      final miss = ScheduleHistory.fromJson({'id': 'a', 'code': 'schedule_not_found'});
      expect(miss.code, 'schedule_not_found');
      expect(miss.records, isEmpty);
    });
  });
}
