// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

/**
 * 「确认方式」的真正实现：在每一次会改变手机状态的工具调用**之前**走一次运行时
 * 的用户审批（`@deepseek-ai/dsh-user-approval` 的 `ApprovalService.request`）。
 *
 * ## 三档语义
 *
 * | `confirm` | 行为 |
 * |---|---|
 * | `always`  | 直接执行，不请求审批 |
 * | `session` | 每个会话（`agent.session.id`）只审批一次，通过后该会话内不再问 |
 * | `each`    | 每次状态变更类调用都审批（默认，最安全） |
 *
 * 只读类工具（`phone_screen` / `phone_apps` / `phone_screenshot` / `virtual_screen`）
 * **从不审批**：它们不改变手机状态，而模型几乎每一步都要先读一次屏 —— 给读屏加
 * 审批只会训练用户无脑点「允许」，把真正危险的调用一起稀释掉。
 *
 * ## 为什么这份逻辑在 JS 而不是原生
 *
 * 审批的答案来自 Flutter 的审批卡片（`approval` 帧 → `BridgeCommand.approval`），
 * 而「当前这一轮有没有开着的 turn」「会话 id 是什么」只有运行时知道。原生侧看不到
 * 这些，它能做的只是执行动作。所以：**JS 负责问，原生负责做**，原生在派发前仍然
 * 会再查一次受保护名单（审批通过 ≠ 允许碰受保护应用）。
 *
 * ## 失败即拒绝
 *
 * * 审批服务不在组合里（`ctx.get('approval')` 为 undefined）、请求抛错、或返回了
 *   不在词表里的值 → `phone-approval-unavailable`，动作**不执行**。
 * * 用户点「拒绝」/取消 → `phone-approval-denied`，动作不执行。
 *
 * 绝不把「没问成」吞成「已允许」—— 那是这一层最坏的一种 bug：界面看起来在保护
 * 用户，实际什么都没拦。
 *
 * @module phone/approval
 */

import { PhoneToolError } from './client.mjs';

/** 三档确认方式。与 Kotlin 侧 `PhoneSettings.CONFIRM_*` 必须一致。 */
export const CONFIRM = Object.freeze({
  EACH: 'each',
  SESSION: 'session',
  ALWAYS: 'always',
});

/**
 * 不改变手机状态的工具：读屏、列应用、截图、看小窗。
 *
 * 用 `Set` 而不是在工具定义里加字段：新增工具时漏标一个布尔字段的后果是
 * 「悄悄不用审批」，而漏加进这个集合的后果只是「多问一次」—— 失败方向相反。
 */
export const READ_ONLY_TOOLS = Object.freeze(new Set([
  'phone_screen',
  'phone_apps',
  'phone_screenshot',
  'virtual_screen',
]));

/** 动作名（中文）与参数摘要。给用户看的，所以要短、要具体。 */
const ACTIONS = Object.freeze({
  phone_tap: {
    label: '点击屏幕',
    detail: (args) => `坐标 (${number(args.x)}, ${number(args.y)})`,
  },
  phone_swipe: {
    label: '滑动屏幕',
    detail: (args) => {
      const from = args?.from ?? {};
      const to = args?.to ?? {};
      return `从 (${number(from.x)}, ${number(from.y)}) 滑到 (${number(to.x)}, ${number(to.y)})，`
        + `${number(args?.durationMs ?? 300)}ms`;
    },
  },
  phone_text: {
    label: '写入文本',
    // 刻意**不**回显文本内容：它可能是密码、验证码或一段私人消息，而审批卡片
    // 会被截图、会进会话记录。长度足够让用户判断「这是不是我刚让它做的事」。
    detail: (args) => `往当前输入框写入 ${String(args?.text ?? '').length} 个字符`,
  },
  phone_key: {
    label: '发送按键',
    detail: (args) => `按键 ${String(args?.key ?? '')}`,
  },
  phone_open_app: {
    label: '启动应用',
    detail: (args) => `应用「${String(args?.app ?? '')}」`,
  },
  virtual_open: {
    label: '打开小窗',
    detail: (args) => {
      const size = args?.width === undefined || args?.height === undefined
        ? ''
        : `，${number(args.width)}x${number(args.height)}`;
      return `应用「${String(args?.app ?? '')}」${size}`;
    },
  },
  virtual_close: {
    label: '关闭小窗',
    detail: () => '释放当前小窗',
  },
  virtual_tap: {
    label: '点击小窗',
    detail: (args) => `小窗坐标 (${number(args.x)}, ${number(args.y)})`,
  },
  virtual_swipe: {
    label: '滑动小窗',
    detail: (args) => {
      const from = args?.from ?? {};
      const to = args?.to ?? {};
      return `小窗内从 (${number(from.x)}, ${number(from.y)}) 滑到 (${number(to.x)}, ${number(to.y)})`;
    },
  },
  virtual_text: {
    label: '在小窗输入',
    detail: (args) => `写入 ${String(args?.text ?? '').length} 个 ASCII 字符`,
  },
  virtual_key: {
    label: '向小窗发送按键',
    detail: (args) => `按键 ${String(args?.key ?? '')}`,
  },
});

/** 坐标可能来自 JSON 的数字/字符串，统一成短整数展示；坏值原样显示，别装作没事。 */
function number(value) {
  const n = Number(value);
  return Number.isFinite(n) ? String(Math.round(n)) : String(value ?? '?');
}

/**
 * 生成审批文案。
 *
 * 必须包含三样东西（用户要在**不看对话**的情况下判断该不该允许）：
 *   1. 动作名 —— 要干什么；
 *   2. 关键参数 —— 对哪里、用什么值；
 *   3. 当前前台包名 —— 现在这块屏上是哪个应用（点错应用是最常见的误操作）。
 *
 * @param {string} tool 工具名。
 * @param {object} args 模型给的参数。
 * @param {string} foreground 当前前台包名，空串表示读不到（无障碍没开）。
 * @returns {string} 一句话中文说明。
 */
export function buildApprovalReason(tool, args, foreground) {
  const action = ACTIONS[tool];
  const label = action === undefined ? tool : action.label;
  const detail = action === undefined ? '' : action.detail(args ?? {});
  const parts = [`手机助手要「${label}」`];
  if (detail !== '') parts.push(detail);
  parts.push(foreground === '' ? '当前前台包名未知（无障碍未开启）' : `当前前台 ${foreground}`);
  return `${parts.join('；')}。允许这一次吗？`;
}

/**
 * 造一个审批闸门。
 *
 * @param {{
 *   readSettings: () => {confirm?: string},
 *   resolveApproval: () => ({request: Function}|undefined),
 *   foreground: () => Promise<string>,
 * }} options
 *   `readSettings` 读 `phone-settings.json`（真值在原生侧，见 client.mjs）；
 *   `resolveApproval` 通常就是 `() => ctx.get('approval')`；
 *   `foreground` 问一次原生「当前前台包名」，失败要自己吞掉返回空串。
 * @returns {{ensure: (input: {tool: string, args: object, exec?: object}) => Promise<void>}}
 */
export function createApprovalGate(options) {
  const readSettings = options.readSettings;
  const resolveApproval = options.resolveApproval;
  const foreground = options.foreground;

  /**
   * 已经批准过的会话 id。
   *
   * 进程内缓存（不落盘）：MediaProjection 式的「授权一次」本来就只在这次运行时
   * 有效，重启后重新问一次是正确行为。上限 256：一个长期运行的进程会见到很多
   * 会话，不清会让这个集合一直长；清掉最老的只会导致「多问一次」。
   */
  const approvedSessions = new Map();

  function rememberSession(sessionId) {
    if (typeof sessionId !== 'string' || sessionId === '') return;
    approvedSessions.set(sessionId, true);
    if (approvedSessions.size > 256) {
      const oldest = approvedSessions.keys().next();
      if (!oldest.done) approvedSessions.delete(oldest.value);
    }
  }

  function confirmMode() {
    let settings;
    try {
      settings = readSettings();
    } catch {
      // 设置文件读不出来（缺失/半截）：按最安全的档位处理。原生侧同样会退回
      // `each`，两边保持一致，不会出现「JS 不问、原生以为问过了」。
      return CONFIRM.EACH;
    }
    const value = settings?.confirm;
    return value === CONFIRM.ALWAYS || value === CONFIRM.SESSION ? value : CONFIRM.EACH;
  }

  return {
    /**
     * 执行前的必经一步。
     *
     * @throws {PhoneToolError} `phone-approval-denied` / `phone-approval-unavailable`
     */
    async ensure({ tool, args, exec }) {
      if (READ_ONLY_TOOLS.has(tool)) return;

      const mode = confirmMode();
      if (mode === CONFIRM.ALWAYS) return;

      const agent = exec?.agent;
      const sessionId = agent?.session?.id;
      if (mode === CONFIRM.SESSION && typeof sessionId === 'string' && approvedSessions.has(sessionId)) {
        return;
      }

      const approval = resolveApproval();
      if (approval === undefined || approval === null || typeof approval.request !== 'function') {
        throw new PhoneToolError(
          'phone-approval-unavailable',
          '当前运行时没有审批服务，无法按你的「确认方式」征求同意；这次操作没有执行。'
            + '请重启应用让运行时重新加载插件，或在「设置 → 手机助手 → 确认方式」里改成「始终免确认」',
        );
      }
      if (agent === undefined || agent === null) {
        // 没有 agent 就没有 session/turn，审批服务会直接拒绝。这里给出更直白的
        // 原因：它通常意味着这个调用不是由模型在会话里发起的（脚本/测试）。
        throw new PhoneToolError(
          'phone-approval-unavailable',
          '这次工具调用不在任何会话里，审批卡片无处显示，操作没有执行',
        );
      }

      let foregroundPackage = '';
      try {
        const value = await foreground();
        foregroundPackage = typeof value === 'string' ? value : '';
      } catch {
        // 读不到前台包名不该让审批失败：少一句上下文远好于直接拦掉动作。
        foregroundPackage = '';
      }

      const reason = buildApprovalReason(tool, args, foregroundPackage);
      let outcome;
      try {
        outcome = await approval.request({
          agent,
          toolName: tool,
          ...(exec?.callId === undefined ? {} : { callId: exec.callId }),
          reason,
          ...(exec?.signal === undefined ? {} : { signal: exec.signal }),
        });
      } catch (error) {
        throw new PhoneToolError(
          'phone-approval-unavailable',
          `审批服务调用失败：${String(error?.message ?? error)}。这次操作没有执行`,
          { cause: error },
        );
      }

      if (outcome === 'allowed-once') {
        if (mode === CONFIRM.SESSION) rememberSession(sessionId);
        return;
      }
      if (outcome === 'rejected') {
        throw new PhoneToolError(
          'phone-approval-denied',
          `用户拒绝了这次操作：${reason}。不要再重试同一个动作 —— 停下来问用户接下来要做什么`,
        );
      }
      if (outcome === 'cancelled') {
        throw new PhoneToolError(
          'phone-approval-denied',
          `这次操作在用户答复前被取消：${reason}。需要时重新发起`,
        );
      }
      // 任何其它值（含 'unavailable' 和越界的字符串）都是「没得到明确同意」。
      throw new PhoneToolError(
        'phone-approval-unavailable',
        `审批没有给出明确结果（${String(outcome)}），这次操作没有执行`,
      );
    },
  };
}
