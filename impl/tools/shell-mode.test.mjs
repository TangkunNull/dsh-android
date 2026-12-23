// shell-mode 插件的单元测试 + 非 landlock 组合的真实 profile 冒烟。
//
// 单元测试：
//   * 导出形状（name / 默认导出类 / 静态 inject / 静态 Config 继承）
//   * `sandboxMode` getter 取 `ctx.sandboxPolicy.defaultMode`（permission-presets
//     构造检查的判据）
//
// 冒烟（可选跳过：机器上没有 /tmp/dshcli/node_modules 时）：
//   * 以 `DSH_SANDBOX_ANDROID=none` 真起一次 android profile
//   * 断言 ctx.shell 存在且 sandboxMode === 'workspace-write'
//   * 断言 ctx.permissionPresets 存在、`permissionPresets/catalog` RPC 成功且
//     包含 read-only / workspace-write / danger-full-access 三档
//   * 若 settings 服务在 profile 中：`settings/describe` 的 permission 命名空间
//     含可改的 `defaultPreset`。

import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import { ensureDshResolvable } from './dsh-resolve.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const IMPL = path.resolve(HERE, '..');
const PROFILE_SRC = path.join(IMPL, 'android', 'profile');
const SESSION_QUERY_SRC = path.join(IMPL, 'android', 'session-query');
const MODULES_SRC = process.env.DSH_MODULES_SRC || '/tmp/dshcli/node_modules';

ensureDshResolvable();
const shellMode = await import('../src/shell-mode/plugin.mjs');
const { LocalBashExecutor } = await import('@deepseek-ai/dsh-bash-local');

test('导出形状：name=shell-mode，默认导出 LocalBashExecutor 子类，inject 含 sandboxPolicy', () => {
  assert.equal(shellMode.name, 'shell-mode');
  assert.equal(shellMode.default, shellMode.LocalShellModeExecutor);
  assert.ok(Object.prototype.isPrototypeOf.call(LocalBashExecutor, shellMode.LocalShellModeExecutor));
  assert.deepEqual(shellMode.LocalShellModeExecutor.inject, ['subprocess', 'sandboxPolicy']);
  // 父类的 Config 通过静态继承可见（cordis 加载插件时读它）
  assert.equal(typeof shellMode.LocalShellModeExecutor.Config, 'function');
});

test('sandboxMode getter 返回 ctx.sandboxPolicy.defaultMode', () => {
  const inst = Object.create(shellMode.LocalShellModeExecutor.prototype);
  Object.defineProperty(inst, 'ctx', {
    value: { sandboxPolicy: { defaultMode: 'workspace-write' } },
  });
  assert.equal(inst.sandboxMode, 'workspace-write');

  const ro = Object.create(shellMode.LocalShellModeExecutor.prototype);
  Object.defineProperty(ro, 'ctx', {
    value: { sandboxPolicy: { defaultMode: 'read-only' } },
  });
  assert.equal(ro.sandboxMode, 'read-only');
});

/** 把 src 的顶层条目 symlink 进 dest（scoped 包要真目录 + 逐个子项链接）。 */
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
  const home = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-shell-mode-home-'));
  const profileDir = path.join(home, 'profiles', 'android');
  fs.mkdirSync(profileDir, { recursive: true });
  for (const file of ['package.json', 'cordis.yml', 'cordis.patch.yml']) {
    fs.copyFileSync(path.join(PROFILE_SRC, file), path.join(profileDir, file));
  }
  const nodeModules = path.join(profileDir, 'node_modules');
  linkModules(MODULES_SRC, nodeModules);

  const androidScope = path.join(nodeModules, '@dsh-android');
  fs.mkdirSync(androidScope, { recursive: true });
  for (const name of fs.readdirSync(path.join(PROFILE_SRC, 'node_modules', '@dsh-android'))) {
    const link = path.join(androidScope, name);
    if (fs.existsSync(link)) continue;
    // 复制而不是 symlink：Node 默认按 realpath 解析模块，壳里的
    // `../../../../node/...` 必须相对临时布局的根，而不是仓库里的 profile 源目录。
    fs.cpSync(path.join(PROFILE_SRC, 'node_modules', '@dsh-android', name), link, { recursive: true });
  }
  if (fs.existsSync(SESSION_QUERY_SRC)) {
    const link = path.join(androidScope, 'session-query');
    if (!fs.existsSync(link)) fs.symlinkSync(SESSION_QUERY_SRC, link, 'junction');
  }
  // 壳包的 re-export 是 `../../../../node/<plugin>/plugin.mjs`：在 zip 布局里
  // `node_modules/` 与 `node/` 同属 runtime 根。测试布局把 node_modules 放在
  // profile 目录里，所以这里把 runtime-src/node 链到 profile/node 对齐相对层级。
  const nodeLink = path.join(profileDir, 'node');
  if (!fs.existsSync(nodeLink)) {
    fs.symlinkSync(path.join(IMPL, 'android', 'harness', 'runtime-src', 'node'), nodeLink, 'junction');
  }
  return { home, profileDir, nodeModules };
}

const hasModules = fs.existsSync(path.join(MODULES_SRC, '@deepseek-ai', 'dsh'));

test('真实 profile 冒烟：none 组合下 shell/permissionPresets/settings 可用', { skip: hasModules ? false : `缺少 ${MODULES_SRC}` }, async () => {
  const { home } = prepareProfile();
  const work = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-shell-mode-work-'));
  fs.mkdirSync(path.join(work, 'workspace'), { recursive: true });
  fs.mkdirSync(path.join(work, 'tmp'), { recursive: true });

  const saved = {};
  const keys = [
    'DSH_HOME', 'DSH_PROFILE', 'DSH_WORK_DIR', 'DSH_WORKSPACE_ROOT',
    'TMPDIR', 'DSH_SOCKET', 'DSH_ENDPOINT', 'DSH_PORT',
    'DSH_SANDBOX_ANDROID', 'DSH_PERMISSION_MODE',
  ];
  for (const k of keys) saved[k] = process.env[k];

  process.env.DSH_HOME = home;
  process.env.DSH_PROFILE = 'android';
  process.env.DSH_WORK_DIR = work;
  process.env.DSH_WORKSPACE_ROOT = path.join(work, 'workspace');
  process.env.TMPDIR = path.join(work, 'tmp');
  process.env.DSH_SOCKET = path.join(work, 'h.sock');
  process.env.DSH_ENDPOINT = path.join(work, 'h.json');
  process.env.DSH_PORT = '0';
  process.env.DSH_SANDBOX_ANDROID = 'none';
  delete process.env.DSH_PERMISSION_MODE;

  const { runProfile } = await import('@deepseek-ai/dsh/profile-boot');
  const { loadLayeredEnv } = await import('@deepseek-ai/dsh-app-boot');

  const { ctx, shutdown } = await runProfile({
    environment: loadLayeredEnv('dsh'),
    profile: 'android',
    patchFiles: [],
    args: [],
  });

  try {
    const shell = ctx.get('shell');
    assert.ok(shell, 'none 组合下 ctx.shell 应存在');
    assert.equal(shell.sandboxMode, 'workspace-write');

    const permissionPresets = ctx.get('permissionPresets');
    assert.ok(permissionPresets, 'permissionPresets 应始终挂载');

    const connection = ctx.get('connection');
    const gateway = ctx.get('typertGateway');
    assert.ok(connection && gateway, 'gateway/connection 应存在');
    const peer = connection.createPeer({ principal: { kind: 'owner' } });

    const catalog = await gateway.invoke({
      namespace: 'permissionPresets',
      method: 'catalog',
      args: {},
      peer,
    });
    const values = (catalog?.options ?? []).map((o) => o.value);
    for (const want of ['read-only', 'workspace-write', 'danger-full-access']) {
      assert.ok(values.includes(want), `catalog 缺 ${want}：${JSON.stringify(values)}`);
    }

    let describedNamespaces = null;
    if (ctx.get('settings')) {
      const described = await gateway.invoke({
        namespace: 'settings',
        method: 'describe',
        args: {},
        peer,
      });
      describedNamespaces = (described?.namespaces ?? []).map((n) => n.ns);
      const permNs = (described?.namespaces ?? []).find((n) => {
        const value = n.value ?? {};
        return n.ns === 'permission' || 'defaultPreset' in value || 'defaultPreset' in n.schema;
      });
      assert.ok(permNs, `settings/describe 中没有 permission 命名空间：${JSON.stringify(describedNamespaces)}`);
      const hasDefaultPreset = Object.prototype.hasOwnProperty.call(permNs.value ?? {}, 'defaultPreset')
        || JSON.stringify(permNs.schema ?? '').includes('defaultPreset');
      assert.ok(hasDefaultPreset, `permission 命名空间缺 defaultPreset：${JSON.stringify(permNs.value)}`);
    }

    console.log(
      `[shell-mode smoke] shell.sandboxMode=${shell.sandboxMode} catalog=${JSON.stringify(values)}` +
      ` settings=${describedNamespaces === null ? '(absent)' : JSON.stringify(describedNamespaces)}`,
    );
  } finally {
    await shutdown.shutdown(0);
    for (const k of keys) {
      if (saved[k] === undefined) delete process.env[k];
      else process.env[k] = saved[k];
    }
    fs.rmSync(home, { recursive: true, force: true });
    fs.rmSync(work, { recursive: true, force: true });
  }
});
