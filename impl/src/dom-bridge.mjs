// SPDX-License-Identifier: AGPL-3.0-only
//
// 结构桥：插件对 shim DOM 的**命令式写操作** → IR 树。
//
// ── 为什么需要它 ────────────────────────────────────────────────────────────
// 绝大多数插件是声明式的（JSX → reconciler → IR 节点），这条路不需要桥。但有一
// 类视图拿不到 React 节点：它们 `document.createElement('iframe')` 建出元素，再
// `append` 到 `getElementById(viewportId)` 找到的宿主里 ——
// `@deepseek-ai/dsh-client-ui-sidebar-browser` 的 `IframePresentation.render()`
// 就是原型（还有三家插件用同一个套路画 canvas / 内嵌页面）。
//
// 宿主 `#viewportId` 是 React 渲染出来的 `div`，只存在于 IR 树里；shim document
// 里没有它。于是 `getElementById` 返回 null → 插件抛 "viewport is not mounted"
// → 整块面板空白。桥解决的正是这一处断点：
//
//   1. `getElementById` 在 shim 树里找不到时，到**当前渲染中的 IR 树**里按
//      `props.id` 找同一个节点（`findIrNodeById`）；
//   2. 找到后给它装上结构门面（`attachStructuralBridge`）：`append` /
//      `appendChild` / `insertBefore` / `removeChild` 不再是 refdom 里那套
//      "接受并丢弃"，而是真的把 shim 节点转成 IR 节点塞进 `children`；
//   3. 序列化（`ir.mjs` 的 `serialize`）照旧只读 `children`，所以外挂节点
//      与 React 自己渲染的节点走**同一条**出口 —— 包括 `iframe` → `t:'webview'`
//      的开关判定，因此"关掉网页视图插件就只有占位"这条硬约束不在这里破例。
//
// ── 边界（刻意不做） ────────────────────────────────────────────────────────
// * **单向**：IR 是从 React props 重建的，反写（IR → shim）没有意义。写回
//   shim 元素本身的属性（`el.src = x` 之后又改）不会回流到 IR —— 插件里
//   `IframePresentation` 每次导航都**重建**元素，所以这个缺口不咬人；真要补，
//   得给每个元素挂 MutationObserver 级别的双向同步，代价远大于收益。
// * **不接管布局**（在**读取时**）：外挂节点的几何不是现算的 —— 导出阶段会跑
//   一次布局（`stampMeasuredRects`），结果存在节点的 `__rect` 上；
//   `getBoundingClientRect()` 读的是那一份。所以插件在循环里读几何不会触发
//   布局，代价是"第一次读永远是 0"（与真浏览器一致：还没回流）。
// * **不接管输入事件**：`addEventListener('click')` 一类仍是空实现（IR 的事件
//   回传走 `onClick`/`onSubmit` 那套 eventId）。唯一的例外是 `<iframe>` 的
//   `load`：它由**原生 WebView 的导航事件**驱动（见下面的「网页视图回传」），
//   因为影子文档里不存在"页面加载完成"这件事，只能由真载体补上。
//
// ── 网页视图回传（0.1.41）────────────────────────────────────────────────
// `sidebar-browser` 的 `IframePresentation` 把 iframe 建出来之后，页内导航
// （点链接、pushState）只发生在原生 WebView 里。插件对此一无所知：
//   * 它读 `load` 事件 —— 挂在 iframe 元素上的 `addEventListener('load')`；
//   * 它的 `canGoBack/canGoForward` **不读元素字段**，而是
//     `BrowserNavigation.canGoBack(state)`（插件自己的 store：`entries`/`index`
//     与 `navigation.status`）。所以宿主**没有**任何合法方式直接写这两个布尔 ——
//     唯一能做的就是把"页面到了某个地址"这件事喂回它自己的 `loadUrl`。
//
// 于是回传分两段，顺序固定：
//   1. 在 iframe 元素上派发 `load`（插件据此把 loading 翻成 known）；
//   2. 调插件自己的控制器 `loadUrl(tabId, url)`（它据此把地址记进 entries，
//      `canGoBack` 因此自己变成 true，地址栏也跟着重渲染）。
// 两段都走插件已有的接口，宿主不持有任何平行的导航状态。
//
// ── 反向：返回键（0.1.42）────────────────────────────────────────────────
// 回传是"观察 → 喂回插件"，返回键是反方向：「用户要后退」这个意图只有插件能正确
// 落实（它持有 entries/index）。所以宿主把意图转给插件的 `goBack(tabId)`，由它
// 改完自己的历史、重建 iframe，再由 IR 驱动原生 WebView —— 见 `requestViewBack`。
// 没有控制器时才退回原生 `webView.goBack()`（那条路没有状态可对齐，也不会有）。
import { createNode, createText } from './ir.mjs';
import { toDomRect, ZERO_RECT } from './measure.mjs';

/**
 * 渲染作用域栈。每一层是"这次渲染的 IR 根列表"（React 容器的 children 数组，
 * **同一个引用**：commit 阶段往里 push，布局 effect 触发时已经填好了）。
 *
 * 为什么是栈而不是一个全局变量：`exportSlots` 按条目顺序串行渲染，嵌套渲染
 * （插件在自己的 effect 里再渲染一棵树）也要能正确回到外层。
 */
const scopes = [];

/**
 * 打开一层渲染作用域。
 *
 * @param {Array<object>} roots IR 根节点数组（作为**引用**保存，允许之后填充）
 * @returns {object} 句柄，传给 `closeIrScope`
 */
export function openIrScope(roots) {
  const scope = { roots: Array.isArray(roots) ? roots : [] };
  scopes.push(scope);
  return scope;
}

/** 关闭一层作用域。句柄不在栈里（已关闭过）时静默返回。 */
export function closeIrScope(scope) {
  const i = scopes.lastIndexOf(scope);
  if (i !== -1) scopes.splice(i, 1);
}

/** 当前有没有渲染作用域（诊断用：`slots` 导出时应当为 true）。 */
export const irScopeDepth = () => scopes.length;

/**
 * 在**当前渲染中的 IR 树**里按 `props.id` 找一个元素节点。
 *
 * 只看 `props.id`：那正是插件的 `id={viewportId}` 落到 IR 上的位置（序列化时
 * 才变成 `domId`）。找不到返回 null —— 与 shim 树里的 `getElementById` 语义
 * 一致，不抛错。
 *
 * @param {string} id 元素 id
 * @returns {object|null}
 */
export function findIrNodeById(id) {
  if (id === undefined || id === null || !scopes.length) return null;
  const target = String(id);
  for (let s = scopes.length - 1; s >= 0; s -= 1) {
    const queue = [...scopes[s].roots];
    while (queue.length) {
      const node = queue.shift();
      if (!node || node.type === '#text') continue;
      if (node.props && node.props.id !== undefined && String(node.props.id) === target) return node;
      for (const child of node.children || []) queue.push(child);
    }
  }
  return null;
}

/** 从 shim 元素上取"能进 IR 的 props"。 */
function propsOfElement(el) {
  const props = {};
  for (const name of el.getAttributeNames()) {
    // `class` → className：serialize 读的是 React 的拼法。
    if (name === 'class') props.className = el.getAttribute(name);
    else props[name] = el.getAttribute(name);
  }
  // 有些属性插件是**按 property 写**的（`element.referrerPolicy = '…'`），
  // shadow DOM 里只会留在对象上，不会落到 attribute。逐个补进 props，
  // 否则序列化出来的节点比插件以为的少几个字段。
  for (const key of ['src', 'title', 'href', 'alt', 'placeholder', 'type', 'name', 'value', 'referrerPolicy']) {
    const value = el[key];
    if (typeof value === 'string' && value !== '' && props[key] === undefined) props[key] = value;
  }
  // `el.style.width = '100%'` 写在 CSSStyleDeclaration 上，不是 attribute；
  // `serialize` 只认 `props.style` 对象，所以在这里转一次。
  const cssText = el.style && typeof el.style.cssText === 'string' ? el.style.cssText : '';
  if (cssText) {
    const style = {};
    for (const part of cssText.split(';')) {
      const i = part.indexOf(':');
      if (i <= 0) continue;
      const key = part.slice(0, i).trim();
      const value = part.slice(i + 1).trim();
      if (key) style[key] = value;
    }
    if (Object.keys(style).length) props.style = style;
  }
  if (el.localName === 'input' || el.localName === 'textarea') {
    if (typeof el.value === 'string') props.value = el.value;
    if (el.checked) props.checked = true;
  }
  return props;
}

/**
 * 把一个 shim 节点转成 IR 节点（深拷贝语义：整棵子树一起转）。
 *
 * 只认 DOM 面（`localName` / `getAttributeNames` / `childNodes` / `nodeType`），
 * 所以对 `DshElement`、DOMParser 产出的节点、以及任何形状相近的实现都成立。
 *
 * @param {object} el shim 节点
 * @returns {object|null} IR 节点；注释节点返回 null
 */
export function domElementToIr(el) {
  if (!el || typeof el !== 'object') return null;
  if (el.nodeType === 3) return createText(el.data ?? '');
  if (el.nodeType !== 1) return null;
  const node = createNode(el.localName, propsOfElement(el));
  for (const child of [...(el.childNodes || [])]) {
    const ir = domElementToIr(child);
    if (ir) node.children.push(ir);
  }
  return node;
}

// ---------------------------------------------------------------------------
// 网页视图（`t:'webview'`）：事件回传 + 几何
// ---------------------------------------------------------------------------

/**
 * 活着的网页视图：`viewId -> { el, ir, host, binding }`。
 *
 * `viewId` 的构成是 `<宿主节点 id>/<在宿主里的序号>` —— **不是** iframe 自己的
 * 节点 id。理由是插件每次导航都会 `element.remove()` 再 `createElement` 一个新的
 * iframe（见 `IframePresentation.render`），iframe 的节点 id 每次都变；而宿主
 * `<div id={viewportId}>` 是 React 渲染的，跨导航稳定。原生侧的 PlatformView 要
 * 用这个 id 当 key 才能"换地址但不换 WebView"（换 key = 新建实例 = 页面重载、
 * 滚动位置与登录态全丢）。
 */
const views = new Map();

/** 挂载中的视口：`viewportId(domId) -> { tabId, api }`。见 `attachViewControllerBridge`。 */
const viewports = new Map();

/**
 * **导航代数**：`tabId -> 第几次显式加载请求`。
 *
 * ── 它解决的问题 ────────────────────────────────────────────────────────────
 * 插件点「刷新」时地址不变（`reload()` 用的是当前地址），而宿主下发加载的唯一
 * 判据原本是"IR 里的 url 变了没有"。于是刷新在原生侧完全不可见：WebView 还停在
 * 旧页面上，用户点了没反应。
 *
 * ── 为什么不能"地址没变就下发" ──────────────────────────────────────────────
 * 因为原生 WebView 每次导航都会回传事件（started/finished），宿主再把地址喂回
 * 插件、插件重建 iframe —— 这一圈里地址同样没变。若无条件下发，每次回传都会再
 * 触发一次加载，变成"导航 → 回传 → 再导航"的死循环，还会把插件状态机的
 * `known` 打成 `unknown`（地址栏显示"地址已变更"、前进后退全灰）。
 *
 * ── 判据 ────────────────────────────────────────────────────────────────────
 * 只有**插件自己发起的加载请求**才 +1：
 *   `loadUrl(tabId, url)` / `reload(tabId)` / `goBack(tabId)` / `goForward(tabId)`
 * —— 四个都是 `createBrowserControllers` 交给工具栏的动作，调用点就是"用户按了
 * 那个按钮"或"地址栏回车"。**导航事件回传**走的是宿主自己的 `api.loadUrl`
 * （函数本体，不是这里的包装），所以不计数：那一次加载已经由原生 WebView 完成。
 *
 * 计数按 `tabId` 而不是节点 id：插件每次导航都重建 iframe 元素（节点 id 变），
 * 而 tab 是它自己的稳定键。
 *
 * 这张表**不随 `clearViews()` 清空**：一次导出 = 一代根，代数必须跨代继续涨，
 * 否则「刷新 → 导出 → 再刷新」两代都是 1，Flutter 看到的没变化。只增不清的代价
 * 是每个 tab 一个整数，一个插件最多几十个 tab。
 */
const tabGens = new Map();

/** 诊断/测试用：某个 tab 当前的导航代数。 */
export const viewNavGen = (tabId) => tabGens.get(String(tabId)) ?? 0;

/** 清空代数表（测试用；生产只在进程退出时随进程消失）。 */
export function resetNavGens() {
  tabGens.clear();
}

/**
 * 记一次显式加载请求，返回新的代数。
 *
 * @param {any} tabId 插件自己的 tab 键
 * @returns {number}
 */
function bumpNavGen(tabId) {
  const key = String(tabId);
  const next = (tabGens.get(key) ?? 0) + 1;
  tabGens.set(key, next);
  return next;
}

/** 诊断/测试用：当前登记了几个网页视图、几个视口绑定。 */
export const viewState = () => ({ views: views.size, viewports: viewports.size });

/** 诊断/测试用：拿到某个 viewId 背后的 shim 元素（插件监听的 `load` 就挂在它上面）。 */
export const viewElement = (viewId) => views.get(String(viewId))?.el ?? null;

/**
 * 诊断/测试用：这块视图绑着的**插件 tab 键**。
 *
 * `null` = 没有控制器（别家插件自己建的 iframe）。返回键要靠它区分两条路：
 * 有 tab 就交给插件后退，没有就退回原生 `webView.goBack()`。
 */
export const viewTabId = (viewId) => views.get(String(viewId))?.binding?.tabId ?? null;

/** 清空登记表（每次新导出前调用；旧元素已经随上一代根一起丢掉）。 */
export function clearViews() {
  views.clear();
  viewports.clear();
}

/**
 * 把插件自己的控制器接到结构桥上。
 *
 * 插件的插槽条目用 `inject()` 把 `createBrowserControllers()` 的返回值当 props
 * 交给 `BrowserBody`：`{ mount, loadUrl, goBack, goForward, reload, keyedHooks }`。
 * 那份对象**就是**插件自己的控制器 —— 这里只做三件事，都不造平行状态：
 *
 *   1. 包一层 `mount(request)`，记下 `request.viewportId → request.tabId`
 *      （DOM 身份 → 插件自己的 tab 键）。`mount` 是唯一同时知道这两个值的时刻。
 *   2. 返回一个 `loadUrl(tabId, url)` 的门面，供导航回传把**观察到的地址**记进
 *      插件自己的历史（`BrowserNavigation.entries`）。
 *   3. 包一层四个动作（`loadUrl` / `reload` / `goBack` / `goForward`），每次调用
 *      给这个 tab 的**导航代数** +1（见上面的 `tabGens`）。原函数放在
 *      `__dshOriginal` 上，导航回传用的门面走的就是原函数 —— 所以"回传不算一次
 *      新的加载请求"这条不靠约定，靠调用路径本身。
 *
 * 判据是四个动作同时存在（`mount` / `loadUrl` / `goBack` / `goForward`）：那就是
 * `createBrowserControllers` 返回的门面形状，别的插件的 `inject` 给不出来。少判
 * 一个就会把无关插槽的 `mount` 也包掉；而 `keyedHooks` 判不了 —— 它在这个阶段
 * 已经被 `runInject` 折成 hook 名了（`useBrowserState`），props 上不再有那个键。
 *
 * @param {object} props 一条 entry 最终的 props（会被就地改 `mount` 与四个动作）
 * @returns {{loadUrl: (tabId: any, url: string) => void, goBack: (tabId: any) => void, canGoBack: (tabId: any) => (boolean|null)}|null} 门面；不是浏览器条目时 null
 */
export function attachViewControllerBridge(props) {
  if (!props || typeof props !== 'object') return null;
  const { mount, loadUrl, goBack, goForward, reload } = props;
  if (typeof mount !== 'function' || typeof loadUrl !== 'function') return null;
  if (typeof goBack !== 'function' || typeof goForward !== 'function') return null;
  // 插件自己的导航状态：`keyedHooks.browserState` 在 runInject 里被折成
  // `useBrowserState(key, selector?)`，读法是"key → 快照"，不是订阅。
  //
  // 之所以要它：返回键交给插件后退之前，宿主必须先问一句"它还能退吗"。不能退
  // 还照样调 `goBack`，代价不只是空转 —— 计数包装会照涨一代导航代数，原生侧
  // 看到"地址没变、代数变了"就当成一次重载，于是返回键在第一页变成刷新。
  // 快照形状是 `BrowserControllerState`（`{ frame: BrowserFrameState, … }`），
  // `frame.canGoBack` 就是插件自己那个布尔（`client.js` 的
  // `BrowserNavigation.canGoBack`）。拿不到（不是这家插件 / 读的时候抛）时给
  // null = **不知道**，调用方据此自己决定保守策略。
  const browserState = typeof props.useBrowserState === 'function' ? props.useBrowserState : null;
  // 只暴露 `loadUrl` 一项给导航回传：前进/后退是插件**自己的**事（它的工具栏
  // 按钮直接调自己的 `goBack()`，宿主不参与）。宿主需要的是"记下这个地址"。
  // 这个门面必须绑定**原函数**：导航回传不是一次新的加载请求，不能涨代数。
  //
  // `goBack` 是 0.1.42 加的反向入口（返回键）：它绑的是 **props 上的那个**，
  // 也就是下面被包过的计数版 —— 返回键和用户点工具栏后退是同一件事，应当同样
  // 涨一代（否则"插件以为在 B、原生停在 A"的对不齐场景下，地址没变、代数也没
  // 变，Flutter 侧不会下发加载，WebView 就真的不动）。
  const api = {
    loadUrl: (tabId, url) => loadUrl.call(props, tabId, url),
    goBack: (tabId) => props.goBack.call(props, tabId),
    canGoBack: (tabId) => {
      if (!browserState) return null;
      let snapshot;
      try {
        snapshot = browserState(tabId);
      } catch {
        return null;
      }
      const frame = snapshot && typeof snapshot === 'object' ? (snapshot.frame ?? snapshot) : null;
      return typeof frame?.canGoBack === 'boolean' ? frame.canGoBack : null;
    },
  };
  props.mount = function bridgedMount(request) {
    if (request && typeof request === 'object' && request.viewportId != null && request.tabId != null) {
      viewports.set(String(request.viewportId), { tabId: request.tabId, api });
    }
    return mount.call(props, request);
  };
  // 四个动作都收 tabId 作第一个参数（`reload(tab.id)` / `loadUrl(tab.id, draft)`），
  // 所以包装只需看第一个参数。已经包过的不再包（props 可能被复用），否则一次点击
  // 会涨两代 —— Flutter 那边就是两次加载。
  for (const [name, fn] of [['loadUrl', loadUrl], ['reload', reload], ['goBack', goBack], ['goForward', goForward]]) {
    if (typeof fn !== 'function' || fn.__dshCountsLoad === true) continue;
    const wrapped = function countedAction(...args) {
      if (args.length > 0 && args[0] != null) bumpNavGen(args[0]);
      return fn.apply(this, args);
    };
    wrapped.__dshCountsLoad = true;
    wrapped.__dshOriginal = fn.__dshOriginal ?? fn;
    props[name] = wrapped;
  }
  return api;
}

/** 节点的几何：读最近一次布局结果；还没量过就是零矩形（不触发布局）。 */
const rectOfIr = (node) => (node && node.__measured && node.__rect ? toDomRect(node.__rect) : { ...ZERO_RECT });

/**
 * 反向命令：把「返回」交给插件自己的后退。
 *
 * ── 为什么不能直接 `webView.goBack()` ──────────────────────────────────────
 * 原生 WebView 的历史是**它自己**的；插件的 `BrowserNavigation.entries/index`
 * 是另一份。返回键只动前者的话，插件不知道页面已经回去过，于是它收到导航回传
 * 时按"用户又去了一个新地址"处理 —— `loadUrl` 往 entries 末尾追加一项。
 * 走过的痕迹：历史 [A,B] 上按返回 → WebView 到 A，插件把 A 又记一遍 →
 * entries 变成 [A,B,A]、index 2。退回一次，历史反而长了一截，再退就退不回去了。
 *
 * 所以正确的顺序是**插件先动**：这里调插件自己的 `goBack(tabId)`（与用户点
 * 工具栏后退完全同一条路径），它把 index 减一、重建 iframe（新 src = 上一页），
 * 重新导出的 IR 里 `url` 与 `navGen` 因此变化；Flutter 侧据此下发 `navigate`，
 * 原生侧再按"这一页正好是历史里的前一项"走 `goBack()`。全程只有一份导航状态。
 *
 * ── 返回值 ────────────────────────────────────────────────────────────────
 * 不用异常表达"没接住"：调用方（桥的命令）要把结论原样回给界面，而"没有控制器"
 * 是**正常分支**（别家插件自己 createElement('iframe')、或只有 iframe 没有控制
 * 器），不是错误。`code` 的取值约定：
 *
 * | code | 含义 | 调用方该做什么 |
 * |---|---|---|
 * | `at-start` | 插件在历史第一页，退不了 | 不要再动 WebView（它可能停在别处），把这次返回交回 Flutter |
 * | `no-controller` | 这块视图没有控制器（别家插件 / 只有 iframe） | 退回原生 `webView.goBack()` |
 * | `no-view` | 这个 viewId 不在登记表里（IR 与登记表不是一代） | 同上（原生后退） |
 * | `plugin-threw` | 插件的 goBack 抛错 | 同上（原生后退），错误写进日志 |
 *
 * @param {string} viewId IR 里的 `viewId`（`<宿主节点 id>/<序号>`）
 * @returns {{ok: boolean, code?: string, viewId: string, tabId?: any, hostId?: (string|null), message?: string}}
 */
export function requestViewBack(viewId) {
  const key = String(viewId ?? '');
  if (!key) return { ok: false, code: 'no-view', viewId: key };
  const entry = views.get(key);
  if (!entry) return { ok: false, code: 'no-view', viewId: key };
  const binding = entry.binding;
  const tabId = binding?.tabId;
  const api = binding?.api;
  if (tabId == null || !api || typeof api.goBack !== 'function') {
    return { ok: false, code: 'no-controller', viewId: key };
  }
  // 插件自己说不能退：**不要**调。计数包装会涨一代代数，原生侧会把"地址没变、
  // 代数变了"当成一次重载 —— 返回键在第一页就变成了刷新。
  const can = typeof api.canGoBack === 'function' ? api.canGoBack(tabId) : null;
  if (can === false) return { ok: false, code: 'at-start', viewId: key, tabId };
  try {
    api.goBack(tabId);
  } catch (e) {
    return {
      ok: false,
      code: 'plugin-threw',
      viewId: key,
      tabId,
      message: String(e?.message ?? e),
    };
  }
  return { ok: true, viewId: key, tabId, hostId: entry.host?.id ?? null };
}

/**
 * 地址归一化：用来判断"还是不是同一个页面"。
 *
 * 只做**字符串层面**的归一（相对地址按回环基准补全、去掉末尾裸斜杠），不做
 * 语义等价判断（`?a=1` 与 `?a=1#x` 在浏览器里是两次导航，这里也当两次）。
 * 归一失败（畸形串）返回 null —— 调用方据此放弃比对，而不是把两个坏值当相等。
 */
function absoluteUrl(raw) {
  if (typeof raw !== 'string' || raw.trim() === '') return null;
  try {
    const u = new URL(raw.trim(), 'https://local.invalid');
    return u.href;
  } catch {
    return null;
  }
}

/**
 * 把一次布局的结果盖到 `__fromDom` 子树上（以及它的祖先链）。
 *
 * 为什么只盖这一片：React 渲染出来的节点本来就有布局（原生侧算），它们的
 * `getBoundingClientRect` 走测量总线（`refdom` 那条路）；整棵树都盖会让两套
 * 坐标混在一起。但祖先链必须一起盖 —— 插件问"我 append 进去的那块 iframe 在
 * 多大的容器里"时问的是**宿主元素**（`getElementById(viewportId)` 拿到的那个
 * React 节点），它自己的 `__rect` 没有就是 0，于是容器尺寸永远读不出来。
 *
 * @param {Array<object>} roots IR 根节点（`React 容器的 children`）
 * @param {object} rects `{ [nodeId]: {x,y,width,height} }`
 * @returns {number} 盖了多少个节点（诊断用）
 */
export function stampMeasuredRects(roots, rects) {
  if (!rects || typeof rects !== 'object') return 0;
  let n = 0;
  const stamp = (node) => {
    const r = rects[node.id] ?? null;
    try {
      Object.defineProperty(node, '__rect', { value: r, configurable: true, writable: true });
      Object.defineProperty(node, '__measured', { value: !!r, configurable: true, writable: true });
    } catch { /* 冻结节点：保持零矩形 */ }
    if (r) n += 1;
  };
  /** @returns {boolean} 这棵子树里有没有外挂节点 */
  const walk = (node) => {
    if (!node || typeof node !== 'object' || node.type === '#text') return false;
    const detached = node.__fromDom === true;
    let below = false;
    for (const child of node.children || []) {
      if (walk(child)) below = true;
    }
    if (detached || below) {
      stamp(node);
      return true;
    }
    return false;
  };
  for (const root of roots || []) walk(root);
  return n;
}

/** 一棵 IR 子树里有没有外挂节点（没有就不必为它跑布局，省掉每次导出的开销）。 */
export function hasDetachedNodes(roots) {
  const walk = (node) => {
    if (!node || typeof node !== 'object') return false;
    if (node.__fromDom === true) return true;
    for (const child of node.children || []) if (walk(child)) return true;
    return false;
  };
  return (roots || []).some(walk);
}

/**
 * 把一个刚被认领的 `<iframe>` 登记成"网页视图"，并给它挂上事件位。
 *
 * `on:{ load, navigate }` 的 eventId 都以**宿主**节点 id 为前缀，原因同上
 * （iframe 的 id 每次导航都变）：`dispatchSlotEvent` 靠前缀反查"哪一条 slot 该
 * 重渲染"，前缀跟着 iframe 变就永远查不到，回传后的 IR 也就推不回去。
 */
function bindView(el, ir, host, index) {
  const viewId = `${host.id}/${index}`;
  const define = (target, name, value) => {
    try { Object.defineProperty(target, name, { value, configurable: true, writable: true }); } catch { /* 冻结节点 */ }
  };
  define(ir, '__viewId', viewId);
  // 几何的初始态：**没量过**。导出阶段会把真值盖上（见 `stampMeasuredRects`）；
  // 在那之前读几何必须回 0，而且要说得出"这是没量过，不是量出来是 0"
  // —— `__measured` 就是那个区分。
  define(ir, '__rect', null);
  define(ir, '__measured', false);
  const viewportId = host.props?.id ?? host.props?.domId ?? null;
  const binding = viewportId == null ? null : viewports.get(String(viewportId)) ?? null;
  // 导航代数：这个 tab 到目前为止发起过几次显式加载请求（刷新 / 换地址 / 前进后退）。
  // 没有控制器（别家插件自己建 iframe）时恒为 0 —— 那种情况下宿主没有"重载"
  // 这个概念可用，地址不变就真的什么都不该做。
  define(ir, '__navGen', binding?.tabId == null ? 0 : (tabGens.get(String(binding.tabId)) ?? 0));
  // 插件当前**以为自己**在哪个地址（= 它建这个 iframe 时给的 src）。
  // 回传时拿来比对，决定"要不要喂回去"。
  let lastKnownUrl = absoluteUrl(el.src);
  const onNav = () => (event) => {
    const url = typeof event?.url === 'string' ? event.url : '';
    const next = absoluteUrl(url);
    const changed = next !== null && next !== lastKnownUrl;
    // ── 为什么地址没变就什么都不做 ──────────────────────────────────────────
    // 插件的状态机对"同一份文档又来一次 load"是有明确语义的：
    //   `frameLoaded(rev)`：loading → known，**known → unknown**（`client.js:781`）。
    // 第二次 load 的意思是"这个 iframe 自己跳走了，我们读不到新地址了"，于是
    // 它把 `address` 降级成 unknown、`canGoBack/Forward` 全部退回 false、地址栏
    // 显示"地址已变更"。所以对"WebView 刚加载完插件自己请求的那个地址"再补一次
    // load，等于亲手把刚拿到的状态打成未知。
    //
    // 结果：**只有地址真的变了**才动手，而且动的是插件自己的 `loadUrl` ——
    // 它会重建 iframe（新 revision），新元素在 `adopt` 时拿到那一次 load，
    // 状态机于是 loading → known。一次导航恰好一次 load，不重复也不遗漏。
    //
    // 导出侧在派发完之后会强制重渲染这条 entry（宿主的 `useX(key)` 只读快照、
    // 不订阅），所以这里只负责把状态推进到位，不用自己通知界面。
    if (!changed) return;
    lastKnownUrl = next;
    if (binding) {
      try { binding.api.loadUrl(binding.tabId, url); } catch { /* 插件自己的地址校验 */ }
      return;
    }
    // 没有控制器（别家插件自己建 iframe、自己挂 load 监听）：把"加载完了"
    // 补给它。这时没有状态机可打扰，派发是唯一能做的事。
    fireLoad(el);
  };
  define(ir, '__viewEvents', {
    load: { eventId: `${host.id}:onViewLoad`, fn: onNav() },
    navigate: { eventId: `${host.id}:onViewNavigate`, fn: onNav() },
  });
  // shim 元素的几何 = 它对应的 IR 节点的几何。插件读的是元素
  // （`element.getBoundingClientRect()`），不是节点。
  define(el, '__rect', () => rectOfIr(ir));
  views.set(viewId, { el, ir, host, binding });
}

/**
 * 给一个 IR 节点装上"能接住命令式结构写操作"的门面。
 * refdom 给 IR 节点的 `append` / `insertBefore` 是**接受并丢弃**（那对 ref 树是
 * 对的：ref 树是 React 每帧重建的只读视图）。但被 `getElementById` 认领的
 * 宿主节点不同：插件把它当成真实容器用，丢弃写入就等于什么都没发生。
 *
 * 幂等：同一个节点重复调用只装一次。
 *
 * @param {object} node IR 节点（React 渲染出来的那个）
 * @returns {object} 同一个节点
 */
export function attachStructuralBridge(node) {
  if (!node || node.__domBridge === true) return node;
  const define = (name, value) => {
    try { Object.defineProperty(node, name, { value, configurable: true, writable: true }); } catch { /* 冻结节点：保持原样 */ }
  };
  Object.defineProperty(node, '__domBridge', { value: true, configurable: true });
  // `__irNode`：双向映射里"shim 侧 → IR 侧"的那一半。这里是自引用（宿主本身就是
  // IR 节点），真正的 shim 元素在 append 时拿到自己那份（见 `adopt` 里的
  // `el.__irNode`），插件与测试都能顺着它走。
  Object.defineProperty(node, '__irNode', { value: node, configurable: true });

  /**
   * 把 `el` 认领进这棵 IR 树：转节点、挂父链、按位置插入。
   *
   * @param {object|string} el shim 节点
   * @param {number|null} at 插入下标；null = 追加到末尾
   */
  const adopt = (el, at) => {
    if (!el || typeof el !== 'object') return el;
    if (el.nodeType === 11) {                       // DocumentFragment：摊平
      for (const child of [...el.childNodes]) adopt(child, at);
      return el;
    }
    // 已在别处挂着就先摘下来：DOM 的 appendChild 是移动语义。
    if (el.parentNode && typeof el.parentNode.removeChild === 'function') el.parentNode.removeChild(el);
    const ir = domElementToIr(el);
    if (!ir) return el;
    // 双向映射的另一半：shim 节点 → IR 节点。文本节点也要挂（`removeChild` 靠它
    // 反查），只是没有 `__fromDom` 之外的额外语义。
    Object.defineProperty(el, '__irNode', { value: ir, configurable: true });
    Object.defineProperty(ir, '__fromDom', { value: true, configurable: true });
    el.parentNode = node;                            // DOM 形状的父链（插件的 `.remove()` 靠它）
    try { Object.defineProperty(ir, '__parent', { value: node, configurable: true, writable: true }); } catch { /* 只读实现 */ }
    const index = at === null || at === undefined || at < 0 ? node.children.length : Math.min(at, node.children.length);
    node.children.splice(index, 0, ir);
    if (el.localName === 'iframe') {
      // 先登记（`on` 事件位 + 几何 + 控制器绑定），再补发那一次 load：插件的
      // `load` 处理器里可能立刻读 `canGoBack`，登记晚一步就读到旧的一格。
      bindView(el, ir, node, index);
      fireLoad(el);
    }
    return el;
  };

  const detach = (el) => {
    const ir = el && el.__irNode;
    if (ir) {
      const i = node.children.indexOf(ir);
      if (i !== -1) node.children.splice(i, 1);
      // 登记表里那一格也要摘掉：插件每次导航都重建 iframe，留着旧元素就是
      // 一个指向已卸载节点的引用（真机上是几十 KB 的泄漏，也会让
      // `viewState()` 的数字越跑越大）。用节点自己的 `__viewId` 而不是重算
      // 序号：摘掉之后后面的序号会前移，重算就对不上了。
      if (el.localName === 'iframe' && ir.__viewId) views.delete(String(ir.__viewId));
    }
    if (el && typeof el === 'object') el.parentNode = null;
    return el;
  };

  const textOf = (value) => {
    const doc = node.ownerDocument;
    return doc && typeof doc.createTextNode === 'function' ? doc.createTextNode(value) : value;
  };

  define('appendChild', (el) => adopt(el, null));
  define('insertBefore', (el, ref) => {
    const anchor = ref && ref.__irNode ? node.children.indexOf(ref.__irNode) : -1;
    return adopt(el, anchor === -1 ? null : anchor);
  });
  define('removeChild', (el) => detach(el));
  define('append', (...nodes) => {
    for (const el of nodes) adopt(typeof el === 'string' ? textOf(el) : el, null);
  });
  define('prepend', (...nodes) => {
    // 同一个下标反复插 = 逆序，所以倒着走一遍。
    for (let i = nodes.length - 1; i >= 0; i -= 1) {
      adopt(typeof nodes[i] === 'string' ? textOf(nodes[i]) : nodes[i], 0);
    }
  });
  define('replaceChildren', (...nodes) => {
    for (const child of [...node.children]) {
      if (child && child.__fromDom) node.children.splice(node.children.indexOf(child), 1);
    }
    for (const el of nodes) adopt(typeof el === 'string' ? textOf(el) : el, null);
  });

  return node;
}

/**
 * 给刚被认领的 `<iframe>` 派发一次 `load`。
 *
 * 影子文档没有资源加载（没有网络栈、没有浏览上下文），所以真浏览器在页面加载
 * 完会发的这个事件永远不会自己到。不派发的后果很具体：sidebar-browser 的
 * `IframePresentation` 在 `load` 里才把导航状态从 `loading` 翻成 `loaded`，
 * 面板于是永远压着一块 `position:absolute;inset:0` 的"正在打开…"遮罩 ——
 * 而底下那块 WebView 其实已经把页面画出来了。
 *
 * 语义与 `document.fonts.dispatch()` 一致（见 dom.mjs）：宿主代替一个不存在的
 * 排版/加载引擎，把"页面已就位"这一次状态迁移补上。真实内容由原生 WebView 加载
 * （见 renderer.dart 的 `_webview`），这里补的只是**时机**。
 */
function fireLoad(el) {
  if (typeof el.dispatchEvent !== 'function') return;
  // 不 import dom.mjs 的 DshEvent：dom.mjs 反过来 import 本模块，构造一个循环。
  // dispatchEvent 只读这几个字段（见 dom.mjs 的 `dispatchEvent`）。
  const event = {
    type: 'load', bubbles: false, cancelable: false, composed: false,
    defaultPrevented: false, target: el, currentTarget: null,
    timeStamp: Date.now(), _stop: false, _stopNow: false,
  };
  try { el.dispatchEvent(event); } catch { /* 插件的 load 处理器抛错不影响宿主 */ }
}
