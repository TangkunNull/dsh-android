/// IR -> Flutter widgets. This is the whole native rendering layer: no HTML,
/// no WebView, no layout engine beyond Flutter's own Flex.
///
/// ── 「无 WebView」的确切含义 ────────────────────────────────────────────────
/// 核心界面（会话、设置、插件页、聊天正文）全部由这里的 Flutter widget 画出来，
/// 一条 WebView 都不参与。唯一的例外是 `t:'webview'` 节点 —— 它只在内置插件
/// `@dsh-android/webview` 打开、并且某个插件真的嵌了 http(s) 网页时出现，
/// 由 [webviewBuilder] 交给原生 PlatformView（系统 WebView）。
///
/// 所以「关掉插件就不创建 WebView」在这层的证据很直接：**没有 `t:'webview'`
/// 节点 = 没有 AndroidView = 没有 WebView 实例**（不是创建之后隐藏）。
library renderer;

import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'canvas_painter.dart';
import 'ir.dart';
import 'theme.dart';
import 'webview_back.dart';

/// 网页视图报上来的一次导航观察（原生 `WebViewClient` 的三条回调）。
///
/// 载荷字段与 JS 侧 `syntheticEvent` 对齐（`src/export-slots.mjs`）：
/// `{url, canGoBack, canGoForward, title, phase}`。`phase` 是原生侧的事实
/// （`started` / `finished` / `history`），插件侧不读它，只用来路由到
/// `on.load`（finished）还是 `on.navigate`（其余）。
@immutable
class WebviewNav {
  /// 当前地址（原生 WebView 的 `url`，不是插件请求的那个 —— 页内点链接之后
  /// 两者不同，这正是要回传的原因）。
  final String url;

  /// 原生 WebView 自己的历史能不能后退。**插件不读这个值**（它读自己的
  /// `BrowserNavigation`），宿主把它放进来是为了诊断与将来对齐。
  final bool canGoBack;

  /// 同上，前进。
  final bool canGoForward;

  /// 页面标题（原生 WebView 的 `title`）。
  final String? title;

  /// `started` / `finished` / `history`。
  final String phase;

  const WebviewNav({
    required this.url,
    this.canGoBack = false,
    this.canGoForward = false,
    this.title,
    this.phase = 'finished',
  });

  Map<String, dynamic> toPayload() => <String, dynamic>{
        'url': url,
        'canGoBack': canGoBack,
        'canGoForward': canGoForward,
        if (title != null) 'title': title,
        'phase': phase,
      };

  @override
  String toString() => 'WebviewNav($phase, $url, back=$canGoBack, fwd=$canGoForward)';
}

/// `t:'webview'` 节点要交给原生侧的参数。
///
/// 单独一个值对象（而不是直接传 [IrNode]）是刻意的：测试要断言的是**真正送进
/// PlatformView 的那几个值**，而不是 IR 里碰巧还有什么。`url` 已经过 scheme
/// 校验；`title` 只是占位描述，不影响加载。
@immutable
class WebviewRequest {
  /// 绝对地址，只可能是 http/https（渲染器与原生侧各校验一次）。
  final String url;

  /// 网页标题（插件的 `title`）。null = 没有。
  final String? title;

  /// scheme 白名单。空 = 上游没给，按 IR 契约的默认值处理。
  final List<String> allows;

  /// 稳定的视图 id（IR 的 `viewId`）。null 时退回节点 id。
  final String? viewId;

  /// 导航代数（IR 的 `navGen`）：这个 tab 发起过几次显式加载请求。
  ///
  /// 刷新时 `url` 不变而代数 +1，原生侧据此再加载一次；导航回传两者都不变，
  /// 据此忽略。缺省的 0 与 IR 契约一致（老 IR 没有这个字段）。
  final int navGen;

  /// 原生侧导航观察的回传口。
  ///
  /// 放进 request 而不是换掉 [WebviewViewBuilder] 的签名：那个 typedef 在测试
  /// 与调用点里已经固定成 `(request) => Widget`，改签名等于把所有调用点改一遍；
  /// 而假构造器（测试注入的那个）只要能拿到这个口，就能模拟"WebView 报了导航"。
  /// 它不参与相等性判断 —— 那是**通道**，不是数据。
  final void Function(WebviewNav nav)? onNav;

  const WebviewRequest({
    required this.url,
    this.title,
    this.allows = const ['http', 'https'],
    this.viewId,
    this.navGen = 0,
    this.onNav,
  });

  @override
  bool operator ==(Object other) =>
      other is WebviewRequest &&
      other.url == url &&
      other.title == title &&
      other.viewId == viewId &&
      other.navGen == navGen &&
      listEquals(other.allows, allows);

  @override
  int get hashCode => Object.hash(url, title, viewId, navGen, Object.hashAll(allows));

  @override
  String toString() =>
      'WebviewRequest($url, viewId: $viewId, navGen: $navGen, title: $title, allows: $allows)';
}

/// 构造 `t:'webview'` 的 widget。默认实现是真 PlatformView（[AndroidView]）；
/// 测试注入一个假 widget 就能断言传下去的 [WebviewRequest]，不必把引擎拉起来。
typedef WebviewViewBuilder = Widget Function(WebviewRequest request);

/// 默认实现：`AndroidView` + `ai.dsh/webview`（见 MainActivity 的工厂注册）。
///
/// `creationParams` 就是 [WebviewRequest] 的字段（Kotlin 侧按同名 key 读）。用
/// `StandardMessageCodec` 而不是自定义 codec：参数是纯 map，工厂注册时用的也是它。
///
/// 公开而不是私有：测试要断言 `viewType` 与 `creationParams` —— 写错一个字符的
/// 表现是"网页永远空白"，而那种问题在真机上极难定位，必须在单测里钉住。
///
/// ## 为什么是一个 StatefulWidget 而不是直接返回 AndroidView
///
/// `creationParams` **只在创建时**读一次。页内点链接之后地址变了、用户按后退之后
/// 又要回到上一页 —— 这些都不能靠重建 PlatformView 实现（重建 = 新 WebView =
/// 页面重载 + 登录态丢失）。所以这里拿住 platform view id、开一条专属
/// [MethodChannel]（`ai.dsh/webview/<id>`），把"换地址"变成一次 `navigate` 调用，
/// 同时把原生侧的导航观察原样转给 [WebviewRequest.onNav]。
Widget defaultWebviewView(WebviewRequest request) => WebviewPlatformView(request: request);

/// 一个平台 WebView 的 Flutter 半边：通道、地址推进、导航回传。
///
/// 通道名与 Kotlin 侧 `DshWebViewPlatformView.channelFor(viewId)` 逐字一致。
class WebviewPlatformView extends StatefulWidget {
  /// 交给原生侧的参数（第一次创建时用 `creationParams`，之后用 `navigate`）。
  final WebviewRequest request;

  /// 覆盖默认的 PlatformView 类型（测试用；生产恒为 `ai.dsh/webview`）。
  final String viewType;

  /// 测试注入：把"下发一次加载"换成这个回调，就能断言"下发了几次、地址是什么"。
  ///
  /// 为什么需要它：`navGen` 的全部意义就是**同一地址也要再下发一次**，而这条
  /// 路径只有真 PlatformView（先 create 才有通道）才走得通。不注入的话它只能
  /// 靠真机验证，而真机验证看不出"少下发一次"（页面就是没刷新，没有任何日志）。
  /// 生产恒为 null。
  final void Function(String url)? navigateOverride;

  const WebviewPlatformView({
    super.key,
    required this.request,
    this.viewType = 'ai.dsh/webview',
    this.navigateOverride,
  });

  /// 通道名前缀。Kotlin 侧 `DshWebViewPlatformView.CHANNEL_PREFIX` 必须一致。
  static const String channelPrefix = 'ai.dsh/webview/';

  @override
  State<WebviewPlatformView> createState() => _WebviewPlatformViewState();
}

class _WebviewPlatformViewState extends State<WebviewPlatformView> {
  MethodChannel? _channel;

  /// 原生 WebView **当前**所在的地址。
  ///
  /// 与 `widget.request.url` 的区别就是"谁先动"：页内导航时 WebView 先动，
  /// 我们把观察到的地址记在这里；插件改地址（手输 / 后退）时 IR 先动，这里负责
  /// 把它推下去。靠它避免"回传 → 插件重建 iframe → IR 地址变了 → 我们再让
  /// WebView 加载一次"的循环（那会把每次导航变成两次加载）。
  String? _current;

  /// 已经下发过的导航代数（IR 的 `navGen`）。
  ///
  /// 与 [_current] 一起构成判据：**地址或代数任一变化**才下发 `navigate`。
  ///   * 插件换地址 / 前进后退 → 地址变 → 下发；
  ///   * 插件点刷新 → 地址不变、代数 +1 → 也下发（旧逻辑在这里什么都不做，
  ///     于是"点刷新没反应"）；
  ///   * 原生 WebView 的导航回传 → 地址已被 [_current] 记下、代数不变 → 不下发
  ///     （否则回传会再触发一次加载，插件状态机被自己打成 unknown）。
  int _currentGen = 0;

  @override
  void initState() {
    super.initState();
    _current = widget.request.url;
    _currentGen = widget.request.navGen;
  }

  @override
  void didUpdateWidget(WebviewPlatformView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = widget.request.url;
    final nextGen = widget.request.navGen;
    if (next == _current && nextGen == _currentGen) return;
    _current = next;
    _currentGen = nextGen;
    final override = widget.navigateOverride;
    if (override != null) {
      override(next);
      return;
    }
    final channel = _channel;
    if (channel == null) return; // 还没创建：creationParams 会带上新地址
    // 一次导航失败不该打断界面：原生侧会把失败原因画在自己的错误页上。
    unawaited(channel.invokeMethod<void>('navigate', <String, dynamic>{'url': next}).catchError((Object e) {
      debugPrint('[webview] navigate failed: $e');
    }));
  }

  void _onPlatformViewCreated(int id) {
    final channel = MethodChannel('${WebviewPlatformView.channelPrefix}$id');
    channel.setMethodCallHandler((call) async {
      // 返回键：原生先问这一块视图"能不能自己退"。答案不是布尔而是**分派**
      // （`fallback: native | flutter`），因为"没有插件控制器"与"插件说在第一页"
      // 是两种完全不同的下一步（见 webview_back.dart 的词表）。
      //
      // 走这条路而不是让原生直接 `webView.goBack()`：历史只有插件那一份是对的，
      // 原生替它退一步会让插件把回退记成一次新导航，entries 越长越歪。
      if (call.method == 'back') {
        return handleWebviewBackRequest(widget.request.viewId);
      }
      if (call.method != 'nav') return null;
      final args = call.arguments is Map ? Map<String, dynamic>.from(call.arguments as Map) : <String, dynamic>{};
      final nav = WebviewNav(
        url: (args['url'] ?? '').toString(),
        canGoBack: args['canGoBack'] == true,
        canGoForward: args['canGoForward'] == true,
        title: args['title']?.toString(),
        phase: (args['phase'] ?? 'finished').toString(),
      );
      // 原生侧先动：把它记成"当前地址"，这样随后 IR 带着同一个地址回来时
      // `didUpdateWidget` 不会再多推一次加载。
      _current = nav.url;
      widget.request.onNav?.call(nav);
      return null;
    });
    _channel = channel;
  }

  @override
  void dispose() {
    // 只摘处理器，不 dispose 通道：通道是引擎级的，随 PlatformView 一起回收。
    _channel?.setMethodCallHandler(null);
    _channel = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AndroidView(
      viewType: widget.viewType,
      creationParams: <String, dynamic>{
        'url': widget.request.url,
        if (widget.request.title != null) 'title': widget.request.title,
        'allows': widget.request.allows,
        if (widget.request.viewId != null) 'viewId': widget.request.viewId,
      },
      creationParamsCodec: const StandardMessageCodec(),
      onPlatformViewCreated: _onPlatformViewCreated,
    );
  }
}

class IrRenderer {
  final IrTheme theme;

  /// 无载荷事件（`press` / `doublePress` …）。
  ///
  /// 保留这个回调的原始签名：`onEvent: (id) => ...` 在 main.dart、
  /// slots.dart、以及 30 多个测试里都是这一个形状，改签名等于把所有调用点
  /// 一起改一遍，而它们根本不关心载荷。
  final void Function(String eventId)? onEvent;

  /// 带载荷的事件（`input` 的 `{value}`、`drop` 的 `{fromIndex,toIndex}`）。
  ///
  /// 与 [onEvent] 分开而不是合并成一个可空参数的回调：`void Function(String)`
  /// 不是 `void Function(String, [Map])` 的子类型，合并会让所有既有调用点
  /// 编译失败。两个回调用同一个 `_emit()` 出口，行为一致。
  final void Function(String eventId, Map<String, dynamic>? data)? onEventPayload;

  /// `t:'webview'` 的构造器。null = 用默认的 PlatformView。
  final WebviewViewBuilder? webviewBuilder;

  /// 允许创建 WebView 吗。**默认 true**，因为 IR 里出现 `t:'webview'` 本身
  /// 就已经代表"插件开着"（关闭时序列化根本不产出这种节点）。
  ///
  /// 这一层开关是第二道闸：宿主（`main.dart`）把设置里的当前值传下来，用户在
  /// 设置页关掉插件之后，即使手上还拿着一张旧的插槽 IR 快照（导出发生在关闭
  /// 之前），也不会因此凭空造出一个 WebView。false → 画一句"已关闭"，不建实例。
  final bool webviewAllowed;

  const IrRenderer({
    this.theme = IrTheme.light,
    this.onEvent,
    this.onEventPayload,
    this.webviewBuilder,
    this.webviewAllowed = true,
  });

  /// 统一的事件出口：两个回调都通知，谁在听谁处理。
  void _emit(String eventId, [Map<String, dynamic>? data]) {
    onEvent?.call(eventId);
    onEventPayload?.call(eventId, data);
  }

  /// `index` 是「这个节点在父级里的序号」，只有拖拽需要它：
  /// IR 的 `on.drop` 只带一个 eventId，`fromIndex/toIndex` 由这里补。
  Widget build(IrNode node, {int index = 0}) {
    Widget w;
    switch (node.type) {
      case 'text':
        w = _text(node);
        break;
      case 'icon':
        w = _icon(node);
        break;
      case 'image':
        w = _image(node);
        break;
      case 'input':
        w = _input(node);
        break;
      case 'canvas':
        w = _canvas(node);
        break;
      case 'iframe':
        w = _frame(node);
        break;
      case 'webview':
        w = _webview(node);
        break;
      case 'video':
      case 'audio':
        w = _unsupported(node);
        break;
      default:
        w = _box(node);
    }
    w = _decorate(node, w);
    return _interactive(node, w, index);
  }

  // --- containers ---------------------------------------------------------

  /// display:contents produces no box: children join the parent's flex flow.
  List<Widget> _children(List<IrNode> nodes, {bool withFlex = true}) {
    final out = <Widget>[];
    for (var i = 0; i < nodes.length; i++) {
      final n = nodes[i];
      if (n.layout['display'] == 'contents') {
        out.addAll(_children(n.children, withFlex: withFlex));
      } else if (n.layout['display'] == 'none') {
        continue;
      } else if (withFlex) {
        out.add(_flex(n, _sized(n, build(n, index: i))));
      } else {
        out.add(_sized(n, build(n, index: i)));
      }
    }
    return out;
  }

  Widget _box(IrNode n) {
    final l = n.layout;
    if (l['display'] == 'none') return const SizedBox.shrink();
    if (l['display'] == 'contents') return _boxless(n);

    final kids = _children(n.children);
    if (kids.isEmpty) {
      // serialize() collapses a single text child into the parent node, so a
      // <button>label</button> arrives as a box with `text` and no children.
      final label = n.text;
      if (label != null && label.isNotEmpty) {
        return _sized(n, Text(label, style: _textStyle(n), maxLines: n.textStyle['whiteSpace'] == 'nowrap' ? 1 : null));
      }
      return _sized(n, const SizedBox.shrink());
    }

    // CSS: `display:flex` defaults to row; block boxes stack vertically.
    final isFlex = l['display'] == 'flex';
    final dir = (l['flexDirection'] ?? (isFlex ? 'row' : 'column')).toString();
    final isRow = dir.startsWith('row');
    final gap = _num(l['gap']) ?? 0;
    final cross = _cross(l['alignItems']);
    final main = _main(l['justifyContent']);
    final spaced = _withGap(kids, gap, isRow);

    // flex-wrap / display:grid: CSS wraps, Flutter needs Wrap. Without this a
    // tag list or a card grid becomes one very long row.
    if (l['flexWrap'] == 'wrap' || l['display'] == 'grid') {
      // Wrap installs WrapParentData, so Flexible/Expanded children would throw
      // "Incorrect use of ParentDataWidget". In CSS a wrapped item simply keeps
      // its intrinsic size, which is exactly what skipping _flex gives us.
      return _sized(n, Wrap(
        spacing: gap,
        runSpacing: gap,
        alignment: _wrapAlign(l['justifyContent']),
        crossAxisAlignment: _wrapCross(l['alignItems']),
        children: _children(n.children, withFlex: false),
      ));
    }

    final flex = isRow
        ? Row(
            mainAxisAlignment: main,
            crossAxisAlignment: cross,
            textBaseline: cross == CrossAxisAlignment.baseline ? TextBaseline.alphabetic : null,
            children: spaced,
          )
        : Column(
            mainAxisAlignment: main,
            crossAxisAlignment: cross,
            textBaseline: cross == CrossAxisAlignment.baseline ? TextBaseline.alphabetic : null,
            mainAxisSize: MainAxisSize.min,
            children: spaced,
          );
    return _sized(n, flex);
  }

  /// A contents node in a position where a single widget is still required
  /// (e.g. it is the slot root itself).
  Widget _boxless(IrNode n) {
    // No Flex ancestor here, so wrapping in Flexible/Expanded would throw.
    final kids = _children(n.children, withFlex: false);
    if (kids.length == 1) return kids.first;
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: kids);
  }

  List<Widget> _withGap(List<Widget> kids, double gap, bool isRow) {
    if (gap <= 0 || kids.length < 2) return kids;
    final out = <Widget>[];
    for (var i = 0; i < kids.length; i++) {
      if (i > 0) out.add(SizedBox(width: isRow ? gap : 0, height: isRow ? 0 : gap));
      out.add(kids[i]);
    }
    return out;
  }

  Widget _flex(IrNode n, Widget child) {
    final grow = _num(n.layout['flexGrow']) ?? 0;
    final shrink = _num(n.layout['flexShrink']);
    if (grow > 0) return Expanded(flex: math.max(1, grow.round()), child: child);
    // flexShrink:0 with an explicit size = rigid item; leave it alone.
    if (shrink != null && shrink == 0) return child;
    return Flexible(child: child);
  }

  // --- leaves -------------------------------------------------------------

  TextStyle _textStyle(IrNode n) {
    final t = n.textStyle;
    final size = _num(t['size']) ?? 14;
    return TextStyle(
      fontSize: size,
      fontWeight: _weight(t['weight']),
      height: _lineHeight(size, t['lineHeight']),
      letterSpacing: _num(t['letterSpacing']),
      color: theme.resolveColorValue(n.paint['fg']),
      fontStyle: t['italic'] == true ? FontStyle.italic : FontStyle.normal,
      decoration: _decoration(t['decoration']),
      decorationColor: theme.resolveColorValue(n.paint['fg']),
      fontFamily: _family(t['family']),
    );
  }

  Widget _text(IrNode n) {
    final t = n.textStyle;
    final content = n.text ?? '';
    final style = _textStyle(n);
    if (content.isEmpty) {
      // A styled empty span is a shape (status dot), not text.
      return _sized(n, const SizedBox.shrink());
    }
    final nowrap = t['whiteSpace'] == 'nowrap';
    final maxLines = nowrap ? 1 : null;
    final w = Text(
      content,
      style: style,
      maxLines: maxLines,
      softWrap: maxLines == null,
      textAlign: _textAlign(t['align']),
      overflow: maxLines == 1 ? TextOverflow.ellipsis : TextOverflow.clip,
    );
    return _sized(n, w);
  }

  Widget _icon(IrNode n) {
    final w = _num(n.layout['width']) ?? 16;
    final h = _num(n.layout['height']) ?? 16;
    final color = theme.resolveColorValue(n.paint['fg']) ?? const Color(0xFF111827);
    return SizedBox(
      width: w,
      height: h,
      child: CustomPaint(painter: _PathPainter(n.paths, n.viewBox, color)),
    );
  }

  Widget _image(IrNode n) {
    final w = _num(n.layout['width']);
    final h = _num(n.layout['height']);
    if (n.src == null) return SizedBox(width: w, height: h);
    return Image.network(n.src!, width: w, height: h, fit: BoxFit.contain, errorBuilder: (_, __, ___) => SizedBox(width: w, height: h));
  }

  /// 输入框：可编辑、支持多行、变更按 eventId 回传（150ms 防抖）。
  ///
  /// 没有 `on.input` / `on.change` 的输入框仍然渲染，但**不可编辑**：
  /// 让用户在一块打字却什么都不发生的区域里输入，比只读更糟。插件真想要
  /// 输入就必须给 onInput——那也正是把字符送到它手里的唯一通路。
  Widget _input(IrNode n) {
    final on = n.on;
    final inputId = on == null ? null : on['input']?.toString();
    final changeId = on == null ? null : on['change']?.toString();
    final eventId = inputId ?? changeId;
    return _EditableField(
      key: ValueKey('ir-input-${n.id}'),
      node: n,
      editable: eventId != null,
      style: TextStyle(fontSize: _num(n.textStyle['size']) ?? 14),
      onCommit: eventId == null ? null : (text) => _emit(eventId, {'value': text}),
    );
  }

  /// Canvas/video/iframe need the P3.5 bridge; until then a labelled placeholder
  /// beats a blank rectangle (G3.5 兜底).
  /// `<canvas>`：把绘制指令重放到一块 `CustomPaint` 上。
  ///
  /// 没有指令块（插件从来没调 `getContext('2d')`，或者调的是 webgl）时给一条
  /// 说明而不是黑框：黑框看起来像「画了但是黑的」，说明才指向真正的原因。
  Widget _canvas(IrNode n) {
    final block = n.canvas;
    final ops = block == null ? const [] : (block['ops'] as List? ?? const []);
    if (ops.isEmpty) {
      return _notice(
        Icon(Icons.brush_outlined, size: 14, color: theme.color('--dsw-alias-label-tertiary')),
        'canvas 没有绘制内容',
        '插件可能用的是 WebGL，或者还没开始画',
      );
    }
    final w = (block!['w'] as num?)?.toDouble() ?? 300;
    final h = (block['h'] as num?)?.toDouble() ?? 150;
    return _CanvasView(
      // key 挂在里面的 CustomPaint 上：测试（和真机的 debug 工具）靠它找
      // 「那个 canvas」，挂在外面这层 StatefulWidget 上就找不到了。
      canvasKey: Key('ir-canvas-${n.id}'),
      block: block,
      size: Size(w <= 0 ? 300 : w, h <= 0 ? 150 : h),
      clearColor: theme.color('--dsw-alias-surface-1'),
    );
  }

  Widget _notice(Widget icon, String title, String detail) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: theme.color('--dsw-alias-surface-3'),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          icon,
          const SizedBox(width: 6),
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: TextStyle(fontSize: 12, color: theme.color('--dsw-alias-label-secondary'))),
                Text(detail, style: TextStyle(fontSize: 10.5, color: theme.color('--dsw-alias-label-tertiary'))),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// `<iframe>`：`srcDoc` 的内容已在 JS 侧解析成普通 IR 节点，这里只是把它
  /// 装进一个裁剪 + 可滚动的框里，尺寸由外层 CSS 决定。
  ///
  /// 没有内容时**不再是通用的「iframe 不可用」**：只有 `src` 的 iframe 是
  /// 产品策略（零 WebView）决定不支持的，占位块要把这句话、来源域名和
  /// 原因都说出来 —— 一块空白会让人以为在加载。
  Widget _frame(IrNode n) {
    if (n.frame.isEmpty) return _iframePlaceholder(n);
    final bg = theme.resolveColorValue(n.frameBg) ?? Colors.transparent;
    final w = _num(n.layout['width']);
    final h = _num(n.layout['height']);
    return Container(
      width: w,
      height: h,
      // 浏览器 iframe 默认 300×150；这里不复刻默认值（插件通常给了尺寸），
      // 但给一个最小高度，避免内容挤成一条线。
      constraints: BoxConstraints(minHeight: h ?? 48),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(4),
      ),
      clipBehavior: Clip.antiAlias,
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: _children(n.frame),
        ),
      ),
    );
  }

  /// 「零 WebView」占位块。
  ///
  /// 文案分两层：第一行是结论（这个插件要什么、为什么没有），第二行是
  /// 来源域名与原因。测试按第一行断言，所以它必须是常量字符串。
  Widget _iframePlaceholder(IrNode n) {
    final host = n.frameHost;
    final note = n.frameNote ??
        (n.frameMode == 'src' ? '零 WebView 策略：本版本不支持内嵌网页' : '内嵌内容为空');
    final detail = host == null ? note : '$note · 来源：$host';
    return Container(
      key: Key('ir-iframe-placeholder-${n.id}'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: theme.color('--dsw-alias-surface-3'),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: theme.color('--dsw-alias-border-l1') ?? const Color(0x1A000000)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.public_off, size: 14, color: theme.color('--dsw-alias-label-tertiary')),
          const SizedBox(width: 6),
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '此插件需要内嵌网页（iframe），当前版本不支持',
                  style: TextStyle(fontSize: 12, color: theme.color('--dsw-alias-label-secondary')),
                ),
                Text(detail, style: TextStyle(fontSize: 10.5, color: theme.color('--dsw-alias-label-tertiary'))),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _unsupported(IrNode n) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: theme.color('--dsw-alias-surface-3'),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        '${n.type} 区域在移动端不可用',
        style: TextStyle(fontSize: 12, color: theme.color('--dsw-alias-label-tertiary')),
      ),
    );
  }

  /// `t:'webview'`：一块系统 WebView（`ai.dsh/webview` PlatformView）。
  ///
  /// 三条边界，按顺序判：
  ///
  ///   1. `webviewAllowed == false` —— 设置里刚关掉插件，而手上这张 IR 是关闭
  ///      之前导出的。**不创建**实例（隐藏一个真 WebView 是另一种说法：它还在
  ///      跑 JS、还占着渲染进程），画一句"已关闭"。
  ///   2. `url` 不是 http/https —— 直接错误页。序列化与原生侧都挡过，这里是第三
  ///      道（IR 可能来自构建期快照或插件自己的产物）。`file://` 能读应用私有
  ///      目录（含凭据）、`content://` 能借 provider 读别人的数据、`javascript:`
  ///      直接执行脚本，都不许进 WebView。
  ///   3. 不是 Android —— 桌面/测试环境没有这个 PlatformView，给一句可读说明，
  ///      而不是让 Flutter 抛一个红屏。
  ///
  /// 尺寸不在这里设：父级的 `_sized` / `_flex` 已经按外层 CSS 布局给了约束，
  /// 这里再包一层 SizedBox 会和外层打架（表现为"网页只有 300×150"）。
  Widget _webview(IrNode n) {
    final url = n.url ?? '';
    if (!webviewAllowed) {
      return _webviewNotice(
        n,
        Icons.public_off,
        '网页视图已关闭',
        '在「设置 → 插件 → 内置插件配置 → 网页视图」里打开后，这里会显示网页。',
      );
    }
    final scheme = _schemeOf(url);
    final allowed = n.allows.isEmpty ? const ['http', 'https'] : n.allows;
    if (url.isEmpty || scheme == null || !allowed.contains(scheme)) {
      return _webviewNotice(
        n,
        Icons.link_off,
        '这个网页地址不能加载',
        url.isEmpty
            ? '节点里没有 url'
            : '只允许 ${allowed.join(' / ')}，这个地址是 ${scheme ?? '（无法解析）'}://',
      );
    }
    if (!_webviewPlatformSupported) {
      return _webviewNotice(
        n,
        Icons.devices_other,
        '这台设备没有可用的网页视图',
        '网页视图只在 Android 上可用（当前平台没有注册 ai.dsh/webview）。',
      );
    }
    final request = WebviewRequest(
      url: url,
      title: n.frameTitle,
      allows: allowed,
      viewId: n.viewId ?? n.id,
      // 代数一路带下去：它是"同一地址要不要重载"的唯一判据（见
      // `_WebviewPlatformViewState.didUpdateWidget`）。
      navGen: n.navGen,
      onNav: (nav) => _webviewNav(n, nav),
    );
    final built = webviewBuilder ?? defaultWebviewView;
    // key 让同一个节点在重建时复用同一个 PlatformView（否则每次 setState 都会
    // 新建一个 WebView，页面里的滚动位置和登录态全部丢）。
    //
    // 用的是 `viewId` 而不是节点 id：插件每次导航都重建 iframe 元素，节点 id
    // 每次都变 —— 用节点 id 当 key 就等于"每导航一次换一块 WebView"。
    return KeyedSubtree(
      key: Key('ir-webview-${n.viewId ?? n.id}'),
      // 尺寸取外层布局（IR 的 width/height 由 CSS 解析，父级 `_sized` 已经应用）。
      // 但一个 PlatformView **不能**在无界约束下布局（`RenderAndroidView` 会断言
      // "given an infinite size"），而父级是 Row / 未设宽度的 flex 时约束就是无界
      // 的。所以外层没给宽度时退回浏览器 iframe 的默认尺寸（300×150），而不是
      // 让整棵树在 debug 下直接报错、release 下画成 0 宽。
      child: LayoutBuilder(builder: (context, constraints) {
        final w = constraints.hasBoundedWidth ? null : _webviewFallbackWidth;
        final h = constraints.hasBoundedHeight ? null : _webviewFallbackHeight;
        if (w == null && h == null) return built(request);
        return SizedBox(width: w, height: h, child: built(request));
      }),
    );
  }

  /// 网页视图在**无界**约束下的兜底尺寸（与浏览器 iframe 的默认 300×150 同值）。
  static const double _webviewFallbackWidth = 300;
  static const double _webviewFallbackHeight = 150;

  /// 原生 WebView 报上来的一次导航 → 回传给插件的那条事件。
  ///
  /// 路由规则照 IR 的两个事件位：`finished` 走 `on.load`（"页面就位"），其余
  /// （`started` / `history`）走 `on.navigate`（"地址变了"）。两个事件在宿主
  /// 侧是同一个处理器（见 `src/dom-bridge.mjs` 的 `bindView`），分成两个位只是
  /// 为了让 IR 的语义与 DOM 的 `load` 对齐。
  ///
  /// 没有事件位（构建期快照 / 非插槽来源的 IR）时**什么都不发** —— 发一条没有
  /// 处理器的 eventId 只会让桥回一个 `E_NO_HANDLER`，在日志里制造噪声。
  void _webviewNav(IrNode n, WebviewNav nav) {
    final on = n.on;
    if (on == null) return;
    final load = on['load']?.toString();
    final navigate = on['navigate']?.toString();
    final eventId = nav.phase == 'finished' ? (load ?? navigate) : (navigate ?? load);
    if (eventId == null || eventId.isEmpty) return;
    _emit(eventId, nav.toPayload());
  }

  static bool get _webviewPlatformSupported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// 网页视图的可读提示（错误 / 关闭 / 平台不支持）。与 [_iframePlaceholder]
  /// 同一个视觉语言，但文案不同 —— 前者说的是"策略不支持"，这里说的是
  /// "这一次为什么没显示"。
  Widget _webviewNotice(IrNode n, IconData icon, String title, String detail) {
    return Container(
      key: Key('ir-webview-notice-${n.id}'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: theme.color('--dsw-alias-surface-3'),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: theme.color('--dsw-alias-border-l1') ?? const Color(0x1A000000)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 14, color: theme.color('--dsw-alias-label-tertiary')),
          const SizedBox(width: 6),
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: TextStyle(fontSize: 12, color: theme.color('--dsw-alias-label-secondary'))),
                Text(detail, style: TextStyle(fontSize: 10.5, color: theme.color('--dsw-alias-label-tertiary'))),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// `http://a.b/c` → `http`；`javascript:alert(1)` → `javascript`。
  ///
  /// 用「scheme 前缀」而不是找 `://`：`javascript:`、`data:`、`mailto:` 这类地址
  /// **没有** `//`，但它们同样是"另一个协议"，必须被认出来 —— 认不出来就会落到
  /// "无法解析"这句含糊的提示上，用户看不出是这个地址的协议不对。
  /// 解析不出来（没有冒号前缀）返回 null，调用方据此进错误页。
  static String? _schemeOf(String url) {
    final m = RegExp(r'^([a-zA-Z][a-zA-Z0-9+.\-]*):').firstMatch(url.trim());
    return m?.group(1)?.toLowerCase();
  }

  // --- paint / interaction ------------------------------------------------

  Widget _decorate(IrNode n, Widget child) {
    final p = n.paint;
    final bg = theme.resolveColorValue(p['bg']);
    final radius = _radius(p['radius']);
    final bw = _num(p['borderWidth']);
    final bc = theme.resolveColorValue(p['borderColor']);
    final gradient = _gradient(p['gradient']);
    final shadows = _shadows(p['shadows']);
    var out = child;

    if (bg != null || radius != null || bw != null || gradient != null || shadows != null) {
      out = Container(
        decoration: BoxDecoration(
          color: gradient == null ? bg : null,
          gradient: gradient,
          borderRadius: radius == null ? null : BorderRadius.circular(radius),
          border: bw == null || bw == 0 ? null : Border.all(width: bw, color: bc ?? const Color(0x00000000)),
          boxShadow: shadows,
        ),
        child: out,
      );
    }

    // overflow:hidden with a radius must actually clip, otherwise a plugin's
    // rounded avatar shows square corners inside its own rounded frame.
    final overflow = p['overflow'];
    if (overflow == 'hidden' || overflow == 'clip' || overflow == 'auto' || overflow == 'scroll') {
      if (radius != null) out = ClipRRect(borderRadius: BorderRadius.circular(radius), child: out);
    }

    final pad = _edges(p['padding']);
    if (pad != null) out = Padding(padding: pad, child: out);
    final mar = _edges(p['margin']);
    if (mar != null) out = Padding(padding: mar, child: out);

    final opacity = _num(p['opacity']);
    if (opacity != null && opacity < 1) out = Opacity(opacity: opacity, child: out);
    // `disabled`：IR 里是布尔状态（工具栏的前进/后退用它），CSS 的 `:disabled`
    // 伪类我们解析不了，所以在这里给一个统一的视觉降级 —— 否则插件把按钮设成
    // 禁用，界面上一点变化都没有，用户只能靠"点了没反应"去猜。
    if (n.disabled == true) out = Opacity(opacity: 0.45, child: out);
    return out;
  }

  Widget _interactive(IrNode n, Widget child, [int index = 0]) {
    final on = n.on;
    if (on == null) return child;
    // 禁用态不接手势：视觉上已经降级（见 `_decorate`），再让点击穿过去会与
    // 浏览器里"disabled 按钮不派发 click"不一致。
    if (n.disabled == true) return child;
    Widget out = child;

    // ── 拖拽 ────────────────────────────────────────────────────────────────
    // 只做「列表项之间」这一种：按父级里的序号认位置，事件带 fromIndex/toIndex。
    // DOM 的 DragEvent 里 dataTransfer 等字段没有原生对应物，载荷里明确是
    // null（见 export-slots.mjs 的 syntheticEvent），不伪造空对象。
    final dropId = on['drop']?.toString();
    final dragId = on['dragStart']?.toString();
    if (dragId != null) {
      // 注意顺序与变量捕获：`builder` 里必须用**包装前**的那个 widget。
      // 直接闭包引用 `out`（后面还会被赋值）会让 DragTarget 的 builder 返回
      // DragTarget 自己 —— 首帧就栈溢出，而且栈里全是框架帧，看不出是谁。
      final draggable = LongPressDraggable<int>(
        data: index,
        feedback: Material(
          color: Colors.transparent,
          child: Opacity(opacity: 0.9, child: _dragGhost(n)),
        ),
        childWhenDragging: Opacity(opacity: 0.35, child: out),
        onDragStarted: () => _emit(dragId, {'fromIndex': index, 'toIndex': null, 'dataTransfer': null}),
        child: out,
      );
      out = draggable;
    }
    if (dropId != null) {
      final inner = out;
      out = DragTarget<int>(
        onWillAccept: (from) {
          if (from == null || from == index) return false;
          // dragover：只上报一次「进入」——DragTarget 在进入时才调 onWillAccept，
          // 不是每帧，所以这里不会刷屏。
          final overId = on['dragOver']?.toString();
          if (overId != null) _emit(overId, {'fromIndex': from, 'toIndex': index, 'dataTransfer': null});
          return true;
        },
        onAccept: (from) => _emit(dropId, {
          'fromIndex': from,
          'toIndex': index,
          // 明确标 null：这不是"忘了带"，是"原生侧没有这个对象"。
          'dataTransfer': null,
        }),
        builder: (context, candidate, rejected) {
          final hovering = candidate.isNotEmpty;
          return AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            decoration: hovering
                ? BoxDecoration(
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: theme.color('--dsw-alias-brand-primary') ?? const Color(0xFF111827)),
                  )
                : null,
            child: inner,
          );
        },
      );
    }

    final press = on['press']?.toString();
    if (press == null) return out;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _emit(press),
      child: out,
    );
  }

  /// 拖起来跟着手指走的那个小方块。
  ///
  /// 直接复用被拖的子树会在同一帧里挂两份同一棵 widget 树（feedback 在
  /// overlay 里），状态与 key 都可能打架。一个带文字的轻量方块已经足够表达
  /// "我正在拖这一项"。
  Widget _dragGhost(IrNode n) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: theme.color('--dsw-alias-surface-1') ?? Colors.white,
        borderRadius: BorderRadius.circular(6),
        boxShadow: const [BoxShadow(color: Color(0x33000000), blurRadius: 8, offset: Offset(0, 2))],
      ),
      child: Text(
        (n.text ?? '').isEmpty ? '拖动中' : n.text!,
        style: TextStyle(fontSize: 12, color: theme.color('--dsw-alias-label-secondary')),
      ),
    );
  }

  // --- values -------------------------------------------------------------

  Widget _sized(IrNode n, Widget child) {
    final w = _dim(n.layout['width']);
    final h = _dim(n.layout['height']);
    final minW = _dim(n.layout['minWidth']);
    final maxW = _dim(n.layout['maxWidth']);
    if (w == null && h == null && minW == null && maxW == null) return child;
    Widget out = child;
    if (minW != null || maxW != null) {
      out = ConstrainedBox(
        constraints: BoxConstraints(minWidth: minW ?? 0, maxWidth: maxW ?? double.infinity),
        child: out,
      );
    }
    if (w != null || h != null) {
      return SizedBox(width: w, height: h, child: out);
    }
    return out;
  }

  static double? _num(dynamic v) {
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v);
    return null;
  }

  static double? _dim(dynamic v) {
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v);
    return null; // percentages need the parent's constraints; handled by Flex
  }

  static double? _lineHeight(double size, dynamic lh) {
    final v = _num(lh);
    if (v == null || v <= 0) return null;
    return v / size;
  }

  static FontWeight _weight(dynamic v) {
    final n = _num(v);
    if (n == null) return FontWeight.w400;
    if (n >= 700) return FontWeight.w700;
    if (n >= 600) return FontWeight.w600;
    if (n >= 500) return FontWeight.w500;
    if (n <= 300) return FontWeight.w300;
    return FontWeight.w400;
  }

  static CrossAxisAlignment _cross(dynamic v) {
    switch (v?.toString()) {
      case 'center':
        return CrossAxisAlignment.center;
      case 'flex-end':
        return CrossAxisAlignment.end;
      case 'stretch':
        return CrossAxisAlignment.stretch;
      default:
        return CrossAxisAlignment.start;
    }
  }

  static MainAxisAlignment _main(dynamic v) {
    switch (v?.toString()) {
      case 'center':
        return MainAxisAlignment.center;
      case 'flex-end':
        return MainAxisAlignment.end;
      case 'space-between':
        return MainAxisAlignment.spaceBetween;
      case 'space-around':
        return MainAxisAlignment.spaceAround;
      case 'space-evenly':
        return MainAxisAlignment.spaceEvenly;
      default:
        return MainAxisAlignment.start;
    }
  }

  EdgeInsets? _edges(dynamic v) {
    if (v is! List || v.length != 4) return null;
    final t = _num(v[0]) ?? 0;
    final r = _num(v[1]) ?? 0;
    final b = _num(v[2]) ?? 0;
    final l = _num(v[3]) ?? 0;
    if (t == 0 && r == 0 && b == 0 && l == 0) return null;
    return EdgeInsets.fromLTRB(l, t, r, b);
  }

  static TextAlign _textAlign(dynamic v) {
    switch (v?.toString()) {
      case 'center':
        return TextAlign.center;
      case 'right':
      case 'end':
        return TextAlign.right;
      case 'justify':
        return TextAlign.justify;
      default:
        return TextAlign.start;
    }
  }

  static TextDecoration _decoration(dynamic v) {
    final s = v?.toString() ?? '';
    if (s.contains('underline')) return TextDecoration.underline;
    if (s.contains('line-through')) return TextDecoration.lineThrough;
    return TextDecoration.none;
  }

  /// Only families that are actually bundled make it through; naming an absent
  /// font in Flutter is silently ignored but costs a lookup on every span.
  static String? _family(dynamic v) {
    final s = v?.toString().toLowerCase() ?? '';
    if (s.contains('mono') || s.contains('code') || s.contains('menlo') || s.contains('consolas')) {
      return 'monospace';
    }
    return null;
  }

  static WrapAlignment _wrapAlign(dynamic v) {
    switch (v?.toString()) {
      case 'center':
        return WrapAlignment.center;
      case 'flex-end':
      case 'end':
        return WrapAlignment.end;
      case 'space-between':
        return WrapAlignment.spaceBetween;
      case 'space-around':
        return WrapAlignment.spaceAround;
      default:
        return WrapAlignment.start;
    }
  }

  static WrapCrossAlignment _wrapCross(dynamic v) {
    switch (v?.toString()) {
      case 'center':
        return WrapCrossAlignment.center;
      case 'flex-end':
      case 'end':
        return WrapCrossAlignment.end;
      default:
        return WrapCrossAlignment.start;
    }
  }

  /// `linear-gradient(180deg, #fff 0%, #eee 100%)` -> a real Gradient. `radial`
  /// keeps its shape instead of being flattened into a linear ramp.
  Gradient? _gradient(dynamic g) {
    if (g is! Map) return null;
    final stops = (g['stops'] as List?) ?? const [];
    if (stops.isEmpty) return null;
    final colors = <Color>[];
    final positions = <double>[];
    for (var i = 0; i < stops.length; i++) {
      final c = theme.resolveColorValue((stops[i] as Map)['color']);
      if (c == null) continue;
      colors.add(c);
      final at = _num((stops[i] as Map)['at']);
      positions.add(at ?? (stops.length == 1 ? 0 : i / (stops.length - 1)));
    }
    if (colors.length < 2) return null;
    final kind = g['kind']?.toString();
    if (kind == 'radial') {
      return RadialGradient(colors: colors, stops: positions.length == colors.length ? positions : null);
    }
    final angle = _num(g['angle']) ?? 180;
    final rad = angle * 3.1415926535 / 180;
    final dx = math.sin(rad);
    final dy = -math.cos(rad);
    return LinearGradient(
      begin: Alignment(-dx, -dy),
      end: Alignment(dx, dy),
      colors: colors,
      stops: positions.length == colors.length ? positions : null,
    );
  }

  /// CSS box-shadow list -> Flutter. Blur is CSS radius, Flutter wants sigma-ish
  /// blurRadius, and CSS spread has no direct equivalent (approximated by
  /// inflating the box, which is what the eye notices anyway).
  List<BoxShadow>? _shadows(dynamic v) {
    if (v is! List || v.isEmpty) return null;
    final out = <BoxShadow>[];
    for (final s in v) {
      if (s is! Map) continue;
      final color = theme.resolveColorValue(s['color']);
      if (color == null) continue;
      out.add(BoxShadow(
        color: color,
        offset: Offset(_num(s['x']) ?? 0, _num(s['y']) ?? 0),
        blurRadius: (_num(s['blur']) ?? 0) * 1.6,
        spreadRadius: _num(s['spread']) ?? 0,
      ));
    }
    return out.isEmpty ? null : out;
  }

  double? _radius(dynamic v) {
    final direct = _num(v);
    if (direct != null) return direct;
    if (v is String && v.startsWith('var(')) {
      final m = RegExp(r'var\((--[\w-]+)').firstMatch(v);
      if (m != null) return theme.radius(m.group(1)!);
    }
    return null;
  }
}

/// 输入回传的防抖窗口。
///
/// 150 ms：一次中文输入法的连续候选、一次快速打字都在这个窗口里合并成
/// **一次**回传。没有它，每个字符都会走一趟 unix socket + JS 侧重新序列化
/// 一个 slot，键盘会明显发涩（真机上 40 字符/秒 ≈ 每秒 40 次往返）。
const Duration kIrInputDebounce = Duration(milliseconds: 150);

/// 可编辑区域。
///
/// 为什么是一个 StatefulWidget 而不是 build 里现造 controller：
/// `TextEditingController(text: ...)` 每次 build 都新建，光标位置每次都被
/// 重置到末尾 —— 在实时回传（每次输入都触发重建）的场景下，用户根本无法在
/// 中间插入字符。
class _EditableField extends StatefulWidget {
  final IrNode node;
  final bool editable;
  final TextStyle style;
  final void Function(String text)? onCommit;

  const _EditableField({
    super.key,
    required this.node,
    required this.editable,
    required this.style,
    this.onCommit,
  });

  @override
  State<_EditableField> createState() => _EditableFieldState();
}

class _EditableFieldState extends State<_EditableField> {
  late final TextEditingController _controller;
  final FocusNode _focus = FocusNode();
  Timer? _debounce;
  String _lastSent = '';

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.node.value ?? '');
    _lastSent = _controller.text;
  }

  @override
  void didUpdateWidget(covariant _EditableField old) {
    super.didUpdateWidget(old);
    final v = widget.node.value ?? '';
    // 只有**不在输入中**才接受外部值：输入时插件回传的新 IR 里也带着这个值，
    // 无条件覆盖会把光标推到末尾，中文输入法的组合态也会被打断。
    if (v != _controller.text && !_focus.hasFocus) {
      _controller.text = v;
      _lastSent = v;
    }
  }

  void _onChanged(String text) {
    if (widget.onCommit == null || text == _lastSent) return;
    _debounce?.cancel();
    _debounce = Timer(kIrInputDebounce, () {
      if (!mounted) return;
      _lastSent = text;
      widget.onCommit?.call(text);
    });
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final n = widget.node;
    final multiline = n.multiline || (n.rows ?? 0) > 1;
    final enabled = widget.editable && !(n.disabled ?? false);
    return TextField(
      key: Key('ir-input-field-${n.id}'),
      controller: _controller,
      focusNode: _focus,
      enabled: enabled,
      readOnly: !widget.editable || (n.readOnly ?? false),
      maxLines: multiline ? null : 1,
      minLines: multiline ? (n.rows ?? 3) : 1,
      keyboardType: multiline ? TextInputType.multiline : TextInputType.text,
      onChanged: widget.editable ? _onChanged : null,
      style: widget.style,
      decoration: InputDecoration(
        hintText: n.placeholder ?? '',
        border: InputBorder.none,
        isDense: true,
      ),
    );
  }
}

/// Minimal SVG path painter: M/L/H/V/C/Z in both absolute and relative form.
/// Enough for inline icons; filters/masks are out of scope.
class _PathPainter extends CustomPainter {
  final List<Map<String, dynamic>> paths;
  final String? viewBox;
  final Color color;

  _PathPainter(this.paths, this.viewBox, this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final vb = _parseViewBox(viewBox) ?? [0.0, 0.0, size.width, size.height];
    final sx = vb[2] == 0 ? 1.0 : size.width / vb[2];
    final sy = vb[3] == 0 ? 1.0 : size.height / vb[3];
    final paint = Paint()..color = color;
    final fill = Paint()..color = color..style = PaintingStyle.fill;

    for (final p in paths) {
      if (p['d'] is String) {
        final path = _parsePath(p['d'] as String, sx, sy, vb[0], vb[1]);
        // Icon paths are outlines: fill only when the source explicitly asks.
        // SVG's default `fill:black` is the wrong default for a stroked glyph
        // set, and painting it solid turns every outline into a blob.
        final fillProp = p['fill']?.toString();
        final explicitFill = fillProp != null && fillProp != 'none';
        canvas.drawPath(path, explicitFill ? fill : (paint..style = PaintingStyle.stroke..strokeWidth = 1.4));
      } else if (p['rect'] is List) {
        final r = (p['rect'] as List).map((e) => double.tryParse(e.toString()) ?? 0).toList();
        if (r.length >= 4) {
          final rrect = RRect.fromRectAndRadius(
            Rect.fromLTWH(vb[0] + r[0] * sx, vb[1] + r[1] * sy, r[2] * sx, r[3] * sy),
            Radius.circular((r.length > 4 ? r[4] : 0) * sx),
          );
          final fillProp = p['fill']?.toString();
          final explicitFill = fillProp != null && fillProp != 'none';
          canvas.drawRRect(rrect, explicitFill ? fill : (paint..style = PaintingStyle.stroke..strokeWidth = 1.4));
        }
      } else if (p['circle'] is List) {
        final c = (p['circle'] as List).map((e) => double.tryParse(e.toString()) ?? 0).toList();
        if (c.length >= 3) {
          final fillProp = p['fill']?.toString();
          final explicitFill = fillProp != null && fillProp != 'none';
          canvas.drawCircle(Offset(vb[0] + c[0] * sx, vb[1] + c[1] * sy), c[2] * sx,
              explicitFill ? fill : (paint..style = PaintingStyle.stroke..strokeWidth = 1.4));
        }
      }
    }
  }

  static List<double>? _parseViewBox(String? s) {
    if (s == null) return null;
    final p = s.split(RegExp(r'[\s,]+')).map(double.tryParse).toList();
    if (p.length != 4 || p.any((e) => e == null)) return null;
    return p.cast<double>();
  }

  static Path _parsePath(String d, double sx, double sy, double ox, double oy) {
    final path = Path();
    final tokens = RegExp(r'[MmLlHhVvCcZz]|-?\d*\.?\d+(?:e-?\d+)?').allMatches(d).map((m) => m.group(0)!).toList();
    var i = 0;
    double cx = 0, cy = 0, startX = 0, startY = 0;
    String cmd = '';
    double next() => double.parse(tokens[i++]);
    while (i < tokens.length) {
      final t = tokens[i];
      if (RegExp(r'^[A-Za-z]$').hasMatch(t)) {
        cmd = t;
        i++;
        if (cmd == 'Z' || cmd == 'z') {
          path.close();
          cx = startX;
          cy = startY;
          continue;
        }
      }
      switch (cmd) {
        case 'M':
          cx = next(); cy = next();
          path.moveTo(ox + cx * sx, oy + cy * sy);
          startX = cx; startY = cy;
          cmd = 'L';
          break;
        case 'm':
          cx += next(); cy += next();
          path.moveTo(ox + cx * sx, oy + cy * sy);
          startX = cx; startY = cy;
          cmd = 'l';
          break;
        case 'L':
          cx = next(); cy = next();
          path.lineTo(ox + cx * sx, oy + cy * sy);
          break;
        case 'l':
          cx += next(); cy += next();
          path.lineTo(ox + cx * sx, oy + cy * sy);
          break;
        case 'H':
          cx = next();
          path.lineTo(ox + cx * sx, oy + cy * sy);
          break;
        case 'h':
          cx += next();
          path.lineTo(ox + cx * sx, oy + cy * sy);
          break;
        case 'V':
          cy = next();
          path.lineTo(ox + cx * sx, oy + cy * sy);
          break;
        case 'v':
          cy += next();
          path.lineTo(ox + cx * sx, oy + cy * sy);
          break;
        case 'C':
          final x1 = next(), y1 = next(), x2 = next(), y2 = next();
          final x = next(), y = next();
          path.cubicTo(ox + x1 * sx, oy + y1 * sy, ox + x2 * sx, oy + y2 * sy, ox + x * sx, oy + y * sy);
          cx = x; cy = y;
          break;
        case 'c':
          final x1 = cx + next(), y1 = cy + next(), x2 = cx + next(), y2 = cy + next();
          final x = cx + next(), y = cy + next();
          path.cubicTo(ox + x1 * sx, oy + y1 * sy, ox + x2 * sx, oy + y2 * sy, ox + x * sx, oy + y * sy);
          cx = x; cy = y;
          break;
        default:
          i++;
      }
    }
    return path;
  }

  @override
  bool shouldRepaint(covariant _PathPainter old) => old.paths != paths || old.color != color;
}

/// 一块 canvas，可能是静的，也可能带一串采样帧。
///
/// 帧序列来自构建期的多帧采样（`impl/tools/prerender.mjs`）：插件在
/// `requestAnimationFrame` 里画的东西被录成 N 帧，这里按同样的节奏循环。
/// 它不是实时渲染 —— 交互（拖拽旋转）仍然不响应 —— 但"一直在转"和"冻住"
/// 是两种完全不同的观感，前者至少说明插件是活的。
class _CanvasView extends StatefulWidget {
  final Key? canvasKey;
  final Map<String, dynamic> block;
  final Size size;
  final Color? clearColor;

  const _CanvasView({required this.canvasKey, required this.block, required this.size, this.clearColor});

  @override
  State<_CanvasView> createState() => _CanvasViewState();
}

class _CanvasViewState extends State<_CanvasView> with SingleTickerProviderStateMixin {
  AnimationController? _clock;
  List? _frames;

  @override
  void initState() {
    super.initState();
    _readFrames();
  }

  @override
  void didUpdateWidget(covariant _CanvasView old) {
    super.didUpdateWidget(old);
    if (!identical(old.block, widget.block)) {
      _clock?.dispose();
      _clock = null;
      _readFrames();
    }
  }

  void _readFrames() {
    final raw = widget.block['frames'];
    final fps = (widget.block['fps'] as num?)?.toDouble() ?? 0;
    if (raw is! List || raw.length < 2 || fps <= 0) {
      _frames = null;
      return;
    }
    _frames = raw;
    final ms = (raw.length * 1000 / fps).round();
    _clock = AnimationController(vsync: this, duration: Duration(milliseconds: ms <= 0 ? 1000 : ms))
      ..repeat();
  }

  @override
  void dispose() {
    _clock?.dispose();
    super.dispose();
  }

  Widget _paint() {
    final frames = _frames;
    if (frames == null || _clock == null) {
      return CustomPaint(
        key: widget.canvasKey,
        size: widget.size,
        painter: CanvasOpPainter(widget.block, clearColor: widget.clearColor),
        isComplex: true,
      );
    }
    final i = (_clock!.value * frames.length).floor().clamp(0, frames.length - 1);
    // `rev` 换成帧号：painter 靠它判重绘，而同一段采样的 rev 是不变的。
    final block = Map<String, dynamic>.from(widget.block)
      ..['ops'] = frames[i]
      ..['rev'] = i;
    return CustomPaint(
      key: widget.canvasKey,
      size: widget.size,
      painter: CanvasOpPainter(block, clearColor: widget.clearColor),
      isComplex: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_clock == null) return _paint();
    return AnimatedBuilder(animation: _clock!, builder: (_, __) => _paint());
  }
}
