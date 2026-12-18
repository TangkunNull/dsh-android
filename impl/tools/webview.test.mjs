// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

// `iframe src` 在**开关两种状态下**的序列化结论。
//
// 这一层是「零 WebView 是默认，不是唯一」的唯一判定点：开关关着时 IR 里必须还是
// 原来那块占位（`frameError: 'zero_webview'`），开着时才变成 `t:'webview'` 并把
// 解析好的绝对地址交出去。原生侧据此决定**要不要创建 WebView 实例** —— 没有节点
// 就没有实例，所以这里的断言等价于"关掉时真的不会创建 WebView"。
//
// 顺带把 scheme 白名单钉死：`file://` 能读应用私有目录、`content://` 能借系统
// provider 读别人的数据、`javascript:` 直接执行脚本 —— 三种都必须退回占位，而且
// 原因要说清楚（用户看到的是"这个地址不允许"，不是一块空白）。
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import { createNode, serialize } from '../src/ir.mjs';
import { compileIR } from '../src/compile.mjs';
import {
  webviewPolicy,
  setWebviewEnabled,
  resetWebviewCache,
  settingsPath,
  resolveWebviewTarget,
  WEBVIEW_SETTINGS_KEY,
  WEBVIEW_SCHEMES,
} from '../src/webview/policy.mjs';
import { createCapability } from '../src/webview/plugin.mjs';
import * as webviewPlugin from '../src/webview/plugin.mjs';

/** 造一个 `<iframe src>` 节点（与 reconciler 造出来的形状一致）。 */
const iframe = (props) => createNode('iframe', props);

/** 开关只在用例内有效：跑完恢复成"按文件判定"，否则后面的文件会串味。 */
function withToggle(value, fn) {
  setWebviewEnabled(value);
  try {
    return fn();
  } finally {
    setWebviewEnabled(null);
    resetWebviewCache();
  }
}

// ── 关（默认态）────────────────────────────────────────────────────────────

test('关闭时：带 src 的 iframe 仍然是「零 WebView」占位', () => {
  withToggle(false, () => {
    const out = serialize(iframe({ src: 'https://example.com/doc' }));
    assert.equal(out.t, 'iframe', '不产出 webview 节点 = 原生侧不会创建 WebView');
    assert.equal(out.url, undefined, '关掉时不许带地址');
    assert.equal(out.frameMode, 'src');
    assert.equal(out.frameHost, 'example.com');
    assert.equal(out.frameError, 'zero_webview');
    assert.match(out.frameNote, /零 WebView/);
  });
});

test('关闭时：默认态（没有 settings.json、没有 override）就是关', () => {
  const dir = mkdtempSync(join(tmpdir(), 'dsh-webview-'));
  const saved = process.env.DSH_WORK_DIR;
  const savedEnv = process.env.DSH_WEBVIEW;
  try {
    process.env.DSH_WORK_DIR = dir;
    delete process.env.DSH_WEBVIEW;
    resetWebviewCache();
    assert.equal(settingsPath(), join(dir, 'settings.json'));
    const p = webviewPolicy();
    assert.equal(p.enabled, false, '读不到文件必须是 false，不许猜 true');
    assert.equal(p.reason, 'no-file');
  } finally {
    if (saved === undefined) delete process.env.DSH_WORK_DIR; else process.env.DSH_WORK_DIR = saved;
    if (savedEnv === undefined) delete process.env.DSH_WEBVIEW; else process.env.DSH_WEBVIEW = savedEnv;
    resetWebviewCache();
    rmSync(dir, { recursive: true, force: true });
  }
});

// ── 开 ────────────────────────────────────────────────────────────────────

test('开启时：src 变成 t:webview，并带上解析过的绝对地址与 scheme 白名单', () => {
  withToggle(true, () => {
    const out = serialize(iframe({ src: 'https://example.com/doc?id=1', title: '文档' }));
    assert.equal(out.t, 'webview');
    assert.equal(out.url, 'https://example.com/doc?id=1');
    assert.equal(out.frameTitle, '文档');
    assert.deepEqual(out.allows, ['http', 'https']);
    assert.equal(out.src, undefined, '地址只走 url 一个字段，别留两份');
    assert.equal(out.frameHost, 'example.com');
    assert.equal(out.frameError, undefined);
    assert.ok(
      Object.keys(out).every((k) => k !== 'frame' && k !== 'children'),
      'webview 节点没有 IR 子树（内容在原生 WebView 里，不在树上）',
    );
  });
});

test('开启时：相对地址按回环宿主基准解析（与插件 fetch 同一个基准）', () => {
  withToggle(true, () => {
    const out = serialize(iframe({ src: '/plugins/foo/index.html' }));
    assert.equal(out.t, 'webview');
    assert.match(out.url, /^http:\/\/127\.0\.0\.1:\d+\/plugins\/foo\/index\.html$/);
  });
});

test('开启时：srcDoc 仍然走 IR 子树，不被 webview 抢走', () => {
  withToggle(true, () => {
    const out = serialize(iframe({ srcDoc: '<p>hi</p>' }));
    assert.equal(out.t, 'iframe');
    assert.equal(out.frameMode, 'srcdoc');
    assert.ok(Array.isArray(out.frame.nodes) && out.frame.nodes.length === 1);
    assert.equal(out.url, undefined);
  });
});

// ── scheme 白名单 ─────────────────────────────────────────────────────────

for (const [label, src, code] of [
  ['file://', 'file:///data/data/ai.dsh.probe/files/.credentials.yaml', 'scheme_rejected'],
  ['content://', 'content://com.android.providers.media.documents/document/1', 'scheme_rejected'],
  ['javascript:', 'javascript:alert(1)', 'scheme_rejected'],
  // 解析不出来的地址（`http://` 缺主机名）：`new URL()` 直接抛，退回占位。
  // 相对路径（`/plugins/x`）**不是**这一类 —— 它按回环基准解析，见上一个用例。
  ['残缺 URL', 'http://', 'bad_url'],
]) {
  test(`开启时：${label} 一律退回占位，并说明原因`, () => {
    withToggle(true, () => {
      const out = serialize(iframe({ src }));
      assert.equal(out.t, 'iframe', `${label} 不许交给 WebView`);
      assert.equal(out.frameError, code);
      assert.ok(out.frameNote && out.frameNote.length > 4);
    });
  });
}

test('resolveWebviewTarget 的白名单与 WEBVIEW_SCHEMES 一致', () => {
  assert.deepEqual([...WEBVIEW_SCHEMES], ['http', 'https']);
  assert.equal(resolveWebviewTarget('https://a.example/x')?.scheme, 'https');
  assert.equal(resolveWebviewTarget('http://a.example/x')?.scheme, 'http');
  assert.equal(resolveWebviewTarget('ftp://a.example/x'), null, 'ftp 不在白名单');
  assert.equal(resolveWebviewTarget(''), null);
  assert.equal(resolveWebviewTarget(null), null);
  assert.equal(resolveWebviewTarget(42), null);
  // title 只有非空字符串才算：空白标题在原生侧会画成一条空占位条。
  assert.equal(resolveWebviewTarget('https://a.example', '  ')?.title, null);
});

// ── 编译层透传 ────────────────────────────────────────────────────────────

test('compileIR 原样透传 url / frameTitle / allows', () => {
  withToggle(true, () => {
    const raw = serialize(iframe({ src: 'https://example.com/a', title: '标题' }));
    const styled = compileIR(raw, []);
    assert.equal(styled.t, 'webview');
    assert.equal(styled.url, 'https://example.com/a');
    assert.equal(styled.frameTitle, '标题');
    assert.deepEqual(styled.allows, ['http', 'https']);
  });
});

// ── settings.json 读取（唯一真值）──────────────────────────────────────────

test('settings.json 的 plugins.webview.enabled 是唯一真值（扁平键）', () => {
  const dir = mkdtempSync(join(tmpdir(), 'dsh-webview-'));
  const saved = process.env.DSH_WORK_DIR;
  const savedEnv = process.env.DSH_WEBVIEW;
  try {
    process.env.DSH_WORK_DIR = dir;
    delete process.env.DSH_WEBVIEW;
    const file = join(dir, 'settings.json');
    writeFileSync(file, JSON.stringify({ [WEBVIEW_SETTINGS_KEY]: 'true' }), 'utf8');
    resetWebviewCache();
    assert.equal(webviewPolicy().enabled, true);
    assert.equal(webviewPolicy().reason, 'settings');

    // 改回 false：下一次读立刻生效（mtime+size 变了），不用重启进程。
    writeFileSync(file, JSON.stringify({ [WEBVIEW_SETTINGS_KEY]: 'false' }), 'utf8');
    resetWebviewCache();
    assert.equal(webviewPolicy().enabled, false, '关掉之后必须真的关');

    // 坏 JSON 等于没有偏好，不许 throw（一次坏偏好不该让导出失败）。
    writeFileSync(file, '{oops', 'utf8');
    resetWebviewCache();
    const p = webviewPolicy();
    assert.equal(p.enabled, false);
    assert.equal(p.reason, 'bad-file');
  } finally {
    if (saved === undefined) delete process.env.DSH_WORK_DIR; else process.env.DSH_WORK_DIR = saved;
    if (savedEnv === undefined) delete process.env.DSH_WEBVIEW; else process.env.DSH_WEBVIEW = savedEnv;
    resetWebviewCache();
    rmSync(dir, { recursive: true, force: true });
  }
});

test('settings.json 也认嵌套形状（手写文件时更自然）', () => {
  const dir = mkdtempSync(join(tmpdir(), 'dsh-webview-'));
  const saved = process.env.DSH_WORK_DIR;
  const savedEnv = process.env.DSH_WEBVIEW;
  try {
    process.env.DSH_WORK_DIR = dir;
    delete process.env.DSH_WEBVIEW;
    writeFileSync(join(dir, 'settings.json'), JSON.stringify({ plugins: { webview: { enabled: true } } }), 'utf8');
    resetWebviewCache();
    assert.equal(webviewPolicy().enabled, true);
  } finally {
    if (saved === undefined) delete process.env.DSH_WORK_DIR; else process.env.DSH_WORK_DIR = saved;
    if (savedEnv === undefined) delete process.env.DSH_WEBVIEW; else process.env.DSH_WEBVIEW = savedEnv;
    resetWebviewCache();
    rmSync(dir, { recursive: true, force: true });
  }
});

// ── 真实 pipeline：一个插件嵌进来的网页 ─────────────────────────────────────
//
// 用 `renderComponent` 走完整条链（React → serialize → compile → layout），组件
// 形状照 `dsh-client-ui-sidebar-browser` 的 `IframePresentation.render()`：
// `document.createElement('iframe')` 里设的也是同样三个字段（src / title /
// className），只是这里用 JSX 写，好让 reconciler 把它变成 IR 节点。
//
// 这里只用 JSX 写一遍同一个形状，是为了把"开关"这一层单独钉住；真实插件
// （`document.createElement('iframe')` + `append` 到 `getElementById(viewportId)`）
// 走的是结构桥那条路，端到端断言在 `tools/dom-bridge.test.mjs` 里。
test('真实 pipeline：开关开/关的 IR 片段（形态与 sidebar-browser 的 iframe 一致）', async () => {
  const { renderComponent } = await import('../src/pipeline.mjs');
  const React = await import('react');
  const Frame = () => React.createElement('iframe', {
    className: 'browser_frame',
    src: 'https://example.com/doc',
    title: '示例文档',
  });

  const off = withToggle(false, () => renderComponent(Frame, {}, { width: 360, height: 640 }).styled);
  assert.equal(off.t, 'iframe');
  assert.equal(off.frameError, 'zero_webview');

  const on = withToggle(true, () => renderComponent(Frame, {}, { width: 360, height: 640 }).styled);
  assert.equal(on.t, 'webview');
  assert.equal(on.url, 'https://example.com/doc');
  assert.equal(on.frameTitle, '示例文档');
  assert.deepEqual(on.allows, ['http', 'https']);
  // 样式仍然来自插件自己的 class（尺寸取外层布局）。
  assert.ok(on.cls === 'browser_frame' || on.tag === 'iframe');

  // 片段（报告里贴的就是这一段）
  const pick = (o) => Object.fromEntries(
    ['id', 't', 'cls', 'tag', 'url', 'frameTitle', 'allows', 'frameMode', 'frameError', 'layout']
      .filter((k) => o[k] !== undefined)
      .map((k) => [k, o[k]]),
  );
  assert.ok(JSON.stringify(pick(on)).includes('"t":"webview"'));
});

test('cordis 插件把能力登记成 webview 服务，available 跟着开关走', () => {
  const provided = new Map();
  const ctx = {
    provide(name, value) {
      provided.set(name, value);
      return { dispose() { provided.delete(name); } };
    },
  };
  // 直接跑 apply —— 与 loadPlugin 装配时同一条路（ctx.provide 拿到的就是服务面）。
  const handle = webviewPlugin.apply(ctx);
  const svc = provided.get('webview');
  assert.ok(svc, 'ctx.provide("webview", …) 必须被调用');
  withToggle(false, () => assert.equal(svc.available, false));
  withToggle(true, () => {
    assert.equal(svc.available, true);
    assert.deepEqual(svc.schemes, ['http', 'https']);
    assert.equal(svc.automation, false, '这一版不做浏览器自动化（没有 JS 桥）');
    assert.equal(svc.snapshot().enabled, true);
    assert.equal(svc.snapshot().automation, false);
  });
  handle.dispose();
  assert.equal(provided.has('webview'), false, '卸载时能力要一起摘掉');
});

test('插件的元数据与 profile 里的 id 对齐（否则诊断里认不出是谁）', () => {
  assert.equal(webviewPlugin.name, 'webview');
  assert.deepEqual(webviewPlugin.inject, [], '不消费任何服务：有开关就能活');
});
