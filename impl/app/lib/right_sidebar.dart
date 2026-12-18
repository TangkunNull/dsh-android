// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

/// 右侧栏（上游 `sidebar.right`）的宿主实现。
///
/// ── 上游依据（读源码，不是估值）────────────────────────────────────────────
///
/// **列宽** — `impl/node_modules/@deepseek-ai/dsh-client-ui-layout/lib/client.js`
///   * `:39-48` `computeColumns(viewport, sidebar, rightbar, collapsedWidth, centeredSidebar)`：
///     `s = clamp(sidebar, 264, 420)`；`available = viewport - s - 400`；
///     `r = rightbar === 0 || available < 300 ? 0 : min(available, clamp(rightbar, 300, viewport * 0.7))`。
///     即：右栏最小 300、最大 70% 视口，且中栏至少留 400 —— 三者取最紧的那个；
///     放不下（`available < 300`）时右栏宽度是 **0**，也就是"不占位"。
///   * `:16` `SIDEBAR_AUTO_COLLAPSE = 1024`（侧栏自动收成图标轨的断点，与右栏宽度无关）。
///   * `:18` `RIGHTBAR_MAX_RATIO = .7`；`:20` `RIGHTBAR_DEFAULT_RATIO = .45`。
///   * `:265` 没有存过偏好时 `rightbarPreference = viewport * 0.45`。
///   * `:354` 真正的网格：`grid-template-columns: <s>px minmax(<r?400:0>px,1fr) minmax(0,<rightbarMax>px)`
///     —— 第三列的上限就是 `clamp(preference, 300, viewport*0.7)`。
///   * `:389-392` 这一列渲染 `renderSlot("rightbar", {width, viewportWidth, canShow: r > 0})`。
///   * `:359` `cols.rightbar === 0` 时给 frame 打 `data-rightbar-collapsed`
///     —— "没有 tab / 放不下" 时右栏**整列消失**，不是留一条空列。
///
/// **列样式** — 同一份 CSS（`:74` 的 `.pI_x6G_rightbarCol`）：
///   `grid-area:1/3; min-width:0; position:relative; overflow:visible`，底色
///   `background: var(--dsw-alias-bg-base)`（darwin 分支显式写了这条）。
///   右栏里第一块面板：`._tabHost{border-left:.5px solid var(--dsw-alias-border-l4)}`。
///
/// **tab 条** — dockkit 的样式不在已装包里（`@deepseek-ai/dsh-client-ui-dockkit`
/// 不在 node_modules），只能从桌面端编译产物里读：
/// `impl/node_modules/@deepseek-ai/dsh-web-frontend/dist/assets/index-lh_YM6sT.css`
/// （模块哈希 `_3oazc`，一条行内 CSS）：
///   * `._tabStrip_3oazc_239{display:flex;gap:4px;align-items:center;height:28px;
///     padding:10px 6px 0 var(--dsh-dockkit-strip-inline-start,10px)}` → 条高 38（28+10）。
///   * `._tab_3oazc_136{min-width:80px;max-width:170px;height:28px;padding:0 10px;
///     color:label-secondary;font-size:var(--dsh-content-font-size-secondary,13px);
///     line-height:1;border-radius:var(--dsw-radius-sm)}`。
///   * `._tabActive_3oazc_349{color:label-primary;background:var(--dsw-alias-markdown-tag)}`。
///   * `._tab_3oazc_136:hover{background:var(--dsw-alias-interactive-bg-hover)}`。
///   * `._tabClose_3oazc_425{position:absolute;top:4px;right:4px;width:20px;height:20px;
///     color:label-tertiary;opacity:0}`，`:focus-within/:hover/._tabActive` 时 `opacity:1`。
///   * `._tabTitle_3oazc_392{display:flex;gap:5px;align-items:center;min-width:0}`。
///
/// **窄屏** — 上游没有"窄屏右栏"这个概念（它是桌面布局，窄到放不下就整列消失）。
/// 移动端要能看面板，本项目把它做成整页：聊天页顶部一个按钮进入，返回键退出。
/// 图标取上游"打开右侧边栏"那枚按钮的同族图形：
/// `dsh-client-ui-sidebar-right/lib/client.js:1530` 的 `dsh-icon-panel-left-outline-regular`
/// 加 `transform: scaleX(-1)`（同一行 CSS 的 `._collapseGlyph`），Material 里最近的
/// 是 `Icons.view_sidebar_outlined`（右侧栏图案）。
///
/// ── tab 的数据从哪来（结论，先跑导出确认过）──────────────────────────────
///
/// 结论：**每个 tab 自带正文**，就在 `sidebar.right.pane.tab` 的**每一条 entry** 里，
/// 不需要去 `sidebar.right.tab.*` 里按 id 映射。证据：
///
///   * 上游 `dsh-client-ui-sidebar-right/lib/client.js:1560-1582` 的 `TabSlot`：
///     正文是 `renderSlot("sidebar.right.pane.tab", {}, {entryKey: definition.id ?? tab.kind})`
///     —— **按 entryKey 只渲染那一条注册**，所以一条 entry 就是一整个 tab 的正文。
///   * 真导出（`node tools/diag-slot-nodes.mjs sidebar`，本机 0.2.2-rc.1）：
///     `sidebar-browser: sidebar.right.pane.tab=19 sidebar.right.pane.tab.title=3`
///     —— 19 个节点是"工具栏 + 地址栏 + 网页视图"，不是标签按钮。
///   * 同一份导出里标题另有座位：`sidebar.right.pane.tab.title`，一个 tab 类型注册
///     一条，与正文**同序**（都按包名排序注册，见 `src/host/slot-export.mjs` 的
///     合并循环）。所以第 i 个 tab 的名字取 `.title` 的第 i 条。
///   * `sidebar.right.tab.document` / `.tab.files.actions` / `.tab.guide*` 是
///     **那一个 tab 内部再往下分的座位**（文档预览的正文、文件页的按钮、空态引导），
///     它们由各自的正文组件自己 `renderSlot` 出来，不参与"有哪些 tab"。
///
/// 因此本文件只认 `sidebar.right.pane.tab`：一条 entry = 一个 tab，
/// 名字取同序号的 `.title`。数量对不齐时（某个包只注册了正文）多出来的按无标题处理。
library right_sidebar;

import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'dsh_tokens.dart';
import 'ir.dart';
import 'renderer.dart';
import 'slots.dart';
import 'theme.dart';
import 'webview_gate.dart';

/// 右栏的几何与断点：`dsh-client-ui-layout` 的 `computeColumns` 逐行搬过来。
class RightbarMetrics {
  const RightbarMetrics._();

  /// 右栏最大占视口比例（上游 `RIGHTBAR_MAX_RATIO`，client.js:18）。
  static const double maxRatio = 0.7;

  /// 没存过偏好时的默认比例（上游 `RIGHTBAR_DEFAULT_RATIO`，client.js:20 / :265）。
  static const double defaultRatio = 0.45;

  /// 右栏最小宽度（`clampWidth(rightbar, 300, ...)`，client.js:42）。
  static const double minWidth = 300;

  /// 中栏最小宽度（`available = viewport - s - 400`，client.js:41）。
  static const double centreMin = 400;

  /// 侧栏自动收成图标轨的断点（`SIDEBAR_AUTO_COLLAPSE`，client.js:16）。
  ///
  /// 本项目在 900 就进宽屏，且侧栏收起是手动的，所以这里只作为对照常量留着：
  /// 右栏宽度**不看**这个断点，只看 [widthFor]。
  static const double sidebarAutoCollapse = 1024;

  /// tab 条总高：28 的条 + 上内边距 10（`._tabStrip_3oazc_239`）。
  static const double stripHeight = 38;

  /// 单个 tab 的高度（`._tab_3oazc_136{height:28px}`）。
  static const double tabHeight = 28;

  /// tab 条的内边距：上 10、左 10、右 6、下 0（`padding:10px 6px 0 10px`）。
  static const EdgeInsets stripPadding = EdgeInsets.fromLTRB(10, 10, 6, 0);

  /// tab 之间的间距（`gap:4px`）。
  static const double tabGap = 4;

  static const double tabMinWidth = 80;
  static const double tabMaxWidth = 170;
  static const double tabPadding = 10;
  static const double tabFontSize = 13;
  static const double tabRadius = 8;

  /// 关闭按钮 20×20，定位 `top:4px right:4px`（`._tabClose_3oazc_425`）。
  static const double closeSize = 20;
  static const double closeInset = 4;

  /// tab 标题里图标与文字的间距（`._tabTitle_3oazc_392{gap:5px}`）。
  static const double titleGap = 5;

  /// 标题图标边长：上游 `._iconButton svg{width:15px}` 同族，标题图标本身没有
  /// 固定尺寸（由插件 CSS 给），取 15 与工具栏图标一致。
  static const double titleIconSize = 15;

  /// 求右栏宽度。0 = **不建这一列**（上游 `data-rightbar-collapsed`）。
  ///
  /// 逐行对应 `computeColumns`：
  /// ```js
  /// s = sidebar === 0 ? collapsedWidth : clamp(sidebar, 264, 420);
  /// available = viewport - s - 400;
  /// r = rightbar === 0 || available < 300 ? 0
  ///     : min(available, clamp(rightbar, 300, viewport * 0.7));
  /// ```
  ///
  /// [sidebar] 是本项目左栏的实际宽度（展开 280 / 收起 56），[preference] 是
  /// 用户拖过的宽度，没传就按 `viewport * 0.45`（上游默认）。
  static double widthFor(
    double viewport, {
    double sidebar = DshTokens.sidebarWidth,
    double? preference,
  }) {
    if (viewport <= 0) return 0;
    final s = sidebar == 0 ? DshTokens.sidebarRail : math.min(420.0, math.max(264.0, sidebar));
    final available = viewport - s - centreMin;
    if (available < minWidth) return 0;
    final want = preference ?? viewport * defaultRatio;
    final capped = math.min(math.max(minWidth, want.roundToDouble()), viewport * maxRatio);
    return math.min(available, capped);
  }
}

/// 右栏里的一个 tab。
class RightPanelTab {
  /// 它在 `sidebar.right.pane.tab` 里的序号（标题按同一序号取）。
  final int index;

  /// 正文子树（entry 自带的整棵 IR）。
  final IrNode body;

  /// 条上的文字。
  final String label;

  /// 标题子树里的图标（没有就是 null）。
  final IrNode? icon;

  const RightPanelTab({
    required this.index,
    required this.body,
    required this.label,
    this.icon,
  });

  @override
  String toString() => 'RightPanelTab($index, "$label")';
}

/// 从插槽包里取右栏 tab 列表。
class RightPanelTabs {
  const RightPanelTabs._();

  /// 正文座位：每条 entry 是一个 tab 的完整正文（见文件头部的结论）。
  static const String bodySlot = 'sidebar.right.pane.tab';

  /// 标题座位：与 [bodySlot] 同序，第 i 条是这个 tab 的图标 + 文字。
  static const String titleSlot = 'sidebar.right.pane.tab.title';

  /// 空态文案（宽屏没有右栏、窄屏按钮禁用时都说这一句）。
  static const String emptyHint = '当前没有可显示的面板';

  /// 取出可渲染的 tab（跳过没有正文的条目）。
  ///
  /// "没有正文" = `children` 为空、没有 `text`、也没有内嵌 `frame`。这个判据不看
  /// `cls`：导出里确实存在"有类名但一个子节点都没有"的条目（比如 `sidebar.chat`
  /// 那条 `olTFqa_root`，它要会话上下文才能长出内容，而导出那一刻没有）。点开
  /// 一个什么都不画的 tab 只会让人以为界面坏了，所以不占位。
  static List<RightPanelTab> of(SlotBundle? bundle) {
    if (bundle == null) return const [];
    final bodies = _entries(bundle[bodySlot]);
    if (bodies.isEmpty) return const [];
    final titles = _entries(bundle[titleSlot]);
    final out = <RightPanelTab>[];
    for (var i = 0; i < bodies.length; i++) {
      final body = bodies[i];
      if (_isEmptyShell(body)) continue;
      final title = i < titles.length ? titles[i] : null;
      out.add(RightPanelTab(
        index: i,
        body: body,
        label: _labelOf(title, body, i),
        icon: _iconOf(title),
      ));
    }
    return out;
  }

  /// 一个 slot 值的条目列表。
  ///
  /// `SlotBundle` 把同名 slot 的多条 entry 包成 `id: 'merged:<slot>'` 的 box
  /// （见 `slots.dart` 的 `_slotNode`），所以合并过的是 `children`；只有一条时
  /// 直接就是那个节点。
  static List<IrNode> _entries(IrNode? slot) {
    if (slot == null) return const [];
    if (slot.id.startsWith('merged:')) return slot.children;
    return [slot];
  }

  static bool _isEmptyShell(IrNode n) =>
      n.children.isEmpty && (n.text == null || n.text!.isEmpty) && n.frame.isEmpty;

  /// 条上的文字：标题座位的文字 → 正文的第一段文字 → 「面板 N」。
  ///
  /// 顺序的理由：上游 chip 的内容就是标题座位（`_tabTitle` 包着
  /// `renderSlot("sidebar.right.pane.tab.title")`），没有注册者时才退回
  /// 打开时记下的 `tab.title`。我们手上没有那份 `tab.title`，正文第一段文字
  /// 是次优的替代 —— 至少让人看得出这条 tab 里是什么。
  static String _labelOf(IrNode? title, IrNode body, int index) {
    final fromTitle = title == null ? null : _firstText(title);
    if (fromTitle != null) return fromTitle;
    final fromBody = _firstText(body);
    if (fromBody != null) return fromBody.length > 24 ? '${fromBody.substring(0, 24)}…' : fromBody;
    return '面板 ${index + 1}';
  }

  /// 深度优先找第一段非空文字（跳过 `display:none` 的子树）。
  static String? _firstText(IrNode n) {
    if (n.layout['display'] == 'none') return null;
    final t = n.text;
    if (t != null && t.trim().isNotEmpty) return t.trim();
    for (final c in n.children) {
      final hit = _firstText(c);
      if (hit != null) return hit;
    }
    for (final c in n.frame) {
      final hit = _firstText(c);
      if (hit != null) return hit;
    }
    return null;
  }

  /// 标题座位里的第一枚图标（有路径才算，空 `<svg>` 画不出东西）。
  static IrNode? _iconOf(IrNode? title) {
    if (title == null) return null;
    IrNode? walk(IrNode n) {
      if (n.type == 'icon' && n.paths.isNotEmpty) return n;
      for (final c in n.children) {
        final hit = walk(c);
        if (hit != null) return hit;
      }
      return null;
    }

    return walk(title);
  }
}

/// 右栏面板本体：tab 条 + 当前 tab 的正文。
///
/// 宽屏时它就是第三列的内容，窄屏时它是整页（[RightSidebarScreen]）的内容。
/// 选中态与"关掉了哪些 tab"都是本地状态：上游这两件事落在会话 store 里，
/// 我们这一版没有对应的会话存储，关掉/切换只影响本帧 —— 下一次全量导出会
/// 回到导出那一刻的样子（文件头部的"已知限制"见 docs/05-limits.md）。
class RightSidebarPanel extends StatefulWidget {
  /// 插件 UI 的那一份（`boot.slots` 或运行期导出）。
  final SlotBundle? bundle;

  /// 事件出口（与 `SlotHost` 同一条）：按钮 / 输入 / 网页视图导航都从这里回 Node。
  ///
  /// 只挂 payload 这一路：`IrRenderer._emit` 会同时通知两个回调，两路都挂等于
  /// 一次点击发两帧 `slots-event`（插件会把同一个动作执行两次）。
  final void Function(String eventId, Map<String, dynamic>? data)? onEventPayload;

  /// `t:'webview'` 的构造器（测试注入假实现；null = 真 PlatformView）。
  final WebviewViewBuilder? webviewBuilder;

  /// 允许创建 WebView 吗。null = 读全局闸门 [kWebviewEnabled] 的当前值。
  final bool? webviewAllowed;

  /// tab 条右侧留出的空白（窄屏整页时右侧没有"展开/收起"按钮，留白一样）。
  const RightSidebarPanel({
    super.key,
    required this.bundle,
    this.onEventPayload,
    this.webviewBuilder,
    this.webviewAllowed,
  });

  @override
  State<RightSidebarPanel> createState() => _RightSidebarPanelState();
}

class _RightSidebarPanelState extends State<RightSidebarPanel> {
  /// 被本地关掉的 tab（原始序号）。
  final Set<int> _closed = <int>{};

  /// 当前选中的 tab（原始序号）。null = 还没选过，用第一条。
  int? _selected;

  @override
  void didUpdateWidget(RightSidebarPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 新一份导出里可能没有这个 tab 了：清掉选择，让 build 落回第一条。
    if (!identical(oldWidget.bundle, widget.bundle)) {
      final alive = RightPanelTabs.of(widget.bundle).map((t) => t.index).toSet();
      if (_selected != null && !alive.contains(_selected)) _selected = null;
      _closed.retainWhere(alive.contains);
    }
  }

  /// 当前可见的 tab（去掉本地关掉的）。
  List<RightPanelTab> _visible() {
    final all = RightPanelTabs.of(widget.bundle);
    if (_closed.isEmpty) return all;
    return all.where((t) => !_closed.contains(t.index)).toList();
  }

  void _select(int index) => setState(() => _selected = index);

  /// 关掉一个 tab，并把选择落到邻居上（关掉的是最后一个就往左退一格）。
  void _close(int index, List<RightPanelTab> visible) {
    final at = visible.indexWhere((t) => t.index == index);
    setState(() {
      _closed.add(index);
      if (_selected == index) {
        if (visible.length <= 1) {
          _selected = null;
        } else {
          final next = at <= 0 ? visible[1] : visible[at - 1];
          _selected = next.index;
        }
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final theme = IrTheme(dark: Theme.of(context).brightness == Brightness.dark);
    final allowed = widget.webviewAllowed ?? kWebviewEnabled.value;
    final visible = _visible();
    if (visible.isEmpty) {
      return Center(
        child: Text(
          RightPanelTabs.emptyHint,
          key: const Key('right-panel-empty'),
          style: TextStyle(fontSize: DshTokens.fontSecondary, color: t.labelTertiary),
        ),
      );
    }
    final selected = visible.firstWhere(
      (tab) => tab.index == _selected,
      orElse: () => visible.first,
    );
    return Column(
      key: const Key('right-panel'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _strip(t, theme, visible, selected),
        Expanded(
          child: IrRenderer(
            theme: theme,
            onEventPayload: widget.onEventPayload,
            webviewBuilder: widget.webviewBuilder,
            webviewAllowed: allowed,
          ).build(selected.body),
        ),
      ],
    );
  }

  /// tab 条：`._tabStrip_3oazc_239` 的 flex + gap 4 + height 28 + padding(10,6,0,10)。
  ///
  /// 横向可滚动（上游 `._stripTabs` 是 `overflow-x:auto`）：手机上一条 170 宽的
  /// tab 三四个就满屏，不能挤成每条 20 宽。
  Widget _strip(DshTokens t, IrTheme theme, List<RightPanelTab> visible, RightPanelTab selected) {
    final chips = <Widget>[];
    for (var i = 0; i < visible.length; i++) {
      if (i > 0) chips.add(const SizedBox(width: RightbarMetrics.tabGap));
      final tab = visible[i];
      chips.add(_TabChip(
        key: Key('right-tab-${tab.index}'),
        tab: tab,
        selected: identical(tab, selected),
        theme: theme,
        onTap: () => _select(tab.index),
        onClose: () => _close(tab.index, visible),
      ));
    }
    return Container(
      key: const Key('right-panel-strip'),
      height: RightbarMetrics.stripHeight,
      padding: RightbarMetrics.stripPadding,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(mainAxisSize: MainAxisSize.min, children: chips),
      ),
    );
  }
}

/// 条上的一个 tab。
class _TabChip extends StatefulWidget {
  final RightPanelTab tab;
  final bool selected;
  final IrTheme theme;
  final VoidCallback onTap;
  final VoidCallback onClose;

  const _TabChip({
    super.key,
    required this.tab,
    required this.selected,
    required this.theme,
    required this.onTap,
    required this.onClose,
  });

  @override
  State<_TabChip> createState() => _TabChipState();
}

class _TabChipState extends State<_TabChip> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    // `._tab_3oazc_136`：最小 80 / 最大 170 / 高 28 / 左右内边距 10 / 圆角 8。
    // `._tabActive`：文字色 label-primary + 底色 markdown-tag。
    final fg = widget.selected ? t.labelPrimary : t.labelSecondary;
    final bg = widget.selected ? t.markdownTag : Colors.transparent;
    final showClose = widget.selected || _hover;
    final hasIcon = widget.tab.icon != null;
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: SizedBox(
        height: RightbarMetrics.tabHeight,
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minWidth: RightbarMetrics.tabMinWidth,
            maxWidth: RightbarMetrics.tabMaxWidth,
          ),
          child: Material(
            color: bg,
            borderRadius: BorderRadius.circular(RightbarMetrics.tabRadius),
            child: InkWell(
              onTap: widget.onTap,
              borderRadius: BorderRadius.circular(RightbarMetrics.tabRadius),
              hoverColor: t.interactiveHover,
              child: Padding(
                padding: const EdgeInsets.only(
                  left: RightbarMetrics.tabPadding,
                  right: RightbarMetrics.closeInset,
                  top: 0,
                  bottom: 0,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    if (hasIcon) ...[
                      SizedBox(
                        width: RightbarMetrics.titleIconSize,
                        height: RightbarMetrics.titleIconSize,
                        child: ClipRect(
                          child: FittedBox(
                            fit: BoxFit.contain,
                            child: SizedBox(
                              width: RightbarMetrics.titleIconSize,
                              height: RightbarMetrics.titleIconSize,
                              child: IrRenderer(theme: widget.theme).build(widget.tab.icon!),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: RightbarMetrics.titleGap),
                    ],
                    // 文字用 Flexible 而不是固定 maxWidth：外层 ConstrainedBox 已经
                    // 把 170 封顶，Flexible 拿到的是"剩余宽度"，长度不同的 tab 才能
                    // 各按内容宽（上游 `width:auto` + `max-width:170` 的同一个效果），
                    // 太长的才 ellipsis。
                    Flexible(
                      child: Text(
                        widget.tab.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        softWrap: false,
                        style: TextStyle(
                          fontSize: RightbarMetrics.tabFontSize,
                          color: fg,
                          height: 1,
                        ),
                      ),
                    ),
                    // 关闭键的位置与显隐照 `._tabClose_3oazc_425`：右上角 20×20，
                    // 非选中且没 hover 时不显示。**位置常驻**（Opacity 而不是条件
                    // 插入），否则 hover 时整条 tab 会横向抖一下。
                    Opacity(
                      opacity: showClose ? 1 : 0,
                      child: IgnorePointer(
                        ignoring: !showClose,
                        child: SizedBox(
                          width: RightbarMetrics.closeSize,
                          height: RightbarMetrics.closeSize,
                          child: InkWell(
                            key: Key('right-tab-close-${widget.tab.index}'),
                            onTap: widget.onClose,
                            borderRadius: BorderRadius.circular(RightbarMetrics.tabRadius),
                            child: Icon(Icons.close, size: 13, color: t.labelTertiary),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 窄屏（< 900）的右栏：整页展示，返回键退出。
///
/// 上游没有这个形态（桌面布局放不下就整列消失），所以交互由本项目定：
/// 从聊天页顶部按钮压栈进入，返回键退出；进入时整页覆盖，输入框自然不可见。
class RightSidebarScreen extends StatelessWidget {
  final SlotBundle? bundle;
  final void Function(String eventId, Map<String, dynamic>? data)? onEventPayload;
  final WebviewViewBuilder? webviewBuilder;
  final bool? webviewAllowed;

  const RightSidebarScreen({
    super.key,
    required this.bundle,
    this.onEventPayload,
    this.webviewBuilder,
    this.webviewAllowed,
  });

  @override
  Widget build(BuildContext context) {
    final tabs = RightPanelTabs.of(bundle);
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          key: const Key('right-panel-back'),
          icon: const Icon(Icons.arrow_back, size: 20),
          tooltip: '返回',
          onPressed: () => Navigator.of(context).maybePop(),
        ),
        title: Text(
          tabs.length <= 1 ? (tabs.isEmpty ? '面板' : tabs.first.label) : '面板',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w500, letterSpacing: 0),
        ),
      ),
      body: SafeArea(
        child: RightSidebarPanel(
          key: const Key('right-panel-screen'),
          bundle: bundle,
          onEventPayload: onEventPayload,
          webviewBuilder: webviewBuilder,
          webviewAllowed: webviewAllowed,
        ),
      ),
    );
  }
}
