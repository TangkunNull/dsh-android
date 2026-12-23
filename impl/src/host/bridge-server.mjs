// The IPC edge: a unix-domain socket that carries newline-delimited JSON
// between the Node half (this process) and the Flutter half (another process).
//
// Why a socket and not JNI callbacks:
//   * Node runs in its own process (HarnessService), so the two halves are
//     already separated by a real process boundary. A socket models that
//     honestly; a callback bridge would pretend otherwise and then have to
//     re-invent queues, backpressure and crash detection by hand.
//   * A unix socket in the app's private directory is a permission boundary
//     that already exists. `filesDir` is 0700 and owned by the app's uid, so
//     another app cannot even open the socket path. That closes the "anything
//     on the device can POST to 127.0.0.1 and drive session.prompt" hole
//     without inventing an auth protocol.
//   * The Node half is restartable; a client that reconnects is a two-line
//     loop, whereas re-registering JNI callbacks after a runtime crash is not.
//
// The token is not the boundary (the directory is); it pins the socket to this
// app instance and makes a stale socket from a previous run fail loudly instead
// of silently accepting a client that then talks to nothing.
//
// Wire format: one JSON object per line, UTF-8, no length prefix. That is the
// same envelope the Dart side already models, and it survives a half-written
// frame without needing a parser that buffers forever.
//
//   C->S  {"t":"hello","proto":1,"token":"...","sessionId":"..."}
//   S->C  {"t":"welcome","proto":1,"sessionId":"...","models":[...]}
//   C->S  {"t":"prompt","sessionId":"...","text":"...","model"?,"history"?}
//   C->S  {"t":"cancel","sessionId":"..."}
//   C->S  {"t":"approval","callId":"...","allow":true}
//   C->S  {"t":"models"}
//   C->S  {"t":"sessions"}                          list visible sessions
//   C->S  {"t":"workspace-state","id":n}            read workspace/follow baseline (archive set)
//   S->C  {"t":"workspace-state","id":n,"v":{archivedSessionIds:[...],"pinnedSessionIds":[...]}}
//   S->C  {"t":"event","v":{kind,sessionId,...}}     normalised DshEventView
//   S->C  {"t":"state","v":"connected"|"reconnecting"}
//   S->C  {"t":"models","v":["..."]}
//   S->C  {"t":"sessions","v":[...],"id":7}
//   S->C  {"t":"ack","id":7}                        command accepted
//   C->S  {"t":"slots","id":n,"names"?:["..."]}    导出已装插件的插槽 UI
//   S->C  {"t":"slots","id":n,"v":{plugin:"runtime",slots,errors,stats,packages}}
//   C->S  {"t":"slots-event","id":n,"eventId":"n12:onInput","payload":{...}}
//   S->C  {"t":"slots-event","id":n,"v":{ok:true,"slot":"..."}}
//   S->C  {"t":"slots-patch","v":{slot,index,ir}}   事件回传后的那一条新 IR
//   S->C  {"t":"event","v":{"kind":"host.request","rid":"...","method":"clipboardGet",...}}
//   C->S  {"t":"host.reply","rid":"...","ok":true,"value":"..."}   反向请求的回程
//   S->C  {"t":"error","id":7,"code":"...","message":"..."}
//
// 最后三行是 §插件 UI 能力 那一轮加的。它们不是"第二套协议"：
//   * `host.request` 复用已有的 `event` 广播通道（后端 push 给 UI 的事件本来就是
//     一个 `{kind,...}` 视图），只是 kind 换成一个界面认识的名字；
//   * `host.reply` 是按 `rid` 关联的**一条**回程帧，等价于命令的 `{id}` 关联；
//   * `slots-event` / `slots-patch` 是「界面 → 插件 handler → 新 IR」这一次往返，
//     与 `slots` 共用同一份 IR 形状，界面侧只需要替换一个条目。
//
// 后端有两种接法（见 createBridgeServer 的 gateway/connection 参数）：
//   同进程 —— harness.js 起来后把 typertGateway + connection 交给 attachGateway()，
//             走 transport-inproc.mjs，没有端口、没有 token、没有 cookie；
//   本机调试 —— 什么都不给，沿用 DSH_BASE_URL 的 HTTP 上行。
// 对 Dart 侧两者完全一样：它只看得到上面这套 NDJSON。

import net from 'node:net';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import { StringDecoder } from 'node:string_decoder';

import { createSessionLink } from './protocol/session-link.mjs';
import { createInprocTransport } from './protocol/transport-inproc.mjs';
import { exportInstalledSlots, SLOTS_EXPORT_TIMEOUT_MS } from './slot-export.mjs';
import { createHostRequestBus } from './host-requests.mjs';
import { dispatchSlotEvent, requestWebviewBack } from '../export-slots.mjs';
import {
  installPlugin as installPluginWithBuiltin,
  resolveProfileDir as defaultInstallProfileDir,
} from '../installer/index.mjs';

export const PROTO = 1;

/** `workspace/follow` baseline 的一次性读取预算（毫秒）。 */
export const WORKSPACE_STATE_TIMEOUT_MS = 5_000;

// ── PTY ────────────────────────────────────────────────────────────────────
// `node-pty` 在 Android 上是我们的 shim（android/pty-shim），底下是
// libdsh_pty.so，位置由宿主的 DSH_PTY_NATIVE 给出。加载失败不抛：终端是一个
// 可选能力，装不上不应该让整条桥起不来。
let ptyMod;
let ptyLoadError;
function loadPty() {
  if (ptyMod !== undefined) return ptyMod;
  const req = createRequire(import.meta.url);
  try {
    // DSH_PTY_MODULE 是给「模块不在本文件向上的 node_modules 链里」用的：
    // 包装测试（本仓库内直接起桥）与将来换实现时都不必改这里。真机走裸包名。
    ptyMod = req(process.env.DSH_PTY_MODULE || 'node-pty');
  } catch (e) {
    ptyLoadError = e;
    ptyMod = null;
  }
  return ptyMod;
}

function ptyErrorText() {
  // 用户看到的第一句是中文结论，括号里保留原始错误详情（排障要看它：
  // dlopen 的哪个符号 / 哪个路径）。不要只给英文原文 —— 终端面板直接把这条
  // message 显示给用户。
  const detail = ptyLoadError?.message || 'node-pty unavailable';
  return `终端无法启动：PTY 组件加载失败（${detail}）`;
}

function clampInt(value, min, max, fallback) {
  const n = Number(value);
  if (!Number.isFinite(n)) return fallback;
  return Math.min(max, Math.max(min, Math.trunc(n)));
}

/** Constant-time compare that tolerates unequal lengths without leaking them. */
export function tokenMatches(expected, got) {
  // An empty expected token means "nobody configured one", and comparing two
  // empty strings would authenticate every client. Reject it at the boundary.
  if (typeof expected !== 'string' || typeof got !== 'string') return false;
  if (expected.length === 0 || got.length === 0) return false;
  const a = Buffer.from(expected, 'utf8');
  const b = Buffer.from(got, 'utf8');
  if (a.length !== b.length) {
    // Still burn a comparison so a length mismatch is not measurably cheaper.
    crypto.timingSafeEqual(a, a);
    return false;
  }
  return crypto.timingSafeEqual(a, b);
}

/**
 * Split a byte stream into lines without breaking multi-byte characters.
 *
 * A raw `buf.toString()` per chunk corrupts any CJK character that straddles a
 * chunk boundary, and the failure looks like "the last character of every
 * streamed reply is garbage" — which is easy to blame on the model.
 */
export function createLineReader(onLine, { maxLineBytes = 4 * 1024 * 1024 } = {}) {
  const decoder = new StringDecoder('utf8');
  let tail = '';
  return {
    push(chunk) {
      tail += decoder.write(chunk);
      let idx;
      while ((idx = tail.indexOf('\n')) >= 0) {
        const line = tail.slice(0, idx);
        tail = tail.slice(idx + 1);
        if (line.trim().length > 0) onLine(line);
      }
      // Bytes vs characters: UTF-8 never produces fewer bytes than characters,
      // so a character cap is the conservative one.
      if (tail.length > maxLineBytes) {
        const err = new Error(`line exceeds ${maxLineBytes} characters`);
        err.code = 'LINE_TOO_LONG';
        throw err;
      }
    },
    end() {
      tail += decoder.end();
      if (tail.trim().length > 0) onLine(tail);
      tail = '';
    },
  };
}

function atomicWriteJson(file, value, mode = 0o600) {
  const tmp = `${file}.${process.pid}.tmp`;
  fs.writeFileSync(tmp, JSON.stringify(value), { mode });
  fs.renameSync(tmp, file);
  try { fs.chmodSync(file, mode); } catch { /* best effort on odd filesystems */ }
}

/**
 * @param {object} opts
 * @param {string} opts.socketPath                absolute path to the unix socket
 * @param {string} [opts.tokenPath]               where the shared token lives
 * @param {string} [opts.endpointPath]            discovery file read by Dart
 * @param {string} [opts.token]                   fixed token (tests)
 * @param {Function} [opts.createLink]            injectable session link factory
 * @param {object} [opts.linkOptions]
 * @param {object} [opts.gateway]                 typertGateway：给了就走同进程
 * @param {object} [opts.connection]              connection：铸 owner Peer 用
 * @param {Function} [opts.createInprocTransport] injectable（测试用）
 * @param {number} [opts.maxClients]
 * @param {number} [opts.handshakeTimeoutMs]
 * @param {number} [opts.maxQueuedBytes]
 * @param {Function} [opts.onLog]
 * @param {string} [opts.profileDir]             内置安装器的目标 profile（默认由 DSH_HOME 推）
 * @param {Function} [opts.installPlugin]        内置安装器（测试注入）
 */
export function createBridgeServer(opts = {}) {
  const {
    socketPath,
    tokenPath = socketPath ? `${socketPath}.token` : null,
    endpointPath = null,
    token: fixedToken = null,
    createLink = createSessionLink,
    createInprocTransport: makeInproc = createInprocTransport,
    linkOptions = {},
    gateway: initialGateway = null,
    connection: initialConnection = null,
    maxClients = 4,
    handshakeTimeoutMs = 5_000,
    maxQueuedBytes = 8 * 1024 * 1024,
    maxLineBytes = 4 * 1024 * 1024,
    /** `slots` 命令的导出硬超时；测试把它调短。 */
    slotsTimeoutMs = SLOTS_EXPORT_TIMEOUT_MS,
    /** `slots` 的导出本体，测试注入假实现来钉住桥自身的合并/缓存契约。 */
    exportSlotsImpl = exportInstalledSlots,
    /** 内置安装器的 profile 目录；null = 每次安装时按 DSH_HOME 推。 */
    profileDir = null,
    /** 内置安装器本体，测试注入假实现（真机上是纯 JS 的那一份）。 */
    installPlugin: installPluginImpl = installPluginWithBuiltin,
    /** `workspace-state` 等首帧 baseline 的硬超时；测试把它调短。 */
    workspaceStateTimeoutMs: workspaceStateTimeoutOpt = WORKSPACE_STATE_TIMEOUT_MS,
    onLog = () => {},
  } = opts;

  if (!socketPath) throw new Error('socketPath is required');

  const token = fixedToken || crypto.randomBytes(32).toString('base64url');
  const clients = new Set();
  const workspaceStateTimeoutMs = clampInt(workspaceStateTimeoutOpt, 1, 60_000, WORKSPACE_STATE_TIMEOUT_MS);

  /// 每个客户端名下的终端：`client -> Map<sid, {term, decoder}>`。
  ///
  /// 用 Map 而不是 WeakMap：客户端断开时必须能遍历它把进程收掉，而 WeakMap
  /// 拿不到 key 列表。代价是「忘了删」会泄漏 —— 断开路径已经显式 delete。
  const terminals = new Map();

  /**
   * 宿主 → 界面 的反向请求总线（clipboard 走它）。
   *
   * transport 每次调用时**现挑**一个 ready 客户端，而不是在 listen 时绑死：
   * 界面会重连（进程被重启、旋转屏幕、返回前台），绑死一个 socket 的后果是
   * 第一次重连之后剪贴板永久 E_NO_UI。剪贴板是设备级资源，任何一个客户端
   * 都能代表用户，所以"挑第一个 ready 的"语义是对的。
   */
  const hostRequests = createHostRequestBus({
    transport: (rid, method, params) => {
      for (const c of clients) {
        if (!c.ready || c.doomed) continue;
        return send(c, { t: 'event', v: { kind: 'host.request', rid, method, params: params ?? {} } });
      }
      return false;
    },
    // 单向广播（「现在有 N 条待处理交互」）。复用同一条 event 通道，没有回程。
    // 返回值是"有没有界面收到"：没人听时 hub 不重试 —— 界面每次重连都会重新问
    // 一次 `slots`，那时的快照就是最新的。
    notifyTransport: (view) => {
      let delivered = 0;
      for (const c of clients) {
        if (!c.ready || c.doomed) continue;
        send(c, { t: 'event', v: view });
        delivered += 1;
      }
      if (delivered > 0) stats.eventsOut += 1;
      return delivered > 0;
    },
  });

  /// 进行中的插件安装：`requestId -> { startedAt, promise, settled, result }`。
  ///
  /// 这里必须由桥自己持有 promise，不能靠 `pluginManager/waitForInstall` 代劳：
  /// 那个方法的文档写得很清楚 —— "Completed results are not retained"，装完就
  /// 删了。响应慢的安装（pnpm 下载 + 脚本）在 Flutter 侧一次 20 秒超时之后已经
  /// 没人等它了，只有桥记着，用户回来才问得出结果。
  const installs = new Map();

  // ---- 插件 UI 导出（`slots` 命令）---------------------------------------
  //
  // 导出一次要 loadPlugin 60 个包，几秒到十几秒，而结果只随「装了什么」变化。
  // 所以结果进程内缓存：key = runtime buildId + 已装包版本列表，第二次请求直接
  // 返回。任何改变插件集合/启停状态的动作（install / remove / 两个 enable 开关）
  // 都把缓存作废 —— 启停改变了导出的输入（停用的包不再导出），不复废就会把
  // 旧界面留到下次重启。
  let slotsCache = null;   // { key, value, at }
  let slotsJob = null;     // { key, promise }：并发请求合并到同一次导出

  /** 当前 runtime 的 buildId（runtime.json 在解包目录根部）。读不到（桌面直跑
   *  桥的测试）返回 null，key 退化为「已装包版本列表」，缓存仍然正确 —— 只是
   *  少了一层「闭包换版也作废」的保险。 */
  function runtimeBuildId() {
    try {
      const here = path.dirname(fileURLToPath(import.meta.url));
      const harnessDir = process.env.DSH_HARNESS_DIR || path.join(here, '..', '..');
      const file = path.join(harnessDir, 'runtime.json');
      if (!fs.existsSync(file)) return null;
      const json = JSON.parse(fs.readFileSync(file, 'utf8'));
      return typeof json.buildId === 'string' ? json.buildId : null;
    } catch {
      return null;
    }
  }

  /** 缓存 key：buildId + 每个包的 (名字, 版本, 安装态, 启用态, 可用性)。 */
  function slotsCacheKey(bundles) {
    const rows = (Array.isArray(bundles) ? bundles : [])
      .map((b) => [b?.name, b?.version ?? null, b?.installed === true, b?.enabled === true, b?.availability ?? null]);
    return JSON.stringify([runtimeBuildId(), rows]);
  }

  function invalidateSlotsCache() {
    slotsCache = null;
    slotsJob = null;
  }

  /**
   * 把事件回传后的新 IR 写回缓存。
   *
   * 不 invalidate：下一次 `slots` 请求（切页/重连）应当拿到**包含用户刚输入
   * 内容**的那一份。整包重导会重建组件实例，输入内容与滚动位置都会归零 ——
   * 那是最容易被当成"输入框坏了"的行为。
   *
   * 缓存值是我们自己造的对象，就地替换条目是安全的（不跨进程共享）。
   */
  function patchSlotsCache(slot, index, ir) {
    if (!slotsCache || !slotsCache.value?.slots) return;
    const cur = slotsCache.value.slots[slot];
    if (cur === undefined) return;
    if (Array.isArray(cur)) {
      if (Number.isInteger(index) && index >= 0 && index < cur.length) cur[index] = ir;
      return;
    }
    if (!Number.isInteger(index) || index === 0) slotsCache.value.slots[slot] = ir;
  }

  /**
   * 处理 `slots` 命令。
   *
   * 挂 whenGateway 的理由与 `plugins` 一致：listBundles 是 profile 服务，后端
   * attach 之前不存在。导出本体在 `slot-export.mjs`（warmRealHostModules →
   * loadPluginAsync → exportSlots），这里只管缓存、合并请求与回包。
   *
   * `msg.names`（string 数组）只导指定包，是调试用的旁路 —— 带过滤的结果**不进
   * 缓存**：半份结果一旦留在缓存里，全量请求也会命中它。
   */
  function handleSlots(client, msg, id) {
    const names = Array.isArray(msg.names)
      ? msg.names.filter((n) => typeof n === 'string')
      : null;

    whenGateway(async (l) => {
      const bundles = await pmCall(l, 'listBundles', {});
      const key = slotsCacheKey(bundles);

      if (names === null && slotsCache && slotsCache.key === key) {
        // 命中：浅克隆一份并在 stats 上标注，让调用方能区分冷/热路径。
        const hit = slotsCache.value;
        onLog('slots cache hit', { key: key.length, at: slotsCache.at });
        return {
          ...hit,
          stats: { ...hit.stats, cache: 'hit' },
        };
      }
      if (names === null && slotsJob && slotsJob.key === key) {
        return slotsJob.promise; // 两个客户端同时要：共享同一次导出
      }

      // Promise.resolve 包一层：导出本体是 async，但注入的假实现（测试）可能
      // 直接返回普通对象 —— 不包就抛 ".then is not a function"。
      const promise = Promise.resolve()
        .then(() => exportSlotsImpl({
          bundles,
          names,
          timeoutMs: slotsTimeoutMs,
          // 会话 id 来自握手：`uiSession.id` 的唯一真实来源。以前这里没有，
          // 插件拿到的是 `undefined`，于是"当前会话标题"永远渲染不出来。
          sessionId: client.sessionId ?? null,
          // 宿主能力入口：clipboard 要借它反向问界面。
          hostRequest: hostRequests,
        }))
        .then((value) => {
        if (names === null) slotsCache = { key, value, at: Date.now() };
        return value;
      });
      if (names === null) slotsJob = { key, promise };
      // 失败时也要把 job 摘掉，否则下一个请求会 await 一个已拒绝的 promise。
      const guarded = promise.catch((e) => {
        if (slotsJob && slotsJob.promise === promise) slotsJob = null;
        throw e;
      });
      return guarded;
    })
      .then((v) => send(client, { t: 'slots', id, v }))
      .catch((e) => send(client, {
        t: 'error', id, code: e?.code || 'slots', message: e?.message || String(e),
      }));
  }

  const stats = {
    connections: 0,
    rejected: 0,
    dropped: 0,
    prompts: 0,
    cancels: 0,
    approvals: 0,
    eventsOut: 0,
  };

  let server = null;
  let link = null;
  let started = false;
  let closed = false;
  let modelsWarmed = false;
  /** 同进程后端：dsh 起来之后才有，所以是可变状态而不是构造参数。 */
  let inproc = initialGateway && initialConnection
    ? { gateway: initialGateway, connection: initialConnection }
    : null;

  // ---- 等后端就绪 --------------------------------------------------------
  //
  // 真机上 UI 比 dsh 早到：socket 一 listening，Flutter 立刻发 `sessions`，而
  // dsh 还要 boot 十几秒。这段时间 chooseTransport() 拿不到 inproc，只能退回
  // HTTP —— Android 上没有 127.0.0.1:7020 那个服务，于是首屏直接吃一个
  // `fetch failed`，并且 Flutter 侧不会重试，侧栏就永久停在错误态。
  //
  // 所以凡是走 gateway 的命令先等 attach：晚十秒拿到数据，好过立刻报一个假错。
  let gatewayReadyResolve;
  let gatewayReadyReject;
  const gatewayReady = new Promise((resolve, reject) => {
    gatewayReadyResolve = resolve;
    gatewayReadyReject = reject;
  });
  // 没有 await 者时提前 reject 会变成 unhandledRejection，先挂一个空处理器。
  gatewayReady.catch(() => {});
  // 只有「用默认链路 + 没给外部后端地址」才需要等 attach：
  //   - 宿主注入 createLink（测试、嵌入式）→ 链路由它自己起，等 attach 是白等
  //   - 给了 baseUrl / transport           → 直连已有后端，与 attach 无关
  // 判错的代价很具体：真机首屏多等十几秒，或测试里每条命令陪跑到 120 秒超时。
  const waitsForGateway = createLink === createSessionLink
    && !inproc
    && !linkOptions.transport
    && !linkOptions.baseUrl;
  if (!waitsForGateway) gatewayReadyResolve();

  const GATEWAY_WAIT_MS = 120_000;

  function awaitGateway() {
    let timer;
    const timeout = new Promise((_, reject) => {
      timer = setTimeout(() => {
        reject(Object.assign(new Error('后端仍在启动，稍后重试'), { code: 'backend-not-ready' }));
      }, GATEWAY_WAIT_MS);
    });
    return Promise.race([gatewayReady, timeout]).finally(() => clearTimeout(timer));
  }

  /** 等到 dsh 接上之后再取 link —— attach 时旧 link 会被丢掉重建。 */
  function whenGateway(fn) {
    return Promise.resolve()
      .then(awaitGateway)
      .then(() => fn(ensureLink()));
  }

  /**
   * 读一次 `workspace/follow` 的 baseline 帧，取 registry 的归档集合。
   *
   * 为什么是一次性读而不是长驻订阅：归档状态的所有写都来自本机 UI 的
   * `archiveSession` / `unarchiveSession`（返回值就是完整集合），手机端只缺
   * 一个启动基线。长驻流要多一套重连/去重/关闭的生命周期，收益只有「别的
   * 设备归档时这边实时变化」这一条，不是当前需求。
   *
   * 流只读第一帧，读完立刻 `return()` + abort，不留在后台占资源。
   */
  async function readWorkspaceState() {
    if (!inproc || !inproc.gateway || typeof inproc.gateway.stream !== 'function') {
      throw Object.assign(
        new Error('workspace-state 需要同进程 gateway（当前载体不支持）'),
        { code: 'workspace-state-unsupported' },
      );
    }
    const connection = inproc.connection;
    if (!connection || typeof connection.createPeer !== 'function') {
      throw Object.assign(
        new Error('workspace-state 需要 connection.createPeer()'),
        { code: 'workspace-state-unsupported' },
      );
    }

    const peer = connection.createPeer({ principal: { kind: 'owner' } });
    const controller = new AbortController();
    let timer = null;
    let iterator = null;

    const closeStream = () => {
      try { controller.abort(Object.assign(new Error('workspace-state closed'), { code: 'workspace-state-closed' })); } catch { /* 已中止 */ }
      const it = iterator;
      iterator = null;
      try {
        const ret = it?.return?.();
        if (ret && typeof ret.catch === 'function') ret.catch(() => {});
      } catch { /* 已结束 */ }
    };

    try {
      const timeout = new Promise((_, reject) => {
        timer = setTimeout(() => {
          reject(Object.assign(
            new Error(`workspace/follow baseline 在 ${workspaceStateTimeoutMs}ms 内未返回`),
            { code: 'workspace-state-timeout' },
          ));
        }, workspaceStateTimeoutMs);
        timer.unref?.();
      });

      const opening = Promise.resolve().then(() => inproc.gateway.stream({
        namespace: 'workspace',
        method: 'follow',
        args: {},
        peer,
        signal: controller.signal,
      }));
      // 超时后流才打开时也要关掉，否则会留下一台没人读的流。
      opening.then((late) => {
        if (controller.signal.aborted) {
          try {
            const ret = late?.return?.();
            if (ret && typeof ret.catch === 'function') ret.catch(() => {});
          } catch { /* 已结束 */ }
        }
      }, () => {});

      const stream = await Promise.race([opening, timeout]);
      iterator = stream && typeof stream.next === 'function'
        ? stream
        : (stream && typeof stream[Symbol.asyncIterator] === 'function' ? stream[Symbol.asyncIterator]() : null);
      if (!iterator) {
        throw Object.assign(
          new Error('workspace/follow 没有返回可迭代的流'),
          { code: 'workspace-state-bad-frame' },
        );
      }
      const nextPromise = Promise.resolve(iterator.next());
      nextPromise.catch(() => {});
      const step = await Promise.race([nextPromise, timeout]);
      if (!step || step.done === true) {
        throw Object.assign(
          new Error('workspace/follow 在 baseline 之前就结束了'),
          { code: 'workspace-state-bad-frame' },
        );
      }
      let frame = step.value;
      if (typeof frame === 'string') {
        try { frame = JSON.parse(frame); } catch { /* 按坏帧处理 */ }
      }
      if (!frame || typeof frame !== 'object' || frame.type !== 'baseline') {
        throw Object.assign(
          new Error(`workspace/follow 首帧不是 baseline（type=${frame?.type ?? typeof frame}）`),
          { code: 'workspace-state-bad-frame' },
        );
      }
      const value = frame.value && typeof frame.value === 'object' ? frame.value : null;
      if (!value) {
        throw Object.assign(
          new Error('workspace/follow baseline 缺少 value'),
          { code: 'workspace-state-bad-frame' },
        );
      }
      const archivedSessionIds = Array.isArray(value.archivedSessionIds)
        ? value.archivedSessionIds.filter((id) => typeof id === 'string')
        : [];
      const pinnedSessionIds = Array.isArray(value.pinnedSessionIds)
        ? value.pinnedSessionIds.filter((id) => typeof id === 'string')
        : [];
      return { archivedSessionIds, pinnedSessionIds };
    } finally {
      if (timer) clearTimeout(timer);
      closeStream();
    }
  }

  // ---- 载体的选择 --------------------------------------------------------
  //
  // 优先级：调用方显式给的 transport > 同进程 gateway > HTTP（baseUrl）。
  // HTTP 路径必须留着：本机桌面调试时没有一个跑在同一个 libnode 里的 dsh，
  // 只有 127.0.0.1 上的一个 web 服务。
  function chooseTransport() {
    if (linkOptions.transport) return linkOptions.transport;
    if (inproc) {
      if (linkOptions.baseUrl) {
        // 两个都给是配置错误，不是二选一：说清楚谁赢了，否则调试时会对着一份
        // 没人用的 baseUrl 找问题。
        onLog('in-process gateway wins over baseUrl', { baseUrl: linkOptions.baseUrl });
      }
      return makeInproc({
        gateway: inproc.gateway,
        connection: inproc.connection,
        onLog: (msg, info) => onLog(`inproc:${msg}`, info),
      });
    }
    onLog('no gateway attached: using the HTTP transport', { baseUrl: linkOptions.baseUrl ?? '(default)' });
    return undefined;   // 交给 session-link 按 linkOptions.baseUrl 建 HTTP 版
  }

  // ---- link (one per process, shared by every client) --------------------
  //
  // A per-client link would double-subscribe the mux stream and, worse, split
  // the approvalId->rpcId map: an approval raised on one connection could not
  // be answered from the other. The UI may legitimately have two surfaces
  // (main window plus a widget), so sharing is the correct model.
  function ensureLink() {
    if (link) return link;
    link = createLink({
      // A UI is attached to this process, so questions must wait for a real
      // answer. Auto-declining here would make the ask surface unreachable.
      autoAnswerQuestions: false,
      // The link's own default (8 s) is tuned for "no UI attached". A person
      // reading a question needs minutes, not seconds; the timeout only exists
      // so a backgrounded app does not hold the turn open forever.
      questionTimeoutMs: 300_000,
      ...linkOptions,
      transport: chooseTransport(),
      onEvent: (view) => broadcast({ t: 'event', v: view }),
      onState: (state) => broadcast({ t: 'state', v: state }),
      onLog: (tag, info) => onLog(`link:${tag}`, info),
    });
    const started = Promise.resolve()
      .then(() => link.start(linkOptions.startOptions || {}))
      .then(
        () => onLog('link started'),
        (e) => onLog('link start failed', e?.message || String(e)),
      );
    link.__ready = started;
    return link;
  }

  /**
   * 把已经起来的 dsh 接上（harness.js 在 bridge.listen() 之后才 boot dsh）。
   *
   * 这个顺序是刻意的：先有 socket，Flutter 才拿得到「后端没起来」这个事实；
   * 反过来会得到一个连不上的 socket，看上去像是网络问题。
   *
   * 如果 hello 先到、link 已经用 HTTP 兜底建好了，这里重建一次 —— 一个正在
   * 监听 loopback 却没人应答的 link 比丢一次订阅更糟。重建会重置 approval 映射，
   * 这在启动阶段是安全的（还没有任何一次会话在跑）。
   */
  function attachGateway({ gateway, connection } = {}) {
    if (!gateway || !connection) {
      onLog('attachGateway ignored: gateway or connection missing');
      return false;
    }
    inproc = { gateway, connection };
    // 先放行等待者，再重建 link：whenGateway 醒来后调 ensureLink()，拿到的就是
    // 下面这份 inproc 载体，不会先用 HTTP 建一次再被替换。
    gatewayReadyResolve();
    if (link) {
      const old = link;
      link = null;
      try { old.stop?.(); } catch (e) { onLog('old link stop failed', e?.message || String(e)); }
      onLog('gateway attached after the link started: link rebuilt on the in-process transport');
      ensureLink();
    }
    onLog('gateway attached', { transport: 'inproc' });
    return true;
  }

  /** 后端没能起来时，让 UI 看到原因，而不是等一条永远不会来的 state。 */
  function notifyBackendFailure(error) {
    const message = error?.message ? String(error.message) : String(error);
    onLog('backend unavailable', { message });
    // 等待中的命令直接失败，不必陪跑到 120 秒超时 —— 用户这时候需要的是
    // 「后端没起来」这句话，不是转圈。
    gatewayReadyReject(Object.assign(new Error(message), { code: 'backend-unavailable' }));
    broadcast({ t: 'error', code: 'backend-unavailable', message });
  }

  // ---- client plumbing ----------------------------------------------------
  /**
   * Write one frame, honouring `write()`'s false return.
   *
   * Dropping the tail when the kernel buffer fills would silently truncate a
   * streamed reply — the reply is a sequence of frames, so losing one leaves
   * the UI with a sentence that simply stops. Queue instead, and only give up
   * when the queue itself grows past the cap (a local socket that cannot keep
   * up is broken, not slow).
   */
  function send(client, obj) {
    if (client.socket.destroyed || client.socket.writableEnded) return false;
    const line = `${JSON.stringify(obj)}\n`;
    const bytes = Buffer.byteLength(line);
    if (client.doomed) return false;
    if (client.queuedBytes + bytes > maxQueuedBytes) {
      // `end()` rather than `destroy()`: the bytes already handed to the kernel
      // are a prefix of a JSON line, and destroying truncates it mid-line. The
      // client then sees a half frame followed by a reset, which is worse than
      // a clean EOF — EOF is a reconnect, a reset is a parse error.
      stats.dropped += client.queue.length + 1;
      onLog('client dropped (backpressure)', { queued: client.queuedBytes, dropped: client.queue.length + 1 });
      client.doomed = true;
      client.queue.length = 0;
      client.queuedBytes = 0;
      client.socket.end();
      return false;
    }
    if (client.blocked) {
      client.queue.push(line);
      client.queuedBytes += bytes;
      return true;
    }
    if (!client.socket.write(line)) {
      client.blocked = true;
      client.socket.once('drain', () => flushQueue(client));
    }
    return true;
  }

  function flushQueue(client) {
    client.blocked = false;
    while (client.queue.length > 0) {
      const line = client.queue[0];
      if (!client.socket.write(line)) {
        // Still full: keep this frame and everything after it, wait again.
        client.blocked = true;
        client.socket.once('drain', () => flushQueue(client));
        return;
      }
      client.queue.shift();
      client.queuedBytes -= Buffer.byteLength(line);
    }
  }

  function broadcast(obj) {
    stats.eventsOut += 1;
    for (const c of clients) {
      if (c.ready) send(c, obj);
    }
  }

  function reject(client, reason) {
    stats.rejected += 1;
    onLog('handshake rejected', { reason, remote: client.remote });
    send(client, { t: 'error', code: 'handshake', message: reason });
    // Give the write a tick to flush before tearing down; destroying in the
    // same turn truncates the error and the client only sees a reset.
    setImmediate(() => client.socket.destroy());
  }

  // ---- per-connection state machine --------------------------------------
  function onConnection(socket) {
    stats.connections += 1;
    const client = {
      socket,
      ready: false,
      doomed: false,
      sessionId: null,
      blocked: false,
      queue: [],
      queuedBytes: 0,
      remote: socket.remoteAddress || 'unix',
      timer: null,
    };

    if (clients.size >= maxClients) {
      onLog('too many clients', { size: clients.size });
      socket.destroy();
      return;
    }
    clients.add(client);

    const reader = createLineReader((line) => {
      let msg;
      try {
        msg = JSON.parse(line);
      } catch {
        // Guessing at a truncated frame is how a corrupt stream turns into a
        // wrong prompt. Fail the connection and let the client reconnect.
        onLog('malformed frame', { line: line.slice(0, 120) });
        socket.destroy();
        return;
      }
      handle(client, msg);
    }, { maxLineBytes });

    client.timer = setTimeout(() => {
      if (!client.ready) {
        stats.rejected += 1;
        onLog('handshake timeout');
        socket.destroy();
      }
    }, handshakeTimeoutMs);
    client.timer.unref?.();

    socket.setNoDelay(true);
    socket.on('data', (chunk) => {
      try {
        reader.push(chunk);
      } catch (e) {
        onLog('reader error', e?.code || e?.message);
        socket.destroy();
      }
    });
    socket.on('end', () => {
      try { reader.end(); } catch { /* ignore trailing garbage */ }
    });
    socket.on('error', (e) => onLog('socket error', e?.code || e?.message));
    socket.on('close', () => {
      if (client.timer) clearTimeout(client.timer);
      // 客户端走了，它开的终端不该继续跑：没人读输出，进程只会占着内存。
      const owned = terminals.get(client);
      if (owned) {
        // SIGKILL 而不是默认的 SIGTERM：客户端已经走了，没有任何人会去处理
        // 「优雅退出」。SIGTERM 还能被忽略（`sh` 在等 stdin 时对它的处理各
        // 家不同），SIGKILL 不能 —— 这里要的是「一定收掉」。
        for (const entry of owned.values()) {
          try { entry.term.kill('SIGKILL'); } catch { /* already exited */ }
        }
        terminals.delete(client);
      }
      clients.delete(client);
      onLog('client closed', { remaining: clients.size, terminals: owned ? owned.size : 0 });
    });
  }

  // ---- 插件管理 ----------------------------------------------------------
  //
  // 为什么不直接让界面用通用 `rpc` 打 `pluginManager/*`：
  //
  //   1. `installBundle` 是**同步等待整个 pnpm 过程**的（它 await 到底再返回
  //      ChangeResult）。用 `rpc` 发出去，Flutter 侧的 20 秒超时一到就没人等
  //      这个答复了 —— 安装其实还在跑，界面却只能报「超时」。所以长任务必须
  //      由桥记住 requestId，界面按 id 轮询。
  //   2. `listBundles` 单次回 378 KB（`rows` 里每个组件带 8 种语言的 meta），
  //      手机上没人渲染得了。桥在这里只挑界面真要用的字段，顺带把
  //      `listPlugins` 的运行态按 entryId 并进 bundle，省掉界面的第二次请求和
  //      自己 join 的代码。
  //   3. 错误码来自 `ManagementFailure`（`invalid-spec` / `not-bundle` /
  //      `incompatible-version` …），这些是给用户看的，必须原样透传而不是被
  //      `rpc` 折成一句 "rpc failed"。

  /** `transport.call` 统一成「返回 value 或抛出带 code 的 Error」。 */
  function pmCall(l, method, args) {
    return l.transport.call(`pluginManager.${method}`, args ?? {}).then((r) => {
      if (!r?.ok) {
        const e = new Error(r?.error?.message || `pluginManager.${method} failed`);
        e.code = r?.error?.code || 'plugin-manager';
        throw e;
      }
      return r.value ?? null;
    });
  }

  /** `meta.title` 可以是字符串，也可以是 `{zh, en, …}`。挑中文，退英文，退第一个。 */
  function pickText(value) {
    if (typeof value === 'string') return value;
    if (!value || typeof value !== 'object') return '';
    for (const key of ['zh', 'zh-CN', 'en']) {
      if (typeof value[key] === 'string') return value[key];
    }
    const first = Object.values(value).find((v) => typeof v === 'string');
    return typeof first === 'string' ? first : '';
  }

  /** 组件的运行态：`active` 才算跑着，`pending`/`loading` 归到「已停用」。 */
  function partState(plugin) {
    if (!plugin || plugin.enabled === false) return 'off';
    if (plugin.fiberPhase === 'failed') return 'failed';
    if (plugin.fiberPhase === 'active') return 'running';
    return 'off';
  }

  /**
   * 把 `listBundles` + `listPlugins` 合成界面要的那一份。
   *
   * @param {Array} bundles `listBundles` 的原样结果
   * @param {Array} plugins `listPlugins` 的原样结果
   * @param {boolean} withParts 详情页要组件清单；列表只要计数
   */
  function joinCatalog(bundles, plugins, { withParts = false } = {}) {
    const byEntry = new Map((plugins || []).map((p) => [p.entryId, p]));
    return (bundles || []).map((b) => {
      const rows = Array.isArray(b.rows) ? b.rows : [];
      const counts = { total: rows.length, running: 0, failed: 0, off: 0 };
      const parts = rows.map((row) => {
        const live = byEntry.get(row.entryId);
        const state = partState(live);
        counts[state] += 1;
        const part = {
          entryId: row.entryId,
          moduleName: row.moduleName,
          title: pickText(row.meta?.title) || row.moduleName || row.entryId,
          // 关掉的组件也要能再打开，所以要 id；`plugin-manager` 侧的
          // `setPluginEnabled(id, …)` 认的就是 rowId。
          id: row.rowId ?? null,
          enabled: state !== 'off',
          state,
        };
        if (withParts) {
          part.description = pickText(row.meta?.description);
          part.readOnlyReason = live?.readOnlyReason ?? null;
        }
        return part;
      });

      const out = {
        name: b.name,
        title: pickText(b.meta?.title) || b.name,
        description: pickText(b.meta?.description) || b.description || '',
        version: b.version ?? null,
        official: b.official === true,
        // `profile` = profile 自己声明的依赖；`installation` = 随 DSH 安装；
        // `missing` = 声明了但文件读不到（界面必须区别于「未安装」）。
        availability: b.availability ?? 'missing',
        enabled: b.enabled === true,
        installed: b.installed === true,
        optional: b.optional === true,
        removable: b.removable === true,
        readOnlyReason: b.readOnlyReason ?? null,
        listedByDefault: b.listedByDefault !== false,
        source: b.source ?? null,
        metaError: typeof b.meta?.error === 'string' ? b.meta.error : null,
        parts: counts,
      };
      if (withParts) out.partList = parts;
      return out;
    });
  }

  /** ChangeResult → 帧里的样子。`packageResult.output` 只留尾巴，整段可能几 MB。 */
  function trimChangeResult(result) {
    if (!result || typeof result !== 'object') return result ?? null;
    const out = {
      changed: result.changed === true,
      application: result.application ?? null,
      stage: result.stage ?? null,
      target: result.target ?? null,
      enabled: result.enabled ?? null,
      restartReason: result.restartReason ?? null,
      bundle: result.bundle ?? null,
      version: result.version ?? null,
      pendingBuilds: Array.isArray(result.pendingBuilds) ? result.pendingBuilds : null,
      warnings: Array.isArray(result.warnings) ? result.warnings : null,
    };
    if (result.error) {
      out.error = {
        code: result.error.code ?? 'operation-error',
        diagnostic: result.error.diagnostic ?? null,
        incompatible: Array.isArray(result.error.incompatible) ? result.error.incompatible : null,
      };
    }
    if (result.packageResult) {
      const pr = result.packageResult;
      const output = typeof pr.output === 'string' ? pr.output : '';
      out.packageResult = {
        exitCode: pr.exitCode ?? null,
        kind: pr.kind ?? null,
        timedOut: pr.timedOut === true,
        truncated: pr.truncated === true,
        logPath: pr.logPath ?? null,
        // 4 KB 足够看清 pnpm 最后说了什么；再多也没人会在手机上读。
        output: output.length > 4096 ? output.slice(-4096) : output,
        outputBytes: output.length,
      };
    }
    return out;
  }

  /** 一条安装任务的对外快照。 */
  function installSnapshot(requestId, entry) {
    if (!entry) return { requestId, state: 'unknown' };
    if (entry.settled) {
      return {
        requestId,
        state: 'done',
        elapsedMs: entry.elapsedMs,
        result: entry.result,
        error: entry.error,
      };
    }
    return {
      requestId,
      state: 'running',
      elapsedMs: Date.now() - entry.startedAt,
      // 阶段只用于文案（"正在检查…" / "插件安装中…"），不参与判断。
      stage: entry.stage ?? 'installing',
    };
  }

  /** 开一条安装。立刻返回 requestId，真正的结果留在 [installs] 里。 */
  function startInstall(client, msg, id) {
    const spec = typeof msg.spec === 'string' ? msg.spec.trim() : '';
    if (!spec) {
      send(client, { t: 'error', id, code: 'invalid-spec', message: 'install needs a package spec' });
      return;
    }
    const requestId = typeof msg.requestId === 'string' && msg.requestId.length > 0
      ? msg.requestId
      : crypto.randomUUID();
    const options = { requestId, enabled: msg.enabled !== false };
    if (typeof msg.registry === 'string' && msg.registry.length > 0) options.registry = msg.registry;

    // 同一个 id 已经在跑：直接把已有的快照发回去，不重复跑一次 pnpm。
    const existing = installs.get(requestId);
    if (existing) {
      send(client, { t: 'plugins', op: 'install', v: installSnapshot(requestId, existing), id });
      return;
    }

    const entry = { startedAt: Date.now(), settled: false, result: null, error: null, stage: 'installing' };
    installs.set(requestId, entry);
    // 装完的条目留 10 分钟给界面取结果，之后清掉；不清理的话每次安装都会在
    // 进程里留一份完整的 ChangeResult（含 4 KB 输出），长期跑会一直涨。
    entry.expiry = setTimeout(() => {
      if (installs.get(requestId) === entry) installs.delete(requestId);
    }, 10 * 60_000);
    entry.expiry.unref?.();

    entry.promise = whenGateway((l) => runInstall(l, { spec, options, entry }))
      .then((value) => {
        entry.settled = true;
        entry.result = trimChangeResult(value);
        entry.elapsedMs = Date.now() - entry.startedAt;
        invalidateSlotsCache(); // 安装完成 = 已装包列表变了，UI 导出必须重算
        onLog('plugin install finished', {
          requestId, target: entry.result?.target, application: entry.result?.application,
          via: entry.via ?? 'pnpm',
        });
        return entry.result;
      })
      .catch((e) => {
        entry.settled = true;
        entry.error = { code: e?.code || 'plugin-manager', message: e?.message || String(e) };
        entry.elapsedMs = Date.now() - entry.startedAt;
        onLog('plugin install failed', { requestId, code: entry.error.code, message: entry.error.message });
        return null;
      });

    send(client, { t: 'plugins', op: 'install', v: installSnapshot(requestId, entry), id });
  }

  // ---- 安装：pnpm 优先，没有 pnpm 时走内置安装器 --------------------------
  //
  // 设备上没有 pnpm（runtime.zip 不带它，也没有可执行的 node），
  // `installBundle` 必然以 `pnpm-missing` 结束。这一条分支就是为那个事实写的：
  //
  //   1. 先按原路径调 `installBundle`。桌面/开发机上 pnpm 在，行为完全不变
  //      （包括 registry 回退、bundles 选择、pnpm 的诊断）。
  //   2. 只有**明确**是 pnpm 缺失时才换内置安装器。其它失败（网络、404、
  //      版本冲突）原样报出去 —— 换一条实现重试只会把原因盖掉。
  //   3. 内置安装器只写 node_modules 与 profile 的 dependencies。启用仍交给
  //      `setBundleEnabled`（它不跑 pnpm，只改 patch + 重载），这样「装完就能用」
  //      与 pnpm 路径一致；它失败（比如包没声明 dsh.bundle）降级成 warning。

  /**
   * 这条结果是不是「这台设备没有 pnpm」。
   *
   * 为什么不能只看 `kind === 'pnpm-missing'`：那个 kind 只有 classifyInstallFailure
   * 拿到 `cause.code === 'ENOENT'` 时才会产生，而 installBundle 走的是
   * `runPnpm` 的「输出分类」那条路 —— 它只把 pnpm 的 stdout/stderr 拼进 log，
   * 没有 cause。于是真实设备上的结果是 `kind: 'unknown'` + 一句
   * `Command failed with ENOENT: pnpm add …`。两个形状都要认，否则降级永远
   * 不触发（本机实测就是这个结果）。
   *
   * 判据必须同时有 ENOENT 与 pnpm：`git` 缺失的 ENOENT 不该把安装切到内置
   * 安装器（那会把「git 地址不支持」伪装成「能装」）。
   *
   * @param {object|null} value ChangeResult
   */
  function isPnpmMissing(value) {
    if (!value || typeof value !== 'object') return false;
    // 装成功了就不再猜：`changed: true` 说明 pnpm 真的跑完了。否则一句恰好含
    // 「ENOENT」「pnpm」的警告文本会把一次成功的安装再走一遍内置安装器。
    if (value.changed === true) return false;
    if (value.packageResult?.kind === 'pnpm-missing') return true;
    const text = `${value.packageResult?.output ?? ''}\n${value.packageResult?.diagnostic ?? ''}\n`
      + `${value.error?.diagnostic ?? ''}`;
    return /ENOENT/.test(text) && /\bpnpm\b/.test(text);
  }

  /** 抛出来的错误版本：`pnpm-missing`，或「operation-error + spawn pnpm ENOENT」。 */
  function isPnpmMissingError(error) {
    if (!error) return false;
    if (error.code === 'pnpm-missing') return true;
    const text = `${error.message ?? ''}\n${error.diagnostic ?? ''}`;
    return (error.code === 'operation-error' || error.code === undefined)
      && /ENOENT/.test(text) && /\bpnpm\b/.test(text);
  }

  /**
   * 跑一次安装：pnpm 优先，`pnpm-missing` 时改用内置安装器。
   *
   * @param {object} l link（`transport.call`）
   * @param {{spec: string, options: object, entry: object}} job
   * @returns {Promise<object>} ChangeResult 形状
   */
  async function runInstall(l, { spec, options, entry }) {
    try {
      const value = await pmCall(l, 'installBundle', { spec, options });
      if (!isPnpmMissing(value)) return value;
      onLog('plugin install: pnpm missing, using builtin installer', { spec });
    } catch (e) {
      if (!isPnpmMissingError(e)) throw e;
      onLog('plugin install: pnpm missing, using builtin installer', { spec });
    }
    entry.via = 'builtin';
    return runBuiltinInstall(l, { spec, options, entry });
  }

  /**
   * 内置安装器的一次安装。
   *
   * 失败**不抛**：桥把失败翻译成 `ChangeResult{application:'failed', error}`，
   * 这样界面拿到的文案与 pnpm 路径完全同源（`changeFailureText`），而不是一条
   * `[code] message` 的兜底字符串。
   *
   * @param {object} l link
   * @param {{spec: string, options: object, entry: object}} job
   * @returns {Promise<object>}
   */
  async function runBuiltinInstall(l, { spec, options, entry }) {
    let report;
    try {
      report = await installPluginImpl(spec, {
        registry: options.registry,
        profileDir: profileDir ?? defaultInstallProfileDir(),
        onLog: (event) => {
          // 阶段只用于文案（resolving → downloading → extracting → done），
          // 界面按 700ms 轮询，看到的是「正在干什么」，不是精确进度。
          if (typeof event?.stage === 'string') entry.stage = event.stage;
          onLog('plugin install stage', {
            spec, stage: event?.stage, name: event?.name, version: event?.version,
            index: event?.index, total: event?.total, message: event?.message,
          });
        },
      });
    } catch (e) {
      const code = e?.code || 'operation-error';
      const message = e?.message || String(e);
      entry.stage = 'done';
      onLog('plugin install (builtin) failed', { spec, code, message });
      return builtinFailure(spec, code, message);
    }

    const warnings = (report.warnings ?? []).map((w) => (typeof w === 'string' ? w : w.message ?? String(w)));
    let enabled = null;
    if (options.enabled !== false) {
      try {
        // 启用走插件管理器自己的 patch 写入：它知道这个包有没有 dsh.bundle、
        // 平台是否支持、有没有版本豁免。失败不算安装失败 —— 包已经在盘上了。
        enabled = await pmCall(l, 'setBundleEnabled', { name: report.root.name, enabled: true });
        if (enabled?.application === 'failed') {
          const code = enabled.error?.code ?? 'not-enabled';
          const diagnostic = typeof enabled.error?.diagnostic === 'string' ? `：${enabled.error.diagnostic}` : '';
          warnings.push(`已安装，但未能启用（${code}）${diagnostic}`);
          onLog('plugin install: enable refused', { spec, code });
        }
      } catch (e) {
        warnings.push(`已安装，但未能自动启用（${e?.code || 'plugin-manager'}）：${e?.message || e}`);
        onLog('plugin install: enable failed', { spec, code: e?.code, message: e?.message });
      }
    }

    entry.stage = 'done';
    const application = typeof enabled?.application === 'string'
      ? enabled.application
      : 'restart-required';
    const result = {
      changed: true,
      application: application === 'failed' ? 'restart-required' : application,
      stage: 'install',
      target: report.root.name,
      version: report.root.version,
      restartReason: application === 'applied' ? null : 'no-hmr',
      warnings: warnings.length > 0 ? warnings : null,
      bundle: { name: report.root.name, version: report.root.version, installed: report.installed },
      // 没有 pnpm 的 packageResult 可给，但界面会用它显示「这次是怎么装的」。
      packageResult: {
        kind: 'builtin',
        exitCode: 0,
        timedOut: false,
        truncated: false,
        logPath: null,
        output: `builtin installer: ${report.root.name}@${report.root.version}`,
        outputBytes: 0,
      },
    };
    onLog('plugin install (builtin) finished', {
      spec, name: report.root.name, version: report.root.version, packages: report.installed.length,
    });
    return result;
  }

  /**
   * 内置安装器失败 → ChangeResult。
   *
   * @param {string} spec
   * @param {string} code 失败码（见 installer/index.mjs 的表）
   * @param {string} message
   */
  function builtinFailure(spec, code, message) {
    return {
      changed: false,
      application: 'failed',
      stage: 'install',
      target: spec,
      error: { code, diagnostic: message },
      packageResult: {
        kind: code,
        exitCode: null,
        timedOut: false,
        truncated: false,
        logPath: null,
        output: message,
        outputBytes: message.length,
      },
    };
  }

  function handlePlugins(client, msg, id) {
    const op = typeof msg.op === 'string' ? msg.op : 'list';
    const fail = (e) => send(client, {
      t: 'error', id, code: e?.code || 'plugin-manager', message: e?.message || String(e),
    });

    switch (op) {
      case 'list': {
        // 三个都要：bundle 是「装了什么」，plugins 是「谁在跑」，registries 是
        // 「从哪装」。少一个界面就得自己再发一次请求，而列表刷新是高频动作。
        whenGateway((l) => Promise.all([
          pmCall(l, 'listBundles', {}),
          pmCall(l, 'listPlugins', {}),
          // 安装源读不出来不该让整张列表变空白：装插件是次要动作。
          pmCall(l, 'registries', {}).catch(() => null),
        ])).then(([bundles, plugins, registries]) => {
          const live = (plugins || []).map((p) => ({
            entryId: p.entryId,
            moduleName: p.moduleName,
            title: pickText(p.meta?.title) || p.moduleName || p.entryId,
            enabled: p.enabled === true,
            fiberPhase: p.fiberPhase ?? null,
            readOnlyReason: p.readOnlyReason ?? null,
          }));
          send(client, {
            t: 'plugins',
            op: 'list',
            v: {
              bundles: joinCatalog(bundles, plugins),
              plugins: live,
              registries: registries ?? null,
              at: Date.now(),
            },
            id,
          });
        }).catch(fail);
        return;
      }

      case 'detail': {
        const name = typeof msg.name === 'string' ? msg.name : '';
        if (!name) {
          send(client, { t: 'error', id, code: 'invalid-spec', message: 'detail needs a bundle name' });
          return;
        }
        whenGateway((l) => Promise.all([
          pmCall(l, 'listBundles', {}),
          pmCall(l, 'listPlugins', {}),
        ])).then(([bundles, plugins]) => {
          const one = (bundles || []).find((b) => b.name === name);
          if (!one) {
            send(client, { t: 'error', id, code: 'unknown-plugin', message: `no such bundle: ${name}` });
            return;
          }
          const [detail] = joinCatalog([one], plugins, { withParts: true });
          send(client, { t: 'plugins', op: 'detail', v: detail, id });
        }).catch(fail);
        return;
      }

      case 'install': startInstall(client, msg, id); return;

      case 'install-status': {
        const requestId = typeof msg.requestId === 'string' ? msg.requestId : '';
        send(client, {
          t: 'plugins', op: 'install-status', v: installSnapshot(requestId, installs.get(requestId)), id,
        });
        return;
      }

      case 'cancel': {
        const requestId = typeof msg.requestId === 'string' ? msg.requestId : '';
        const entry = installs.get(requestId);
        if (!entry) {
          // `cancelInstall` 对未知 id 也只回 `not-running`，但这一条不必再走一遍
          // 后端：桥自己就知道它没在跑。
          send(client, { t: 'plugins', op: 'cancel', v: { requestId, status: 'not-running' }, id });
          return;
        }
        whenGateway((l) => pmCall(l, 'cancelInstall', { requestId }))
          .then((v) => send(client, { t: 'plugins', op: 'cancel', v: { requestId, status: v?.status ?? 'cancelled' }, id }))
          .catch(fail);
        return;
      }

      case 'remove': {
        const name = typeof msg.name === 'string' ? msg.name : '';
        if (!name) {
          send(client, { t: 'error', id, code: 'invalid-spec', message: 'remove needs a bundle name' });
          return;
        }
        whenGateway((l) => pmCall(l, 'removeBundle', { name }))
          .then((v) => {
            invalidateSlotsCache(); // 装的包变了，UI 导出必须重算
            send(client, { t: 'plugins', op: 'remove', v: trimChangeResult(v), id });
          })
          .catch(fail);
        return;
      }

      case 'bundle-enabled': {
        const name = typeof msg.name === 'string' ? msg.name : '';
        if (!name) {
          send(client, { t: 'error', id, code: 'invalid-spec', message: 'bundle-enabled needs a bundle name' });
          return;
        }
        const enabled = msg.enabled === true;
        whenGateway((l) => pmCall(l, 'setBundleEnabled', { name, enabled }))
          .then((v) => {
            invalidateSlotsCache(); // 启停改变导出的输入（停用的包不再导出）
            send(client, { t: 'plugins', op: 'bundle-enabled', v: trimChangeResult(v), id });
          })
          .catch(fail);
        return;
      }

      case 'plugin-enabled': {
        // 载荷字段叫 `pluginId` 而不是 `id`：`id` 在这套帧里已经是「命令关联 id」，
        // 同名会让 `id` 既是回包地址又是插件名 —— 一条命令只能有一个 id。
        const pluginId = typeof msg.pluginId === 'string' ? msg.pluginId : '';
        if (!pluginId) {
          send(client, { t: 'error', id, code: 'invalid-spec', message: 'plugin-enabled needs a pluginId' });
          return;
        }
        const enabled = msg.enabled === true;
        whenGateway((l) => pmCall(l, 'setPluginEnabled', { id: pluginId, enabled }))
          .then((v) => {
            invalidateSlotsCache();
            send(client, { t: 'plugins', op: 'plugin-enabled', v: trimChangeResult(v), id });
          })
          .catch(fail);
        return;
      }

      default:
        send(client, { t: 'error', id, code: 'unknown-command', message: `unknown plugins op ${op}` });
    }
  }

  function handle(client, msg) {
    if (!msg || typeof msg !== 'object') {
      client.socket.destroy();
      return;
    }
    // `t` is the wire name; `type` is accepted because the Dart side's command
    // builders were written with `type` first and renaming them buys nothing.
    // Being strict here would turn a naming mismatch into "the socket just
    // closes after the handshake", which is a miserable thing to debug.
    const kind = typeof msg.t === 'string' ? msg.t : (typeof msg.type === 'string' ? msg.type : null);
    if (kind === null) {
      client.socket.destroy();
      return;
    }

    if (!client.ready) {
      if (kind !== 'hello') {
        reject(client, 'expected hello');
        return;
      }
      if (msg.proto !== PROTO) {
        reject(client, `unsupported proto ${msg.proto}`);
        return;
      }
      if (!tokenMatches(token, msg.token)) {
        reject(client, 'bad token');
        return;
      }
      client.ready = true;
      client.sessionId = typeof msg.sessionId === 'string' ? msg.sessionId : null;
      if (client.timer) { clearTimeout(client.timer); client.timer = null; }
      const l = ensureLink();
      // 会话是 hello 才带来的；同进程 transport 的流按会话订阅，补上就开流。
      // HTTP 版没有这个方法，可选调用即可。
      if (client.sessionId) l.transport?.setSession?.(client.sessionId);
      send(client, {
        t: 'welcome',
        proto: PROTO,
        sessionId: client.sessionId,
        models: Array.isArray(l.models) ? l.models : [],
        pid: process.pid,
      });
      onLog('client ready', { sessionId: client.sessionId });

      // Warm the catalogue once per process so the first surface does not have
      // to ask. Failure is not fatal: the UI still has its cached list.
      if (!modelsWarmed && client.sessionId) {
        modelsWarmed = true;
        Promise.resolve(l.loadModels({ sessionId: client.sessionId }))
          .then((r) => {
            if (r?.models?.length) broadcast({ t: 'models', v: r.models, selected: r.selected ?? null });
          })
          .catch((e) => onLog('models warm failed', e?.message || String(e)));
      }
      return;
    }

    switch (kind) {
      // ── 终端 ──────────────────────────────────────────────────────────────
      // 走独立通道而不是 rpc：终端是**双向流**，"一条命令一个回复" 表达不了。
      // sid（终端会话）与 id（命令 id）分开：id 由桥分配，混用会让 ack 认错对象。
      case 'pty.open': {
        const id = msg.id ?? null;
        const sid = typeof msg.sid === 'string' && msg.sid.length > 0 ? msg.sid : null;
        if (!sid) {
          send(client, { t: 'error', id, code: 'pty', message: 'pty.open needs sid' });
          return;
        }
        const mod = loadPty();
        if (!mod) {
          send(client, { t: 'error', id, code: 'pty-unavailable', message: ptyErrorText() });
          return;
        }
        try {
          // `sandbox: true`（工作台终端）只走 Linux 沙箱启动垫片；垫片缺失
          // （或文件不在）时返回错误帧，绝不回退 msg.shell / /system/bin/sh。
          // 未传 sandbox 的旧客户端保持原样（msg.shell 或 /system/bin/sh）。
          const defaultSh = '/system/bin/sh';
          const sandboxShell = typeof process.env.DSH_SANDBOX_SHELL === 'string' &&
            process.env.DSH_SANDBOX_SHELL.length > 0
            ? process.env.DSH_SANDBOX_SHELL
            : null;
          let shell;
          if (msg.sandbox === true) {
            if (!sandboxShell || !fs.existsSync(sandboxShell)) {
              send(client, {
                t: 'error',
                id,
                code: 'pty-sandbox-unavailable',
                message: 'Linux 沙箱启动器缺失（libdsh-sandbox-shell.so），请在「设置 → 沙箱设置」中重新安装或检查安装包',
              });
              return;
            }
            shell = sandboxShell;
          } else {
            shell = typeof msg.shell === 'string' && msg.shell ? msg.shell : defaultSh;
          }
          const term = mod.spawn(
            shell,
            Array.isArray(msg.args) ? msg.args.map(String) : [],
            {
              cols: clampInt(msg.cols, 2, 500, 80),
              rows: clampInt(msg.rows, 2, 300, 24),
              ...(typeof msg.cwd === 'string' && msg.cwd ? { cwd: msg.cwd } : {}),
              env: { ...process.env, TERM: 'xterm-256color', LANG: 'C.UTF-8' },
            },
          );
          const decoder = new StringDecoder('utf8');
          let bySid = terminals.get(client);
          if (!bySid) {
            bySid = new Map();
            terminals.set(client, bySid);
          }
          // 同 sid 重复打开：先送掉旧的，否则两个进程往同一块屏幕写。
          const old = bySid.get(sid);
          if (old) {
            try { old.term.kill(); } catch { /* already gone */ }
          }
          const entry = { term, decoder };
          bySid.set(sid, entry);

          term.onData((chunk) => {
            // bytes → string 在 Node 侧做：一个多字节字符可能被 read(2) 切开，
            // 交给 Dart 侧各自解码会变成两个 U+FFFD，中文输出碎成问号。
            let text;
            try {
              text = decoder.write(typeof chunk === 'string' ? Buffer.from(chunk) : chunk);
            } catch {
              return;
            }
            if (text.length > 0) send(client, { t: 'pty.data', sid, v: text });
          });

          term.onExit(({ exitCode, signal }) => {
            let tail = '';
            try { tail = decoder.end(); } catch { /* ignore */ }
            if (tail.length > 0) send(client, { t: 'pty.data', sid, v: tail });
            bySid.delete(sid);
            send(client, { t: 'pty.exit', sid, code: exitCode ?? 0, signal: signal ?? 0 });
          });

          send(client, { t: 'ack', id, sid, pid: term.pid });
        } catch (e) {
          send(client, { t: 'error', id, code: 'pty', message: e?.message || String(e) });
        }
        return;
      }

      case 'pty.input': {
        const entry = terminals.get(client)?.get(msg.sid);
        // 已关闭的终端收到输入是正常竞态（用户敲字时进程刚退出），静默丢弃
        // 比回一条错误更有用 —— 后者会在界面上闪一串红字。但 sid 根本不存在
        // 是接线错误，要留痕，否则「输入没反应」查不出原因。
        if (!entry) {
          if (!terminals.get(client)?.has(msg.sid)) onLog('pty.input for unknown sid', String(msg.sid));
          return;
        }
        try { entry.term.write(String(msg.v ?? '')); } catch { /* gone */ }
        return;
      }

      case 'pty.resize': {
        const entry = terminals.get(client)?.get(msg.sid);
        if (!entry) return;
        try {
          entry.term.resize(clampInt(msg.cols, 2, 500, 80), clampInt(msg.rows, 2, 300, 24));
        } catch { /* gone */ }
        return;
      }

      case 'pty.close': {
        const bySid = terminals.get(client);
        const entry = bySid?.get(msg.sid);
        if (!entry) return;
        bySid.delete(msg.sid);
        try { entry.term.kill(); } catch { /* already exited */ }
        return;
      }

      case 'ping':
        send(client, { t: 'pong', id: msg.id ?? null });
        return;

      // ── 插件管理 ──────────────────────────────────────────────────────────
      // 一条命令一族 op（`{t:'plugins', op:'list'|'install'|…}`），而不是给每个
      // 动作各开一条 `t`：它们共享同一份 requestId 生命周期与错误码约定，拆开
      // 之后「装到一半的进度」就要跨命令传状态。
      //
      // 挂 whenGateway 的理由与 `sessions` 相同：pluginManager 是 dsh 的
      // profile 服务，后端 attach 之前它压根不存在。
      case 'plugins':
        handlePlugins(client, msg, msg.id ?? null);
        return;

      // ── 插件 UI 导出 ────────────────────────────────────────────────────
      // 一条独立的命令而不是 `plugins` 的一个 op：它不走 pluginManager 的其它
      // op 共享的 requestId 生命周期，回包是一个可能几百 KB 的 IR 载荷，而
      // Flutter 侧对它的处理（替换 SlotBundle）也与插件管理界面无关。
      case 'slots':
        handleSlots(client, msg, msg.id ?? null);
        return;

      // 界面把一次插件 UI 事件送回来（输入框变了、列表项被拖到新位置）。
      // 派发到 JS 侧的那个 handler，再把**受影响那一条**重渲染后广播出去。
      //
      // 为什么不整包重导：打字时每 150ms 一次，一次全量导出要重新 loadPlugin
      // 40 个包（秒级），而且会把用户正在输入的组件实例整个换掉 —— 输入框焦点
      // 与光标位置全丢。这里只重渲染那一条，界面侧替换一个条目。
      case 'slots-event': {
        const id = msg.id ?? null;
        if (typeof msg.eventId !== 'string' || !msg.eventId) {
          send(client, { t: 'error', id, code: 'slots-event', message: 'slots-event needs eventId' });
          return;
        }
        dispatchSlotEvent(msg.eventId, msg.payload && typeof msg.payload === 'object' ? msg.payload : {})
          .then((r) => {
            if (!r.ok) {
              send(client, { t: 'error', id, code: r.code || 'slots-event', message: r.message || 'event failed' });
              return;
            }
            if (r.ir && r.slot) {
              patchSlotsCache(r.slot, r.index, r.ir);
              broadcast({ t: 'slots-patch', v: { slot: r.slot, index: r.index, ir: r.ir } });
            }
            send(client, { t: 'slots-event', id, v: { ok: true, slot: r.slot ?? null, stale: !!r.stale } });
          })
          .catch((e) => send(client, {
            t: 'error', id, code: e?.code || 'slots-event', message: e?.message || String(e),
          }));
        return;
      }

      // ── 网页视图的反向命令（返回键）─────────────────────────────────────
      // 一条命令一族 op，与 `plugins` / `pty` 同一套风格：`{t:'webview', op:'back',
      // viewId}`。帧的形状没有新东西 —— requestId（`id`）、`v` 载荷、`error` 回包
      // 全沿用既有约定，所以 Dart 侧那条 `request()` 直接就能用。
      //
      // 为什么需要反向命令：返回键先到**原生**（Activity 的 onBackPressed），而
      // 导航历史的真相在**插件**那一侧（`BrowserNavigation.entries/index`）。原生
      // 直接 `webView.goBack()` 的话，插件会把这次回退当成一次新的导航继续往后
      // 追加，历史越走越偏（[A,B] 按一次返回变成 [A,B,A]）。所以原生把意图送到
      // 这里，由这里调插件自己的 `goBack(tabId)`，再由它重建 iframe → 新 IR →
      // Flutter 下发 `navigate` → 原生 WebView 真的后退一步。只有**没有控制器**
      // 时才退回原生 goBack（见 `requestViewBack` 的 code 表）。
      //
      // `handled:false` 是正常回包（不是 `error`）：Dart 侧要按 `code` 分派下一步，
      // 而"这块视图没有插件控制器"恰恰是最常见的一支。
      case 'webview': {
        const id = msg.id ?? null;
        const op = typeof msg.op === 'string' && msg.op ? msg.op : 'back';
        if (op !== 'back') {
          send(client, { t: 'error', id, code: 'webview', message: `unknown webview op ${op}` });
          return;
        }
        const viewId = typeof msg.viewId === 'string' ? msg.viewId.trim() : '';
        if (!viewId) {
          send(client, { t: 'error', id, code: 'webview', message: 'webview back needs a viewId' });
          return;
        }
        Promise.resolve()
          .then(() => requestWebviewBack(viewId))
          .then((r) => {
            if (r.ir && r.slot) {
              patchSlotsCache(r.slot, r.index, r.ir);
              broadcast({ t: 'slots-patch', v: { slot: r.slot, index: r.index, ir: r.ir } });
            }
            if (!r.handled) onLog('webview back not handled', { viewId, code: r.code ?? null });
            send(client, {
              t: 'webview',
              op: 'back',
              id,
              v: {
                handled: r.handled === true,
                code: r.code ?? null,
                slot: r.slot ?? null,
                index: r.index ?? null,
                stale: r.stale === true,
              },
            });
          })
          .catch((e) => send(client, {
            t: 'error', id, code: e?.code || 'webview', message: e?.message || String(e),
          }));
        return;
      }

      // 反向请求的回程（`host.request` 的应答）。`rid` 由 Node 侧生成并随请求
      // 发出，界面原样带回；未知 rid 静默丢弃（重复回包 / 超时后才到）。
      case 'host.reply': {
        const settled = hostRequests.resolve(msg.rid, msg.ok !== false, msg.value, msg.error ?? null);
        if (!settled) onLog('host.reply for unknown rid', String(msg.rid).slice(0, 8));
        return;
      }
      case 'models': {
        const id = msg.id ?? null;
        whenGateway((l) => l.loadModels({ sessionId: msg.sessionId || client.sessionId }))
          .then((r) => {
            send(client, { t: 'models', v: r?.models || [], selected: r?.selected ?? null, id });
          })
          .catch((e) => send(client, { t: 'error', id, code: 'models', message: e?.message || String(e) }));
        return;
      }

      // 通用 RPC 直通：`{t:'rpc', ns:'session', method:'create', args:{}}`
      // 走的是与 session.list 相同的一条路（`transport.call('ns.method')`），
      // 所以同进程与 HTTP 兜底两种载体都覆盖。
      //
      // 为什么需要它：桥原先只认 7 条命令，每加一个界面能力（新建会话、列目录、
      // 读文件）都要改 Node 侧并重启——而这些东西 dsh 本来就有 RPC。直通之后
      // 界面与后端的契约就是 dsh 自己的 RPC 表，不用在中间再造一层。
      //
      // 边界在 `transport.call` 那一侧：越权、参数校验、错误码都由 dsh 判定，
      // 这里只做搬运，不解释结果。
      case 'rpc': {
        const id = msg.id ?? null;
        if (typeof msg.ns !== 'string' || typeof msg.method !== 'string') {
          send(client, { t: 'error', id, code: 'rpc', message: 'rpc needs string ns and method' });
          return;
        }
        whenGateway((l) => l.transport.call(`${msg.ns}.${msg.method}`, msg.args ?? {}))
          .then((r) => {
            if (!r?.ok) {
              send(client, {
                t: 'error',
                id,
                code: r?.error?.code || 'rpc',
                message: r?.error?.message || `${msg.ns}.${msg.method} failed`,
              });
              return;
            }
            send(client, { t: 'rpc', ns: msg.ns, method: msg.method, v: r.value ?? null, id });
          })
          .catch((e) => send(client, {
            t: 'error', id, code: e?.code || 'rpc', message: e?.message || String(e),
          }));
        return;
      }

      // 归档集合的初始基线。归档状态不存在于 `SessionSummary` 里，也不在
      // `session.list` 里，它是 workspace registry 的一份独立集合；`workspace/follow`
      // 是 stream（不是 unary），所以这里直接开流读第一帧 baseline，读完关掉。
      case 'workspace-state': {
        const id = msg.id ?? null;
        whenGateway(() => readWorkspaceState())
          .then((v) => send(client, { t: 'workspace-state', id, v }))
          .catch((e) => send(client, {
            t: 'error', id, code: e?.code || 'workspace-state', message: e?.message || String(e),
          }));
        return;
      }

      case 'sessions': {
        // 会话列表是唯一一个 session-link 没有包装的调用：直接用 transport，
        // 这样两种载体走的是同一条路（inproc 侧由方言表装成 {_request:{}}）。
        const id = msg.id ?? null;
        whenGateway((l) => l.transport.call('session.list', {}))
          .then((r) => {
            if (!r?.ok) {
              send(client, {
                t: 'error', id,
                code: r?.error?.code || 'sessions',
                message: r?.error?.message || 'session.list failed',
              });
              return;
            }
            send(client, { t: 'sessions', v: r.value?.items || [], id });
          })
          .catch((e) => send(client, { t: 'error', id, code: 'sessions', message: e?.message || String(e) }));
        return;
      }

      case 'prompt': {
        const id = msg.id ?? null;
        stats.prompts += 1;
        // `session.prompt` is durable admission: it resolves with
        // {accepted:true} and the actual reply arrives on the event stream.
        // Awaiting it here would hang the command for the length of a turn.
        whenGateway((l) => l.send({
            sessionId: msg.sessionId || client.sessionId,
            text: msg.text,
            mode: msg.mode || 'queue',
            // A model id here triggers `session.selectModel` on the Node side
            // before the prompt; the wire has no model field on session.prompt.
            model: msg.model ?? null,
            signal: null,
          }))
          .then((value) => send(client, { t: 'ack', id, value: value ?? null }))
          .catch((e) => send(client, {
            t: 'error', id, code: e?.code || 'prompt', message: e?.message || String(e),
          }));
        return;
      }

      case 'cancel': {
        const id = msg.id ?? null;
        const l = ensureLink();
        stats.cancels += 1;
        Promise.resolve(l.cancel(msg.sessionId || client.sessionId))
          .then((value) => send(client, { t: 'ack', id, value: value ?? null }))
          .catch((e) => send(client, { t: 'error', id, code: e?.code || 'cancel', message: e?.message || String(e) }));
        return;
      }

      case 'answer': {
        const id = msg.id ?? null;
        const l = ensureLink();
        Promise.resolve(l.answerQuestion({
          rpcId: msg.rpcId,
          sessionId: msg.sessionId || client.sessionId,
          answers: Array.isArray(msg.answers) ? msg.answers : [],
        }))
          .then((r) => {
            if (r && r.ok === false) {
              send(client, {
                t: 'error', id,
                code: r.reason || 'answer',
                message: `answer not applied: ${r.reason || 'unknown'}`,
              });
            } else {
              send(client, { t: 'ack', id, value: r ?? null });
            }
          })
          .catch((e) => send(client, { t: 'error', id, code: e?.code || 'answer', message: e?.message || String(e) }));
        return;
      }

      case 'approval': {
        const id = msg.id ?? null;
        const l = ensureLink();
        stats.approvals += 1;
        Promise.resolve(l.resolveApproval({
          callId: msg.callId,
          approvalId: msg.approvalId,
          allow: msg.allow === true,
          sessionId: msg.sessionId || client.sessionId,
        }))
          .then((r) => {
            if (r && r.ok === false) {
              send(client, {
                t: 'error', id,
                code: r.reason || 'approval',
                message: `approval not applied: ${r.reason || 'unknown'}`,
              });
            } else {
              send(client, { t: 'ack', id, value: r ?? null });
            }
          })
          .catch((e) => send(client, { t: 'error', id, code: e?.code || 'approval', message: e?.message || String(e) }));
        return;
      }

      default:
        send(client, { t: 'error', code: 'unknown-command', message: `unknown command ${kind}` });
    }
  }

  // ---- lifecycle ---------------------------------------------------------
  function listen() {
    if (started) return Promise.resolve(api);
    started = true;

    const dir = path.dirname(socketPath);
    fs.mkdirSync(dir, { recursive: true });
    try { fs.chmodSync(dir, 0o700); } catch { /* app dirs are already 0700 */ }

    // A socket file left by a killed process makes listen() fail with
    // EADDRINUSE, and "restart the app" is not an acceptable fix.
    try { fs.unlinkSync(socketPath); } catch (e) { if (e.code !== 'ENOENT') throw e; }

    return new Promise((resolve, reject) => {
      server = net.createServer(onConnection);
      server.on('error', (e) => {
        onLog('server error', e?.message);
        if (!closed) reject(e);
      });
      server.listen(socketPath, () => {
        try { fs.chmodSync(socketPath, 0o600); } catch { /* best effort */ }
        if (tokenPath) {
          try { atomicWriteJson(tokenPath, { token, proto: PROTO, pid: process.pid }); }
          catch (e) { onLog('token write failed', e?.message); }
        }
        if (endpointPath) {
          try {
            atomicWriteJson(endpointPath, {
              proto: PROTO, socket: socketPath, token, pid: process.pid, app: 'dsh-harness',
            });
          } catch (e) { onLog('endpoint write failed', e?.message); }
        }
        onLog('listening', { socketPath });
        resolve(api);
      });
    });
  }

  function close() {
    if (closed) return Promise.resolve();
    closed = true;
    for (const c of clients) {
      try { c.socket.destroy(); } catch { /* ignore */ }
    }
    clients.clear();
    try { link?.stop?.(); } catch (e) { onLog('link stop failed', e?.message); }
    link = null;
    return new Promise((resolve) => {
      if (!server) {
        cleanupFiles();
        resolve();
        return;
      }
      server.close(() => { cleanupFiles(); resolve(); });
      // close() waits for open connections; they are destroyed above, but a
      // wedged handle must not block shutdown forever.
      setTimeout(() => { cleanupFiles(); resolve(); }, 1_000).unref?.();
    });
  }

  function cleanupFiles() {
    try { fs.unlinkSync(socketPath); } catch { /* already gone */ }
    if (endpointPath) { try { fs.unlinkSync(endpointPath); } catch { /* ignore */ } }
  }

  const api = {
    token,
    socketPath,
    listen,
    close,
    /** 同进程后端起来之后接上（可在 listen 之前或之后调用）。 */
    attachGateway,
    /** 后端没起来时让 UI 知道，而不是留一个沉默的 socket。 */
    notifyBackendFailure,
    get link() { return link; },
    get transportKind() { return inproc ? 'inproc' : 'http'; },
    /** Test hook: push a view as if the host emitted it. */
    _emit: (view) => broadcast({ t: 'event', v: view }),
    /** Test hook: 走一次反向请求（真实路径是插件调 ctx.clipboard）。 */
    _hostRequest: (method, params, o) => hostRequests.request(method, params, o),
    _hostRequestStats: () => hostRequests.stats(),
    _state: (state) => broadcast({ t: 'state', v: state }),
    stats: () => ({ ...stats, clients: clients.size }),
    clientCount: () => clients.size,
  };
  return api;
}

export default createBridgeServer;
