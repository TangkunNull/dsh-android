/// 会话归档集的数据源与写入口。
///
/// 归档状态**不是** `SessionSummary` 上的字段：`session.list` 的每一行没有
/// `archived`，归档集合在 workspace registry 里（与 session 列表独立）。所以
/// 本地持有一份 `archivedIds`，启动时通过桥的 `workspace-state` 读一次
/// `workspace/follow` 的 baseline，写操作走 `workspace/archiveSession` /
/// `workspace/unarchiveSession`，两边返回的都是**完整集合**，成功时整体替换。
library archive_store;

import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import 'harness_client.dart';
import 'unix_bridge.dart';

/// 把桥/后端错误翻成一句可读原因。
///
/// 错误码必须透出来：`workspace/session-active`（会话在跑，需要 stopActivity）
/// 与 `workspace-state-timeout`（基线读超时）指向完全不同的下一步，吞掉 code
/// 只会让用户和排查的人都靠猜。
String describeArchiveError(Object error) {
  if (error is HarnessCommandError) {
    final message = error.message.trim();
    return message.isEmpty ? error.code : '${error.code}: $message';
  }
  if (error is TimeoutException) {
    final message = error.message?.trim() ?? '';
    return message.isEmpty ? '等待回复超时' : '等待回复超时：$message';
  }
  return '$error';
}

/// 一次归档 / 恢复操作的结果。
class ArchiveOpResult {
  /// 操作成功（本地集合已整体替换为服务端返回的集合）。
  final bool ok;

  /// 失败时的可读原因（成功时为 null）。
  final String? error;

  const ArchiveOpResult._(this.ok, this.error);

  const ArchiveOpResult.success() : this._(true, null);

  const ArchiveOpResult.failure(String message) : this._(false, message);
}

/// 维护本机已知的归档集合，并提供归档 / 恢复两个写入口。
///
/// 它继承 [ChangeNotifier]：列表页监听它，写操作成功或基线加载完成时自动重建
/// 视图。注入方式与 `SettingsStore` 一致（谁拥有谁传下来），不自己造全局单例。
class ArchiveStore extends ChangeNotifier {
  ArchiveStore(this._bridge);

  /// 桥为 null 表示这个形态没有内嵌运行时（桌面预览 / 某些测试）。
  final HarnessBridge? _bridge;

  final Set<String> _archivedIds = <String>{};
  bool _loaded = false;
  bool _disposed = false;
  String? _loadError;
  Future<bool>? _inFlightLoad;

  /// `sessions` 那条命令给的 20 秒同样的预算：首次调用会被 harness 挂住等
  /// gateway attach（实测 8–15 秒）。超时只管「连上了却不回」。
  static const Duration requestTimeout = Duration(seconds: 20);

  /// 当前归档集合（只读视图）。
  Set<String> get archivedIds => UnmodifiableSetView<String>(_archivedIds);

  /// 是否已经尝试过读基线（成功或失败都算）。
  bool get loaded => _loaded;

  /// 基线读取失败的原文；成功或还没读时为 null。
  String? get loadError => _loadError;

  /// 这个形态有没有归档数据源。
  bool get supported => _bridge != null;

  bool isArchived(String id) => _archivedIds.contains(id);

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  /// 在途请求可能比页面活得久（退出/换 bridge 时 dispose）：dispose 之后不再
  /// 通知监听者，否则 ChangeNotifier 会在调试模式直接断言失败。
  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// 读初始基线（`workspace-state`）。
  ///
  /// 失败**不抛**：把原因记进 [loadError]，集合保持上一次已知值（启动时是空
  /// 集合），主流程（会话列表）照常显示。同一个调用在途时复用同一个 future，
  /// 避免启动重试把 bridge 打出一串并行的 `workspace-state`。
  Future<bool> load() {
    final running = _inFlightLoad;
    if (running != null) return running;
    final future = _load();
    _inFlightLoad = future;
    return future.whenComplete(() {
      if (identical(_inFlightLoad, future)) _inFlightLoad = null;
    });
  }

  Future<bool> _load() async {
    final bridge = _bridge;
    if (bridge == null) {
      _loaded = true;
      _loadError = null;
      _archivedIds.clear();
      _notify();
      return false;
    }
    try {
      final reply = await bridge.request(
        <String, dynamic>{'t': 'workspace-state'},
        timeout: requestTimeout,
      );
      _apply(_archivedIdsFrom(reply, 'workspace-state'));
      return true;
    } catch (error) {
      // 失败不阻塞主流程：保留上一次已知集合（启动时就是空的），只记原因。
      _loaded = true;
      _loadError = describeArchiveError(error);
      _notify();
      return false;
    }
  }

  /// 归档一个会话。[stopActivity] 为 true 时同时请求停掉它的 turn / 子智能体 /
  /// 后台任务 / 计划任务（会话正在运行时不带这个标记会被 `workspace/session-active`
  /// 拒绝）。
  Future<ArchiveOpResult> archive(String sessionId, {bool stopActivity = false}) {
    final request = <String, dynamic>{'sessionId': sessionId};
    if (stopActivity) request['stopActivity'] = true;
    return _write('archiveSession', request);
  }

  /// 恢复一个已归档的会话。
  Future<ArchiveOpResult> unarchive(String sessionId) {
    return _write('unarchiveSession', <String, dynamic>{'sessionId': sessionId});
  }

  Future<ArchiveOpResult> _write(String method, Map<String, dynamic> request) async {
    final bridge = _bridge;
    if (bridge == null) {
      return const ArchiveOpResult.failure('没有连接运行时，无法修改归档状态');
    }
    try {
      final reply = await bridge.request(
        <String, dynamic>{
          't': 'rpc',
          'ns': 'workspace',
          'method': method,
          // args 的 key 是方法形参名 `request`（typert 按源码签名校验，见
          // `session_repository.dart` 里 `session/create` 的同一条注释）。
          'args': <String, dynamic>{'request': request},
        },
        timeout: requestTimeout,
      );
      _apply(_archivedIdsFrom(reply, method));
      return const ArchiveOpResult.success();
    } catch (error) {
      return ArchiveOpResult.failure(describeArchiveError(error));
    }
  }

  void _apply(Set<String> next) {
    _archivedIds
      ..clear()
      ..addAll(next);
    _loaded = true;
    _loadError = null;
    _notify();
  }

  /// 从回复帧里取完整归档集合。字段缺失 / 形状不对时抛 [FormatException]，
  /// 由调用方翻成可读原因，而不是悄悄当成空集合（那会把所有归档会话又放出来）。
  Set<String> _archivedIdsFrom(Map<String, dynamic> reply, String what) {
    final v = reply['v'];
    if (v is! Map) {
      throw FormatException('$what 回复缺少 v');
    }
    final raw = v['archivedSessionIds'];
    if (raw is! List) {
      throw FormatException('$what 回复缺少 v.archivedSessionIds');
    }
    return <String>{
      for (final item in raw)
        if (item is String && item.isNotEmpty) item,
    };
  }
}
