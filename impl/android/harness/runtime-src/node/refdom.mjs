// Refs, seen from the plugin's side.
//
// `useRef` + `useLayoutEffect` is how plugin code measures and queries its own
// subtree:
//   rootRef.current.querySelector('.seg__item[aria-pressed="true"]').offsetLeft
// A bare IR node answers `getBoundingClientRect` (via the measurement bus) but
// nothing else, so every such component threw on first commit — core-demo died
// with "rootRef.current?.querySelector is not a function".
//
// This module bolts a read-only DOM facade onto IR nodes: queries go through the
// same selector engine the style resolver uses, geometry goes through the same
// bus the layout pass fills in. Nothing here is enumerable, so the wire format
// stays exactly as `serialize` writes it.
import { matchesSelector } from './selector.mjs';
import { attachCanvas } from './canvas2d.mjs';
import { rawNodeAdapter } from './css.mjs';
import { getActiveBus, toDomRect } from './measure.mjs';

const isElement = (n) => n && n.type && n.type !== '#text';

/** Depth-first descendants, carrying the adapter chain `:nth-child` needs. */
function collect(root, selector, firstOnly) {
  const out = [];
  const visit = (parentNode, parentAdapter) => {
    for (const child of parentNode.children || []) {
      if (!isElement(child)) continue;
      const adapter = rawNodeAdapter(child, parentAdapter);
      if (!selector || matchesSelector(adapter, selector)) {
        out.push(child);
        if (firstOnly) return true;
      }
      if (visit(child, adapter) && firstOnly) return true;
    }
    return false;
  };
  visit(root, rawNodeAdapter(root, null));
  return out;
}

const classesOf = (n) => String(n.props?.className || n.props?.class || '').split(/\s+/).filter(Boolean);

function attrsOf(n) {
  const p = n.props || {};
  const out = { ...p, ...(p.attrs || {}) };
  delete out.children;
  delete out.style;
  return out;
}

/**
 * 节点 style 的读写面。
 *
 * 只是"把 props.style 当对象读"是不够的：插件在 ref 回调里写 CSS 变量
 * （`body.style.setProperty('--plugin-page-scrollbar-width', …)`，plugin-manager
 * 的 `measure()` 第一句），拿到一个普通对象就是 "style.setProperty is not a
 * function"。这里补上 DOM 标准的三个方法 + `cssText`，写回**同一个**
 * `props.style` 对象 —— 与浏览器里 `el.style.x = v` 的效果一致（样式随节点
 * 一起进 IR）。
 */
function styleView(node) {
  const props = node.props ?? (node.props = {});
  if (!props.style || typeof props.style !== 'object') props.style = {};
  const store = props.style;
  const decl = {
    setProperty(key, value) { store[kebabOf(key)] = value == null ? '' : String(value); },
    getPropertyValue(key) { const v = store[kebabOf(key)]; return v == null ? '' : String(v); },
    removeProperty(key) { const v = decl.getPropertyValue(key); delete store[kebabOf(key)]; return v; },
    get length() { return Object.keys(store).length; },
    item(i) { return Object.keys(store)[i] ?? ''; },
  };
  return new Proxy(decl, {
    get(t, p) {
      if (typeof p === 'symbol') return t[p];
      if (p in t) { const v = t[p]; return typeof v === 'function' ? v.bind(t) : v; }
      if (p === 'cssText') return Object.entries(store).map(([k, v]) => `${k}:${v}`).join(';');
      const v = store[kebabOf(p)];
      return v == null ? '' : String(v);
    },
    set(t, p, v) {
      if (typeof p === 'symbol') return false;
      if (p in t && typeof t[p] !== 'function') { t[p] = v; return true; }
      store[kebabOf(p)] = v == null ? '' : String(v);
      return true;
    },
    has(t, p) { return p in t || (typeof p === 'string' && kebabOf(p) in store); },
    ownKeys() { return Object.keys(store); },
    getOwnPropertyDescriptor(t, p) {
      const v = typeof p === 'string' ? store[kebabOf(p)] : undefined;
      return v === undefined ? undefined : { value: v, enumerable: true, configurable: true };
    },
  });
}

/** `backgroundColor` → `background-color`；已经是 kebab 的原样返回。 */
function kebabOf(name) {
  const s = String(name ?? '');
  return s.includes('-') ? s : s.replace(/[A-Z]/g, (c) => `-${c.toLowerCase()}`);
}

/**
 * 深拷贝一棵 IR 子树（`cloneNode` 的实现）。
 *
 * 只复制**可枚举**字段（`type` / `props` / `children` / `id` …）：refdom 装在
 * 节点上的门面全是 non-enumerable，不会被 `{...node}` 带走，所以克隆体要重新
 * `attachRefHost`。文本子节点是裸对象，浅拷即可。
 *
 * @param {object} node 源 IR 节点
 * @param {boolean} deep 是否连子树一起拷
 * @param {() => object|null} parentOf 克隆体的父节点解析器
 * @returns {object} 脱离文档的克隆节点
 */
function cloneIr(node, deep, parentOf) {
  const copy = {};
  for (const [k, v] of Object.entries(node)) {
    if (k === 'children' || k === 'props' || k === 'parentNode' || k === 'parentElement') continue;
    copy[k] = v;
  }
  const props = { ...(node.props || {}) };
  if (props.style && typeof props.style === 'object') props.style = { ...props.style };
  copy.props = props;
  attachRefHost(copy, parentOf);
  copy.children = deep
    ? (node.children || []).map((c) => (c && c.type === '#text' ? { ...c } : cloneIr(c, true, () => copy)))
    : [];
  return copy;
}

/**
 * @param {object} node raw IR node created by ir.mjs
 * @param {() => object|null} parentOf resolves the parent (set by the reconciler)
 */
export function attachRefHost(node, parentOf) {
  /**
   * 几何：优先读**最近一次布局的结果**（`node.__rect`，由 `dom-bridge.mjs` 的
   * `stampMeasuredRects` 在导出阶段盖上），没有就走测量总线（React 渲染出来的
   * 节点在真设备上由 Flutter 布局后回填）。
   *
   * 为什么不是现算：插件会在 effect / 循环里读几何（图表的自适应高度、
   * `IntersectionObserver` 的初值），每次读都同步跑一遍 Yoga 是 O(n²)；而且
   * `getBoundingClientRect` 是同步 API，跑不了真异步布局。所以布局只在导出阶段
   * 跑一次，读的一律是那一份快照 —— 与浏览器的"读的是上一次回流结果"同义。
   */
  const rectOf = (n) => {
    if (n.__rect) return toDomRect(n.__rect);
    return toDomRect(getActiveBus()?.rect(n.id));
  };
  const define = (name, value) => Object.defineProperty(node, name, { value, configurable: true });

  define('querySelector', (sel) => collect(node, sel, true)[0] || null);
  define('querySelectorAll', (sel) => collect(node, sel, false));
  define('getElementsByClassName', (name) => collect(node, `.${String(name).trim().split(/\s+/).join('.')}`, false));
  define('getElementsByTagName', (tag) => collect(node, String(tag), false));
  define('matches', (sel) => matchesSelector(rawNodeAdapter(node, parentOf?.() ? rawNodeAdapter(parentOf(), null) : null), sel));
  define('webkitMatchesSelector', node.matches);
  define('closest', (sel) => {
    let cur = node;
    while (isElement(cur)) {
      if (cur.matches(sel)) return cur;
      cur = cur.parentNode;
    }
    return null;
  });
  define('contains', (other) => {
    let cur = other;
    while (cur) {
      if (cur === node) return true;
      cur = cur.parentNode;
    }
    return false;
  });
  define('getAttribute', (name) => {
    if (name === 'class') return classesOf(node).join(' ');
    if (name === 'id') return node.props?.id ?? null;
    const v = attrsOf(node)[name];
    return v === undefined || v === null ? null : String(v);
  });
  define('hasAttribute', (name) => node.getAttribute(name) !== null);
  // Writes are accepted and dropped: the tree is regenerated from React props on
  // every commit, so a plugin mutating an attribute must not appear to persist.
  define('setAttribute', () => {});
  define('removeAttribute', () => {});
  /**
   * `toggleAttribute(name, force?)` —— DOM 标准语义：有则删、无则加，返回"最终
   * 有没有"。conversation 的 `observeControlRow` 写的是
   *   `row.toggleAttribute("data-model-compact", needed > available)`
   * 少了它就是 "row.toggleAttribute is not a function"，每次布局测量都中断。
   * 写操作照旧是**丢弃**（与 setAttribute 一致），但返回值必须是真实判断结果 ——
   * 组件拿它决定要不要重新测量。
   */
  define('toggleAttribute', (name, force) => {
    const present = node.getAttribute(name) !== null;
    const next = force === undefined ? !present : !!force;
    return next;
  });
  /**
   * `cloneNode(deep)` —— 测量克隆。
   *
   * plugin-manager 的 `measure()` 把 header 深拷贝一份塞进测量容器算自然高度
   * （`const clone = bar.cloneNode(true)`）。ref 拿到的是 IR 节点，没有这个方法
   * 就 "bar.cloneNode is not a function"，整个插件页的滚动头失效。
   *
   * 克隆的是**同一棵 IR 子树**（同样的 props/children）并装上同一套 ref 门面，
   * id 也保留 —— 几何查询因此拿到原节点的尺寸，正是"克隆用来测量"想要的语义。
   * 它是脱离文档的（`isConnected` 仍恒真，见上），不参与序列化：导出走的是
   * React 根节点的子树，不是 document.body。
   */
  define('cloneNode', (deep = false) => cloneIr(node, deep, () => null));
  define('addEventListener', () => {});
  define('removeEventListener', () => {});
  /**
   * 结构写操作：**接受并丢弃**。
   *
   * ref 树是 React 每次提交重建出来的只读视图，插件往上 append/remove 的东西
   * 本该由下一次渲染决定。但"方法不存在"和"写了不生效"是两回事：plugin-manager
   * 的测量把克隆塞进 body（`body.append(clone)`）才量自然高度，方法缺失就是
   * "body.append is not a function"，整个插件页的滚动头失效。
   * 丢弃写入 + 保留查询，与 setAttribute 的处理一致。
   */
  define('append', () => {});
  define('prepend', () => {});
  define('insertBefore', (node) => node);
  define('removeChild', (node) => node);
  define('replaceChildren', () => {});
  define('remove', () => {});
  define('focus', () => {});
  define('blur', () => {});
  define('scrollIntoView', () => {});
  define('getBoundingClientRect', () => rectOf(node));
  define('getClientRects', () => [rectOf(node)]);

  Object.defineProperties(node, {
    parentNode: { get: () => parentOf?.() ?? null, configurable: true },
    parentElement: { get: () => parentOf?.() ?? null, configurable: true },
    // `ownerDocument`：primitives 的焦点管理层在 effect 里读
    // `element.ownerDocument.activeElement`（useModalLayer）。ref 树是 IR 节点，
    // 属于渲染它的那份影子文档 —— 与全局 document（渲染期被提升的同一份）一致。
    ownerDocument: {
      configurable: true,
      get: () => (typeof document !== 'undefined' && document ? document : null),
    },
    // `isConnected`：dismiss / modal 层用 `target?.isConnected` 判断"目标还活着"。
    // IR 树在导出与事件派发之间始终挂着，答案恒真。
    isConnected: { get: () => true, configurable: true },
    tagName: { get: () => String(node.type || 'div').toUpperCase(), configurable: true },
    nodeName: { get: () => String(node.type || 'div').toUpperCase(), configurable: true },
    nodeType: { get: () => 1, configurable: true },
    classList: {
      configurable: true,
      get: () => ({
        contains: (c) => classesOf(node).includes(c),
        add: () => {},
        remove: () => {},
        toggle: () => {},
        get length() { return classesOf(node).length; },
        item: (i) => classesOf(node)[i] ?? null,
        toString: () => classesOf(node).join(' '),
      }),
    },
    className: {
      configurable: true,
      get: () => String(node.props?.className || node.props?.class || ''),
      set: () => {},
    },
    style: {
      configurable: true,
      get: () => styleView(node),
    },
    offsetWidth: { get: () => rectOf(node).width, configurable: true },
    offsetHeight: { get: () => rectOf(node).height, configurable: true },
    offsetLeft: {
      configurable: true,
      get: () => {
        const p = parentOf?.();
        return p ? rectOf(node).x - rectOf(p).x : rectOf(node).x;
      },
    },
    offsetTop: {
      configurable: true,
      get: () => {
        const p = parentOf?.();
        return p ? rectOf(node).y - rectOf(p).y : rectOf(node).y;
      },
    },
    clientWidth: { get: () => rectOf(node).width, configurable: true },
    clientHeight: { get: () => rectOf(node).height, configurable: true },
    scrollTop: { get: () => 0, set: () => {}, configurable: true },
    scrollLeft: { get: () => 0, set: () => {}, configurable: true },
    scrollHeight: { get: () => node.props?.scrollHeight ?? rectOf(node).height, configurable: true },
    scrollWidth: { get: () => rectOf(node).width, configurable: true },
    textContent: {
      configurable: true,
      get: () => textOf(node),
      set: () => {},
    },
  });
  // `<canvas>` 额外要 `getContext`：插件的绘图全从那里开始（P3.5 绘制桥）。
  if (node.type === 'canvas') attachCanvas(node);
  return node;
}

function textOf(node) {
  if (!node) return '';
  if (node.type === '#text') return node.text;
  let out = '';
  for (const c of node.children || []) out += textOf(c);
  // `serialize` folds single text children into the parent.
  if (!out && typeof node.props?.children === 'string') out = node.props.children;
  return out;
}
