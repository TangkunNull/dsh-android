/// Widget IR as produced by the JS side (`tools/export.mjs`).
/// Deliberately dumb: no logic, no CSS, just the resolved values.
library ir;

class IrNode {
  final String id;
  final String type;
  final String? cls;
  final Map<String, dynamic> layout;
  final Map<String, dynamic> paint;
  final Map<String, dynamic> textStyle;
  final String? text;
  final String? src;
  final String? value;
  final String? viewBox;
  final List<Map<String, dynamic>> paths;
  final Map<String, dynamic> attrs;
  final Map<String, dynamic>? on;

  /// `<canvas>` 的绘制指令块（`{w,h,rev,ops,dropped}`），见 canvas_painter.dart。
  final Map<String, dynamic>? canvas;

  /// `<iframe srcDoc>` 的内容，已在 JS 侧解析成 styled IR（自带 layout/paint）。
  /// 节点 id 以 `f<iframeId>/` 开头，与主树不会撞。
  final List<IrNode> frame;

  /// frame `<body>` 的底色：srcdoc 常用它设自己的主题，body 本身不是节点。
  final dynamic frameBg;

  // ── 表单控件 ────────────────────────────────────────────────────────────
  /// `text` / `textarea` / `password` / …（来自 `<input type>`）。
  final String? kind;

  /// 占位文案。
  final String? placeholder;

  /// 多行：`<textarea>` 或 `rows > 1`。false / null 就是单行。
  final bool multiline;

  /// 行数提示（textarea 的 `rows`）。
  final int? rows;

  final bool? checked;
  final bool? disabled;
  final bool? readOnly;
  final String? name;
  final String? target;
  final String? alt;

  // ── iframe 的三种结局 ──────────────────────────────────────────────────
  /// `srcdoc`（已解析成 frame）/ `src`（外链，零 WebView 不支持）/ `empty`。
  final String? frameMode;

  /// src-only 时的来源域名（占位块上要显示"它想加载哪儿"）。
  final String? frameHost;

  /// 原因码（`zero_webview` / `no_content` / 解析失败原因）。
  final String? frameError;

  /// 一句人话，直接显示给用户。
  final String? frameNote;

  // ── 网页视图（`t: 'webview'`）────────────────────────────────────────────
  //
  // 这三个字段只在「网页视图插件打开 + iframe 指向 http(s) 地址」时出现，由
  // `src/ir.mjs` 的 iframe 分支写入。原生侧的 `IrRenderer` 拿到 `t:'webview'`
  // 才会创建 WebView —— 没有节点就没有实例（不是创建后隐藏）。
  /// 已经解析过的绝对地址（只可能是 http/https）。
  final String? url;

  /// 网页自己声明的标题（插件的 `title` 属性），用作占位/无障碍描述。
  final String? frameTitle;

  /// 允许加载的 scheme 白名单。原生侧再校验一次，不信任上游。
  final List<String> allows;

  /// 网页视图的**稳定**身份（`<宿主节点 id>/<序号>`，见 `src/dom-bridge.mjs`）。
  ///
  /// 为什么不直接用 [id]：插件每次导航都会重建 iframe 元素
  /// （`IframePresentation.render`），节点 id 每次都变；而 PlatformView 的 key
  /// 一变，Flutter 就会新建一块 WebView —— 页面重载、滚动位置与登录态全丢。
  /// 缺失（构建期快照 / 老 IR）时退回 [id]。
  final String? viewId;

  /// 导航代数：这个 tab 到目前为止发起过几次**显式加载请求**。
  ///
  /// 为什么 [url] 不够：插件点「刷新」时地址不变，而原生 WebView 每次导航回传
  /// 的地址也不变 —— 两者在 IR 上一模一样。区别是**谁发起的**：插件发起的加载
  /// 请求（刷新 / 地址栏回车 / 前进后退）让代数 +1，导航回传不涨（见
  /// `src/dom-bridge.mjs` 的「导航代数」）。
  ///
  /// 原生侧的判据因此是：地址或代数**任一**变化就下发 `navigate`；两者都没变
  /// 就是"同一地址的重复上报"，必须忽略（否则插件状态机被自己打成 unknown）。
  /// 老 IR 没有这个字段，按 0 处理。
  final int navGen;

  final List<IrNode> children;

  const IrNode({
    required this.id,
    required this.type,
    this.cls,
    this.layout = const {},
    this.paint = const {},
    this.textStyle = const {},
    this.text,
    this.src,
    this.value,
    this.viewBox,
    this.paths = const [],
    this.attrs = const {},
    this.on,
    this.canvas,
    this.frame = const [],
    this.frameBg,
    this.kind,
    this.placeholder,
    this.multiline = false,
    this.rows,
    this.checked,
    this.disabled,
    this.readOnly,
    this.name,
    this.target,
    this.alt,
    this.frameMode,
    this.frameHost,
    this.frameError,
    this.frameNote,
    this.url,
    this.frameTitle,
    this.allows = const ['http', 'https'],
    this.viewId,
    this.navGen = 0,
    this.children = const [],
  });

  static Map<String, dynamic> _map(dynamic v) =>
      v is Map ? Map<String, dynamic>.from(v) : <String, dynamic>{};

  /// 宽松的整数解析：`num` 直接用，字符串能 parse 就用，其余一律 0。
  static int _intOf(dynamic v) {
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v) ?? 0;
    return 0;
  }

  factory IrNode.fromJson(Map<String, dynamic> j) {
    final kids = <IrNode>[];
    if (j['children'] is List) {
      for (final c in j['children'] as List) {
        kids.add(IrNode.fromJson(Map<String, dynamic>.from(c as Map)));
      }
    }
    final frameKids = <IrNode>[];
    if (j['frame'] is Map && (j['frame'] as Map)['nodes'] is List) {
      for (final c in (j['frame'] as Map)['nodes'] as List) {
        frameKids.add(IrNode.fromJson(Map<String, dynamic>.from(c as Map)));
      }
    }
    final rawPaths = <Map<String, dynamic>>[];
    if (j['paths'] is List) {
      for (final p in j['paths'] as List) {
        rawPaths.add(Map<String, dynamic>.from(p as Map));
      }
    }
    final rawAllows = <String>[];
    if (j['allows'] is List) {
      for (final a in j['allows'] as List) {
        if (a != null) rawAllows.add(a.toString());
      }
    }
    // `navGen` 容忍脏值：非法输入退回 0（老 IR 没有这个字段；构建期快照可能把它
    // 写成字符串）。渲染器对坏 IR 的策略是"降级不崩"，一个计数不该打断整棵树。
    final navGen = _intOf(j['navGen']);
    return IrNode(
      id: (j['id'] ?? '').toString(),
      type: (j['t'] ?? 'box').toString(),
      cls: j['cls']?.toString(),
      layout: _map(j['layout']),
      paint: _map(j['paint']),
      textStyle: _map(j['textStyle']),
      text: j['text']?.toString(),
      src: j['src']?.toString(),
      value: j['value']?.toString(),
      viewBox: j['viewBox']?.toString(),
      paths: rawPaths,
      attrs: _map(j['attrs']),
      on: j['on'] is Map ? _map(j['on']) : null,
      canvas: j['canvas'] is Map ? _map(j['canvas']) : null,
      frame: frameKids,
      frameBg: j['frame'] is Map ? (j['frame'] as Map)['bg'] : null,
      kind: j['kind']?.toString(),
      placeholder: j['placeholder']?.toString(),
      multiline: j['multiline'] == true || (j['kind']?.toString() ?? '') == 'textarea',
      rows: (j['rows'] as num?)?.toInt(),
      checked: j['checked'] is bool ? j['checked'] as bool : null,
      disabled: j['disabled'] is bool ? j['disabled'] as bool : null,
      readOnly: j['readOnly'] is bool ? j['readOnly'] as bool : null,
      name: j['name']?.toString(),
      target: j['target']?.toString(),
      alt: j['alt']?.toString(),
      frameMode: j['frameMode']?.toString(),
      frameHost: j['frameHost']?.toString(),
      frameError: j['frameError']?.toString(),
      frameNote: j['frameNote']?.toString(),
      url: j['url']?.toString(),
      frameTitle: j['frameTitle']?.toString(),
      // 缺失时按 IR 契约的默认值（`src/ir.mjs` 写的白名单）。空数组不覆盖默认：
      // 空数组会让渲染器认为"一个 scheme 都不许"，把能用的节点也挡掉。
      allows: rawAllows.isEmpty ? const ['http', 'https'] : rawAllows,
      viewId: j['viewId']?.toString(),
      // 约定见 `src/ir.mjs` 的 iframe 分支：非负整数，缺失/非法都退回 0（老 IR）。
      navGen: navGen < 0 ? 0 : navGen,
      children: kids,
    );
  }

  /// Flattened description for snapshot assertions in tests.
  String outline([int depth = 0]) {
    final pad = '  ' * depth;
    final label = text != null && text!.isNotEmpty ? ' "$text"' : '';
    final clsLabel = cls != null ? '.${cls!.split(' ').first}' : '';
    final head = '$pad$type$clsLabel$label';
    if (children.isEmpty) return head;
    return '$head\n${children.map((c) => c.outline(depth + 1)).join('\n')}';
  }
}
