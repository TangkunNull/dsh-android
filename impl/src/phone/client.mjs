// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

/**
 * 「手机助手」本地端点的客户端。
 *
 * 原生侧（`ai.dsh.harness.phone.PhoneToolServer`）在 `127.0.0.1:<随机端口>` 上开
 * 一个只认 Bearer token 的 HTTP 服务，把 `{port, token, pid}` 原子写到
 * `filesDir/phone.endpoint.json`。这个模块只做三件事：找到端点文件、带上 token
 * 发一次 `POST /tools/call`、把三类失败归一成稳定的错误码。
 *
 * ## 为什么用 `node:http` 而不是 `fetch`
 *
 * 设备上的 libnode 是 nodejs-mobile 定制构建，`fetch` 是否存在取决于构建开关；
 * `node:http` 是核心模块，一定在。而且超时要精确控制到「看门狗把连接掐掉」，
 * 用 `req.setTimeout` 比给 `AbortController` 掐时间更直接。
 *
 * ## 三个错误码
 *
 * * `phone-not-enabled` —— 端点文件不存在，或服务端说总开关没开。**用户能自己修**：
 *   去「设置 → 手机助手」打开开关。
 * * `phone-a11y-off` —— 无障碍服务没连上。用户能自己修：去系统设置打开。
 * * `phone-unavailable` —— 连不上 / 超时 / token 不匹配 / 返回不是 JSON。这一条
 *   意味着运行时或服务进程状态异常，模型重试没有意义。
 *
 * 服务端还可能返回更细的码（`phone-app-protected`、`phone-screenshot-mode-pending`
 * 等），一律原样透传：它们都带着可执行的中文说明，比归并成一个大类有用。
 */

import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';

/** 稳定错误码。任何新增码都要同时更新这里与 Kotlin 侧的 `PhoneActionException`。 */
export const PHONE_ERROR = Object.freeze({
  NOT_ENABLED: 'phone-not-enabled',
  A11Y_OFF: 'phone-a11y-off',
  UNAVAILABLE: 'phone-unavailable',
});

/** 一次工具调用的默认超时。20s 覆盖一次读屏 + 一次手势；截图另有 8s 服务端上限。 */
export const DEFAULT_TIMEOUT_MS = 20_000;

/** 端点文件名。与 Kotlin 侧 `PhoneToolServer.ENDPOINT_NAME` 必须一致。 */
export const ENDPOINT_FILE_NAME = 'phone.endpoint.json';

/** 手机助手设置文件名。与 Kotlin 侧 `PhoneSettings.FILE_NAME` 必须一致。 */
export const SETTINGS_FILE_NAME = 'phone-settings.json';

/** 设置文件读不出来时的默认值：与 `PhoneSettings.read()` 的兜底逐项一致。 */
export const DEFAULT_SETTINGS = Object.freeze({
  enabled: false,
  confirm: 'each',
  screenshotMode: 'a11y',
  protectedApps: Object.freeze([]),
});

/**
 * 设置文件路径。
 *
 * 与 [resolveEndpointPath] 同一套「从确定到推测」的推导，只是文件名不同：两个文件
 * 都由原生侧写在同一个目录（`filesDir`）。分开两个函数而不是传参，是因为调用方
 * 各自只关心一个文件，传错参数（把 settings 路径当端点）不会有任何报错。
 *
 * @param {NodeJS.ProcessEnv} env
 * @returns {string} 设置文件的绝对路径。
 */
export function resolveSettingsPath(env = process.env) {
  if (typeof env.DSH_PHONE_SETTINGS === 'string' && env.DSH_PHONE_SETTINGS !== '') {
    return env.DSH_PHONE_SETTINGS;
  }
  if (typeof env.DSH_HOME === 'string' && env.DSH_HOME !== '') {
    return path.join(path.dirname(path.dirname(env.DSH_HOME)), SETTINGS_FILE_NAME);
  }
  if (typeof env.DSH_WORK_DIR === 'string' && env.DSH_WORK_DIR !== '') {
    return path.join(env.DSH_WORK_DIR, SETTINGS_FILE_NAME);
  }
  return path.join(process.cwd(), SETTINGS_FILE_NAME);
}

/**
 * 读一次手机助手设置。
 *
 * **不抛**：文件不存在 / 半截 JSON / 字段类型不对，都退回 [DEFAULT_SETTINGS]。
 * 调用方是审批闸门 —— 它宁愿按最安全的 `each` 档位多问一次，也不该因为一个坏文件
 * 让所有工具直接报错。
 *
 * @param {{env?: NodeJS.ProcessEnv, settingsPath?: string, readFile?: typeof fs.readFileSync}} [options]
 * @returns {{enabled: boolean, confirm: string, screenshotMode: string, protectedApps: string[]}}
 */
export function readPhoneSettings(options = {}) {
  const env = options.env ?? process.env;
  const readFile = options.readFile ?? fs.readFileSync;
  const file = options.settingsPath ?? resolveSettingsPath(env);
  let raw;
  try {
    raw = readFile(file, 'utf8');
  } catch {
    return { ...DEFAULT_SETTINGS, protectedApps: [] };
  }
  let parsed;
  try {
    parsed = JSON.parse(String(raw));
  } catch {
    return { ...DEFAULT_SETTINGS, protectedApps: [] };
  }
  if (parsed === null || typeof parsed !== 'object') {
    return { ...DEFAULT_SETTINGS, protectedApps: [] };
  }
  const confirm = parsed.confirm;
  const screenshotMode = parsed.screenshotMode;
  const protectedApps = Array.isArray(parsed.protectedApps)
    ? parsed.protectedApps.filter((value) => typeof value === 'string')
    : [];
  return {
    enabled: parsed.enabled === true,
    confirm: confirm === 'session' || confirm === 'always' ? confirm : 'each',
    screenshotMode: screenshotMode === 'projection-each' || screenshotMode === 'projection-session'
      ? screenshotMode
      : 'a11y',
    protectedApps,
  };
}

/**
 * 带 `code` 的错误。`code` 是给调用方/模型看的稳定标识，`message` 是给人看的中文。
 */
export class PhoneToolError extends Error {
  /**
   * @param {string} code 稳定错误码（见 {@link PHONE_ERROR} 或服务端细码）。
   * @param {string} message 面向用户/模型的中文说明。
   * @param {{cause?: unknown}} [options]
   */
  constructor(code, message, options = {}) {
    super(message, options.cause === undefined ? undefined : { cause: options.cause });
    this.name = 'PhoneToolError';
    this.code = code;
  }
}

/**
 * 端点文件路径。
 *
 * 解析顺序是**从确定到推测**：
 *   1. `DSH_PHONE_ENDPOINT` —— 宿主（HarnessService）启动 node 时给的确切路径；
 *   2. `DSH_HOME/../..` —— `DSH_HOME` 是 `<filesDir>/runtime/dsh-home`，上两级
 *      就是 `filesDir`（端点文件就落在那里）。不写死 `/data/data/...`：包名会变
 *      （probe 包是 `ai.dsh.probe`），装出来的绝对路径每台机器都不一样。
 *   3. `DSH_WORK_DIR` —— 宿主的 cwd，也是 `filesDir`；
 *   4. `process.cwd()` —— 桌面/测试里没有上面那些变量时的兜底。
 *
 * @param {NodeJS.ProcessEnv} env
 * @returns {string} 端点文件的绝对路径。
 */
export function resolveEndpointPath(env = process.env) {
  if (typeof env.DSH_PHONE_ENDPOINT === 'string' && env.DSH_PHONE_ENDPOINT !== '') {
    return env.DSH_PHONE_ENDPOINT;
  }
  if (typeof env.DSH_HOME === 'string' && env.DSH_HOME !== '') {
    return path.join(path.dirname(path.dirname(env.DSH_HOME)), ENDPOINT_FILE_NAME);
  }
  if (typeof env.DSH_WORK_DIR === 'string' && env.DSH_WORK_DIR !== '') {
    return path.join(env.DSH_WORK_DIR, ENDPOINT_FILE_NAME);
  }
  return path.join(process.cwd(), ENDPOINT_FILE_NAME);
}

/**
 * 读端点文件。不存在 → `phone-not-enabled`；存在但内容坏 → `phone-unavailable`。
 *
 * 这两种失败必须分开：前者是用户没打开开关，后者是有东西坏了。合成一个码会让
 * 模型对着一个「去打开开关」解决不了的错误反复解释。
 *
 * @param {{env?: NodeJS.ProcessEnv, readFile?: typeof fs.readFileSync, endpointPath?: string}} [options]
 * @returns {{port: number, token: string, pid: number, file: string}}
 */
export function readEndpoint(options = {}) {
  const env = options.env ?? process.env;
  const readFile = options.readFile ?? fs.readFileSync;
  const file = options.endpointPath ?? resolveEndpointPath(env);
  let raw;
  try {
    raw = readFile(file, 'utf8');
  } catch (error) {
    throw new PhoneToolError(
      PHONE_ERROR.NOT_ENABLED,
      '手机助手未启用：找不到本地端点文件（先启动运行时，并在「设置 → 手机助手」打开总开关）',
      { cause: error },
    );
  }
  let parsed;
  try {
    parsed = JSON.parse(String(raw));
  } catch (error) {
    throw new PhoneToolError(
      PHONE_ERROR.UNAVAILABLE,
      `手机助手端点文件不是合法 JSON（${file}）：运行时可能刚重启，重试一次`,
      { cause: error },
    );
  }
  const port = parsed === null || typeof parsed !== 'object' ? NaN : Number(parsed.port);
  const token = parsed === null || typeof parsed !== 'object' ? '' : parsed.token;
  if (!Number.isInteger(port) || port <= 0 || typeof token !== 'string' || token === '') {
    throw new PhoneToolError(
      PHONE_ERROR.UNAVAILABLE,
      `手机助手端点文件缺字段（需要 port/token，${file}）：运行时可能刚重启，重试一次`,
    );
  }
  return { port, token, pid: Number(parsed.pid) || -1, file };
}

/**
 * 发一次 `POST /tools/call`。
 *
 * @param {{host: string, port: number, token: string}} endpoint
 * @param {{tool: string, args: object}} payload
 * @param {number} timeoutMs
 * @returns {Promise<{status: number, body: string}>}
 */
function postJson(endpoint, payload, timeoutMs) {
  const body = Buffer.from(JSON.stringify(payload), 'utf8');
  return new Promise((resolve, reject) => {
    let timedOut = false;
    const request = http.request(
      {
        host: '127.0.0.1',
        port: endpoint.port,
        path: '/tools/call',
        method: 'POST',
        headers: {
          'content-type': 'application/json; charset=utf-8',
          'content-length': body.length,
          authorization: `Bearer ${endpoint.token}`,
        },
      },
      (response) => {
        const chunks = [];
        response.on('data', (chunk) => chunks.push(chunk));
        response.on('end', () => {
          resolve({
            status: response.statusCode ?? 0,
            body: Buffer.concat(chunks).toString('utf8'),
          });
        });
        response.on('error', reject);
      },
    );
    request.setTimeout(timeoutMs, () => {
      timedOut = true;
      request.destroy(new Error(`timeout after ${timeoutMs}ms`));
    });
    request.on('error', (error) => {
      if (timedOut) {
        reject(
          new PhoneToolError(
            PHONE_ERROR.UNAVAILABLE,
            `调用手机助手超时（${timeoutMs}ms 没有响应）：无障碍服务可能被系统挂起，重试一次或看一眼通知栏`,
            { cause: error },
          ),
        );
        return;
      }
      reject(
        new PhoneToolError(
          PHONE_ERROR.UNAVAILABLE,
          `连不上手机助手端点（127.0.0.1:${endpoint.port}）：运行时或工具服务没有在跑`,
          { cause: error },
        ),
      );
    });
    request.end(body);
  });
}

/**
 * 调一个手机助手工具，返回服务端的 `data`。
 *
 * @param {string} tool 工具名（`screen` / `tap` / …）。
 * @param {object} [args] 工具参数。
 * @param {{
 *   env?: NodeJS.ProcessEnv,
 *   timeoutMs?: number,
 *   endpoint?: {port: number, token: string},
 *   readFile?: typeof fs.readFileSync,
 * }} [options]
 * @returns {Promise<object>} 服务端 `data` 字段（不透明对象，由工具层消费）。
 * @throws {PhoneToolError}
 */
export async function callPhoneTool(tool, args = {}, options = {}) {
  const timeoutMs = options.timeoutMs ?? DEFAULT_TIMEOUT_MS;
  const endpoint = options.endpoint ?? readEndpoint({ env: options.env, readFile: options.readFile });
  const { status, body } = await postJson(endpoint, { tool, args }, timeoutMs);

  if (status === 401) {
    throw new PhoneToolError(
      PHONE_ERROR.UNAVAILABLE,
      '手机助手拒绝了这次调用（token 不匹配）：运行时重启过，端点 token 已经换了。重新启动一次运行时再试',
    );
  }
  let parsed;
  try {
    parsed = JSON.parse(body);
  } catch (error) {
    throw new PhoneToolError(
      PHONE_ERROR.UNAVAILABLE,
      `手机助手返回了非 JSON 响应（HTTP ${status}）：工具服务可能中途退出`,
      { cause: error },
    );
  }
  if (parsed !== null && typeof parsed === 'object' && parsed.ok === true) {
    return parsed.data ?? {};
  }
  const code = parsed !== null && typeof parsed === 'object' && parsed.error !== null && typeof parsed.error === 'object'
    ? parsed.error.code
    : undefined;
  const message = parsed !== null && typeof parsed === 'object' && parsed.error !== null && typeof parsed.error === 'object'
    ? parsed.error.message
    : undefined;
  throw new PhoneToolError(
    typeof code === 'string' && code !== '' ? code : PHONE_ERROR.UNAVAILABLE,
    typeof message === 'string' && message !== '' ? message : `手机助手工具 ${tool} 失败（HTTP ${status}）`,
  );
}
