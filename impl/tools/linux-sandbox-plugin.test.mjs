// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

// Linux 沙箱内置插件（`@dsh-android/linux-sandbox`）的只读状态服务。
//
// 这一层只回答「沙箱装没装、就绪没就绪、路径在哪」，不执行命令也不动文件。四条
// 断言对应四件必须成立的事：
//
//   * 没有任何 env / 标记时不能说「装好了」（ready=false / installed=false）；
//   * `.dsh-base` 存在 = 装过（解压过），`.dsh-ready` 存在 = 就绪；
//   * 状态每次现读：装 / 删标记之后同一个能力对象立刻反映（不缓存假状态）；
//   * `apply` 把能力登记成 `linuxSandbox` 服务，导出形状与其它内置插件一致。
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import plugin, {
  name,
  inject,
  apply,
  createCapability,
} from '../src/linux-sandbox/plugin.mjs';
import * as named from '../src/linux-sandbox/plugin.mjs';

const ENV_KEYS = [
  'DSH_SANDBOX_ROOT',
  'DSH_SANDBOX_PROOT',
  'DSH_SANDBOX_SHELL',
  'DSH_WORKSPACE_ROOT',
];

/** 临时改环境变量，跑完（无论成功失败）恢复原样。 */
function withEnv(overrides, fn) {
  const saved = new Map();
  for (const key of ENV_KEYS) {
    saved.set(key, process.env[key]);
    if (Object.prototype.hasOwnProperty.call(overrides, key) && overrides[key] !== undefined) {
      process.env[key] = overrides[key];
    } else {
      delete process.env[key];
    }
  }
  try {
    return fn();
  } finally {
    for (const key of ENV_KEYS) {
      if (saved.get(key) === undefined) delete process.env[key];
      else process.env[key] = saved.get(key);
    }
  }
}

function withTempRoot(fn) {
  const dir = mkdtempSync(join(tmpdir(), 'dsh-linux-sandbox-'));
  try {
    return fn(dir);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

test('无 env / 无标记：ready=false installed=false', () => {
  withEnv({}, () => {
    const cap = createCapability();
    assert.equal(cap.ready, false);
    assert.equal(cap.installed, false);
    const s = cap.status();
    assert.deepEqual(s, {
      ready: false,
      installed: false,
      rootfs: '',
      workspace: '',
      distro: 'debian-bookworm',
    });
  });
});

test('`.dsh-base` → installed；再加 `.dsh-ready` → ready；删标记后恢复', () => {
  withTempRoot((root) => {
    withEnv({ DSH_SANDBOX_ROOT: root }, () => {
      const cap = createCapability();
      assert.equal(cap.installed, false);
      assert.equal(cap.ready, false);

      writeFileSync(join(root, '.dsh-base'), '');
      assert.equal(cap.installed, true, '.dsh-base = 解压与基础配置完成');
      assert.equal(cap.ready, false, '还没装好 apt 工具，不算就绪');
      assert.equal(cap.status().installed, true);
      assert.equal(cap.status().ready, false);

      writeFileSync(join(root, '.dsh-ready'), '');
      assert.equal(cap.ready, true, '每次现读：同一个能力对象立刻看到 ready');
      assert.equal(cap.status().ready, true);
      assert.equal(cap.status().installed, true);

      rmSync(join(root, '.dsh-ready'));
      assert.equal(cap.ready, false);
      assert.equal(cap.installed, true, '.dsh-base 还在，仍然是装过');

      rmSync(join(root, '.dsh-base'));
      assert.equal(cap.installed, false);
      assert.equal(cap.ready, false);
      assert.equal(cap.status().rootfs, root);
    });
  });
});

test('环境路径暴露：rootfs / workspace / proot / shell 与 status 形状', () => {
  withTempRoot((root) => {
    withEnv({
      DSH_SANDBOX_ROOT: root,
      DSH_WORKSPACE_ROOT: join(root, 'workspace'),
      DSH_SANDBOX_PROOT: join(root, 'libdsh-proot.so'),
      DSH_SANDBOX_SHELL: join(root, 'libdsh-sandbox-shell.so'),
    }, () => {
      const cap = createCapability();
      assert.equal(cap.rootfs, root);
      assert.equal(cap.workspace, join(root, 'workspace'));
      assert.equal(cap.proot, join(root, 'libdsh-proot.so'));
      assert.equal(cap.shell, join(root, 'libdsh-sandbox-shell.so'));
      assert.equal(cap.distro, 'debian-bookworm');

      const s = cap.status();
      assert.deepEqual(Object.keys(s).sort(), ['distro', 'installed', 'ready', 'rootfs', 'workspace']);
      assert.deepEqual(cap.snapshot(), s);
      assert.deepEqual(cap.getSnapshot(), s);

      const sub = cap.subscribe();
      assert.equal(typeof sub.dispose, 'function');
      assert.doesNotThrow(() => sub.dispose());
    });
  });
});

test('apply({provide}) 登记为 linuxSandbox 服务；导出形状与默认导出一致', () => {
  const calls = [];
  const cap = { marker: 'cap' };
  let disposed = false;
  const ctx = {
    provide(key, value) {
      calls.push({ key, value });
      return () => { disposed = true; };
    },
  };
  const disposer = apply(ctx);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].key, 'linuxSandbox');
  assert.ok(calls[0].value && typeof calls[0].value.status === 'function');
  assert.equal(typeof disposer, 'function');
  disposer();
  assert.equal(disposed, true);
  // 假 cap 变量没有被用到，这里只是撞一下别把它当死代码删了
  assert.ok(cap);

  // 没有 ctx.provide 时安静返回 undefined（不抛）
  assert.equal(apply({}), undefined);
  assert.equal(apply(undefined), undefined);

  // 导出形状
  assert.equal(name, 'linux-sandbox');
  assert.deepEqual(inject, []);
  assert.equal(typeof apply, 'function');
  assert.equal(typeof createCapability, 'function');
  assert.equal(named.name, 'linux-sandbox');
  assert.equal(plugin.name, 'linux-sandbox');
  assert.deepEqual(plugin.inject, []);
  assert.equal(plugin.apply, apply);
  assert.equal(named.apply, apply);
});
