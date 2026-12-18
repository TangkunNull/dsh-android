// 运行期可用的插槽导出本体：把一个已加载插件的 React 树渲染一遍并序列化成
// styled IR。
//
// ── 为什么从 tools/prerender.mjs 挪进 src/ ─────────────────────────────────
// `slots` 命令（host/bridge-server.mjs）要在**设备上**跑同一条导出路径，而
// runtime.zip 只装 `src/` 与 `node_modules/`，不装 `tools/`。实现只此一份，
// tools/prerender.mjs 变成 re-export 壳 —— 否则构建期与运行期各自漂移，同一个
// 插件在两边量出的数字对不上，谁也说不清是哪一边错了。
//
// ── 与构建期的差别 ─────────────────────────────────────────────────────────
// 没有。同一份 exportSlots 两种场景都跑：构建期写 assets/slots.json，运行期被
// `slots` 命令调用后走 unix socket 交给 Flutter。差别只在调用参数（运行期固定
// `frames: 1`，不做 canvas 多帧采样 —— 那是构建期的功夫）。
import * as React from 'react';
import { fileURLToPath } from 'node:url';
import { createRoot } from './reconciler.mjs';
import { serialize, resetIds, handlers, clearHandlers } from './ir.mjs';
import { compileIR } from './compile.mjs';
import { createSlotProps, propsForEntry } from './host/slot-props.mjs';
import { selectEntry, skipReasonOf } from './host/slot-contract.mjs';
// 渲染期同样需要影子 DOM 的全局提升（见 loader.mjs 的说明）：
// 0.2.2 primitives 的 isDarwinDesktop / 焦点管理在 render 里读 document，
// apply 时不炸、一渲染就 "document is not defined"，整棵子树变空。
import { withHostEnvironment } from './loader.mjs';
import { withCrashGuard } from './crash-guard.mjs';
// 渲染作用域 = 结构桥的查找范围（命令式 DOM 写操作 → IR）。见 dom-bridge.mjs。
import { openIrScope, closeIrScope, attachViewControllerBridge, hasDetachedNodes, stampMeasuredRects, clearViews, requestViewBack } from './dom-bridge.mjs';
// 外挂节点的几何：导出阶段跑**一次**布局，结果盖到节点的 `__rect` 上（读的时候
// 不再跑布局）。见 dom-bridge 的 「网页视图」小节与 below 的 measureDetached。
import { layoutIR } from './layout.mjs';

/** 采样多少帧。24 帧在 60fps 播放时约 0.4 秒一轮。 */
export const DEFAULT_FRAMES = 24;

/** 两次采样之间的等待：略大于一帧，保证 rAF 回调至少跑过一次。 */
export const FRAME_INTERVAL_MS = 17;

/** 所有帧的指令总数上限。超了就把帧数减半，宁可少几帧也不要把 IR 撑爆。 */
export const MAX_TOTAL_OPS = 12000;

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/** 官方组件库的绝对目录：插件树里的定时器/回调常常抛在它的源码里（见 renderEntry）。 */
const PRIMITIVES_DIR = fileURLToPath(new URL('../node_modules/@deepseek-ai/dsh-client-ui-primitives', import.meta.url));

/** 深度遍历序列化前的节点树，找出所有挂了 canvas 钩子的节点。 */
function collectCanvases(nodes, out = []) {
  for (const n of nodes) {
    if (!n) continue;
    if (n.type === 'canvas' && typeof n.__canvas === 'function') out.push(n);
    if (Array.isArray(n.children)) collectCanvases(n.children, out);
  }
  return out;
}

function walkIr(node, fn) {
  fn(node);
  for (const c of node.children || []) walkIr(c, fn);
}

// ---------------------------------------------------------------------------
// 外挂节点的几何（0.1.41）
//
// `document.createElement('iframe')` 这类节点不在任何一次真布局里，`yoga` 也就
// 没量过它 —— 插件 `element.getBoundingClientRect()` 拿到的是零矩形。修法不是
// 让读取路径现算（插件会在 effect / 循环里读，每次同步跑一遍布局是 O(n²)，而且
// 读的是"这次布局"，与浏览器的"上次回流"不是一回事），而是在**导出阶段**跑一次
// 布局，把结果盖在节点的 `__rect` 上，读的时候只读那份快照。
//
// 只在子树里真的有 `__fromDom` 节点时才跑：39 个插槽 × 每次事件都跑一遍全树
// 布局是白烧 CPU，而绝大多数插槽里一个外挂节点都没有。
// ---------------------------------------------------------------------------

/** 导出期视口尺寸（与 layout.mjs 的默认值一致：一台 390×844 的手机）。 */
const MEASURE_WIDTH = 390;
const MEASURE_HEIGHT = 844;

/**
 * 给 `__fromDom` 子树量一次几何。
 *
 * @param {Array<object>} liveRoots React 容器的 children（**活节点**，`__rect`
 *   盖在它们身上 —— 插件读的是这些对象，不是序列化出来的副本）
 * @param {object} raw 已序列化的 IR（同构、同 id，用于跑布局）
 * @param {Array<object>} rules 插件的 CSS 规则表
 * @returns {number} 回填了几个节点的几何；0 = 没有外挂节点，或布局失败
 */
function measureDetached(liveRoots, raw, rules) {
  if (!hasDetachedNodes(liveRoots)) return 0;
  let laid = null;
  try {
    laid = layoutIR(raw, rules, { width: MEASURE_WIDTH, height: MEASURE_HEIGHT });
  } catch {
    // 布局失败不能让整条导出失败：界面照旧出来，只是几何回 0 并标记未测量
    // （`__measured=false`），与这轮之前的行为一致。
    return 0;
  }
  return stampMeasuredRects(liveRoots, laid?.rects ?? null);
}

/**
 * 序列化之后的收尾：量几何 → 编译 CSS。
 *
 * @param {Array<object>} liveRoots React 容器的 children
 * @param {object} raw 已序列化的 IR
 * @param {Array<object>} rules 插件的 CSS 规则表
 * @returns {object} styled IR（原生侧消费的那份）
 */
function styleWithGeometry(liveRoots, raw, rules) {
  measureDetached(liveRoots, raw, rules);
  return compileIR(raw, rules);
}

// ---------------------------------------------------------------------------
// 活的渲染根（事件回传的前提）
//
// `slots` 导出是一次性的：渲染一遍、序列化、把 plugin 丢掉。但 `onInput` /
// `onDrop` 这类事件必须在**同一个组件实例**上派发 —— 重新 loadPlugin 会造一个
// 状态全新的组件，用户刚输入的字符就没了。
//
// 所以导出完成后把根留着（`liveEntries`），事件回来时：
//   1. 在 handlers 表里找到那个 eventId 对应的函数（IR 里带的就是它）；
//   2. 用合成的 DOM-like 事件调它（插件内部 setState）；
//   3. 等一拍让提交落地，重新序列化**那一个条目**，把新 IR 回给界面。
//
// 内存边界：每次新导出都会先 unmount 上一批根（`disposeLiveRoots`）—— 一个
// 设备上同时只有"最近一次导出"这一代根，不会随刷新次数增长。
// ---------------------------------------------------------------------------

/** 当前这一代活的根：`{name, index, rules, root, container}`。 */
const liveEntries = [];

function disposeLiveRoots() {
  for (const e of liveEntries.splice(0)) {
    try { e.root?.unmount?.(); } catch { /* 一个坏根不该拦住下一批 */ }
  }
}

/** 一次导出的条目数上限（防御：一个插件注册上千条会吃满内存）。 */
const MAX_LIVE_ROOTS = 512;

const tick = () => new Promise((resolve) => setTimeout(resolve, 0));

/** 在节点树里找 id 相同的宿主节点（用来定位事件属于哪个条目）。 */
function findByNodeId(nodes, id, acc = { hit: null }) {
  for (const n of nodes) {
    if (!n) continue;
    if (n.id === id) { acc.hit = n; return acc.hit; }
    findByNodeId(n.children || [], id, acc);
    if (acc.hit) return acc.hit;
  }
  return acc.hit;
}

/**
 * 合成一个插件能用的事件对象。
 *
 * 只填**能确定**的字段：DOM 的 `DragEvent.dataTransfer` 在原生侧没有对应物，
 * 所以它是 `null`（不是空对象）。空对象会让
 * `e.dataTransfer.types.includes('text/plain')` 抛 TypeError，而 null 会让
 * 插件里本来就有 `?.` 的那条分支安静地跳过 —— 那是更接近真实的降级。
 */
export function syntheticEvent(type, payload = {}) {
  const p = payload && typeof payload === 'object' ? payload : {};
  const value = p.value === undefined ? null : p.value;
  const target = {
    value,
    getAttribute: () => null,
    closest: () => null,
    tagName: 'INPUT',
  };
  return {
    type,
    target,
    currentTarget: target,
    value,
    fromIndex: p.fromIndex ?? null,
    toIndex: p.toIndex ?? null,
    dataTransfer: null,
    // 网页视图的导航回传：`{url, canGoBack, canGoForward, title, phase}`。
    // 字段缺省是 null 而不是空串/"false"：`url === null` 与 `url === ''` 在
    // 插件里的分支不同（空串是"地址栏被清空"，null 是"这次事件没带地址"）。
    url: typeof p.url === 'string' ? p.url : null,
    canGoBack: p.canGoBack === true,
    canGoForward: p.canGoForward === true,
    title: typeof p.title === 'string' ? p.title : null,
    phase: typeof p.phase === 'string' ? p.phase : null,
    defaultPrevented: false,
    preventDefault() { this.defaultPrevented = true; },
    stopPropagation() {},
    isTrusted: false,
  };
}

/** eventId 的后半段（`n12:onInput` 的 `onInput`）→ DOM 事件名。 */
export function domTypeOf(eventId) {
  const key = String(eventId).split(':').pop() || '';
  const bare = key.startsWith('on') ? key.slice(2) : key;
  const map = {
    Input: 'input', Change: 'change', Drop: 'drop', DragStart: 'dragstart',
    DragOver: 'dragover', DragEnd: 'dragend', Click: 'click',
  };
  return map[bare] ?? bare.toLowerCase();
}

/**
 * 把一次界面事件派发给插件的处理器，并返回该条目的新 IR。
 *
 * @param {string} eventId IR 里的 `on.<evt>` 值
 * @param {object} [payload] 原生侧带来的最小字段集
 * @returns {Promise<{ok: boolean, code?: string, message?: string, slot?: string, index?: number, ir?: object}>}
 */
export async function dispatchSlotEvent(eventId, payload = {}) {
  const fn = handlers.get(String(eventId));
  if (typeof fn !== 'function') {
    return {
      ok: false,
      code: 'E_NO_HANDLER',
      message: `no handler for event ${eventId} (stale export?)`,
    };
  }
  const type = domTypeOf(eventId);
  const nodeId = String(eventId).split(':')[0];
  const live = liveEntries.find((e) => findByNodeId(e.container.children.filter(Boolean), nodeId)) ?? null;
  // 处理器可能读 document / window（焦点、dismiss 监听）——在导出它时的同一份
  // 影子 DOM 环境里跑，与渲染期一致。
  try {
    withHostEnvironment(live?.env ?? null, () => fn(syntheticEvent(type, payload)));
  } catch (e) {
    return { ok: false, code: 'E_HANDLER_THREW', message: String(e?.message ?? e) };
  }
  // setState 在 concurrent root 上是排程的；不 await 这一拍，序列化拿到的还是
  // 旧树（这也是"输入框里敲字没反应"最难查的一种形态）。
  await tick();

  if (!live) {
    // 处理器跑了但没有对应条目：说明事件 id 来自一次已被替换的导出。
    return { ok: true, stale: true, slot: null, index: null, ir: null };
  }
  // 强制重渲染那一条，让插件重新读一遍自己的 store。
  //
  // 为什么必须：宿主的 `useX(key)`（keyedHooks）/ `useStore` 都是**读一次快照**，
  // 没有订阅 —— 那是有意的（订阅要在 React 里挂 hook，插件有条件调用时会直接崩），
  // 代价是**插件自己 store 的变化不会触发重渲染**。事件恰恰是最常见的"外层 store
  // 被改了"的场合：网页视图的导航（地址栏 + canGoBack）、tab 状态、审批结果。
  // 不重渲染的表现是"数据变了、界面没变"，而且只在真机上看得见。
  const refreshed = await refreshEntry(live);
  return { ok: true, ...refreshed };
}

/**
 * 强制重渲染一条活的条目，并返回它的新 IR。
 *
 * 单独抽出来是因为有两个入口要用它：界面事件（上面的 [dispatchSlotEvent]）与
 * 网页视图的返回键（下面的 [requestWebviewBack]）—— 两者都是"插件的 store 被
 * 改过了，界面得重读一遍"。
 *
 * 重渲染用**浅拷贝的 props**：同一份引用会让 React 直接 bailout（`oldProps ===
 * newProps`），等于什么都没做；换一个对象则是一次普通更新，组件实例、内部
 * state、输入焦点都留着。
 *
 * @param {{name: string, index: number, rules: object[], root: object, container: object, env?: object, Component?: Function, props: object}} live
 * @returns {Promise<{slot: string, index: number, ir: object}>}
 */
async function refreshEntry(live) {
  const Component = live.Component;
  if (Component) {
    try {
      withHostEnvironment(live.env ?? null, () => {
        live.root.render(React.createElement(Component, { ...live.props }));
      });
    } catch { /* 重渲染失败：退回到"只用 DOM 侧的变化"，下面照旧序列化 */ }
    await tick();
  }
  const nodes = live.container.children.filter(Boolean);
  const raw = nodes.length === 1
    ? serialize(nodes[0])
    : { id: 'root', t: 'box', children: nodes.map((n) => serialize(n)) };
  const styled = styleWithGeometry(nodes, raw, live.rules);
  return { slot: live.name, index: live.index, ir: styled };
}

/**
 * 在**当前这一代**活的根里找带某个 `viewId` 的那一条。
 *
 * `viewId` 的形状是 `<宿主节点 id>/<序号>`（见 dom-bridge 的 `bindView`），而宿主
 * 节点是 React 渲染出来的、跨导航稳定 —— 所以先按 `__viewId` 精确找，找不到再
 * 用前缀（宿主节点 id）兜底。两档都查不到 = 这条命令来自上一代导出（IR 与登记表
 * 不是同一份），调用方据此返回 `stale`，而不是硬往新树上写。
 *
 * @param {string} viewId IR 里的 `viewId`
 * @returns {object|null} `liveEntries` 里的一条
 */
function findLiveByViewId(viewId) {
  const key = String(viewId);
  const hostId = key.split('/')[0];
  const hasKey = (node) => {
    if (!node || typeof node !== 'object') return false;
    if (node.__viewId === key) return true;
    for (const child of node.children || []) if (hasKey(child)) return true;
    return false;
  };
  return liveEntries.find((e) => {
    const roots = e.container.children.filter(Boolean);
    if (roots.some(hasKey)) return true;
    return hostId !== key && findByNodeId(roots, hostId) !== null;
  }) ?? null;
}

/**
 * 网页视图的返回键：让**插件自己**后退，并把重渲染后的 IR 回给界面。
 *
 * 与 [dispatchSlotEvent] 是同一类命令（"插件的状态被改了，重读一遍"），区别只在
 * 入口：这里没有 eventId，只有原生侧唯一稳定的身份 `viewId`。为什么返回键需要
 * 走这条路（而不是原生直接 `webView.goBack()`）见 dom-bridge 的
 * [requestViewBack] 注释 —— 一句话：历史只有插件那一份是对的。
 *
 * 在插件的**影子 DOM 环境**里跑，理由同 [dispatchSlotEvent]：插件的
 * `goBack` → `presentation.render()` 会 `document.createElement('iframe')` 再
 * `host.append(...)`，用全局 document 建出来的元素进不了它自己的树。
 *
 * @param {string} viewId IR 里的 `viewId`
 * @returns {Promise<{ok: boolean, handled: boolean, code?: string, message?: string,
 *   slot?: (string|null), index?: (number|null), ir?: (object|null), stale?: boolean}>}
 */
export async function requestWebviewBack(viewId) {
  const key = String(viewId ?? '').trim();
  if (!key) {
    return { ok: false, handled: false, code: 'no-view', message: 'webview back needs a viewId' };
  }
  const live = findLiveByViewId(key);
  const run = async () => {
    const routed = requestViewBack(key);
    if (!routed.ok) {
      // 没接住：`at-start` / `no-controller` / `no-view` / `plugin-threw` 各自
      // 对应原生侧不同的下一步（见 requestViewBack 的表）。这里只如实转达。
      return {
        ok: false,
        handled: false,
        code: routed.code,
        message: routed.message,
        slot: live?.name ?? null,
        index: live?.index ?? null,
      };
    }
    await tick();
    if (!live) return { ok: true, handled: true, stale: true, slot: null, index: null, ir: null };
    return { ok: true, handled: true, ...(await refreshEntry(live)) };
  };
  return live ? await withHostEnvironment(live.env ?? null, run) : await run();
}

/** 诊断/测试用：当前活的根有几条、handler 表多大。 */
export const liveState = () => ({ liveRoots: liveEntries.length, handlers: handlers.size });

/**
 * 渲染一个插槽条目，返回 `{ir, canvases}`。
 *
 * `frames` 采完之后，最后一帧留在 `recorder.lastOps` 里，`serialize()` 再
 * `drain()` 一次拿到的就是它 —— 所以静态兜底和动画首帧是同一份数据。
 *
 * `props` 由 `createSlotProps()` 造（t / renderSlot / 196 个 hook / 动作），
 * 不是原来那个 `{ __ctx, sessionId }`。缺了它们，真实插槽组件第一句就
 * `useTabs is not a function`，抛在 render 里，整棵子树变空 —— 而且旧代码的
 * container 没挂 `onError`，所以连一条日志都没有。这就是"界面空白"的现场。
 */
async function renderEntry(entry, props, { frames, intervalMs, slot = null, index = 0, errors = [] }) {
  const c = {
    children: [],
    onCommit: null,
    // reconciler 的两条错误通道（onUncaughtError / onCaughtError）都汇到这里。
    // 不挂就是静默吞掉，挂上才有"哪个组件、什么错"。
    onError: (e) => {
      // `stack` 是给诊断用的：报错只说 "Cannot read properties of undefined
      // (reading 'rows')"，不说是哪一行、哪个包，下一轮就得从 60 个包里猜。
      // 只取前 8 行（真实栈在插件产物里普遍 20 层以上，回包会撑爆）。
      errors.push({
        slot: slot ?? String(entry?.meta?.name ?? '?'),
        // 条目的注册序号：同一个 slot 常有 5~20 个条目（tool.call.toolview 有 52
        // 个），只有 slot 名根本定位不到"是哪一条坏了"。
        index,
        // keyed 插槽的分发键（`key: 'assistant'` / `key: 'bash'`）。keyed 插槽的
        // 组件几乎全都是"按 key 认领"的，只看 slot 名分不清是哪个渲染器抛的。
        key: entry?.meta?.key ?? null,
        message: String(e?.message ?? e),
        stack: String(e?.stack ?? '').split('\n').slice(1, 9).join('\n'),
      });
    },
  };
  const root = createRoot(c);
  // 渲染作用域（结构桥）：`useLayoutEffect` 里对 `getElementById(viewportId)` 的
  // 命令式 append 要落回这棵 IR 树。见 dom-bridge.mjs。
  const scope = openIrScope(c.children);
  try {
    root.render(React.createElement(entry.Component, props));
  } finally {
    closeIrScope(scope);
  }
  const nodes = c.children.filter(Boolean);
  const canvases = collectCanvases(nodes);

  const samples = [];
  if (canvases.length && frames > 1) {
    for (let i = 0; i < frames; i += 1) {
      // 第一次采样前也等一下：`useEffect` 装好 rAF 之后才会开始画。
      await sleep(intervalMs);
      samples.push(canvases.map((n) => n.__canvas()));
    }
  }

  const ir = nodes.length === 1
    ? serialize(nodes[0])
    // 必须包一层箭头函数：`nodes.map(serialize)` 会把**下标**当成 serialize 的
    // 第二个参数（handlersOut），于是带事件处理器的组件一序列化就抛
    // "handlersOut.set is not a function"。brand-official 这种纯图形的包没有
    // 事件，所以这个坑一直没暴露；message-feedback 一装就炸在序列化里。
    : { id: 'root', t: 'box', children: nodes.map((n) => serialize(n)) };
  return { ir, samples, root, container: c };
}

/**
 * 把一个插槽条目的多帧采样贴回 IR。
 *
 * 帧与 canvas 节点的对应关系用**序号**：序列化顺序和 `collectCanvases` 的
 * 深度优先顺序一致（两者都走 `children`）。少一个多一个都视为对不上，直接
 * 放弃动画而不是把 A 的画贴到 B 上。
 */
function attachFrames(ir, samples, fps) {
  const targets = [];
  walkIr(ir, (n) => {
    if (n.t === 'canvas' && n.canvas) targets.push(n);
  });
  if (targets.length !== samples[0]?.length) return targets.length;

  for (let k = 0; k < targets.length; k += 1) {
    const seq = samples.map((frame) => frame[k]).filter(Boolean);
    const ops = seq.map((f) => f.ops);
    // 全部帧一样 = 静态图，不带 frames：多存 N 份同样的数据没有意义。
    const moving = ops.some((o, i) => i > 0 && JSON.stringify(o) !== JSON.stringify(ops[0]));
    if (!moving) {
      targets[k].canvas = { ...targets[k].canvas, ...seq[seq.length - 1] };
      continue;
    }
    targets[k].canvas = {
      ...targets[k].canvas,
      ...seq[seq.length - 1],
      frames: ops,
      fps,
    };
  }
  return targets.length;
}

/** 单条目时保持原来的形状（单节点），多条目才升级成数组 —— 消费方两种都认。 */
function asEntryArray(value) {
  return Array.isArray(value) ? value : [value];
}

/**
 * 导出整个插件的插槽，每个插槽一条记录。
 *
 * 同名 slot 有**多个条目**时（settings.section 的多 tab 是常态），条目按注册
 * 顺序收进数组 —— 以前是"后一条覆盖前一条"，最后一个 tab 之外的全部静默丢失，
 * 而且没有任何日志能看出少了东西。
 *
 * @returns {{plugin: string, slots: Record<string, object|Array<object>>, animating: number, renderErrors: Array<{slot: string, message: string}>, renderErrorCount: number}}
 */
export async function exportSlots(plugin, {
  frames = DEFAULT_FRAMES,
  intervalMs = FRAME_INTERVAL_MS,
  // `fresh` = 这是一次新导出的**第一个**插件。
  //
  // 为什么不是每个插件都清一次：运行期的 `slots` 命令会把所有插件串起来导出，
  // 每次 `resetIds()` 都从 n1 重编号 → 两个插件的节点 id 相撞 →
  // `handlers` 里 `n1:onClick` 被后一个插件覆盖，点 A 插件却调用 B 插件的
  // 处理器。这是既有实现里就存在的问题，事件回传把它变成了可见错误。
  // 现在 id 在一次导出内全局唯一：`fresh` 时才重置计数、清 handler、丢旧根。
  fresh = true,
  // 诊断模式：把**全部**错误（不是前 10 条）连同条目序号 / 节点 id 一起回给
  // 调用方。构建期扫描（tools/scan-plugins.mjs --errors）用它逐条对；
  // 运行期 `slots` 命令不传，回包形状与体积保持原样 —— 这个数组只进日志，
  // 不进 assets/slots.json。
  fullErrors = false,
} = {}) {
  if (fresh) {
    resetIds();
    // 上一代的 handler 与渲染根必须一起丢掉：handler 表里留着的是上一次导出的
    // 组件闭包，id 会因为 resetIds 从 n1 重新编号从而**指向另一个节点** ——
    // 一次点击派发到错误的组件上，是本轮最隐蔽的一类错。
    disposeLiveRoots();
    clearHandlers();
    // 网页视图登记表同样是一代一份：里面的元素与节点都属于上一代根。
    clearViews();
  }
  const bundle = { plugin: plugin.id, slots: {} };
  const renderErrors = [];
  // 跳过（不渲染）的条目：不是"吃掉错误"，是**这些组件对空输入没有分支**，
  // 见 slot-contract 的 ENTRY_SKIPS。数量与原因要一起回给调用方，
  // 否则"错误少了"没法区分是修好了还是藏起来了。
  const skippedEntries = [];
  let animating = 0;

  // 渲染这个插件的全部条目都在它自己的影子 DOM 环境里跑（提升 → 渲染 → 还原）。
  // 组件 render 里读 document（焦点管理、平台探测、dismiss 监听）因此拿到的是
  // 加载期同一个文档，而不是 TypeError。
  //
  // 外面再套一层归因窗口：插件的定时器 / rAF / Promise 回调跑在导出之后
  // （Toast 的自动消失、`setTimeout(0)` 里的 setState），它们抛的错在窗口外就是
  // 一次 uncaughtException —— 设备上等于 libnode 直接退出。窗口里的错误归到
  // 这个插件名下（`slot: 'async'`），窗口外的照旧抛给调用方。
  const asyncErrors = [];
  return await withCrashGuard({
    label: plugin.id,
    // 目录里必须带上 primitives：插件的 Toast / Disclosure 定时器跑在
    // `@deepseek-ai/dsh-client-ui-primitives` 里，栈上只有那个路径，
    // 只给插件自己的目录会归因失败 → 窗口关闭时重抛 → 进程死。
    dirs: [plugin.id, PRIMITIVES_DIR],
    errors: asyncErrors,
    stage: 'render',
  }, () => withHostEnvironment(plugin.env ?? null, async () => {
    // 一份 props 给所有条目：hook 的快照必须是稳定引用（每次新建对象会让
    // useSyncExternalStore 一类调用无限重渲染），所以每份只造一次。
    const props = createSlotProps({
      ctx: plugin.ctx ?? null,
      services: plugin.serviceTable ?? null,
      slots: plugin.slots ?? null,
      extra: { sessionId: 'dev' },
    });

    for (const name of plugin.slots.names()) {
      const entries = plugin.slots.list(name);
      for (let i = 0; i < entries.length; i += 1) {
        // `select` 是"这个条目认不认领这次渲染"的闸（见 slot-contract 的
        // selectEntry）。不执行它，approval / user-questions 会把"没有待审批
        // 请求"的状态渲染成一张 `props.matched === undefined` 的卡，第一句就
        // TypeError。跳过 = 上游行为，也 = 这个座位上确实没有东西。
        const picked = selectEntry(entries[i]);
        if (picked.declared && picked.matched == null) continue;
        // 没有空态分支的条目：跳过，并记账（原因见 ENTRY_SKIPS）。
        const skip = skipReasonOf(name, entries[i]);
        if (skip !== null) {
          skippedEntries.push({ slot: name, index: i, key: entries[i]?.meta?.key ?? null, reason: skip });
          continue;
        }
        // 每条 entry 的 props 都不一样：持有方字段的空态 + 它自己声明的 inject()
        // 都要并进去（见 host/slot-contract.mjs）。以前这里只传了共享的那一份，
        // 于是凡是"从 props 读 turn / node / entries"的组件一律抛在 render 里。
        const entryProps = propsForEntry(props, name, entries[i], picked.declared ? { matched: picked.matched } : {});
        // 插件把自己的控制器交了出来（`inject()` 的返回值）：结构桥要登记
        // `viewportId → tabId`，网页视图的导航回传才能把地址喂回插件自己的历史。
        // 不是浏览器条目时这里是 null，没有任何副作用。
        attachViewControllerBridge(entryProps);
        // 这条 entry 从哪一条错误开始：渲染完把节点 id 回填给它们（见下）。
        const errStart = renderErrors.length;
        const { ir, samples, root, container } = await renderEntry(entries[i], entryProps, {
          frames, intervalMs, slot: name, index: i, errors: renderErrors,
        });
      // 留着这一代的根：`onInput` / `onDrop` 要派发到同一个组件实例上，
      // 才能保住用户已经输入的内容与插件内部的 setState。
      // env 一并记下：事件派发时要在同一个影子 DOM 环境里跑处理器。
      if (liveEntries.length < MAX_LIVE_ROOTS) {
        // `Component` / `props` 一起留着：事件处理器可以要求"重读一遍插件状态"
        // （见 dispatchSlotEvent 的 refresh），那就得能对同一个实例再 render 一次。
        liveEntries.push({
          name, index: i, rules: plugin.rules || [], root, container, env: plugin.env ?? null,
          Component: entries[i].Component, props: entryProps,
        });
      }
      // 量几何 → 编译 CSS。顺序是硬的：外挂节点（iframe / canvas）的 `__rect`
      // 必须在插件再读之前就已经盖好，而 `compileIR` 只读序列化后的树。
      const styled = styleWithGeometry(container.children.filter(Boolean), ir, plugin.rules);
      // 错误 → 节点 id。render 抛错时那条 entry 的子树可能整块缺失，此时 IR
      // 根节点的 id 就是它在界面上的身份（没有子树就是 'root' 兜底容器）。
      // 诊断表靠这一列把「哪条 entry 坏了」和「界面上哪块空着」对上。
      const entryNodeId = styled?.id ?? null;
      for (let k = errStart; k < renderErrors.length; k += 1) {
        if (renderErrors[k].nodeId === undefined) renderErrors[k].nodeId = entryNodeId;
      }
      if (samples.length) {
        const budget = Math.floor(MAX_TOTAL_OPS / Math.max(1, samples[0].reduce((a, f) => a + (f.ops?.length || 0), 0)));
        const use = Math.min(samples.length, Math.max(2, budget));
        const n = attachFrames(styled, samples.slice(0, use), Math.round(1000 / intervalMs));
        if (use < samples.length) {
          // 记账：调用方（regress / 打包日志）能看出这张图被降过帧。
          styled.__framesDropped = samples.length - use;
        }
        if (n > 0 && samples[0].some((f) => (f.ops || []).length)) animating += 1;
      }
      const existing = bundle.slots[name];
      bundle.slots[name] = existing === undefined ? styled : [...asEntryArray(existing), styled];
      }
    }

    // 只回前 10 条：IR 要进 assets/slots.json，一个坏组件能刷出上千条同样的
    // "Element type is invalid"，把真正有用的那条挤掉。总数单独给。
    // `async` 是归因窗口里抓到的异步错误（定时器 / rAF / Promise 回调），
    // 它们不是某一条 entry 的 render 错，但同样属于这个插件。
    for (const e of asyncErrors) {
      renderErrors.push({
        slot: 'async',
        index: -1,
        nodeId: null,
        message: String(e?.message ?? e),
        stack: String(e?.stack ?? ''),
      });
    }
    return {
      ...bundle,
      animating,
      renderErrors: renderErrors.slice(0, 10),
      renderErrorCount: renderErrors.length,
      // 跳过的条目永远回（不是诊断模式专属）：调用方必须能看到"少渲染了哪几条"。
      skipped: skippedEntries,
      skippedCount: skippedEntries.length,
      ...(fullErrors ? { renderErrorDetails: renderErrors } : {}),
    };
  }));
}

export const __test = { collectCanvases, attachFrames, walkIr };
