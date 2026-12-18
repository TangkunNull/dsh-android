// `ctx.uiSession` / `ctx.uiWorkspace` —— 只读的"我在哪儿"。
//
// ── 这两个对象存在的理由 ────────────────────────────────────────────────────
// 插件里到处是 `const { session } = useSession()` / `session?.id`，而我们没有一个
// 真的会话 store。返回 undefined 会让组件走"没有会话"分支（可以接受），但插件若
// 想显示"当前会话标题"，它需要一个**稳定的形状**：字段在，值可能是 null。
// 所以这里给的是 `{ id, title }` 与 `{ path, name }`，取不到就 null 并标
// `resolved: false` —— 不编不造。
//
// ── 值从哪来 ────────────────────────────────────────────────────────────────
//   * id     ← 桥握手时带来的 `sessionId`（`client.sessionId`），没有就是 null；
//   * title  ← `sessions.get(id)` / `sessions.list()` 里能找到就取，找不到 null；
//              **绝不**用 id 拼一个假标题（那会让"还没有标题"变成"标题是 sess-1"）；
//   * path   ← `DSH_WORKSPACE_ROOT`（设备上由 HarnessService 注入）；
//   * name   ← 上面那个路径的基名。
// 所有对象 `Object.freeze`：插件能读、不能改，改了不会影响下一次读取（静默
// 失效比抛错更难查）。
import fs from 'node:fs';
import path from 'node:path';

const str = (v) => (typeof v === 'string' && v.length ? v : null);

// ── 待处理交互（pending interaction）───────────────────────────────────────
//
// ── 为什么需要这一块 ────────────────────────────────────────────────────────
// `dsh-client-ui-approval` 的 apply() 第一件事就是
//   `const registerPendingInteraction = ctx.uiSession.registerPendingInteraction(() => 0);`
// 没有这个方法，apply 直接抛 TypeError —— 整个包 0 个插槽、0 字节，
// 扫描里就是一行 "blocked: ctx.uiSession.registerPendingInteraction"。
// `dsh-client-ui-user-questions` 同理。两个包合起来是审批卡片与问答卡片，
// 也就是手机端最该有的两个交互。
//
// ── 契约从上游读来的，不是猜的 ──────────────────────────────────────────────
// 用法（approval/lib/client.js:458 → :404）：
//   const register = ctx.uiSession.registerPendingInteraction(() => 0);
//   const remove = register(pending, async () => { /* 取消时收尾 */ });
// 实现（session/lib/client.js:892 → PendingInteractionDomain）：
//   * `precedence` 是**函数** `(interaction) => number`，不是数字；
//   * `publish(interaction, delegate)` 同 key 重复注册要**抛错**；
//   * `remove()` 幂等 —— 第二次调用什么也不做；
//   * domain 拆除时 `release()` 交出所有 delegate，由调用方 await。
//
// ⚠️ 排序方向和需求描述相反，以**上游为准**：上游 docstring 写的是
// "deterministic cross-domain precedence; larger values win"，实现里也是
// `precedence >= previous.precedence`（大的赢，相等时后来者赢）。
// 所以是"数字**大**的优先"，不是"小的优先"。见 REPORT 里的偏差说明。
// 依据：user-questions 用 `pending.kind === 'plan-review' ? 2 : 1` —— 计划确认
// 要盖过普通提问；若按"小的优先"，plan-review 会被普通提问压掉，与插件意图相反。
//
// ── 为什么是一个 hub 而不是挂在每个 uiSession 上 ────────────────────────────
// `createUiSession` 是 per-plugin 的（每次导出新建，带上那一次的 sessionId）。
// 但「取消所有待处理交互」是**设备级**动作：用户按返回键，所有插件的卡片都该收。
// 所以状态放在 hub 里，服务表里所有 uiSession 共享同一个 hub。

/** 从 pending 对象上安全取一个可展示字段（读不到就是 null，不编）。 */
function pickText(...candidates) {
  for (const c of candidates) {
    if (typeof c === 'string' && c.length) return c;
    if (c && typeof c === 'object') {
      const inner = pickText(c.title, c.label, c.text, c.message, c.body, c.detail);
      if (inner) return inner;
    }
  }
  return null;
}

/**
 * 待处理交互中心。
 *
 * @param {object} [opts]
 * @param {Function|null} [opts.onChange] `(snapshot) => void`：每次快照变化回调
 *        （宿主用它把「有待处理交互」推给界面）。
 */
export function createPendingInteractionHub({ onChange = null } = {}) {
  /** @type {Array<{precedence: *, values: Map<string, {interaction, delegate}>}>} */
  const domains = [];
  const listeners = new Set();
  // 界面通知的**唯一**出口。刻意是单槽而不是 listener 集合：hub 是设备级单例，
  // 每次导出都 subscribe 一次会累积一堆闭包，而界面只有一个。
  let sink = null;
  let seq = 0;

  /** 把 `precedence` 归一成函数：上游给函数，容错也接数字（老插件/测试）。 */
  const normalizePrecedence = (precedence) => {
    if (typeof precedence === 'function') return precedence;
    if (typeof precedence === 'number' && Number.isFinite(precedence)) return () => precedence;
    return () => 0;
  };

  /** 取一次 precedence。插件传进来的函数可能抛（依赖了没有的字段），按 0 处理。 */
  const precedenceOf = (domain, interaction) => {
    try {
      const raw = domain.precedence(interaction);
      const n = Number(raw);
      return Number.isFinite(n) ? n : 0;
    } catch {
      return 0;
    }
  };

  /** 一条 interaction 的**只读描述**：给界面看的最小集合，不含行为。 */
  const describe = (interaction, precedence) => Object.freeze({
    key: str(interaction?.key),
    kind: str(interaction?.kind),
    sessionId: interaction?.sessionId ?? null,
    title: pickText(interaction?.displayReason, interaction?.reason, interaction?.title, interaction?.toolName),
    detail: pickText(interaction?.displayReason?.body, interaction?.detail, interaction?.message),
    precedence,
  });

  /**
   * 当前对外可见的待处理集合：**每个 session 一条**（precedence 最大的那条）。
   *
   * 与上游 `publishPendingInteractions()` 一致：这是"该给用户弹哪一张卡"的答案，
   * 不是"一共有几条"。要总数用 `pendingCount`。
   */
  function projectBySession() {
    const next = new Map();
    for (const domain of domains) {
      for (const { interaction } of domain.values.values()) {
        const precedence = precedenceOf(domain, interaction);
        const sessionId = interaction?.sessionId ?? null;
        const prev = next.get(sessionId);
        // `>=`：相等时后来的赢 —— 上游就是这么写的，审批卡压不住新提问。
        if (prev === undefined || precedence >= prev.precedence) next.set(sessionId, { interaction, precedence });
      }
    }
    return next;
  }

  const snapshot = () => {
    const projected = projectBySession();
    return Object.freeze({
      count: domains.reduce((a, d) => a + d.values.size, 0),
      bySession: [...projected].map(([sessionId, v]) => Object.freeze({
        sessionId,
        ...describe(v.interaction, v.precedence),
      })),
    });
  };

  const changed = () => {
    const snap = snapshot();
    for (const fn of listeners) {
      try { fn(snap); } catch { /* 一个监听者坏了不该拖垮注册方 */ }
    }
    if (typeof onChange === 'function') {
      try { onChange(snap); } catch { /* 同上 */ }
    }
    if (typeof sink === 'function') {
      try { sink(snap); } catch { /* 界面没接上就不接 */ }
    }
  };

  const hub = {
    /**
     * 注册一个 pending-interaction 域，返回该域的发布函数。
     *
     * @param {Function|number} [precedence] `(interaction) => number`；大的优先
     * @returns {(interaction: object, delegate?: Function) => () => void}
     */
    registerPendingInteraction(precedence) {
      const domain = { precedence: normalizePrecedence(precedence), values: new Map() };
      domains.push(domain);
      changed();

      return function register(interaction, delegate) {
        if (!interaction || typeof interaction !== 'object') {
          throw new TypeError('ui-session: pending interaction must be an object');
        }
        // 上游要求 key 是稳定标识；缺失时补一个**本次注册唯一**的，而不是抛错 ——
        // 抛错会让插件在一次无害的注册里整包死掉。
        let key = str(interaction.key);
        if (key === null) {
          seq += 1;
          key = `pending:${seq}`;
          try { interaction.key = key; } catch { /* 只读对象：用局部 key 记账 */ }
        }
        if (domain.values.has(key)) {
          throw new Error(`ui-session: duplicate pending interaction key '${key}'`);
        }
        domain.values.set(key, { interaction, delegate: typeof delegate === 'function' ? delegate : null });
        changed();

        let active = true;
        return function remove() {
          if (!active) return;              // 幂等：approval 的 finally 可能调用两次
          active = false;
          if (!domain.values.delete(key)) return;
          changed();
        };
      };
    },

    /** 全设备待处理条数（不是"每个 session 一条"的投影）。 */
    get pendingCount() {
      return domains.reduce((a, d) => a + d.values.size, 0);
    },

    /** 界面可见的投影：`{ count, bySession: [{sessionId, key, kind, title, detail, precedence}] }` */
    snapshot,

    /**
     * 接上"推给界面"的出口（桥把它接到 `{t:'event'}` 广播上）。
     * 传 null 拆掉。每次快照变化都会收到一份新快照。
     */
    setSink(fn) {
      sink = typeof fn === 'function' ? fn : null;
    },

    /** 订阅快照变化（界面通知用）。返回取消订阅。 */
    subscribe(fn) {
      if (typeof fn !== 'function') return () => {};
      listeners.add(fn);
      return () => { listeners.delete(fn); };
    },

    /**
     * 取消全部待处理交互：先清空可见集合，再逐个 await delegate。
     *
     * 顺序照抄上游 `release()`：**先**让界面看不到，**再**收尾 —— 反过来用户会
     * 先看到"还挂着一张卡"再看到它消失。
     *
     * @returns {Promise<{cancelled: number, failed: number}>}
     */
    async cancelAll() {
      const delegates = [];
      let cancelled = 0;
      for (const domain of domains) {
        for (const entry of domain.values.values()) {
          cancelled += 1;
          if (entry.delegate) delegates.push(entry.delegate);
        }
        domain.values.clear();
      }
      changed();
      const settled = await Promise.allSettled(delegates.map((d) => Promise.resolve().then(d)));
      return {
        cancelled,
        failed: settled.filter((r) => r.status === 'rejected').length,
      };
    },
  };
  return hub;
}

/**
 * 设备级共享 hub：服务表里所有 `ctx.uiSession` 共用它，`cancelAll()` 才能一次
 * 收掉所有插件的卡片。测试可以自己 new 一个隔离实例。
 */
export const sharedPendingHub = createPendingInteractionHub();

/** `sessions` 服务的三种形状都试一遍：`get(id)` / `list()` / `list()` 带 `id`。 */
export function lookupSession(sessions, sessionId) {
  if (!sessions || !sessionId) return null;
  const shapes = [];
  try {
    if (typeof sessions.get === 'function') {
      const one = sessions.get(sessionId);
      if (one) shapes.push(one);
    }
  } catch { /* 服务坏了就当没有 */ }
  try {
    const all = typeof sessions.list === 'function'
      ? sessions.list()
      : (Array.isArray(sessions.list) ? sessions.list : null);
    if (Array.isArray(all)) shapes.push(...all.filter(Boolean));
  } catch { /* 同上 */ }
  for (const s of shapes) {
    if (s && typeof s === 'object' && str(s.id) === sessionId) return s;
  }
  return null;
}

/**
 * @param {object} [opts]
 * @param {string|null} [opts.sessionId]
 * @param {object|null} [opts.sessions] ctx 上的 sessions 服务
 * @param {object} [opts.pending] 待处理交互 hub（默认设备级共享实例）
 */
export function createUiSession({ sessionId = null, sessions = null, pending = null } = {}) {
  const id = str(sessionId);
  const rec = lookupSession(sessions, id);
  const title = str(rec?.title) ?? str(rec?.name) ?? str(rec?.label) ?? null;
  const hub = pending && typeof pending.registerPendingInteraction === 'function'
    ? pending
    : sharedPendingHub;
  /**
   * `uiSession.provide(declaration)` —— 插件把"我这个包要往会话绑定上挂哪些
   * hook"登记进来（chat：`hooks: ['chat']`；session：`keyedHooks: ['access']`）。
   *
   * 上游按 binding 实例化并注入；构建期没有会话绑定，所以这里只**收下声明**
   * 并返回可用的 dispose。少了这个方法，chat / trajectory 的 apply 会抛
   * `ctx.uiSession.provide is not a function` —— 两个最大的聊天类包直接 0 插槽。
   * 收下而不是丢弃：诊断里能看出"哪些包声明了会话钩子"，下一轮接绑定用得上。
   */
  const declarations = [];
  const provide = (declaration) => {
    if (!declaration || typeof declaration !== 'object') return { dispose() {} };
    declarations.push(declaration);
    let active = true;
    return {
      dispose() {
        if (!active) return;
        active = false;
        const i = declarations.indexOf(declaration);
        if (i !== -1) declarations.splice(i, 1);
      },
    };
  };
  return Object.freeze({
    id,
    title,
    /** true = id 与标题至少有一个是真的（标题缺失但 id 在也算已解析）。 */
    resolved: id !== null,
    /** 只读快照：插件按方法取的习惯也照顾到。 */
    get: () => Object.freeze({ id, title }),
    /** 会话绑定的 hook 声明（见上）。 */
    provide,
    /** 诊断：declarations 条数（宿主/扫描用）。 */
    declared: () => declarations.length,

    // ── 待处理交互 ──────────────────────────────────────────────────────────
    // 插件侧唯一用到的入口，签名对齐上游 `PendingInteractionDomain`：
    // `registerPendingInteraction(precedence)` 返回 `register(interaction, delegate)`，
    // 后者返回幂等的 `remove()`。
    registerPendingInteraction: (precedence) => hub.registerPendingInteraction(precedence),
    /** 当前所有插件的待处理条数（宿主/界面用，插件一般不用）。 */
    get pendingCount() { return hub.pendingCount; },
    /** 界面可见投影（宿主事件与 Flutter 通知的数据源）。 */
    pendingInteractions: () => hub.snapshot(),
    /** 用户按返回键 / 会话切换时，一次收掉所有卡片与它们的 delegate。 */
    cancelAll: () => hub.cancelAll(),
  });
}

/**
 * 目录浏览的**注册面**：`listDirectory` / `createDirectory`。
 *
 * ── 为什么这两个方法必须存在 ────────────────────────────────────────────────
 * `dsh-client-ui-directory-picker-browse` 的 inject 是
 *   `listDirectory: (path, signal) => ctx.uiWorkspace.listDirectory(path, signal)`
 * 组件第一帧就调它；方法不存在 → TypeError → 整个 picker 128 B 的空壳
 * （扫描里的 "ctx.uiWorkspace.listDirectory is not a function"）。
 *
 * ── 返回的是真数据，不是空态 ────────────────────────────────────────────────
 * 目录列表是**本机文件系统**上真实存在的东西：有 `DSH_WORKSPACE_ROOT` 时按
 * 工作区根列（越权防护全部复用 `workspaceFiles` 的三道闸），没有根时**拒绝**
 * 并带上原因 —— 对话框自己会把 failureText 显示出来（"工作区不可用"是真实
 * 状态，不是渲染崩溃）。**不编造文件名**。
 *
 * 形状照 `DirectoryListing`：`{ path, home, crumbs, entries, truncated }`，
 * 其中 `crumbs` 是根到本层的面包屑、`home` 是工作区根的路径标记（'.'）。
 */
function createDirectoryService(normalized, files) {
  const sep = '/';
  const joinPath = (base, name) => {
    const b = base === '.' || base === '' ? '' : base;
    return b === '' ? name : `${b}${sep}${name}`;
  };
  const crumbsOf = (rel) => {
    const homeName = normalized ? path.basename(normalized) : '.';
    const out = [{ name: homeName, path: '.', hidden: false }];
    if (rel === '.' || rel === '') return out;
    const parts = String(rel).split(sep).filter(Boolean);
    let acc = '';
    for (const part of parts) {
      acc = acc === '' ? part : `${acc}${sep}${part}`;
      out.push({ name: part, path: acc, hidden: part.startsWith('.') });
    }
    return out;
  };
  const listingOf = (out) => Object.freeze({
    path: out.path === '' ? '.' : out.path,
    home: '.',
    crumbs: crumbsOf(out.path),
    separator: sep,
    truncated: false,
    entries: Object.freeze(out.entries.map((e) => Object.freeze({
      name: e.name,
      path: e.path,
      type: e.type,
      size: e.size,
      mtimeMs: e.mtimeMs,
      hidden: e.name.startsWith('.'),
    }))),
  });
  const unavailable = () => {
    const reason = files?.reason || 'workspace unavailable';
    const error = new Error(reason);
    error.code = files?.available === false ? 'E_NO_WORKSPACE' : 'E_WORKSPACE';
    return error;
  };
  const aborted = () => {
    const error = new Error('aborted');
    error.name = 'AbortError';
    error.code = 'E_ABORTED';
    return error;
  };

  return {
    /**
     * 列一层目录（不递归）。
     * @param {string} [rel] 相对根的路径，缺省是根
     * @param {AbortSignal} [signal] 组件会在新意图到来时 abort
     * @returns {Promise<object>} DirectoryListing
     */
    listDirectory(rel = '.', signal = null) {
      return new Promise((resolve, reject) => {
        if (signal?.aborted) { reject(aborted()); return; }
        if (!files || !files.available) { reject(unavailable()); return; }
        let out;
        try {
          out = files.list(rel === undefined || rel === null ? '.' : rel);
        } catch (e) {
          reject(e);
          return;
        }
        resolve(listingOf(out));
      });
    },
    /**
     * 在 `rel` 下建一个目录，返回新目录的路径（同一路径空间，界面的选择据此落位）。
     *
     * @param {string} [rel] 父目录（相对根）
     * @param {string} name 新目录名（不含分隔符，不做递归创建）
     * @returns {Promise<string>}
     */
    createDirectory(rel = '.', name = '') {
      return new Promise((resolve, reject) => {
        const clean = String(name ?? '').trim();
        if (!clean || clean === '.' || clean === '..' || clean.includes(sep) || clean.includes('\\') || clean.includes('\0')) {
          const error = new Error(`invalid directory name: ${clean}`);
          error.code = 'E_INVALID_PATH';
          reject(error);
          return;
        }
        if (!files || !files.available) { reject(unavailable()); return; }
        // 复用工作区根的越权防护：先在根内解出父目录的真实路径（父目录必须存在）。
        let parentAbs;
        try {
          parentAbs = files.resolveInside(rel === undefined || rel === null ? '.' : rel, { mustExist: true });
        } catch (e) {
          reject(e);
          return;
        }
        try {
          fs.mkdirSync(path.join(parentAbs, clean));
        } catch (e) {
          const error = new Error(e?.message || String(e));
          error.code = e?.code || 'E_IO';
          reject(error);
          return;
        }
        resolve(joinPath(rel === undefined || rel === null ? '.' : rel, clean));
      });
    },
    /**
     * 弹系统目录选择器。
     *
     * 手机上没有"原生目录选择器"这个概念：Android 的 SAF（`ACTION_OPEN_DOCUMENT_
     * TREE`）需要 Activity result 回路，而壳层没有把它接到插件 API 上。所以这里
     * **明确拒绝**并说明原因 —— `NativeDirectoryFlow` 的 `pick().then(ok, err)`
     * 会把 `err.message` 交给 `onError`，界面显示"本机没有原生目录选择器"。
     * 返回 null 或空串会让它当成"用户取消"，那是**假数据**（用户什么都没点）。
     *
     * @returns {Promise<string>} 永远 reject（见上）
     */
    pickDirectory() {
      const error = new Error('native directory chooser is not available on this device');
      error.code = 'E_UNSUPPORTED';
      return Promise.reject(error);
    },
  };
}

/**
 * @param {object} [opts]
 * @param {string|null} [opts.root] 工作区根（默认 `DSH_WORKSPACE_ROOT`）
 * @param {object|null} [opts.files] `createWorkspaceFiles()` 实例（目录浏览用）
 */
export function createUiWorkspace({ root = process.env.DSH_WORKSPACE_ROOT ?? null, files = null } = {}) {
  const abs = str(root);
  const normalized = abs ? abs.split(path.sep).join('/') : null;
  const browsing = createDirectoryService(normalized, files);
  return Object.freeze({
    path: normalized,
    name: normalized ? path.basename(normalized) : null,
    resolved: normalized !== null,
    get: () => Object.freeze({ path: normalized, name: normalized ? path.basename(normalized) : null }),
    ...browsing,
  });
}

export default {
  createUiSession, createUiWorkspace, lookupSession,
  createPendingInteractionHub, sharedPendingHub,
};
