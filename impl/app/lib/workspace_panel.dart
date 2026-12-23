/// 侧边工作台：终端 + 文件。
///
/// 布局思路来自 dsh-better-sidebar（右侧栏 + 底部面板的「随手用」工作台），
/// 但手机上放不下一列固定侧栏，所以同一份内容两种落法：
///
/// * 窄屏 —— 底部全高抽屉，从聊天页的终端按钮拉起；
/// * 宽屏（≥ 720dp）—— 右侧一列，聊天与终端并排（**默认收起**，由聊天页
///   AppBar 上那颗键开关，见 `chat_screen.dart` 的 `_workspaceOpen`）。
///
/// 两种落法共用 [WorkspacePanel]，因为里面装什么与怎么摆是两件事：后者是
/// 布局问题，前者是能力问题。
///
/// Tab 结构对齐原版桌面右侧工作台：固定的「终端」「文件」两个 tab；「文件」里
/// 点开一个文件后，右侧追加一个以文件名为标题的预览 tab（可多个，带 × 关闭，
/// 重复点同一文件复用并选中）。原版没有「状态」tab —— 那一页已移除。
///
/// 为什么不用 `TabBar` / `TabBarView`：`TabController` 的长度在运行期会随预览
/// tab 增减，`DefaultTabController` + 动态 `TabBar` 会重建整棵子树，终端
/// （`TerminalController` + `TerminalView`）的 State 会被丢掉、正在跑的 shell
/// 直接断掉。这里用自定义横向 tab 条 + `IndexedStack`：切 tab 只是换 index，
/// 终端与各预览的 State 一直活着。
library workspace_panel;

import 'package:flutter/material.dart';

import 'dsh_tokens.dart';

import 'harness_client.dart';
import 'sandbox_file_widgets.dart';
import 'sandbox_fs_client.dart';
import 'terminal_controller.dart';
import 'terminal_view.dart';

class WorkspacePanel extends StatefulWidget {
  /// null 表示运行时没起来：面板照常显示，但终端页给的是原因而不是黑屏。
  final HarnessBridge? bridge;
  final String? sessionId;
  final VoidCallback? onClose;

  /// 「文件」tab 的数据源。默认走 `ai.dsh/host` 通道；测试注入假实现。
  final SandboxFsClient sandboxFs;

  const WorkspacePanel({
    super.key,
    required this.bridge,
    this.sessionId,
    this.onClose,
    this.sandboxFs = const SandboxFsClient(),
  });

  @override
  State<WorkspacePanel> createState() => _WorkspacePanelState();
}

class _WorkspacePanelState extends State<WorkspacePanel> {
  TerminalController? _term;

  /// 当前选中的 tab id：`terminal` / `files` / `preview:<path>`。
  String _active = 'terminal';

  /// 已打开的预览 tab（按打开顺序存路径）。
  final List<String> _previews = <String>[];

  /// 「文件」tab 是否被访问过。没点过就不建文件树 —— 一打开工作台就先发
  /// `fs.list` 是不必要的（而且没通道时会先闪一下错误态）。
  bool _filesVisited = false;

  @override
  void initState() {
    super.initState();
    _openTerminal();
  }

  void _openTerminal() {
    final bridge = widget.bridge;
    if (bridge == null) return;
    final c = TerminalController(bridge, cwd: null, sandbox: true);
    _term = c;
    // pty.open 失败（如 pty-sandbox-unavailable）只走 notifyListeners()，
    // 不监听的话界面会一直停在「终端没有起来」/空白。
    c.addListener(_onTermChanged);
    // 不 await：start() 里的 request 会等 ack，而界面要立刻能画出来（用户点了
    // 终端就该看到黑屏 + 光标，而不是一个转圈）。
    c.start();
  }

  /// TerminalController 只在 start() 失败的 catch 里 notify（不是每帧刷），
  /// 这里重建一次即可让错误提示出来。
  void _onTermChanged() {
    if (!mounted) return;
    setState(() {});
  }

  void _disposeTerm() {
    final term = _term;
    if (term == null) return;
    term.removeListener(_onTermChanged);
    term.dispose();
    _term = null;
  }

  void _restartTerminal() {
    _disposeTerm();
    setState(_openTerminal);
  }

  @override
  void dispose() {
    _disposeTerm();
    super.dispose();
  }

  void _selectTab(String id) {
    setState(() {
      _active = id;
      if (id == 'files' || id.startsWith('preview:')) _filesVisited = true;
    });
  }

  /// 点文件：没有预览 tab 就追加一个；已经有就复用并选中（原版行为）。
  void _openFile(SandboxFsEntry entry) {
    setState(() {
      _filesVisited = true;
      if (!_previews.contains(entry.path)) _previews.add(entry.path);
      _active = 'preview:${entry.path}';
    });
  }

  /// 关掉一个预览 tab。关的是当前 tab 时选中它左边那个（没有就落回「文件」）。
  void _closePreview(String path) {
    setState(() {
      final index = _previews.indexOf(path);
      if (index < 0) return;
      _previews.removeAt(index);
      if (_active != 'preview:$path') return;
      if (_previews.isEmpty) {
        _active = 'files';
      } else {
        _active = 'preview:${_previews[index > 0 ? index - 1 : 0]}';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final tabIds = <String>[
      'terminal',
      'files',
      for (final p in _previews) 'preview:$p',
    ];
    final rawIndex = tabIds.indexOf(_active);
    final activeIndex = rawIndex < 0 ? 0 : rawIndex;
    return Column(
      children: [
        _header(context),
        _tabBar(t),
        Expanded(
          child: IndexedStack(
            index: activeIndex,
            children: [
              _terminalTab(),
              _filesVisited ? _filesTab() : const SizedBox.shrink(),
              for (final p in _previews)
                FilePreviewView(
                  key: ValueKey('workspace-preview-$p'),
                  fs: widget.sandboxFs,
                  root: SandboxRoot.workspace,
                  path: p,
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _header(BuildContext context) {
    return Container(
      height: 40,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: DshTokens.of(context).bgBase,
        border: Border(bottom: BorderSide(color: DshTokens.of(context).borderL1, width: DshTokens.hairline)),
      ),
      child: Row(
        children: [
          const Icon(Icons.dashboard_customize_outlined, size: 15),
          const SizedBox(width: 8),
          const Text('工作台', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
          const Spacer(),
          if (_term != null && _term!.session.exited)
            TextButton(
              key: const Key('workspace-restart'),
              onPressed: _restartTerminal,
              child: const Text('重启', style: TextStyle(fontSize: 12)),
            ),
          if (widget.onClose != null)
            IconButton(
              key: const Key('workspace-close'),
              iconSize: 18,
              onPressed: widget.onClose,
              icon: const Icon(Icons.close),
            ),
        ],
      ),
    );
  }

  /// 自定义横向 tab 条（见库注释：动态 TabBar 会重建子树）。
  Widget _tabBar(DshTokens t) {
    return Container(
      height: 34,
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: t.borderL1, width: DshTokens.hairline)),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            _fixedTab(t, 'terminal', '终端', const Key('workspace-tab-terminal')),
            _fixedTab(t, 'files', '文件', const Key('workspace-tab-files')),
            for (final path in _previews) _previewTab(t, path),
          ],
        ),
      ),
    );
  }

  Widget _fixedTab(DshTokens t, String id, String label, Key key) {
    final active = _active == id;
    return InkWell(
      key: key,
      onTap: () => _selectTab(id),
      child: Container(
        height: 34,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(
              color: active ? t.labelPrimary : Colors.transparent,
              width: 1.5,
            ),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: active ? FontWeight.w600 : FontWeight.w400,
            color: active ? t.labelPrimary : t.labelSecondary,
          ),
        ),
      ),
    );
  }

  Widget _previewTab(DshTokens t, String path) {
    final id = 'preview:$path';
    final active = _active == id;
    final name = path.split('/').last;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        InkWell(
          key: Key('workspace-tab-preview-$path'),
          onTap: () => _selectTab(id),
          child: Container(
            height: 34,
            padding: const EdgeInsets.only(left: 12, right: 4),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  color: active ? t.labelPrimary : Colors.transparent,
                  width: 1.5,
                ),
              ),
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 120),
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                  color: active ? t.labelPrimary : t.labelSecondary,
                ),
              ),
            ),
          ),
        ),
        InkWell(
          key: Key('workspace-tab-close-$path'),
          onTap: () => _closePreview(path),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
            child: Icon(Icons.close, size: 12, color: t.labelTertiary),
          ),
        ),
        const SizedBox(width: 4),
      ],
    );
  }

  Widget _terminalTab() {
    if (widget.bridge == null) {
      return const _Notice(
        icon: Icons.cloud_off,
        title: '运行时还没就绪',
        detail: '终端跑在 libnode 里。冷启动要解压一万多个文件，完成后这里会自动可用。',
      );
    }
    final term = _term;
    if (term == null) {
      return const _Notice(icon: Icons.error_outline, title: '终端没有起来', detail: '');
    }
    if (term.error != null) {
      return _Notice(
        icon: Icons.error_outline,
        title: '打不开终端',
        detail: term.error!,
        action: TextButton(
          key: const Key('workspace-retry'),
          onPressed: _restartTerminal,
          child: const Text('重试'),
        ),
      );
    }
    return TerminalView(
      key: const Key('workspace-terminal'),
      session: term.session,
      title: term.shell,
      onInput: term.input,
      onResize: term.resize,
    );
  }

  Widget _filesTab() {
    return SandboxFileTree(
      fs: widget.sandboxFs,
      root: SandboxRoot.workspace,
      onOpenFile: _openFile,
      // 切到「终端」/ 预览 tab 时暂停 4s 轮询（IndexedStack 保留树的状态）。
      active: _active == 'files',
    );
  }
}

class _Notice extends StatelessWidget {
  final IconData icon;
  final String title;
  final String detail;
  final Widget? action;

  const _Notice({required this.icon, required this.title, required this.detail, this.action});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 26, color: t.labelTertiary),
            const SizedBox(height: 10),
            Text(title, style: TextStyle(fontSize: DshTokens.fontSecondary, color: t.labelSecondary)),
            if (detail.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(detail,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: DshTokens.fontCaption, height: 1.5, color: t.labelTertiary)),
            ],
            if (action != null) const SizedBox(height: 8),
            if (action != null) action!,
          ],
        ),
      ),
    );
  }
}

/// 拉出工作台（**窄屏**那条路）。
///
/// 宽屏（≥720）不走这里 —— 那里的工作台是右侧可开关的一列（`chat_screen.dart`
/// 的 `_workspaceOpen`，默认收起）。只有放不下一列 340 的窄屏才从底部拉抽屉。
Future<void> showWorkspaceSheet(
  BuildContext context,
  HarnessBridge? bridge,
  String? sessionId, {
  SandboxFsClient? sandboxFs,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: const Color(0xFF0C0C0C),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
    ),
    builder: (ctx) => FractionallySizedBox(
      heightFactor: 0.88,
      child: SafeArea(
        top: false,
        child: WorkspacePanel(
          bridge: bridge,
          sessionId: sessionId,
          onClose: () => Navigator.of(ctx).pop(),
          sandboxFs: sandboxFs ?? const SandboxFsClient(),
        ),
      ),
    ),
  );
}
