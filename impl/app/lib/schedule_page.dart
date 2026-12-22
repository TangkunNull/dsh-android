/// 自动化任务页（侧栏「自动化任务」）。
///
/// 数据全部来自 `schedule` 命名空间的 RPC（见 `schedule_api.dart`）：
///
/// ```
/// 自动化任务                                  刷新   + 新建
/// ─────────────────────────────────────────────────────────
///  ● 每天早上汇总邮件                    启用中      [开关]
///    每天 08:00（Asia/Shanghai）
///    下次运行 8 月 12 日 08:00
///    上次投递 8 月 11 日 08:00 → 会话 session-1e06…
///    ⋮ 查看历史 / 编辑 / 删除
/// ```
///
/// 三条硬规矩，与这一轮其它页面一致：
///
///   1. **不留假按钮**。「新建」真的调 `schedule/create`，「编辑」真的调
///      `schedule/edit`；能填的只有手机上填得清的那部分（见 [_ScheduleSheet]），
///      填不了的说清为什么。
///   2. 失败把 `code` + `message` 原样摆出来（`[schedule/input-invalid] …`），
///      不翻译成「操作失败」。
///   3. 空 / 加载 / 错误三态分开，空态给「还没有任务」而不是一句「加载中」。
library schedule_page;

import 'dart:async';

import 'package:flutter/material.dart';

import 'dsh_tokens.dart';
import 'harness_client.dart';
import 'host_timezone.dart';
import 'schedule_api.dart';
import 'schedule_timing.dart';
import 'session_list.dart' show relativeTime;

const String kSchedulesTitle = '自动化任务';
const String kSchedulesIntro = '定时把一段提示词投递给会话；任务由 DSH 运行时调度。';
const String kSchedulesOffline = '运行时未连接，任务列表要等后端启动后才能读取。';
const String kSchedulesLoadError = '读不到任务列表';
const String kSchedulesEmpty = '还没有自动化任务。';
const String kSchedulesEmptyHint = '新建一个：到点后它会自动把内容投递到一个新会话。';
const String kSchedulesRestartHint = '改动已保存，重启运行时后生效。';

/// 编辑保存成功的两句话。
///
/// **为什么这里不说「重启运行时后生效」**：`schedule/edit` 的实现在同一个 durable
/// 写完之后立刻 `requestDrive()`（`dsh-schedule/lib/index.js` 的 `edit()`），
/// 计时器当场按新规则重排 —— 不需要重启任何东西。（新建 / 启停那两句沿用了旧文案，
/// 它们的实现同样是"写完就重排"，这两句留待统一，不在这一轮改。）
const String kSchedulesSaved = '已保存。';
const String kSchedulesSavedTiming = '已保存，下次触发按新时间。';

/// 手机上能改的只有这三样：标题、投递内容、定时规则。投递去处（`target`）不在
/// 新建表单里，编辑时也不动它 —— 改去向要选会话 / 工作目录，那是桌面端的事。
const String kScheduleEditTargetNote =
    '投递去处不在这里改（表单没有会话/工作目录选择器）：标题、内容、时间改完即生效。';

/// 提交回执：决定弹层关闭之后那句提示。
enum _SavedKind {
  /// 新建。
  created,

  /// 编辑，但没动时间：只有标题 / 内容变了。
  edited,

  /// 编辑并改了时间：下次触发按新规则重算。
  editedTiming,
}

/// 自动化任务页。`bridge == null` 时（桌面 / 测试）如实说「未连接」。
class SchedulesPage extends StatefulWidget {
  final HarnessBridge? bridge;

  /// 时区来源，透传给「新建」弹层。默认走 `ai.dsh/host` 的 `timezone`；
  /// 测试注入 [FakeTimezoneSource] 就能覆盖「有时区 / 没时区」两条分支。
  final TimezoneSource timezoneSource;

  /// 左上角给不给返回箭头。
  ///
  /// 压栈进来（窄屏）要给：那是离开这一页的出口。宽屏主区域里这一页**不是**一个
  /// 路由 —— 没有栈可退，`Navigator.pop()` 会把整个主界面弹掉，所以那时传 false
  /// （侧栏点会话行 / 点另一个面板就是离开的方式）。
  final bool showBack;

  const SchedulesPage({
    super.key,
    this.bridge,
    this.timezoneSource = const HostTimezoneSource(),
    this.showBack = true,
  });

  @override
  State<SchedulesPage> createState() => _SchedulesPageState();
}

class _SchedulesPageState extends State<SchedulesPage> {
  ScheduleApi? _api;
  ScheduleList? _list;
  bool _loading = false;
  String? _error;

  /// 只认最后一次请求的回包：连点刷新时先发的那次可能后到。
  int _generation = 0;

  /// 正在启停 / 删除的任务 id（同一行的开关在回包前不许再点）。
  final Set<String> _busy = <String>{};

  @override
  void initState() {
    super.initState();
    _bind();
  }

  @override
  void didUpdateWidget(covariant SchedulesPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.bridge, widget.bridge)) _bind();
  }

  void _bind() {
    final bridge = widget.bridge;
    _api = bridge == null ? null : ScheduleApi(bridge);
    if (_api == null) {
      _list = null;
      _error = null;
      _loading = false;
      return;
    }
    unawaited(_load());
  }

  Future<void> _load({bool announce = false}) async {
    final api = _api;
    if (api == null) return;
    final gen = ++_generation;
    setState(() {
      _loading = true;
      if (announce) _error = null;
    });
    try {
      // `{request:{}}`：全部任务，页大小用后端默认值。
      final list = await api.list();
      if (!mounted || gen != _generation) return;
      setState(() {
        _list = list;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted || gen != _generation) return;
      // 已经有一份列表时不清空：一次刷新失败不该让用户以为任务没了。
      setState(() {
        _loading = false;
        _error = errorText(e);
      });
    }
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text, style: const TextStyle(fontSize: 13))),
    );
  }

  Future<void> _toggle(ScheduleEntry entry, bool active) async {
    final api = _api;
    if (api == null) return;
    if (_busy.contains(entry.id)) return;
    setState(() => _busy.add(entry.id));
    try {
      final result = await api.setActive(entry.id, active);
      if (!mounted) return;
      if (!result.ok) {
        _toast('${active ? '启用' : '停用'}失败：${result.failureLabel}');
      } else {
        _toast(active ? '已启用。$kSchedulesRestartHint' : '已停用。$kSchedulesRestartHint');
      }
      await _load();
    } catch (e) {
      if (!mounted) return;
      _toast('${active ? '启用' : '停用'}失败：${errorText(e)}');
      await _load();
    } finally {
      if (mounted) setState(() => _busy.remove(entry.id));
    }
  }

  Future<void> _confirmDelete(ScheduleEntry entry) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final t = DshTokens.of(ctx);
        return AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(DshTokens.radiusLg)),
          titlePadding: const EdgeInsets.fromLTRB(20, 18, 20, 0),
          title: Text('删除「${entry.title}」？',
              style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600)),
          contentPadding: const EdgeInsets.fromLTRB(20, 10, 20, 0),
          content: Text(
            '删除后这条任务不再投递，历史记录也会随之消失。',
            style: TextStyle(fontSize: DshTokens.fontSecondary, height: 1.5, color: t.labelSecondary),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
            TextButton(
              key: const Key('schedule-confirm-delete'),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text('删除', style: TextStyle(color: t.stateError)),
            ),
          ],
        );
      },
    );
    if (ok != true || !mounted) return;
    final api = _api;
    if (api == null) return;
    setState(() => _busy.add(entry.id));
    try {
      final result = await api.delete(entry.id);
      if (!mounted) return;
      if (!result.ok) {
        _toast('删除失败：${result.failureLabel}');
      } else {
        _toast(result.deleted ? '已删除' : '这条任务已经不存在了');
      }
      await _load();
    } catch (e) {
      if (!mounted) return;
      _toast('删除失败：${errorText(e)}');
    } finally {
      if (mounted) setState(() => _busy.remove(entry.id));
    }
  }

  Future<void> _openHistory(ScheduleEntry entry) async {
    final api = _api;
    if (api == null) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: DshTokens.of(context).bgBase,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(DshTokens.radiusLg)),
      ),
      builder: (_) => _HistorySheet(api: api, entry: entry),
    );
  }

  Future<void> _openCreate() async {
    final api = _api;
    if (api == null) {
      _toast(kSchedulesOffline);
      return;
    }
    final saved = await showModalBottomSheet<_SavedKind>(
      context: context,
      isScrollControlled: true,
      backgroundColor: DshTokens.of(context).bgBase,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(DshTokens.radiusLg)),
      ),
      builder: (_) => _ScheduleSheet(api: api, timezoneSource: widget.timezoneSource),
    );
    if (!mounted || saved == null) return;
    _toast('已创建。$kSchedulesRestartHint');
    await _load();
  }

  /// 编辑：同一个表单，预填这条任务现有的值。
  ///
  /// 保存走 `schedule/edit`（`action:'update'` + `patch`），**只发改过的字段** ——
  /// 尤其是 `timing`：后端收到它就会重算下一次触发，`after` / `every` 甚至是从
  /// "现在"重新起算。用户只改标题时把 timing 一起发过去，等于悄悄挪了触发时间。
  Future<void> _openEdit(ScheduleEntry entry) async {
    final api = _api;
    if (api == null) {
      _toast(kSchedulesOffline);
      return;
    }
    final saved = await showModalBottomSheet<_SavedKind>(
      context: context,
      isScrollControlled: true,
      backgroundColor: DshTokens.of(context).bgBase,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(DshTokens.radiusLg)),
      ),
      builder: (_) => _ScheduleSheet(
        api: api,
        timezoneSource: widget.timezoneSource,
        entry: entry,
      ),
    );
    if (!mounted || saved == null) return;
    _toast(saved == _SavedKind.editedTiming ? kSchedulesSavedTiming : kSchedulesSaved);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Scaffold(
      backgroundColor: t.bgBase,
      appBar: AppBar(
        automaticallyImplyLeading: widget.showBack,
        leading: widget.showBack
            ? IconButton(
                key: const Key('schedules-back'),
                icon: const Icon(Icons.arrow_back, size: 18),
                tooltip: '返回',
                onPressed: () => Navigator.of(context).pop(),
              )
            : null,
        title: Text(
          kSchedulesTitle,
          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500, color: t.labelPrimary),
        ),
        actions: [
          if (_api != null) ...[
            IconButton(
              key: const Key('schedules-refresh'),
              icon: const Icon(Icons.refresh, size: 18),
              tooltip: '刷新',
              onPressed: _loading ? null : () => unawaited(_load(announce: true)),
            ),
            IconButton(
              key: const Key('schedules-new'),
              icon: const Icon(Icons.add, size: 20),
              tooltip: '新建任务',
              onPressed: () => unawaited(_openCreate()),
            ),
          ],
        ],
      ),
      body: SafeArea(
        child: ListView(
          key: const Key('schedules-scroll'),
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 28),
          children: _body(t),
        ),
      ),
    );
  }

  List<Widget> _body(DshTokens t) {
    if (widget.bridge == null) {
      return [
        _Notice(key: const Key('schedules-offline'), text: kSchedulesOffline, tone: t.labelTertiary),
      ];
    }
    final list = _list;
    if (list == null) {
      if (_error != null) {
        return [
          _Notice(
            key: const Key('schedules-error'),
            text: '$kSchedulesLoadError\n$_error',
            tone: t.stateError,
            action: _TextAction(
              key: const Key('schedules-retry'),
              label: '重试',
              icon: Icons.refresh,
              onTap: () => unawaited(_load(announce: true)),
            ),
          ),
        ];
      }
      return [const _Skeleton(key: Key('schedules-loading'), label: '正在读取任务…')];
    }
    return [
      if (_error != null)
        _Notice(
          key: const Key('schedules-stale'),
          text: '$kSchedulesLoadError\n$_error',
          tone: t.stateError,
          action: _TextAction(
            label: '重试',
            icon: Icons.refresh,
            onTap: () => unawaited(_load(announce: true)),
          ),
        ),
      if (list.items.isEmpty)
        _EmptyState(onCreate: () => unawaited(_openCreate()))
      else ...[
        Padding(
          padding: const EdgeInsets.fromLTRB(2, 2, 2, 8),
          child: Text(
            '共 ${list.total} 个任务 · $kSchedulesIntro',
            style: TextStyle(fontSize: DshTokens.fontMicro, height: 1.5, color: t.labelTertiary),
          ),
        ),
        for (final entry in list.items)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: _ScheduleCard(
              key: Key('schedule-row-${entry.id}'),
              entry: entry,
              busy: _busy.contains(entry.id),
              onToggle: entry.canToggle ? (v) => unawaited(_toggle(entry, v)) : null,
              onHistory: () => unawaited(_openHistory(entry)),
              onEdit: () => unawaited(_openEdit(entry)),
              onDelete: () => unawaited(_confirmDelete(entry)),
            ),
          ),
      ],
    ];
  }
}

/// 一行任务卡片。折叠态就是「用户要判断的四件事」：标题/规则/下次运行/状态。
class _ScheduleCard extends StatelessWidget {
  final ScheduleEntry entry;
  final bool busy;
  final ValueChanged<bool>? onToggle;
  final VoidCallback onHistory;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  const _ScheduleCard({
    super.key,
    required this.entry,
    required this.onHistory,
    required this.onEdit,
    required this.onDelete,
    this.busy = false,
    this.onToggle,
  });

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final statusColor = entry.active
        ? t.stateSuccess
        : (entry.ended ? t.labelTertiary : t.stateWarn);
    final next = entry.scheduledAt;
    return Container(
      decoration: BoxDecoration(
        color: t.bgLayer2,
        borderRadius: BorderRadius.circular(DshTokens.radiusMd),
        border: Border.all(color: t.borderL4, width: DshTokens.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(color: statusColor, shape: BoxShape.circle),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        entry.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          height: 22 / 14,
                          fontWeight: FontWeight.w500,
                          color: t.labelPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        entry.ruleLabel,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: DshTokens.fontCaption, height: 1.45, color: t.labelSecondary),
                      ),
                      if (entry.prompt.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 3),
                          child: Text(
                            entry.prompt,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: DshTokens.fontMicro, height: 1.45, color: t.labelTertiary),
                          ),
                        ),
                      const SizedBox(height: 4),
                      Wrap(
                        spacing: 8,
                        runSpacing: 2,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            entry.active
                                ? '下次运行 ${formatScheduleTime(next)}'
                                : (entry.ended ? '已结束' : '已暂停'),
                            style: TextStyle(fontSize: DshTokens.fontMicro, color: statusColor),
                          ),
                          Text(
                            entry.targetLabel,
                            style: TextStyle(fontSize: DshTokens.fontMicro, color: t.labelTertiary),
                          ),
                        ],
                      ),
                      if (entry.lastDelivery != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 3),
                          child: Text(
                            '上次投递 ${formatScheduleTime(entry.lastDelivery!.deliveredAt)}'
                            '${entry.executionActive ? '（本次仍在运行）' : ''}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: DshTokens.fontMicro, color: t.labelTertiary),
                          ),
                        )
                      else
                        Padding(
                          padding: const EdgeInsets.only(top: 3),
                          child: Text(
                            '还没有投递记录',
                            style: TextStyle(fontSize: DshTokens.fontMicro, color: t.labelTertiary),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 4),
                Column(
                  children: [
                    if (busy)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                        child: SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 1.6, color: t.labelTertiary),
                        ),
                      )
                    else
                      Switch(
                        key: Key('schedule-switch-${entry.id}'),
                        value: entry.active,
                        onChanged: onToggle,
                      ),
                    _MenuButton(
                      key: Key('schedule-menu-${entry.id}'),
                      onHistory: onHistory,
                      onEdit: onEdit,
                      onDelete: onDelete,
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 一行的「⋮」：查看历史 / 编辑 / 删除。用弹出菜单而不是三颗按钮 —— 卡片已经很挤。
class _MenuButton extends StatelessWidget {
  final VoidCallback onHistory;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  const _MenuButton({
    super.key,
    required this.onHistory,
    required this.onEdit,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return PopupMenuButton<String>(
      tooltip: '更多操作',
      padding: EdgeInsets.zero,
      icon: Icon(Icons.more_vert, size: 16, color: t.labelTertiary),
      onSelected: (v) {
        if (v == 'history') onHistory();
        if (v == 'edit') onEdit();
        if (v == 'delete') onDelete();
      },
      itemBuilder: (_) => [
        const PopupMenuItem<String>(
          key: Key('schedule-history-item'),
          value: 'history',
          child: Text('查看历史', style: TextStyle(fontSize: 13.5)),
        ),
        const PopupMenuItem<String>(
          key: Key('schedule-edit-item'),
          value: 'edit',
          child: Text('编辑', style: TextStyle(fontSize: 13.5)),
        ),
        PopupMenuItem<String>(
          key: const Key('schedule-delete-item'),
          value: 'delete',
          child: Text('删除', style: TextStyle(fontSize: 13.5, color: t.stateError)),
        ),
      ],
    );
  }
}

/// 投递历史（底部弹层）。
class _HistorySheet extends StatefulWidget {
  final ScheduleApi api;
  final ScheduleEntry entry;

  const _HistorySheet({required this.api, required this.entry});

  @override
  State<_HistorySheet> createState() => _HistorySheetState();
}

class _HistorySheetState extends State<_HistorySheet> {
  ScheduleHistory? _history;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final history = await widget.api.history(widget.entry.id, limit: 20);
      if (!mounted) return;
      setState(() {
        _history = history;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = errorText(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final history = _history;
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.72),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
          child: Column(
            key: const Key('schedule-history-sheet'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '投递历史 · ${widget.entry.title}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: t.labelPrimary),
                    ),
                  ),
                  IconButton(
                    key: const Key('schedule-history-close'),
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Flexible(child: _body(t, history)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _body(DshTokens t, ScheduleHistory? history) {
    if (_loading && history == null) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 24),
        child: Text('正在读取投递记录…', style: TextStyle(fontSize: DshTokens.fontSecondary, color: t.labelTertiary)),
      );
    }
    if (_error != null) {
      return _Notice(
        key: const Key('schedule-history-error'),
        text: '读不到投递记录\n$_error',
        tone: t.stateError,
        action: _TextAction(label: '重试', icon: Icons.refresh, onTap: () => unawaited(_load())),
      );
    }
    final h = history;
    if (h == null) return const SizedBox.shrink();
    if (h.code != null) {
      return _Notice(
        key: const Key('schedule-history-miss'),
        text: h.code == 'schedule_not_found' ? '这个任务已经不存在了。' : '找不到这条历史游标，请重新打开。',
        tone: t.stateWarn,
      );
    }
    if (h.records.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 20),
        child: Text(
          '还没有投递记录。',
          key: const Key('schedule-history-empty'),
          style: TextStyle(fontSize: DshTokens.fontSecondary, color: t.labelTertiary),
        ),
      );
    }
    return ListView.separated(
      key: const Key('schedule-history-list'),
      shrinkWrap: true,
      itemCount: h.records.length + 1,
      separatorBuilder: (_, __) => Divider(
        height: 1,
        thickness: DshTokens.hairline,
        color: t.borderL1,
      ),
      itemBuilder: (context, i) {
        if (i == h.records.length) {
          // 保留策略与「更早的记录」必须说出来：不然用户会以为历史就这么点。
          final notes = <String>[
            if (h.earlierRecordsUnavailable) '这个任务没有保留更早的记录',
            if (h.earlierRecordsPruned) '更早的记录已被保留策略清理',
            if (h.retentionDays > 0 || h.retentionRecords > 0)
              '保留 ${h.retentionDays} 天 / 最多 ${h.retentionRecords} 条',
          ];
          if (notes.isEmpty) return const SizedBox(height: 8);
          return Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(
              notes.join('；'),
              style: TextStyle(fontSize: DshTokens.fontMicro, height: 1.5, color: t.labelTertiary),
            ),
          );
        }
        final d = h.records[i];
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                formatScheduleTime(d.deliveredAt),
                style: TextStyle(fontSize: DshTokens.fontCaption, color: t.labelPrimary),
              ),
              const SizedBox(height: 2),
              Text(
                '计划 ${formatScheduleTime(d.scheduledAt)} → 会话 ${_shortId(d.targetSessionId)}',
                style: TextStyle(fontSize: DshTokens.fontMicro, color: t.labelTertiary),
              ),
              if (d.prompt != null && d.prompt!.trim().isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Text(
                    d.prompt!.trim(),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: DshTokens.fontMicro, height: 1.45, color: t.labelSecondary),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

/// 新建 / 编辑任务（底部弹层）。
///
/// 两种模式共用一套表单：`entry == null` 是新建，否则是编辑（预填现值）。复用而
/// 不是各写一份，是因为"能填什么"本来就该由同一条约束决定 —— 新建时能填的字段，
/// 编辑时也只能填那些；两份表单迟早会漂。
///
/// **能填什么、为什么**：
///
///   * `ScheduleCreateRequest` 的必填字段只有 `title` / `prompt` / `timing`；
///     `target` 可省，省了后端按 `{kind:'new_once'}` 处理（`lib/index.js` 的
///     `resolveTarget(request.target ?? { kind: 'new_once' })`），首次投递时自动
///     建会话 —— 所以手机端不需要先选工作区。
///   * `ScheduleTiming` 七种里，本页支持六种：`after` / `every` 只用到秒数，
///     `at` / `daily` / `weekly` / `cron` 多要一个 IANA 时区名。时区从原生侧
///     `ai.dsh/host` 的 `timezone` 读（`java.util.TimeZone.getDefault().id`），
///     **读不到就只留前两种**，并在面板里写明原因。
///   * `rrule` 编辑时**只读**：表单没有 rrule 的输入控件，编一个出来会把用户手写的
///     规则改写成别的东西。所以这种任务只允许改标题与内容，并明说时间改不了。
///
/// 之前这里只有一个「分钟数」输入框，理由是「Flutter 拿不到 IANA 名，编一个
/// `CST` 会让任务错投」—— 那个理由本身没错，错在止步于此：Android 侧一直能
/// 拿到 `Asia/Shanghai`，缺的只是把它送到 Dart 的一条通道。
class _ScheduleSheet extends StatefulWidget {
  final ScheduleApi api;

  /// 时区来源。默认走 `ai.dsh/host`；测试注入一个固定值。
  final TimezoneSource timezoneSource;

  /// null = 新建；非 null = 编辑这条任务（预填它的现值）。
  final ScheduleEntry? entry;

  const _ScheduleSheet({
    required this.api,
    this.timezoneSource = const HostTimezoneSource(),
    this.entry,
  });

  @override
  State<_ScheduleSheet> createState() => _ScheduleSheetState();
}

class _ScheduleSheetState extends State<_ScheduleSheet> {
  final _title = TextEditingController();
  final _prompt = TextEditingController();
  final _minutes = TextEditingController(text: '30');
  final _cron = TextEditingController();

  /// 当前模式。默认「延时一次」，与时区是否可用无关。
  ScheduleTimingMode _mode = ScheduleTimingMode.after;

  bool _submitting = false;
  String? _failure;

  // ── 时区 ──────────────────────────────────────────────────────────────
  HostTimezone? _zone;
  bool _zoneLoading = true;

  /// 编辑已有任务时，它自己存着的时区名（`daily` / `weekly` / `cron` 才有）。
  ///
  /// 必须用它而不是本机时区：任务可能是在别的时区建的（换了手机、在飞机上），
  /// 拿本机时区重新拼一遍 `timing` 会把「每天 08:00 Asia/Tokyo」悄悄改成上海时间。
  String? _storedZone;

  // ── 定点 / 每天 / 每周 / cron 的输入 ──────────────────────────────────
  late DateTime _date = DateTime.now().add(const Duration(days: 1));
  TimeOfDay _clock = const TimeOfDay(hour: 9, minute: 0);
  final Set<int> _weekdays = <int>{1};

  /// 用户动过定时规则吗。
  ///
  /// 新建时恒为 true（新建必须给 `timing`）；编辑时初值 false，任何一次触碰
  /// （换模式 / 改分钟 / 改时间 / 改日期 / 改星期 / 改 cron）才置 true。保存时
  /// 只有它为 true 才把 `timing` 放进 patch —— 否则后端会按"新规则"重算下一次
  /// 触发，只改了标题的任务会莫名其妙推迟到半小时后。
  bool _timingEdited = true;

  /// 这条任务的规则改不了（`rrule`）。时间区整套控件隐藏，并说明原因。
  bool _timingLocked = false;

  /// `_k('title')` → `schedule-create-title` / `schedule-edit-title`。
  ///
  /// 两种模式各一套 key：同一个 Key 在两个弹层里出现会让测试的 finder 撞车，
  /// 而这两种模式本来就是两条要分别钉住的路径。
  String get _prefix => widget.entry == null ? 'schedule-create' : 'schedule-edit';
  Key _k(String name) => Key('$_prefix-$name');

  bool get _isEdit => widget.entry != null;

  @override
  void initState() {
    super.initState();
    final entry = widget.entry;
    if (entry != null) {
      _timingEdited = false;
      _title.text = entry.title;
      _prompt.text = entry.prompt;
      _storedZone = entry.timeZone;
      _seedTiming(entry);
    }
    unawaited(_loadZone());
  }

  /// 把任务的现值铺进表单。
  ///
  /// 只做"能铺的"：`rrule` 铺不了（表单没有那个控件），于是把 [_timingLocked]
  /// 置上，界面上直接说"时间改不了"，而不是假装预填成功。
  ///
  /// 取整处（`after` / `every` 的秒 → 分钟）不必担心：保存时是否带 `timing` 由
  /// [_timingEdited] 决定，不看这里拼出来的值 —— 所以"取整"不会因为一次保存
  /// 而被写回后端。
  void _seedTiming(ScheduleEntry entry) {
    switch (entry.kind) {
      case 'after':
        _mode = ScheduleTimingMode.after;
        _minutes.text = _minutesOf(entry.afterSeconds ?? 1800);
        break;
      case 'every':
        _mode = ScheduleTimingMode.every;
        _minutes.text = _minutesOf(entry.everySeconds ?? 3600);
        break;
      case 'at':
        _mode = ScheduleTimingMode.at;
        final at = DateTime.tryParse(entry.scheduledAt);
        if (at != null) {
          final local = at.toLocal();
          _date = DateTime(local.year, local.month, local.day);
          _clock = TimeOfDay(hour: local.hour, minute: local.minute);
        }
        break;
      case 'daily':
        _mode = ScheduleTimingMode.daily;
        _clock = _clockOf(entry.time) ?? _clock;
        break;
      case 'weekly':
        _mode = ScheduleTimingMode.weekly;
        _clock = _clockOf(entry.time) ?? _clock;
        _weekdays
          ..clear()
          ..addAll(entry.weekdays.where((d) => d >= 1 && d <= 7));
        if (_weekdays.isEmpty) _weekdays.add(1);
        break;
      case 'cron':
        _mode = ScheduleTimingMode.cron;
        _cron.text = entry.expression ?? '';
        break;
      case 'rrule':
        _timingLocked = true;
        break;
      default:
        // 认不出的 kind（后端加了新规则）：同 rrule 处理 —— 不动时间，只让改文字。
        _timingLocked = true;
    }
  }

  /// 秒 → 分钟输入框的值（至少 1，后端不接受 0 分钟）。
  static String _minutesOf(int seconds) {
    final minutes = (seconds / 60).round();
    return (minutes < 1 ? 1 : minutes).toString();
  }

  /// `08:00` / `08:00:00` → [TimeOfDay]。
  static TimeOfDay? _clockOf(String? raw) {
    final text = (raw ?? '').trim();
    if (text.isEmpty) return null;
    final parts = text.split(':');
    if (parts.length < 2) return null;
    final h = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    if (h == null || m == null || h < 0 || h > 23 || m < 0 || m > 59) return null;
    return TimeOfDay(hour: h, minute: m);
  }

  @override
  void dispose() {
    _title.dispose();
    _prompt.dispose();
    _minutes.dispose();
    _cron.dispose();
    super.dispose();
  }

  Future<void> _loadZone() async {
    final host = await widget.timezoneSource.read();
    if (!mounted) return;
    setState(() {
      // 编辑已有任务时优先用任务自己的时区（见 [_storedZone]）；偏移只用于显示，
      // 跨时区时那个偏移其实是本机的，所以下面编辑态不显示 offsetLabel。
      final stored = _storedZone;
      if (stored != null && isScheduleTimeZone(stored)) {
        _zone = HostTimezone(
          id: stored,
          offsetSeconds: stored == 'UTC' ? 0 : (host?.offsetSeconds ?? 0),
        );
      } else {
        _zone = host;
      }
      _zoneLoading = false;
      // 时区拿不到而当前模式又要时区（理论上不会，但注入的假实现可能变），
      // 退回「延时一次」——把用户留在一个提交不出去的模式里更糟。
      // **编辑态不退**：把一条"每天 08:00"悄悄换成"延时 30 分钟"是改坏数据，
      // 那种情况留给 [_canSubmit] 拦住并说明原因。
      if (!_isEdit && _zone == null && needsTimeZone(_mode)) _mode = ScheduleTimingMode.after;
    });
  }

  bool get _zoneReady => _zone != null;

  int? get _minutesValue {
    final v = int.tryParse(_minutes.text.trim());
    if (v == null || v <= 0) return null;
    return v;
  }

  String get _clockText => formatScheduleClock(_clock.hour, _clock.minute);

  CronCheck get _cronCheck => validateCron(_cron.text);

  /// 提交按钮能不能按。四种带时区的模式各自有各自的必填项 —— 一个「能按但
  /// 只会被后端拒」的按钮不算做完。
  ///
  /// 编辑时多一条：没动过定时规则就**不需要**时间可拼 —— 只改标题/内容是一种
  /// 合法保存，不该因为「读不到时区」被拦住。
  bool get _canSubmit {
    if (_submitting) return false;
    if (_title.text.trim().isEmpty || _prompt.text.trim().isEmpty) return false;
    if (_timingLocked || !_timingEdited) return true;
    switch (_mode) {
      case ScheduleTimingMode.after:
      case ScheduleTimingMode.every:
        return _minutesValue != null;
      case ScheduleTimingMode.at:
        return _zoneReady;
      case ScheduleTimingMode.daily:
        return _zoneReady;
      case ScheduleTimingMode.weekly:
        return _zoneReady && _weekdays.isNotEmpty;
      case ScheduleTimingMode.cron:
        return _zoneReady && _cronCheck.ok;
    }
  }

  /// 拼 `timing`。四种带时区的模式都在 [schedule_timing] 里拼，这里只选一个。
  Map<String, dynamic>? _timing() {
    switch (_mode) {
      case ScheduleTimingMode.after:
        final minutes = _minutesValue;
        if (minutes == null) return null;
        return buildAfterTiming(minutes * 60);
      case ScheduleTimingMode.every:
        final minutes = _minutesValue;
        if (minutes == null) return null;
        return buildEveryTiming(minutes * 60);
      case ScheduleTimingMode.at:
        final zone = _zone;
        if (zone == null) return null;
        return buildAtTiming(date: _date, clock: _clockText, timeZone: zone.id);
      case ScheduleTimingMode.daily:
        final zone = _zone;
        if (zone == null) return null;
        return buildDailyTiming(clock: _clockText, timeZone: zone.id);
      case ScheduleTimingMode.weekly:
        final zone = _zone;
        if (zone == null) return null;
        return buildWeeklyTiming(
          clock: _clockText,
          timeZone: zone.id,
          weekdays: _weekdays.toList(),
        );
      case ScheduleTimingMode.cron:
        final zone = _zone;
        if (zone == null) return null;
        return buildCronTiming(expression: _cron.text, timeZone: zone.id);
    }
  }

  Future<void> _submit() async {
    if (_isEdit) {
      await _submitEdit();
      return;
    }
    final timing = _timing();
    if (timing == null) return;
    setState(() {
      _submitting = true;
      _failure = null;
    });
    try {
      await widget.api.create(
        title: _title.text.trim(),
        prompt: _prompt.text.trim(),
        timing: timing,
      );
      if (!mounted) return;
      Navigator.of(context).pop(_SavedKind.created);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _failure = errorText(e);
      });
    }
  }

  /// 保存编辑：`schedule/edit` + `{id, action:'update', patch}`。
  ///
  /// 三件事与新建不同，都是有意的：
  ///
  ///   1. `timing` **只在用户动过定时规则时**才进 patch。后端收到它就会重算下一次
  ///      触发（`revisedTask`），`after` / `every` 甚至从"现在"重新起算 ——
  ///      只改标题却把触发时间推后半小时，属于"保存成功但行为变了"的坑。
  ///   2. 失败**不关弹层**：标题/内容/时间都还留在输入框里，改一个字就能重试。
  ///      关掉再填一遍是最容易被骂成"丢了我的输入"的设计。
  ///   3. `_timingLocked`（`rrule`）时 patch 里只有标题和内容，与界面上那句
  ///      "时间改不了"一致。
  Future<void> _submitEdit() async {
    final entry = widget.entry;
    if (entry == null) return;
    Map<String, dynamic>? timing;
    if (_timingEdited && !_timingLocked) {
      timing = _timing();
      if (timing == null) {
        setState(() => _failure = '时间没填完：${_timingHint()}');
        return;
      }
    }
    setState(() {
      _submitting = true;
      _failure = null;
    });
    try {
      final result = await widget.api.update(
        id: entry.id,
        title: _title.text.trim(),
        prompt: _prompt.text.trim(),
        timing: timing,
      );
      if (!mounted) return;
      if (!result.ok) {
        // 后端给了明确结论（`schedule_not_found` / `schedule_conflict`）：原样说，
        // 草稿留着，用户刷新列表之后可以再存一次。
        setState(() {
          _submitting = false;
          _failure = '保存失败：${result.failureLabel}';
        });
        return;
      }
      Navigator.of(context).pop(
        timing == null ? _SavedKind.edited : _SavedKind.editedTiming,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _failure = errorText(e);
      });
    }
  }

  /// 「时间没填完」的具体原因（按钮被拦下时按钮本身是不可按的，能走到这里只
  /// 说明状态被异步改过，所以需要一句能对上界面的说明）。
  String _timingHint() {
    if (_title.text.trim().isEmpty) return '标题不能为空';
    if (_prompt.text.trim().isEmpty) return '投递内容不能为空';
    switch (_mode) {
      case ScheduleTimingMode.after:
      case ScheduleTimingMode.every:
        return '分钟数要填一个正整数';
      case ScheduleTimingMode.at:
      case ScheduleTimingMode.daily:
      case ScheduleTimingMode.weekly:
        return '读不到时区，带时区的规则拼不出来';
      case ScheduleTimingMode.cron:
        return _cronCheck.ok ? '读不到时区，带时区的规则拼不出来' : _cronCheck.message;
    }
  }

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _date.isBefore(now) ? now : _date,
      firstDate: now.subtract(const Duration(days: 1)),
      // 上游要求「at least one future occurrence」：给十年足够，再远的日期
      // 在手机上也没人填。
      lastDate: now.add(const Duration(days: 3650)),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _date = picked;
      _timingEdited = true;
    });
  }

  Future<void> _pickClock() async {
    final picked = await showTimePicker(context: context, initialTime: _clock);
    if (picked == null || !mounted) return;
    setState(() {
      _clock = picked;
      _timingEdited = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(
          left: 16,
          right: 16,
          top: 14,
          bottom: 16 + MediaQuery.of(context).viewInsets.bottom,
        ),
        child: SingleChildScrollView(
          child: Column(
            key: _k('sheet'),
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      _isEdit ? '编辑任务' : '新建任务',
                      key: _k('heading'),
                      style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: t.labelPrimary),
                    ),
                  ),
                  IconButton(
                    key: _k('close'),
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              _FieldLabel(text: '标题', tone: t.labelTertiary),
              TextField(
                key: _k('title'),
                controller: _title,
                onChanged: (_) => setState(() {}),
                style: const TextStyle(fontSize: DshTokens.fontSecondary),
                decoration: const InputDecoration(
                  isDense: true,
                  hintText: '例如 每天早上汇总邮件',
                  hintStyle: TextStyle(fontSize: DshTokens.fontMicro),
                ),
              ),
              const SizedBox(height: 12),
              _FieldLabel(text: '到点投递的内容', tone: t.labelTertiary),
              TextField(
                key: _k('prompt'),
                controller: _prompt,
                onChanged: (_) => setState(() {}),
                minLines: 2,
                maxLines: 4,
                style: const TextStyle(fontSize: DshTokens.fontSecondary),
                decoration: const InputDecoration(
                  isDense: true,
                  hintText: '这段文字会作为一条消息发给会话',
                  hintStyle: TextStyle(fontSize: DshTokens.fontMicro),
                ),
              ),
              const SizedBox(height: 12),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _FieldLabel(text: '时间', tone: t.labelTertiary),
                  const SizedBox(width: 8),
                  // Expanded + 右对齐而不是 `Spacer() + Text(...)`：窄屏（360dp）
                  // 上「时区 Asia/Shanghai · UTC+08:00」比剩余宽度宽 2px，Spacer
                  // 缩到 0 之后就是一次 RenderFlex overflow（debug 红条、release
                  // 裁掉半个时区名）。让它能换行才是能读完的做法。
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: _zoneLoading
                          ? Text('读取时区…', key: _k('zone-loading'),
                              textAlign: TextAlign.right,
                              style: TextStyle(fontSize: DshTokens.fontMicro, color: t.labelTertiary))
                          : _zone == null
                              ? const SizedBox.shrink()
                              : Text(
                                  // id 是发出去的参数。创建页把 offset 也带上，是给人
                                  // 核对「这台手机现在是几点」的；编辑页不带 —— 任务
                                  // 可能建在别的时区，把本机偏移贴在它后面会读成
                                  // "这条规则就是这个偏移"。
                                  _isEdit
                                      ? '时区 ${_zone!.id}'
                                      : '时区 ${_zone!.id} · ${_zone!.offsetLabel}',
                                  key: _k('zone'),
                                  textAlign: TextAlign.right,
                                  style: TextStyle(
                                    fontSize: DshTokens.fontMicro,
                                    fontFamily: 'monospace',
                                    color: t.labelTertiary,
                                  ),
                                ),
                    ),
                  ),
                ],
              ),
              if (_timingLocked)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: _Notice(
                    key: _k('timing-locked'),
                    text: '这条任务用的是 rrule 规则（${widget.entry?.rrule ?? ''}），'
                        '手机上没有它的输入控件 —— 保存只改标题和内容，时间保持原样。'
                        '要改规则请在对话里让 Agent 用 schedule 工具编辑。',
                    tone: t.labelSecondary,
                  ),
                )
              else ...[
                const SizedBox(height: 6),
                Wrap(
                  key: _k('mode'),
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final mode in ScheduleTimingMode.values) _modeChip(mode, t),
                  ],
                ),
                const SizedBox(height: 8),
                // 时区读不到时，四种带时区的模式压根不出现（见 _modeChip），
                // 原因写在下面这一段里 —— 不是一句「暂不支持」。
                if (!_zoneLoading && _zone == null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: _Notice(
                      key: _k('no-zone'),
                      text: kNoTimeZoneNotice,
                      tone: t.labelSecondary,
                    ),
                  ),
                ..._modeFields(t),
              ],
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                decoration: BoxDecoration(
                  color: t.bgLayer2,
                  borderRadius: BorderRadius.circular(DshTokens.radiusSm),
                ),
                child: Text(
                  _isEdit
                      ? kScheduleEditTargetNote
                      : '投递去处：首次投递时自动新建一个会话（后端默认 target = new_once，'
                          '工作目录取 DSH 项目目录）。要投给指定会话，请在对话里让 Agent 用 '
                          'schedule 工具创建。',
                  key: _k('target-note'),
                  style: TextStyle(fontSize: DshTokens.fontMicro, height: 1.55, color: t.labelSecondary),
                ),
              ),
              if (_failure != null)
                Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: _Notice(
                    key: _k('error'),
                    text: _failure!,
                    tone: t.stateError,
                  ),
                ),
              const SizedBox(height: 14),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: _submitting ? null : () => Navigator.of(context).pop(),
                    child: const Text('取消'),
                  ),
                  const SizedBox(width: 8),
                  ElevatedButton(
                    key: _k('submit'),
                    onPressed: _canSubmit ? () => unawaited(_submit()) : null,
                    child: _submitting
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 1.8),
                          )
                        : Text(_isEdit ? '保存' : '创建'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 一个模式芯片。带时区的四种在时区读不到时**不出现** —— 出现但一按就报
  /// 「没有时区」比不出现更差。
  Widget _modeChip(ScheduleTimingMode mode, DshTokens t) {
    final blocked = needsTimeZone(mode) && _zone == null;
    if (blocked) return const SizedBox.shrink();
    return _ModeChip(
      key: Key('schedule-create-mode-${mode.name}'),
      label: kTimingModeLabels[mode] ?? mode.name,
      selected: _mode == mode,
      onTap: () => setState(() {
        _mode = mode;
        // 换模式 = 改了定时规则。编辑态据此决定要不要把 `timing` 放进 patch。
        _timingEdited = true;
      }),
    );
  }

  /// 当前模式下面的输入区。
  List<Widget> _modeFields(DshTokens t) {
    switch (_mode) {
      case ScheduleTimingMode.after:
      case ScheduleTimingMode.every:
        return <Widget>[
          Row(
            children: [
              SizedBox(
                width: 92,
                child: TextField(
                  key: _k('minutes'),
                  controller: _minutes,
                  keyboardType: TextInputType.number,
                  onChanged: (_) => setState(() => _timingEdited = true),
                  style: const TextStyle(fontSize: DshTokens.fontSecondary),
                  decoration: const InputDecoration(isDense: true, labelText: '分钟'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  _mode == ScheduleTimingMode.every ? '每隔这么多分钟投递一次' : '这么多分钟之后投递一次',
                  style: TextStyle(fontSize: DshTokens.fontMicro, height: 1.5, color: t.labelTertiary),
                ),
              ),
            ],
          ),
        ];
      case ScheduleTimingMode.at:
        return <Widget>[
          _pickerRow(
            t,
            key: _k('at'),
            dateLabel: formatScheduleDate(_date),
            timeLabel: _clockText,
          ),
        ];
      case ScheduleTimingMode.daily:
        return <Widget>[
          _pickerRow(t, key: _k('daily'), timeLabel: _clockText),
        ];
      case ScheduleTimingMode.weekly:
        return <Widget>[
          _pickerRow(t, key: _k('weekly'), timeLabel: _clockText),
          const SizedBox(height: 8),
          Wrap(
            key: _k('weekdays'),
            spacing: 6,
            runSpacing: 6,
            children: [
              for (var iso = 1; iso <= 7; iso++)
                _ModeChip(
                  key: _k('weekday-$iso'),
                  label: weekdayLabel(iso),
                  selected: _weekdays.contains(iso),
                  onTap: () => setState(() {
                    if (!_weekdays.remove(iso)) _weekdays.add(iso);
                    _timingEdited = true;
                  }),
                ),
            ],
          ),
          if (_weekdays.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '至少选一天',
                key: _k('weekdays-empty'),
                style: TextStyle(fontSize: DshTokens.fontMicro, color: t.stateError),
              ),
            ),
        ];
      case ScheduleTimingMode.cron:
        final check = _cronCheck;
        return <Widget>[
          TextField(
            key: _k('cron'),
            controller: _cron,
            onChanged: (_) => setState(() => _timingEdited = true),
            style: const TextStyle(fontSize: DshTokens.fontSecondary, fontFamily: 'monospace'),
            decoration: const InputDecoration(
              isDense: true,
              hintText: '0 8 * * 1-5',
              hintStyle: TextStyle(fontSize: DshTokens.fontMicro),
              labelText: 'cron 表达式',
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '五段：分 时 日 月 周（周 0/7 = 周日）。支持 * 与 a-b、逗号列表、/步长。'
            '时区按上面显示的那个解析；下一次触发时刻由后端计算。',
            key: _k('cron-hint'),
            style: TextStyle(fontSize: DshTokens.fontMicro, height: 1.55, color: t.labelTertiary),
          ),
          if (_cron.text.trim().isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                check.message,
                key: _k('cron-check'),
                style: TextStyle(
                  fontSize: DshTokens.fontMicro,
                  height: 1.5,
                  color: check.ok ? t.labelSecondary : t.stateError,
                ),
              ),
            ),
        ];
    }
  }

  /// 日期 + 时间两个按钮（`dateLabel` 为 null 时只画时间）。
  Widget _pickerRow(DshTokens t, {required Key key, String? dateLabel, required String timeLabel}) {
    return Row(
      key: key,
      children: [
        if (dateLabel != null) ...[
          OutlinedButton(
            key: _k('pick-date'),
            onPressed: _submitting ? null : () => unawaited(_pickDate()),
            child: Text(dateLabel, style: const TextStyle(fontSize: DshTokens.fontCaption)),
          ),
          const SizedBox(width: 8),
        ],
        OutlinedButton(
          key: _k('pick-time'),
          onPressed: _submitting ? null : () => unawaited(_pickClock()),
          child: Text(timeLabel, style: const TextStyle(fontSize: DshTokens.fontCaption)),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            '按 ${_zone?.id ?? ''} 的墙钟时间',
            style: TextStyle(fontSize: DshTokens.fontMicro, color: t.labelTertiary),
          ),
        ),
      ],
    );
  }
}

class _ModeChip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _ModeChip({super.key, required this.label, required this.selected, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final tone = selected ? t.labelPrimary : t.labelSecondary;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(DshTokens.radiusMd),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? t.interactiveActive : Colors.transparent,
          borderRadius: BorderRadius.circular(DshTokens.radiusMd),
          border: Border.all(
            color: selected ? t.borderL4 : t.borderL3,
            width: DshTokens.hairline,
          ),
        ),
        child: Text(label, style: TextStyle(fontSize: DshTokens.fontCaption, color: tone)),
      ),
    );
  }
}

class _FieldLabel extends StatelessWidget {
  final String text;
  final Color tone;

  const _FieldLabel({required this.text, required this.tone});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Text(text, style: TextStyle(fontSize: DshTokens.fontMicro, fontWeight: FontWeight.w500, color: tone)),
    );
  }
}

class _EmptyState extends StatelessWidget {
  final VoidCallback onCreate;

  const _EmptyState({required this.onCreate});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 40),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Icon(Icons.schedule, size: 26, color: t.labelCaption),
          const SizedBox(height: 10),
          Text(
            kSchedulesEmpty,
            key: const Key('schedules-empty'),
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: DshTokens.fontSecondary, color: t.labelSecondary),
          ),
          const SizedBox(height: 6),
          Text(
            kSchedulesEmptyHint,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: DshTokens.fontCaption, height: 1.55, color: t.labelTertiary),
          ),
          const SizedBox(height: 10),
          TextButton(
            key: const Key('schedules-empty-create'),
            onPressed: onCreate,
            child: const Text('新建任务'),
          ),
        ],
      ),
    );
  }
}

class _Skeleton extends StatelessWidget {
  final String label;

  const _Skeleton({super.key, required this.label});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    Widget bar(double w, double h) => Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: FractionallySizedBox(
            alignment: Alignment.centerLeft,
            widthFactor: w,
            child: Container(
              height: h,
              decoration: BoxDecoration(
                color: t.raw('--dsw-alias-bg-skeleton', fallback: t.borderL1),
                borderRadius: BorderRadius.circular(DshTokens.radiusXs),
              ),
            ),
          ),
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        bar(0.55, 14),
        bar(0.9, 11),
        bar(0.35, 11),
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Text(label, style: TextStyle(fontSize: DshTokens.fontMicro, color: t.labelTertiary)),
        ),
      ],
    );
  }
}

class _TextAction extends StatelessWidget {
  final String label;
  final IconData icon;
  final VoidCallback? onTap;

  const _TextAction({super.key, required this.label, required this.icon, this.onTap});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final enabled = onTap != null;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(DshTokens.radiusSm),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, size: 13, color: enabled ? t.labelPrimary : t.labelTertiary),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(fontSize: DshTokens.fontCaption, color: enabled ? t.labelPrimary : t.labelTertiary),
          ),
        ]),
      ),
    );
  }
}

class _Notice extends StatelessWidget {
  final String text;
  final Color tone;
  final Widget? action;

  const _Notice({super.key, required this.text, required this.tone, this.action});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: tone.withOpacity(0.05),
        borderRadius: BorderRadius.circular(DshTokens.radiusMd),
        border: Border.all(color: tone.withOpacity(0.18), width: DshTokens.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(text, style: TextStyle(fontSize: DshTokens.fontCaption, height: 1.5, color: tone)),
          if (action != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Align(alignment: Alignment.centerLeft, child: action!),
            ),
        ],
      ),
    );
  }
}

// ---- 文本工具 ---------------------------------------------------------------

/// 错误的可读形态：`[code] message` 原样。与 `HarnessCommandError.toString()`
/// 一致，但不是 `HarnessCommandError` 时也不吞。
String errorText(Object e) => e is Exception || e is Error ? '$e' : e.toString();

/// RFC 3339 时间串 → 「8 月 12 日 08:00」。解析不了就原样返回，不显示 `--`。
String formatScheduleTime(String raw) {
  if (raw.isEmpty) return '未定';
  final parsed = DateTime.tryParse(raw);
  if (parsed == null) return raw;
  final local = parsed.toLocal();
  final now = DateTime.now();
  final sameDay = local.year == now.year && local.month == now.month && local.day == now.day;
  final hh = local.hour.toString().padLeft(2, '0');
  final mm = local.minute.toString().padLeft(2, '0');
  if (sameDay) return '今天 $hh:$mm';
  // 相对时间只在近一周内比日期更好读（沿用侧栏的口径）。
  final diff = now.difference(local);
  if (diff.inDays >= 0 && diff.inDays < 7) return '${relativeTime(local, now)} $hh:$mm';
  return '${local.month} 月 ${local.day} 日 $hh:$mm';
}

/// 会话 id 太长，列表里只留尾部 8 字符（`session-1e06db63-…` → `…1e06db63`）。
String _shortId(String id) {
  if (id.length <= 12) return id;
  return '…${id.substring(id.length - 8)}';
}
