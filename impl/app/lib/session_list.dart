/// 会话导航。
///
/// 形态对齐桌面客户端的侧栏（`dsh-client-ui-sidebar` + `dsh-client-ui-workspace`）：
///
/// ```
/// 品牌行 60            （FishLogo + BrandWordmark，左缘 16）
/// 新会话按钮 38        （0.5px 描边、内容居中）
/// 面板列表             （插件 / 自动化任务 / 沙箱文件 / 更多）
/// 工作区分组头 36      （工作区 + 搜索 / 视图选项 / 添加工作区）
/// 会话列表
/// ```
///
/// 宽屏时它就是左边那一列；窄屏时同一个组件铺满整屏，再在列表与对话之间导航。
///
/// 面板列表这一层是**上游的真实结构**，不是本地发明：三个面板项由
/// `sidebar.panellist` 槽位注册（插件 `id=plugins, order=0`；自动化任务
/// `id=schedules, order=10`），「更多」是列表末尾的弹出菜单而不是页面。行样式
/// 见 [SessionListScreen] 的 `_PanelRow`（`min-height:36px; padding:7px 9px;
/// gap:6px; border-radius:12px; font-size:14px; line-height:22px`）。
library session_list;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'archive_store.dart';
import 'account_menu.dart';
import 'account_store.dart';
import 'brand_mark.dart';
import 'dsh_icons.dart';
import 'dsh_tokens.dart';
import 'harness_client.dart';
import 'plugin_center.dart';
import 'plugin_manager.dart';
import 'sandbox_files_screen.dart';
import 'sandbox_fs_client.dart';
import 'schedule_page.dart';
import 'settings_prefs.dart';
import 'slots.dart';
import 'workspace_picker.dart';

/// 「创建你的插件」预填到新会话输入框的提示词。
///
/// 要求里刻意把「先问、再出方案」排在前面：插件最终要能装到设备上（插件页的
/// 安装入口），先把需求问清再写代码，比模型直接生成一版无法安装的目录树强。
const String kCreatePluginDraft =
    '帮我创建一个 DSH 插件：先问我它要解决什么问题，再给出目录结构、manifest 和最小实现。';

/// 会话没有工作目录（`cwd` 为 null）时的分组名。
///
/// 措辞是「未指定」而不是「未归属」：`cwd` 是会话**跑在哪个目录**的事实，
/// 不是「属于哪个工作区」的引用。空着只说明后端没记录过，不代表它不属于谁。
const String kUngroupedWorkspace = '未指定工作区';

/// `cwd` 是根目录 / 空串时用的分组名。
///
/// 根目录取不到有意义的目录名（`basename("/")` 是环境相关的），而 `cwd` 恰好是
/// 根或空串的会话在语义上就是「进程默认位置」，直接说清楚。
const String kDefaultWorkspaceLabel = '默认位置';

/// 「未指定工作区」这一组在持久化里的键。
///
/// 需要它是因为 `cwd` 为 null 的组没有路径可存，而 `settings.json` 的字符串数组
/// 里存不了 null。`cwd` 是绝对路径，不可能等于 `-`，所以它不会和真实分组撞键。
const String kNoWorkspaceGroupKey = '-';

/// 「手动排序」里**新会话**该插到哪。
///
/// 上游的侧栏把这一步叫 `reconcileManualOrder`
/// （`dsh-client-ui-workspace/lib/client.js:917`）：保存过的相对顺序不动，列表里
/// 多出来的成员按规则补进去。手机端的规则就是这里这两条，实现见
/// [reconcileManualOrder]。
///
/// * 新会话（`blank == true`，也就是刚建、还没发过消息的那个）→ **最前**。
///   用户刚点「新建会话」就看不见它是最糟的；
/// * 其余不在顺序里的（比如顺序是在别的设备上排的，或者顺序被清过）→ 按
///   `updatedAt` 降序**追加在后**，不抢用户已经排好的位置。
List<String> reconcileManualOrder(
  List<SessionSummary> sessions,
  List<String> saved, {
  bool persistNewcomers = true,
}) {
  final byId = <String, SessionSummary>{for (final s in sessions) s.id: s};
  final ordered = <String>[
    for (final id in saved)
      if (byId.containsKey(id)) id,
  ];
  final known = ordered.toSet();
  final fresh = sessions.where((s) => !known.contains(s.id)).toList()
    ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  final newcomers = <String>[
    if (persistNewcomers)
      for (final s in fresh)
        if (s.blank) s.id,
  ];
  final rest = <String>[
    for (final s in fresh)
      if (!newcomers.contains(s.id)) s.id,
  ];
  return <String>[...newcomers, ...ordered, ...rest];
}

/// `cwd` → 分组键。
///
/// 规范化只做一件事：去掉尾部斜杠。`/a/b` 与 `/a/b/` 是同一个目录，按原字符串
/// 分组会把它拆成两组，用户看到两个同名分组头和两份同样的会话。
///
/// 根目录 / 空串归一成 `/`：两者都表示「进程默认位置」，混成一组才不会出现
/// 「默认位置」重复两遍。`cwd == null` 是 [kNoWorkspaceGroupKey]。
String workspaceGroupKey(String? cwd) {
  if (cwd == null) return kNoWorkspaceGroupKey;
  final path = cwd.trim();
  var end = path.length;
  while (end > 0 && path[end - 1] == '/') {
    end--;
  }
  if (end == 0) return '/';
  return path.substring(0, end);
}

/// `cwd` → 分组标题：目录的最后一段。
///
/// `/storage/emulated/0/foo/bar` → `bar`。手机上的工作目录动辄五六层，
/// 全路径在 45% 宽的侧栏里只会被省略号切掉，看不出来是哪两个目录在并列。
String workspaceGroupTitle(String? cwd) {
  if (cwd == null) return kUngroupedWorkspace;
  final key = workspaceGroupKey(cwd);
  if (key == '/') return kDefaultWorkspaceLabel;
  final cut = key.lastIndexOf('/');
  final name = cut < 0 ? key : key.substring(cut + 1);
  return name.isEmpty ? kDefaultWorkspaceLabel : name;
}

/// 一个按 `cwd` 分出来的组。
class SessionGroup {
  /// 分组键（规范化后的 `cwd`）。折叠状态按它持久化。
  final String key;

  /// 组标题（[workspaceGroupTitle]）。
  final String title;

  /// 组内会话，顺序就是传进 [groupSessionsByWorkspace] 的顺序。构造时保证非空
  /// （分组是切桶切出来的，桶里至少有一条）。
  final List<SessionSummary> sessions;

  const SessionGroup({required this.key, required this.title, required this.sessions});

  /// 是不是「未指定工作区」那一组（组内会话的 `cwd` 全是 null）。
  bool get isUngrouped => key == kNoWorkspaceGroupKey;

  /// 组内最新一条的更新时间 —— 组间排序用它，见 [groupSessionsByWorkspace]。
  DateTime get latest {
    var newest = sessions.first.updatedAt;
    for (final s in sessions) {
      if (s.updatedAt.isAfter(newest)) newest = s.updatedAt;
    }
    return newest;
  }
}

/// 按 `cwd` 分组。
///
/// 三条规则，都是有理由的：
///
///   1. **组内保序**：`ordered` 已经按当前排序口径（`最近更新` / `手动排序`）
///      排好了，这里只是切桶，不重排。分组是渲染层的视图，不该改数据口径；
///   2. **组间按组内最新 `updatedAt` 降序**：用户找的是「最近动过的那个目录」，
///      按字母排会把刚用过的组压到底下去；
///   3. **`cwd` 为 null 的组永远排最后**：「未指定工作区」不是用户挑过的目录，
///      它跟着最新时间往上飘会挤掉真实工作区的位置。
///
/// 同一时间戳的组按标题、再按键兜底排序：`List.sort` 不是稳定排序，不兜底的话
/// 每次 build 都可能换一次组顺序。
List<SessionGroup> groupSessionsByWorkspace(List<SessionSummary> ordered) {
  if (ordered.isEmpty) return const <SessionGroup>[];
  final buckets = <String, List<SessionSummary>>{};
  for (final s in ordered) {
    buckets.putIfAbsent(workspaceGroupKey(s.cwd), () => <SessionSummary>[]).add(s);
  }
  final groups = <SessionGroup>[
    for (final entry in buckets.entries)
      SessionGroup(
        key: entry.key,
        title: workspaceGroupTitle(entry.key == kNoWorkspaceGroupKey ? null : entry.key),
        sessions: entry.value,
      ),
  ];
  groups.sort((a, b) {
    if (a.isUngrouped != b.isUngrouped) return a.isUngrouped ? 1 : -1;
    final byTime = b.latest.compareTo(a.latest);
    if (byTime != 0) return byTime;
    final byTitle = a.title.compareTo(b.title);
    if (byTitle != 0) return byTitle;
    return a.key.compareTo(b.key);
  });
  return groups;
}

class SessionSummary {
  final String id;
  final String title;
  final String preview;
  final DateTime updatedAt;
  final int messageCount;

  /// 后端此刻是否在跑这个会话（`session.list` 的 `running`）。
  final bool running;

  /// 是否是一个从未被用过的空会话（`blank`）。界面上不强调它，但新建后立刻
  /// 返回列表时，用户能看出「这个还没开始」。
  final bool blank;

  /// 会话的工作目录（绝对路径），来自 `session/list` 每一行的 `cwd`。
  ///
  /// 这是**上游声明的真字段**，不是本地推测：
  /// `impl/protocol/dsh-host-apiproxy/lib/types/api/sessions.d.ts:145-175` 的
  /// `interface SessionSummary` 里有
  ///
  /// ```ts
  /// /** Session working directory (header.cwd passthrough); absent when unrecorded. */
  /// cwd?: string;
  /// ```
  ///
  /// 真机抓到的一行（`impl/fixtures/gateway/session-list.json`）：
  /// `{"sessionId":"session-1e06db63-…","cwd":"/tmp/probe-ws",…}`，投影里还有一份
  /// `projections.values.workingDirectory`。所以「按工作区分组」就是**按它分组**，
  /// 不需要另一条通道（旧实现等的是 `workspaceId` + `workspace/follow` 的流，
  /// 那个字段根本不存在）。
  ///
  /// null = 这个会话没记录过工作目录（`absent when unrecorded`），界面上归到
  /// [kUngroupedWorkspace] 组。**没有 `workspaceId` 字段**：上游的 `SessionSummary`
  /// 里就没有这个名字，之前按它判断「有没有工作区信息」，结论自然是「没有」。
  final String? cwd;

  const SessionSummary({
    required this.id,
    required this.title,
    this.preview = '',
    required this.updatedAt,
    this.messageCount = 0,
    this.running = false,
    this.blank = false,
    this.cwd,
  });
}

/// 分组口径（上游 `groupBy`）。
///
/// `workspace` 的口径是**会话的工作目录**（[SessionSummary.cwd]），不是「工作区
/// 引用」—— `session/list` 没有 `workspaceId`，但每一行都带 `cwd`（见
/// [SessionSummary.cwd] 的引用）。所以这一项现在真的能用，判断依据在
/// [groupSessionsByWorkspace]，不是常量。
///
/// `flat` 保留且仍是默认值：绝大多数设备上所有会话都在同一个 `cwd`，「单组」
/// 本来就和单列表长得一样（见 [_SessionListScreenState._body] 里的单组规则），
/// 默认改成分组只会让首帧多算一次分组。
enum _GroupBy { workspace, flat }

/// 排序口径（上游 `orderBy`）。
///
/// `manual` 的顺序存在本地 `settings.json`（`SettingsKeys.sessionsManualOrder`），
/// 见 [reconcileManualOrder]。
enum _OrderBy { updated, manual }

/// 归档筛选口径（对齐上游 `archivedFilter`：`default` / `show` / `only`）。
///
/// 上游默认是 `default`（工作区分组里默认不显示已归档的）—— 归档的语义就是
/// 「从工作区分组界面隐藏」。所以这里默认 [unarchived]（仅未归档），而不是
/// [all]。
enum _ArchiveFilter { all, unarchived, archived }

/// 侧栏面板列表里的全局面板。
///
/// 宽屏时**不压栈** —— 主区域切换（原版就是"侧栏保持可见、右侧主内容区换成
/// 插件/自动化任务页"，见 `dsh-client-ui-layout` 的 `selectPanel`）；窄屏（手机
/// 竖屏抽屉）仍是一整页压栈。谁负责压栈由 [SessionListScreen.onOpenPanel] 决定。
///
/// [sandboxFiles] 是**本项目自己加的**（上游没有「沙箱文件」面板）：它对应
/// `sandbox_fs_client.dart` 的三个根浏览，入口默认在「自动化任务」与「更多」
/// 之间，可被设置里的「侧栏入口」收进「更多」菜单（`SettingsKeys.sidebarSandboxFilesInMore`）。
enum SessionPanel { plugins, schedules, sandboxFiles }

class SessionListScreen extends StatefulWidget {
  final List<SessionSummary> sessions;
  final void Function(SessionSummary)? onOpen;

  /// 新建会话（普通入口：「新建会话」按钮）。
  final Future<void> Function()? onCreate;

  /// 带初始草稿的新建会话（「创建你的插件」用）：实现方负责新建会话、把
  /// [kCreatePluginDraft] 预填到输入框。不并入 [onCreate] 的参数 —— 那会把
  /// 所有现有调用点的函数形状一起改掉；两条路径做的事有差异（带草稿的那条
  /// 还要先关闭当前栈），分开两个字段各自如实。
  final Future<void> Function(String draft)? onCreateWithDraft;

  /// 「添加工作区」的落点：拿到一个**真实目录路径**，用该 cwd 新建会话并进入对话。
  ///
  /// null = 这个形态没有这个入口（桌面预览 / 某些测试）：那时按「点了没反应是
  /// 最坏的结果」处理 —— 给一句可读提示，而不是弹一个选完就丢的选择器。
  final Future<void> Function(String cwd)? onCreateInDirectory;
  final VoidCallback? onOpenSettings;
  final Widget? header;

  /// 首屏正在取列表。与「列表为空」是两件事：空列表要说明「还没有会话」，
  /// 加载中要说明「正在取」，混在一起用户会以为数据丢了。
  final bool loading;

  /// 取列表失败的原文。非 null 时列表位置显示错误与重试。
  final String? error;
  final Future<void> Function()? onRefresh;

  /// 作为宽屏左栏使用：没有 AppBar、没有悬浮按钮，底色用侧栏色，
  /// 设置入口固定在底部。窄屏（false）时是一张完整页面。
  final bool embedded;

  /// 当前选中的会话（只有 embedded 时用得上），决定哪一行高亮。
  final String? activeId;

  /// 归档成功且归档的正好是 [activeId] 那一行时回调。
  ///
  /// 窄屏抽屉用它「收掉抽屉 + 对话页」回到列表；宽屏不传 —— 那里中栏由外壳
  /// 监听归档集合清空，侧栏行本身不能操作导航栈。
  final VoidCallback? onActiveArchived;

  /// 收起成 56px 的图标轨。null 表示这条侧栏不能收（窄屏页面形态）。
  final VoidCallback? onCollapse;

  /// 插件页的数据源。null = 这个平台没有内嵌运行时（桌面、测试），插件页照常
  /// 打开，只是三组里只有静态那部分可用。
  final HarnessBridge? bridge;

  /// 插件页「已安装插件」卡片展开区里的构建期兼容性快照。
  final PluginRegistry? registry;

  /// 运行期插槽导出诊断（同一个展开区里的「UI 导出」那一行）。
  final ValueListenable<SlotDiagnostics?>? slotInfo;

  /// 本地偏好存储，只用于「手动排序」的顺序（`sessions.manualOrder`）。
  ///
  /// null = 这个形态不持久化（桌面预览 / 某些测试）：手动排序仍然能拖，
  /// 但顺序只活在这一次会话里，切走就回到默认。**不假装存下来了**。
  final SettingsStore? store;

  /// 归档集合的数据源（读基线 + 归档/恢复写入口）。
  ///
  /// null = 这个形态没有归档数据源（桌面预览 / 某些测试）：集合按空处理，
  /// 列表行为与未归档时一致，不假装能归档。
  final ArchiveStore? archive;

  /// 账号状态（侧栏左下角的头像 / 菜单读它）。
  ///
  /// null = 没有账号数据源（桌面 / 某些测试）：显示省略号 + 「更多」。
  final AccountStore? account;

  /// 菜单里的「登录 DeepSeek 账号」：落到设置页的账号分区。
  final VoidCallback? onOpenAccount;

  /// 面板行的接管者（**只有宽屏主壳会传**）。
  ///
  /// 非 null 时点「插件 / 自动化任务」不压栈，而是回调给外壳 —— 外壳把右侧主
  /// 内容区换成那一页，侧栏保持可见（原版行为）。[focusDiscover] 只在
  /// 「更多 → 浏览更多插件」时为 true（插件页直接落在市场/发现页）。
  final void Function(SessionPanel panel, {bool focusDiscover})? onOpenPanel;

  /// 当前激活的面板（宽屏由主壳的 `_panel` 驱动选中高亮）。null = 对话区。
  ///
  /// 窄屏压栈时值为 null，选中态退回本页自己的 `_pushedPanel`。
  final SessionPanel? activePanel;

  /// 「沙箱文件」页的数据源（测试注入假实现）。null = 走默认通道客户端。
  final SandboxFsClient? sandboxFs;

  const SessionListScreen({
    super.key,
    required this.sessions,
    this.onOpen,
    this.onCreate,
    this.onCreateWithDraft,
    this.onCreateInDirectory,
    this.onOpenSettings,
    this.header,
    this.loading = false,
    this.error,
    this.onRefresh,
    this.embedded = false,
    this.activeId,
    this.onActiveArchived,
    this.onCollapse,
    this.bridge,
    this.registry,
    this.slotInfo,
    this.store,
    this.archive,
    this.account,
    this.onOpenAccount,
    this.onOpenPanel,
    this.activePanel,
    this.sandboxFs,
  });

  @override
  State<SessionListScreen> createState() => _SessionListScreenState();
}

class _SessionListScreenState extends State<SessionListScreen> with WidgetsBindingObserver {
  String _query = '';

  /// 搜索框是否展开。上游是「点放大镜才把输入框撑开」，常驻一个输入框会占掉
  /// 一条会话行的位置，而手机侧栏本来就窄。
  bool _searchOpen = false;

  final TextEditingController _search = TextEditingController();
  final FocusNode _searchFocus = FocusNode();

  _GroupBy _groupBy = _GroupBy.flat;
  _OrderBy _orderBy = _OrderBy.updated;

  /// 默认「仅未归档」：对齐上游 `archivedFilter: "default"` —— 归档的语义就是
  /// 「从工作区分组界面隐藏」，默认把已归档的藏起来。
  _ArchiveFilter _archiveFilter = _ArchiveFilter.unarchived;

  /// 手动排序的当前顺序（sessionId 数组）。空表 = 还没排过，此时 [reconcileManualOrder]
  /// 会把列表按「新会话在前、其余按更新时间」铺一遍。
  List<String> _manualOrder = const <String>[];

  /// 折叠起来的工作区分组。
  ///
  /// 存**分组键**（[workspaceGroupKey]，也就是规范化后的 `cwd`）而不是下标或标题：
  /// 下标会随会话更新漂移（来一条新会话，收起的组就变成别的组）；标题会撞（两个
  /// 目录都叫 `bar` 是常事）。`cwd` 是绝对路径，唯一且稳定。
  final Set<String> _collapsedGroups = <String>{};

  bool _orderLoaded = false;

  /// 窄屏压栈形态下「当前面板是哪一行」。宽屏由主壳的 [SessionListScreen.activePanel]
  /// 驱动，这个值不参与。
  SessionPanel? _pushedPanel;

  /// 等 App 回到前台的一次等待（「去开启」全盘权限之后重新查授权）。
  ///
  /// 系统授权页的**授权结果不会从 `requestAllFilesAccess` 回包**，只能等 App
  /// resumed 之后再查一次 `allFilesAccess`。同一时刻只可能有一次等待。
  Completer<void>? _resumeWaiter;

  /// 上面那次等待的兜底定时器。
  Timer? _resumeTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.archive?.addListener(_onArchiveChanged);
    widget.account?.addListener(_onAccountChanged);
    unawaited(_loadLocalState());
  }

  /// 归档集合变了（基线到了 / 归档 / 恢复成功）就重绘列表与筛选。
  void _onArchiveChanged() {
    if (mounted) setState(() {});
  }

  /// 账号状态变了（设置页里登录 / 退出、侧栏里退出成功）就重绘启动器。
  void _onAccountChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    final waiter = _resumeWaiter;
    _resumeWaiter = null;
    if (waiter != null && !waiter.isCompleted) waiter.complete();
  }

  @override
  void didUpdateWidget(covariant SessionListScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.archive != widget.archive) {
      oldWidget.archive?.removeListener(_onArchiveChanged);
      widget.archive?.addListener(_onArchiveChanged);
    }
    if (oldWidget.account != widget.account) {
      oldWidget.account?.removeListener(_onAccountChanged);
      widget.account?.addListener(_onAccountChanged);
    }
    // 列表变了（新建 / 刷新 / 后端推了新会话）且当前就在手动排序：把新成员
    // 收进顺序里。放在 didUpdateWidget 而不是 build 里，是因为它会写盘 ——
    // build 里做副作用会在一次帧里写三五遍。
    if (_orderBy == _OrderBy.manual && oldWidget.sessions != widget.sessions) {
      _foldManualOrder();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _resumeTimer?.cancel();
    _resumeTimer = null;
    if (_resumeWaiter != null && !_resumeWaiter!.isCompleted) _resumeWaiter!.complete();
    _resumeWaiter = null;
    widget.account?.removeListener(_onAccountChanged);
    widget.archive?.removeListener(_onArchiveChanged);
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  /// 读一次本地视图状态：手动排序的顺序 + 折叠起来的工作区分组。
  ///
  /// 一次 [SettingsStore.load] 读两样，不是两次读盘 —— 两个键在同一个文件里。
  /// 读不到（没有 store / 没有文件 / 坏 JSON）就是空表 / 空集合，两者都等价于
  /// 「没有用户设置」，不是错误。
  Future<void> _loadLocalState() async {
    final store = widget.store;
    if (store == null) return;
    await store.load();
    if (!mounted) return;
    setState(() {
      _orderLoaded = true;
      _manualOrder = store.stringListOf(SettingsKeys.sessionsManualOrder);
      _collapsedGroups
        ..clear()
        ..addAll(store.stringListOf(SettingsKeys.sessionsCollapsedGroups));
    });
    // 读完补一次收口：读盘期间列表可能已经变了（后端推了新会话），
    // 那次 didUpdateWidget 里的收口因为「还没读完」被挡掉了。
    if (_orderBy == _OrderBy.manual) _foldManualOrder();
  }

  /// 把当前列表收进 [manualOrder]：新会话插最前，其余按更新时间追加在后。
  ///
  /// 只在顺序真的变了的时候写盘 —— 每次刷新都写一遍是无意义的 IO。
  ///
  /// 本地顺序还没读完时不收：那会把「存着 12 条顺序」当成「没有顺序」，然后把
  /// 按更新时间排的结果写回去，用户排好的顺序就没了。读完会再收一次（见
  /// [_loadLocalState]）。
  void _foldManualOrder() {
    if (widget.store != null && !_orderLoaded) return;
    final next = reconcileManualOrder(widget.sessions, _manualOrder);
    if (listEquals(next, _manualOrder)) return;
    setState(() => _manualOrder = next);
    _persistManualOrder(next);
  }

  void _persistManualOrder(List<String> order) {
    widget.store?.putStringList(SettingsKeys.sessionsManualOrder, order);
  }

  /// 拖动结束：把被拖的那一行挪到新位置，写盘。
  void _reorder(int oldIndex, int newIndex) {
    final items = _filtered;
    if (oldIndex < 0 || oldIndex >= items.length) return;
    // ReorderableListView 的 newIndex 是「插入到删除前的这个下标」，向下拖时
    // 要减一（这是它的约定，不是我们的 bug）。
    final target = newIndex > oldIndex ? newIndex - 1 : newIndex;
    final order = <String>[for (final s in items) s.id];
    final moved = order.removeAt(oldIndex);
    order.insert(target.clamp(0, order.length), moved);
    setState(() => _manualOrder = order);
    _persistManualOrder(order);
  }

  /// 「恢复默认排序」：清掉本地顺序，回到「最近更新」。
  void _resetManualOrder() {
    setState(() {
      _manualOrder = const <String>[];
      _orderBy = _OrderBy.updated;
    });
    // 写空表而不是不写：不写的话旧顺序会在下次启动时复活。
    _persistManualOrder(const <String>[]);
  }

  /// 排序（与归档筛选）之后的会话，顺序就是渲染顺序（分组时组内也用它）。
  List<SessionSummary> get _filtered {
    final q = _query.trim().toLowerCase();
    final archivedIds = widget.archive?.archivedIds ?? const <String>{};
    bool matchesArchive(SessionSummary s) {
      switch (_archiveFilter) {
        case _ArchiveFilter.all:
          return true;
        case _ArchiveFilter.unarchived:
          return !archivedIds.contains(s.id);
        case _ArchiveFilter.archived:
          return archivedIds.contains(s.id);
      }
    }
    final List<SessionSummary> out = widget.sessions
        .where((s) =>
            matchesArchive(s) &&
            (q.isEmpty ||
                s.title.toLowerCase().contains(q) ||
                s.preview.toLowerCase().contains(q)))
        .toList();
    if (_orderBy == _OrderBy.updated) {
      // 稳定的最近更新在前：`session.list` 本身按 updatedAt 降序，但注入的假
      // 数据源不保证，排序放在这里对两种来源都成立。
      out.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      return out;
    }
    // manual：先用本地顺序铺，再把顺序里没覆盖到的按更新时间补在后面。
    // 这一步不写盘（写盘在 [_foldManualOrder]），所以 build 可以放心调。
    final byId = <String, SessionSummary>{for (final s in out) s.id: s};
    final ordered = <SessionSummary>[];
    final taken = <String>{};
    for (final id in _manualOrder) {
      final s = byId[id];
      if (s == null) continue;
      ordered.add(s);
      taken.add(id);
    }
    final rest = out.where((s) => !taken.contains(s.id)).toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return <SessionSummary>[...ordered, ...rest];
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    // 窄屏不再套一个「会话」大标题的 AppBar：原版侧栏顶部就是品牌行，
    // 多一个标题会把整块内容压下去，看起来像另一个页面。设置入口挪到品牌行
    // 右侧，和桌面侧栏收起时的位置一致。
    final panel = widget.embedded
        ? ColoredBox(color: t.sidebarFill, child: _panel(context, t))
        : Scaffold(
            backgroundColor: t.sidebarFill,
            body: SafeArea(child: _panel(context, t)),
          );
    return panel;
  }

  Widget _panel(BuildContext context, DshTokens t) {
    final items = _filtered;
    // 原版侧栏根容器就是 6px 上下 / 8px 左右的内边距（`--dsh-sidebar-inline-padding`
    // 实测是 8px）。子元素不再各自加左右边距：新建按钮、面板行、列表项的左缘
    // 自然对齐在同一条线上。唯一的例外是品牌行 —— 上游 `logoRow` 另带 8px 左
    // 内边距，鲸鱼因此落在 16px，见 `_brand`。
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
      child: Column(
        children: [
          _brand(context, t),
          if (widget.header != null) widget.header!,
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 4, 10),
            child: _newSessionButton(context, t),
          ),
          _panelList(t),
          _workspaceHeader(t),
          Expanded(child: _body(items, t)),
          if (widget.embedded) ...[
            Divider(height: 1, thickness: DshTokens.hairline, color: t.borderL1),
            _settingsRow(),
          ],
        ],
      ),
    );
  }

  /// 品牌行。原版 `logoRow` 是固定 60px 高、内容靠左，里面装的是
  /// `sidebar.brand.mark`（`FishLogo`）+ `sidebar.brand.name`
  /// （`BrandWordmark includeMark: false`），两个图形各自 `size=24`、间距 5px。
  ///
  /// 之前这里是一个 24×24 的黑色圆角方块 + `Icons.bolt` + 文本 `dsh` ——
  /// 方向和原版一致（左标右字），但图形完全是自己画的，跟原版不是一个东西。
  /// 现在两个图形都在 `brand_mark.dart` 里按上游 SVG 逐字复刻。
  Widget _brand(BuildContext context, DshTokens t) {
    return SizedBox(
      height: 60,
      child: Row(
        children: [
          // 上游 `logoRow` 自己还带一层左内边距：
          //   `.hHd-Xa_logoRow{…height:60px;padding:8px 0 8px 8px}`
          // 加上侧栏根的 `padding:6px var(--dsh-sidebar-inline-padding)`（8px），
          // 鲸鱼的左缘落在 **16px**。原版就是这样，和下面的列表项并不共线 ——
          // 别为了「对齐好看」把这 8px 拿掉，那是自创几何。
          Padding(
            padding: const EdgeInsets.only(left: 8),
            // 原版的 logoRow 就是"图形贴左 + 右侧按钮靠右"，中间的空白由剩余
            // 空间吸收；不要套 Flexible/FittedBox —— 那会让 Row 把可用宽度按
            // flex 分给品牌，图形被等比缩小（实测 185 → 112，看着像另一个尺寸）。
            child: BrandIdentity(tokens: t),
          ),
          const Spacer(),
          if (!widget.embedded && widget.onOpenSettings != null)
            IconButton(
              key: const Key('open-settings'),
              icon: DshIcon(DshGlyphs.settings, size: 18, color: t.labelTertiary),
              onPressed: widget.onOpenSettings,
              tooltip: '设置',
              visualDensity: VisualDensity.compact,
            ),
          if (widget.onCollapse != null)
            IconButton(
              key: const Key('sidebar-collapse'),
              // 上游收起键是 `IconPanelLeftOutlineRegular size:16`
              // （dsh-client-ui-sidebar/lib/client.js:396）。
              icon: DshIcon(DshGlyphs.panelLeft, size: 16, color: t.labelTertiary),
              onPressed: widget.onCollapse,
              tooltip: '收起侧栏',
              visualDensity: VisualDensity.compact,
            ),
        ],
      ),
    );
  }

  /// 原版的 New Session 是一条 38px 高的描边按钮：底色比侧栏略亮、0.5px 边框、
  /// 内容居中，不是一条「幽灵链接」。之前是 34px 无边框加左对齐，看着像列表
  /// 里的一行；高度和边框齐了之后才像按钮。
  Widget _newSessionButton(BuildContext context, DshTokens t) {
    return SizedBox(
      height: 38,
      child: Material(
        color: t.bgLayer2,
        borderRadius: BorderRadius.circular(DshTokens.radiusMd),
        child: InkWell(
          key: const Key('new-session'),
          borderRadius: BorderRadius.circular(DshTokens.radiusMd),
          onTap: widget.onCreate == null ? null : () => unawaited(widget.onCreate!()),
          child: Container(
            decoration: BoxDecoration(
              border: Border.all(color: t.borderL3, width: DshTokens.hairline),
              borderRadius: BorderRadius.circular(DshTokens.radiusMd),
            ),
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                // 上游展开态侧栏的新会话按钮用 `IconNewChatOutlineMedium size:14`
                // （`dsh-client-ui-sidebar/lib/client.js:495`）。
                DshIcon(DshGlyphs.newChat, size: 14, stroke: kDshStrokeMedium, color: t.labelPrimary),
                const SizedBox(width: 6),
                Text(
                  '新建会话',
                  style: TextStyle(fontSize: 14, color: t.labelPrimary, fontWeight: FontWeight.w500),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ---- 面板列表（插件 / 自动化任务 / 更多）------------------------------------

  /// 面板列表。上游：
  ///
  ///   `.panelList{flex-direction:column;gap:2px;margin-bottom:8px}`
  ///   `.panelRow{align-items:center;gap:6px;min-height:36px;
  ///              padding:7px calc(12px - 3px);border-inline:3px solid transparent;
  ///              border-radius:var(--dsw-radius-md);line-height:22px}`（字号继承根部的 14px）
  ///   hover / 选中同色：`--dsw-alias-interactive-bg-hover`
  ///
  /// 那 3px 的透明 border 是上游为了让 hover 底色比行框**内缩 3px** 而设的
  /// （`--dsh-sidebar-paint-inset`）。这里用外层的 3px 内边距实现同一件事：
  /// 行框从 8px 开始、底色从 11px 开始，视觉与桌面版一致。
  Widget _panelList(DshTokens t) {
    // 「沙箱文件」入口的位置偏好（设置 → 沙箱设置 → 侧栏入口）。true = 收进
    // 「更多」菜单；false（默认）= 直接一行摆在「自动化任务」与「更多」之间。
    final sandboxInMore =
        widget.store?.boolOf(SettingsKeys.sidebarSandboxFilesInMore) ?? false;
    return Padding(
      padding: const EdgeInsets.fromLTRB(3, 0, 3, 8),
      child: Column(
        children: [
          _PanelRow(
            key: const Key('panel-plugins'),
            icon: DshGlyphs.pluginPinwheel,
            label: '插件',
            active: _panelActive(SessionPanel.plugins),
            onTap: () => unawaited(_openPlugins()),
          ),
          const SizedBox(height: 2), // `.panelList{gap:2px}`
          _PanelRow(
            key: const Key('panel-schedules'),
            icon: DshGlyphs.clock,
            label: '自动化任务',
            active: _panelActive(SessionPanel.schedules),
            onTap: () => unawaited(_openSchedules()),
          ),
          if (!sandboxInMore) ...[
            const SizedBox(height: 2),
            _PanelRow(
              key: const Key('panel-sandbox-files'),
              icon: DshGlyphs.folderOpen,
              label: '沙箱文件',
              active: _panelActive(SessionPanel.sandboxFiles),
              onTap: () => unawaited(_openSandboxFiles()),
            ),
          ],
          const SizedBox(height: 2),
          // 菜单要贴着这一行弹出来，所以除了测试用的 `Key('panel-more')` 之外
          // 还需要一个能定位 RenderObject 的 GlobalKey —— 两个 key 不能挂在同一个
          // widget 上，外面套一层 KeyedSubtree。
          KeyedSubtree(
            key: _moreRowKey,
            child: _PanelRow(
              key: const Key('panel-more'),
              icon: DshGlyphs.appsAdd,
              label: '更多',
              active: false,
              // 「更多」不是一个页面，是列表末尾的弹出菜单（上游 `.moreMenu{width:288px}`）。
              trailing: DshIcon(DshGlyphs.chevronDown, size: 14, color: t.labelTertiary),
              onTap: () => unawaited(_showMoreMenu()),
            ),
          ),
        ],
      ),
    );
  }

  /// 这一行当前是否高亮。宽屏由外壳的 `_panel` 说了算（面板在主区域里，选中态
  /// 得跟着主区域走）；窄屏压栈时退回本页自己的 `_pushedPanel`。
  bool _panelActive(SessionPanel panel) => (widget.activePanel ?? _pushedPanel) == panel;

  /// 「更多」菜单：上游两项（浏览更多插件 / 创建你的插件），加上本项目自己的
  /// 「沙箱文件」—— 但后者只在用户把侧栏入口设成「收进『更多』菜单」时出现
  /// （`SettingsKeys.sidebarSandboxFilesInMore == true`）。
  ///
  /// 上游 `dsh-client-ui-entry-customization` 往每个区域的「更多」里注册这两行：
  /// `浏览更多插件`（跳插件页的发现入口）与 `创建你的插件`。第二条在手机上的
  /// 落点是**让 Agent 把代码写出来**：关闭当前栈、新建会话、把起草提示词预填
  /// 到输入框（见 [kCreatePluginDraft]），插件装到设备上仍走插件页的安装入口。
  Future<void> _showMoreMenu() async {
    final rowContext = _moreRowKey.currentContext;
    final overlay = Overlay.of(context)?.context.findRenderObject() as RenderBox?;
    final box = rowContext?.findRenderObject() as RenderBox?;
    if (overlay == null || box == null) return;
    final topLeft = box.localToGlobal(Offset.zero, ancestor: overlay);
    final bottomRight = box.localToGlobal(box.size.bottomRight(Offset.zero), ancestor: overlay);
    final sandboxInMore =
        widget.store?.boolOf(SettingsKeys.sidebarSandboxFilesInMore) ?? false;
    final picked = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        Rect.fromPoints(topLeft, bottomRight),
        Offset.zero & overlay.size,
      ),
      items: <PopupMenuEntry<String>>[
        if (sandboxInMore)
          PopupMenuItem<String>(
            key: const Key('more-sandbox-files'),
            value: 'sandbox-files',
            child: SizedBox(
              width: 256, // 与下面两项同宽（上游 `.moreMenu{width:288px}` - 两侧 16）
              child: Row(children: [
                DshIcon(DshGlyphs.folderOpen, size: 16, color: DshTokens.of(context).labelSecondary),
                const SizedBox(width: 8),
                Text('沙箱文件', style: TextStyle(fontSize: 13.5, color: DshTokens.of(context).labelPrimary)),
              ]),
            ),
          ),
        PopupMenuItem<String>(
          key: const Key('more-browse'),
          value: 'browse',
          child: SizedBox(
            width: 256, // 上游 `.moreMenu{width:288px}` 减去两侧 16 的内边距
            child: Row(children: [
              DshIcon(DshGlyphs.pluginPinwheel, size: 16, color: DshTokens.of(context).labelSecondary),
              const SizedBox(width: 8),
              Text('浏览更多插件', style: TextStyle(fontSize: 13.5, color: DshTokens.of(context).labelPrimary)),
            ]),
          ),
        ),
        PopupMenuItem<String>(
          key: const Key('more-create'),
          value: 'create',
          child: SizedBox(
            width: 256,
            child: Row(children: [
              DshIcon(DshGlyphs.plus, size: 16, color: DshTokens.of(context).labelSecondary),
              const SizedBox(width: 8),
              Text('创建你的插件', style: TextStyle(fontSize: 13.5, color: DshTokens.of(context).labelPrimary)),
            ]),
          ),
        ),
      ],
    );
    if (!mounted || picked == null) return;
    if (picked == 'sandbox-files') {
      await _openSandboxFiles();
    } else if (picked == 'browse') {
      // 「浏览更多插件」的落点是**插件市场**（Discover），不是安装输入框：
      // 从侧栏点进来的人是来找东西的，先给一个搜索框比先给一个空输入框有用。
      await _openPlugins(focusDiscover: true);
    } else if (picked == 'create') {
      // 预填不自动发送：模型要先问清「它要解决什么问题」，这段提示词本身就是
      // 开场白，用户看一眼再发比直接替他发更稳。
      final create = widget.onCreateWithDraft;
      if (create != null) {
        await create(kCreatePluginDraft);
      } else if (widget.onCreate != null) {
        await widget.onCreate!();
      }
    }
  }

  final GlobalKey _moreRowKey = GlobalKey();

  Future<void> _openPlugins({bool focusDiscover = false}) async {
    final takeover = widget.onOpenPanel;
    if (takeover != null) {
      // 宽屏：主区域切换（侧栏保持可见），不压栈 —— 见 [SessionListScreen.onOpenPanel]。
      takeover(SessionPanel.plugins, focusDiscover: focusDiscover);
      return;
    }
    await _pushPanel(
      SessionPanel.plugins,
      PluginCenterScreen(
        bridge: widget.bridge,
        registry: widget.registry,
        slotInfo: widget.slotInfo,
        focusDiscover: focusDiscover,
        // 同一份偏好存储：插件页的「网页视图」开关写 settings.json，
        // 自造实例会用旧快照盖掉这里刚写的手动排序。
        settingsStore: widget.store,
      ),
    );
  }

  Future<void> _openSchedules() async {
    final takeover = widget.onOpenPanel;
    if (takeover != null) {
      takeover(SessionPanel.schedules);
      return;
    }
    await _pushPanel(SessionPanel.schedules, SchedulesPage(bridge: widget.bridge));
  }

  /// 「沙箱文件」入口（侧栏行或「更多 → 沙箱文件」共用）。
  Future<void> _openSandboxFiles() async {
    final takeover = widget.onOpenPanel;
    if (takeover != null) {
      // 宽屏：主区域切换（侧栏保持可见），不压栈。
      takeover(SessionPanel.sandboxFiles);
      return;
    }
    await _pushPanel(
      SessionPanel.sandboxFiles,
      SandboxFilesScreen(fs: widget.sandboxFs ?? const SandboxFsClient()),
    );
  }

  /// 压栈并维护面板的选中态。选中态在返回时清掉：返回之后用户站在侧栏上，
  /// 没有「当前面板」可言，留着底色会让人以为还停在那页。
  Future<void> _pushPanel(SessionPanel panel, Widget page) async {
    setState(() => _pushedPanel = panel);
    try {
      await Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => page));
    } finally {
      if (mounted) setState(() => _pushedPanel = null);
    }
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text, style: const TextStyle(fontSize: 13))),
    );
  }

  // ---- 归档 / 恢复 -----------------------------------------------------------

  /// 归档一行会话。
  ///
  /// 正在运行的会话先弹二次确认（归档会停掉它的 turn / 子智能体 / 后台任务 /
  /// 计划任务）；确认后带 `stopActivity:true`，取消则一个请求都不发。
  Future<void> _archiveSession(SessionSummary session) async {
    final archive = widget.archive;
    if (archive == null) {
      _toast('这个界面没有连接运行时，无法归档');
      return;
    }
    var stopActivity = false;
    if (session.running) {
      final confirmed = await _confirmArchiveRunning();
      if (!mounted || confirmed != true) return;
      stopActivity = true;
    }
    final result = await archive.archive(session.id, stopActivity: stopActivity);
    if (!mounted) return;
    if (!result.ok) {
      // 失败不改本地集合 —— 这一行留在原地，不让用户以为归档成功了。
      _toast('归档失败：${result.error ?? '未知原因'}');
      return;
    }
    // 归档的正是当前高亮 / 打开的会话：通知调用方收掉界面（窄屏：抽屉 + 对话页）。
    if (widget.activeId == session.id) widget.onActiveArchived?.call();
  }

  /// 恢复一行已归档的会话。
  Future<void> _unarchiveSession(SessionSummary session) async {
    final archive = widget.archive;
    if (archive == null) {
      _toast('这个界面没有连接运行时，无法恢复');
      return;
    }
    final result = await archive.unarchive(session.id);
    if (!mounted) return;
    if (!result.ok) {
      _toast('恢复失败：${result.error ?? '未知原因'}');
    }
  }

  Future<bool?> _confirmArchiveRunning() {
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('归档正在运行的会话'),
        content: const Text('该会话正在运行，归档会停止它的任务'),
        actions: [
          TextButton(
            key: const Key('archive-cancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            key: const Key('archive-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('归档'),
          ),
        ],
      ),
    );
  }

  // ---- 工作区分组头 -----------------------------------------------------------

  /// 工作区分组头。上游 `WorkspaceBrowser.module.css`：
  ///
  ///   `.sectionHeader{height:36px;padding-left:12px;border-radius:12px;gap:4px;
  ///                   color:label-tertiary;margin-bottom:4px;justify-content:flex-end}`
  ///   `.sectionLabel{max-width:45%;line-height:20px;font-size:13px}`
  ///   `.searchExpanded{height:32px;border:.5px solid border-l4;border-radius:12px}`
  ///
  /// 右侧三颗按钮（宽都是 28、图标各自 14 / 17 / 16）：搜索会话、视图选项
  /// （分组 + 排序）、添加工作区。
  Widget _workspaceHeader(DshTokens t) {
    return Padding(
      padding: const EdgeInsets.only(left: 12, top: 2, bottom: 4),
      child: SizedBox(
        height: 36,
        child: _searchOpen ? _searchField(t) : _headerActions(t),
      ),
    );
  }

  Widget _headerActions(DshTokens t) {
    return LayoutBuilder(builder: (context, constraints) {
      return Row(
        children: [
          // `max-width:45%`：标签再长也不挤掉右侧三颗按钮（上游同一条约束）。
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: constraints.maxWidth * 0.45),
            child: Text(
              '工作区',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13, height: 20 / 13, color: t.labelTertiary),
            ),
          ),
          const Spacer(),
          _HeaderAction(
            key: const Key('workspace-search'),
            glyph: DshGlyphs.search,
            size: 14,
            tooltip: '搜索会话',
            onTap: () => setState(() => _searchOpen = true),
          ),
          const SizedBox(width: 4), // `.headerActions{gap:4px}`
          KeyedSubtree(
            key: _viewOptionsKey,
            child: _HeaderAction(
              key: const Key('workspace-view-options'),
              glyph: DshGlyphs.slidersTwo,
              size: 16,
              tooltip: '视图选项',
              onTap: () => unawaited(_showViewOptions()),
            ),
          ),
          const SizedBox(width: 4),
          // 上游是 `IconProjectAddOutlineRegular`（项目+加号），尺寸 wide ? 16 : 18
          // —— 展开的侧栏就是 wide，取 16（dsh-client-ui-workspace/lib/client.js:4039）。
          _HeaderAction(
            key: const Key('workspace-add'),
            glyph: DshGlyphs.projectAdd,
            size: 16,
            tooltip: '添加工作区',
            onTap: () => unawaited(_addWorkspace()),
          ),
        ],
      );
    });
  }

  Widget _searchField(DshTokens t) {
    return Container(
      height: 32,
      padding: const EdgeInsets.only(right: 4),
      decoration: BoxDecoration(
        border: Border.all(color: t.borderL4, width: DshTokens.hairline),
        borderRadius: BorderRadius.circular(DshTokens.radiusMd),
      ),
      child: Row(
        children: [
          // 展开态上游把放大镜缩到 11 —— 输入框里它是装饰，不是按钮。
          SizedBox(
            width: 28,
            height: 32,
            child: Center(child: DshIcon(DshGlyphs.search, size: 11, color: t.labelCaption)),
          ),
          Expanded(
            child: TextField(
              key: const Key('session-search'),
              controller: _search,
              focusNode: _searchFocus,
              autofocus: true,
              style: TextStyle(fontSize: 13, color: t.labelPrimary),
              cursorHeight: 16,
              decoration: InputDecoration(
                isDense: true,
                border: InputBorder.none,
                hintText: '搜索会话名称',
                hintStyle: TextStyle(fontSize: 13, color: t.labelTertiary),
                contentPadding: EdgeInsets.zero,
              ),
              onChanged: (v) => setState(() => _query = v),
            ),
          ),
          SizedBox(
            width: 24,
            height: 24,
            child: InkWell(
              key: const Key('session-search-clear'),
              customBorder: const CircleBorder(),
              onTap: () {
                _search.clear();
                setState(() {
                  _query = '';
                  _searchOpen = false;
                });
              },
              child: Center(child: DshIcon(DshGlyphs.close, size: 13, color: t.labelSecondary)),
            ),
          ),
        ],
      ),
    );
  }

  /// 视图选项菜单：分组 + 排序 + 归档筛选。
  ///
  /// 三项都已接通：
  ///
  ///   * 分组：「按工作区」按 [SessionSummary.cwd] 分组（`session/list` 的
  ///     `cwd?: string`）。
  ///   * 排序：「最近更新」和「手动排序」都能用；手动排序的顺序存在本地
  ///     `settings.json`，拖动改顺序。
  ///   * 归档：`SessionSummary` 的成员表里**没有** `archived` 字段，归档集合
  ///     独立在 workspace registry 里（`workspace/follow` baseline 的
  ///     `archivedSessionIds`，写入口是 `workspace/archiveSession` /
  ///     `workspace/unarchiveSession`）。真值由 [ArchiveStore] 维护并注入到
  ///     [SessionListScreen.archive]。
  ///
  /// 默认筛选是「仅未归档」（对齐上游 `archivedFilter: "default"`）：工作区
  /// 分组默认不显示已归档的，用户可切「全部」或「仅归档」。
  Future<void> _showViewOptions() async {
    final button = _viewOptionsKey.currentContext;
    final overlay = Overlay.of(context)?.context.findRenderObject() as RenderBox?;
    final box = button?.findRenderObject() as RenderBox?;
    if (overlay == null || box == null) return;
    final topLeft = box.localToGlobal(Offset.zero, ancestor: overlay);
    final bottomRight = box.localToGlobal(box.size.bottomRight(Offset.zero), ancestor: overlay);
    final picked = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        Rect.fromPoints(topLeft, bottomRight),
        Offset.zero & overlay.size,
      ),
      items: _viewOptionItems(),
    );
    if (!mounted || picked == null) return;
    switch (picked) {
      case 'group-flat':
        setState(() => _groupBy = _GroupBy.flat);
        break;
      case 'group-workspace':
        setState(() => _groupBy = _GroupBy.workspace);
        break;
      case 'order-updated':
        setState(() => _orderBy = _OrderBy.updated);
        break;
      case 'order-manual':
        // 进手动排序时先把当前列表收进顺序里：否则第一帧是「本地顺序为空 →
        // 全部按更新时间」，看起来像顺序被重置了一次。
        setState(() => _orderBy = _OrderBy.manual);
        _foldManualOrder();
        break;
      case 'order-reset':
        _resetManualOrder();
        break;
      case 'filter-all':
        setState(() => _archiveFilter = _ArchiveFilter.all);
        break;
      case 'filter-unarchived':
        setState(() => _archiveFilter = _ArchiveFilter.unarchived);
        break;
      case 'filter-archived':
        setState(() => _archiveFilter = _ArchiveFilter.archived);
        break;
    }
  }

  final GlobalKey _viewOptionsKey = GlobalKey();

  List<PopupMenuEntry<String>> _viewOptionItems() {
    final t = DshTokens.of(context);
    PopupMenuItem<String> header(String text) => PopupMenuItem<String>(
          enabled: false,
          height: 26,
          child: Text(
            text,
            style: TextStyle(fontSize: DshTokens.fontMicro, fontWeight: FontWeight.w600, color: t.labelTertiary),
          ),
        );
    // 禁用行不编假的 value：给它们编一个 `archive-*` 假值只会让人以为下面还有
    // 一条会被执行的分支。
    PopupMenuItem<String> row(String? value, String label,
        {required bool selected, String? note, bool disabled = false}) {
      final tone = disabled ? t.labelTertiary : t.labelPrimary;
      return PopupMenuItem<String>(
        value: value,
        enabled: !disabled,
        child: SizedBox(
          width: 200, // `.viewOptionsMenu{min-width:200px}`
          child: Row(children: [
            SizedBox(
              width: 18,
              child: selected ? Icon(Icons.check, size: 14, color: t.labelPrimary) : null,
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(label, style: TextStyle(fontSize: 13, color: tone)),
                  if (note != null)
                    Text(note, style: TextStyle(fontSize: 10.5, color: t.labelTertiary)),
                ],
              ),
            ),
          ]),
        ),
      );
    }

    return <PopupMenuEntry<String>>[
      header('分组方式'),
      row(
        'group-workspace',
        '按工作区',
        selected: _groupBy == _GroupBy.workspace,
        note: '按会话的工作目录分组，可折叠',
      ),
      row('group-flat', '单列表', selected: _groupBy == _GroupBy.flat),
      const PopupMenuDivider(),
      header('排序方式'),
      row('order-updated', '最近更新', selected: _orderBy == _OrderBy.updated),
      row(
        'order-manual',
        '手动排序',
        selected: _orderBy == _OrderBy.manual,
        note: widget.store == null ? '拖动排序（这次不保存）' : '拖动排序，顺序存在本机',
      ),
      // 只在手动排序时给「恢复默认」：其它口径下它没有可恢复的东西，放在菜单里
      // 只会让人以为当前顺序是可以被重置的。
      if (_orderBy == _OrderBy.manual)
        row('order-reset', '恢复默认排序', selected: false, note: '清掉本机保存的顺序'),
      const PopupMenuDivider(),
      header('归档'),
      // 三项都可用：归档集合来自 workspace registry（见 [_showViewOptions]）。
      // 基线读取失败时在「仅归档」下面挂原因，不把筛选静默变成「全空」却不说为什么。
      row(
        'filter-all',
        '全部',
        selected: _archiveFilter == _ArchiveFilter.all,
      ),
      row(
        'filter-unarchived',
        '仅未归档',
        selected: _archiveFilter == _ArchiveFilter.unarchived,
      ),
      row(
        'filter-archived',
        '仅归档',
        selected: _archiveFilter == _ArchiveFilter.archived,
        note: _archiveFilterNote(),
      ),
    ];
  }

  /// 归档基线读取失败（或这个形态没有数据源）时给筛选菜单显示的一句原因。
  String? _archiveFilterNote() {
    final archive = widget.archive;
    if (archive == null) return null;
    final error = archive.loadError;
    if (error == null) return null;
    return '归档状态读取失败：$error';
  }

  /// 「添加工作区」。
  ///
  /// Android 的 SAF 只给 `content://`，DSH 要真实路径 —— 换算在原生侧
  /// （`ai.dsh/host.pickDirectory` → `TreePaths`），这里只负责「选 → 建 → 进对话」：
  ///
  /// * 选到目录 → 把路径交给 [SessionListScreen.onCreateInDirectory]（实现方用
  ///   `session/create` 的 `cwd` 建会话并进入对话）；
  /// * 用户取消 → **静默返回**。取消是一次正常操作，报错只会让人以为点错了；
  /// * 选不了（`path-unresolvable` / 本机卷 `unknown-volume`）→ 两句之一：
  ///   - 「所有文件访问权限」没授 → 弹框引导去开启（这是 Android 10+ scoped
  ///     storage 的常态，**授了就能选**，不该让用户以为这台设备不支持）；
  ///   - 已经授过了 → 一句可读原因（这时才真是这个目录不行）。
  Future<void> _addWorkspace() async {
    final create = widget.onCreateInDirectory;
    if (create == null) {
      _toast('这个界面没有新建工作区的入口');
      return;
    }
    await _pickWorkspaceInto(create, const WorkspacePicker());
  }

  /// 选目录的完整流程（[retried] = 已经为「授予权限」重试过一次）。
  ///
  /// 递归只可能深一层：`retried` 之后同一个失败不会再弹框，直接给原因 —— 否则
  /// 用户点了「去开启」但没真的授，回来会被同一个弹框困住。
  Future<void> _pickWorkspaceInto(
    Future<void> Function(String cwd) create,
    WorkspacePicker picker, {
    bool retried = false,
  }) async {
    final result = await picker.pick();
    if (!mounted) return;
    if (result.cancelled) return;
    final path = result.path;
    if (path != null) {
      await create(path);
      return;
    }
    if (!retried && result.isAccessBlocked) {
      final access = await picker.allFilesAccess();
      if (!mounted) return;
      if (!access.granted) {
        final granted = await _guideAllFilesAccess(picker);
        if (!mounted) return;
        if (granted == true) {
          // 授权成功：自动把刚才那次选择重试一遍（用户刚才选的就是想要的目录）。
          await _pickWorkspaceInto(create, picker, retried: true);
          return;
        }
        // null = 用户点了「取消」，不去开权限 —— 不再把原因甩给他；
        // false = 去了但没真的授上，落到下面把原因说清楚（保持提示）。
        if (granted == null) return;
      }
    }
    final reason = result.failureText;
    if (reason != null) _toast(reason);
  }

  /// 弹「需要所有文件访问权限」并引导去开启。
  ///
  /// 返回三态：`true` = 已授予；`false` = 去过系统页但没授上；`null` = 用户点了
  /// 「取消」（或者没拉起系统页）—— 调用方据此决定是重试、提示还是什么都不说。
  ///
  /// 系统授权页的授权结果不会从 `requestAllFilesAccess` 回包（API ≥ 30 只是拉起
  /// 设置页），所以这里要等 App resumed（[WidgetsBindingObserver]）之后再查一次
  /// `allFilesAccess`。
  Future<bool?> _guideAllFilesAccess(WorkspacePicker picker) async {
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('all-files-access-dialog'),
        title: const Text('需要所有文件访问权限'),
        content: const Text(
          'Android 10 及以上默认只允许访问应用自己的目录。授予「所有文件访问权限」后即可选择存储里的任意文件夹作为工作区。',
        ),
        actions: [
          TextButton(
            key: const Key('all-files-access-cancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            key: const Key('all-files-access-go'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('去开启'),
          ),
        ],
      ),
    );
    if (!mounted || go != true) return null;
    // 等待必须在**拉起系统页之前**挂上：拉起本身是异步的，有些设备把授权页做成
    // 半透明 Activity，主 Activity 根本不 pause，resumed 事件会在 `await` 期间
    // 就过去 —— 先挂上才不会漏掉它。
    final waiter = _beginResumeWait();
    try {
      final started = await picker.requestAllFilesAccess();
      if (!mounted) return null;
      if (!started) return false;
      await waiter;
    } finally {
      _endResumeWait();
    }
    if (!mounted) return null;
    final access = await picker.allFilesAccess();
    return access.granted;
  }

  /// 开始等 App 回到前台。超时只是兜底（永远收不到 resumed 的 ROM），
  /// 定时器在 [_endResumeWait] 里 cancel —— `flutter_test` 对测试结束时还挂着的
  /// Timer 会直接报错，留一个 30 秒的定时器会把无关的用例拖下水。
  Future<void> _beginResumeWait() {
    final waiter = Completer<void>();
    _resumeWaiter = waiter;
    _resumeTimer?.cancel();
    _resumeTimer = Timer(const Duration(seconds: 30), () {
      if (!waiter.isCompleted) waiter.complete();
    });
    return waiter.future;
  }

  void _endResumeWait() {
    _resumeTimer?.cancel();
    _resumeTimer = null;
    _resumeWaiter = null;
  }

  /// 侧栏左下角：原版 `settings.launcher` 位置的账号入口（`AccountMenu`）。
  ///
  /// 之前这里是一行「设置」（齿轮 + 文字，点了直接进设置页）。原版那个位置是
  /// **账号头像**：已登录显示圆形头像 + 名字，未登录显示省略号 + 「更多」，点开
  /// 才是菜单（设置 / 登录 DeepSeek 账号 或 退出登录）。见 `account_menu.dart`。
  Widget _settingsRow() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
      child: AccountLauncher(
        triggerKey: const Key('account-launcher'),
        account: widget.account,
        onOpenSettings: widget.onOpenSettings,
        onOpenAccount: widget.onOpenAccount,
      ),
    );
  }

  // ---- 会话列表 ---------------------------------------------------------------

  Widget _body(List<SessionSummary> items, DshTokens t) {
    if (widget.error != null && items.isEmpty) {
      return _Message(
        icon: Icons.cloud_off,
        title: '连不上运行时',
        detail: widget.error!,
        action: widget.onRefresh == null
            ? null
            : TextButton(
                key: const Key('session-retry'),
                onPressed: () => unawaited(widget.onRefresh!()),
                child: const Text('重试'),
              ),
      );
    }
    if (widget.loading && items.isEmpty) {
      return const _Message(icon: null, title: '正在读取会话…', detail: '');
    }
    if (items.isEmpty) {
      // 两种空态分开说（上游 `empty.none` / `empty.noMatches`）：搜索没命中时
      // 说「暂无会话」会让人以为会话被删了。
      final text = _query.trim().isNotEmpty
          ? '无匹配结果'
          : (_archiveFilter == _ArchiveFilter.archived ? '暂无归档会话' : '暂无会话');
      return _EmptyState(key: const Key('session-empty'), text: text);
    }
    // 分组只影响渲染：`items` 还是那一份排好序的会话，分组只是切桶。
    //
    // **单组不显示组头**：绝大多数设备上所有会话都在同一个 `cwd`，那时分组没有
    // 任何信息量，多出来的只是一行「bar 12」把首屏再压掉一条会话的位置。所以只有
    // 真的分成两组以上才换成分组渲染 —— 只有一组时直接走单列表，和「不分组」
    // 逐像素一致（顺带保住：单组 + 手动排序时拖动柄仍然在）。
    final Widget list;
    if (_groupBy == _GroupBy.workspace) {
      final groups = groupSessionsByWorkspace(items);
      list = groups.length > 1 ? _groupedList(groups, t) : _flatList(items, t);
    } else {
      list = _flatList(items, t);
    }
    if (widget.onRefresh == null) return list;
    return RefreshIndicator(
      key: const Key('session-refresh'),
      onRefresh: widget.onRefresh!,
      child: list,
    );
  }

  /// 单列表。手动排序时套一层 [ReorderableListView] —— 拖动只在「单列表」里
  /// 有意义：跨分组的拖动是另一个语义（等于换工作区），这里不做。
  Widget _flatList(List<SessionSummary> items, DshTokens t) {
    final archivedIds = widget.archive?.archivedIds ?? const <String>{};
    if (_orderBy == _OrderBy.manual) {
      return ReorderableListView.builder(
        key: const Key('session-list'),
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
        itemCount: items.length,
        // 默认的长按拖动在侧栏里会和「长按打开菜单」抢手势；改用一个明确的
        // 拖动柄（见 _SessionRow 的 trailing），长按仍然留给行本身。
        buildDefaultDragHandles: false,
        onReorder: _reorder,
        itemBuilder: (c, i) {
          final s = items[i];
          return _SessionRow(
            key: ValueKey<String>('manual-${s.id}'),
            session: s,
            active: widget.activeId == s.id,
            archived: archivedIds.contains(s.id),
            onTap: () => widget.onOpen?.call(s),
            onArchive: widget.archive == null ? null : () => unawaited(_archiveSession(s)),
            onUnarchive: widget.archive == null ? null : () => unawaited(_unarchiveSession(s)),
            trailing: ReorderableDragStartListener(
              index: i,
              child: Icon(Icons.drag_indicator, size: 14, color: t.labelCaption),
            ),
          );
        },
      );
    }
    return ListView.builder(
      key: const Key('session-list'),
      padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
      itemCount: items.length,
      itemBuilder: (c, i) {
        final s = items[i];
        return _SessionRow(
          session: s,
          active: widget.activeId == s.id,
          archived: archivedIds.contains(s.id),
          onTap: () => widget.onOpen?.call(s),
          onArchive: widget.archive == null ? null : () => unawaited(_archiveSession(s)),
          onUnarchive: widget.archive == null ? null : () => unawaited(_unarchiveSession(s)),
        );
      },
    );
  }

  /// 按工作区分组：分组头 + 折叠。
  ///
  /// 分组本身在 [groupSessionsByWorkspace] 里算（纯函数，单测直接打它）；
  /// 这里只负责把它摊成行，并按 [_collapsedGroups] 决定每组下面铺不铺会话。
  Widget _groupedList(List<SessionGroup> groups, DshTokens t) {
    final archivedIds = widget.archive?.archivedIds ?? const <String>{};
    // 摊平成一维再交给 ListView.builder：分组头的行高与会话行不同，
    // 用 sliver 嵌套反而要在三个地方同步滚动偏移。
    final rows = <Object>[];
    for (final g in groups) {
      final collapsed = _collapsedGroups.contains(g.key);
      rows.add(_GroupHeader(g, !collapsed));
      if (!collapsed) rows.addAll(g.sessions);
    }
    return ListView.builder(
      key: const Key('session-list'),
      padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
      itemCount: rows.length,
      itemBuilder: (c, i) {
        final row = rows[i];
        if (row is _GroupHeader) {
          return _GroupHeaderRow(
            key: Key('session-group-${row.group.key}'),
            header: row,
            onToggle: () => _toggleGroup(row.group.key),
          );
        }
        final s = row as SessionSummary;
        return _SessionRow(
          // 带上 key：折叠一组会让后面所有行的下标整体上移，没有 key 的话
          // hover 之类的行内状态会跟着下标跑到别的会话上去。
          key: ValueKey<String>('group-${s.id}'),
          session: s,
          active: widget.activeId == s.id,
          archived: archivedIds.contains(s.id),
          onTap: () => widget.onOpen?.call(s),
          onArchive: widget.archive == null ? null : () => unawaited(_archiveSession(s)),
          onUnarchive: widget.archive == null ? null : () => unawaited(_unarchiveSession(s)),
        );
      },
    );
  }

  /// 折叠 / 展开一个分组，并把结果写回 `settings.json`。
  ///
  /// 每次点击都写一次盘：折叠是低频操作（一次浏览顶多两三下），而「忘了写」的
  /// 代价是用户下次启动发现自己收起来的组又全展开了。
  void _toggleGroup(String key) {
    setState(() {
      if (!_collapsedGroups.remove(key)) _collapsedGroups.add(key);
    });
    _persistCollapsedGroups();
  }

  /// 落盘折叠状态。排序过再写，同一组折叠结果在文件里只有一种字节表示。
  void _persistCollapsedGroups() {
    final keys = _collapsedGroups.toList()..sort();
    widget.store?.putStringList(SettingsKeys.sessionsCollapsedGroups, keys);
  }
}

/// 面板行。样式见文件头的注释（36 高、7/9 内边距、12 圆角、6 间距、14/22 的字）。
///
/// 底色用 `--dsw-alias-interactive-bg-hover`（浅色 `#2631480f`、深色 `#ffffff14`，
/// 取自 [DshTokens.interactiveHover]），**选中与 hover 同色** —— 上游就是这么定的，
/// 不要再给选中态另配一个更重的颜色。
class _PanelRow extends StatefulWidget {
  /// 上游 glyph（`ICON_ARTWORK` 里的名字）。展开的侧栏这一列是 16px
  /// （`dsh-client-ui-sidebar/lib/client.js:223` 的 `size: wide ? 16 : 18`）。
  final DshGlyph icon;
  final String label;
  final bool active;
  final VoidCallback? onTap;
  final Widget? trailing;

  const _PanelRow({
    super.key,
    required this.icon,
    required this.label,
    this.active = false,
    this.onTap,
    this.trailing,
  });

  @override
  State<_PanelRow> createState() => _PanelRowState();
}

class _PanelRowState extends State<_PanelRow> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final highlighted = widget.active || _hover;
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: Material(
        color: highlighted ? t.interactiveHover : Colors.transparent,
        borderRadius: BorderRadius.circular(DshTokens.radiusMd),
        child: InkWell(
          borderRadius: BorderRadius.circular(DshTokens.radiusMd),
          hoverColor: t.interactiveHover,
          onTap: widget.onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 36),
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
            child: Row(
              children: [
                DshIcon(widget.icon, size: 16, color: t.labelPrimary),
                const SizedBox(width: 6), // `gap:6px`
                Expanded(
                  child: Text(
                    widget.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 14, height: 22 / 14, color: t.labelPrimary),
                  ),
                ),
                if (widget.trailing != null) widget.trailing!,
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 工作区头上一颗 28×28 的图标按钮（上游 `.iconButton{width:28px;height:28px}`，
/// 圆角 8、静息无底色、hover 上 `interactive-bg-hover`）。
class _HeaderAction extends StatelessWidget {
  final DshGlyph glyph;
  final double size;
  final String tooltip;
  final VoidCallback? onTap;

  const _HeaderAction({super.key, required this.glyph, required this.size, required this.tooltip, this.onTap});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(DshTokens.radiusSm),
        hoverColor: t.interactiveHover,
        child: SizedBox(
          width: 28,
          height: 28,
          child: Center(child: DshIcon(glyph, size: size, color: t.labelSecondary)),
        ),
      ),
    );
  }
}

/// 会话空态。上游 `WorkspaceBrowser.module.css`：
///
///   `.emptyState{flex-direction:column;align-items:center;gap:8px;margin-top:80px;
///                padding:0 12px;font-size:13px;line-height:20px;color:label-tertiary}`
///   `.emptyState>svg{color:label-caption;margin-bottom:4px}`（图标 24）
///
/// 图标用上游 `IconQueueOutlineRegular`（`queue-outline`，size 24）—— 就是图标集
/// 里那个「三行轮廓」字形，不再是 Material 的 `subject`。
///
/// 外面套 ListView 而不是裸 Column：那 80px 的 margin-top 在横屏的矮窗口里会
/// 撑破可用高度（侧栏自己已经吃掉 200 多 px），滚动容器让它在任何高度都不溢出。
class _EmptyState extends StatelessWidget {
  final String text;
  const _EmptyState({super.key, required this.text});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return ListView(
      padding: const EdgeInsets.only(top: 80, left: 12, right: 12),
      children: [
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            DshIcon(DshGlyphs.queue, size: 24, color: t.labelCaption),
            const SizedBox(height: 12), // svg 的 margin-bottom 4 + flex gap 8
            Text(
              text,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, height: 20 / 13, color: t.labelTertiary),
            ),
          ],
        ),
      ],
    );
  }
}

/// 一个工作区分组的头（数据）。
///
/// 上游侧栏的分组头是 36 高、13px 三级色、带一个折叠箭头与条数
/// （`WorkspaceBrowser.module.css` 的 `.sectionHeader`）。这里只留「组 + 折叠
/// 状态」，标题与条数从 [SessionGroup] 上取，样式在 [_GroupHeaderRow]。
class _GroupHeader {
  final SessionGroup group;
  final bool expanded;

  const _GroupHeader(this.group, this.expanded);
}

/// 工作区分组头。
///
/// 这一行只承载「这个目录叫什么、里面几条、现在收没收起来」三件事。
///
/// 它**没有**右侧的「在该工作区新建会话」：`session/create` 的请求体里确实有
/// `cwd` 形参，但手机端的「当前工作区」是**全局**的一个选择（对话页工作台），
/// 从某个组头新建会让「这条会话到底跑在哪个目录」出现两个互相矛盾的来源 ——
/// 用户以为按的是「在这个目录建」，而新建出来的会话可能落在全局那个目录。
/// 宁可少一个入口，等「多个工作区并行」这件事在设计上定下来再说。
class _GroupHeaderRow extends StatelessWidget {
  final _GroupHeader header;
  final VoidCallback onToggle;

  const _GroupHeaderRow({super.key, required this.header, required this.onToggle});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return SizedBox(
      height: 36,
      child: InkWell(
        onTap: onToggle,
        borderRadius: BorderRadius.circular(DshTokens.radiusSm),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Row(
            children: [
              DshIcon(
                header.expanded ? DshGlyphs.chevronDown : DshGlyphs.chevronRight,
                size: 14,
                color: t.labelTertiary,
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  header.group.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13, height: 20 / 13, color: t.labelTertiary),
                ),
              ),
              Text('${header.group.sessions.length}',
                  style: TextStyle(fontSize: 11, color: t.labelCaption)),
            ],
          ),
        ),
      ),
    );
  }
}

/// 一行会话。
///
/// 原版的会话行是 32 高、8 圆角、hover 一层 6% 的底色；标题单行，右侧时间是
/// 12px 三级色。没有副标题 —— 侧栏很窄，两行文字会把一屏压到六条以内。
///
/// 操作入口是**长按**打开菜单（归档 / 恢复）；已归档的行另外带一个可见的
/// 「恢复」按钮（「仅归档」筛选下用户一眼就能看到怎么退出归档态）。
class _SessionRow extends StatefulWidget {
  final SessionSummary session;
  final bool active;
  final VoidCallback? onTap;

  /// 这一行当前是否已归档（决定菜单项是「归档」还是「恢复」、以及是否显示
  /// 行内「恢复」入口）。
  final bool archived;

  final VoidCallback? onArchive;
  final VoidCallback? onUnarchive;

  /// 行尾的额外控件。手动排序时是拖动柄；其余情况为 null。
  final Widget? trailing;

  const _SessionRow({
    super.key,
    required this.session,
    this.active = false,
    this.onTap,
    this.archived = false,
    this.onArchive,
    this.onUnarchive,
    this.trailing,
  });

  @override
  State<_SessionRow> createState() => _SessionRowState();
}

class _SessionRowState extends State<_SessionRow> {
  bool _hover = false;

  Future<void> _showRowMenu() async {
    final s = widget.session;
    final overlay = Overlay.of(context)?.context.findRenderObject() as RenderBox?;
    final box = context.findRenderObject() as RenderBox?;
    if (overlay == null || box == null) return;
    final t = DshTokens.of(context);
    final topLeft = box.localToGlobal(Offset.zero, ancestor: overlay);
    final bottomRight = box.localToGlobal(box.size.bottomRight(Offset.zero), ancestor: overlay);
    final archived = widget.archived;
    final picked = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        Rect.fromPoints(topLeft, bottomRight),
        Offset.zero & overlay.size,
      ),
      items: <PopupMenuEntry<String>>[
        PopupMenuItem<String>(
          key: Key('session-menu-${s.id}'),
          value: archived ? 'unarchive' : 'archive',
          child: Row(children: [
            Icon(archived ? Icons.unarchive_outlined : Icons.archive_outlined,
                size: 16, color: t.labelSecondary),
            const SizedBox(width: 8),
            Text(archived ? '恢复' : '归档',
                style: TextStyle(fontSize: 13, color: t.labelPrimary)),
          ]),
        ),
      ],
    );
    if (!mounted || picked == null) return;
    if (picked == 'archive') widget.onArchive?.call();
    if (picked == 'unarchive') widget.onUnarchive?.call();
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final s = widget.session;
    final selected = widget.active || _hover;
    final hasMenu = widget.onArchive != null || widget.onUnarchive != null;
    return Padding(
      padding: const EdgeInsets.only(bottom: 1),
      child: MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: Material(
          color: widget.active ? t.navActive : (_hover ? t.interactiveHover : Colors.transparent),
          borderRadius: BorderRadius.circular(DshTokens.radiusSm),
          child: InkWell(
            key: Key('session-${s.id}'),
            borderRadius: BorderRadius.circular(DshTokens.radiusSm),
            onTap: widget.onTap,
            onLongPress: hasMenu ? () => unawaited(_showRowMenu()) : null,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 7, 8, 7),
              child: Row(
                children: [
                  if (s.running)
                    Container(
                      width: 5,
                      height: 5,
                      margin: const EdgeInsets.only(right: 7),
                      decoration: BoxDecoration(color: t.stateSuccess, shape: BoxShape.circle),
                    ),
                  Expanded(
                    child: Text(
                      s.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: DshTokens.fontSecondary,
                        height: 1.4,
                        fontWeight: selected ? FontWeight.w500 : FontWeight.w400,
                        color: s.blank ? t.labelTertiary : t.labelPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    relativeTime(s.updatedAt, DateTime.now()),
                    style: TextStyle(fontSize: 11, color: t.labelTertiary),
                  ),
                  if (widget.archived && widget.onUnarchive != null) ...[
                    const SizedBox(width: 4),
                    InkWell(
                      key: Key('session-restore-${s.id}'),
                      onTap: widget.onUnarchive,
                      borderRadius: BorderRadius.circular(DshTokens.radiusSm),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                        child: Text(
                          '恢复',
                          style: TextStyle(fontSize: 11, color: t.labelSecondary),
                        ),
                      ),
                    ),
                  ],
                  if (widget.trailing != null) ...[
                    const SizedBox(width: 4),
                    widget.trailing!,
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 错误/加载态。与空态分开：那两种状态要的是「说明 + 动作」，不是一句文案。
class _Message extends StatelessWidget {
  final IconData? icon;
  final String title;
  final String detail;
  final Widget? action;

  const _Message({required this.icon, required this.title, required this.detail, this.action});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) Icon(icon, size: 26, color: t.labelTertiary),
            if (icon != null) const SizedBox(height: 10),
            Text(title, style: TextStyle(fontSize: DshTokens.fontSecondary, color: t.labelSecondary)),
            if (detail.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(detail,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: DshTokens.fontCaption, color: t.labelTertiary, height: 1.5)),
            ],
            if (action != null) const SizedBox(height: 8),
            if (action != null) action!,
          ],
        ),
      ),
    );
  }
}

/// "刚刚 / 12 分钟前 / 昨天 / 3 月 4 日" — coarse on purpose: a transcript list
/// does not need seconds, and a locale-aware formatter would need the intl
/// package for one line of text.
String relativeTime(DateTime then, DateTime now) {
  final d = now.difference(then);
  if (d.inMinutes < 1) return '刚刚';
  if (d.inMinutes < 60) return '${d.inMinutes} 分钟前';
  if (d.inHours < 24) return '${d.inHours} 小时前';
  if (d.inDays == 1) return '昨天';
  if (d.inDays < 7) return '${d.inDays} 天前';
  return '${then.month} 月 ${then.day} 日';
}
