/// 自动化任务（`schedule` 命名空间）的 Dart 侧协议。
///
/// 走桥的通用直通（`{t:'rpc', ns:'schedule', method, args}`，见
/// `impl/src/host/bridge-server.mjs` 的 `case 'rpc'`），端点名形如
/// `schedule/list`。`args` 按**形参名**包一层 —— 这是 typert 的约定，不是本仓库
/// 发明的：`pmCall(l, 'listBundles', {})` 与 `account_client` 里的 RPC 都这么发。
///
/// 形参表以 `impl/node_modules/@deepseek-ai/dsh-schedule/lib/typert.host.js` 为准
/// （`TYPERT.invocations` 里各方法的 `parameters`）：
///
/// ```
/// schedule/list          params=['request']   ScheduleListRequest
/// schedule/catalog       params=[]            （无参）
/// schedule/view          params=['request']   { id }
/// schedule/create        params=['request']   ScheduleCreateRequest
/// schedule/edit          params=['request']   ScheduleEditRequest
/// schedule/history       params=['request']   ScheduleDeliveryHistoryRequest
/// schedule/run           params=['request']   { id }
/// schedule/deleteInactive params=[]           （无参）
/// schedule/deliveryLimits params=[]           （无参）
/// ```
///
/// 各请求体（同文件 `TYPERT.model.services[0].types`）：
///
/// ```ts
/// interface ScheduleListRequest { active?: boolean; limit?: number; offset?: number }
/// interface ScheduleCreateRequest {
///   title: string; prompt: string; timing: ScheduleTiming; target?: ScheduleTargetRequest }
/// type ScheduleEditRequest =
///   | { id: ScheduleId; action: 'update'; patch: SchedulePatch; expectedUpdatedAt?: string | null }
///   | { id: ScheduleId; action: 'delete'; expectedUpdatedAt?: string | null };
/// interface SchedulePatch {
///   title?: string; prompt?: string; timing?: ScheduleTiming;
///   target?: ScheduleTargetRequest; active?: boolean }
/// interface ScheduleDeliveryHistoryRequest { id: ScheduleId; limit: number; before?: MessageId }
/// ```
library schedule_api;

import 'harness_client.dart';

/// 一条投递记录（上游 `ScheduleDeliveryReceipt` + `prompt?`）。
class ScheduleDelivery {
  /// 计划投递的那一次（UTC RFC 3339）。
  final String scheduledAt;

  /// 会话真的收下来之后取的时间。
  final String deliveredAt;
  final String messageId;

  /// 收下这条投递的会话。
  final String targetSessionId;

  /// 投递时写进会话的正文（可能被裁剪掉，缺失时不显示）。
  final String? prompt;

  const ScheduleDelivery({
    required this.scheduledAt,
    required this.deliveredAt,
    required this.messageId,
    required this.targetSessionId,
    this.prompt,
  });

  factory ScheduleDelivery.fromJson(Map<String, dynamic> j) => ScheduleDelivery(
        scheduledAt: (j['scheduledAt'] ?? '').toString(),
        deliveredAt: (j['deliveredAt'] ?? '').toString(),
        messageId: (j['messageId'] ?? '').toString(),
        targetSessionId: (j['targetSessionId'] ?? '').toString(),
        prompt: j['prompt']?.toString(),
      );
}

/// 一条定时任务（上游 `ScheduleCatalogEntry`）。
///
/// ```ts
/// type ScheduleCatalogEntry = ScheduleRecord & {
///   target: ScheduleTarget; involvedSessionIds: SessionId[];
///   status: 'active' | 'paused' | 'ended';
///   createdAt?: string; updatedAt?: string;
///   executionActive?: true; deliveryFloorEndsAt?: string;
///   lastDelivery?: ScheduleDeliveryReceipt;
/// };
/// ```
///
/// `ScheduleRecord` 按 `kind` 分七种，字段各不同。这里把**展示要用到的**都收在
/// 一个类里（`kind` + 各自独有的几个字段），因为界面要的是一行字，不是七个类。
class ScheduleEntry {
  final String id;

  /// `after` / `at` / `every` / `daily` / `weekly` / `cron` / `rrule`。
  final String kind;
  final String title;
  final String prompt;

  /// `active` / `paused` / `ended`。
  final String status;

  /// 下一次（或唯一一次）投递的 UTC 时间。
  final String scheduledAt;
  final String? createdAt;
  final String? updatedAt;

  /// `after` 的一次性延时秒数。
  final int? afterSeconds;

  /// `every` 的固定间隔秒数。
  final int? everySeconds;

  /// `cron` 的表达式。
  final String? expression;

  /// `daily` / `weekly` / `cron` 的墙钟时间（`HH:mm`）与时区名。
  final String? time;
  final String? timeZone;

  /// `weekly` 的星期几（1=周一 … 7=周日，上游约定）。
  final List<int> weekdays;

  /// `rrule` 的原始规则串。
  final String? rrule;

  /// 投递去向：`session` / `new_once` / `new`。
  final String targetKind;
  final String? targetSessionId;
  final String? targetCwd;

  final ScheduleDelivery? lastDelivery;

  /// 最近一次投递还在队列里或正在跑（`executionActive`）。
  final bool executionActive;

  const ScheduleEntry({
    required this.id,
    this.kind = '',
    this.title = '',
    this.prompt = '',
    this.status = 'active',
    this.scheduledAt = '',
    this.createdAt,
    this.updatedAt,
    this.afterSeconds,
    this.everySeconds,
    this.expression,
    this.time,
    this.timeZone,
    this.weekdays = const [],
    this.rrule,
    this.targetKind = 'new_once',
    this.targetSessionId,
    this.targetCwd,
    this.lastDelivery,
    this.executionActive = false,
  });

  factory ScheduleEntry.fromJson(Map<String, dynamic> j) {
    final target = j['target'] is Map ? Map<String, dynamic>.from(j['target'] as Map) : null;
    final create = target?['create'] is Map ? Map<String, dynamic>.from(target!['create'] as Map) : null;
    final weekdays = ((j['weekdays'] as List?) ?? const [])
        .whereType<num>()
        .map((e) => e.toInt())
        .toList();
    return ScheduleEntry(
      id: (j['id'] ?? '').toString(),
      kind: (j['kind'] ?? '').toString(),
      title: (j['title'] ?? '').toString(),
      prompt: (j['prompt'] ?? '').toString(),
      status: (j['status'] ?? 'active').toString(),
      scheduledAt: (j['scheduledAt'] ?? '').toString(),
      createdAt: j['createdAt']?.toString(),
      updatedAt: j['updatedAt']?.toString(),
      afterSeconds: _intOrNull(j['afterSeconds']),
      everySeconds: _intOrNull(j['everySeconds']),
      expression: j['expression']?.toString(),
      time: j['time']?.toString(),
      timeZone: j['timeZone']?.toString(),
      weekdays: weekdays,
      rrule: j['rrule']?.toString(),
      targetKind: (target?['kind'] ?? 'new_once').toString(),
      targetSessionId: target?['sessionId']?.toString(),
      targetCwd: create?['cwd']?.toString(),
      lastDelivery: j['lastDelivery'] is Map
          ? ScheduleDelivery.fromJson(Map<String, dynamic>.from(j['lastDelivery'] as Map))
          : null,
      executionActive: j['executionActive'] == true,
    );
  }

  bool get active => status == 'active';
  bool get ended => status == 'ended';

  /// 启停只对活着（未结束）的任务有意义：`ended` 的任务不再排任何投递，
  /// 上游也不接受把已结束的任务改回 active。
  bool get canToggle => !ended;

  /// 规则的一行人话。**不翻译成 cron 的伪代码**（`every 3600s` 这种）：
  /// 用户要判断的是「它什么时候会再跑」，所以按 kind 说人话。
  String get ruleLabel {
    switch (kind) {
      case 'after':
        return '延时 ${_duration(afterSeconds ?? 0)}后投递（一次性）';
      case 'at':
        return '指定时间投递（一次性）';
      case 'every':
        return '每 ${_duration(everySeconds ?? 0)}';
      case 'daily':
        return '每天 ${time ?? '--:--'}${_tzLabel()}';
      case 'weekly':
        return '每周 ${_weekdayLabel()}${time != null ? ' $time' : ''}${_tzLabel()}';
      case 'cron':
        return 'cron ${expression ?? ''}${_tzLabel()}';
      case 'rrule':
        return 'rrule ${rrule ?? ''}';
      default:
        return kind.isEmpty ? '未知规则' : kind;
    }
  }

  /// 投递去向的人话。
  String get targetLabel {
    switch (targetKind) {
      case 'session':
        return '投递到会话 ${targetSessionId ?? ''}';
      case 'new_once':
        return '首次投递时新建会话（之后都投给它）${targetCwd != null ? ' · $targetCwd' : ''}';
      case 'new':
        return '每次投递都新建会话${targetCwd != null ? ' · $targetCwd' : ''}';
      default:
        return targetKind;
    }
  }

  String _tzLabel() => timeZone == null || timeZone!.isEmpty ? '' : '（${timeZone!}）';

  String _weekdayLabel() {
    const names = ['一', '二', '三', '四', '五', '六', '日'];
    if (weekdays.isEmpty) return '（未指定星期）';
    final parts = weekdays
        .where((d) => d >= 1 && d <= 7)
        .map((d) => '周${names[d - 1]}')
        .join('、');
    return parts;
  }

  static String _duration(int seconds) {
    if (seconds <= 0) return '0 分钟';
    if (seconds % 3600 == 0) return '${seconds ~/ 3600} 小时';
    if (seconds % 60 == 0) return '${seconds ~/ 60} 分钟';
    return '$seconds 秒';
  }
}

/// `schedule/list` 的一页。
class ScheduleList {
  final List<ScheduleEntry> items;

  /// 命中的总数（可能大于本页条数）。
  final int total;
  final int shown;
  final int limit;
  final int offset;

  const ScheduleList({
    this.items = const [],
    this.total = 0,
    this.shown = 0,
    this.limit = 0,
    this.offset = 0,
  });

  factory ScheduleList.fromJson(Map<String, dynamic> j) {
    final raw = (j['items'] as List?) ?? const [];
    return ScheduleList(
      items: raw
          .whereType<Map>()
          .map((e) => ScheduleEntry.fromJson(Map<String, dynamic>.from(e)))
          .toList(),
      total: _int(j['total']),
      shown: _int(j['shown']),
      limit: _int(j['limit']),
      offset: _int(j['offset']),
    );
  }
}

/// `schedule/history` 的一页投递记录（上游 `ScheduleDeliveryHistoryPage`）。
class ScheduleHistory {
  final String id;

  /// 最新在前。
  final List<ScheduleDelivery> records;

  /// 更早的记录根本没存（任务建立时就关掉了历史）。
  final bool earlierRecordsUnavailable;

  /// 更早的记录被保留策略清掉了。
  final bool earlierRecordsPruned;

  /// 保留策略（天 / 条）。
  final int retentionDays;
  final int retentionRecords;
  final String? nextBefore;

  /// 任务不存在或游标不存在时的 `code`（`schedule_not_found` /
  /// `delivery_cursor_not_found`），正常页为 null。
  final String? code;

  const ScheduleHistory({
    this.id = '',
    this.records = const [],
    this.earlierRecordsUnavailable = false,
    this.earlierRecordsPruned = false,
    this.retentionDays = 0,
    this.retentionRecords = 0,
    this.nextBefore,
    this.code,
  });

  factory ScheduleHistory.fromJson(Map<String, dynamic> j) {
    final raw = (j['records'] as List?) ?? const [];
    final retention = j['retention'] is Map ? Map<String, dynamic>.from(j['retention'] as Map) : null;
    return ScheduleHistory(
      id: (j['id'] ?? '').toString(),
      records: raw
          .whereType<Map>()
          .map((e) => ScheduleDelivery.fromJson(Map<String, dynamic>.from(e)))
          .toList(),
      earlierRecordsUnavailable: j['earlierRecordsUnavailable'] == true,
      earlierRecordsPruned: j['earlierRecordsPruned'] == true,
      retentionDays: _int(retention?['days']),
      retentionRecords: _int(retention?['records']),
      nextBefore: j['nextBefore']?.toString(),
      code: j['code']?.toString(),
    );
  }
}

/// 一次 `schedule/edit` 的结果。
///
/// 上游返回值是一个联合类型，没有统一的 `ok` 字段：
///
/// ```ts
/// type ScheduleEditResult = ScheduleCatalogEntry
///   | { id; deleted: true }
///   | { id; code: 'schedule_not_found' }
///   | { id; code: 'schedule_conflict' };
/// ```
///
/// 所以这里按「有没有 `code`」判定，而不是猜 `changed`。
class ScheduleEditResult {
  /// 更新成功时的新条目。
  final ScheduleEntry? entry;
  final bool deleted;
  final String? code;

  const ScheduleEditResult({this.entry, this.deleted = false, this.code});

  factory ScheduleEditResult.fromJson(Map<String, dynamic> j) {
    final code = j['code']?.toString();
    final deleted = j['deleted'] == true;
    // 条目本身也带 `id`，靠「有 kind 且没有 code」区分「返回了任务」。
    final looksLikeEntry = code == null && !deleted && (j['kind'] ?? '').toString().isNotEmpty;
    return ScheduleEditResult(
      entry: looksLikeEntry ? ScheduleEntry.fromJson(j) : null,
      deleted: deleted,
      code: code,
    );
  }

  bool get ok => code == null;

  /// 失败原因的人话。
  String get failureLabel {
    switch (code) {
      case 'schedule_not_found':
        return '这个任务已经不存在了（可能被别处删除）';
      case 'schedule_conflict':
        return '任务已被别处修改，请刷新后重试';
      default:
        return code ?? '未知原因';
    }
  }
}

/// 自动化任务的 RPC 客户端。失败时抛 [HarnessCommandError]（带 `code`）。
///
/// 读操作在「后端刚起、gateway 还没 attach」时会被挂住，与 `sessions` 同一类
/// 预算；写操作多留一点，因为 `create` 要落盘并排队。
class ScheduleApi {
  final HarnessBridge bridge;

  const ScheduleApi(this.bridge);

  static const Duration readTimeout = Duration(seconds: 30);
  static const Duration mutateTimeout = Duration(seconds: 60);

  Future<Object?> _call(
    String method, {
    Map<String, dynamic>? request,
    Duration timeout = readTimeout,
  }) async {
    final frame = await bridge.request(
      <String, dynamic>{
        't': 'rpc',
        'ns': 'schedule',
        'method': method,
        // 无形参的方法（`catalog` / `deliveryLimits` / `deleteInactive`）必须发
        // 空对象：多塞一个 `request` 会被 typert 判成 `arguments-invalid`。
        'args': <String, dynamic>{
          if (request != null) 'request': request,
        },
      },
      timeout: timeout,
    );
    return frame['v'];
  }

  /// 一页任务。`request` 省略即为 `{}`（全部、默认页大小）。
  Future<ScheduleList> list({
    bool? active,
    int? limit,
    int? offset,
  }) async {
    final v = await _call(
      'list',
      request: <String, dynamic>{
        if (active != null) 'active': active,
        if (limit != null) 'limit': limit,
        if (offset != null) 'offset': offset,
      },
    );
    if (v is! Map) throw const ScheduleListParseError('list 回复缺少对象');
    return ScheduleList.fromJson(Map<String, dynamic>.from(v));
  }

  /// 全部任务，不分页（`catalog` 无参）。列表页用 [list] 就够；这里留给
  /// 需要「一次拿全」的调用方。
  Future<List<ScheduleEntry>> catalog() async {
    final v = await _call('catalog');
    if (v is! List) return const <ScheduleEntry>[];
    return v
        .whereType<Map>()
        .map((e) => ScheduleEntry.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  /// 启用 / 停用。载荷是 `SchedulePatch.active`：上游把「暂停」表达成一次
  /// `update` + `active: false`，没有独立的 pause 方法。
  ///
  /// `expectedUpdatedAt` 故意不发：手机上是「看到什么改什么」，一次性列表可能
  /// 已经旧了几十秒，带上旧时间戳会把正常操作判成 `schedule_conflict`。
  Future<ScheduleEditResult> setActive(String id, bool active) =>
      _edit(<String, dynamic>{
        'id': id,
        'action': 'update',
        'patch': <String, dynamic>{'active': active},
      });

  /// 删除（`action: 'delete'`）。
  Future<ScheduleEditResult> delete(String id) =>
      _edit(<String, dynamic>{'id': id, 'action': 'delete'});

  /// 编辑标题 / 内容 / 定时（`action: 'update'` + `patch`）。
  ///
  /// `patch` 的字段表照 `typert.host.js` 的 `ScheduleEditRequest.update.patch`：
  ///
  /// ```ts
  /// patch: {
  ///   title?: string; prompt?: string;
  ///   timing?: ScheduleTiming;      // 换规则，后端据此重算下一次
  ///   target?: ScheduleTargetRequest;
  ///   active?: boolean;
  /// }
  /// ```
  ///
  /// **没传的字段就是不变**（`revisedTask` 只覆盖 present 的键）。这一点对界面
  /// 很重要：`timing` 一旦传了，后端就按新规则重算 `scheduledAt` —— `after` /
  /// `every` 是从"现在"重新起算的，用户只改了个标题却把下一次触发往后推了半小时，
  /// 是那种"看起来保存成功、行为却变了"的坑。所以调用方只在**真的改了时间**时才
  /// 传 [timing]。
  ///
  /// `expectedUpdatedAt` 同样不发，理由与 [setActive] 一致：手机上是"看到什么改
  /// 什么"，列表可能是几十秒前拉的，带上旧时间戳会把正常保存判成
  /// `schedule_conflict`（冲突本身是有用的信号，但在这里它只会拦掉正确操作）。
  Future<ScheduleEditResult> update({
    required String id,
    String? title,
    String? prompt,
    Map<String, dynamic>? timing,
  }) {
    final patch = <String, dynamic>{
      if (title != null) 'title': title,
      if (prompt != null) 'prompt': prompt,
      if (timing != null) 'timing': timing,
    };
    if (patch.isEmpty) {
      // 上游对空 patch 是 `invalid_rule`（`An update patch requires at least one
      // field.`）。本地先拦：一个必然被拒的请求没有发出去的价值。
      throw const ScheduleListParseError('没有要改的字段');
    }
    return _edit(<String, dynamic>{'id': id, 'action': 'update', 'patch': patch});
  }

  Future<ScheduleEditResult> _edit(Map<String, dynamic> request) async {
    final v = await _call('edit', request: request, timeout: mutateTimeout);
    if (v is! Map) throw const ScheduleListParseError('edit 回复缺少对象');
    return ScheduleEditResult.fromJson(Map<String, dynamic>.from(v));
  }

  /// 新建。
  ///
  /// 形参就是 `ScheduleCreateRequest` 的四个字段：`title` / `prompt` / `timing`
  /// 必填，`target` 可省 —— 省了就是 `{kind:'new_once'}`（后端源码
  /// `lib/index.js` 的 `this.resolveTarget(request.target ?? { kind: 'new_once' })`），
  /// 首次投递时自动建一个会话。手机端因此**不需要**先选工作区。
  Future<ScheduleEntry> create({
    required String title,
    required String prompt,
    required Map<String, dynamic> timing,
    Map<String, dynamic>? target,
  }) async {
    final v = await _call(
      'create',
      request: <String, dynamic>{
        'title': title,
        'prompt': prompt,
        'timing': timing,
        if (target != null) 'target': target,
      },
      timeout: mutateTimeout,
    );
    if (v is! Map) throw const ScheduleListParseError('create 回复缺少对象');
    return ScheduleEntry.fromJson(Map<String, dynamic>.from(v));
  }

  /// 一条任务的投递历史。`limit` 是必填形参（上限见上游 `versionListLimit`
  /// 之外的保留策略），给 20 够一屏。
  Future<ScheduleHistory> history(String id, {int limit = 20, String? before}) async {
    final v = await _call(
      'history',
      request: <String, dynamic>{
        'id': id,
        'limit': limit,
        if (before != null) 'before': before,
      },
    );
    if (v is! Map) throw const ScheduleListParseError('history 回复缺少对象');
    return ScheduleHistory.fromJson(Map<String, dynamic>.from(v));
  }

  /// 投递限额（两次「新建会话」投递之间的最小间隔，秒）。没有界面依赖它，
  /// 留给将来做「新建」表单的校验。
  Future<int> deliveryLimitSeconds() async {
    final v = await _call('deliveryLimits');
    if (v is! Map) return 0;
    return _int(Map<String, dynamic>.from(v)['newSessionIntervalSeconds']);
  }
}

/// 回包形状不对。与 [HarnessCommandError] 分开：那个是后端给的错误码，
/// 这个是「后端回了，但不是我们要的东西」，同样是失败，都不该安静吞掉。
class ScheduleListParseError implements Exception {
  final String message;
  const ScheduleListParseError(this.message);
  @override
  String toString() => message;
}

int _int(Object? v) => v is num ? v.toInt() : 0;
int? _intOrNull(Object? v) => v is num ? v.toInt() : null;
