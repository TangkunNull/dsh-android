// 宿主 → Flutter 的反向请求总线。
//
// ── 为什么需要它 ────────────────────────────────────────────────────────────
// 插件跑在 Node 里，`ctx.clipboard.readText()` 最终要落到 Android 的
// `ClipboardManager` 上 —— 而 ClipboardManager 只在 Flutter 那侧的进程里有。
// 桥协议从建立之初就是**单向命令**（Flutter 发 NDJSON 命令，Node 回帧），
// 没有「Node 主动问 Flutter 一句并等回答」的形状。
//
// 所以这里补的是**一条腿**，不是一套新协议：
//   * 请求方向复用已有的 `event` 帧（`{t:'event', v:{kind:'host.request'}}`），
//     与后端 push 给 UI 的其它事件走同一条广播通道；
//   * 回程只有一条小帧 `{t:'host.reply', rid, ok, value|error}`，按 rid 关联。
// 两条都在 bridge-server 的 handle() 里，加起来不到 40 行。刻意不新造
// req/res 命令族：那会变成第二套 id 生命周期、第二套超时、第二套错误码，
// 而这里需要的东西只有一个 —— 一次往返。
//
// ── 没有 UI 在听怎么办 ──────────────────────────────────────────────────────
// 构建期（tools/*.mjs）与 harness 探针里没有 Flutter 侧，transport 是 null。
// 这时 request() 立刻以 E_NO_UI 拒绝，**不等待**：等一个永远不会来的回包会把
// 一次导出从 2 秒拖成 30 秒，而结论是一样的（没有 UI 就没有剪贴板）。
import { randomUUID } from 'node:crypto';

/** 默认往返预算。剪贴板是一次本地 IPC，3 秒已经宽松到只在真挂死时触发。 */
export const DEFAULT_HOST_REQUEST_TIMEOUT_MS = 3_000;

export class HostRequestError extends Error {
  constructor(message, { code = 'E_HOST_REQUEST', method = '', detail = null } = {}) {
    super(message);
    this.name = 'HostRequestError';
    this.code = code;
    this.method = method;
    this.detail = detail;
  }
}

/**
 * 反向请求总线。
 *
 * @param {object} [opts]
 * @param {Function|null} [opts.transport] `(rid, method, params) => void`：
 *        把一帧 `host.request` 写出去。返回 false 表示没有可用的界面连接。
 * @param {Function} [opts.now] 时钟（测试可注入）
 */
export function createHostRequestBus({ transport = null, notifyTransport = null, now = Date.now } = {}) {
  /** rid -> {resolve, reject, timer, method, at} */
  const pending = new Map();
  const stats = { sent: 0, ok: 0, failed: 0, timedOut: 0, noUi: 0, notified: 0 };
  let send = transport;
  let notify = notifyTransport;

  const settle = (rid, fn) => {
    const entry = pending.get(rid);
    if (!entry) return false;
    pending.delete(rid);
    clearTimeout(entry.timer);
    fn(entry);
    return true;
  };

  const bus = {
    /** 换 transport：桥在 listen 之后才有连接可用。 */
    setTransport(fn) {
      send = fn;
    },
    /**
     * 向界面推一条**不需要回答**的宿主事件。
     *
     * 和 `request()` 的区别只有一点：不等回包、不占 rid、不设超时。剪贴板那种
     * "问一句要答案"的走 request；「现在有几条待处理交互」这种广播走这里。
     * 两者发的都是 `{t:'event', v:{kind, ...}}`，界面侧只有一个 event 通道。
     *
     * @param {string} kind 事件类型（`host.pendingInteractions`）
     * @param {object} [payload]
     * @returns {boolean} 有没有界面收到（false = 没人听，调用方不必重试）
     */
    notify(kind, payload = {}) {
      if (typeof notify !== 'function') return false;
      try {
        const accepted = notify({ kind, ...payload }) !== false;
        if (accepted) stats.notified += 1;
        return accepted;
      } catch {
        return false;
      }
    },

    /** 换 notify transport（桥在 listen 之后才有广播通道）。 */
    setNotifyTransport(fn) {
      notify = fn;
    },

    /** 现在有没有界面在听（没有就别白等）。 */
    get available() {
      return typeof send === 'function';
    },
    get pendingCount() {
      return pending.size;
    },
    stats: () => ({ ...stats }),

    /**
     * 向界面发一次请求并等回包。
     *
     * @param {string} method 界面侧的方法名（`clipboardGet` / `clipboardSet`）
     * @param {object} [params]
     * @param {object} [opts]
     * @param {number} [opts.timeoutMs]
     * @returns {Promise<unknown>} 界面侧 `value`
     */
    request(method, params = {}, { timeoutMs = DEFAULT_HOST_REQUEST_TIMEOUT_MS } = {}) {
      if (typeof send !== 'function') {
        stats.noUi += 1;
        return Promise.reject(new HostRequestError(
          `no UI attached for host request ${method}`, { code: 'E_NO_UI', method },
        ));
      }
      const rid = randomUUID();
      stats.sent += 1;
      return new Promise((resolve, reject) => {
        const timer = setTimeout(() => {
          const hit = settle(rid, () => {});
          if (!hit) return;                        // 已被 host.reply 结算
          stats.timedOut += 1;
          reject(new HostRequestError(
            `host request ${method} timed out after ${timeoutMs}ms`, { code: 'E_TIMEOUT', method },
          ));
        }, timeoutMs);
        // 注意**不** unref：这个 timer 是请求超时的唯一触发源，unref 之后
        // 事件循环一空就退出，await 它的调用方会永远等下去（node --test 报的
        // "Promise resolution is still pending but the event loop has already
        // resolved"）。超时上限 3 秒，最坏情况只多活 3 秒。
        pending.set(rid, { resolve, reject, timer, method, at: now() });
        let accepted = false;
        try {
          accepted = send(rid, method, params) !== false;
        } catch (e) {
          settle(rid, () => {});
          stats.failed += 1;
          reject(new HostRequestError(
            `host request ${method} could not be sent: ${e?.message ?? e}`,
            { code: 'E_NO_UI', method },
          ));
          return;
        }
        if (!accepted) {
          settle(rid, () => {});
          stats.noUi += 1;
          reject(new HostRequestError(
            `no UI attached for host request ${method}`, { code: 'E_NO_UI', method },
          ));
        }
      });
    },

    /**
     * 界面回包。`ok === false` 用界面给的 code/message 拒绝。
     *
     * 未知 rid 返回 false（重复回包 / 超时后才到）：上层只记一行日志，
     * 不抛 —— 迟到的回包不是错误，只是没用了。
     */
    resolve(rid, ok, value, error = null) {
      if (typeof rid !== 'string' || !rid) return false;
      return settle(rid, (entry) => {
        if (ok === false) {
          stats.failed += 1;
          entry.reject(new HostRequestError(
            error?.message || `host request ${entry.method} failed`,
            { code: error?.code || 'E_HOST_ERROR', method: entry.method, detail: error ?? null },
          ));
          return;
        }
        stats.ok += 1;
        entry.resolve(value ?? null);
      });
    },

    /** 关闭时把在途请求全部拒掉，别让它们的 promise 悬着。 */
    dispose() {
      for (const rid of [...pending.keys()]) {
        settle(rid, (entry) => entry.reject(new HostRequestError(
          'host request bus disposed', { code: 'E_DISPOSED', method: entry.method },
        )));
      }
    },
  };
  return bus;
}

export default { createHostRequestBus, HostRequestError, DEFAULT_HOST_REQUEST_TIMEOUT_MS };
