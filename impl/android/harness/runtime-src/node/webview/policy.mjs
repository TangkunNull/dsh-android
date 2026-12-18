// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

/**
 * 网页视图能力开关 —— **唯一真值**在这里读，别处不许再看第二份。
 *
 * ## 为什么开关要落在文件上，而不是 env
 *
 * 零 WebView 是这个应用的硬约束（docs/决策 D9）：核心界面是原生 Flutter 渲染的
 * IR，不存在任何浏览器内核。把网页视图做成**可选内置插件**之后，开关必须满足两点：
 *
 *   1. 用户改完**下一次导出就生效**，不用重启应用（重启会杀掉正在跑的会话）；
 *   2. 关掉时真的不创建 WebView —— 不是创建后隐藏（隐藏的 WebView 仍然在跑
 *      JS、仍然占着渲染进程）。
 *
 * 环境变量做不到第 1 点：`DSH_*` 是宿主启动 `:harness` 进程时一次性写进去的。
 * 所以开关存在 `filesDir/settings.json` 的 `plugins.webview.enabled` —— 就是
 * 设置页写的那一份（`SettingsStore` → `settings.json`），Dart 侧和 Node 侧读的是
 * **同一个文件、同一个键**，不存在"设置页说开了、运行时以为没开"这种两套真值。
 *
 * `DSH_WORK_DIR` 是宿主（HarnessService）在启动子进程时给的工作目录，等于
 * `filesDir`，`settings.json` 就在它下面。
 *
 * ## 为什么每次序列化都要重新 stat
 *
 * 导出路径（`host/slot-export.mjs`）是**按需**跑的：用户切到插件页、发一条消息
 * 都会触发一次。开关可能在两次导出之间被改（用户刚在设置页点了一下），所以
 * 缓存只能按文件 mtime+size 失效，不能只读一次。stat 一次几十微秒，而且只有
 * 遇到 `iframe` 节点才会走到这里，代价可以忽略。
 *
 * ## 默认值
 *
 * `false`。这是本模块存在的全部意义：**没显式打开就是零 WebView**。读不到文件、
 * 文件坏了、键不存在 —— 全都是 false，没有一个分支会"猜"成 true。
 */
import { readFileSync, statSync } from 'node:fs';
import path from 'node:path';

/** `settings.json` 里的键。与 Dart 侧 `SettingsKeys.webviewEnabled` 逐字一致。 */
export const WEBVIEW_SETTINGS_KEY = 'plugins.webview.enabled';

/**
 * 允许的 URL scheme。
 *
 * 只这两条，而且是**白名单**：`file://` 能读应用私有目录（包括凭据文件）、
 * `content://` 能借系统 provider 读别人的数据、`javascript:` 直接在当前页面
 * 执行脚本。三者都不该由插件塞给渲染层，所以在序列化这里就挡掉，原生侧还会再
 * 挡一次（两处都挡是刻意的：IR 可能来自别处，WebView 的配置也只信自己）。
 */
export const WEBVIEW_SCHEMES = Object.freeze(['http', 'https']);

/** 相对地址的解析基准：回环上的宿主 webserver（profile 的 webserver 行就是它）。 */
function hostBase() {
  const port = Number(process.env.DSH_PORT ?? 7020);
  return `http://127.0.0.1:${Number.isFinite(port) && port > 0 ? port : 7020}`;
}

/** `settings.json` 的路径。`DSH_WORK_DIR` 由宿主注入（= filesDir）。 */
export function settingsPath() {
  const dir = process.env.DSH_WORK_DIR || process.env.DSH_HOME || process.cwd();
  return path.join(dir, 'settings.json');
}

/**
 * 缓存。`stamp` 是 `mtimeMs:size`：只比 mtime 会在"同一毫秒内改两次"时漏掉，
 * 只比 size 会在"改密码等长替换"时漏掉，两个一起比才是便宜的可靠判据。
 */
let cache = { stamp: null, enabled: false, reason: 'default' };

/** 测试注入的显式覆盖（null = 没有覆盖，按文件来）。 */
let override = null;

/** 解析 `true` / `false` / `1` / `0` / `'true'` …；其它一律当"没有这个键"。 */
function asBool(value) {
  if (value === true || value === 1) return true;
  if (value === false || value === 0) return false;
  if (typeof value === 'string') {
    const v = value.trim().toLowerCase();
    if (v === 'true' || v === '1') return true;
    if (v === 'false' || v === '0') return false;
  }
  return null;
}

/**
 * 读一遍 `settings.json`，返回 `{ enabled, reason }`。
 *
 * `reason` 只用于诊断（导出回包 / 测试），不参与判定：
 *   * `settings`   —— 文件里有这个键；
 *   * `default`    —— 文件存在但没有这个键（默认关闭）；
 *   * `no-file`    —— 还没有 settings.json（首启，默认关闭）；
 *   * `bad-file`   —— JSON 坏了（默认关闭；一个坏偏好不该让导出失败）。
 */
function readSettings() {
  const file = settingsPath();
  let stamp;
  try {
    const st = statSync(file);
    stamp = `${st.mtimeMs}:${st.size}`;
  } catch {
    cache = { stamp: null, enabled: false, reason: 'no-file' };
    return cache;
  }
  if (cache.stamp === stamp) return cache;
  let raw;
  try {
    raw = readFileSync(file, 'utf8');
  } catch {
    cache = { stamp: null, enabled: false, reason: 'bad-file' };
    return cache;
  }
  let doc;
  try {
    doc = JSON.parse(raw);
  } catch {
    cache = { stamp, enabled: false, reason: 'bad-file' };
    return cache;
  }
  const flat = doc && typeof doc === 'object' && !Array.isArray(doc) ? doc : {};
  // 两种形状都认：扁平的 `"plugins.webview.enabled": "true"`（SettingsStore 就是这么
  // 写的），以及嵌套的 `{plugins: {webview: {enabled: true}}}`（手写文件时更自然）。
  // 扁平优先 —— 那是应用自己写的形状。
  let value = asBool(flat[WEBVIEW_SETTINGS_KEY]);
  if (value === null) {
    const nested = flat.plugins && typeof flat.plugins === 'object'
      ? flat.plugins.webview
      : null;
    value = asBool(nested && typeof nested === 'object' ? nested.enabled : nested);
  }
  cache = {
    stamp,
    enabled: value === true,
    reason: value === null ? 'default' : 'settings',
  };
  return cache;
}

/**
 * 当前策略。三个来源，优先级从高到低：
 *
 *   1. `setWebviewEnabled()` 的显式覆盖（只给测试与将来宿主热切换用）；
 *   2. 环境变量 `DSH_WEBVIEW`（`1`/`true` 开，`0`/`false` 关）—— 桌面直跑与
 *      CI 里没有 settings.json，这是唯一能点亮它的方式；
 *   3. `settings.json` 的 `plugins.webview.enabled`。
 *
 * 返回值是**冻结的新对象**，调用方不能就地改（策略是全局状态，改了会串味）。
 * 注意 `enabled` 已经包含 scheme 校验以外的全部信息：`available` 表示"要不要把
 * iframe 交给原生 WebView 渲染"，`reason` 只用于诊断。
 */
export function webviewPolicy() {
  if (override !== null) {
    return Object.freeze({ enabled: override, reason: 'override', available: override });
  }
  const env = asBool(process.env.DSH_WEBVIEW);
  if (env !== null) {
    return Object.freeze({ enabled: env, reason: 'env', available: env });
  }
  const file = readSettings();
  return Object.freeze({ enabled: file.enabled, reason: file.reason, available: file.enabled });
}

/** 便捷判断：`webviewPolicy().enabled`。序列化路径里只有这一句调用。 */
export function isWebviewEnabled() {
  return webviewPolicy().enabled;
}

/**
 * 测试用显式覆盖。传 `null` 恢复成"按文件判定"。
 *
 * 不传 `undefined` 判定：`undefined` 是"没传"的常见笔误，静默无效比报错更难查。
 */
export function setWebviewEnabled(value) {
  if (value === null) {
    override = null;
    return null;
  }
  override = !!value;
  return override;
}

/** 清掉文件缓存（测试改完 settings.json 立刻再读时用）。 */
export function resetWebviewCache() {
  cache = { stamp: null, enabled: false, reason: 'default' };
}

/**
 * 把插件给的 `src` 解析成绝对 URL，并校验 scheme。
 *
 * 相对地址按回环基准解析（插件的 `fetch('/plugins/x')` 也是同一个基准，见
 * `services.mjs` 的 hostFetch）。解析不出来、或者 scheme 不在白名单里 —— 都返回
 * `null`，调用方据此退回占位块，并且**带上原因**：用户看到的应该是"这个地址
 * 不允许"，而不是一块空白。
 *
 * @param {unknown} raw 插件写的 `src`
 * @returns {{ url: string, scheme: string, title: string | null } | null}
 */
export function resolveWebviewTarget(raw, title = null) {
  if (typeof raw !== 'string' || raw.trim() === '') return null;
  let url;
  try {
    url = new URL(raw.trim(), hostBase());
  } catch {
    return null;
  }
  const scheme = url.protocol.replace(/:$/, '').toLowerCase();
  if (!WEBVIEW_SCHEMES.includes(scheme)) return null;
  return {
    url: url.href,
    scheme,
    title: typeof title === 'string' && title.trim() !== '' ? title.trim() : null,
  };
}
