// SPDX-License-Identifier: AGPL-3.0-only
/// 四种定时模式的 `timing` 形状 + 时区降级。
///
/// 参数形状逐个对着 `dsh-schedule/lib/typert.host.js` 的 `schedule/create`
/// 描述符（`parameters[0].codec.jsonSchema`）写：`at` / `daily` / `weekly` /
/// `cron` 各自把参数再套一层同名对象，字段名是 snake_case 的 `time_zone`。
/// 拼错一个键，后端只会回 `gateway/arguments-invalid`，而用户看到的是「创建失败」。
library schedule_timing_test;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/harness_client.dart';
import 'package:dsh_native/host_timezone.dart';
import 'package:dsh_native/schedule_page.dart';
import 'package:dsh_native/schedule_timing.dart';

/// 记录 `schedule/create` 的假桥。
class _Bridge implements HarnessBridge {
  final List<Map<String, dynamic>> commands = <Map<String, dynamic>>[];

  @override
  Stream<Map<String, dynamic>> get events => const Stream<Map<String, dynamic>>.empty();

  @override
  void send(Map<String, dynamic> command) {}

  @override
  void dispose() {}

  Map<String, dynamic>? get lastCreate {
    for (final c in commands.reversed) {
      if (c['ns'] == 'schedule' && c['method'] == 'create') return c;
    }
    return null;
  }

  @override
  Future<Map<String, dynamic>> request(
    Map<String, dynamic> command, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    commands.add(command);
    if (command['ns'] == 'schedule' && command['method'] == 'create') {
      return <String, dynamic>{'v': <String, dynamic>{'id': 'schedule-1'}};
    }
    if (command['ns'] == 'schedule' && command['method'] == 'list') {
      return <String, dynamic>{
        'v': <String, dynamic>{'items': <dynamic>[], 'total': 0},
      };
    }
    return <String, dynamic>{'v': null};
  }
}

const HostTimezone _shanghai = HostTimezone(id: 'Asia/Shanghai', offsetSeconds: 28800);

void main() {
  group('参数形状', () {
    test('after / every 只用秒数', () {
      expect(buildAfterTiming(1800), <String, dynamic>{'kind': 'after', 'after_seconds': 1800});
      expect(buildEveryTiming(600), <String, dynamic>{'kind': 'every', 'every_seconds': 600});
    });

    test('at：date + 墙钟 time + time_zone', () {
      final timing = buildAtTiming(
        date: DateTime(2026, 3, 9),
        clock: formatScheduleClock(8, 5),
        timeZone: 'Asia/Shanghai',
      );
      expect(timing, <String, dynamic>{
        'kind': 'at',
        'at': <String, dynamic>{
          'date': '2026-03-09',
          'time': '08:05:00',
          'time_zone': 'Asia/Shanghai',
        },
      });
    });

    test('daily：time + time_zone', () {
      expect(
        buildDailyTiming(clock: formatScheduleClock(9, 0), timeZone: 'Asia/Shanghai'),
        <String, dynamic>{
          'kind': 'daily',
          'daily': <String, dynamic>{'time': '09:00:00', 'time_zone': 'Asia/Shanghai'},
        },
      );
    });

    test('weekly：weekdays 去重并升序（上游要求 non-empty、无重复）', () {
      final timing = buildWeeklyTiming(
        clock: formatScheduleClock(18, 30),
        timeZone: 'Asia/Shanghai',
        weekdays: <int>[5, 1, 5, 3],
      );
      expect(timing, <String, dynamic>{
        'kind': 'weekly',
        'weekly': <String, dynamic>{
          'time': '18:30:00',
          'time_zone': 'Asia/Shanghai',
          'weekdays': <int>[1, 3, 5],
        },
      });
    });

    test('cron：表达式归一并带 time_zone', () {
      expect(
        buildCronTiming(expression: '  0   8 * * 1-5 ', timeZone: 'UTC'),
        <String, dynamic>{
          'kind': 'cron',
          'cron': <String, dynamic>{'expression': '0 8 * * 1-5', 'time_zone': 'UTC'},
        },
      );
    });

    test('时区名不是 Area/Location 时直接抛：宁可炸也不静默错投', () {
      expect(
        () => buildDailyTiming(clock: '09:00:00', timeZone: 'CST'),
        throwsArgumentError,
      );
      expect(
        () => buildCronTiming(expression: '0 8 * * *', timeZone: 'GMT+08:00'),
        throwsArgumentError,
      );
    });
  });

  group('cron 本地校验', () {
    test('五段合法表达式通过', () {
      for (final expr in <String>['0 8 * * *', '*/15 * * * *', '0 9-18 * * 1-5', '5 4 1,15 * 0']) {
        expect(validateCron(expr).ok, isTrue, reason: expr);
      }
    });

    test('段数不对 / 越界 / 乱码都拒，并说清哪一段', () {
      expect(validateCron('').ok, isFalse);
      expect(validateCron('0 8 * *').message, contains('五段'));
      expect(validateCron('0 25 * * *').message, contains('小时'));
      expect(validateCron('0 8 32 * *').message, contains('日'));
      expect(validateCron('0 8 * * 8').message, contains('星期'));
      expect(validateCron('a b * * *').message, contains('不是数字'));
      expect(validateCron('*/0 * * * *').message, contains('步长'));
      expect(validateCron('5-1 * * * *').message, contains('起点'));
    });

    test('星期 0 和 7 都合法（Vixie 里都是周日）', () {
      expect(validateCron('0 8 * * 0').ok, isTrue);
      expect(validateCron('0 8 * * 7').ok, isTrue);
    });
  });

  group('时区名合法性', () {
    test('Area/Location 与 UTC 放行，缩写与偏移一律拒', () {
      expect(isScheduleTimeZone('Asia/Shanghai'), isTrue);
      expect(isScheduleTimeZone('America/Argentina/Buenos_Aires'), isTrue);
      expect(isScheduleTimeZone('Etc/GMT+8'), isTrue);
      expect(isScheduleTimeZone('UTC'), isTrue);
      expect(isScheduleTimeZone('CST'), isFalse);
      expect(isScheduleTimeZone('GMT+08:00'), isFalse);
      expect(isScheduleTimeZone(''), isFalse);
    });
  });

  group('新建面板：有 / 没时区两条分支', () {
    Widget page(_Bridge bridge, TimezoneSource zone) => MaterialApp(
          home: SchedulesPage(
            bridge: bridge,
            timezoneSource: zone,
          ),
        );

    /// 打开「新建」弹层。列表是空的，`+ 新建` 在 AppBar 上。
    Future<void> openCreate(WidgetTester tester) async {
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('schedules-new')));
      await tester.pumpAndSettle();
    }

    Future<void> fillBasics(WidgetTester tester) async {
      await tester.enterText(find.byKey(const Key('schedule-create-title')), '每天汇总邮件');
      await tester.enterText(find.byKey(const Key('schedule-create-prompt')), '把今天的邮件汇总一下');
      await tester.pumpAndSettle();
    }

    testWidgets('有时区：六种模式都在，默认档显示在标题右侧', (tester) async {
      await tester.pumpWidget(page(_Bridge(), const FakeTimezoneSource(_shanghai)));
      await openCreate(tester);

      expect(find.byKey(const Key('schedule-create-zone')), findsOneWidget);
      // id 是会发出去的参数，offset 是给人核对的（东八区 = UTC+08:00）。
      expect(find.text('时区 Asia/Shanghai · UTC+08:00'), findsOneWidget);
      for (final mode in ScheduleTimingMode.values) {
        expect(
          find.byKey(Key('schedule-create-mode-${mode.name}')),
          findsOneWidget,
          reason: mode.name,
        );
      }
      // 默认模式是「延时一次」，分钟输入框在。
      expect(find.byKey(const Key('schedule-create-minutes')), findsOneWidget);
    });

    testWidgets('有时区：选「每天」→ timing 是 {kind:daily, daily:{time, time_zone}}', (tester) async {
      final bridge = _Bridge();
      await tester.pumpWidget(page(bridge, const FakeTimezoneSource(_shanghai)));
      await openCreate(tester);
      await fillBasics(tester);

      await tester.tap(find.byKey(const Key('schedule-create-mode-daily')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('schedule-create-submit')));
      await tester.pumpAndSettle();

      final sent = bridge.lastCreate!;
      final request = Map<String, dynamic>.from(sent['args']['request'] as Map);
      expect(request['title'], '每天汇总邮件');
      // 默认时间 09:00，时区按原生给的那个。
      expect(request['timing'], <String, dynamic>{
        'kind': 'daily',
        'daily': <String, dynamic>{'time': '09:00:00', 'time_zone': 'Asia/Shanghai'},
      });
    });

    testWidgets('有时区：选「定点」→ timing 是 {kind:at, at:{date,time,time_zone}}', (tester) async {
      final bridge = _Bridge();
      await tester.pumpWidget(page(bridge, const FakeTimezoneSource(_shanghai)));
      await openCreate(tester);
      await fillBasics(tester);

      await tester.tap(find.byKey(const Key('schedule-create-mode-at')));
      await tester.pumpAndSettle();
      // 日期按钮上写着默认的「明天」。
      expect(find.byKey(const Key('schedule-create-pick-date')), findsOneWidget);
      await tester.tap(find.byKey(const Key('schedule-create-submit')));
      await tester.pumpAndSettle();

      final timing = Map<String, dynamic>.from(
        (bridge.lastCreate!['args']['request'] as Map)['timing'] as Map,
      );
      expect(timing['kind'], 'at');
      final at = Map<String, dynamic>.from(timing['at'] as Map);
      expect(at['time_zone'], 'Asia/Shanghai');
      expect(at['time'], '09:00:00');
      expect(at['date'], matches(RegExp(r'^\d{4}-\d{2}-\d{2}$')));
    });

    testWidgets('有时区：选「每周」+ 勾两天 → weekdays 是 ISO 升序', (tester) async {
      final bridge = _Bridge();
      await tester.pumpWidget(page(bridge, const FakeTimezoneSource(_shanghai)));
      await openCreate(tester);
      await fillBasics(tester);

      await tester.tap(find.byKey(const Key('schedule-create-mode-weekly')));
      await tester.pumpAndSettle();
      // 默认选了周一；再点周三。
      await tester.tap(find.byKey(const Key('schedule-create-weekday-3')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('schedule-create-submit')));
      await tester.pumpAndSettle();

      final timing = Map<String, dynamic>.from(
        (bridge.lastCreate!['args']['request'] as Map)['timing'] as Map,
      );
      expect(timing['kind'], 'weekly');
      final weekly = Map<String, dynamic>.from(timing['weekly'] as Map);
      expect(weekly['weekdays'], <int>[1, 3]);
      expect(weekly['time_zone'], 'Asia/Shanghai');
    });

    testWidgets('有时区：cron 语法不过则提交按不动', (tester) async {
      final bridge = _Bridge();
      await tester.pumpWidget(page(bridge, const FakeTimezoneSource(_shanghai)));
      await openCreate(tester);
      await fillBasics(tester);

      await tester.tap(find.byKey(const Key('schedule-create-mode-cron')));
      await tester.pumpAndSettle();
      // 空表达式 → 不能提交，提示会指出问题。
      final submit = tester.widget<ElevatedButton>(find.byKey(const Key('schedule-create-submit')));
      expect(submit.onPressed, isNull);

      await tester.enterText(find.byKey(const Key('schedule-create-cron')), '0 8 * * 1-5');
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('schedule-create-cron-check')), findsOneWidget);

      await tester.tap(find.byKey(const Key('schedule-create-submit')));
      await tester.pumpAndSettle();
      final timing = Map<String, dynamic>.from(
        (bridge.lastCreate!['args']['request'] as Map)['timing'] as Map,
      );
      expect(timing['kind'], 'cron');
      expect(
        Map<String, dynamic>.from(timing['cron'] as Map),
        <String, dynamic>{'expression': '0 8 * * 1-5', 'time_zone': 'Asia/Shanghai'},
      );
    });

    testWidgets('没时区：只留延时与固定间隔，并写明原因（不用缩写猜）', (tester) async {
      await tester.pumpWidget(page(_Bridge(), const FakeTimezoneSource(null)));
      await openCreate(tester);

      expect(find.byKey(const Key('schedule-create-no-zone')), findsOneWidget);
      expect(find.textContaining('记不到'), findsNothing);
      expect(find.textContaining('读不到本机的 IANA 时区名'), findsOneWidget);
      // 四种带时区的模式**不出现** —— 出现但一按就报「没有时区」更差。
      for (final mode in <ScheduleTimingMode>[
        ScheduleTimingMode.at,
        ScheduleTimingMode.daily,
        ScheduleTimingMode.weekly,
        ScheduleTimingMode.cron,
      ]) {
        expect(
          find.byKey(Key('schedule-create-mode-${mode.name}')),
          findsNothing,
          reason: mode.name,
        );
      }
      // 剩下的两种照旧可用。
      expect(find.byKey(const Key('schedule-create-mode-after')), findsOneWidget);
      expect(find.byKey(const Key('schedule-create-mode-every')), findsOneWidget);
      expect(find.byKey(const Key('schedule-create-minutes')), findsOneWidget);
    });
  });
}
