// 端到端：真的起 harness.js（同一个 node、同一份桥代码），通过 unix socket
// 让桥去装一个包，再从 plugins list 与磁盘两侧确认它真的装上了。
//
// 为什么必须有这一步：单测能证明安装器会解 tar，但证明不了「桥真的会在
// pnpm-missing 时换过去」「装完的目录正好是 dsh 会去读的那个」。这两件事只有
// 把整条链跑起来才看得见，而设备上验证一轮要装机 + 回传日志。
//
// 用法（node 24 是设备上 libnode 的版本线）：
//   node --version   # v24.x
//   node tools/e2e-builtin-install.mjs
//
// 依赖：DSH_MODULES_SRC（默认 /tmp/dshcli/node_modules，pack-runtime 的输入）。
// 不会写入那个目录：只把它的顶层包逐个 symlink 进临时 profile 的 node_modules，
// 新装的包落在真实目录里。

import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';

import { startRegistry } from './mock-registry.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const IMPL = path.resolve(HERE, '..');
const HARNESS_DIR = path.join(IMPL, 'android', 'harness', 'runtime-src');
const PROFILE_SRC = path.join(IMPL, 'android', 'profile');
const SESSION_QUERY_SRC = path.join(IMPL, 'android', 'session-query');
const MODULES_SRC = process.env.DSH_MODULES_SRC || '/tmp/dshcli/node_modules';
const TOKEN = 'e2e-install-token-0123456789';
const PKG = 'dsh-e2e-plugin';
const PKG_VERSION = '1.4.2';

function log(...args) {
  console.log('[e2e]', ...args);
}

function assert(cond, message) {
  if (!cond) throw new Error(message);
}

/** 把 `src` 的每个顶层条目 symlink 进 `dest`（scoped 包要真目录 + 逐个子项链接）。 */
function linkModules(src, dest) {
  fs.mkdirSync(dest, { recursive: true });
  for (const entry of fs.readdirSync(src)) {
    if (entry.startsWith('.')) continue;
    const from = path.join(src, entry);
    const to = path.join(dest, entry);
    const stat = fs.lstatSync(from);
    if (entry.startsWith('@') && stat.isDirectory()) {
      fs.mkdirSync(to, { recursive: true });
      for (const child of fs.readdirSync(from)) {
        fs.symlinkSync(path.join(from, child), path.join(to, child), 'junction');
      }
      continue;
    }
    fs.symlinkSync(from, to, stat.isDirectory() ? 'junction' : 'file');
  }
}

/** 临时 profile：与设备上 `$DSH_HOME/profiles/android` 同一个形状。 */
function prepareProfile() {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-e2e-home-'));
  const profileDir = path.join(home, 'profiles', 'android');
  fs.mkdirSync(profileDir, { recursive: true });
  for (const file of ['package.json', 'cordis.yml', 'cordis.patch.yml']) {
    fs.copyFileSync(path.join(PROFILE_SRC, file), path.join(profileDir, file));
  }
  const nodeModules = path.join(profileDir, 'node_modules');
  linkModules(MODULES_SRC, nodeModules);

  // 仓库里那几个 @dsh-android/* 包是 profile 自带的（设备上随 runtime.zip 解出来）。
  const androidScope = path.join(nodeModules, '@dsh-android');
  fs.mkdirSync(androidScope, { recursive: true });
  for (const name of fs.readdirSync(path.join(PROFILE_SRC, 'node_modules', '@dsh-android'))) {
    fs.symlinkSync(path.join(PROFILE_SRC, 'node_modules', '@dsh-android', name), path.join(androidScope, name), 'junction');
  }
  // session-query 的实现目录不叫包名，靠 pack-runtime 改名；这里手动放一份。
  if (fs.existsSync(SESSION_QUERY_SRC)) {
    fs.symlinkSync(SESSION_QUERY_SRC, path.join(androidScope, 'session-query'), 'junction');
  }
  return { home, profileDir, nodeModules };
}

/** 等 socket 文件出现（harness 先 listen 再 boot dsh）。 */
async function waitForSocket(socketPath, child, timeoutMs = 30_000) {
  const started = Date.now();
  while (Date.now() - started < timeoutMs) {
    if (fs.existsSync(socketPath)) return;
    if (child.exitCode !== null) throw new Error(`harness exited early (code ${child.exitCode})`);
    await new Promise((r) => setTimeout(r, 100));
  }
  throw new Error(`socket never appeared: ${socketPath}`);
}

/** 连桥、握手、按行收发。 */
async function connectBridge(socketPath) {
  const socket = net.connect(socketPath);
  socket.setEncoding('utf8');
  let buf = '';
  const pending = new Map();
  const frames = [];
  socket.on('data', (chunk) => {
    buf += chunk;
    let i;
    while ((i = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, i);
      buf = buf.slice(i + 1);
      if (!line.trim()) continue;
      const frame = JSON.parse(line);
      frames.push(frame);
      const waiter = pending.get(frame.id);
      if (waiter) { pending.delete(frame.id); waiter(frame); }
    }
  });
  await new Promise((resolve, reject) => {
    socket.once('connect', resolve);
    socket.once('error', reject);
  });

  let nextId = 1;
  const request = (frame, timeoutMs = 120_000) => {
    const id = nextId++;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => { pending.delete(id); reject(new Error(`timeout waiting for ${frame.t}/${frame.op ?? ''}`)); }, timeoutMs);
      pending.set(id, (reply) => { clearTimeout(timer); resolve(reply); });
      socket.write(`${JSON.stringify({ ...frame, id })}\n`);
    });
  };
  return { socket, frames, request };
}

async function main() {
  log('node', process.version, 'modules', MODULES_SRC);
  assert(fs.existsSync(path.join(MODULES_SRC, '@deepseek-ai', 'dsh-app-boot')), `${MODULES_SRC} 不像 dsh 的 node_modules`);
  assert(fs.existsSync(path.join(HARNESS_DIR, 'harness.js')), 'harness.js 不在 runtime-src（先跑 sync-harness-assets.mjs）');

  // 一个带一层依赖的包：既验证扁平安装，又验证依赖也真的落盘。
  // 它声明 `dsh.bundle` + 一个空 patch，才能出现在 `plugins list` 里并被
  // `setBundleEnabled` 接受 —— 真实插件包就是这么声明的（没有 dsh.bundle 的包
  // 只是普通依赖，插件管理器不会把它当 bundle 列出）。
  const registry = await startRegistry([
    {
      name: PKG,
      version: PKG_VERSION,
      dependencies: { 'dsh-e2e-dep': '^1.0.0' },
      files: { 'cordis.patch.yml': '[]\n' },
      manifestExtra: { dsh: { bundle: { patch: './cordis.patch.yml' } } },
    },
    { name: 'dsh-e2e-dep', version: '1.0.5' },
  ]);
  log('mock registry', registry.url);

  const { home, profileDir } = prepareProfile();
  const workDir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-e2e-work-'));
  const socketPath = path.join(workDir, 'harness.sock');
  const endpointPath = path.join(workDir, 'harness.endpoint.json');
  const harnessLog = path.join(workDir, 'harness.log');

  const env = {
    ...process.env,
    DSH_HOME: home,
    DSH_MODULES: MODULES_SRC,
    DSH_WORK_DIR: workDir,
    DSH_SOCKET: socketPath,
    DSH_ENDPOINT: endpointPath,
    DSH_PROFILE: 'android',
    DSH_TOKEN: TOKEN,
    DSH_HARNESS_DIR: HARNESS_DIR,
    // 桌面没有 landlock 探测，明确写 none，profile 走 bash-local 那条组合。
    DSH_SANDBOX_ANDROID: process.env.DSH_SANDBOX_ANDROID || 'none',
    DSH_RG_PATH: process.env.DSH_RG_PATH || '',
    DSH_PTY_NATIVE: process.env.DSH_PTY_NATIVE || '',
    // 设备上没有 pnpm —— 本机要复现那个事实，就得把它从 PATH 里拿掉。
    // 注意这会同时藏掉 npm/npx；harness 与 dsh 本身只用到 node 内置能力。
    PATH: '/usr/bin:/bin',
  };

  const out = fs.createWriteStream(harnessLog, { flags: 'w' });
  // harness.js 是 CommonJS，而 impl/package.json 写着 "type": "module" —— 从
  // runtime-src 直接跑会被当成 ESM（`require is not defined`）。设备上不存在这个
  // 问题（解包目录里没有 package.json），所以这里只做一件最小的事：把入口复制成
  // .cjs 再跑。它内部用 DSH_HARNESS_DIR 找桥模块，位置不受影响。
  const harnessEntry = path.join(workDir, 'harness.cjs');
  fs.copyFileSync(path.join(HARNESS_DIR, 'harness.js'), harnessEntry);
  const child = spawn(process.execPath, [harnessEntry], {
    cwd: workDir,
    env,
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  child.stdout.pipe(out);
  child.stderr.pipe(out);
  const stop = () => {
    try { child.kill('SIGTERM'); } catch { /* already gone */ }
  };
  process.on('exit', stop);

  try {
    await waitForSocket(socketPath, child);
    log('socket up', socketPath);

    const bridge = await connectBridge(socketPath);
    bridge.socket.write(`${JSON.stringify({ t: 'hello', proto: 1, token: TOKEN, sessionId: 'e2e' })}\n`);
    // welcome 不带 id：直接在帧流里等。
    const welcome = await new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error('no welcome frame')), 30_000);
      const tick = setInterval(() => {
        const hit = bridge.frames.find((f) => f.t === 'welcome');
        if (hit) { clearTimeout(timer); clearInterval(tick); resolve(hit); }
      }, 50);
    });
    log('welcome', welcome.models?.length ?? 0, 'models');

    // 等 gateway 接上：桥的 install 分支会自己等，但先探一次列表能更早暴露
    // 「dsh 没起来」这种问题（否则要等 120 秒的 backend-not-ready）。
    const list0 = await bridge.request({ t: 'plugins', op: 'list' }, 180_000);
    assert(!list0.code, `plugins list failed: ${list0.code} ${list0.message ?? ''}`);
    log('plugins list ok, bundles=', list0.v.bundles.length);

    const started = await bridge.request({
      t: 'plugins', op: 'install', spec: PKG, requestId: 'e2e-1', registry: registry.url,
    });
    assert(started.v?.state === 'running', `install did not start: ${JSON.stringify(started)}`);
    log('install started', started.v.requestId);

    let lastStage = null;
    let final = null;
    const deadline = Date.now() + 180_000;
    while (Date.now() < deadline) {
      const status = await bridge.request({ t: 'plugins', op: 'install-status', requestId: 'e2e-1' });
      const v = status.v ?? {};
      if (v.stage && v.stage !== lastStage) {
        lastStage = v.stage;
        log('stage', v.stage, `(${Math.round((v.elapsedMs ?? 0) / 1000)}s)`);
      }
      if (v.state === 'done') { final = v; break; }
      await new Promise((r) => setTimeout(r, 300));
    }
    assert(final, 'install never settled');
    log('install result', JSON.stringify({
      changed: final.result?.changed,
      application: final.result?.application,
      target: final.result?.target,
      version: final.result?.version,
      error: final.result?.error ?? null,
      warnings: final.result?.warnings ?? null,
      packageKind: final.result?.packageResult?.kind,
      bridgeError: final.error ?? null,
    }, null, 2));

    assert(!final.error, `bridge error: ${final.error ? `${final.error.code} ${final.error.message}` : ''}`);
    assert(final.result?.changed === true, 'install did not report changed');
    assert(final.result?.packageResult?.kind === 'builtin', 'install did not go through the builtin installer');

    // ---- 磁盘侧 ----------
    const installedPkg = path.join(profileDir, 'node_modules', PKG, 'package.json');
    const installedDep = path.join(profileDir, 'node_modules', 'dsh-e2e-dep', 'package.json');
    assert(fs.existsSync(installedPkg), `missing ${installedPkg}`);
    assert(fs.existsSync(installedDep), `missing dependency ${installedDep}`);
    const manifest = JSON.parse(fs.readFileSync(installedPkg, 'utf8'));
    const depManifest = JSON.parse(fs.readFileSync(installedDep, 'utf8'));
    assert(manifest.version === PKG_VERSION, `installed version ${manifest.version}`);
    assert(depManifest.version === '1.0.5', `dependency version ${depManifest.version}`);

    const profileManifest = JSON.parse(fs.readFileSync(path.join(profileDir, 'package.json'), 'utf8'));
    assert(profileManifest.dependencies?.[PKG] === PKG_VERSION, 'profile package.json was not updated');
    log('profile dependencies', JSON.stringify(profileManifest.dependencies));

    // ---- 桥侧 ----------
    const list1 = await bridge.request({ t: 'plugins', op: 'list' });
    log('list after install', list1.v.bundles.length, list1.v.bundles.map((b) => `${b.name}@${b.version ?? '?'}`).join(', '));
    const bundle = list1.v.bundles.find((b) => b.name === PKG);
    assert(bundle, `${PKG} does not appear in plugins list`);
    log('plugins list entry', JSON.stringify({
      name: bundle.name, version: bundle.version, installed: bundle.installed,
      enabled: bundle.enabled, availability: bundle.availability,
    }));
    assert(bundle.installed === true, 'list says the bundle is not installed');
    assert(bundle.version === PKG_VERSION, `list version ${bundle.version}`);

    log('OK');
    bridge.socket.destroy();
  } finally {
    stop();
    await registry.close();
    log('harness log:', harnessLog);
  }
}

main().catch((e) => {
  console.error('[e2e] FAILED:', e?.stack || String(e));
  process.exitCode = 1;
});
