// SPDX-License-Identifier: AGPL-3.0-only
/// `schedule/create` 的 `timing` 参数：四种带墙钟时间的模式怎么拼。
///
/// 字段名与形状逐条照 `dsh-schedule/lib/typert.host.js` 的 `ScheduleCreateRequest`
/// （`schedule/create` 的 `parameters[0].codec.jsonSchema`，同文件 1922 行附近）。
/// 注意**全是 snake_case**，且四个模式各自把参数再套一层同名对象：
///
/// ```ts
/// { kind: 'after',  after_seconds: number }
/// { kind: 'every',  every_seconds: number }
/// { kind: 'at',     at: string | { date: 'YYYY-MM-DD', time: 'HH:mm[:ss[.SSS]]', time_zone: 'Area/Location' } }
/// { kind: 'daily',  daily:  { time: 'HH:mm[:ss[.SSS]]', time_zone } }
/// { kind: 'weekly', weekly: { time, time_zone, weekdays: number[] } }   // ISO 1=周一 … 7=周日
/// { kind: 'cron',   cron:   { expression: string, time_zone } }         // 五段 Vixie
/// { kind: 'rrule',  rrule: string }
/// ```
///
/// `time_zone` 必须是 `UTC` 或 `Area/Location`（同文件的字段描述：「Explicit UTC
/// or IANA Area/Location zone」）。缩写 `CST` 会被后端拒（`session/invalid-time-zone`），
/// 所以这一层只接受 [isScheduleTimeZone] 放行过的名字。
library schedule_timing;

import 'host_timezone.dart';

/// 四种「按墙钟时间」的定时模式。`after` / `every` 不在里面：它们只用到秒数，
/// 没有时区概念，也因此永远可用（时区读不到时只留这两种）。
enum ScheduleTimingMode { after, every, at, daily, weekly, cron }

/// 这套模式的中文名。界面上就是这几个词，别在别处另起一套。
const Map<ScheduleTimingMode, String> kTimingModeLabels = <ScheduleTimingMode, String>{
  ScheduleTimingMode.after: '延时一次',
  ScheduleTimingMode.every: '固定间隔',
  ScheduleTimingMode.at: '定点',
  ScheduleTimingMode.daily: '每天',
  ScheduleTimingMode.weekly: '每周',
  ScheduleTimingMode.cron: 'cron',
};

/// 这个模式要不要时区（也就是「时区读不到时它还可不可以用」）。
bool needsTimeZone(ScheduleTimingMode mode) =>
    mode == ScheduleTimingMode.at ||
    mode == ScheduleTimingMode.daily ||
    mode == ScheduleTimingMode.weekly ||
    mode == ScheduleTimingMode.cron;

/// `HH:mm:ss`（上游 `Local HH:mm:ss time`）。秒永远给两位，`08:00:00` 而不是
/// `8:0:0` —— 后端是正则式的解析，补零是唯一稳妥的写法。
String formatScheduleClock(int hour, int minute, [int second = 0]) =>
    '${_two(hour)}:${_two(minute)}:${_two(second)}';

/// `YYYY-MM-DD`（上游 `Four-digit ISO calendar date`）。
String formatScheduleDate(DateTime date) =>
    '${date.year.toString().padLeft(4, '0')}-${_two(date.month)}-${_two(date.day)}';

/// 延时时长（秒）。
Map<String, dynamic> buildAfterTiming(int seconds) => <String, dynamic>{
      'kind': 'after',
      'after_seconds': seconds,
    };

/// 固定间隔（秒）。
Map<String, dynamic> buildEveryTiming(int seconds) => <String, dynamic>{
      'kind': 'every',
      'every_seconds': seconds,
    };

/// 时区名的最后一道闸。
///
/// 四个带时区的模式都过这一关：界面上「时区读不到」时这些模式根本不会出现，
/// 但一个拼错的 `CST` 一旦发出去，任务会安静地在别的时区投递 —— 那种 bug
/// 只有用户在错误的时间收到消息之后才会被发现。宁可在这一层抛。
String _zone(String timeZone) {
  if (!isScheduleTimeZone(timeZone)) {
    throw ArgumentError.value(timeZone, 'timeZone', '不是 UTC 或 Area/Location 名，后端会拒');
  }
  return timeZone;
}

/// 定点：绝对日期 + 墙钟时间 + 时区。
Map<String, dynamic> buildAtTiming({
  required DateTime date,
  required String clock,
  required String timeZone,
}) =>
    <String, dynamic>{
      'kind': 'at',
      'at': <String, dynamic>{
        'date': formatScheduleDate(date),
        'time': clock,
        'time_zone': _zone(timeZone),
      },
    };

/// 每天。
Map<String, dynamic> buildDailyTiming({
  required String clock,
  required String timeZone,
}) =>
    <String, dynamic>{
      'kind': 'daily',
      'daily': <String, dynamic>{'time': clock, 'time_zone': _zone(timeZone)},
    };

/// 每周。[weekdays] 是 ISO 星期几（1=周一 … 7=周日），会去重并升序。
///
/// 上游要求「Non-empty ISO weekday set … without repetitions」：重复项会被
/// zod 拒，所以这里先去重再发。
Map<String, dynamic> buildWeeklyTiming({
  required String clock,
  required String timeZone,
  required List<int> weekdays,
}) {
  final days = weekdays.where((d) => d >= 1 && d <= 7).toSet().toList()..sort();
  return <String, dynamic>{
    'kind': 'weekly',
    'weekly': <String, dynamic>{
      'time': clock,
      'time_zone': _zone(timeZone),
      'weekdays': days,
    },
  };
}

/// cron。
Map<String, dynamic> buildCronTiming({
  required String expression,
  required String timeZone,
}) =>
    <String, dynamic>{
      'kind': 'cron',
      'cron': <String, dynamic>{
        // 多打的空格不该让后端判非法：Vixie 本身允许连续空白。
        'expression': expression.trim().split(RegExp(r'\s+')).join(' '),
        'time_zone': _zone(timeZone),
      },
    };

/// 五段字段各自的取值范围（`minute hour day-of-month month day-of-week`）。
///
/// day-of-week 给到 7：Vixie 里 0 和 7 都是周日。
class _CronField {
  final String label;
  final int min;
  final int max;

  const _CronField(this.label, this.min, this.max);
}

const List<_CronField> _cronFields = <_CronField>[
  _CronField('分钟', 0, 59),
  _CronField('小时', 0, 23),
  _CronField('日', 1, 31),
  _CronField('月', 1, 12),
  _CronField('星期', 0, 7),
];

/// 一次本地 cron 校验的结果。
class CronCheck {
  /// 能不能发。
  final bool ok;

  /// 给人看的一句话（不 ok 时是原因，ok 时是「解释这条规则」）。
  final String message;

  const CronCheck(this.ok, this.message);

  @override
  String toString() => message;
}

/// 保存前的本地校验。
///
/// 只做**语法**校验，不判断「下一次触发在什么时候」——那要一个真正的 cron 迭代器
/// 和时区库，自己写一遍就是给错投开门。语法错（段数不对、越界、乱码）挡在这里，
/// 语义错（比如 `0 0 31 2 *` 永远不触发）交给后端：
/// `schedule/create` 的 `timing` 描述是「Authoritative typed timing with at least
/// one future occurrence」，它会拒掉没有下一次的规则，并给出可读的错误码。
CronCheck validateCron(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return const CronCheck(false, 'cron 表达式不能为空');
  final parts = text.split(RegExp(r'\s+'));
  if (parts.length != 5) {
    return CronCheck(false, '要有五段（分 时 日 月 周），现在 ${parts.length} 段');
  }
  for (var i = 0; i < 5; i++) {
    final field = _cronFields[i];
    final error = _checkCronField(parts[i], field.label, field.min, field.max);
    if (error != null) return CronCheck(false, error);
  }
  return const CronCheck(true, '五段语法通过；具体触发时刻以后端计算为准');
}

/// 一段字段：`*`、数字、`a-b`、逗号列表、`/步长`。
String? _checkCronField(String field, String label, int min, int max) {
  if (field == '*') return null;
  for (final item in field.split(',')) {
    if (item.isEmpty) return '$label 段里有空的列表项';
    // 步长：`*/n`、`a-b/n`、`a/n`。
    final slash = item.split('/');
    if (slash.length > 2) return '$label 段「$item」的 / 多了';
    final body = slash[0];
    if (slash.length == 2) {
      final step = int.tryParse(slash[1]);
      if (step == null || step <= 0) return '$label 段「$item」的步长不是正整数';
    }
    if (body == '*') continue;
    final range = body.split('-');
    if (range.length > 2) return '$label 段「$item」的 - 多了';
    for (final bound in range) {
      final value = int.tryParse(bound);
      if (value == null) return '$label 段「$item」不是数字';
      if (value < min || value > max) return '$label 段「$item」超出 $min-$max';
    }
    if (range.length == 2) {
      final from = int.tryParse(range[0]) ?? 0;
      final to = int.tryParse(range[1]) ?? 0;
      if (from > to) return '$label 段「$item」的起点比终点大';
    }
  }
  return null;
}

/// 星期几在界面上的短名。索引 0 = 周一（ISO 1）。
const List<String> kWeekdayShortLabels = <String>['一', '二', '三', '四', '五', '六', '日'];

/// ISO 星期几 → 给人看的字（`3` → `周三`）。
String weekdayLabel(int isoWeekday) {
  final index = isoWeekday - 1;
  if (index < 0 || index >= kWeekdayShortLabels.length) return '周$isoWeekday';
  return '周${kWeekdayShortLabels[index]}';
}

/// 一组 ISO 星期几 → `周一、周三`。
String weekdaysLabel(List<int> isoWeekdays) =>
    (isoWeekdays.toSet().toList()..sort()).map(weekdayLabel).join('、');

/// 时区读不到时那句解释。**不写「暂不支持」**：原因要具体到「拿不到 IANA 名」，
/// 用户才知道这不是懒。
const String kNoTimeZoneNotice =
    '读不到本机的 IANA 时区名（Android 侧只给 CST 这类缩写，后端不认），'
    '所以定点 / 每天 / 每周 / cron 这四种带时区的规则暂时不能用。'
    '延时与固定间隔不受影响。';

String _two(int v) => v.toString().padLeft(2, '0');
