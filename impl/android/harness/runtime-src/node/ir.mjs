// Widget IR — the only thing the native side consumes.
// Node shape mirrors spec.md §3.6. Kept flat and JSON-safe on purpose.


import { attachRefHost } from './refdom.mjs';
import { materializeFrame } from './frame.mjs';
// 网页视图开关的唯一真值（`filesDir/settings.json` 的 `plugins.webview.enabled`）。
// 序列化路径必须自己读它：设备的插槽导出走 `host/slot-export.mjs`（逐包
// loadPluginAsync），不经过 cordis 的 profile 树，所以不能指望插件 apply 过。
import { webviewPolicy, resolveWebviewTarget, WEBVIEW_SCHEMES } from './webview/policy.mjs';

let seq = 0;
export const resetIds = () => { seq = 0; };
export const nextId = () => 'n' + (++seq);

// DOM tag -> native node kind. Unknown tags fall back to a flex box, never throw:
// a plugin using an exotic tag should render wrong, not blank the screen.
const TAGS = {
  div: 'box', section: 'box', main: 'box', header: 'box', footer: 'box', nav: 'box',
  article: 'box', aside: 'box', form: 'box', fieldset: 'box', details: 'box', summary: 'box',
  ul: 'list', ol: 'list', li: 'box', dl: 'box', dt: 'box', dd: 'box',
  table: 'box', thead: 'box', tbody: 'box', tr: 'box', td: 'box', th: 'box',
  button: 'box', a: 'box',
  span: 'text', p: 'text', label: 'text', strong: 'text', em: 'text', b: 'text', i: 'text',
  small: 'text', code: 'text', pre: 'text', kbd: 'text', mark: 'text',
  h1: 'text', h2: 'text', h3: 'text', h4: 'text', h5: 'text', h6: 'text',
  img: 'image', svg: 'icon', input: 'input', textarea: 'input', select: 'input',
  canvas: 'canvas', video: 'video', audio: 'audio', iframe: 'iframe',
};
export const mapTag = (t) => TAGS[t] || 'box';

// React prop name -> IR event name. Anything not listed stays a plain prop.
//
// 拖拽（`dragStart` / `dragOver` / `drop`）是这一轮加的：插件里列表排序、
// 卡片归组都是 `onDragStart` + `onDrop` 这一对。IR 只带 eventId，
// **载荷由原生侧生成**（`{fromIndex,toIndex,dataTransfer:null}`），因为
// DOM 的 `DragEvent` 在 Flutter 里没有对应物：`dataTransfer` 明确是 null，
// 而不是伪造一个空对象 —— 插件里 `if (e.dataTransfer.types.includes('x'))`
// 会在假对象上静默走错分支。
const EVENTS = {
  onClick: 'press', onDoubleClick: 'doublePress', onContextMenu: 'longPress',
  onChange: 'change', onInput: 'input', onFocus: 'focus', onBlur: 'blur',
  onSubmit: 'submit', onKeyDown: 'keyDown', onKeyUp: 'keyUp',
  onDragStart: 'dragStart', onDragOver: 'dragOver', onDrop: 'drop', onDragEnd: 'dragEnd',
};

// eventId -> live function. Lives JS-side only; IR carries the string.
export const handlers = new Map();
export const clearHandlers = () => handlers.clear();

export function createNode(type, props) {
  const node = { id: nextId(), type, props: sanitize(props), children: [] };
  // Ref-driven measurement: a plugin's `ref.current.getBoundingClientRect()`
  // resolves through the measurement bus, so chart/scroll code sees real boxes
  // once a layout pass has run (E-2). Methods are non-enumerable: they must not
  // reach the wire format.
  // `ref.current` is this node, so it has to answer the DOM questions plugin
  // components ask: queries, attributes, box metrics. Parent links are filled in
  // by the reconciler as children are appended.
  attachRefHost(node, () => node.__parent || null);
  return node;
}

export function createText(text) {
  return { id: nextId(), type: '#text', text: String(text) };
}

function sanitize(props) {
  if (!props) return {};
  const out = {};
  for (const k of Object.keys(props)) {
    if (k === 'children' || k === 'key' || k === 'ref') continue;
    out[k] = props[k];
  }
  return out;
}

// Plain-text content of a subtree, used when a text node has nested spans.
function flattenText(node) {
  if (node.type === '#text') return node.text;
  return node.children.map(flattenText).join('');
}

/**
 * Serialize a host tree into IR. Pure: no side effects except registering
 * handlers into the module-level map (needed to route events back).
 *
 * style is passed through as-authored for now; the Tailwind/token layer lands
 * in P2 (D-3) and only rewrites this field, never the tree shape.
 */
export function serialize(node, handlersOut = handlers) {
  if (node.type === '#text') {
    return { id: node.id, t: 'text', text: node.text };
  }
  const out = { id: node.id, t: mapTag(node.type), tag: node.type };
  const p = node.props || {};

  if (p.id) out.domId = p.id;
  if (p.className) out.cls = p.className;
  else if (p.class) out.cls = p.class;
  // data-*/aria-* drive attribute selectors ([data-state='on']), which plugins
  // use constantly for state styling. Dropping them silently kills every state.
  const attrs = {};
  for (const [k, v] of Object.entries(p)) {
    if (k.startsWith('data-') || k.startsWith('aria-')) attrs[k] = v;
  }
  if (Object.keys(attrs).length) out.attrs = attrs;
  if (p.style && typeof p.style === 'object') out.style = p.style;
  // `disabled` 是**布尔状态**而不是表单专属字段：工具栏的前进/后退按钮用它
  // （`disabled={!frame.canGoBack}`），丢了它原生侧就只能一直画成可用。
  // 只有布尔才下发 —— `disabled={someString}` 这类写错的值不该被当成 true。
  if (typeof p.disabled === 'boolean') out.disabled = p.disabled;

  for (const [key, value] of Object.entries(p)) {
    if (typeof value !== 'function') continue;
    const ev = EVENTS[key];
    if (!ev) continue;
    const eventId = `${node.id}:${key}`;
    handlersOut.set(eventId, value);
    (out.on ||= {})[ev] = eventId;
  }

  // SVG: keep it as one vector node. Serialising <path> children as boxes loses
  // the geometry entirely; plugins inline icons this way constantly.
  if (node.type === 'svg') {
    out.t = 'icon';
    out.viewBox = p.viewBox || p.viewbox;
    out.paths = collectPaths(node);
    return out;
  }

  if (node.type === 'img') { out.src = p.src; out.alt = p.alt; }
  // canvas: 把这一帧的绘制指令带上。`__canvas` 是非枚举的宿主钩子，插件看不到。
  if (node.type === 'canvas' && typeof node.__canvas === 'function') {
    out.canvas = node.__canvas();
  }
  if (node.type === 'input' || node.type === 'textarea') {
    out.value = p.value ?? p.defaultValue ?? '';
    out.placeholder = p.placeholder;
    out.kind = p.type || (node.type === 'textarea' ? 'textarea' : 'text');
    // 多行：`<textarea>`、`rows>1`、或显式 textarea 类型。原生侧据此决定
    // 单行 TextField 还是可撑高的多行输入区。
    out.multiline = node.type === 'textarea' || out.kind === 'textarea' || Number(p.rows) > 1;
    if (p.rows) out.rows = Number(p.rows);
  }
  if (node.type === 'a') { out.href = p.href; out.target = p.target; }
  // `<iframe srcDoc>`：把那段 HTML 解析成 IR 子树（独立 document，样式不外泄）。
  // `src` 指外链时不在这里读文件 —— serialize 是纯函数，同源文件由 loader 预取
  // 后以 `srcdoc` 形式送进来（见 pipeline.mjs 的 `inlineSameOriginFrames`）。
  //
  // ── src-only 是「策略不支持」，不是「还没做」────────────────────────────
  // 零 WebView 是硬约束（见 docs 决策 D9），所以一个指向外部网页的 iframe
  // 永远不会被加载。以前这里只写 `frameError`，原生侧落到一个通用的
  // "iframe 区域在移动端不可用"，看起来像临时故障。现在把结论、来源域名和
  // 原因码一起带上，原生侧就能画出一块说明清楚到底为什么的占位。
  //
  // ── 例外：网页视图插件打开时 ────────────────────────────────────────────
  // 「零 WebView」现在是**默认**而不是**唯一**：`@dsh-android/webview` 这个内置
  // 插件打开后，带 `src` 的 iframe 会变成 `t:'webview'` 节点，由原生侧创建一块
  // 系统 WebView 来承载（`.dart` 的 PlatformView，见 renderer.dart）。
  //
  // 开关从 `webview/policy.mjs` 读（`filesDir/settings.json` 的
  // `plugins.webview.enabled`），**不是**常量 true：关掉时必须还是原来那块占位，
  // 而且是从根上不产出节点 —— 原生侧没有 `t:'webview'` 就不会创建任何 WebView
  // 实例（不是创建后隐藏）。
  if (node.type === 'iframe') {
    out.src = p.src;
    const html = typeof p.srcDoc === 'string' ? p.srcDoc : p.srcdoc;
    const hostOf = (url) => {
      try { return new URL(String(url), 'https://local.invalid').host || null; } catch { return null; }
    };
    if (typeof html === 'string') {
      out.frameMode = 'srcdoc';
      const frame = materializeFrame(html, { idPrefix: `f${node.id}`, mapTag });
      if (frame.ok) {
        out.frame = { nodes: frame.nodes };
        if (frame.bg) out.frame.bg = frame.bg;
        if (frame.dropped) out.frame.dropped = frame.dropped;
      } else {
        out.frameError = frame.reason;
        out.frameNote = '内嵌文档解析失败';
      }
    } else if (p.src && webviewPolicy().enabled) {
      // 插件开着：只有 http(s) 能交给 WebView，其余一律退回占位并说明原因。
      // 相对地址按回环基准解析（与插件里 `fetch('/plugins/x')` 同一个基准）。
      const target = resolveWebviewTarget(p.src, p.title);
      if (target) {
        out.t = 'webview';
        out.frameMode = 'webview';
        out.url = target.url;
        out.frameHost = hostOf(target.url);
        if (target.title) out.frameTitle = target.title;
        // scheme 白名单随节点下发：原生侧的 WebView 会再挡一次（见 DshWebView），
        // 两处都挡是刻意的 —— IR 可能来自别处，而 WebView 的配置只信自己。
        out.allows = [...WEBVIEW_SCHEMES];
        // ── 导航回传的三件套（0.1.41）──────────────────────────────────────
        // `viewId`：原生侧 PlatformView 的 key。**不能**用 `out.id`：插件每次
        // 导航都重建 iframe 元素（`IframePresentation.render`），节点 id 每次都变，
        // 而 key 一变 Flutter 就新建一块 WebView —— 页面重载、滚动位置与登录态
        // 全丢。`viewId` 由结构桥按"宿主节点 + 序号"算出来，跨导航稳定。
        //
        // `on.load` / `on.navigate`：与 `press` 同一套 handler 机制（eventId →
        // `handlers` 表里的函数），区别只在 eventId 的前缀是**宿主**节点 id，
        // 这样 `dispatchSlotEvent` 在插件重建 iframe 之后仍然能反查到该重渲染哪
        // 一条 slot（前缀跟着 iframe 变就永远查不到）。
        out.viewId = node.__viewId || node.id;
        // ── 导航代数（0.1.42）────────────────────────────────────────────
        // `url` 单独不足以表达"再加载一次"：插件点刷新时地址不变，而原生
        // WebView 每次导航的回传地址也不变。两者的区别是**谁发起的**：
        // 插件发起的加载请求会让 `navGen` +1（见 dom-bridge 的 「导航代数」），
        // 回传不会。原生侧据此判定"地址相同但代数变了 = 重载"，而"两者都没变
        // = 同一地址的重复上报，忽略"。
        out.navGen = Number.isInteger(node.__navGen) && node.__navGen > 0 ? node.__navGen : 0;
        const viewEvents = node.__viewEvents;
        if (viewEvents && typeof viewEvents === 'object') {
          const on = {};
          for (const [name, entry] of Object.entries(viewEvents)) {
            if (!entry || typeof entry.eventId !== 'string' || typeof entry.fn !== 'function') continue;
            handlersOut.set(entry.eventId, entry.fn);
            on[name] = entry.eventId;
          }
          if (Object.keys(on).length) out.on = { ...(out.on || {}), ...on };
        }
        delete out.src;
      } else {
        // 解析失败有两种：scheme 根本不在白名单（file/content/javascript…），
        // 或者地址本身残缺（`http://` 缺主机名）。用户要做的事不一样，
        // 所以原因码分开 —— "换成 http 地址"和"这个地址写错了"不是同一句提示。
        const raw = String(p.src);
        const scheme = /^([a-z][a-z0-9+.-]*):/i.exec(raw.trim())?.[1]?.toLowerCase() ?? null;
        const rejected = scheme !== null && !WEBVIEW_SCHEMES.includes(scheme);
        out.frameMode = 'src';
        out.frameHost = hostOf(raw);
        out.frameError = rejected ? 'scheme_rejected' : 'bad_url';
        out.frameNote = rejected
          ? `网页视图只加载 http/https，这个地址是 ${scheme}://`
          : '这个网页地址无法解析（缺少主机名？）';
      }
    } else if (p.src) {
      // 外链 / 同源 src 需要 IO，serialize 是纯函数，给不出内容就如实说明。
      out.frameMode = 'src';
      out.frameHost = hostOf(p.src);
      out.frameError = 'zero_webview';
      out.frameNote = '零 WebView 策略：本版本不支持内嵌网页';
    } else {
      out.frameMode = 'empty';
      out.frameError = 'no_content';
      out.frameNote = 'iframe 没有内容（既无 srcDoc 也无 src）';
    }
  }
  if (node.type === 'input' || node.type === 'textarea' || node.type === 'select') {
    if (p.checked != null) out.checked = !!p.checked;
    if (p.disabled != null) out.disabled = !!p.disabled;
    if (p.readOnly != null) out.readOnly = !!p.readOnly;
    if (p.rows) out.rows = p.rows;
    if (p.name) out.name = p.name;
  }

  const kids = node.children.filter((c) => c);
  // Collapse a single text child into the node itself: boxes with one label are
  // the common case and a nested node per label doubles the patch size.
  if (kids.length === 1 && kids[0].type === '#text' && out.t !== 'list') {
    out.text = kids[0].text;
    return out;
  }
  if (kids.length) out.children = kids.map((c) => serialize(c, handlersOut));
  return out;
}

/** Vector primitives inside an <svg>, flattened to {d, fill, stroke} records. */
function collectPaths(node, acc = []) {
  if (node.type === 'path') acc.push({ d: node.props?.d, fill: node.props?.fill, stroke: node.props?.stroke });
  else if (node.type === 'circle') acc.push({ circle: [node.props?.cx, node.props?.cy, node.props?.r], fill: node.props?.fill });
  else if (node.type === 'rect') acc.push({ rect: [node.props?.x, node.props?.y, node.props?.width, node.props?.height, node.props?.rx] });
  else if (node.type === 'line') acc.push({ line: [node.props?.x1, node.props?.y1, node.props?.x2, node.props?.y2] });
  for (const c of node.children || []) collectPaths(c, acc);
  return acc.filter((x) => x.d || x.circle || x.rect || x.line);
}

/** Structural diff: id-matched, index-aligned. Returns patch ops per spec §3.6. */
export function diff(prev, next, path = []) {
  const ops = [];
  if (!prev) { ops.push({ op: 'insert', path, node: next }); return ops; }
  if (!next) { ops.push({ op: 'remove', path }); return ops; }
  if (prev.id !== next.id || prev.t !== next.t) {
    ops.push({ op: 'remove', path });
    ops.push({ op: 'insert', path, node: next });
    return ops;
  }

  const changed = {};
  // `frame` 也是内容的一部分：srcdoc 改了但父节点 id/type 没变，不发 update 的话
  // 手机上会一直显示旧的那段 HTML。
  for (const k of ['t', 'text', 'style', 'cls', 'on', 'value', 'src', 'placeholder', 'frame',
    'multiline', 'frameMode', 'frameHost', 'frameError', 'frameNote', 'canvas', 'url', 'viewId',
    'allows']) {
    if (JSON.stringify(prev[k]) !== JSON.stringify(next[k])) changed[k] = next[k];
  }
  if (Object.keys(changed).length) ops.push({ op: 'update', path, patch: changed });

  const a = prev.children || [];
  const b = next.children || [];
  const n = Math.max(a.length, b.length);
  for (let i = 0; i < n; i += 1) {
    ops.push(...diff(a[i], b[i], [...path, i]));
  }
  return ops;
}

// ---------------------------------------------------------------------------
// Keyed diff (B-3).
//
// The `diff` above is index-aligned: it compares children[0] with children[0].
// That is correct but quadratic in the wrong way — prepending one message to a
// 200-item list makes every subsequent pair mismatch, so every node after the
// insertion point is removed and re-inserted. On a phone that is a full rebuild
// of the list for one new row, which is exactly what the virtualised list
// (B-9) was supposed to avoid.
//
// This version matches by node id and emits the minimum set of moves, so an
// append costs one `insert` and a prepend costs one `insert` plus nothing else.
//
// Ops are anchored on ids, not indices, because an index path is only valid
// until the first insert shifts it:
//   {op:'insert', parent, before, node}   before=null => append
//   {op:'remove', parent, id}
//   {op:'update', id, patch}
//   {op:'move',  parent, id, before}
// ---------------------------------------------------------------------------

const PATCHABLE = ['t', 'tag', 'text', 'style', 'cls', 'domId', 'attrs', 'on',
  'value', 'placeholder', 'kind', 'src', 'alt', 'href', 'target',
  'checked', 'disabled', 'readOnly', 'rows', 'name', 'viewBox', 'paths',
  // 本轮新增：多行标记与 iframe 结论都是内容的一部分。`multiline` 变了却不发
  // update，手机上会一直用旧的行数；`frameNote` 变了不发，占位文案就停在旧原因。
  // `url` / `viewId` 同理：页内导航之后地址栏与 WebView 都靠它们对齐。
  'multiline', 'frameMode', 'frameHost', 'frameError', 'frameNote', 'frame',
  'url', 'viewId', 'navGen', 'allows'];

function shallowEqual(a, b) {
  if (a === b) return true;
  if (typeof a !== typeof b) return false;
  if (a === null || b === null || typeof a !== 'object') return false;
  if (Array.isArray(a) !== Array.isArray(b)) return false;
  const ka = Object.keys(a);
  const kb = Object.keys(b);
  if (ka.length !== kb.length) return false;
  for (const k of ka) {
    if (!Object.prototype.hasOwnProperty.call(b, k)) return false;
    if (!shallowEqual(a[k], b[k])) return false;
  }
  return true;
}

/** Indices of one longest strictly-increasing subsequence (patience sorting). */
export function longestIncreasingSubsequence(seq) {
  const tails = [];      // tails[k] = index into seq of the smallest tail of length k+1
  const prev = new Array(seq.length).fill(-1);
  for (let i = 0; i < seq.length; i += 1) {
    let lo = 0;
    let hi = tails.length;
    while (lo < hi) {
      const mid = (lo + hi) >> 1;
      if (seq[tails[mid]] < seq[i]) lo = mid + 1;
      else hi = mid;
    }
    if (lo > 0) prev[i] = tails[lo - 1];
    tails[lo] = i;
  }
  const out = new Array(tails.length);
  let k = tails.length ? tails[tails.length - 1] : -1;
  for (let i = tails.length - 1; i >= 0; i -= 1) {
    out[i] = k;
    k = prev[k];
  }
  return out;
}

/**
 * Diff two IR trees, keyed by node id.
 *
 * @returns {Array<object>} ops to apply in order
 */
export function diffTree(prev, next) {
  const ops = [];
  diffNode(prev, next, null, null, ops);
  return ops;
}

function diffNode(prev, next, parent, before, ops) {
  if (!prev) { ops.push({ op: 'insert', parent, before, node: next }); return; }
  if (!next) { ops.push({ op: 'remove', parent, id: prev.id }); return; }

  // A different id or kind cannot be patched into place: the native side has a
  // widget of one class holding state for another. Replace.
  if (prev.id !== next.id || prev.t !== next.t) {
    ops.push({ op: 'remove', parent, id: prev.id });
    ops.push({ op: 'insert', parent, before, node: next });
    return;
  }

  const patch = {};
  for (const k of PATCHABLE) {
    if (!shallowEqual(prev[k], next[k])) patch[k] = next[k];
  }
  // `serialize` omits `children` when there are none, so "the list became
  // empty" shows up as the key disappearing. JSON cannot carry `undefined`,
  // hence `null` as the delete marker: the applier drops the key.
  if (Array.isArray(prev.children) && prev.children.length === 0 && next.children === undefined) {
    patch.children = null;
  }
  if (Object.keys(patch).length) ops.push({ op: 'update', id: next.id, patch });

  diffChildren(prev.children || [], next.children || [], next.id, ops);
}

function diffChildren(a, b, parentId, ops) {
  if (a.length === 0 && b.length === 0) return;
  if (a.length === 0) {
    for (const n of b) ops.push({ op: 'insert', parent: parentId, before: null, node: n });
    return;
  }
  if (b.length === 0) {
    for (const n of a) ops.push({ op: 'remove', parent: parentId, id: n.id });
    return;
  }

  const prevIndex = new Map();
  for (let i = 0; i < a.length; i += 1) {
    // Duplicate ids should be impossible; keeping the first is the least
    // surprising recovery and keeps the map total.
    if (!prevIndex.has(a[i].id)) prevIndex.set(a[i].id, i);
  }
  const nextIds = new Set(b.map((n) => n.id));

  // Removals first: after a removal the surviving order is what moves are
  // measured against, and applying moves against a list that still holds
  // doomed siblings produces off-by-one placement.
  for (let i = a.length - 1; i >= 0; i -= 1) {
    if (!nextIds.has(a[i].id)) ops.push({ op: 'remove', parent: parentId, id: a[i].id });
  }

  const kept = a.filter((n) => nextIds.has(n.id));
  const keptIndex = new Map();
  for (let i = 0; i < kept.length; i += 1) keptIndex.set(kept[i].id, i);

  // Which kept nodes are already in the right relative order? Those stay put;
  // everything else moves. This is the difference between "one insert" and
  // "re-insert the tail" when a message arrives out of order.
  const seq = [];
  const seqPos = [];
  for (let i = 0; i < b.length; i += 1) {
    const k = keptIndex.get(b[i].id);
    if (k !== undefined) { seq.push(k); seqPos.push(i); }
  }
  const stable = new Set(longestIncreasingSubsequence(seq).map((p) => seqPos[p]));

  for (let i = 0; i < b.length; i += 1) {
    const node = b[i];
    const prevNode = prevIndex.has(node.id) ? a[prevIndex.get(node.id)] : null;
    // `before` must be an id the tree already holds. Picking b[i+1] blindly
    // breaks on consecutive inserts: the second one does not exist yet when the
    // first is placed. Skip forward to the next surviving node from the old
    // tree, which is guaranteed present and not yet moved.
    let before = null;
    for (let j = i + 1; j < b.length; j += 1) {
      if (prevIndex.has(b[j].id)) { before = b[j].id; break; }
    }

    if (!prevNode) {
      ops.push({ op: 'insert', parent: parentId, before, node });
      continue;
    }
    if (!stable.has(i)) {
      ops.push({ op: 'move', parent: parentId, id: node.id, before });
    }
    diffNode(prevNode, node, parentId, before, ops);
  }
}
