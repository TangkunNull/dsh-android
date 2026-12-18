// The host side of the plugin contract: window.__ModuleLoader__ + require table.
// A plugin's client half is a plain script that calls load({id, factory}); the
// only thing that makes it "web" is what require() hands back.
import vm from 'node:vm';
import { join } from 'node:path';
import { existsSync, readFileSync } from 'node:fs';
import * as React from 'react';
import { createRequire } from 'node:module';
import { createDom, MutationObserver, ResizeObserver, IntersectionObserver, DshEvent, DshElement, DshDOMParser } from './dom.mjs';
import { createMeasurementBus, setActiveBus } from './measure.mjs';
import { hostModule, hostModuleNames } from './host/index.mjs';

const nodeRequire = createRequire(import.meta.url);

const STUB = Symbol('dsh.stub');

/** Unknown @deepseek-ai/dsh-client-* packages become inert stubs: the plugin
 *  renders (worse) instead of crashing. Known packages resolve to the real
 *  native implementations in host/. */
function stubModule(name) {
  const target = function Noop() { return null; };
  const handler = {
    get(_t, prop) {
      if (prop === STUB) return true;
      if (prop === '__esModule') return false;
      if (prop === 'then') return undefined;
      if (typeof prop === 'symbol') return undefined;
      if (prop === 'default') return target;
      return target;
    },
    apply() { return null; },
  };
  return new Proxy(target, handler);
}

/** `var(--dsw-x)` or `rgba()` inside a runtime style write: resolve absolute
 *  colours so geometry-only readers (canvas, charts) get something usable. */
const THEME = {
  '--dsw-alias-label-primary': '#111827',
  '--dsw-alias-label-secondary': '#6b7280',
  '--dsw-alias-brand-primary': '#3b82f6',
  '--dsw-alias-surface-1': '#ffffff',
  '--dsw-alias-border-primary': '#e5e7eb',
};

function makeWindow({ dom, bus, loader, fetchImpl = null }) {
  const listeners = new Map();
  const win = {
    __ModuleLoader__: loader,
    document: dom,
    name: 'dsh-native',
    isSecureContext: true,
    devicePixelRatio: bus.viewport.dpr,
    innerWidth: bus.viewport.width,
    innerHeight: bus.viewport.height,
    outerWidth: bus.viewport.width,
    outerHeight: bus.viewport.height,
    scrollX: 0,
    scrollY: 0,
    pageXOffset: 0,
    pageYOffset: 0,
    screen: { width: bus.viewport.width, height: bus.viewport.height, availWidth: bus.viewport.width, availHeight: bus.viewport.height, orientation: { type: 'portrait-primary', angle: 0 } },
    visualViewport: { width: bus.viewport.width, height: bus.viewport.height, scale: 1, offsetTop: 0, offsetLeft: 0, addEventListener() {}, removeEventListener() {} },
    history: { length: 1, state: null, pushState() {}, replaceState() {}, back() {}, forward() {}, go() {} },
    location: { href: 'dsh://local/', origin: 'dsh://local', protocol: 'dsh:', host: 'local', hostname: 'local', pathname: '/', search: '', hash: '', reload() {}, assign() {}, replace() {} },
    navigator: {
      language: 'zh-CN', languages: ['zh-CN', 'en'], userAgent: 'dsh-native/1.0 (Android)',
      platform: 'Linux arm64', maxTouchPoints: 5, onLine: true,
      clipboard: { writeText: () => Promise.resolve(), readText: () => Promise.resolve('') },
      share: () => Promise.resolve(),
      vibrate: () => true,
    },
    performance: { now: () => Number(process.hrtime.bigint() / 1000n) / 1000, timeOrigin: Date.now(), mark() {}, measure() {}, getEntriesByName: () => [], getEntriesByType: () => [] },
    matchMedia(query) {
      const m = String(query);
      let matches = false;
      if (/max-width:\s*(\d+)px/.test(m)) matches = bus.viewport.width <= Number(RegExp.$1);
      else if (/min-width:\s*(\d+)px/.test(m)) matches = bus.viewport.width >= Number(RegExp.$1);
      else if (/prefers-color-scheme:\s*dark/.test(m)) matches = false;
      else if (/prefers-color-scheme:\s*light/.test(m)) matches = true;
      else if (/hover:\s*none|pointer:\s*coarse|any-pointer:\s*coarse/.test(m)) matches = true;
      const target = {
        media: m, matches, onchange: null,
        addEventListener() {}, removeEventListener() {}, addListener() {}, removeListener() {},
        dispatchEvent() { return true; },
      };
      return target;
    },
    getComputedStyle: (el) => dom.getComputedStyle(el),
    requestAnimationFrame(fn) { return setTimeout(() => fn(win.performance.now()), 16); },
    cancelAnimationFrame(h) { clearTimeout(h); },
    setTimeout, clearTimeout, setInterval, clearInterval, queueMicrotask,
    addEventListener(type, fn) {
      if (!listeners.has(type)) listeners.set(type, []);
      listeners.get(type).push(fn);
    },
    removeEventListener(type, fn) {
      const l = listeners.get(type) || [];
      const i = l.indexOf(fn);
      if (i !== -1) l.splice(i, 1);
    },
    dispatchEvent(e) {
      for (const fn of listeners.get(e.type) || []) { try { fn(e); } catch { /* ignore */ } }
      return true;
    },
    scrollTo(x, y) { win.scrollX = typeof x === 'object' ? x.left || 0 : x; win.scrollY = typeof x === 'object' ? x.top || 0 : y; win.dispatchEvent({ type: 'scroll' }); },
    scrollBy() {},
    focus() {}, blur() {}, print() {}, alert() {}, confirm: () => false, prompt: () => null,
    open: () => null, close() {}, postMessage() {}, structuredClone: (v) => structuredClone(v),
    crypto: globalThis.crypto,
    getSelection: () => ({ toString: () => '', rangeCount: 0, getRangeAt: () => null, removeAllRanges() {}, addRange() {} }),
    Element: DshElement, HTMLElement: DshElement, Node: Object.getPrototypeOf(DshElement),
    // core-demo 的文件预览用 `new DOMParser().parseFromString(bytes)` 把用户文件
    // 消毒后再塞进 iframe srcdoc。没有这个类，那条路在第一步就返回 undefined，
    // 用户看到的是「预览渲染失败」—— 和「不支持 HTML 预览」是两回事。
    DOMParser: DshDOMParser,
    MutationObserver, ResizeObserver, IntersectionObserver,
    Event: DshEvent, CustomEvent: DshEvent, MouseEvent: DshEvent, KeyboardEvent: DshEvent,
    getComputedStyle_: null,
    localStorage: (() => {
      const m = new Map();
      return {
        getItem: (k) => (m.has(k) ? m.get(k) : null),
        setItem: (k, v) => m.set(String(k), String(v)),
        removeItem: (k) => m.delete(k),
        clear: () => m.clear(),
        key: (i) => [...m.keys()][i] ?? null,
        get length() { return m.size; },
      };
    })(),
    sessionStorage: null,
    fetch: fetchImpl || globalThis.fetch,
    URL, URLSearchParams, TextEncoder, TextDecoder, Blob: globalThis.Blob, FormData: globalThis.FormData,
    AbortController: globalThis.AbortController,
    atob: (s) => Buffer.from(s, 'base64').toString('binary'),
    btoa: (s) => Buffer.from(s, 'binary').toString('base64'),
    console,
  };
  win.sessionStorage = win.localStorage;
  win.window = win;
  win.self = win;
  win.globalThis = win;
  win.top = win;
  win.parent = win;
  win.frames = win;
  win.__dsh = { theme: THEME, platform: 'android', native: true };
  return win;
}

export function createHostEnvironment({
  createRootImpl,
  dom = null,
  bus = null,
  services = {},
  onError,
  modules = null,
  fetchImpl = null,
  // 插件目录（绝对路径）。只给 `require.async` 解析自己目录下的分包用；
  // 构建期/测试可以不给，此时 async 明确拒绝而不是假装成功。
  entryDir = null,
} = {}) {  const loaded = new Map();
  const busRef = setActiveBus(bus || createMeasurementBus());
  const doc = dom || createDom({ bus: busRef });
  const runtime = { dom: doc, bus: busRef, services, errors: [] };

  const reactDom = {
    version: '19.0.0-dsh-native',
    createPortal(children) { return children; }, // portal target dropped: no separate window on a phone
    createRoot(container) {
      const root = createRootImpl(container, runtime);
      return { render: (el) => root.render(el), unmount: () => root.unmount() };
    },
    render(el, container) { return createRootImpl(container, runtime).render(el); },
    hydrate(el, container) { return createRootImpl(container, runtime).render(el); },
    flushSync(fn) { fn?.(); },
    unstable_batchedUpdates(fn) { return fn?.(); },
    findDOMNode() { return null; },
    preloadModule() {}, preinit() {},
  };

  /**
   * 宿主的 require 表：先认宿主实现，再认**真 node_modules**，最后才给哑元。
   *
   * 第三档（真 node_modules）是这一轮补的。真实插件的 client 半边在模块顶层
   * `require("zod")` / `require("@tanstack/react-virtual")`（12 个包这么做），
   * 而旧表对任何不在 `hostModule()` 里的裸包名都直接抛 MODULE_NOT_FOUND ——
   * 于是「包装了但加载失败」，原因却指向一个我们其实已经装好的包。
   *
   * 顺序不能反过来：`@deepseek-ai/dsh-client-ui-primitives` 在 node_modules 里
   * 确实也存在（真包），但宿主表里的那个是**已知可用**的，先命中可以避免插件
   * 拿到一份不同的实现。
   */
  const nativeCache = new Map();
  const requireNative = (spec) => {
    if (nativeCache.has(spec)) return nativeCache.get(spec);
    let mod = null;
    try {
      mod = nodeRequire(spec);
    } catch {
      mod = null;
    }
    nativeCache.set(spec, mod);
    return mod;
  };

  const makeRequire = (pluginId) => {
    const req = (spec) => {
      if (spec === 'react') return React;
      if (spec === 'react-dom' || spec.startsWith('react-dom/')) return reactDom;
      if (spec === 'react/jsx-runtime' || spec === 'react/jsx-dev-runtime') return nodeRequire(spec);
      const ext = modules?.get(spec) || hostModule(spec);
      if (ext) return ext;
      // 裸包名 → 真包。@deepseek-ai/ 与 cordis 不进来：那一层要么已被 hostModule
      // 接管，要么需要用哑元兜底（真包在无宿主时会直接崩，见 host/index.mjs）。
      if (!spec.startsWith('@deepseek-ai/') && !spec.startsWith('dsh-') && !spec.startsWith('cordis') && spec !== 'vue') {
        const native = requireNative(spec);
        if (native) return native;
      }
      if (spec.startsWith('@deepseek-ai/') || spec.startsWith('dsh-') || spec.startsWith('cordis') || spec === 'vue') {
        return stubModule(spec);
      }
      const err = new Error(`MODULE_NOT_FOUND: ${spec} (required by ${pluginId})`);
      err.code = 'MODULE_NOT_FOUND';
      throw err;
    };
    /**
     * `require.asset("plugins/…/running-whale.png")` —— 构建工具注入的静态资源
     * 引用，返回资源 URL。我们用它的地方都是**字符串拼接进 CSS**（chat 的
     * 鲸鱼 mask、settings-account 的头像），所以返回原路径就能让模块加载通过、
     * 样式表照样生成；只是那张图在设备上取不到（资源打包是另一条线）。
     *
     * 之前没有它 → `require.asset is not a function` → chat 这个最大的插件在
     * 模块顶层就挂了，连一个插槽都注册不上。
     */
    req.asset = (assetPath) => String(assetPath ?? '');
    req.resolve = (spec) => hostModule(spec) ?? null;
    /**
     * `require.async("./client.pdf.js")` —— bundler 的分包加载入口。
     *
     * 上游把 PDF / Excel 这类重渲染器拆成独立 chunk，chunk 的产物**就是**一段
     * `window.__ModuleLoader__.load({ id, factory })` 脚本（与主包同一种格式，
     * 见 `sidebar-documentpreview/lib/client.pdf.js:944`）。所以它能真的跑起来：
     * 读文件 → 在当前 vm 里 runScript → 取这次新增的模块 id 当返回值。
     *
     * 以前没有 `.async` → `require.async is not a function`，pdf 那条 entry 在
     * `React.lazy` 初始化时抛，整块空白。
     *
     * 解析范围只有**插件自己的目录**，且只接受 `./` 相对路径：这不是一个模块
     * 解析器，是"取自己的分包"的入口。越界（`..`）、绝对路径、裸包名一律拒绝。
     */
    req.async = (spec) => new Promise((resolve, reject) => {
      const rel = typeof spec === 'string' ? spec.replace(/^\.\//, '') : '';
      const fail = (why) => reject(new Error(`MODULE_NOT_FOUND: ${spec} (${why}; required by ${pluginId})`));
      if (!entryDir) return fail('no plugin dir');
      if (!rel || rel.startsWith('/') || rel.includes('..')) return fail('outside plugin dir');
      const file = join(entryDir, rel);
      if (!existsSync(file)) return fail('no such chunk');
      const before = new Set(loaded.keys());
      // runScript 自己会 catch（并把错误记进 runtime.errors），所以这里看返回值
      // 与新增的模块 id：两者都空才算失败。
      runScript(readFileSync(file, 'utf8'), `${pluginId}/${rel}`);
      const added = [...loaded.keys()].filter((k) => !before.has(k));
      if (!added.length) return fail('chunk registered nothing');
      const mod = loaded.get(added[added.length - 1]);
      if (mod?.__error) return reject(mod.__error);
      return resolve(mod);
    });
    return req;
  };

  /**
   * The loader is a plain object, not a function: plugins feature-detect it with
   * `typeof value === "object" && typeof value.load === "function"`. The legacy
   * `__ModuleLoader__(factory)` call form is kept as `.call` for the one family
   * that used it, without breaking the typeof check everything else relies on.
   */
  const loader = {
    load(a = {}, b = null) {
      // load({id, factory}) and load(id, factory) are both in the wild.
      const { id, factory } = typeof a === 'string' ? { id: a, factory: b } : (a || {});
      if (!id || typeof factory !== 'function') {
        onError?.(new Error('__ModuleLoader__.load called without {id, factory}'), id || '?');
        return { __error: new Error('bad load()') };
      }
      if (loaded.has(id) && !loaded.get(id).__error) return loaded.get(id); // idempotent by id
      try {
        const exports = factory(makeRequire(id));
        loaded.set(id, exports);
        return exports;
      } catch (e) {
        runtime.errors.push({ id, message: e.message, stack: e.stack, stage: 'factory' });
        onError?.(e, id);
        loaded.set(id, { __error: e });
        return { __error: e };
      }
    },
    get(id) { return loaded.get(id); },
    ids() { return [...loaded.keys()]; },
    delete(id) { return loaded.delete(id); },
    has(id) { return loaded.has(id); },
    version: 2,
    // Feature-detected by newer plugins before they call load().
    resolve(spec) { return makeRequire('probe')(spec); },
    define(id, factory) { return loader.load({ id, factory }); },
    register(id, factory) { return loader.load({ id, factory }); },
    call(factory) { return loader.load({ id: `anon:${legacySeq += 1}`, factory }); },
  };
  let legacySeq = 0;

  const win = makeWindow({ dom: doc, bus: busRef, loader, fetchImpl });
  doc.__window = win;

  // Plugin timers are tracked and unref'd: a clock in a status pill must not be
  // the reason a CLI tool or a test run never exits. dispose() reclaims them.
  //
  // 回调**必须**包一层 try/catch：浏览器里定时器回调抛错只会在控制台留一条
  // 错误，页面继续跑；裸的 `setTimeout(fn)` 在 Node 里是一次进程级
  // uncaughtException —— 一个 `<Toast text={…}/>`（onDone 缺省）3.5 秒后
  // `latestOnDone.current()` 就把整个 libnode 带走。壳层要的是浏览器语义：
  // 记账 + 上报，插件降级，宿主活着。
  const timers = new Set();
  // 真正的定时器函数在**模块加载时**抓一次。不能直接写 `setTimeout(...)`：
  // `withHostEnvironment` 会把 globalThis.setTimeout 换成 trackTimeout 本身，
  // 那时函数体里的 `setTimeout` 解析到的就是自己 —— 一次无限递归
  //（"Maximum call stack size exceeded"，而且只在提升窗口里才炸）。
  const realSetTimeout = globalThis.setTimeout;
  const realSetInterval = globalThis.setInterval;
  const realClearTimeout = globalThis.clearTimeout;
  const realClearInterval = globalThis.clearInterval;
  const guardTimer = (fn, kind) => {
    if (typeof fn !== 'function') return fn;
    return (...args) => {
      try {
        return fn(...args);
      } catch (e) {
        runtime.errors.push({ message: String(e?.message ?? e), stack: e?.stack, stage: kind });
        try { onError?.(e, kind); } catch { /* 上报本身不该再抛 */ }
        return undefined;
      }
    };
  };
  const trackTimeout = (fn, ms, ...args) => {
    const t = realSetTimeout(guardTimer(fn, 'timer'), ms, ...args);
    t?.unref?.();
    timers.add(t);
    return t;
  };
  const trackInterval = (fn, ms, ...args) => {
    const t = realSetInterval(guardTimer(fn, 'timer'), ms, ...args);
    t?.unref?.();
    timers.add(t);
    return t;
  };
  const untrack = (t) => { timers.delete(t); realClearTimeout(t); };
  Object.assign(win, { setTimeout: trackTimeout, setInterval: trackInterval, clearTimeout: untrack, clearInterval: untrack });
  // 提升窗口用的 ref 版（不 unref）：语义见 loader.mjs 顶部的 HOST_TIMER_KEYS 注释。
  win.setTimeoutRef = (fn, ms, ...args) => {
    const t = realSetTimeout(guardTimer(fn, 'timer'), ms, ...args);
    timers.add(t);
    return t;
  };
  win.setIntervalRef = (fn, ms, ...args) => {
    const t = realSetInterval(guardTimer(fn, 'timer'), ms, ...args);
    timers.add(t);
    return t;
  };
  win.clearTimeoutRef = (t) => { timers.delete(t); realClearTimeout(t); realClearInterval(t); };
  win.clearIntervalRef = win.clearTimeoutRef;
  win.requestAnimationFrame = (fn) => trackTimeout(() => fn(win.performance.now()), 16);
  win.cancelAnimationFrame = untrack;

  doc.__onError = (e) => {
    runtime.errors.push({ message: String(e && e.message || e), stack: e && e.stack, stage: 'runtime' });
    onError?.(e, 'runtime');
  };

  const sandbox = {
    window: win, self: win, document: doc, console,
    // `globalThis.__ModuleLoader__` is how newer plugins look the loader up; in a
    // vm context `globalThis` is the context object, not our window shim.
    __ModuleLoader__: loader,
    setTimeout: trackTimeout, clearTimeout: untrack, setInterval: trackInterval, clearInterval: untrack,
    queueMicrotask,
    fetch: fetchImpl || globalThis.fetch, URL, URLSearchParams, TextEncoder, TextDecoder,
    Blob: globalThis.Blob, FormData: globalThis.FormData, AbortController: globalThis.AbortController,
    atob: win.atob, btoa: win.btoa,
    Promise, Object, Array, JSON, Math, Date, RegExp, Error, Symbol, Map, Set, WeakMap, WeakSet, Proxy, Reflect,
    Number, String, Boolean, BigInt, Intl, ArrayBuffer, Uint8Array, Uint8ClampedArray, Float32Array, Float64Array,
    navigator: win.navigator, location: win.location, localStorage: win.localStorage,
    matchMedia: win.matchMedia, requestAnimationFrame: win.requestAnimationFrame,
    cancelAnimationFrame: win.cancelAnimationFrame, getComputedStyle: win.getComputedStyle,
    performance: win.performance, crypto: win.crypto,
    MutationObserver, ResizeObserver, IntersectionObserver,
    Event: DshEvent, CustomEvent: DshEvent, MouseEvent: DshEvent, KeyboardEvent: DshEvent,
    HTMLElement: DshElement, Element: DshElement, DOMParser: DshDOMParser,
    // A frozen shim, not `undefined`. Plugins read `process.env.NODE_ENV` at
    // module scope; `undefined` turns that into a TypeError at load time and
    // the plugin shows as "failed" for a reason that has nothing to do with it.
    //
    // This is a compatibility shim, NOT a security boundary — see
    // tools/sandbox-escape.test.mjs, which pins the fact that a plugin can still
    // reach the real `process` through any host-realm object it is handed.
    process: Object.freeze({
      env: Object.freeze({ NODE_ENV: 'production' }),
      platform: 'android',
      version: '',
      versions: Object.freeze({}),
      argv: Object.freeze([]),
      cwd: () => '/',
      nextTick: (fn, ...args) => queueMicrotask(() => fn(...args)),
      browser: false,
    }),
  };
  vm.createContext(sandbox);

  /**
   * Cross-realm `instanceof` would otherwise be a silent trap.
   *
   * The sandbox injects the host's intrinsics so plugins and host agree on
   * `Object`/`Array`/…, but a regex literal inside the bundle is built from the
   * vm realm's own %RegExp%. `/(a|b)/ instanceof RegExp` then answers false, and
   * @codemirror's legacy modes take exactly that branch:
   *   `patterns[i] instanceof RegExp ? p.source : p.replace(...)`
   * — which is where core-demo died with "patterns[i2].replace is not a
   * function" at load time. Brand checks make both realms interchangeable.
   */
  vm.runInContext(`(function () {
    var brand = function (v, tag) { return v != null && Object.prototype.toString.call(v) === tag; };
    var isRe = function (v) {
      return v != null && typeof v === 'object' && typeof v.source === 'string'
        && typeof v.flags === 'string' && typeof v.test === 'function';
    };
    try { Object.defineProperty(RegExp, Symbol.hasInstance, { configurable: true, value: isRe }); } catch (e) {}
    try { Object.defineProperty(Array, Symbol.hasInstance, { configurable: true, value: function (v) { return Array.isArray(v); } }); } catch (e) {}
    try { Object.defineProperty(Date, Symbol.hasInstance, { configurable: true, value: function (v) { return brand(v, '[object Date]'); } }); } catch (e) {}
  })();`, sandbox, { filename: 'dsh-realm-shim.js' });

  /** Run a plugin's client bundle as a classic script (it is one). */
  function runScript(code, filename = 'plugin-client.js') {
    try {
      return vm.runInContext(code, sandbox, { filename, timeout: 5000 });
    } catch (e) {
      runtime.errors.push({ message: e.message, stack: e.stack, stage: 'script', file: filename });
      onError?.(e, filename);
      return null;
    }
  }

  function dispose() {
    for (const t of timers) { clearTimeout(t); clearInterval(t); }
    timers.clear();
    doc.__observers.clear();
  }

  // `timers` is exported so a leak test can assert "0 timers after unload"
  // instead of guessing from process._getActiveHandles().
  return { loader, window: win, document: doc, sandbox, runScript, loaded, bus: busRef, runtime, dispose, timers, hostModules: hostModuleNames() };
}

// ── 渲染期的全局提升 ─────────────────────────────────────────────────────────
//
// loadPlugin 在加载期把影子 DOM 的 window/document 提升到 globalThis（apply 里
// `document.createElement` 这类调用才不炸），加载完再还原。但导出/渲染期没有
// 同样的提升 —— 0.2.2 的 primitives 里有组件在 **render 里**读
// `document.documentElement.dataset.platform`（isDarwinDesktop）、
// `document.activeElement`（焦点管理）。于是 apply 一切正常、一渲染就
// "document is not defined"，整棵子树变空。
//
// 修法不是造一个假 document：这里提升的是**插件自己的影子 DOM**（loadPlugin
// 传给它的同一份 env.window），dataset.platform 未设置 → isDarwinDesktop()
// 得到 false —— 这在 Android 上正是正确答案。集中一份键表，加载期与渲染期
// 必须提升同一组全局，否则两边行为漂移。
export const HOST_GLOBAL_KEYS = Object.freeze([
  'window', 'document', 'self', 'navigator', 'localStorage',
  'requestAnimationFrame', 'cancelAnimationFrame', 'matchMedia', 'getComputedStyle',
  'HTMLElement', 'Element', 'MutationObserver', 'ResizeObserver', 'IntersectionObserver',
]);

/**
 * 定时器也要进提升窗口，但**用另一套实现**。
 *
 * 为什么要提升：ESM 插件用的是**全局** setTimeout，不是沙箱里那个。不提升就等于
 * "插件树里的 Toast / 轮询用裸的 Node 定时器"—— 回调抛错是一次进程级
 * uncaughtException（`<Toast/>` 少给 onDone，3.5 秒后 libnode 直接退）。
 * 浏览器语义是"回调抛错只留一条日志"，见 guardTimer。
 *
 * 为什么不能用 `win.setTimeout`（沙箱那个）：它 `unref()` 过一次 —— `unref` 的
 * 定时器不撑住事件循环，而我们都靠 `await sleep(ms)` 采样 canvas 帧、插件也靠
 * `await` 串异步；提升之后这些 await 会在事件循环空掉时永远挂起
 *（node:test 报 "Promise resolution is still pending but the event loop has
 * already resolved"）。所以提升的是 ref 版：不 unref、但照样包 try/catch。
 */
export const HOST_TIMER_KEYS = Object.freeze(['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval']);

/** 全局名 → window 上的实际字段名（只有定时器换了实现，其余同名）。 */
const TIMER_SOURCE = Object.freeze({
  setTimeout: 'setTimeoutRef',
  clearTimeout: 'clearTimeoutRef',
  setInterval: 'setIntervalRef',
  clearInterval: 'clearIntervalRef',
});

/**
 * 在 `env.window` 被提升为全局的环境里跑 `fn`，结束后精确还原。
 *
 * 与 loadPlugin 里的同款逻辑（save → define → finally restore）逐行一致；
 * 抽出来是因为渲染期（export-slots / dispatchSlotEvent）需要同一份保证，
 * 而两处各抄一份必然漂移。
 *
 * @param {{window?: object}|null} env 插件加载时拿到的宿主环境
 * @param {() => Promise<T>|T} fn 在提升环境下执行的函数
 * @returns {Promise<T>|T} fn 的返回值
 */
export function withHostEnvironment(env, fn) {
  const g = globalThis;
  const saved = new Map();
  if (env && typeof env.window === 'object' && env.window) {
    for (const k of [...HOST_GLOBAL_KEYS, ...HOST_TIMER_KEYS]) {
      const desc = Object.getOwnPropertyDescriptor(g, k);
      saved.set(k, desc);
      const source = TIMER_SOURCE[k] ?? k;
      try {
        Object.defineProperty(g, k, { value: env.window[source], configurable: true, writable: true });
      } catch { /* getter-only globals stay as they are */ }
    }
  }
  const restore = () => {
    for (const [k, desc] of saved) {
      try {
        if (desc) Object.defineProperty(g, k, desc); else delete g[k];
      } catch { /* leave it */ }
    }
  };
  let out;
  try {
    out = fn();
  } catch (e) {
    restore();
    throw e;
  }
  if (out && typeof out.then === 'function') return out.finally(restore);
  restore();
  return out;
}
