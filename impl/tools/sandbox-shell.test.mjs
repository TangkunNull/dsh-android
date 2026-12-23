// dsh-sandbox-shell 垫片的 host 契约测试。
//
// 跑同一份 sandbox_shell.c 编出来的 host 产物（impl/.artifacts/sandbox-shell-host）：
// 往 DSH_SANDBOX_PROOT 指向一个打印 argv 的假脚本，断言垫片最终拼出的参数，以及
// 未就绪/禁用时「报错并以 127 退出、不回退系统 sh」的失败契约。真机 arm64 的 ELF
// 形态由 build_sandbox_shell.sh 的 file/readelf 自证。

import test, { after, before } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const BIN = join(here, '..', '.artifacts', 'sandbox-shell-host');

let base;

before(() => {
  base = mkdtempSync(join(tmpdir(), 'dsh-sandbox-shell-'));
});

after(() => {
  rmSync(base, { recursive: true, force: true });
});

/** 造一套「已就绪」的假沙箱环境；fake proot 把收到的 argv 逐行打印出来。 */
function makeSandbox(name) {
  const dir = join(base, name);
  const root = join(dir, 'rootfs');
  const workspace = join(dir, 'workspace');
  const libdir = join(dir, 'lib');
  const tmp = join(dir, 'tmp');
  const proot = join(dir, 'fake-proot');
  const loader = join(dir, 'fake-loader');
  mkdirSync(root, { recursive: true });
  mkdirSync(workspace, { recursive: true });
  mkdirSync(libdir, { recursive: true });
  mkdirSync(tmp, { recursive: true });
  writeFileSync(join(root, '.dsh-ready'), '');
  writeFileSync(proot, '#!/bin/sh\nfor a in "$@"; do printf \'%s\\n\' "$a"; done\n');
  chmodSync(proot, 0o755);
  writeFileSync(loader, '#!/bin/sh\nexit 0\n');
  chmodSync(loader, 0o755);
  return { dir, root, workspace, libdir, tmp, proot, loader };
}

function runShim(sandbox, configPath, args, extraEnv = {}, cwd = sandbox.dir) {
  const env = {
    PATH: process.env.PATH,
    DSH_SANDBOX_ROOT: sandbox.root,
    DSH_SANDBOX_PROOT: sandbox.proot,
    DSH_SANDBOX_LOADER: sandbox.loader,
    DSH_SANDBOX_LIBDIR: sandbox.libdir,
    DSH_WORKSPACE_ROOT: sandbox.workspace,
    DSH_SANDBOX_CONFIG: configPath,
    TMPDIR: sandbox.tmp,
    ...extraEnv,
  };
  const result = spawnSync(BIN, args, { env, cwd, encoding: 'utf8', timeout: 20000 });
  assert.equal(result.error, undefined, `spawn 失败：${result.error}`);
  return { code: result.status, stdout: result.stdout, stderr: result.stderr };
}

function writeConfig(sandbox, name, text) {
  const path = join(sandbox.dir, name);
  writeFileSync(path, text);
  return path;
}

/** 取 proot argv（fake proot 逐行输出）。 */
function prootArgs(stdout) {
  return stdout.split('\n').filter((line) => line.length > 0);
}

/** argv 里 `-w` 的下一个参数就是 guest cwd。 */
function workDirOf(stdout) {
  const args = prootArgs(stdout);
  const index = args.indexOf('-w');
  assert.notEqual(index, -1, `argv 里找不到 -w：${JSON.stringify(args)}`);
  return args[index + 1];
}

function ready(t) {
  if (existsSync(BIN)) return true;
  t.skip('缺少 host 产物 impl/.artifacts/sandbox-shell-host —— 先跑 impl/tools/build_sandbox_shell.sh');
  return false;
}

test('配置文件缺失：按默认启用，-w /root', (t) => {
  if (!ready(t)) return;
  const sandbox = makeSandbox('default');
  const r = runShim(sandbox, join(sandbox.dir, 'no-such-config.env'), ['-c', 'echo hi']);
  assert.equal(r.code, 0, r.stderr);
  assert.equal(workDirOf(r.stdout), '/root');
  assert.ok(prootArgs(r.stdout).includes(`--rootfs=${sandbox.root}`));
});

test('DEFAULT_CWD=workspace：-w 指向 workspace', (t) => {
  if (!ready(t)) return;
  const sandbox = makeSandbox('workspace-cwd');
  const config = writeConfig(sandbox, 'cfg.env', 'ENABLED=1\nDEFAULT_CWD=workspace\n');
  // cwd 放在 workspace 之外，才会落到默认目录逻辑。
  const r = runShim(sandbox, config, ['-c', 'echo hi'], {}, sandbox.tmp);
  assert.equal(r.code, 0, r.stderr);
  assert.equal(workDirOf(r.stdout), sandbox.workspace);
});

test('DEFAULT_CWD 缺省：-w /root', (t) => {
  if (!ready(t)) return;
  const sandbox = makeSandbox('root-cwd');
  const config = writeConfig(sandbox, 'cfg.env', 'ENABLED=1\n');
  const r = runShim(sandbox, config, ['-c', 'echo hi'], {}, sandbox.tmp);
  assert.equal(r.code, 0, r.stderr);
  assert.equal(workDirOf(r.stdout), '/root');
});

test('cwd 在 workspace 下时沿用 cwd（即使 DEFAULT_CWD=root）', (t) => {
  if (!ready(t)) return;
  const sandbox = makeSandbox('keep-cwd');
  const config = writeConfig(sandbox, 'cfg.env', 'ENABLED=1\nDEFAULT_CWD=root\n');
  const r = runShim(sandbox, config, ['-c', 'echo hi'], {}, sandbox.workspace);
  assert.equal(r.code, 0, r.stderr);
  assert.equal(workDirOf(r.stdout), sandbox.workspace);
});

test('ENABLED=0：报错并以 127 退出，不启动 proot、不回退 sh', (t) => {
  if (!ready(t)) return;
  const sandbox = makeSandbox('disabled');
  const config = writeConfig(sandbox, 'cfg.env', 'ENABLED=0\nDEFAULT_CWD=workspace\n');
  const r = runShim(sandbox, config, ['-c', 'echo "$1"', 'sh', 'hello-arg']);
  assert.equal(r.code, 127, `期望 127，实际 ${r.code}；stderr=${r.stderr}`);
  assert.match(r.stderr, /dsh-sandbox-shell: /);
  assert.match(r.stderr, /ENABLED=0/);
  assert.match(r.stderr, /已禁用/);
  // 没有回退到 sh 跑命令、也没有启动 proot。
  assert.equal(r.stdout.trim(), '');
  assert.equal(r.stdout.includes('--rootfs='), false);
});

test('未就绪（缺 .dsh-ready）：报错并以 127 退出，不回退 sh', (t) => {
  if (!ready(t)) return;
  const sandbox = makeSandbox('not-ready');
  rmSync(join(sandbox.root, '.dsh-ready'));
  const config = writeConfig(sandbox, 'cfg.env', 'ENABLED=1\n');
  const r = runShim(sandbox, config, ['-c', 'echo fallback-only']);
  assert.equal(r.code, 127, `期望 127，实际 ${r.code}；stderr=${r.stderr}`);
  assert.match(r.stderr, /未安装或未就绪 Linux 沙箱/);
  assert.equal(r.stdout.trim(), '');
});

test('缺 DSH_SANDBOX_ROOT：同样报未就绪并 127，不回退 sh', (t) => {
  if (!ready(t)) return;
  const sandbox = makeSandbox('no-root');
  const r = runShim(sandbox, join(sandbox.dir, 'none.env'), ['-c', 'echo nope'], {
    DSH_SANDBOX_ROOT: '',
  });
  assert.equal(r.code, 127, `期望 127，实际 ${r.code}；stderr=${r.stderr}`);
  assert.match(r.stderr, /未安装或未就绪 Linux 沙箱/);
  assert.equal(r.stdout.trim(), '');
});
