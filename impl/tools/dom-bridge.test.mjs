// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

// 结构桥：**命令式** DOM 写操作 → IR 树。
//
// 这一层补的是"插件不用 JSX 也能出界面"：`document.createElement('iframe')` +
// `getElementById(viewportId).append(...)` 是 sidebar-browser 的
// `IframePresentation.render()`，也是 canvas / 内嵌页面那几家插件的套路。桥之前
// 这条路完全断在 `getElementById` 返回 null（宿主是 React 渲染的 IR 节点，shim
// document 里没有它）。
//
// 用例形状刻意与 spec 里那条验收用例一致：`<div id="host"/>` + 一个 iframe。
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

import * as React from 'react';

import { createRoot } from '../src/reconciler.mjs';
import { serialize } from '../src/ir.mjs';
import { createDom } from '../src/dom.mjs';
import { openIrScope, closeIrScope, findIrNodeById } from '../src/dom-bridge.mjs';
import { setWebviewEnabled, resetWebviewCache } from '../src/webview/policy.mjs';
import { warmRealHostModules } from '../src/host/index.mjs';
import { loadPluginAsync } from '../src/plugin.mjs';
import { exportSlots } from './prerender.mjs';
import { propsForEntry } from '../src/host/slot-props.mjs';
import { BROWSER_PANE_KEY, BROWSER_PANE_URL, skipReasonOf } from '../src/host/slot-contract.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));
const BROWSER_DIR = join(HERE, '..', 'node_modules', '@deepseek-ai', 'dsh-client-ui-sidebar-browser');

/** 开关只在用例内有效：跑完恢复成"按文件判定"。 */
function withToggle(value, fn) {
  setWebviewEnabled(value);
  try {
    return fn();
  } finally {
    setWebviewEnabled(null);
    resetWebviewCache();
  }
}

/**
 * 渲染一个 `<div id="host"/>`，把渲染作用域打开（真机上由 pipeline /
 * export-slots 打开，两者是同一处调用）。
 */
function renderHost(Component) {
  const container = { children: [], onCommit: null };
  const root = createRoot(container);
  const scope = openIrScope(container.children);
  try {
    root.render(React.createElement(Component));
  } finally {
    closeIrScope(scope);
  }
  // 序列化要留在 withToggle 里跑：开关是序列化时读的（唯一真值），
  // 出作用域之后再开关就还原成"按文件判定"了。
  return { container, root, ir: () => serialize(container.children[0]) };
}

// ── 验收用例（spec）─────────────────────────────────────────────────────────

test('结构和桥：append 到 getElementById(host) 的 iframe 变成 t:webview', () => {
  const doc = createDom();
  // 打开作用域的**同一时刻**执行布局 effect —— 这里用同步渲染模拟（React 的
  // useLayoutEffect 也是在 flushSync 的提交阶段同步跑的）。
  let irHostSeen = null;
  const Host = () => {
    const ref = React.useRef(null);
    React.useLayoutEffect(() => {
      const host = doc.getElementById('host');
      irHostSeen = host;
      const frame = doc.createElement('iframe');
      frame.src = 'https://example.com';
      frame.title = '示例文档';
      frame.className = 'frame';
      host.appendChild(frame);
    }, []);
    return React.createElement('div', { id: 'host', ref, className: 'wrap' });
  };
  const ir = withToggle(true, () => renderHost(Host).ir());
  assert.ok(irHostSeen, 'getElementById 必须能认出 React 渲染出来的 IR 节点');
  assert.equal(irHostSeen.__domBridge, true, '认领后要装上结构门面');

  assert.equal(ir.domId, 'host');
  assert.equal(ir.children?.length, 1);
  const frame = ir.children[0];
  assert.equal(frame.t, 'webview');
  assert.equal(frame.tag, 'iframe');
  assert.equal(frame.url, 'https://example.com/');
  assert.equal(frame.frameMode, 'webview');
  assert.equal(frame.frameTitle, '示例文档');
  assert.equal(frame.cls, 'frame');
});

test('结构和桥：开关关着时同一个 append 只得到占位（不产出 webview 节点）', () => {
  const doc = createDom();
  const Host = () => {
    React.useLayoutEffect(() => {
      const frame = doc.createElement('iframe');
      frame.src = 'https://example.com';
      doc.getElementById('host').appendChild(frame);
    }, []);
    return React.createElement('div', { id: 'host' });
  };
  const ir = withToggle(false, () => renderHost(Host).ir());
  const frame = ir.children[0];
  assert.equal(frame.t, 'iframe', '没有 t:webview = 原生侧不会创建 WebView');
  assert.equal(frame.url, undefined);
  assert.equal(frame.frameError, 'zero_webview');
});

test('结构和桥：remove() 会把节点从 IR 里摘掉（DOM 的移动/删除语义）', () => {
  const doc = createDom();
  let frame = null;
  const Host = () => {
    React.useLayoutEffect(() => {
      frame = doc.createElement('iframe');
      frame.src = 'https://example.com';
      doc.getElementById('host').appendChild(frame);
    }, []);
    return React.createElement('div', { id: 'host' });
  };
  const { ir } = withToggle(true, () => renderHost(Host));
  assert.equal(ir().children.length, 1);
  frame.remove();
  const after = ir();
  assert.equal(after.children, undefined, '摘干净之后 `children` 整个消失');
});

test('结构和桥：没有渲染作用域时 getElementById 仍然只查 shim 树（行为不变）', () => {
  const doc = createDom();
  assert.equal(doc.getElementById('host'), null);
  const el = doc.createElement('div');
  el.id = 'real';
  doc.body.appendChild(el);
  assert.equal(doc.getElementById('real'), el);
  assert.equal(findIrNodeById('real'), null);
});

test('结构和桥：文本与嵌套元素一起转换，class/style 不丢', () => {
  const doc = createDom();
  const Host = () => {
    React.useLayoutEffect(() => {
      const box = doc.createElement('div');
      box.className = 'card';
      box.style.setProperty('padding', '8px');
      const label = doc.createElement('span');
      label.textContent = '你好';
      box.appendChild(label);
      doc.getElementById('host').appendChild(box);
    }, []);
    return React.createElement('div', { id: 'host' });
  };
  const ir = withToggle(true, () => renderHost(Host).ir());
  const card = ir.children[0];
  assert.equal(card.cls, 'card');
  assert.deepEqual(card.style, { padding: '8px' });
  // 单个文本子节点会被 serialize 折叠进父节点（与 JSX 渲染的节点同一规则）。
  assert.equal(card.children[0].tag, 'span');
  assert.equal(card.children[0].text, '你好');
});

// ── 真实插件：sidebar-browser 的两种状态 ───────────────────────────────────

test('sidebar-browser：不再走 ENTRY_SKIPS，两种开关状态各出什么', async () => {
  assert.equal(
    skipReasonOf('sidebar.right.pane.tab', { meta: { key: BROWSER_PANE_KEY } }),
    null,
    '这一格已经不是"平台做不到"了',
  );
  await warmRealHostModules();
  const saved = process.env.DSH_WORK_DIR;
  const dir = mkdtempSync(join(tmpdir(), 'dsh-bridge-'));
  try {
    // 开关的真值是 `filesDir/settings.json`；这里用一个空目录 = 默认关。
    process.env.DSH_WORK_DIR = dir;
    resetWebviewCache();
    const plugin = await loadPluginAsync(BROWSER_DIR);

    const off = await exportSlots(plugin);
    const offBody = off.slots['sidebar.right.pane.tab'];
    assert.equal(off.renderErrorCount, 0, JSON.stringify(off.renderErrors));
    const offFrames = collect(offBody, (n) => n.tag === 'iframe');
    assert.equal(offFrames.length, 1, '地址栏/工具栏之外必须有一块 iframe 占位');
    assert.equal(offFrames[0].t, 'iframe');
    assert.equal(offFrames[0].frameError, 'zero_webview');
    assert.equal(collect(offBody, (n) => n.t === 'webview').length, 0);

    const on = await withToggle(true, () => exportSlots(plugin, { fresh: false }));
    const onBody = on.slots['sidebar.right.pane.tab'];
    assert.equal(on.renderErrorCount, 0, JSON.stringify(on.renderErrors));
    const views = collect(onBody, (n) => n.t === 'webview');
    assert.equal(views.length, 1, '开着时那一块必须是 webview 节点');
    assert.equal(views[0].url, `${BROWSER_PANE_URL}/`);
    assert.deepEqual(views[0].allows, ['http', 'https']);
    // 文案来自插件自己的 locale（同一份 t），不是宿主编的 key。
    // 标题槽显示的是**已打开的页标题**（example.com），所以这里断言工具栏的
    // 按钮文案 —— 它们同样只可能来自 `t()`。
    assert.match(JSON.stringify(onBody), /后退/);
    assert.ok(JSON.stringify(onBody).includes('输入 HTTP(S) 地址'));
  } finally {
    if (saved === undefined) delete process.env.DSH_WORK_DIR; else process.env.DSH_WORK_DIR = saved;
    resetWebviewCache();
    rmSync(dir, { recursive: true, force: true });
  }
});

test('标签页身份：id 是注册 key，title 是插件 locale 里的真文案（不是 key）', async () => {
  await warmRealHostModules();
  const plugin = await loadPluginAsync(BROWSER_DIR);
  const entry = plugin.slots.list('sidebar.right.pane.tab')
    .find((e) => e?.meta?.key === BROWSER_PANE_KEY);
  assert.ok(entry, '这一格必须还注册着 sidebar-browser 的 keyed 条目');

  const props = propsForEntry({}, 'sidebar.right.pane.tab', entry);
  const { tab, panel } = props.useTabInfo();

  // tab id 不是随便一个身份：插件拿它当 store 分区键、控制器表键、hook key。
  assert.equal(tab.id, BROWSER_PANE_KEY);
  assert.equal(tab.tab.id, BROWSER_PANE_KEY, '`tab.tab.id` 是上游读的那一份');
  assert.deepEqual(tab.navigation.params, { url: BROWSER_PANE_URL });
  assert.deepEqual(tab.tab.navigation.params, { url: BROWSER_PANE_URL });

  // 标题取插件自己 locale 的默认值；`t()` 找不到键会原样返回 key，所以这里
  // 同时断言"非空"和"不含冒号"—— 前者拦空标题，后者拦 key 泄漏到界面上。
  assert.notEqual(tab.title, '', '标题不能是空的');
  assert.ok(!tab.title.includes(':'), `标题是 key 不是文案：${tab.title}`);
  assert.equal(tab.title, '浏览器');

  // `useEffect(() => tab.actions.bindCommands({ refresh }))` 的返回值就是清理
  // 函数：必须真的返回函数，否则 React 每次都警告且命令绑定不生效。
  assert.equal(typeof tab.actions.bindCommands({ refresh() {} }), 'function');
  assert.equal(panel.id, 'dsh.panel');
});

/** 深度优先收集满足条件的 IR 节点（`children` 与 `frame.nodes` 都进去）。 */
function collect(node, pred, acc = []) {
  if (!node || typeof node !== 'object') return acc;
  if (Array.isArray(node)) { for (const n of node) collect(n, pred, acc); return acc; }
  if (pred(node)) acc.push(node);
  for (const child of node.children || []) collect(child, pred, acc);
  return acc;
}
