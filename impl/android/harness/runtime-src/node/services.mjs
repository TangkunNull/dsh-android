// Host services handed to a plugin as `ctx`.
//
// The real dsh host injects ~40 services. A plugin that calls one we do not have
// throws inside apply() and dies entirely — which is how "77% of plugins have a
// client half" turns into "3 of them work". So unknown services resolve to a
// lazy no-op proxy: the plugin keeps running and degrades, and the regression
// matrix records exactly which service was missing.
import { t as translate, getLocale, getLocaleInfo, getLang, getSnapshot as localeSnapshot, subscribe as localeSubscribe, registerDict, setLocale } from './host/locale.mjs';
import { createRemoteNamespace } from './host/api-remotes.mjs';
import { createClipboardService } from './host/clipboard.mjs';
import { createWorkspaceFiles } from './host/workspace-files.mjs';
import { createUiSession, createUiWorkspace, sharedPendingHub } from './host/ui-session.mjs';
import { createUiConversation } from './host/ui-conversation-defs.mjs';
import { createConnection } from './host/connection.mjs';
import { createOfficeToPdfService, withUnsupportedRemotes } from './host/unsupported.mjs';
import { createSnapshotStore } from './host/client-store.mjs';
import { toDisposable } from './slots.mjs';

/**
 * 设备级连接状态机。`connection.generation` 是插件决定"这份远端缓存还能不能
 * 用"的判据，所以它必须是**同一个对象**跨插件共享（见 host/connection.mjs）。
 * 桥梁 attach 到真实 transport 后，同一个实例会被 goOnline/goOffline 驱动。
 */
const sharedConnection = createConnection();


const noopResult = () => Promise.resolve(null);

/**
 * `laxService` 的身份标记（`Symbol.for` 全局键）。
 *
 * 用全局 symbol 而不是 import 一个常量：`slot-contract.mjs` 要识别"这是个兜底
 * 代理"却不能 import 本文件（services → host 是单向依赖，反向会成环）。
 * 带标记的值在并进组件 props 前会被丢掉 —— 一个只会返回 Promise 的假函数
 * 比缺字段更糟（`rows.find is not a function`）。
 */
export const LAX_MARK = Symbol.for('dsh.laxService');

/** A service that answers every property access with another callable. */
function laxService(name, path = name) {
  const target = function lax() { return noopResult(); };
  return new Proxy(target, {
    get(_t, prop) {
      if (prop === LAX_MARK) return true;
      if (prop === 'then') return undefined;
      if (prop === Symbol.toPrimitive || prop === 'toString') return () => `[service:${path}]`;
      if (prop === 'dispose') return () => {};
      if (prop === '$mount' || prop === 'mount') return () => ({ dispose() {} });
      if (prop === 'length') return 0;
      if (typeof prop === 'symbol') return undefined;
      return laxService(name, `${path}.${String(prop)}`);
    },
    apply() { return noopResult(); },
    has() { return true; },
  });
}

export function createServices({
  slots, bus, dom, transport = null, bridge = null, store = null, shared = null, registry = null,
  // ── 本轮新增的四类宿主能力的入参 ──────────────────────────────────────────
  // hostRequest：宿主 → 界面 的反向请求总线（clipboard 走它）。
  // sessionId：桥握手带来的当前会话 id（没有就是 null，不编）。
  // workspaceRoot：默认取 DSH_WORKSPACE_ROOT；显式传是为了测试与桌面预览。
  // fs：workspaceFiles 的文件系统实现（测试注入）。
  hostRequest = null,
  sessionId = null,
  workspaceRoot = process.env.DSH_WORKSPACE_ROOT ?? null,
  fs = null,
  onLog = null,
} = {}) {
  const missing = new Set();

  const hostBase = 'http://127.0.0.1:7020';

  /** Relative URLs are the norm in plugin code (`fetch('/plugins/x/config')`).
   *  On device those go to the host over loopback; in CI they fail with a clean
   *  503 so the plugin's own error path runs instead of an invalid-URL throw. */
  async function hostFetch(input, init) {
    const raw = typeof input === 'string' ? input : input?.url;
    let url = raw;
    if (url && (url.startsWith('/') || url.startsWith('./'))) url = hostBase + (url.startsWith('.') ? `/${url.slice(2)}` : url);
    if (bridge?.fetch) return bridge.fetch(url, init);
    try {
      return await globalThis.fetch(url, init);
    } catch (e) {
      if (typeof Response === 'function') {
        return new Response(JSON.stringify({ error: { message: e.message, code: e.code || 'HOST_UNREACHABLE' } }), {
          status: 503, headers: { 'content-type': 'application/json' },
        });
      }
      throw e;
    }
  }

  const EMPTY_LIST = Object.freeze([]);
  const sessionsList = () => EMPTY_LIST;
  sessionsList.subscribe = () => () => {};   // plugins call ctx.sessions.list.subscribe(cb)
  sessionsList.getSnapshot = () => EMPTY_LIST;
  sessionsList.get = () => null;

  // ── 会话作用域（最小可用注册表）─────────────────────────────────────────
  // 上游 sessions 服务给每个会话一个 cordis 作用域：插件的服务实例与 per-session
  // 控制器（commands 的弹层、input-trigger 的斜杠菜单、model-selection 的模型
  // 目录）都通过 scope / sessionOf / binding 三个入口活在那里。构建期与无后端的
  // 设备上没有真实会话，但插件的 `inject(sessionId)` 需要一个**可解析**的作用域，
  // 才能创建自己的控制器 —— 控制器的空态来自它自己 store 的初始值，这里不伪造
  // 任何业务数据。同一 sessionId 必须返回同一个对象：插件用 ctx 做 WeakMap 键。
  const sessionScopes = new Map();
  function sessionScopeOf(sessionId) {
    const key = String(sessionId ?? '');
    let scope = sessionScopes.get(key);
    if (!scope) {
      const effects = [];
      const scopeCtx = {
        sessionId,
        /** 上游的拦截闸（bail）。空作用域没有登记任何拦截器：放行（false）。 */
        bail: () => false,
        /** 作用域内 effect：随作用域一起销毁。 */
        effect(fn) {
          if (typeof fn !== 'function') return { dispose() {} };
          let out;
          try { out = fn(); } catch { return { dispose() {} }; }
          const d = toDisposable(out);
          if (d) effects.push(d);
          return out ?? { dispose() {} };
        },
        get(name) { return services.get(name); },
        has(name) { return services.has(name); },
        on() { return { dispose() {} }; },
        once() { return { dispose() {} }; },
        emit() {},
        /**
         * cordis 的 `ctx.inject(deps, cb)`：等服务就绪后在**这个作用域**上跑 cb。
         *
         * conversation 的 `InputHub.shellFor()` 里写的是
         *   `actx.inject(["inputTriggers"], (scope) => scope.effect(...))`
         * 作用域 ctx 上没有 inject 就是 "actx.inject is not a function" —— 整个
         * 输入区（草稿持久化、斜杠菜单）随之失联。这里**同步**跑：作用域已经在
         * 手上，cb 拿到的是同一个 ctx（含 effect / on / get），依赖是否齐全由
         * 回调自己判断（它的 effect 里只做订阅刷新）。
         */
        inject(_deps, cb) {
          if (typeof cb !== 'function') return { dispose() {} };
          let out;
          try { out = cb(scopeCtx); } catch { return { dispose() {} }; }
          return toDisposable(out) ?? { dispose() {} };
        },
      };
      const session = {
        sessionId,
        ctx: scopeCtx,
        /**
         * 投影面：上游返回"该会话上名为 name 的投影源"（一个可观察源，快照是
         * 投影值；没有投影过 → 快照 undefined）。构建期/空会话没有任何投影，
         * 但订阅方（ModelDirectory 的 `projected.subscribe`）需要**源本身存在**
         * —— 返回 undefined 会让 `.subscribe` 直接炸。所以给一个真实的空源：
         * store 永远在、快照永远是"还没有投影"（undefined），不伪造任何投影值。
         */
        projections: {
          faceOf: (() => {
            const stores = new Map();
            return (name) => {
              const key = String(name ?? '');
              if (!stores.has(key)) stores.set(key, createSnapshotStore(undefined));
              return stores.get(key);
            };
          })(),
        },
      };
      scopeCtx.__session = session;
      scope = { ctx: scopeCtx, session, effects };
      sessionScopes.set(key, scope);
    }
    return scope;
  }

  const sessions = {
    list: sessionsList,
    get: () => null,
    current: null,
    subscribe: () => () => {},
    create: () => Promise.resolve({ id: 'local' }),
    delete: () => Promise.resolve(true),
    /** 会话作用域：同一 id 返回同一份作用域 ctx（插件拿它做控制器键）。 */
    scope: (sessionId) => sessionScopeOf(sessionId).ctx,
    /** 作用域 → 会话记录。非作用域对象返回 null（调用方用 `?.` 兜）。 */
    sessionOf: (actx) => (actx && typeof actx === 'object' ? actx.__session ?? null : null),
    /** 会话绑定：`{sessionId, session, ctx}`，`binding.session === sessionOf(binding.ctx)`。 */
    binding: (sessionId) => {
      const scope = sessionScopeOf(sessionId);
      return { sessionId, session: scope.session, ctx: scope.ctx };
    },
    /** 子代理地址：本机没有子代理 → undefined（调用方用 `=== void 0` 判定）。 */
    subagentAddress: () => undefined,
    /** 会话保留信息：没有保留策略可读 → null（上游空态）。 */
    retainInfo: () => null,
  };

  const conversation = {
    current: null,
    messages: [],
    send: () => Promise.resolve({ id: 'm-local' }),
    stop: () => {},
    subscribe: () => () => {},
  };

  // Namespaced: plugins call `ctx.remote.pluginInventory.list(payload)`, not
  // `ctx.remote.list(...)`. A one-level Proxy turns that into a TypeError and
  // takes the panel down with it.
  //
  // `officeToPdf` 被显式挂成"本机不支持"的节点：它以前落到 transport 上，
  // 在后端 attach 之前返回 NO_TRANSPORT，attach 之后返回一个服务端 404 ——
  // 两种都说不出"这台设备没有转换器"这个真正的原因。
  const remote = withUnsupportedRemotes(createRemoteNamespace(transport), ['officeToPdf']);

  const theme = {
    mode: 'light',
    isDark: false,
    subscribe: () => () => {},
    tokens: () => ({}),
  };

  const locale = {
    t: translate,
    translate,
    current: getLocale(),
    get locale() { return getLocale(); },
    set: (l) => setLocale(l),
    register: (ns, dict) => { registerDict(ns, dict); return { dispose() {} }; },
    bind: (ns) => (key, vars) => translate(`${ns}:${key}`, vars),
    getSnapshot: localeSnapshot,
    subscribe: localeSubscribe,
    getLang,
    getLocale: getLocaleInfo,
    useLocale: () => translate,
  };

  // Identity-stable snapshots: useSyncExternalStore re-renders forever if the
  // getter allocates a new object on every call (cards and debugging both did).
  //
  // `status: 'unavailable'` 是**设置作用域的合法状态**（见 emptyForm 的注释）：
  // `WelcomeNoticeStore.derive()` 拿 `scope.getSnapshot().status` 做 switch，
  // 缺这个字段就落到 `assertNever` 直接 throw。
  const EMPTY_FORM_SNAPSHOT = Object.freeze({
    values: {}, loading: false, error: null, revision: 0,
    status: 'unavailable', value: undefined,
  });
  /** 开发者工具开关（宿主设置，设备上默认关闭）。见 configForms.developerTools。 */
  const developerToolsStore = createSnapshotStore(false);
  const emptyForm = {
    scope: null, values: {}, schema: {}, loading: false, error: null,
    /**
     * `status` 不是装饰：`settings-models` 的 `WelcomeNoticeStore.derive()` 对它
     * 做 `switch`，四个分支之外走 `assertNever` —— 直接 `throw new Error(
     * "unexpected welcome settings status")`。设备上没有设置文档，正确答案是
     * `'unavailable'`（"这个部署没有可写的欢迎设置"），那是它**显式处理**的一档，
     * 会渲染出"暂时无法保存"的提示条，而不是整块空白。
     */
    status: 'unavailable',
    value: undefined,
    getSnapshot: () => EMPTY_FORM_SNAPSHOT,
    subscribe: () => () => {},
    get: () => undefined,
    set: () => Promise.resolve(false),
    save: () => Promise.resolve(),
  };
  // `configForms.describe()` — the shared settings mirror's *describe face*.
  // Three packages consume it (`settings-general`, `settings-models`,
  // `plugin-manager`) and all of them only need `subscribe` / `ensure` /
  // `getSnapshot`. Without it `ctx.configForms.describe()` threw a TypeError in
  // the first line of apply(), so those three rendered nothing at all.
  //
  // There is no native settings document on the phone (no `settings.openSettings
  // Document` backend), so the honest answer is an empty-but-valid view: no
  // document, not writable, zero namespaces. That makes each consumer show its
  // real "nothing configured yet" state instead of an error banner — and
  // settings-models still lists providers, because those come from llm.*.
  const NO_DOCUMENT_VIEW = Object.freeze({
    hasDocument: false,
    writable: false,
    namespaces: Object.freeze([]),
  });
  const DESCRIBE_SNAPSHOT = Object.freeze({ view: NO_DOCUMENT_VIEW, error: null });
  const describeFace = {
    subscribe: () => () => {},
    ensure: () => Promise.resolve(),
    getSnapshot: () => DESCRIBE_SNAPSHOT,
  };
  const configForms = {
    get: () => emptyForm,
    has: () => false,
    all: () => [],
    register: () => ({ dispose() {} }),
    list: () => [],
    getSnapshot: () => EMPTY_FORM_SNAPSHOT,
    subscribe: () => () => {},
    /** The describe face. Same object every call: uSES compares by reference. */
    describe: () => describeFace,
    /**
     * `configForms.developerTools` —— 开发者工具开关。
     *
     * `agent-preset` 的 apply 里第二句是 `ctx.configForms.developerTools.enabled`，
     * 少这一层就是 `Cannot read properties of undefined (reading 'enabled')`，
     * 整个包 0 插槽。这是一个**真实的宿主开关**（不是数据），设备上默认关闭；
     * 关掉的状态本来就是"插件都按正式路径走"，所以 `false` 是诚实答案，不是编造。
     * `setEnabled` 让宿主设置页以后可以真的打开它。
     */
    developerTools: {
      enabled: developerToolsStore,
      setEnabled: (on) => { developerToolsStore.set(!!on); return !!on; },
      getSnapshot: () => developerToolsStore.getSnapshot(),
      subscribe: (fn) => developerToolsStore.subscribe(fn),
    },
    /**
     * cordis helper: run `cb` now and again whenever the form is available.
     *
     * `cb(served)` 收到的是**当前被 Host 服务的命名空间集合**。没有设置文档就
     * 是空集合 —— 以前这里调用 `cb()` 传 undefined，插件的 `served.has(...)`
     * 直接抛 TypeError，被 catch 吞掉，页面静默消失（settings-shell 的现场）。
     * 空集合让插件走它自己那条「本部署没有这个执行器」的分支：界面正确、无报错。
     */
    whileServed: (_scopes, cb) => {
      if (typeof cb !== 'function') return { dispose() {} };
      const served = new Set(
        (DESCRIBE_SNAPSHOT.view.namespaces ?? []).map((n) => (typeof n === 'string' ? n : n?.id)).filter(Boolean),
      );
      try { return cb(served) || { dispose() {} }; } catch { return { dispose() {} }; }
    },
  };

  // A callable locale view: `t('x')`, `locale.t('x')`, `locale.translate('x')`
  // and `locale.register(ns, dict)` all have to work on the same object.
  const localeView = (key, vars) => translate(key, vars);
  Object.assign(localeView, locale, {
    t: localeView, translate: localeView, bind: locale.bind,
    locale: getLocale(), getLang, getLocale: getLocaleInfo,
  });

  // ── 本轮新增：四类宿主能力 ────────────────────────────────────────────────
  // 全部是**真实实现或明确的空**，没有 laxService 兜底：
  //   * clipboard  ↔ 反向请求总线 → Flutter → ClipboardManager（纯文本 / 64 KB）
  //   * workspaceFiles → 只读、三次 realpath 防越权
  //   * uiSession / uiWorkspace → 只读快照，取不到就是 null（resolved:false）
  //   * officeToPdf → 明确不支持 + 替代提示
  // 放进 `local`（per-plugin）而不是 `shared`，是因为它们带上了一次导出里的
  // sessionId：不同导出可能对应不同会话，跨插件共享一个快照会串味。
  const clipboard = createClipboardService({ hostRequest, onLog });
  const workspaceFiles = createWorkspaceFiles({ root: workspaceRoot, fs: fs ?? undefined });
  // 待处理交互用**设备级**共享 hub：`cancelAll()` 要能一次收掉所有插件的卡片。
  // 每次导出只把 hub 的出口指向当前这条桥（单槽，不累积监听）。
  if (hostRequest && typeof hostRequest.notify === 'function') {
    sharedPendingHub.setSink((snap) => {
      // 只在真的有变化时推。`count === 0` 也要推 —— "卡片收了"同样是个事件。
      hostRequest.notify('host.pendingInteractions', {
        count: snap.count,
        bySession: snap.bySession.map((s) => ({
          sessionId: s.sessionId, key: s.key, kind: s.kind, title: s.title, detail: s.detail,
        })),
      });
    });
  }
  const uiSession = createUiSession({ sessionId, sessions, pending: sharedPendingHub });
  // 目录浏览复用 workspaceFiles 的根与越权防护：`uiWorkspace.listDirectory`
  // 列的就是真工作区目录（没有根时明确拒绝，见 host/ui-session.mjs）。
  const uiWorkspace = createUiWorkspace({ root: workspaceRoot, files: workspaceFiles });
  const officeToPdf = createOfficeToPdfService();

  /**
   * `ctx.remoteAccess` —— 权限闸（"这个客户端能不能对那个资源做这件事"）。
   *
   * ── 为什么必须有真实现 ────────────────────────────────────────────────────
   * 它是插件**是否注册界面**的开关，不是渲染时读的数据：
   *   `ctx.remoteAccess.whenAccess("schedule/catalog", function* () { yield …register… })`
   *   4 个包（plugin-manager / schedule / settings-account / directory-picker-native）
   *   的 apply 全部包在这一句里。以前它落到 laxService 上 —— 调用返回一个
   *   Promise，回调**永远不执行**，于是插槽数 0、且一条错误都没有（"apply 没
   *   注册插槽"就是这么来的，查无可查）。
   *
   * ── "放行"是不是编数据 ────────────────────────────────────────────────────
   * 不是。`remoteAccess` 回答的是"**远端对端**能授予这个动作吗"。这台设备上
   * 没有远端对端：客户端就是宿主自己的界面，中间没有任何授权策略，所以答案
   * 就是允许 —— 这与上游"本机直连"的语义一致。快照用**稳定的**布尔源
   * （`createSnapshotStore(true)`，同一 (kind,id,action) 返回同一个对象），
   * 插件的 `useSyncExternalStore` 不会抖。
   */
  /**
   * 跑一个 cordis 式的"回调"：函数、生成器函数、或返回 Promise 的函数。
   *
   * `whenAccess(action, function* () { yield ctx.slots.register(…) })` 是上游的
   * 主流写法（plugin-manager / schedule 都这么写）：`callback()` 拿到的是一个
   * **挂起的生成器对象**，不驱动它，`yield` 里的注册永远不执行 —— 症状正是
   * "apply 没注册插槽，且没有任何错误"。驱动方式与 `slots.inject` 一致：
   * 最多 256 步，每一步的产出当 disposer 收集。
   */
  function runCallback(callback) {
    if (typeof callback !== 'function') return { dispose() {} };
    let out;
    try { out = callback(); } catch { return { dispose() {} }; }
    if (out && typeof out.next === 'function') {
      const collected = [];
      let step;
      for (let i = 0; i < 256; i += 1) {
        try { step = out.next(); } catch { break; }
        if (step.done) break;
        const d = toDisposable(step.value);
        if (d) collected.push(d);
      }
      const finalD = toDisposable(step?.value);
      if (finalD) collected.push(finalD);
      return { dispose() { while (collected.length) { try { collected.pop().dispose?.(); } catch { /* keep draining */ } } } };
    }
    if (out && typeof out.then === 'function') {
      // 异步回调：disposer 在 resolve 后才有，用同一个句柄承接。
      let real = null;
      let cancelled = false;
      out.then((v) => {
        const d = toDisposable(v);
        if (!d) return;
        if (cancelled) { try { d.dispose(); } catch { /* ignore */ } return; }
        real = d;
      }).catch(() => {});
      return { dispose() { cancelled = true; try { real?.dispose?.(); } catch { /* ignore */ } real = null; } };
    }
    return toDisposable(out) ?? { dispose() {} };
  }

  const accessSources = new Map();
  const remoteAccess = {
    whenAccess(action, callback) {
      return runCallback(callback);
    },
    whenResourceAccess(_kind, _id, _action, callback) {
      return runCallback(callback);
    },
    source(kind, id, action) {
      const key = `${String(kind)}|${String(id)}|${String(action)}`;
      let store = accessSources.get(key);
      if (!store) {
        store = createSnapshotStore(true);
        accessSources.set(key, store);
      }
      return store;
    },
    /** 对端的访问面（远端才需要跟随）；本机直连 → 一个恒为 true 的源。 */
    follow() {
      let store = accessSources.get('follow');
      if (!store) {
        store = createSnapshotStore(true);
        accessSources.set('follow', store);
      }
      return store;
    },
  };

  // `uiConversation` 是五个**注册表**（events/views/groups/userText/interactions）。
  // 6 个包（chat / goal / reference / secret-mask / skill / trajectory）的 apply
  // 第一句就是 `ctx.uiConversation.views.register(...)`，以前这里是空壳 →
  // TypeError → 插槽数 0。见 host/ui-conversation-defs.mjs。
  const uiConversation = createUiConversation();
  // 连接状态机是**宿主单例**：同一台设备只有一条到 Host 的连接，所有插件看到的
  // 必须是同一个 `generation`，否则缓存失效判定会各说各话。
  const connection = sharedConnection;

  // `local` holds what is genuinely per-plugin: its own slot registry, its own
  // document, its own measurement bus. Everything else (sessions, conversation,
  // locale, theme, configForms, store) is a host singleton on device, so when a
  // PluginHost passes `shared` those win — the same object identity is what
  // makes useSyncExternalStore snapshots stable across plugins.
  const local = {
    slots,
    locale: localeView,
    sessions,
    conversation: { ...conversation, events: { register: () => ({ dispose() {} }), registerFallback: () => ({ dispose() {} }), on: () => ({ dispose() {} }), emit() {} } },
    remote,
    io: { fetch: hostFetch, on: () => ({ dispose() {} }) },
    theme,
    bus,
    dom,
    store: store || { get: () => undefined, set: () => {}, delete: () => {} },
    subagents: { list: () => [], get: () => null },
    uiConversation,
    connection,
    ui: { open: () => {}, close: () => {}, toast: () => {}, confirm: () => Promise.resolve(true) },
    clipboard,
    workspaceFiles,
    uiSession,
    uiWorkspace,
    officeToPdf,
    remoteAccess,
    configForms,
    flags: {},
    metadataRegistry: { register: () => ({ dispose() {} }), get: () => undefined },
    effect: (fn) => { try { return fn(); } catch (e) { return { dispose() {} }; } },
  };
  const base = shared ? { ...local, ...shared } : local;
  // 这四项是「本次导出的上下文」，必须由本地实例说话：
  // PluginHost 的共享表是在**没有界面**时建的（hostRequest=null），一旦共享
  // 版本胜出，运行时剪贴板就会永远 E_NO_UI —— 而现场看起来像"广播没接线"。
  if (shared) {
    base.clipboard = local.clipboard;
    base.workspaceFiles = local.workspaceFiles;
    base.uiSession = local.uiSession;
    base.uiWorkspace = local.uiWorkspace;
    base.officeToPdf = local.officeToPdf;
  }

  const services = {
    has: (name) => (registry ? registry.has(name) : name in base),
    get(name) {
      if (registry && registry.isProvided(name)) return registry.get(name);
      if (name in base) return base[name];
      if (registry) return registry.get(name);   // shared table + stub fallback
      missing.add(name);
      return laxService(name);
    },
    missing: () => [...missing],
    base,
    local,
  };
  return services;
}

export { laxService };
