/// The native chat shell: message list, bubbles, tool cards, approval dialog,
/// composer. This is the P2 门禁 target — one full conversation end to end.
library chat_screen;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'client.dart';
import 'dsh_icons.dart';
import 'dsh_tokens.dart';
import 'harness_client.dart';
import 'question_sheet.dart';
import 'message_list.dart';
import 'right_sidebar.dart';
import 'session.dart';
import 'slots.dart';
import 'workspace_panel.dart';

/// 工作台列能停靠在右侧的最小宽度（dp）。
///
/// 低于它（手机竖屏）一列 340 宽会把会话压得只剩一条缝 —— 那时走底部抽屉
/// （`showWorkspaceSheet`）。
const double workspaceBreakpoint = 720;

/// 工作台列宽（终端 + 状态两页）。
const double workspaceColumnWidth = 340;

class ChatScreen extends StatefulWidget {
  final SessionStore store;
  final DshClient client;
  final String title;
  /// Plugin UI for `conversation.input.left` (styled IR rendered natively).
  final Widget? composerLeading;

  /// 页面出栈时回收自己那份 store/client。
  ///
  /// 每个会话一份 client 是刻意的：`HarnessDshClient` 把事件按 sessionId 过滤，
  /// 一个共享实例在上百个会话之后会拿着所有会话的订阅。代价是这里必须有人关。
  final VoidCallback? onDispose;

  /// 工作台要用它开终端；null 表示没有后端（桌面 Mock），此时不显示入口。
  final HarnessBridge? bridge;

  /// 当前会话 id，透给工作台显示。
  final String? sessionId;

  /// 进入会话时预填到输入框的草稿（不自动发送）。
  ///
  /// 「让 Agent 帮我创建预设模式」与「创建你的插件」都靠它落地：先把提示词
  /// 写进一个新会话的输入框，用户看过、改过再自己点发送 —— 预设的内容本来就是
  /// 要用户确认的东西，替用户按发送等于把确认环节跳过了。
  final String? initialDraft;

  /// 插件 UI 那一份（`boot.slots` / 运行期导出）。右栏的 tab 从它取
  /// `sidebar.right.pane.tab`（见 `right_sidebar.dart` 的结论）。
  final SlotBundle? slots;

  /// 插件事件回 Node 的出口（右栏里的按钮、地址栏输入、网页视图导航都走它）。
  final void Function(String eventId, Map<String, dynamic>? data)? onSlotEvent;

  /// 宽屏右栏由外壳负责时为 true —— 那时这里不再给"打开面板"的按钮
  /// （多一个入口会让人以为能开第二个右栏）。
  final bool rightPanelInShell;

  /// 当前会话是否已归档。决定三点菜单里那一项是「归档会话」还是「恢复会话」。
  ///
  /// 由外壳按 `ArchiveStore.isArchived(sessionId)` 算好传进来（聊天页自己不知道
  /// 归档集合在哪）；三点菜单做完成功的归档 / 恢复后本地也会翻转，不必等下一次
  /// 父级重建。
  final bool isArchived;

  /// 当前会话是否正在运行（`SessionSummary.running`）。
  ///
  /// 归档正在运行的会话必须二次确认并带 `stopActivity`（与侧栏行内的归档
  /// 行为一致，见 `session_list.dart` 的 `_archiveSession`）：不带这个标记
  /// 后端会用 `workspace/session-active` 拒绝。
  final bool sessionRunning;

  /// 归档当前会话。参数 `stopActivity` 为 true 表示同时停掉它的任务。
  ///
  /// 返回是否成功：失败时外壳已经弹过可读原因，这里只决定要不要把菜单文案翻成
  /// 「恢复会话」。null = 这个形态没有归档能力（桌面预览 / 旧测试）：菜单项
  /// 置灰，而不是点了没反应。
  final Future<bool> Function(bool stopActivity)? onArchive;

  /// 归档当前会话**成功之后**的通知（不成功 / 取消确认都不会调）。
  ///
  /// 窄屏用它关掉对话页回到列表（`pop` 这一页）；宽屏不传 —— 那里由外壳监听
  /// 归档集合把中栏清空，绝不能在这条路径上操作根路由。
  final VoidCallback? onArchived;

  /// 恢复当前已归档的会话。语义同 [onArchive]。null = 菜单项置灰。
  final Future<bool> Function()? onRestore;

  /// 三点菜单里的「新建会话」。
  final Future<void> Function()? onNewChat;

  /// 三点菜单里的「设置」。
  final VoidCallback? onOpenSettings;

  /// 窄屏的侧边栏抽屉。
  ///
  /// 非 null 时 AppBar 左上角给一颗菜单按钮（`open-sidebar`，`Icons.menu`）
  /// 打开它；宽屏（侧栏常驻）不传，于是这里没有多余入口，回到 Flutter 默认的
  /// leading 行为（压栈时是返回箭头）。内容是外壳那份 `SessionListScreen`
  /// （embedded 形态），不是第二套列表。
  final Widget? sidebarDrawer;

  const ChatScreen({
    super.key,
    required this.store,
    required this.client,
    this.title = 'dsh',
    this.composerLeading,
    this.onDispose,
    this.bridge,
    this.sessionId,
    this.initialDraft,
    this.slots,
    this.onSlotEvent,
    this.rightPanelInShell = false,
    this.isArchived = false,
    this.sessionRunning = false,
    this.onArchive,
    this.onArchived,
    this.onRestore,
    this.onNewChat,
    this.onOpenSettings,
    this.sidebarDrawer,
  });

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  final _focus = FocusNode();
  StreamSubscription<DshEvent>? _sub;

  /// 三点菜单里归档项的当前朝向。初值来自 [ChatScreen.isArchived]；成功归档 /
  /// 恢复之后当场翻转，用户不用返回列表再进来才看到文案变了。
  late bool _archived = widget.isArchived;

  /// 宽屏（≥720）右边的工作台列此刻是否展开。
  ///
  /// **默认收起**：新对话一进来就是一列干净的会话，右边不该先占掉 340 宽的
  /// 工作台（终端那列绝大多数时候用不上，而且新会话时它连 cwd 都还没定）。
  /// 每个 [ChatScreen] 实例都从收起开始（外壳换会话时 `ValueKey` 变了会重建；
  /// 同实例内切 sessionId 也会被 [didUpdateWidget] 复位）。
  bool _workspaceOpen = false;

  @override
  void initState() {
    super.initState();
    widget.store.addListener(_afterChange);
    _archived = widget.isArchived;
    // 带初始草稿进入时把它放进输入框（光标挪到末尾），并让输入框拿到焦点：
    // 用户通常只想改几个词就发送，再点一次输入框是把一次跳转的收益打折。
    final draft = widget.initialDraft;
    if (draft != null && draft.isNotEmpty) {
      _input.text = draft;
      _input.selection = TextSelection.collapsed(offset: draft.length);
      _focus.requestFocus();
    }
    // 模型目录是异步的：不主动要，下拉框会一直是空的。
    final c = widget.client;
    if (c is HarnessDshClient) c.requestModels();
  }

  @override
  void didUpdateWidget(covariant ChatScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 父级换了（例如侧栏里归档 / 恢复了同一个会话）：以父级传来的真值为准。
    if (oldWidget.isArchived != widget.isArchived) {
      _archived = widget.isArchived;
    }
    // 切换会话：工作台收起（新对话默认收起，切过去也不该把上一个会话开着的工作台
    // 带过来 —— 那列里的终端属于上一个会话的 cwd）。
    if (oldWidget.sessionId != widget.sessionId) {
      _workspaceOpen = false;
    }
  }

  @override
  void dispose() {
    widget.store.removeListener(_afterChange);
    _sub?.cancel();
    _input.dispose();
    _scroll.dispose();
    _focus.dispose();
    widget.onDispose?.call();
    super.dispose();
  }

  // Scroll anchoring now lives in MessageListView (B-10): it re-attaches only
  // when the user was already at the bottom, so reading history is not stolen.
  void _afterChange() {}

  /// 三点菜单的「归档会话」。
  ///
  /// 与侧栏行内归档同一条口径：正在运行的会话（本页还在流式输出，或者外壳知道
  /// 它在别处跑）先弹二次确认，确认后才带 `stopActivity: true`；取消一个请求
  /// 都不发。归档成功后本地把文案翻成「恢复会话」。
  Future<void> _handleArchive() async {
    final onArchive = widget.onArchive;
    if (onArchive == null) return;
    var stopActivity = false;
    if (widget.sessionRunning || widget.store.busy) {
      final confirmed = await _confirmArchiveRunning();
      if (!mounted || confirmed != true) return;
      stopActivity = true;
    }
    final ok = await onArchive(stopActivity);
    if (!mounted || !ok) return;
    setState(() => _archived = true);
    // 归档成功后的联动（窄屏：把这一页出栈回列表）。失败 / 取消已经在上面的
    // 分支返回，调用方看到的对话页原样保留。
    widget.onArchived?.call();
  }

  /// 三点菜单的「恢复会话」。
  Future<void> _handleRestore() async {
    final onRestore = widget.onRestore;
    if (onRestore == null) return;
    final ok = await onRestore();
    if (!mounted || !ok) return;
    setState(() => _archived = false);
  }

  Future<void> _handleNewChat() async {
    final onNewChat = widget.onNewChat;
    if (onNewChat == null) return;
    await onNewChat();
  }

  void _handleSettings() {
    widget.onOpenSettings?.call();
  }

  /// 归档运行中会话的二次确认。文案与 key 和 `session_list.dart` 里那颗一模
  /// 一样 —— 用户看到的是同一个问题，测试也按同一套 key 找。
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

  /// AppBar 右侧的三点菜单（横屏竖屏都显示）。
  ///
  /// 条目只放**真的有实现**的动作：归档 / 恢复按当前归档态切换，各自由的回调
  /// 决定可否点（回调缺失时置灰，而不是留一个按不动的假按钮）。
  Widget _moreMenu() {
    return PopupMenuButton<String>(
      key: const Key('chat-more'),
      // 上游三点菜单用的就是 `ellipsis-outline`（IconEllipsisOutlineRegular）。
      icon: DshIcon(DshGlyphs.ellipsis, size: 18, color: DshTokens.of(context).labelPrimary),
      tooltip: '更多',
      padding: EdgeInsets.zero,
      itemBuilder: (context) => <PopupMenuEntry<String>>[
        if (_archived)
          PopupMenuItem<String>(
            key: const Key('chat-restore'),
            value: 'restore',
            enabled: widget.onRestore != null,
            child: const Text('恢复会话', style: TextStyle(fontSize: 13)),
          )
        else
          PopupMenuItem<String>(
            key: const Key('chat-archive'),
            value: 'archive',
            enabled: widget.onArchive != null,
            child: const Text('归档会话', style: TextStyle(fontSize: 13)),
          ),
        PopupMenuItem<String>(
          key: const Key('chat-new'),
          value: 'new',
          enabled: widget.onNewChat != null,
          child: const Text('新建会话', style: TextStyle(fontSize: 13)),
        ),
        PopupMenuItem<String>(
          key: const Key('chat-settings'),
          value: 'settings',
          enabled: widget.onOpenSettings != null,
          child: const Text('设置', style: TextStyle(fontSize: 13)),
        ),
      ],
      onSelected: (value) {
        switch (value) {
          case 'archive':
            unawaited(_handleArchive());
            break;
          case 'restore':
            unawaited(_handleRestore());
            break;
          case 'new':
            unawaited(_handleNewChat());
            break;
          case 'settings':
            _handleSettings();
            break;
        }
      },
    );
  }

  /// 窄屏打开右栏：整页压栈。
  ///
  /// 为什么是整页而不是抽屉/半屏：右栏里装的是浏览器、文档预览、任务详情这类
  /// "要看得清"的内容，半屏高度不够、抽屉宽度不够。整页还顺带满足"打开时
  /// 隐藏输入框"—— 页面盖住了整个对话页，输入框自然不可见，也不需要额外开关。
  void _openRightPanel() {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => RightSidebarScreen(
        bundle: widget.slots,
        onEventPayload: widget.onSlotEvent,
      ),
    ));
  }

  Future<void> _send() async {
    final text = _input.text.trim();
    if (text.isEmpty || widget.store.busy) return;
    _input.clear();
    widget.store.addUser(text);
    final msg = widget.store.startAssistant();
    _sub?.cancel();
    _sub = widget.client
        .send(text: text, model: widget.store.model, history: widget.store.messages)
        .listen(
          (e) => _onEvent(msg.id, e),
          onError: (Object e) => widget.store.fail(msg.id, e.toString()),
          cancelOnError: true,
        );
  }

  void _onEvent(String id, DshEvent e) {
    switch (e.kind) {
      case DshEventKind.text:
        widget.store.appendDelta(id, e.text ?? '');
        break;
      case DshEventKind.thinking:
        widget.store.appendThinking(id, e.text ?? '');
        break;
      case DshEventKind.tool:
        if (e.tool != null) widget.store.upsertTool(id, e.tool!);
        break;
      case DshEventKind.approval:
        if (e.tool != null) _askApproval(id, e.tool!);
        break;
      case DshEventKind.question:
        _askQuestions(e.rpcId, e.questions);
        break;
      case DshEventKind.done:
        widget.store.finish(id);
        break;
      case DshEventKind.failure:
        widget.store.fail(id, e.error ?? 'unknown');
        break;
    }
  }

  /// The host is blocked until it gets one answer for the whole batch. An empty
  /// batch (nothing renderable) is answered as "skipped" rather than ignored:
  /// silence would leave the turn running forever.
  Future<void> _askQuestions(String? rpcId, List<AskQuestion> questions) async {
    if (!mounted) return;
    if (questions.isEmpty) {
      if (rpcId != null) widget.client.answerQuestion(rpcId, const []);
      return;
    }
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => QuestionSheet(
        questions: questions,
        onSubmit: (answers) {
          if (rpcId != null) widget.client.answerQuestion(rpcId, answers);
        },
      ),
    );
  }

  Future<void> _askApproval(String messageId, ToolCall call) async {
    final allow = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        final t = DshTokens.of(ctx);
        return AlertDialog(
          titlePadding: const EdgeInsets.fromLTRB(20, 18, 20, 0),
          title: const Text('允许执行工具？', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
          contentPadding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.lock_clock, size: 14, color: t.labelSecondary),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      call.name,
                      style: const TextStyle(fontSize: 12.5, fontFamily: 'monospace', fontWeight: FontWeight.w600),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                constraints: const BoxConstraints(maxHeight: 220),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: t.codeBlock,
                  borderRadius: BorderRadius.circular(DshTokens.radiusSm),
                  border: Border.all(color: t.borderL2, width: DshTokens.hairline),
                ),
                child: SingleChildScrollView(
                  child: Text(
                    call.args.isEmpty ? '（无参数）' : call.args,
                    style: TextStyle(fontSize: DshTokens.fontCaption, fontFamily: 'monospace', height: 1.5, color: t.labelSecondary),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '拒绝之后这一轮会继续，只是这个工具不会执行。',
                style: TextStyle(fontSize: DshTokens.fontCaption, height: 1.5, color: t.labelSecondary),
              ),
            ],
          ),
          actionsPadding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
          actions: [
            TextButton(
              key: const Key('approval-deny'),
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('拒绝', style: TextStyle(fontSize: 13)),
            ),
            ElevatedButton(
              key: const Key('approval-allow'),
              style: ElevatedButton.styleFrom(elevation: 0),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('允许', style: TextStyle(fontSize: 13)),
            ),
          ],
        );
      },
    );
    widget.client.resolveApproval(call.id, allow ?? false);
  }

  @override
  Widget build(BuildContext context) {
    // 右栏的 tab 列表：窄屏按钮的可用性、整页面板的内容都由它决定。
    // 放在 build 里算而不是缓存，是因为 `slots` 会在运行期导出到达时整份替换
    // （`main.dart` 的 `_slots` notifier），缓存下来的列表会变成上一份。
    final rightTabs = RightPanelTabs.of(widget.slots);
    final hasRightTabs = rightTabs.isNotEmpty;
    // 窄屏（侧栏不常驻）才有抽屉与左上角的菜单按钮；宽屏由外壳传 null，这里
    // 保持 Flutter 默认的 leading（只有压栈时才出现返回箭头）。
    final hasSidebarDrawer = widget.sidebarDrawer != null;
    return AnimatedBuilder(
      animation: widget.store,
      builder: (context, _) {
        final msgs = widget.store.messages;
        // 工作台列能不能停靠在右侧，看的是 **Scaffold 这一层的宽度**（与 body 的
        // 宽度一致）。一定要在 AppBar 外面算：AppBar 上那颗「工作台」键和 body
        // 必须用同一个判断 —— 用 MediaQuery 的宽度算，在三栏布局里会比中栏实际
        // 宽出一截，点了把状态置 true 却看不见列，就是用户说的"右边打不开"。
        return LayoutBuilder(builder: (context, constraints) {
          final canDockWorkspace =
              widget.bridge != null && constraints.maxWidth >= workspaceBreakpoint;
          final workspaceDocked = canDockWorkspace && _workspaceOpen;
          return Scaffold(
            drawer: widget.sidebarDrawer,
            appBar: AppBar(
              leading: hasSidebarDrawer
                  // Builder 是必须的：`Scaffold.of` 要拿到 AppBar 下面那一层
                  // Scaffold，直接用 build 的 context 会找不到。
                  ? Builder(
                      builder: (ctx) => IconButton(
                        key: const Key('open-sidebar'),
                        // 与侧栏的收起键同一枚图形（`panel-left-outline`）的水平镜像；
                        // 上游的「展开侧边栏」键就是它 + `scaleX(-1)`
                        // （dsh-client-ui-sidebar-right/lib/client.js:1530）。
                        // 这是一颗「展开侧边栏」键，不是「菜单」。
                        icon: DshIcon(
                          DshGlyphs.panelLeft,
                          size: 16,
                          mirrored: true,
                          color: DshTokens.of(ctx).labelPrimary,
                        ),
                        tooltip: '展开侧边栏',
                        onPressed: () => Scaffold.of(ctx).openDrawer(),
                      ),
                    )
                  : null,
              title: Text(
                widget.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w500, letterSpacing: 0),
              ),
              actions: [
                if (widget.client.models.length > 1)
                  DropdownButton<String>(
                    key: const Key('model-picker'),
                    value: widget.store.model,
                    hint: const Text('模型'),
                    underline: const SizedBox(),
                    isDense: true,
                    icon: const Icon(Icons.expand_more, size: 14),
                    style: TextStyle(
                      fontSize: DshTokens.fontCaption,
                      color: DshTokens.of(context).labelTertiary,
                    ),
                    items: widget.client.models
                        .map((m) => DropdownMenuItem(
                              value: m,
                              child: Text(m, style: TextStyle(fontSize: DshTokens.fontCaption, color: DshTokens.of(context).labelSecondary)),
                            ))
                        .toList(),
                    onChanged: (v) => widget.store.model = v,
                  ),
                // 右栏入口（窄屏形态）。图标是上游 `panel-left-outline` 的水平镜像
                // （dsh-client-ui-sidebar-right/lib/client.js:1530 的 `scaleX(-1)`）。
                //
                // 没有 tab 时**禁用**并说明原因：点了没反应比按不动更让人困惑。
                if (!widget.rightPanelInShell)
                  IconButton(
                    key: const Key('open-right-panel'),
                    icon: DshIcon(
                      DshGlyphs.panelLeft,
                      size: 16,
                      mirrored: true,
                      color: DshTokens.of(context).labelPrimary,
                    ),
                    tooltip: hasRightTabs ? '右侧面板' : RightPanelTabs.emptyHint,
                    onPressed: hasRightTabs ? () => _openRightPanel() : null,
                  ),
                if (widget.bridge != null)
                  // 工作台那颗键：宽屏（放得下一列）开关右侧那一列，窄屏走底部抽屉。
                  // 列开着时给一层选中底（`navActive`）—— 这个 Flutter 版本的
                  // IconButton 没有 `isSelected`，只能用底色表达「再点一次是收起」。
                  Container(
                    key: const Key('open-workspace-toggle'),
                    decoration: workspaceDocked
                        ? BoxDecoration(
                            color: DshTokens.of(context).navActive,
                            borderRadius: BorderRadius.circular(DshTokens.radiusSm),
                          )
                        : null,
                    child: IconButton(
                      key: const Key('open-workspace'),
                      icon: const Icon(Icons.terminal, size: 18),
                      tooltip: '工作台',
                      onPressed: canDockWorkspace
                          ? () => setState(() => _workspaceOpen = !_workspaceOpen)
                          : () => showWorkspaceSheet(context, widget.bridge, widget.sessionId),
                    ),
                  ),
                _moreMenu(),
                const SizedBox(width: 4),
              ],
            ),
            body: Builder(builder: (context) {
              final chat = Column(
                children: [
                  Expanded(
                    child: msgs.isEmpty
                        ? const _Empty()
                        : _Centered(
                            child: MessageListView(
                              key: const Key('message-list'),
                              messages: msgs,
                              controller: _scroll,
                              padding: const EdgeInsets.only(top: 16, bottom: 8),
                              itemBuilder: (c, m, i) => _MessageTile(message: m),
                            ),
                          ),
                  ),
                  // 输入框和消息列同宽：两者边缘对齐，视线才不会在底部拐一下。
                  _Centered(
                    child: _Composer(
                      controller: _input,
                      focus: _focus,
                      busy: widget.store.busy,
                      onSend: _send,
                      leading: widget.composerLeading,
                    ),
                  ),
                ],
              );
              // 工作台列**默认收起**（`_workspaceOpen = false`）：新对话一进来不该
              // 先被占掉 340 宽。手机上放不下一列 340 宽的面板 —— 那里走底部抽屉
              // （AppBar 上那颗键）。
              if (!workspaceDocked) return chat;
              return Row(
                children: [
                  Expanded(child: chat),
                  Container(
                    key: const Key('workspace-column'),
                    width: workspaceColumnWidth,
                    decoration: BoxDecoration(
                      border: Border(left: BorderSide(color: DshTokens.of(context).borderL1, width: DshTokens.hairline)),
                    ),
                    child: WorkspacePanel(bridge: widget.bridge, sessionId: widget.sessionId),
                  ),
                ],
              );
            }),
          );
        });
      },
    );
  }
}

/// 把对话内容收进 748 宽的列（`--dsh-chat-content-width`）。
///
/// 桌面上这是居中的一列；手机上窗口本身就比 748 窄，于是退化成 16 的左右
/// 留白。两种情况下断行位置都和桌面一致 —— 这决定了同一段话在两端的换行
/// 是否一样。
class _Centered extends StatelessWidget {
  final Widget child;
  const _Centered({required this.child});

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, c) {
      final pad = math.max(16.0, (c.maxWidth - DshTokens.contentWidth) / 2);
      return Padding(padding: EdgeInsets.symmetric(horizontal: pad), child: child);
    });
  }
}

class _Empty extends StatelessWidget {
  const _Empty();

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.bolt, size: 22, color: t.labelTertiary),
          const SizedBox(height: 10),
          Text('开始一段新对话', style: TextStyle(fontSize: DshTokens.fontBody, color: t.labelTertiary)),
        ],
      ),
    );
  }
}

class _MessageTile extends StatelessWidget {
  final Message message;
  const _MessageTile({required this.message});

  @override
  Widget build(BuildContext context) {
    final isUser = message.role == Role.user;
    return Padding(
      // 用户与助手之间 16，同一条消息内部的工具卡之间 6。
      padding: EdgeInsets.only(top: isUser ? 16 : 0, bottom: 16),
      child: Column(
        crossAxisAlignment: isUser ? CrossAxisAlignment.end : CrossAxisAlignment.start,
        children: [
          if (message.thinking.isNotEmpty && !isUser) _Thinking(text: message.thinking),
          if (message.text.isNotEmpty) _Bubble(text: message.text, isUser: isUser, streaming: message.streaming),
          for (final call in message.tools) _ToolCard(call: call),
          if (message.error != null)
            _ErrorRow(text: message.error!),
        ],
      ),
    );
  }
}

/// 用户消息是一个右对齐的气泡（`--dsw-specific-bubble` + `radius-xl`），
/// 助手回复**没有气泡** —— 原版就是这样，正文直接落在背景上。
class _Bubble extends StatelessWidget {
  final String text;
  final bool isUser;
  final bool streaming;
  const _Bubble({required this.text, required this.isUser, this.streaming = false});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final body = Text(
      text,
      style: TextStyle(
        fontSize: DshTokens.fontBody,
        height: isUser ? DshTokens.lineBody / DshTokens.fontBody : DshTokens.lineProse / DshTokens.fontBody,
        color: t.labelPrimary,
      ),
    );
    if (!isUser) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Flexible(child: body),
          if (streaming)
            Padding(
              padding: const EdgeInsets.only(left: 6, bottom: 6),
              child: SizedBox(
                width: 7,
                height: 7,
                child: CircularProgressIndicator(strokeWidth: 1.4, color: t.labelTertiary),
              ),
            ),
        ],
      );
    }
    return Row(
      mainAxisAlignment: MainAxisAlignment.end,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Flexible(
          child: Container(
            // 气泡最宽 82%：再宽就和助手正文分不清边界了（源码里的 `userStack`）。
            constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.82),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            decoration: BoxDecoration(
              color: t.bubble,
              borderRadius: BorderRadius.circular(DshTokens.radiusXl),
            ),
            child: body,
          ),
        ),
        if (streaming)
          Padding(
            padding: const EdgeInsets.only(left: 6, bottom: 3),
            child: SizedBox(
              width: 7,
              height: 7,
              child: CircularProgressIndicator(strokeWidth: 1.4, color: t.labelTertiary),
            ),
          ),
      ],
    );
  }
}

/// 一轮对话出错时的行。原版是「10px 圆点 + 加粗标题 + 灰色正文 + 错误码」，
/// 不用红底块 —— 红底块在长对话里像一条横幅，反而盖住了内容。
class _ErrorRow extends StatelessWidget {
  final String text;
  const _ErrorRow({required this.text});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 2, bottom: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 6, right: 8),
            child: Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(color: t.stateError, shape: BoxShape.circle),
            ),
          ),
          Expanded(
            child: RichText(
              text: TextSpan(
                style: TextStyle(fontSize: DshTokens.fontSecondary, height: 1.45, color: t.labelSecondary),
                children: [
                  TextSpan(text: '出错了 ', style: TextStyle(color: t.stateError, fontWeight: FontWeight.w600)),
                  TextSpan(text: text),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Thinking extends StatefulWidget {
  final String text;
  const _Thinking({required this.text});
  @override
  State<_Thinking> createState() => _ThinkingState();
}

class _ThinkingState extends State<_Thinking> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6, top: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            key: const Key('thinking-toggle'),
            borderRadius: BorderRadius.circular(6),
            onTap: () => setState(() => _open = !_open),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 3),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(_open ? Icons.expand_more : Icons.chevron_right, size: 14, color: t.labelTertiary),
                  const SizedBox(width: 2),
                  Text('思考', style: TextStyle(fontSize: 11.5, color: t.labelSecondary)),
                  const SizedBox(width: 4),
                  Text('${widget.text.length} 字', style: TextStyle(fontSize: 10.5, color: t.labelTertiary)),
                ],
              ),
            ),
          ),
          if (_open)
            Container(
              margin: const EdgeInsets.only(top: 4, left: 16),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: t.bgLayer2,
                borderRadius: BorderRadius.circular(DshTokens.radiusSm),
                border: Border.all(color: t.borderL1, width: DshTokens.hairline),
              ),
              child: Text(
                widget.text,
                style: TextStyle(fontSize: 11.5, height: 1.6, fontFamily: 'monospace', color: t.labelSecondary),
              ),
            ),
        ],
      ),
    );
  }
}

/// 工具卡：默认两行摘要，点开看完整参数与输出。
///
/// 「一次工具调用占半屏」是聊天界面最容易被骂的地方 —— agent 一个任务能调十几次
/// 工具，默认全展开会把对话淹掉；但完全折叠又挡住了排错需要的原文。所以默认
/// 摘要 + 一次点击展开。
class _ToolCard extends StatefulWidget {
  final ToolCall call;
  const _ToolCard({required this.call});

  @override
  State<_ToolCard> createState() => _ToolCardState();
}

class _ToolCardState extends State<_ToolCard> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final call = widget.call;
    late IconData icon;
    late Color color;
    late String label;
    switch (call.status) {
      case ToolStatus.running:
        icon = Icons.autorenew;
        color = t.labelSecondary;
        label = '运行中';
        break;
      case ToolStatus.done:
        icon = Icons.check_circle_outline;
        color = t.stateSuccess;
        label = '完成';
        break;
      case ToolStatus.failed:
        icon = Icons.error_outline;
        color = t.stateError;
        label = '失败';
        break;
      case ToolStatus.rejected:
        icon = Icons.block;
        color = t.stateWarn;
        label = '已拒绝';
        break;
      case ToolStatus.awaitingApproval:
        icon = Icons.lock_clock;
        color = t.stateWarn;
        label = '待审批';
        break;
    }
    final hasMore = call.args.isNotEmpty || call.result != null;
    return Container(
      key: Key('tool-${call.id}'),
      margin: const EdgeInsets.only(top: 6),
      width: double.infinity,
      decoration: BoxDecoration(
        color: t.bgBase,
        border: Border.all(color: t.borderL2, width: DshTokens.hairline),
        borderRadius: BorderRadius.circular(DshTokens.radiusSm),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            onTap: hasMore ? () => setState(() => _open = !_open) : null,
            borderRadius: BorderRadius.circular(DshTokens.radiusSm),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 8, 8),
              child: Row(
                children: [
                  _StatusIcon(icon: icon, color: color, spinning: call.status == ToolStatus.running),
                  const SizedBox(width: 7),
                  Flexible(
                    child: Text(
                      call.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: DshTokens.fontSecondary,
                        fontWeight: FontWeight.w500,
                        color: t.labelPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(label, style: TextStyle(fontSize: DshTokens.fontMicro, color: color)),
                  const Spacer(),
                  if (hasMore)
                    Icon(_open ? Icons.expand_less : Icons.expand_more, size: 15, color: t.labelTertiary),
                ],
              ),
            ),
          ),
          if (!_open && call.args.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
              child: Text(
                call.args,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: DshTokens.fontMicro, fontFamily: 'monospace', color: t.labelTertiary),
              ),
            ),
          if (_open) ...[
            if (call.args.isNotEmpty) _Block(label: '参数', text: call.args, tone: t.bgLayer2, monoColor: t.labelSecondary),
            if (call.result != null) _Block(label: '输出', text: call.result!, tone: t.codeBlock, monoColor: t.labelSecondary),
            const SizedBox(height: 8),
          ],
        ],
      ),
    );
  }
}

/// 运行中的工具图标转起来。静止的 `autorenew` 和「卡住了」看起来一样。
class _StatusIcon extends StatefulWidget {
  final IconData icon;
  final Color color;
  final bool spinning;

  const _StatusIcon({required this.icon, required this.color, required this.spinning});

  @override
  State<_StatusIcon> createState() => _StatusIconState();
}

class _StatusIconState extends State<_StatusIcon> with SingleTickerProviderStateMixin {
  // 必须在 initState 里建，不能用 `late final` 的惰性初始化：一个从未旋转过
  // 的图标（spinning=false）不会碰 `_c`，于是 dispose() 里那句 `_c.dispose()`
  // 反而会**第一次**构造 controller —— 此时 element 已经 deactivate，查
  // TickerMode 会抛 "Looking up a deactivated widget's ancestor"。
  late final AnimationController _c;

  @override
  void initState() {
    super.initState();
    _c = AnimationController(vsync: this, duration: const Duration(seconds: 2));
    if (widget.spinning) _c.repeat();
  }

  @override
  void didUpdateWidget(covariant _StatusIcon old) {
    super.didUpdateWidget(old);
    if (widget.spinning && !_c.isAnimating) _c.repeat();
    if (!widget.spinning && _c.isAnimating) _c.stop();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final icon = Icon(widget.icon, size: 14, color: widget.color);
    if (!widget.spinning) return icon;
    return RotationTransition(turns: _c, child: icon);
  }
}

class _Block extends StatelessWidget {
  final String label;
  final String text;
  final Color tone;
  final Color? monoColor;

  const _Block({required this.label, required this.text, required this.tone, this.monoColor});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 0, 10, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: TextStyle(fontSize: 10, letterSpacing: 0.4, color: t.labelTertiary)),
          const SizedBox(height: 3),
          Container(
            width: double.infinity,
            constraints: const BoxConstraints(maxHeight: 240),
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: tone,
              borderRadius: BorderRadius.circular(DshTokens.radiusXs + 2),
            ),
            child: SingleChildScrollView(
              child: Text(
                text,
                style: TextStyle(
                  fontSize: DshTokens.fontCaption,
                  fontFamily: 'monospace',
                  height: 1.5,
                  color: monoColor ?? t.labelSecondary,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 输入区。
///
/// 原版是一个居中的大圆角框（`radius-xl` 以上），框内右上角是文本、右下角
/// 是发送圆钮。手机上把发送钮留在框外右侧 —— 框内右侧会让输入区变窄，而窄
/// 屏最缺的就是宽度。
class _Composer extends StatelessWidget {
  final TextEditingController controller;
  final FocusNode focus;
  final bool busy;
  final VoidCallback onSend;
  final Widget? leading;

  const _Composer({
    required this.controller,
    required this.focus,
    required this.busy,
    required this.onSend,
    this.leading,
  });

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.only(top: 6, bottom: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            if (leading != null) ...[leading!, const SizedBox(width: 4)],
            Expanded(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 148),
                child: Container(
                  decoration: BoxDecoration(
                    color: t.inputFill,
                    borderRadius: BorderRadius.circular(DshTokens.radiusXl + 4),
                    border: Border.all(color: t.borderL2, width: DshTokens.hairline),
                  ),
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  child: TextField(
                    key: const Key('composer-input'),
                    controller: controller,
                    focusNode: focus,
                    minLines: 1,
                    maxLines: 5,
                    textInputAction: TextInputAction.newline,
                    style: TextStyle(fontSize: DshTokens.fontBody, height: 1.45, color: t.labelPrimary),
                    decoration: InputDecoration(
                      hintText: '发消息…',
                      hintStyle: TextStyle(fontSize: DshTokens.fontBody, color: t.labelTertiary),
                      isDense: true,
                      filled: false,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                    ),
                    onSubmitted: (_) => onSend(),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              width: 34,
              height: 34,
              child: Material(
                color: busy ? t.bgLayer2 : t.primaryFill,
                shape: const CircleBorder(),
                child: InkWell(
                  key: const Key('send-button'),
                  customBorder: const CircleBorder(),
                  onTap: busy ? null : onSend,
                  child: Center(
                    child: busy
                        ? SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 1.8, color: t.labelTertiary),
                          )
                        : Icon(Icons.arrow_upward, size: 17, color: t.onPrimary),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
