// `@deepseek-ai/dsh-client-store` —— 上游客户端的快照 store 引擎。
//
// ── 为什么由宿主实现，而不是装那个包 ────────────────────────────────────────
// 60 个已发布插件里有 52 个在模块顶层 `require("@deepseek-ai/dsh-client-store")`，
// 而 registry 上没有这个包（它和 runtime 是同一个仓的不同入口）。以前它落到
// loader 的哑元上：`defineStore(...)` 返回 `null`，插件的 apply 第一句就
// `Cannot read properties of null (reading 'create')` —— context-menu、
// shortcuts、workspace、layout、permission-presets 全是这么死的（插槽数 0）。
//
// 上游的 `createSnapshotStore` / `defineStore` 源码就在
// `dsh-client-runtime/lib/client.js`（那是个 449 KB 的 ESM，顶层读了 `window`，
// 在无 DOM 的构建期 import 不动）。所以这里按上游语义实现同一份契约，字段名与
// 行为逐条对齐（见下方每个函数的注释），而不是给哑元 —— 哑元能"不报错"，但
// 插件的 `store.getSnapshot()` 会一直拿到 undefined，界面永远是空的。
//
// ── 契约（来自 dsh-client-runtime/lib/types/client/contract/store.d.ts）──────
//   createSnapshotStore(init, { flush, persist })
//     -> { getSnapshot, subscribe, update(mutator), set(next) }
//   defineStore({ init, actions, persist })
//     -> { spec, create(scopeKey) -> { actions, getSnapshot, subscribe, store, clearPersisted } }
//   notifySubscribers(listeners, label)   Set<fn> 上逐个调用，单个抛错不影响其余
//   shallowEqual(a, b)                    选择器切片比较
import { produce } from 'immer';

/** immer 只能在没有 draft 时替换整个值；null/原始值走直通分支。 */
const draftable = (value) => value !== null && typeof value === 'object';

/**
 * 逐个通知订阅者，隔离单个订阅者的异常。
 *
 * 上游签名是 `(listeners: Set<() => void>, label: string)`：label 只用于错误
 * 消息（`[ui-session] main binding`）。这里多接一个 `...args`，因为 zustand 的
 * subscribe 回调会收到 `(state, prevState)`，而插件里两种写法都有。
 */
export function notifySubscribers(listeners, label = 'store', ...args) {
  if (!listeners) return;
  // 先拷贝：订阅者在回调里退订自己是常见写法，边遍历边删会跳过下一个。
  for (const fn of [...listeners]) {
    if (typeof fn !== 'function') continue;
    try {
      fn(...args);
    } catch (e) {
      // 一个坏订阅者不该让 store 的写路径失败（上游同样是 try/catch + log）。
      try { console.error(`${label}: subscriber threw`, e); } catch { /* no console */ }
    }
  }
}

/** zustand/shallow 的切片比较：对象比较一层键，其余用 Object.is。 */
export function shallowEqual(a, b) {
  if (Object.is(a, b)) return true;
  if (!draftable(a) || !draftable(b)) return false;
  const ka = Object.keys(a);
  const kb = Object.keys(b);
  if (ka.length !== kb.length) return false;
  for (const k of ka) {
    if (!Object.prototype.hasOwnProperty.call(b, k)) return false;
    if (!Object.is(a[k], b[k])) return false;
  }
  return true;
}

/**
 * 建一个快照 store。
 *
 * `flush: 'raf'` 的口径与上游一致：一帧内的多次写入合并成一次通知（宿主没有
 * `requestAnimationFrame` 时退化成微任务）。默认 `'sync'`，因为受控输入要在
 * 同一拍看到回显。
 *
 * `persist` 需要 localStorage；Node 里没有就**静默跳过**（上游也是
 * `typeof localStorage === 'undefined'` 直接 return）。不抛错，因为持久化只是
 * 便利，不是插件能不能渲染的前提。
 */
export function createSnapshotStore(init, opts = {}) {
  let state = init;
  let prev = init;
  const listeners = new Set();

  const persistName = opts?.persist?.name;
  const storage = (() => {
    try {
      return typeof localStorage === 'undefined' ? null : localStorage;
    } catch {
      return null;
    }
  })();
  if (persistName && storage) {
    try {
      const raw = storage.getItem(persistName);
      if (raw !== null) state = JSON.parse(raw);
    } catch { /* 坏 JSON / 配额满：保持初始值 */ }
  }

  const flush = opts?.flush === 'raf'
    ? (() => {
      let scheduled = false;
      return () => {
        if (scheduled) return;
        scheduled = true;
        const run = () => { scheduled = false; notifySubscribers(listeners, `store:${persistName ?? 'anon'}`, state, prev); };
        if (typeof queueMicrotask === 'function') queueMicrotask(run); else setTimeout(run, 0);
      };
    })()
    : () => notifySubscribers(listeners, `store:${persistName ?? 'anon'}`, state, prev);

  const commit = (next) => {
    if (Object.is(next, state)) return;
    prev = state;
    state = next;
    if (persistName && storage) {
      try { storage.setItem(persistName, JSON.stringify(state)); } catch { /* 只读/满：放弃持久化 */ }
    }
    flush();
  };

  const api = {
    getSnapshot: () => state,
    subscribe: (fn) => {
      if (typeof fn !== 'function') return () => {};
      listeners.add(fn);
      return () => { listeners.delete(fn); };
    },
    /** 声明式写入：mutator 收到 immer draft。非对象状态直通（没有 draft 可改）。 */
    update: (mutator) => {
      if (typeof mutator !== 'function') return state;
      if (!draftable(state)) {
        // null / 原始值：immer 的 produce 会抛 "cannot create proxy of null"。
        // 上游这类 store 只走 set()；update 直通是为了不让调用方崩。
        return state;
      }
      try {
        commit(produce(state, (draft) => { mutator(draft); }));
      } catch (e) {
        try { console.error('snapshot store update failed', e); } catch { /* no console */ }
      }
      return state;
    },
    set: (next) => { commit(next); return state; },
  };
  return api;
}

/**
 * 声明一个 store：初始状态 + 写动作表。
 *
 * `create(scopeKey)` 每次给一份**独立实例**（上游按 scope 隔离持久化键），
 * 返回 `{ actions, getSnapshot, subscribe, store, clearPersisted }`。插件的用法
 * 是 `const handle = defineStore({...}); const inst = handle.create();` —— 所以
 * `create` 必须存在且返回对象，否则就是本轮那批 `null.create` 错误的来源。
 */
export function defineStore(decl = {}) {
  const spec = decl && typeof decl === 'object' ? decl : {};
  const init = typeof spec.init === 'function' ? spec.init : () => spec.init;
  const actions = spec.actions && typeof spec.actions === 'object' ? spec.actions : {};
  return {
    spec: { ...spec, init, actions },
    create(scopeKey) {
      const persistKey = spec.persist === undefined
        ? undefined
        : (scopeKey === undefined ? spec.persist : `${spec.persist}.${scopeKey}`);
      const store = createSnapshotStore(init(), persistKey !== undefined ? { persist: { name: persistKey } } : {});
      const bound = {};
      for (const key of Object.keys(actions)) {
        const mutate = actions[key];
        bound[key] = (...params) => {
          store.update((draft) => { mutate(draft, ...params); });
        };
      }
      return {
        actions: bound,
        getSnapshot: () => store.getSnapshot(),
        subscribe: (fn) => store.subscribe(fn),
        store,
        clearPersisted: () => {
          if (persistKey === undefined) return;
          try { localStorage?.removeItem(persistKey); } catch { /* 没有存储就不是错误 */ }
        },
      };
    },
  };
}

export default { createSnapshotStore, defineStore, notifySubscribers, shallowEqual };
