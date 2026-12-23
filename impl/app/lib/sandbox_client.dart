// SPDX-License-Identifier: AGPL-3.0-only
/// 「轻量版 Linux 沙箱」的读写入口，走 `ai.dsh/host` 的四个方法。
///
/// 这一层只做**通道调用 + 类型收窄**：原生侧的 `SandboxManager` 才知道
/// filesDir、线程、下载校验与解压；Dart 侧只需要一个能显示的快照。
///
/// 为什么轮询而不是事件流：安装是「下载 27 MB → 解压 4 千多个条目 → apt 装
/// git/Python」的后台任务，原生侧用的是 `MethodChannel`。界面只要「阶段 +
/// 百分比 + 错误」三个数，600ms 轮询的代价远小于为它开一条 EventChannel。
library sandbox_client;

import 'package:flutter/services.dart';

import 'icu_data_client.dart' show formatIcuBytes;

/// Linux 沙箱的当前状态。字段名与原生 `SandboxManager.status()` 的回包一一对应。
class SandboxStatus {
  /// 平台是否有这条通道（桌面 / `flutter test` 没有原生侧时为 false）。
  final bool available;

  /// **只有 `.dsh-ready` 存在才为 true** —— 解压完但 apt 没装好不算。
  final bool ready;

  /// `idle` / `downloading` / `extracting` / `installing` / `ready` / `failed`。
  final String phase;

  /// 0..100（下载/解压进度；ready 时为 100）。
  final int progress;

  /// 失败原因（中文，可直接显示）。空串 = 没有错误。
  final String error;

  /// rootfs 占用字节数（ready / 已解压基础时有值）。
  final int sizeBytes;

  final int receivedBytes;
  final int totalBytes;

  /// 设备上的 rootfs 绝对路径（`filesDir/sandbox/rootfs`）。
  final String rootfsPath;

  /// 基础发行版版本（`bookworm`）。
  final String version;

  const SandboxStatus({
    required this.available,
    required this.ready,
    required this.phase,
    required this.progress,
    required this.error,
    required this.sizeBytes,
    required this.receivedBytes,
    required this.totalBytes,
    required this.rootfsPath,
    required this.version,
  });

  /// 通道不存在（桌面 / 测试）时的值。设置页据 [available] 显示「当前平台不适用」。
  static const SandboxStatus unavailable = SandboxStatus(
    available: false,
    ready: false,
    phase: 'unavailable',
    progress: 0,
    error: '',
    sizeBytes: 0,
    receivedBytes: 0,
    totalBytes: 0,
    rootfsPath: '',
    version: '',
  );

  /// 后台任务在跑（下载 / 解压 / 装工具）。按钮要换成「取消」。
  bool get busy =>
      phase == 'downloading' || phase == 'extracting' || phase == 'installing';

  bool get failed => phase == 'failed';
  bool get idle => !ready && !busy && !failed;

  /// 用与设置页其它体积相同的 1 MiB 口径格式化。
  String get sizeLabel => formatIcuBytes(sizeBytes);

  factory SandboxStatus.fromMap(Map<String, dynamic> map) {
    int asInt(Object? v) => v is int ? v : (v is num ? v.toInt() : 0);
    String asString(Object? v) => v is String ? v : '';
    final availableRaw = map['available'];
    return SandboxStatus(
      available: availableRaw is bool ? availableRaw : true,
      ready: map['ready'] == true,
      phase: asString(map['phase']).isEmpty ? 'idle' : asString(map['phase']),
      progress: asInt(map['progress']).clamp(0, 100),
      error: asString(map['error']),
      sizeBytes: asInt(map['sizeBytes']),
      receivedBytes: asInt(map['receivedBytes']),
      totalBytes: asInt(map['totalBytes']),
      rootfsPath: asString(map['rootfsPath']),
      version: asString(map['version']),
    );
  }
}

/// 沙箱配置（持久化在原生 `filesDir/sandbox_config.json`）。
///
/// 字段固定为枚举字符串，非法值一律回落默认 —— 与原生 `SandboxConfig.Config`
/// 的校验规则逐条一致。没有通道（桌面 / 测试）时用 [SandboxConfig.defaults]。
class SandboxConfig {
  /// 历史协议字段（默认 true）。终端与 AI 命令只走 Linux 沙箱、不再回退系统
  /// shell，所以 UI 与保存逻辑都不再修改它；保留字段只为与原生配置读写兼容。
  ///
  /// 0.1.59 起沙箱**始终启用**：原生 `SandboxConfig` 会把 `enabled` 强制为
  /// `true`（旧配置里的 `false` 自动迁移、`sandboxSetConfig` 忽略 `false`），
  /// UI 也没有任何入口能发出 `false`。这里的解析逻辑保留只为兼容旧回包/旧测试。
  final bool enabled;

  /// `root` | `workspace`（交互终端默认登录目录）。
  final String defaultCwd;

  /// `aliyun` | `tuna` | `official`。
  final String aptMirror;

  /// `default` | `alidns` | `114` | `google`。
  final String dns;

  /// `Asia/Shanghai` | `UTC`。
  final String timezone;

  const SandboxConfig({
    this.enabled = true,
    this.defaultCwd = 'root',
    this.aptMirror = 'aliyun',
    this.dns = 'default',
    this.timezone = 'Asia/Shanghai',
  });

  /// 默认配置（与原生默认值一致）。
  const SandboxConfig.defaults() : this();

  static const Set<String> defaultCwdValues = {'root', 'workspace'};
  static const Set<String> aptMirrorValues = {'aliyun', 'tuna', 'official'};
  static const Set<String> dnsValues = {'default', 'alidns', '114', 'google'};
  static const Set<String> timezoneValues = {'Asia/Shanghai', 'UTC'};

  factory SandboxConfig.fromMap(Map<String, dynamic>? map) {
    final m = map ?? const <String, dynamic>{};
    final enabledRaw = m['enabled'];
    final bool enabled;
    if (enabledRaw is bool) {
      enabled = enabledRaw;
    } else if (enabledRaw is String) {
      final text = enabledRaw.trim().toLowerCase();
      enabled = text == 'false' ? false : true;
    } else {
      enabled = true;
    }
    String pick(String key, Set<String> allowed, String fallback) {
      final value = m[key];
      if (value is String) {
        final trimmed = value.trim();
        if (allowed.contains(trimmed)) return trimmed;
      }
      return fallback;
    }

    return SandboxConfig(
      enabled: enabled,
      defaultCwd: pick('defaultCwd', defaultCwdValues, 'root'),
      aptMirror: pick('aptMirror', aptMirrorValues, 'aliyun'),
      dns: pick('dns', dnsValues, 'default'),
      timezone: pick('timezone', timezoneValues, 'Asia/Shanghai'),
    );
  }

  /// 序列化为通道字段。`enabled` 仍会带上（协议兼容），但原生侧恒强制为
  /// `true`，这里传 `false` 也不会真正禁用沙箱。
  Map<String, dynamic> toMap() => <String, dynamic>{
        'enabled': enabled,
        'defaultCwd': defaultCwd,
        'aptMirror': aptMirror,
        'dns': dns,
        'timezone': timezone,
      };

  /// 复制并覆盖字段；非法枚举值回落到当前字段值（不产生非法配置）。
  SandboxConfig copyWith({
    bool? enabled,
    String? defaultCwd,
    String? aptMirror,
    String? dns,
    String? timezone,
  }) {
    String sanitize(String? value, Set<String> allowed, String fallback) =>
        value != null && allowed.contains(value) ? value : fallback;
    return SandboxConfig(
      enabled: enabled ?? this.enabled,
      defaultCwd: sanitize(defaultCwd, defaultCwdValues, this.defaultCwd),
      aptMirror: sanitize(aptMirror, aptMirrorValues, this.aptMirror),
      dns: sanitize(dns, dnsValues, this.dns),
      timezone: sanitize(timezone, timezoneValues, this.timezone),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is SandboxConfig &&
      other.enabled == enabled &&
      other.defaultCwd == defaultCwd &&
      other.aptMirror == aptMirror &&
      other.dns == dns &&
      other.timezone == timezone;

  @override
  int get hashCode => Object.hash(enabled, defaultCwd, aptMirror, dns, timezone);

  @override
  String toString() =>
      'SandboxConfig(enabled: $enabled, defaultCwd: $defaultCwd, '
      'aptMirror: $aptMirror, dns: $dns, timezone: $timezone)';
}

/// `ai.dsh/host` 上 Linux 沙箱的四条命令。
///
/// 通道异常（`MissingPluginException` / 平台错误）一律回 [SandboxStatus.unavailable]，
/// 不抛给 UI：桌面与测试里这条通道不存在，「不适用」是正确答案。
/// **这里刻意不加 `.timeout()`**：`flutter_test` 的默认 messenger 返回永不完成的
/// Future，加了会在 teardown 留 pending Timer（与 [IcuDataClient] 同一原因）。
class SandboxClient {
  const SandboxClient({this.channel = const MethodChannel('ai.dsh/host')});

  final MethodChannel channel;

  /// 读快照。
  Future<SandboxStatus> status() => _call('sandboxStatus');

  /// 开始安装（立刻返回当前快照，随后靠 [status] 轮询进度）。
  Future<SandboxStatus> install() => _call('sandboxInstall');

  /// 取消安装。原生侧回 `{cancelled, status}`，这里取 `status`。
  Future<SandboxStatus> cancel() async {
    try {
      final map = await channel.invokeMapMethod<String, dynamic>('sandboxCancel');
      return _unwrapStatus(map);
    } on MissingPluginException {
      return SandboxStatus.unavailable;
    } on PlatformException {
      return SandboxStatus.unavailable;
    }
  }

  /// 删除整个沙箱。
  ///
  /// 与 [status] 不同：`PlatformException`（删不掉的原因）原样抛给调用方，
  /// 设置页要把它显示出来；静默回 `unavailable` 会让用户以为删成功了。
  Future<SandboxStatus> remove() async {
    try {
      final map = await channel.invokeMapMethod<String, dynamic>('sandboxRemove');
      return _unwrapStatus(map);
    } on MissingPluginException {
      return SandboxStatus.unavailable;
    }
  }

  /// 读沙箱配置。通道缺失/异常一律回 [SandboxConfig.defaults]，不抛给 UI。
  Future<SandboxConfig> getConfig() async {
    try {
      final map = await channel.invokeMapMethod<String, dynamic>('sandboxGetConfig');
      if (map == null) return const SandboxConfig.defaults();
      return SandboxConfig.fromMap(map);
    } on MissingPluginException {
      return const SandboxConfig.defaults();
    } on PlatformException {
      return const SandboxConfig.defaults();
    }
  }

  /// 保存沙箱配置。
  ///
  /// 返回 `true` = 原生侧确认保存成功（回包 `ok:true`）；通道不存在、平台异常、
  /// 回包为 null 或 `ok:false` 一律 `false`。**不抛给 UI**：设置页只需要知道
  /// 有没有保存成功。原生回包同时带回规范化后的配置与 `applyWarning`（磁盘应用
  /// 警告，不阻塞保存）；需要刷新展示时重新 [getConfig] 即可。
  Future<bool> setConfig(SandboxConfig config) async {
    try {
      final map = await channel.invokeMapMethod<String, dynamic>(
        'sandboxSetConfig',
        config.toMap(),
      );
      if (map == null) return false;
      final ok = map['ok'];
      if (ok is bool) return ok;
      return map.containsKey('enabled');
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<SandboxStatus> _call(String method) async {
    try {
      final map = await channel.invokeMapMethod<String, dynamic>(method);
      if (map == null) return SandboxStatus.unavailable;
      return SandboxStatus.fromMap(map);
    } on MissingPluginException {
      return SandboxStatus.unavailable;
    } on PlatformException {
      return SandboxStatus.unavailable;
    }
  }

  /// 兼容两种回包：直接的 status map，或 `{removed/cancelled, status: {...}}`。
  SandboxStatus _unwrapStatus(Map<String, dynamic>? map) {
    if (map == null) return SandboxStatus.unavailable;
    final nested = map['status'];
    if (nested is Map) {
      return SandboxStatus.fromMap(nested.cast<String, dynamic>());
    }
    return SandboxStatus.fromMap(map);
  }
}
