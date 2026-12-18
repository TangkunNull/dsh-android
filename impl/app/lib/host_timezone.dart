// SPDX-License-Identifier: AGPL-3.0-only
/// 设备时区：从原生侧读 IANA 名，供定时任务用。
///
/// 为什么必须问原生：`schedule/create` 的 `time_zone` 字段要求
/// 「Explicit UTC or IANA Area/Location zone」
/// （`dsh-schedule/lib/typert.host.js:1921` 附近的 `time_zone` 描述），而
/// Dart 的 `DateTime.timeZoneName` 在 Android 上给的是缩写（`CST`、`GMT+08:00`），
/// 后端一个都不认。按缩写猜成 `Asia/Shanghai` 会让「CST 到底是上海还是芝加哥」
/// 变成一次静默的错投 —— 比不支持更糟。
///
/// 所以这一层只做一件事：拿 `java.util.TimeZone.getDefault().id`（Android 上就是
/// `Asia/Shanghai` 这种 Area/Location），校验形状，不合格就返回 null 让调用方
/// 降级 —— **不猜**。
library host_timezone;

import 'package:flutter/services.dart';

/// 一次时区读取的结果。
class HostTimezone {
  /// IANA 名（`Asia/Shanghai`）或 `UTC`。
  final String id;

  /// 当前时刻该时区相对 UTC 的偏移（秒）。东八区是 28800。
  ///
  /// 只用于「按本机时间显示下一次投递」这类展示，不参与 `schedule/create`
  /// 的参数 —— 那边只认 [id]。
  final int offsetSeconds;

  const HostTimezone({required this.id, required this.offsetSeconds});

  /// 偏移是否为正（`+08:00`）。
  bool get eastOfUtc => offsetSeconds >= 0;

  /// `UTC+8` / `UTC-5` 这种给人看的写法（分钟级，不显示秒）。
  String get offsetLabel {
    final total = offsetSeconds ~/ 60;
    final sign = total < 0 ? '-' : '+';
    final abs = total.abs();
    final h = (abs ~/ 60).toString().padLeft(2, '0');
    final m = (abs % 60).toString().padLeft(2, '0');
    return 'UTC$sign$h:$m';
  }

  @override
  String toString() => '$id ($offsetLabel)';
}

/// `ai.dsh/host` 的 `timezone`。没有这条通道（桌面 / `flutter test`）时返回 null。
abstract class TimezoneSource {
  Future<HostTimezone?> read();
}

/// 走 `ai.dsh/host` 的真实实现。
class HostTimezoneSource implements TimezoneSource {
  const HostTimezoneSource({this.channel = const MethodChannel('ai.dsh/host')});

  final MethodChannel channel;

  @override
  Future<HostTimezone?> read() async {
    try {
      final value = await channel.invokeMapMethod<String, dynamic>('timezone');
      if (value == null) return null;
      final id = (value['id'] ?? '').toString();
      if (!isScheduleTimeZone(id)) return null;
      final offset = value['offsetSeconds'];
      return HostTimezone(
        id: id,
        offsetSeconds: offset is num ? offset.toInt() : 0,
      );
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }
}

/// 固定返回一个值的假实现（测试 / 预览用）。
class FakeTimezoneSource implements TimezoneSource {
  final HostTimezone? value;
  const FakeTimezoneSource(this.value);

  @override
  Future<HostTimezone?> read() async => value;
}

/// 这个字符串能不能当 `schedule` 的 `time_zone` 发出去。
///
/// 只放行两种：字面 `UTC`，和「至少一段 `/` 的 Area/Location」（`Asia/Shanghai`、
/// `America/Argentina/Buenos_Aires`、`Etc/GMT+8`）。缩写（`CST`）、空串、
/// `GMT+08:00` 一律拒 —— 后端不认，猜了就会错投。
bool isScheduleTimeZone(String id) {
  if (id == 'UTC') return true;
  // 段：字母开头，后面是字母/数字/_/-/+（`Etc/GMT+8` 需要 `+`）。
  final segment = RegExp(r'^[A-Za-z][A-Za-z0-9_+\-]*$');
  final parts = id.split('/');
  if (parts.length < 2) return false;
  return parts.every(segment.hasMatch);
}
