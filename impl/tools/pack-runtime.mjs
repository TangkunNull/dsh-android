#!/usr/bin/env node
// dsh Android 运行时打包管线 —— 把 dsh 真正需要的 node_modules 闭包裁掉无用部分，
// 打成一个 runtime.zip 放进 harness 模块的 assets。
//
// ── 为什么产物是一个 zip，而且不进 git ────────────────────────────────────────
// APK 里要装的是「Node 侧整个运行时」：约 290 个包、三万多个文件、300 MB 量级。
// 三个理由把产物挡在 git 之外：
//   1. 体积：几百 MB 的二进制产物进 git，仓库会变成一次性仓库，clone 即残废；
//   2. 可重建：zip 完全由 node_modules 闭包 + 本仓的 profile / 桥接代码决定，
//      输入在仓库里，输出不必在；
//   3. 差量：AGP 处理 assets 下的散文件树会逐个 stat/copy 三万次，构建慢到不能用；
//      单文件 zip 只走一次拷贝，解压由宿主在首启时做（并校验 buildId）。
// buildId 由内容派生（见 computeBuildId），所以「仓库里没有 zip」不等于「不知道
// 设备上跑的是哪一版」：runtime.json 里的 buildId 就是这份闭包的指纹。
//
// ── 怎么重建 ─────────────────────────────────────────────────────────────────
//   export PATH=<node24>/bin:$PATH                            # dump 需要 Node 24
//   node impl/tools/pack-runtime.mjs --report                 # 先看数字，不写盘
//   node impl/tools/pack-runtime.mjs                          # 真构建
//   node impl/tools/pack-runtime.mjs --verify                 # 构建 + 解压 + 起一次 profile
//
// 输入：
//   impl/android/profile/runtime-manifest.json   包名清单（进 git，脚本唯一的「要什么」来源）
//   impl/android/profile/{cordis.yml,cordis.patch.yml,package.json}
//   impl/android/profile/node_modules/@dsh-android/sandbox/   （sync-plugin.mjs 的产物）
//   impl/android/harness/src/main/assets/{harness.js,node/host/**}
//   <modules>  （默认 0.3.0-rc.4 权威闭包 /tmp/dshcli-030/node_modules，
//              开发机 /tmp/dshcli 也指向同一份 0.3.0-rc.4；可用 --modules 或 DSH_ROOT 覆盖）
//
// ── CI 怎么门禁 ──────────────────────────────────────────────────────────────
//   1. node impl/tools/sync-plugin.mjs --check          # 插件 vendor 没过期
//   2. node impl/tools/pack-runtime.mjs --check         # zip 与当前输入一致（buildId 相等）
//   3. node impl/tools/pack-runtime.mjs --gate          # zip 里 node/ 下每个 .mjs 都能 import
//   4. node impl/tools/pack-runtime.mjs --gate-boot     # zip 能真起一次 harness（gateway attached）
//   5. node impl/tools/pack-runtime.mjs --verify        # 闭包能真的起 profile（gateway/fs/shell 都 ok）
// 第 2 步拦「改了 profile 但忘了重建 zip」，第 3 步拦「顶层 import 的包没进闭包」，
// 第 4 步拦「boot 路径上的插件缺包」（0.1.27 的真机故障：每个 .mjs 单文件都绿，
// dsh 本体第一行就崩），第 5 步拦「裁多了，运行时要的东西被裁掉」。第 3、4 步
// build() 自己都会跑 —— 手工打包时不可能忘了它们。
//
// ── 幂等 ─────────────────────────────────────────────────────────────────────
// 同一输入两次构建 buildId 必须相同（--check 就是靠这个）。做法：
//   * entry 顺序按路径字典序；
//   * zip entry 的 mtime 固定为 1980-01-01 00:00（DOS 0x0021 / 0x0000）；
//   * deflate 参数固定，压缩后不更小就 store（同一份数据永远得到同一个选择）；
//   * buildId 只吃 (路径, 内容 sha256, 长度)，不吃 builtAt；builtAt 可用
//     SOURCE_DATE_EPOCH 钉死，钉死后连 zip 字节都逐字节可复现。

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import zlib from 'node:zlib';
import crypto from 'node:crypto';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { spawn, spawnSync } from 'node:child_process';
import {
  hasUnicodePropertyEscape,
  remainingEscapes,
  transpileUnicodeRegex,
} from './unicode-regex/transform.mjs';

import {
  DEFAULT_PATHS, NODE_VERSION, SCHEMA, PROFILE_FILES, PLUGIN_FILES,
  REQUIRED_ZIP_ENTRIES, PRUNE, PATCHES, isProtected, applyPatches, pruneRuleFor,
  log, mb, toPosix, readJson, writeJson, resolveModulesDir,
  EXPRESSION_ROOTS, BUNDLE_ROOTS, CLIENT_MODULES, CLIENT_BUDGET_BYTES, CLIENT_ROOTS,
  VENDORED_ROOTS, ENTRY_PACKAGES, loadManifest, parseDump, unquote, packageNameOf,
  buildManifest, resolveClosure, findPackage, collectEntries, walkFiles, sortPrune,
  computeBuildId, writeZip, readZipEntries, readZipFile, extractZip,
  resolveClientClosure, buildEntries, isoNow, transpileUnicodeRegexInEntries,
  prepareEntries, assertRequiredEntries, renderRuntimeJson, assembleLayer, buildLayerZip,
} from './pack-core.mjs';

// PATCHES（含 @vscode/ripgrep/lib/index.js 的 DSH_RG_PATH 分支）由 pack-core 统一维护，
// 这里保留 re-export 供既有门禁与测试读取。
export { PATCHES } from './pack-core.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const IMPL = DEFAULT_PATHS.IMPL;
const OUT_ZIP = DEFAULT_PATHS.OUT_ZIP;
const PROFILE_DIR = DEFAULT_PATHS.PROFILE_DIR;
const MANIFEST_PATH = DEFAULT_PATHS.MANIFEST_PATH;
const REPORT_PATH = DEFAULT_PATHS.REPORT_PATH;
const DEFAULT_MODULES = DEFAULT_PATHS.DEFAULT_MODULES;

const SRC_DIR = DEFAULT_PATHS.SRC_DIR;
const ASSETS_DIR = DEFAULT_PATHS.ASSETS_DIR;
const ANDROID = DEFAULT_PATHS.ANDROID;


// ── 路径 ─────────────────────────────────────────────────────────────────────


// 放过一个漏包，这道闸门就退化成一句声明。
const IMPORT_GATE_ALLOWLIST = new Map(); // 相对 node/ 的路径 → 跳过原因（当前为空）

/** 单个文件的 import 超时。react-reconciler 冷编译约 100 ms，20 s 是「真挂死」。 */
const IMPORT_GATE_TIMEOUT_MS = 20_000;

/** 子进程里跑的探针：import 一个 URL，失败就把 code / 缺包名打到 stdout。 */
const IMPORT_PROBE = `
const url = process.argv[1];
try {
  await import(url);
} catch (error) {
  const code = (error && error.code) || (error && error.name) || 'Error';
  const message = String((error && error.message) || error).replace(/\\s+/g, ' ');
  const missing = /Cannot find (?:package|module) '([^']+)'/.exec(message);
  process.stdout.write(JSON.stringify({ ok: false, code, message, missing: missing ? missing[1] : null }) + '\\n');
  process.exit(3);
}
process.stdout.write('{"ok":true}\\n');
`;

/** 从一条失败信息里抽出「缺的包名」，抽不到返回 null。 */
function missingPackageOf(code, message) {
  const m = /Cannot find (?:package|module) '([^']+)'/.exec(message || '');
  if (m) return m[1];
  if (code === 'ERR_MODULE_NOT_FOUND') return '(未在报错里出现包名)';
  return null;
}

/**
 * 解开 zip，对 `node/` 下每个 `.mjs` 真跑一次 import。
 *
 * @param {object} opts
 * @param {string} opts.zipPath 刚写出来的 runtime.zip
 * @param {string} [opts.dir] 解压目录（默认 /tmp 下的固定位置）
 * @return {{ok: boolean, checked: number, failed: Array, skipped: Array,
 *            durationMs: number, dir: string, message: string}}
 */
export function gateRuntimeImports({ zipPath, dir = path.join(os.tmpdir(), 'dsh-runtime-import-gate') }) {
  const t0 = Date.now();
  extractZip(zipPath, dir);

  const nodeDir = path.join(dir, 'node');
  if (!fs.existsSync(nodeDir)) throw new Error(`zip 里没有 node/：${zipPath}`);
  const entries = [];
  walkFiles(nodeDir, (sub) => { if (sub.endsWith('.mjs')) entries.push(sub); });
  entries.sort();
  if (entries.length === 0) throw new Error('node/ 下一个 .mjs 都没有，闭包算错了');

  const failed = [];
  const skipped = [];
  for (const rel of entries) {
    const reason = IMPORT_GATE_ALLOWLIST.get(rel);
    if (reason !== undefined) { skipped.push({ file: `node/${rel}`, reason }); continue; }

    const abs = path.join(nodeDir, rel);
    const r = spawnSync(
      process.execPath,
      ['--input-type=module', '--no-warnings', '-e', IMPORT_PROBE, pathToFileURL(abs).href],
      { cwd: dir, encoding: 'utf8', timeout: IMPORT_GATE_TIMEOUT_MS, env: process.env },
    );
    if (r.error && r.error.code === 'ETIMEDOUT') {
      failed.push({ file: `node/${rel}`, code: 'TIMEOUT', message: `import 超过 ${IMPORT_GATE_TIMEOUT_MS} ms`, missing: null });
      continue;
    }
    if (r.status === 0) continue;

    let parsed = null;
    for (const line of (r.stdout ?? '').split('\n')) {
      if (!line.startsWith('{')) continue;
      try { parsed = JSON.parse(line); } catch { /* 非 JSON 行忽略 */ }
    }
    const code = parsed?.code ?? `EXIT_${r.status}`;
    const message = parsed?.message ?? (r.stderr ?? '').trim().split('\n').slice(-1)[0] ?? '';
    failed.push({
      file: `node/${rel}`,
      code,
      message,
      missing: parsed?.missing ?? missingPackageOf(code, message),
    });
  }

  const durationMs = Date.now() - t0;
  const ok = failed.length === 0;

  if (!ok) {
    const lines = failed.map((f) => {
      const tail = f.missing === null ? '' : `\n      缺的包：${f.missing}`;
      return `  ✗ ${f.file}\n      ${f.code}: ${f.message}${tail}`;
    });
    return {
      ok: false,
      checked: entries.length,
      failed,
      skipped,
      durationMs,
      dir,
      message: `运行期入口 import 闸门失败：${failed.length}/${entries.length} 个 .mjs 起不来\n`
        + `${lines.join('\n')}\n`
        + `\n这些路径会随 runtime.zip 一起装到设备上，在真机上表现为启动即崩。\n`
        + `修法：把缺的包加进 CLIENT_ROOTS（client 半边）或 manifest 的 roots（宿主半边），\n`
        + `然后在 impl 里重装依赖（npm i）后重跑打包。不要往 IMPORT_GATE_ALLOWLIST 里塞 ——\n`
        + `白名单只留给「import 有已知副作用」的模块。\n`
        + `（解压目录：${dir}）`,
    };
  }

  return {
    ok: true,
    checked: entries.length,
    failed,
    skipped,
    durationMs,
    dir,
    message: `运行期入口 import 闸门通过：${entries.length} 个 .mjs 全部可解析（${(durationMs / 1000).toFixed(1)} s）`,
  };
}

// ── 启动闸门 ─────────────────────────────────────────────────────────────────
// import 闸门证明的是「每个 .mjs 单独能解析」。它证明不了「dsh 本体起得来」，而
// 0.1.27 的真机故障恰好就落在这一格：runtime.zip 的宿主闭包少了 20 来个包
// （cordis-plugin-group / dsh-attachment / dsh-jobs / dsh-shell / dsh-fs /
// dsh-compaction / dsh-spill / dsh-llm-deepseek / eventsource-parser …），
// 每一个 `.mjs` 单文件 import 都是绿的 —— 缺的包是**插件树在 boot 时才 require**
// 的，不是我们某个入口的顶层 import。于是 zip 一切正常、APK 装得上，设备上
// harness.js 第一行 boot 就崩，gateway 永远不出现，界面上全是 fetch failed。
//
// 所以这道闸门只做一件事：把 zip 解出来，按设备的布局与环境变量**真起一次**
// harness.js，然后只认三条事实：
//   1. 25 s 内出现 `gateway attached`（transport=inproc，说明 dsh profile 真的装完了）；
//   2. 全程没有 `dsh boot failed`，也没有 `ERR_MODULE_NOT_FOUND`；
//   3. `plugins { ... }` 那行里 `active` 不能是 0（装了 142 个插件却 0 个激活，
//      等于 profile 装配失败，只是失败被 cordis 吞成了 pending）。
// 三条同时成立才算绿。不成立就把最后 30 行日志打出来 —— 缺哪个包、崩在哪一行，
// 都只在那 30 行里。

/** 启动闸门的硬上限。冷启动实测 0.7 s 接上 gateway，25 s 是「真挂死」而不是「慢」。 */
const BOOT_GATE_TIMEOUT_MS = 25_000;

/** @deepseek-ai/dsh 的 engines 下限。低于它的 node 起不动，闸门会误报成「闭包坏了」。 */
const BOOT_GATE_MIN_NODE = [22, 19];

/**
 * 兜底的 node 解释器。
 *
 * 构建机的默认 node 可能是 22.13（< 22.19），而 dsh 本体在 engines 上就拒绝它 ——
 * 这种红是**闸门自己的环境问题**，不是闭包问题，所以先挑一个满足下限的解释器，
 * 挑不到就跳过并在报告里写明原因（见 gateRuntimeBoot 的 skipped 分支）。
 */
const BOOT_GATE_NODE_CANDIDATES = ['/root/.nvm/versions/node/v24.22.3/bin/node'];

/** 判定闸门失败时打多少行日志。30 行足够覆盖「缺包 + 栈 + 上层 attempts」。 */
const BOOT_GATE_TAIL_LINES = 30;

/** `node -v` 的结果缓存：同一个解释器只问一次。 */
const NODE_VERSION_CACHE = new Map();

/** 读一个 node 解释器的主版本号数组；读不到返回 null。 */
function nodeVersionOf(bin) {
  if (NODE_VERSION_CACHE.has(bin)) return NODE_VERSION_CACHE.get(bin);
  const r = spawnSync(bin, ['-v'], { encoding: 'utf8', timeout: 10_000 });
  const m = /^v(\d+)\.(\d+)\.(\d+)/.exec((r.stdout ?? '').trim());
  const v = m ? [Number(m[1]), Number(m[2]), Number(m[3])] : null;
  NODE_VERSION_CACHE.set(bin, v);
  return v;
}

/** 版本数组比较：a < b 返回负数，相等 0，a > b 正数。 */
function compareVersion(a, b) {
  for (let i = 0; i < Math.max(a.length, b.length); i += 1) {
    const d = (a[i] ?? 0) - (b[i] ?? 0);
    if (d !== 0) return d;
  }
  return 0;
}

/**
 * 挑一个能起 dsh 的 node：优先当前解释器，其次 BOOT_GATE_NODE_CANDIDATES。
 *
 * @return {{bin: string|null, version: string|null, rejected: string[]}}
 */
function pickBootNode() {
  const rejected = [];
  for (const bin of [process.execPath, ...BOOT_GATE_NODE_CANDIDATES]) {
    if (!bin || !fs.existsSync(bin)) {
      rejected.push(`${bin ?? '(空)'}：不存在`);
      continue;
    }
    const v = nodeVersionOf(bin);
    if (v === null) {
      rejected.push(`${bin}：读不出版本`);
      continue;
    }
    if (compareVersion(v, BOOT_GATE_MIN_NODE) < 0) {
      rejected.push(`${bin}：v${v.join('.')} < v${BOOT_GATE_MIN_NODE.join('.')}`);
      continue;
    }
    return { bin, version: v.join('.'), rejected };
  }
  return { bin: null, version: null, rejected };
}

/**
 * 从一行日志里抽出插件装配统计。
 *
 * harness.js 打的是 `[harness] plugins { plugins: 142, fibers: 143, pending: 2,
 * active: 141 }`，其中 pending 是这个 profile 的设计内状态（见 harness.js 的
 * pluginSummary 注释），唯独 active 为 0 才是「一个都没装上」。
 *
 * @param {string} line
 * @return {{plugins: number, fibers: number|null, pending: number|null, active: number}
 *          | null} 不是装配行时返回 null
 */
function parsePluginSummary(line) {
  if (!line.includes('plugins {') || !line.includes('active:')) return null;
  const num = (re) => {
    const m = re.exec(line);
    return m ? Number(m[1]) : null;
  };
  const active = num(/\bactive: (\d+)/);
  if (active === null) return null;
  return {
    plugins: num(/\bplugins: (\d+)/),
    fibers: num(/\bfibers: (\d+)/),
    pending: num(/\bpending: (\d+)/),
    active,
  };
}

/**
 * 真起一次 harness.js，边跑边判，满足终止条件就杀掉。
 *
 * 为什么不用 spawnSync：启动**成功时进程不退出**（harness 末尾有保活 interval），
 * 只能靠 timeout 杀，那每次打包都要白等满 25 s。这里按行流式判定，正常路径 1 s
 * 内结束，只有真挂死才吃满上限。
 *
 * @param {object} opts
 * @param {string} opts.dir 解压目录（zip 根）
 * @param {string} opts.nodeBin 解释器绝对路径
 * @param {number} opts.timeoutMs 硬上限
 * @return {Promise<object>} 见 gateRuntimeBoot 里的字段使用
 */
function runHarnessBoot({ dir, nodeBin, timeoutMs = BOOT_GATE_TIMEOUT_MS }) {
  const env = {
    ...process.env,
    // 与设备上 HarnessService 设的那一组一一对应。DSH_PORT=0 是这一组里唯一
    // 「比设备更保守」的一项：设备由宿主挑空闲端口，这里让内核直接分配，避免
    // 上一次闸门残留的 7020 变成 EADDRINUSE 那种与闭包无关的红。
    DSH_HOME: path.join(dir, 'dsh-home'),
    DSH_PROFILE: 'android',
    DSH_WORK_DIR: path.join(dir, 'work'),
    DSH_HARNESS_DIR: dir,
    TMPDIR: path.join(dir, 'work', 'tmp'),
    DSH_WORKSPACE_ROOT: path.join(dir, 'work', 'workspace'),
    DSH_SOCKET: path.join(dir, 'work', 'h.sock'),
    DSH_ENDPOINT: path.join(dir, 'work', 'h.json'),
    DSH_PORT: '0',
  };

  return new Promise((resolve) => {
    const t0 = Date.now();
    const lines = [];
    let carry = '';
    let settled = false;
    let gatewayMs = null;
    let plugins = null;
    let bootFailed = false;
    let moduleNotFound = false;
    let timedOut = false;
    let spawnError = null;
    let hardKill = null;

    const child = spawn(nodeBin, [path.join(dir, 'harness.js')], {
      cwd: dir,
      env,
      stdio: ['ignore', 'pipe', 'pipe'],
    });

    const exited = new Promise((done) => child.once('exit', done));
    const timer = setTimeout(() => { timedOut = true; finish(); }, timeoutMs);

    /** 判据都齐了（或已经红透）就收工。 */
    function shouldFinish() {
      if (bootFailed || moduleNotFound) return true;
      return gatewayMs !== null && plugins !== null;
    }

    function finish() {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      child.kill('SIGTERM');
      // harness 的 SIGTERM 处理器是异步收尾（关 socket、shutdown dsh），3 s 还没走
      // 就 SIGKILL：闸门只需要日志，不需要它优雅。
      hardKill = setTimeout(() => child.kill('SIGKILL'), 3_000);
      exited.then(() => {
        clearTimeout(hardKill);
        resolve({
          lines,
          gatewayMs,
          plugins,
          bootFailed,
          moduleNotFound,
          timedOut,
          spawnError,
          durationMs: Date.now() - t0,
        });
      });
    }

    function consume(chunk) {
      carry += chunk.toString('utf8');
      const parts = carry.split('\n');
      carry = parts.pop() ?? '';
      for (const line of parts) {
        if (line.length === 0) continue;
        lines.push(line);
        if (gatewayMs === null && line.includes('gateway attached')) gatewayMs = Date.now() - t0;
        if (plugins === null && parsePluginSummary(line) !== null) plugins = parsePluginSummary(line);
        if (line.includes('dsh boot failed')) bootFailed = true;
        if (line.includes('ERR_MODULE_NOT_FOUND')) moduleNotFound = true;
      }
      if (!settled && shouldFinish()) finish();
    }

    child.stdout.on('data', consume);
    child.stderr.on('data', consume);
    child.once('error', (error) => {
      spawnError = error.message;
      finish();
    });
    // 没有终端条件却自己退了（比如解析阶段就 fatal）：不等到超时，直接判。
    child.once('exit', () => { if (!settled) finish(); });
  });
}

/**
 * 启动闸门：解 zip → 摆出设备上的目录布局 → 真起一次 harness.js → 判三条。
 *
 * 解压目录**不复用** import 闸门那份：import 闸门只读，这里要往解压结果里写
 * dsh-home / work（socket、endpoint、native 缓存），共用一个目录会让两份闸门
 * 互相踩。多解一次 2 s，换来两份闸门各自可单独复跑。
 *
 * @param {object} opts
 * @param {string} opts.zipPath 刚写出来的 runtime.zip
 * @param {string} [opts.dir] 解压目录（默认 /tmp 下固定位置）
 * @param {number} [opts.timeoutMs] 覆盖默认 25 s（测试用）
 * @return {Promise<{ok: boolean, skipped: boolean, reason?: string, dir: string,
 *   gatewayMs: number|null, plugins: object|null, durationMs: number,
 *   tail: string[], message: string}>}
 */
export async function gateRuntimeBoot({
  zipPath,
  dir = path.join(os.tmpdir(), 'dsh-runtime-boot-gate'),
  timeoutMs = BOOT_GATE_TIMEOUT_MS,
}) {
  const t0 = Date.now();
  const node = pickBootNode();
  if (node.bin === null) {
    // 跳过而不是失败：这一格红的原因是构建机没有合适的解释器，不是产物坏了。
    // 报告里必须留下原因，否则「闸门绿了」会被读成「启动验过了」。
    return {
      ok: true,
      skipped: true,
      reason: `没有 >= v${BOOT_GATE_MIN_NODE.join('.')} 的 node 可用来起 harness（${node.rejected.join('；')}）`,
      dir: null,
      gatewayMs: null,
      plugins: null,
      durationMs: 0,
      tail: [],
      message: `启动闸门跳过：找不到 >= v${BOOT_GATE_MIN_NODE.join('.')} 的 node（${node.rejected.join('；')}）。`
        + '\n这一格没验：zip 可能起不来。装一个 node 24 后重跑，或临时用 --skip-boot-gate 明确跳过。',
    };
  }

  extractZip(zipPath, dir);

  // 设备上的布局：<runtime>/ 是解包目录，profile 在 $DSH_HOME/profiles/android/。
  // 三件套拷贝而不是整树依赖：pack 进 zip 的只有 PROFILE_FILES，这里断言它们真在。
  const profileSrc = path.join(dir, 'profile');
  const profileHome = path.join(dir, 'dsh-home', 'profiles', 'android');
  fs.mkdirSync(path.dirname(profileHome), { recursive: true });
  fs.cpSync(profileSrc, profileHome, { recursive: true });
  fs.rmSync(profileSrc, { recursive: true, force: true });

  const absent = PROFILE_FILES.filter((f) => !fs.existsSync(path.join(profileHome, f)));
  if (absent.length > 0) {
    return {
      ok: false,
      skipped: false,
      dir,
      gatewayMs: null,
      plugins: null,
      durationMs: Date.now() - t0,
      tail: [],
      message: `启动闸门失败：zip 的 profile/ 里缺 ${absent.join(', ')} —— 设备上 dsh 会直接 boot 失败。`,
    };
  }

  const work = path.join(dir, 'work');
  for (const sub of ['tmp', 'workspace']) fs.mkdirSync(path.join(work, sub), { recursive: true });

  const run = await runHarnessBoot({ dir, nodeBin: node.bin, timeoutMs });
  const tail = run.lines.slice(-BOOT_GATE_TAIL_LINES);

  // 判定：三条事实，缺一即红。措辞按「在设备上会发生什么」写，不是按代码写。
  const problems = [];
  if (run.spawnError) problems.push(`起不来：${run.spawnError}`);
  if (run.gatewayMs === null) {
    problems.push(run.timedOut
      ? `${timeoutMs / 1000} s 内没有出现 gateway attached`
      : run.bootFailed || run.moduleNotFound
        ? '在接上 gateway 之前就失败了（栈在下面的日志里）'
        : '进程在接上 gateway 之前就退出了');
  }
  if (run.bootFailed) problems.push('出现 dsh boot failed（harness 把栈打在上面）');
  if (run.moduleNotFound) problems.push('出现 ERR_MODULE_NOT_FOUND（闭包里少了 boot 路径要的包）');
  if (run.gatewayMs !== null && run.plugins === null) {
    problems.push('gateway 接上了但没有 plugins 装配行（harness 打完 dsh attached 就断了）');
  }
  if (run.plugins !== null && run.plugins.active === 0) {
    problems.push(`plugins active: 0（${run.plugins.plugins ?? '?'} 个插件一个都没激活）`);
  }

  const durationMs = Date.now() - t0;
  if (problems.length > 0) {
    return {
      ok: false,
      skipped: false,
      dir,
      gatewayMs: run.gatewayMs,
      plugins: run.plugins,
      durationMs,
      tail,
      message: `启动闸门失败（node ${node.version}，${(durationMs / 1000).toFixed(1)} s）：\n  - ${problems.join('\n  - ')}\n`
        + `\n最后 ${tail.length} 行日志：\n${tail.map((l) => `  | ${l}`).join('\n')}\n`
        + `\n这个 zip 装到手机上就是 0.1.27 那个症状：网关起不来，侧栏和插件页全是 fetch failed。\n`
        + `修法：把 boot 路径缺的包加进 manifest（--update-manifest）或 roots，重装依赖后重打；\n`
        + `不要用 --skip-boot-gate 把它盖过去。\n（解压目录：${dir}）`,
    };
  }

  return {
    ok: true,
    skipped: false,
    dir,
    gatewayMs: run.gatewayMs,
    plugins: run.plugins,
    durationMs,
    tail: [],
    message: `启动闸门通过：node ${node.version}，${run.gatewayMs} ms 接上 gateway，`
      + `插件 ${run.plugins.plugins} 个 / active ${run.plugins.active}`
      + `${run.plugins.pending ? ` / pending ${run.plugins.pending}` : ''}（共 ${(durationMs / 1000).toFixed(1)} s）`,
  };
}



function printPruneTable(stats) {
  if (stats.length === 0) { log('  （无）'); return; }
  for (const s of stats) {
    log(`  ${s.rule.padEnd(24)} ${String(s.files).padStart(7)} 文件  ${mb(s.bytes).padStart(8)} MB`);
  }
}


async function build({ modulesDir, outFile = OUT_ZIP, quiet = false, skipBootGate = false }) {
  const manifest = loadManifest();
  const t0 = Date.now();
  const {
    closure, entries, pruneStats, totalBytes, patched, regex, buildId, clientStats, runtimeJson,
  } = assembleLayer({ modulesDir, manifest });
  const builtAt = runtimeJson.builtAt;

  const showProgress = !quiet && process.stdout.isTTY;
  writeZip(outFile, entries, showProgress ? (n, total) => {
    if (n === total) return;
    if (n % 1000 !== 0) return;
    process.stdout.write(`\r  压缩中 ${n}/${total} ...`);
  } : null);
  if (showProgress) process.stdout.write('\r');

  const zipBytes = fs.statSync(outFile).size;

  // 闸门必须读**刚写出来的 zip**：它验的就是「装进 APK 的那份产物」，
  // 内存里的 entries 只是意图。见 gateRuntimeImports 的头注释。
  const gate = gateRuntimeImports({ zipPath: outFile });
  if (!quiet) {
    if (gate.ok) {
      log(gate.message);
    } else {
      // 失败细节走 stderr：构建日志被截断时，缺的包名不能只留在 stdout 里。
      console.error(`\n${gate.message}`);
    }
    for (const s of gate.skipped) log(`  跳过 ${s.file}（白名单）：${s.reason}`);
  }

  // 第二道闸门：真起一次 harness。import 闸门只能证明「每个 .mjs 单独可解析」，
  // 而 0.1.27 的故障是 boot 路径上的插件树缺包 —— 每个文件都绿，dsh 起不来。
  // 同样是读刚落盘的 zip，读一次代价 1 s 级（真挂死才吃满 25 s）。
  const bootGate = skipBootGate
    ? {
      ok: true,
      skipped: true,
      reason: '命令行给了 --skip-boot-gate',
      dir: null,
      gatewayMs: null,
      plugins: null,
      durationMs: 0,
      tail: [],
      message: '启动闸门跳过（--skip-boot-gate）：这一版没有验证 dsh 能不能真起来。',
    }
    : await gateRuntimeBoot({ zipPath: outFile });
  if (!quiet) {
    if (bootGate.ok) log(bootGate.message);
    else console.error(`\n${bootGate.message}`);
  }

  const report = {
    buildId,
    builtAt,
    node: NODE_VERSION,
    modulesDir,
    packages: runtimeJson.packages,
    files: runtimeJson.files,
    uncompressedBytes: runtimeJson.bytes,
    zipBytes,
    durationMs: Date.now() - t0,
    pruned: pruneStats,
    unicodeRegex: {
      files: regex.files,
      bytesBefore: regex.before,
      bytesAfter: regex.after,
      residualInComments: regex.residual,
    },
    patched: PATCHES.map((p) => ({ path: p.path, why: p.why })),
    // client 半边（渲染插件用的 React 环境）单独记账，见 CLIENT_ROOTS 的注释。
    client: {
      roots: clientStats.roots,
      packages: clientStats.packages,
      files: clientStats.files,
      bytes: clientStats.bytes,
      skipped: clientStats.skipped,
      softMissing: clientStats.softMissing.length,
      budgetBytes: CLIENT_BUDGET_BYTES,
      overBudget: clientStats.bytes > CLIENT_BUDGET_BYTES,
    },
    missing: closure.missing,
    roots: closure.roots.length,
    // 运行期入口 import 闸门的结果。红的时候这里就是证据（哪个文件、缺哪个包），
    // 不用回头翻构建日志。
    importGate: {
      ok: gate.ok,
      checked: gate.checked,
      failed: gate.failed,
      skipped: gate.skipped,
      durationMs: gate.durationMs,
    },
    // 启动闸门的结果：真起一次 harness.js。gatewayMs / active 是「闭包能 boot」
    // 的直接证据；skipped=true 时 reason 说明为什么没验（不能让跳过看起来像通过）。
    bootGate: {
      ok: bootGate.ok,
      skipped: bootGate.skipped,
      reason: bootGate.reason ?? null,
      gatewayMs: bootGate.gatewayMs,
      plugins: bootGate.plugins,
      durationMs: bootGate.durationMs,
      tail: bootGate.tail,
    },
  };
  writeJson(REPORT_PATH, report);
  // 报告先落盘再抛：失败的证据要留在 .artifacts 里。
  if (!gate.ok) throw new Error(gate.message);
  if (!bootGate.ok) throw new Error(bootGate.message);
  return { report, runtimeJson, zipPath: outFile, gate, bootGate };
}

function reportOnly({ modulesDir }) {
  const manifest = loadManifest();
  const t0 = Date.now();
  const { closure, pruneStats, totalFiles, totalBytes, patched, clientStats } = buildEntries({ modulesDir, manifest });
  const prunedBytes = pruneStats.reduce((s, r) => s + r.bytes, 0);

  const top = closure.packages
    .map((p) => ({ rel: p.rel, bytes: dirBytes(p.dir) }))
    .sort((a, b) => b.bytes - a.bytes)
    .slice(0, 12);

  log('');
  log(`源          ${modulesDir}`);
  log(`根          ${manifest.roots.live.length} live + ${(manifest.roots.expression ?? []).length} 表达式 + ${(manifest.roots.bundles ?? []).length} bundle`);
  log(`闭包        ${closure.packages.length + (manifest.roots.vendored ?? []).length} 包（缺 ${closure.missing.length}：${closure.missing.slice(0, 4).join(', ')}${closure.missing.length > 4 ? ' …' : ''}）`);
  log(`裁剪后      ${totalFiles} 文件 / ${mb(totalBytes)} MB`);
  log(`裁掉        ${pruneStats.reduce((s, r) => s + r.files, 0)} 文件 / ${mb(prunedBytes)} MB`);
  log('');
  log(`client 半边 ${clientStats.packages} 包 / ${clientStats.files} 文件 / ${mb(clientStats.bytes)} MB`
    + `（预算 ${mb(CLIENT_BUDGET_BYTES)} MB，${clientStats.bytes > CLIENT_BUDGET_BYTES ? '超了' : '未超'}）`);
  if (clientStats.skipped) log(`            宿主已有的 ${clientStats.skipped} 个同名包跳过（保留宿主那份）`);
  if (clientStats.softMissing.length) {
    log(`            软缺 ${clientStats.softMissing.length} 个（client 包声明了但宿主那边才有的依赖，预期内）`);
  }
  log('');
  log('每规则省下：');
  printPruneTable(pruneStats);
  log('');
  log('最大的包：');
  for (const t of top) log(`  ${mb(t.bytes).padStart(7)} MB  ${t.rel}`);
  log('');
  log(`（统计耗时 ${Date.now() - t0} ms）`);

  // 报告也落一份，便于对比「上次报告 vs 这次」
  writeJson(REPORT_PATH, {
    mode: 'report',
    modulesDir,
    packages: closure.packages.length + (manifest.roots.vendored ?? []).length,
    files: totalFiles,
    bytes: totalBytes,
    prunedBytes,
    pruned: pruneStats,
    client: { ...clientStats, budgetBytes: CLIENT_BUDGET_BYTES, overBudget: clientStats.bytes > CLIENT_BUDGET_BYTES },
    top,
  });
  return 0;
}

/**
 * 只量 client 半边：进包前的真实字节数，以及每条裁剪规则省了多少。
 *
 * 为什么单独有这一个模式：完整 zip 需要宿主闭包（`--modules` 指向 dsh 的安装
 * 目录），而 CI/开发机上经常只有本仓库的 node_modules。client 半边的体积是
 * **这一轮唯一的体积变量**（宿主闭包只跟着上游 dsh 变），所以它值多少、裁在哪，
 * 必须能在一个只有 impl/node_modules 的环境里单独量出来。
 */
/**
 * client 半边的体积账：`{ packages, files, bytes, pruned, perPackage }`。
 *
 * 抽出来是给 `tools/pack-client.test.mjs` 用的 —— 12 MB 预算只有当它能被一个
 * 不依赖宿主闭包的测试守住时才算数，否则"这次没超"只是一句话。
 */
export function computeClientStats() {
  const client = resolveClientClosure();
  const closure = {
    packages: client.packages, missing: [], roots: client.roots, softMissing: client.softMissing,
  };
  const collected = collectEntries({
    closure, modulesDir: CLIENT_MODULES, includeProfileAssets: false, patches: false,
  });
  // 只统计 client 闭包自己的条目。collectEntries 还会顺手塞进 pty-shim /
  // session-query / vendor/prebuilt / intl-polyfill 这些与 client 半边无关的东西，
  // 把它们算进"净增量"会让这个数字既不可比也不可信。
  const clientRels = client.packages.map((p) => `node_modules/${p.rel}/`);
  const mine = collected.entries.filter((e) => clientRels.some((r) => e.path.startsWith(r)));
  const files = mine.length;
  const bytes = mine.reduce((n, e) => n + (e.data ? e.data.length : fs.statSync(e.abs).size), 0);

  const perPackage = client.packages.map((p) => ({ rel: p.rel, raw: dirBytes(p.dir), kept: 0 }));
  const byRel = new Map(perPackage.map((r) => [`node_modules/${r.rel}/`, r]));
  for (const e of mine) {
    const hit = [...byRel.entries()].find(([prefix]) => e.path.startsWith(prefix));
    if (hit) hit[1].kept += fs.statSync(e.abs).size;
  }
  perPackage.sort((a, b) => b.kept - a.kept);

  return {
    packages: client.packages.length,
    roots: client.roots.length,
    softMissing: client.softMissing,
    files,
    bytes,
    rawBytes: perPackage.reduce((s, r) => s + r.raw, 0),
    pruned: collected.pruneStats,
    perPackage,
    budgetBytes: CLIENT_BUDGET_BYTES,
    overBudget: bytes > CLIENT_BUDGET_BYTES,
  };
}

function reportClient() {
  const stats = computeClientStats();
  const prunedBytes = stats.pruned.reduce((s, r) => s + r.bytes, 0);

  log('');
  log(`client 半边 ${stats.packages} 包（根 ${stats.roots}，软缺 ${stats.softMissing.length}）`);
  log(`裁剪前      ${mb(stats.rawBytes)} MB`);
  log(`裁剪后      ${stats.files} 文件 / ${mb(stats.bytes)} MB`);
  log(`裁掉        ${stats.pruned.reduce((s, r) => s + r.files, 0)} 文件 / ${mb(prunedBytes)} MB`);
  log(`预算        ${mb(CLIENT_BUDGET_BYTES)} MB → ${stats.overBudget ? '超了' : '未超'}`);
  if (stats.softMissing.length) {
    log(`软缺        ${stats.softMissing.slice(0, 6).join(', ')}${stats.softMissing.length > 6 ? ' …' : ''}`);
  }
  log('');
  log('每包（裁剪后）：');
  for (const r of stats.perPackage) log(`  ${mb(r.kept).padStart(7)} MB  ${r.rel}${r.raw !== r.kept ? `  (原 ${mb(r.raw)} MB)` : ''}`);
  log('');
  log('每规则省下：');
  printPruneTable(stats.pruned);
  log('');

  writeJson(REPORT_PATH, { mode: 'report-client', ...stats });
  return stats.overBudget ? 3 : 0;
}

function dirBytes(dir) {
  let total = 0;
  walkFiles(dir, (_sub, _abs, size) => { total += size; });
  return total;
}

// ── 模式 ─────────────────────────────────────────────────────────────────────
function check({ modulesDir }) {
  if (!fs.existsSync(OUT_ZIP)) {
    console.error(`没有 ${path.relative(IMPL, OUT_ZIP)}，先构建：node impl/tools/pack-runtime.mjs`);
    return 1;
  }
  const manifest = loadManifest();
  // buildId 与 build() 同源：prepareEntries() 保证「先转译、再算指纹」这条顺序。
  const { buildId: expected } = prepareEntries({ modulesDir, manifest });
  let actual;
  try {
    actual = JSON.parse(readZipFile(OUT_ZIP, 'runtime.json').toString('utf8')).buildId;
  } catch (e) {
    console.error(`读不出 zip 里的 runtime.json：${e.message}`);
    return 1;
  }
  if (actual !== expected) {
    console.error(`不一致：zip buildId=${actual}，当前输入 buildId=${expected}`);
    console.error('输入变了但 zip 没重建。跑：node impl/tools/pack-runtime.mjs');
    return 1;
  }
  console.log(`一致：buildId=${expected}`);
  return 0;
}

function verifyTmpDir() {
  return path.join('/tmp', 'dsh-runtime-verify');
}

const BOOT_SCRIPT = `
const { runProfile } = await import('@deepseek-ai/dsh/profile-boot');
const { loadLayeredEnv } = await import('@deepseek-ai/dsh-app-boot');
const { ctx, shutdown } = await runProfile({ environment: loadLayeredEnv('dsh'), profile: 'android', patchFiles: [], args: [] });
const names = ['typertGateway', 'connection', 'fs', 'shell', 'sandbox'];
console.log('SERVICES', names.map((k) => k + '=' + (ctx.get(k) ? 'ok' : 'MISSING')).join(' '));
await shutdown.shutdown(0);
`;

/**
 * 只跑闸门，不重建：对**磁盘上现有的** runtime.zip 做一次运行期入口 import 检查。
 *
 * 打包流程里 build() 已经自动跑过一次；这个模式是给「拿到别人构建的 zip」
 * 「怀疑 APK 里那份有问题」以及本轮那种「解包现有产物验证一次」用的。
 */
function gateExisting() {
  if (!fs.existsSync(OUT_ZIP)) {
    console.error(`没有 ${path.relative(IMPL, OUT_ZIP)}，先构建：node impl/tools/pack-runtime.mjs`);
    return 1;
  }
  const gate = gateRuntimeImports({ zipPath: OUT_ZIP });
  if (gate.ok) {
    log(gate.message);
    for (const s of gate.skipped) log(`  跳过 ${s.file}（白名单）：${s.reason}`);
    return 0;
  }
  console.error(gate.message);
  return 1;
}

/**
 * 只跑启动闸门，不重建：对**磁盘上现有的** runtime.zip 真起一次 harness.js。
 *
 * 与 `--gate` 的分工：`--gate` 验「每个入口 .mjs 能 import」，这条验「dsh 起得来」。
 * 给「拿到别人构建的 zip」「怀疑 APK 里那份有问题」以及排障时单独复跑用。
 */
async function gateExistingBoot() {
  if (!fs.existsSync(OUT_ZIP)) {
    console.error(`没有 ${path.relative(IMPL, OUT_ZIP)}，先构建：node impl/tools/pack-runtime.mjs`);
    return 1;
  }
  const gate = await gateRuntimeBoot({ zipPath: OUT_ZIP });
  if (gate.ok) {
    log(gate.message);
    return 0;
  }
  console.error(gate.message);
  return 1;
}

async function verify({ modulesDir, skipBootGate = false }) {
  const built = await build({ modulesDir, skipBootGate });
  const dir = verifyTmpDir();
  const n = extractZip(built.zipPath, dir);
  fs.mkdirSync(path.join(dir, 'dsh-home', 'profiles'), { recursive: true });
  fs.cpSync(path.join(dir, 'profile'), path.join(dir, 'dsh-home', 'profiles', 'android'), { recursive: true });
  fs.rmSync(path.join(dir, 'profile'), { recursive: true, force: true });

  log(`解压 ${n} 个文件 → ${dir}`);
  log(`起一次 profile（DSH_HOME=${dir}/dsh-home）...`);

  const r = spawnSync(process.execPath, ['--input-type=module', '-e', BOOT_SCRIPT], {
    cwd: dir,
    encoding: 'utf8',
    timeout: 180000,
    env: { ...process.env, DSH_HOME: path.join(dir, 'dsh-home'), DSH_PORT: '0' },
  });
  process.stdout.write(r.stdout ?? '');
  if (r.stderr) process.stderr.write(r.stderr);
  if (r.error) console.error(r.error.message);

  const line = (r.stdout ?? '').split('\n').find((l) => l.startsWith('SERVICES ')) ?? '';
  // gateway / connection / fs / shell 是「闭包完整」的判据；
  // sandbox 由 DSH_SANDBOX_ANDROID 决定挂不挂，本机没探测到 landlock 时 MISSING 是预期。
  const required = ['typertGateway', 'connection', 'fs', 'shell'];
  const bad = required.filter((k) => !line.includes(`${k}=ok`));
  const sandboxOk = line.includes('sandbox=ok');

  const verifyResult = {
    ok: bad.length === 0 && r.status === 0,
    services: line,
    exitCode: r.status,
    dir,
  };
  writeJson(path.join(IMPL, '.artifacts', 'pack-verify.json'), verifyResult);
  writeJson(REPORT_PATH, { ...built.report, verify: verifyResult });

  if (r.status !== 0) {
    console.error(`\n验收失败：boot 退出码 ${r.status}`);
    return 1;
  }
  if (bad.length > 0) {
    console.error(`\n验收失败：${bad.join(', ')} MISSING —— 有运行时依赖被裁掉了，看上面的 import 报错，放宽对应规则`);
    return 1;
  }
  log(`\n验收通过${sandboxOk ? '' : '（sandbox MISSING 是预期：没设 DSH_SANDBOX_ANDROID=landlock）'}`);
  return 0;
}

function updateManifest({ dumpPath, modulesDir }) {
  const { manifest, staticOff, items } = buildManifest({ dumpPath, modulesDir });
  writeJson(MANIFEST_PATH, manifest);
  log(`写入 ${path.relative(IMPL, MANIFEST_PATH)}`);
  log(`  dump 条目 ${items}，live ${manifest.roots.live.length}，表达式 ${manifest.roots.expression.length}，静态禁用 ${new Set(staticOff).size}`);
  if (manifest.packages != null) {
    log(`  闭包 ${manifest.packages} 包；裁剪省下 ${manifest.pruned.reduce((s, r) => s + r.bytes, 0) / 1048576} MB`);
  }
  return 0;
}

// ── 入口 ─────────────────────────────────────────────────────────────────────
const USAGE = `用法：node impl/tools/pack-runtime.mjs [选项]

不带选项      打全量 runtime.zip（默认动作会写盘，请确认参数无误）
  --check             只校验 zip 的 buildId 与当前输入一致，不写盘（CI 门禁用）
  --report            只打印体积统计，不写 zip
  --report-client     只量 client 半边的体积账（不需要宿主闭包）
  --gate              只对现有 runtime.zip 跑运行期入口 import 闸门，不重建
  --gate-boot         只对现有 runtime.zip 跑启动闸门（真起一次 harness.js），不重建
  --skip-boot-gate    打包时跳过启动闸门（只在确认构建机起不了 node 时才用）
  --verify            构建 + 解压到临时目录 + 起一次 profile 自检
  --update-manifest   从 dump 重新生成 runtime-manifest.json
  --modules <dir>     源 node_modules 目录（默认 $DSH_ROOT 或内置路径）
  --dump <path>       --update-manifest 的输入 dump 文件
  -h, --help          打印本帮助（不写盘，退出码 0）

未知参数一律报错退出（退出码 2）：宁可让人看到用法，也不要静默打出一个包。`;

/** 带值选项：这几个会吃掉后面一个 token。 */
const VALUE_FLAGS = new Set(['--modules', '--dump']);
/** 纯开关选项。 */
const BOOL_FLAGS = new Set([
  '--check', '--verify', '--report', '--report-client', '--update-manifest', '--gate',
  '--gate-boot', '--skip-boot-gate',
]);

/**
 * 解析参数并校验，一趟做完。返回 `{ error }` 或 `{ has, opt }`。
 *
 * 为什么一趟：以前拆成两步（先校验白名单，再用 `argv.indexOf` 逐个取值），
 * 结果「值缺失」的判断写了两遍，而后一遍在第一步通过后永不触发 —— 是死路径，
 * 且它 `throw` 出去没人接，用户看到的是栈回溯而不是用法说明。
 *
 * 白名单仍然是唯一的真源：没列进两个 Set 的 `--xxx` 一律拒绝。这样打错的
 * `--chek` 不会被静默忽略后**真的跑一次全量打包并覆盖 runtime.zip**（实测中遇到过）。
 */
function parseArgs(argv) {
  const flags = new Set();
  const values = new Map();
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i];
    if (VALUE_FLAGS.has(a)) {
      const v = argv[i + 1];
      if (v === undefined || v.startsWith('--')) return { error: `${a} 需要一个值` };
      // 同一个选项给多次时取第一次，与原 `argv.indexOf` 的行为一致。
      if (!values.has(a)) values.set(a, v);
      i += 1;
    } else if (BOOL_FLAGS.has(a)) {
      flags.add(a);
    } else {
      return { error: `未知参数：${a}` };
    }
  }
  return {
    has: (flag) => flags.has(flag),
    opt: (name, fallback) => values.get(`--${name}`) ?? fallback,
  };
}

function main(argv) {
  if (argv.includes('--help') || argv.includes('-h')) {
    console.log(USAGE);
    return 0;
  }
  const args = parseArgs(argv);
  if (args.error !== undefined) {
    console.error(`${args.error}\n\n${USAGE}`);
    return 2;
  }
  const { has, opt } = args;

  const modulesArg = opt('modules', null) ?? process.env.DSH_ROOT ?? DEFAULT_MODULES;
  const modulesDir = resolveModulesDir(modulesArg);
  if (!fs.existsSync(modulesDir)) {
    console.error(`源 node_modules 不存在：${modulesDir}\n用 --modules 或 DSH_ROOT 指定 dsh 的安装目录`);
    return 1;
  }

  if (has('--update-manifest')) {
    return updateManifest({ dumpPath: opt('dump', '/tmp/dump.json'), modulesDir });
  }
  if (has('--report-client')) return reportClient();
  if (has('--report')) return reportOnly({ modulesDir });
  // --check 必须先于 --gate / --gate-boot / --verify：组合给定时不能短路跳过一致性校验。
  if (has('--check')) {
    const rc = check({ modulesDir });
    if (rc !== 0) return rc;
    if (!has('--gate') && !has('--gate-boot') && !has('--verify')) return 0;
  }
  if (has('--gate')) return gateExisting();
  if (has('--gate-boot')) return gateExistingBoot();
  if (has('--verify')) return verify({ modulesDir, skipBootGate: has('--skip-boot-gate') });

  return mainBuild({ modulesDir, skipBootGate: has('--skip-boot-gate') });
}

/** 默认动作：全量打包 + 打印汇总。异步只因为启动闸门要等一次真启动。 */
async function mainBuild({ modulesDir, skipBootGate }) {
  const built = await build({ modulesDir, skipBootGate });
  const r = built.report;
  log(`buildId   ${r.buildId}`);
  log(`包        ${r.packages}（含 1 个 vendored 插件）`);
  log(`文件      ${r.files}`);
  log(`解压后    ${mb(r.uncompressedBytes)} MB`);
  log(`zip       ${mb(r.zipBytes)} MB → ${path.relative(IMPL, built.zipPath)}`);
  log(`裁剪省下  ${mb(r.pruned.reduce((s, x) => s + x.bytes, 0))} MB`);
  printPruneTable(r.pruned);
  log(`补丁      ${r.patched.length} 处${r.patched.length === 0 ? '' : ''}`);
  for (const p of r.patched) log(`  · ${p.path}`);
  log(`闸门      ${r.importGate.checked} 个运行期入口 .mjs 全部可 import（${(r.importGate.durationMs / 1000).toFixed(1)} s）`);
  const bg = r.bootGate;
  log(`启动闸门  ${bg.skipped
    ? `跳过：${bg.reason}`
    : `gateway ${bg.gatewayMs} ms / 插件 ${bg.plugins?.plugins} 个 / active ${bg.plugins?.active}`
      + `${bg.plugins?.pending ? ` / pending ${bg.plugins.pending}` : ''}（${(bg.durationMs / 1000).toFixed(1)} s）`}`);
  log(`报告      ${path.relative(IMPL, REPORT_PATH)}`);
  return 0;
}

// 只有直接运行时才执行 CLI：`tools/pack-client.test.mjs` 要 import 这个文件来
// 拿 computeClientStats()，而 import 时跑一遍 main() 会把测试进程带进命令行解析。
const invokedDirectly = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (invokedDirectly) {
  // main() 是 async 只因为启动闸门要等一次真启动；退出码仍走 process.exitCode，
  // 这样 stdout 不会被 process.exit() 截断（失败日志的最后 30 行必须打全）。
  Promise.resolve()
    .then(() => main(process.argv.slice(2)))
    .then((code) => { process.exitCode = code; })
    .catch((e) => {
      // 预期内的失败（源树不完整、dump 不存在……）只打一行，不打栈：栈只会淹没原因
      console.error(`\n${e.message}`);
      process.exitCode = 1;
    });
}
