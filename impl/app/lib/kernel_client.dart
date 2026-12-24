// SPDX-License-Identifier: AGPL-3.0-only
/// 「DSH 内核版本」页的通道封装，走 `ai.dsh/host` 上的 9 个 `kernel*` 方法。
///
/// 与 [SandboxClient] 同样的分层：Dart 只做**通道调用 + 类型收窄 + 中文错误**，
/// 所有层包下载、校验、boot gate、原子提交与回滚都在原生 `:kernel_updater` 进程里。
/// 后台任务用 600ms 轮询 `kernelStatus` 拿阶段/进度/日志尾，不为它另开 EventChannel。
library kernel_client;

import 'dart:async';

import 'package:flutter/services.dart';

import 'icu_data_client.dart' show formatIcuBytes;

/// 轮询间隔（与沙箱安装页一致）。
const Duration kKernelPollInterval = Duration(milliseconds: 600);

/// 层占用/可用空间文案：与 `formatIcuBytes` 同口径（1 MiB），超过 1 GiB 用 GB。
String _formatStorage(int bytes) {
  const mib = 1024 * 1024;
  const gib = 1024 * mib;
  if (bytes >= gib) return '${(bytes / gib).toStringAsFixed(1)} GB';
  if (bytes >= mib) return '${(bytes / mib).toStringAsFixed(1)} MB';
  return '${(bytes / 1024).toStringAsFixed(0)} KB';
}

/// 内置镜像源列表，与 `src/updater/mirror-probe.mjs` 的 4 个源一一对应。
const List<KernelMirror> kKernelMirrors = <KernelMirror>[
  KernelMirror(id: 'auto', name: '自动最快', url: ''),
  KernelMirror(id: 'npmjs', name: 'npm 官方', url: 'https://registry.npmjs.org/'),
  KernelMirror(id: 'npmmirror', name: 'npmmirror', url: 'https://registry.npmmirror.com/'),
  KernelMirror(id: 'tencent', name: '腾讯云', url: 'https://mirrors.cloud.tencent.com/npm/'),
  KernelMirror(id: 'huawei', name: '华为云', url: 'https://repo.huaweicloud.com/repository/npm/'),
];

/// 与 `android/profile/layers/compat.json` 同步的版本适配基线。
///
/// 原生 `kernelProbe` 已透传各镜像实测的 `versions` / `distTags`，
/// [KernelMirror.fromMap] 优先消费实测值；本基线仅用于探测失败或离线兜底，
/// 避免版本列表空白。
const List<KernelVersionInfo> kKernelVersionCatalog = <KernelVersionInfo>[
  KernelVersionInfo(version: '0.3.0-rc.4', status: 'supported', buildId: '1e8afb6c4568ea37'),
  KernelVersionInfo(version: '0.3.0-rc.5', status: 'experimental', buildId: ''),
  KernelVersionInfo(version: '0.4.0-alpha.1', status: 'experimental', buildId: ''),
  KernelVersionInfo(version: '0.2.2-rc.1', status: 'supported', buildId: '57809cacfa853b42'),
];

/// dist-tag 徽章（`@deepseek-ai/dsh` 的发布标签）。
const Map<String, String> kKernelDistTags = <String, String>{
  'latest': '0.3.0-rc.4',
  'next': '0.3.0-rc.5',
  'alpha': '0.4.0-alpha.1',
};

/// 通道返回 `{ok:false,error:...}` 或 PlatformException 时抛出的中文异常。
class KernelClientException implements Exception {
  final String message;
  const KernelClientException(this.message);

  @override
  String toString() => message;
}

/// 镜像源探测结果。
class KernelMirror {
  final String id;
  final String name;
  final String url;
  final int latencyMs;
  final bool ok;
  final String error;
  final List<String> versions;
  final Map<String, String> distTags;

  const KernelMirror({
    required this.id,
    required this.name,
    required this.url,
    this.latencyMs = 0,
    this.ok = true,
    this.error = '',
    this.versions = const <String>[],
    this.distTags = const <String, String>{},
  });

  /// 是否已由探测实测（而非仅展示静态基线）。
  bool get probed => latencyMs > 0 || error.isNotEmpty;

  factory KernelMirror.fromMap(Map<String, dynamic> map) {
    String asString(Object? v) => v is String ? v : '';
    final rawVersions = map['versions'];
    final versions = <String>[];
    if (rawVersions is List) {
      for (final item in rawVersions) {
        if (item is String && item.isNotEmpty && !versions.contains(item)) {
          versions.add(item);
        }
      }
    }
    final rawTags = map['distTags'];
    final distTags = <String, String>{};
    if (rawTags is Map) {
      for (final entry in rawTags.entries) {
        if (entry.key is String && entry.value is String) {
          distTags[entry.key as String] = entry.value as String;
        }
      }
    }
    return KernelMirror(
      id: asString(map['id']),
      name: asString(map['name']),
      url: asString(map['url']),
      latencyMs: map['latencyMs'] is num ? (map['latencyMs'] as num).toInt() : 0,
      ok: map['ok'] != false,
      error: asString(map['error']),
      versions: versions,
      distTags: distTags,
    );
  }
}

/// 一个可选内核版本及其适配状态。
class KernelVersionInfo {
  final String version;
  final String status;
  final String buildId;

  const KernelVersionInfo({
    required this.version,
    required this.status,
    this.buildId = '',
  });

  bool get supported => status == 'supported';
  bool get experimental => status == 'experimental';

  factory KernelVersionInfo.fromMap(Map<String, dynamic> map) {
    final version = map['version'];
    final status = map['status'];
    return KernelVersionInfo(
      version: version is String ? version : '',
      status: status is String ? status : 'experimental',
      buildId: map['buildId'] is String ? map['buildId'] as String : '',
    );
  }
}

/// 更新任务的当前状态。字段与 `KernelUpdateStatus.toMap()` 一一对应。
class KernelStatus {
  final bool available;
  final String jobId;
  final String phase;
  final int progress;
  final String message;
  final String currentVersion;
  final String currentBuildId;
  final String targetVersion;
  final String targetBuildId;
  final String mirror;
  final int bytesDownloaded;
  final int bytesTotal;
  final List<String> logTail;
  final String error;
  final bool canRollback;
  final int updatedAt;

  /// 本次会话中本地记下的层来源（原生 status 不回传，按操作推断）。
  final String source;

  /// 上次清理释放的字节数（仅作提示；真实占用见 [activeBytes]）。
  final int freedBytes;

  /// 当前激活层目录字节数（`kernelStatus` 提供，0 = 未知/目录缺失）。
  final int activeBytes;

  /// 上一版本备份目录字节数（0 = 无备份）。
  final int previousBytes;

  /// filesDir 所在分区可用字节数（0 = 未知）。
  final int freeBytes;

  const KernelStatus({
    this.available = true,
    this.jobId = '',
    this.phase = 'idle',
    this.progress = 0,
    this.message = '',
    this.currentVersion = '',
    this.currentBuildId = '',
    this.targetVersion = '',
    this.targetBuildId = '',
    this.mirror = '',
    this.bytesDownloaded = 0,
    this.bytesTotal = 0,
    this.logTail = const <String>[],
    this.error = '',
    this.canRollback = false,
    this.updatedAt = 0,
    this.source = 'asset',
    this.freedBytes = 0,
    this.activeBytes = 0,
    this.previousBytes = 0,
    this.freeBytes = 0,
  });

  static const KernelStatus unavailable = KernelStatus(available: false, phase: 'unavailable');

  bool get busy =>
      phase == 'probing' ||
      phase == 'resolving' ||
      phase == 'downloading' ||
      phase == 'extracting' ||
      phase == 'packing' ||
      phase == 'verifying' ||
      phase == 'switching' ||
      phase == 'booting';

  bool get done => phase == 'done';
  bool get failed => phase == 'failed';
  bool get cancelled => phase == 'cancelled';
  bool get idle => !busy && !done && !failed && !cancelled;

  /// 阶段中文文案，绝不把英文枚举直接摆在界面上。
  String get phaseLabel {
    switch (phase) {
      case 'probing':
        return '正在探测镜像源';
      case 'resolving':
        return '正在解析依赖闭包';
      case 'downloading':
        return '正在下载内核层包';
      case 'extracting':
        return '正在解包依赖';
      case 'packing':
        return '正在重放垫片并打包';
      case 'verifying':
        return '正在校验与真机启动验证';
      case 'switching':
        return '正在切换内核层';
      case 'booting':
        return '正在重启运行时';
      case 'done':
        return '切换成功，运行时已重启';
      case 'failed':
        return '更新失败';
      case 'cancelled':
        return '已取消更新';
      case 'unavailable':
        return '当前平台不支持内核版本管理';
      default:
        return '空闲';
    }
  }

  String get sourceLabel {
    switch (source) {
      case 'online':
        return '在线更新';
      case 'offline':
        return '离线导入';
      case 'rollback':
        return '回退恢复';
      default:
        return '内置';
    }
  }

  String get bytesLabel {
    if (bytesTotal <= 0) {
      return bytesDownloaded > 0 ? formatIcuBytes(bytesDownloaded) : '—';
    }
    return '${formatIcuBytes(bytesDownloaded)} / ${formatIcuBytes(bytesTotal)}';
  }

  /// 当前版本卡的占用空间文案；原生未提供任何字节数时回落「由系统管理」。
  String get storageLabel {
    if (activeBytes <= 0 && previousBytes <= 0 && freeBytes <= 0) return '由系统管理';
    final parts = <String>[];
    if (activeBytes > 0) parts.add('当前层 ${_formatStorage(activeBytes)}');
    if (previousBytes > 0) parts.add('上一版本 ${_formatStorage(previousBytes)}');
    if (freeBytes > 0) parts.add('可用 ${_formatStorage(freeBytes)}');
    return parts.isEmpty ? '由系统管理' : parts.join(' · ');
  }

  /// 用于轮询去重：状态没变就不 setState，避免无意义的重建与测试 pumpAndSettle 卡住。
  String get signature => <String>[
        phase,
        '$progress',
        currentVersion,
        currentBuildId,
        targetVersion,
        targetBuildId,
        '$canRollback',
        '$bytesDownloaded',
        '$bytesTotal',
        '$activeBytes',
        '$previousBytes',
        '$freeBytes',
        error,
        message,
        logTail.join('\n'),
        source,
        '$freedBytes',
      ].join('|');

  KernelStatus copyWith({
    String? source,
    int? freedBytes,
    int? activeBytes,
    int? previousBytes,
    int? freeBytes,
  }) =>
      KernelStatus(
        available: available,
        jobId: jobId,
        phase: phase,
        progress: progress,
        message: message,
        currentVersion: currentVersion,
        currentBuildId: currentBuildId,
        targetVersion: targetVersion,
        targetBuildId: targetBuildId,
        mirror: mirror,
        bytesDownloaded: bytesDownloaded,
        bytesTotal: bytesTotal,
        logTail: logTail,
        error: error,
        canRollback: canRollback,
        updatedAt: updatedAt,
        source: source ?? this.source,
        freedBytes: freedBytes ?? this.freedBytes,
        activeBytes: activeBytes ?? this.activeBytes,
        previousBytes: previousBytes ?? this.previousBytes,
        freeBytes: freeBytes ?? this.freeBytes,
      );

  factory KernelStatus.fromMap(Map<String, dynamic> map, {String source = 'asset', int freedBytes = 0}) {
    int asInt(Object? v) => v is int
        ? v
        : (v is num ? v.toInt() : (v is String ? (int.tryParse(v) ?? 0) : 0));
    String asString(Object? v) => v is String ? v : '';
    final rawTail = map['logTail'];
    final logTail = <String>[];
    if (rawTail is List) {
      for (final line in rawTail) {
        if (line is String) logTail.add(line);
      }
    }
    final phase = asString(map['phase']);
    return KernelStatus(
      available: map['available'] != false,
      jobId: asString(map['jobId']),
      phase: phase.isEmpty ? 'idle' : phase,
      progress: asInt(map['progress']).clamp(0, 100),
      message: asString(map['message']),
      currentVersion: asString(map['currentVersion']),
      currentBuildId: asString(map['currentBuildId']),
      targetVersion: asString(map['targetVersion']),
      targetBuildId: asString(map['targetBuildId']),
      mirror: asString(map['mirror']),
      bytesDownloaded: asInt(map['bytesDownloaded']),
      bytesTotal: asInt(map['bytesTotal']),
      logTail: logTail,
      error: asString(map['error']),
      canRollback: map['canRollback'] == true,
      activeBytes: asInt(map['activeBytes']),
      previousBytes: asInt(map['previousBytes']),
      freeBytes: asInt(map['freeBytes']),
      updatedAt: asInt(map['updatedAt']),
      source: source,
      freedBytes: freedBytes,
    );
  }
}

/// `kernelProbe` 的回包。
class KernelProbeResult {
  final bool ok;
  final List<KernelMirror> mirrors;
  final String error;
  final String currentVersion;
  final String currentBuildId;
  final int cachedAt;

  /// 成功镜像的 versions 并集（来自 probe 作业结果，非静态 compat 基线）。
  final List<String> versions;

  /// 最快成功镜像的 dist-tags（来自 probe 作业结果）。
  final Map<String, String> distTags;

  const KernelProbeResult({
    required this.ok,
    this.mirrors = const <KernelMirror>[],
    this.error = '',
    this.currentVersion = '',
    this.currentBuildId = '',
    this.cachedAt = 0,
    this.versions = const <String>[],
    this.distTags = const <String, String>{},
  });

  /// 是否拿到了真实镜像版本列表（否则界面只回落 compat 基线）。
  bool get hasLiveVersions => versions.isNotEmpty;

  factory KernelProbeResult.fromMap(Map<String, dynamic> map) {
    final rawMirrors = map['mirrors'];
    final mirrors = <KernelMirror>[];
    if (rawMirrors is List) {
      for (final item in rawMirrors) {
        if (item is Map) mirrors.add(KernelMirror.fromMap(item.cast<String, dynamic>()));
      }
    }
    final rawVersions = map['versions'];
    final versions = <String>[];
    if (rawVersions is List) {
      for (final item in rawVersions) {
        if (item is String && item.isNotEmpty && !versions.contains(item)) versions.add(item);
      }
    }
    if (versions.isEmpty) {
      for (final m in mirrors) {
        if (!m.ok) continue;
        for (final v in m.versions) {
          if (!versions.contains(v)) versions.add(v);
        }
      }
    }
    final rawTags = map['distTags'];
    final distTags = <String, String>{};
    if (rawTags is Map) {
      for (final entry in rawTags.entries) {
        if (entry.key is String && entry.value is String) {
          distTags[entry.key as String] = entry.value as String;
        }
      }
    }
    if (distTags.isEmpty) {
      for (final m in mirrors) {
        if (m.ok && m.distTags.isNotEmpty) {
          distTags.addAll(m.distTags);
          break;
        }
      }
    }
    return KernelProbeResult(
      ok: map['ok'] == true,
      mirrors: mirrors,
      error: map['error'] is String ? map['error'] as String : '',
      currentVersion: map['currentVersion'] is String ? map['currentVersion'] as String : '',
      currentBuildId: map['currentBuildId'] is String ? map['currentBuildId'] as String : '',
      cachedAt: map['cachedAt'] is num ? (map['cachedAt'] as num).toInt() : 0,
      versions: versions,
      distTags: distTags,
    );
  }
}

/// `kernelStartUpdate` / `kernelImportLayer` / `kernelCancel` / `kernelRollback` /
/// `kernelCleanup` 的统一回包。
class KernelActionResult {
  final bool ok;
  final bool accepted;
  final String jobId;
  final String error;
  final int freedBytes;

  const KernelActionResult({
    this.ok = true,
    this.accepted = false,
    this.jobId = '',
    this.error = '',
    this.freedBytes = 0,
  });

  factory KernelActionResult.fromMap(Map<String, dynamic> map) {
    final ok = map['ok'] != false;
    final error = map['error'];
    return KernelActionResult(
      ok: ok,
      accepted: map['accepted'] == true,
      jobId: map['jobId'] is String ? map['jobId'] as String : '',
      error: error is String ? error : (ok ? '' : '内核操作失败，请重试'),
      freedBytes: map['freedBytes'] is num ? (map['freedBytes'] as num).toInt() : 0,
    );
  }
}

/// 解析 `major.minor.patch[-prerelease]`。非法输入回落到 0.0.0，不抛异常。
class _Semver {
  final int major;
  final int minor;
  final int patch;
  final List<String> pre;

  const _Semver(this.major, this.minor, this.patch, this.pre);

  static _Semver parse(String text) {
    final cleaned = text.trim().replaceFirst(RegExp(r'^v'), '');
    final main = cleaned.split('-').first;
    final pre = cleaned.contains('-') ? cleaned.substring(cleaned.indexOf('-') + 1) : '';
    final parts = main.split('.');
    int numAt(int i) => i < parts.length ? (int.tryParse(parts[i]) ?? 0) : 0;
    return _Semver(
      numAt(0),
      numAt(1),
      numAt(2),
      pre.isEmpty ? const <String>[] : pre.split('.'),
    );
  }
}

/// 比较两个内核版本：>0 表示 `a` 更新，<0 表示 `a` 更旧，0 表示同版本。
int compareKernelVersion(String a, String b) {
  final pa = _Semver.parse(a);
  final pb = _Semver.parse(b);
  if (pa.major != pb.major) return pa.major.compareTo(pb.major);
  if (pa.minor != pb.minor) return pa.minor.compareTo(pb.minor);
  if (pa.patch != pb.patch) return pa.patch.compareTo(pb.patch);
  if (pa.pre.isEmpty && pb.pre.isEmpty) return 0;
  if (pa.pre.isEmpty) return 1; // 正式版高于预发布版
  if (pb.pre.isEmpty) return -1;
  final len = pa.pre.length < pb.pre.length ? pa.pre.length : pb.pre.length;
  for (var i = 0; i < len; i++) {
    final x = int.tryParse(pa.pre[i]);
    final y = int.tryParse(pb.pre[i]);
    final cmp = x != null && y != null
        ? x.compareTo(y)
        : (x != null ? -1 : (y != null ? 1 : pa.pre[i].compareTo(pb.pre[i])));
    if (cmp != 0) return cmp;
  }
  return pa.pre.length.compareTo(pb.pre.length);
}

/// 目标版本相对当前版本应当显示的动作。
String kernelActionFor(String current, String target) {
  if (current.isNotEmpty && current == target) return 'current';
  final cmp = compareKernelVersion(target, current);
  if (cmp > 0) return 'update';
  if (cmp < 0) return 'downgrade';
  return 'replace';
}

String kernelActionLabel(String action) {
  switch (action) {
    case 'update':
      return '更新';
    case 'downgrade':
      return '回退';
    case 'replace':
      return '替换';
    default:
      return '当前使用';
  }
}

/// 9 个 `ai.dsh/host` 的 `kernel*` 方法封装。
class KernelClient {
  final MethodChannel channel;
  final Duration pollInterval;

  String _source = 'asset';
  int _freedBytes = 0;

  KernelClient({
    this.channel = const MethodChannel('ai.dsh/host'),
    this.pollInterval = kKernelPollInterval,
  });

  /// 当前状态。通道不可用时回落 [KernelStatus.unavailable]，不抛给 UI。
  Future<KernelStatus> status() async {
    try {
      final reply = await channel.invokeMethod<Map<dynamic, dynamic>>('kernelStatus');
      if (reply == null) return KernelStatus.unavailable;
      return KernelStatus.fromMap(
        reply.cast<String, dynamic>(),
        source: _source,
        freedBytes: _freedBytes,
      );
    } on MissingPluginException {
      return KernelStatus.unavailable;
    } on PlatformException catch (e) {
      throw KernelClientException(e.message ?? '读取内核状态失败');
    }
  }

  /// 探测镜像源（原生侧缓存 5 分钟）。全部源失败时**返回**带 ok=false 的结果，
  /// 让界面能显示每个源的失败原因，而不是只弹一句总错误。
  Future<KernelProbeResult> probe() async =>
      KernelProbeResult.fromMap(await _callMap('kernelProbe'));

  /// 开始在线更新 / 回退 / 替换。
  Future<KernelActionResult> startUpdate({
    String? version,
    String? mirror,
    bool confirmDowngrade = false,
  }) async {
    final args = <String, dynamic>{
      'confirmDowngrade': confirmDowngrade,
    };
    if (version != null && version.isNotEmpty) args['version'] = version;
    if (mirror != null && mirror.isNotEmpty) args['mirror'] = mirror;
    final result = await _callAction('kernelStartUpdate', args);
    if (result.ok && result.accepted) _source = 'online';
    return result;
  }

  /// 从系统文件选择器返回的 URI 导入本地层包。
  Future<KernelActionResult> importLayer(String uri) async {
    final result = await _callAction('kernelImportLayer', <String, dynamic>{'uri': uri});
    if (result.ok && result.accepted) _source = 'offline';
    return result;
  }

  /// 弹出系统文件选择器，返回 URI；用户取消时返回 null。
  Future<String?> pickLayerFile() async {
    try {
      return await channel.invokeMethod<String>('kernelPickLayerFile');
    } on MissingPluginException {
      throw const KernelClientException('当前平台不支持选择本地层包');
    } on PlatformException catch (e) {
      throw KernelClientException(e.message ?? '无法打开文件选择器');
    }
  }

  /// 取消进行中的更新任务。
  Future<KernelActionResult> cancel() => _callAction('kernelCancel');

  /// 回退到上一版本。
  Future<KernelActionResult> rollback() async {
    final result = await _callAction('kernelRollback');
    if (result.ok && result.accepted) _source = 'rollback';
    return result;
  }

  /// 清理旧版本备份与孤儿 staging，返回释放字节数。
  Future<KernelActionResult> cleanup() async {
    final result = await _callAction('kernelCleanup');
    if (result.ok) _freedBytes = result.freedBytes;
    return result;
  }

  /// 读取完整更新日志（最多 256 KB）。
  Future<String> log() async {
    final map = await _callMap('kernelLog');
    final text = map['log'];
    return text is String ? text : '';
  }

  /// 600ms 轮询状态，直到 [stopWhenIdle] 为真或订阅被取消。
  Stream<KernelStatus> watchStatus({bool stopWhenIdle = false}) async* {
    while (true) {
      final current = await status();
      yield current;
      if (stopWhenIdle && !current.busy) break;
      await Future<void>.delayed(pollInterval);
    }
  }

  Future<Map<String, dynamic>> _callMap(String method, [Map<String, dynamic>? args]) async {
    try {
      final reply = await channel.invokeMethod<Map<dynamic, dynamic>>(method, args);
      if (reply == null) {
        throw const KernelClientException('内核通道没有返回数据');
      }
      return reply.cast<String, dynamic>();
    } on MissingPluginException {
      throw const KernelClientException('当前平台不支持内核版本管理');
    } on PlatformException catch (e) {
      throw KernelClientException(e.message ?? '内核操作失败');
    } on KernelClientException {
      rethrow;
    } catch (e) {
      throw KernelClientException('内核操作失败：$e');
    }
  }

  Future<KernelActionResult> _callAction(String method, [Map<String, dynamic>? args]) async {
    try {
      return KernelActionResult.fromMap(await _callMap(method, args));
    } on KernelClientException catch (e) {
      return KernelActionResult(ok: false, error: e.message);
    }
  }
}
