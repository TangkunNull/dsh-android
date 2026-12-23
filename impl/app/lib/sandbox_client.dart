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
