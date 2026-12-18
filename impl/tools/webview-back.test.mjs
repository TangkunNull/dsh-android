// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

// 网页视图的**返回键**（0.1.42）：原生把「后退」这个意图交回插件。
//
// 链路：
//
//   Activity.onBackPressed → DshWebViewRegistry → 原生 View 的通道 `back`
//     → Dart（`{t:'webview', op:'back', viewId}`）→ 桥 → `requestWebviewBack`
//     → 插件的 `goBack(tabId)`（index−1、重建 iframe）→ 新 IR（url 变、navGen+1）
//     → Flutter 下发 `navigate` → 原生 WebView 真的后退一步
//
// 这一组用例钉的是**中间那一段**（Node 侧），因为它决定了历史到底会不会走偏：
//
//   * 插件在历史第一页时**不许**调 `goBack` —— 计数包装会涨一代代数，原生侧把
//     "地址没变、代数变了"当成重载，返回键就变成刷新；
//   * 没有控制器（别家插件、只有 iframe）时要如实回 `no-controller`，原生侧
//     据此退回 `webView.goBack()`；
//   * 真的接住时，entries/index 必须是**插件自己**改的（不是宿主平行记账）。
//
// 反例（修复前的行为）：原生直接 `webView.goBack()`。插件不知道页面回去过，
// 收到导航回传时按"新地址"处理，entries 末尾又追加一项 —— [A,B] 按一次返回
// 变成 [A,B,A]，再按返回还能拿到"上一页"，历史从此对不上。
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

import * as React from 'react';

import { warmRealHostModules } from '../src/host/index.mjs';
import { loadPluginAsync } from '../src/plugin.mjs';
import { exportSlots, dispatchSlotEvent, requestWebviewBack } from '../src/export-slots.mjs';
import { viewState, viewElement, viewTabId, viewNavGen, resetNavGens, attachViewControllerBridge } from '../src/dom-bridge.mjs';
import { createDom } from '../src/dom.mjs';
import { setWebviewEnabled, resetWebviewCache } from '../src/webview/policy.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));
const BROWSER_DIR = join(HERE, '..', 'node_modules', '@deepseek-ai', 'dsh-client-ui-sidebar-browser');

/** 只有一条插槽的假插件：导出路径与真插件完全一样，但没有控制器。 */
function fakePlugin(Component, { name = 'test.layout' } = {}) {
  const entry = { Component, meta: { name } };
  return {
    id: 'test-plugin',
    ctx: null,
    env: null,
    serviceTable: null,
    rules: [],
    slots: { names: () => [name], list: () => [entry] },
  };
}

/** 深度优先收集满足条件的 IR 节点。 */
function collect(node, pred, acc = []) {
  if (!node || typeof node !== 'object') return acc;
  if (Array.isArray(node)) { for (const n of node) collect(n, pred, acc); return acc; }
  if (pred(node)) acc.push(node);
  for (const child of node.children || []) collect(child, pred, acc);
  return acc;
}

const views = (ir) => collect(ir, (n) => n.t === 'webview');
const addressBox = (ir) => collect(ir, (n) => n.tag === 'input')[0]?.value ?? null;
const backButton = (ir) => collect(ir, (n) => n.tag === 'button' && n.attrs?.['aria-label'] === '后退')[0] ?? null;
const forwardButton = (ir) => collect(ir, (n) => n.tag === 'button' && n.attrs?.['aria-label'] === '前进')[0] ?? null;

/** 导出 sidebar-browser 的正文插槽（插件打开 + 空工作目录 = 只有它自己的默认地址）。 */
async function exportBrowser(t) {
  await warmRealHostModules();
  const saved = process.env.DSH_WORK_DIR;
  const dir = mkdtempSync(join(tmpdir(), 'dsh-back-'));
  process.env.DSH_WORK_DIR = dir;
  resetWebviewCache();
  setWebviewEnabled(true);
  // 导航代数表是模块级的（生产上跨导出继续涨），用例之间必须清一次，
  // 否则前一条按过返回会让这条的基线不是 0。
  resetNavGens();
  t.after(() => {
    setWebviewEnabled(null);
    resetWebviewCache();
    resetNavGens();
    if (saved === undefined) delete process.env.DSH_WORK_DIR; else process.env.DSH_WORK_DIR = saved;
    rmSync(dir, { recursive: true, force: true });
  });
  const plugin = await loadPluginAsync(BROWSER_DIR);
  const out = await exportSlots(plugin);
  assert.equal(out.renderErrorCount, 0, JSON.stringify(out.renderErrors));
  const body = out.slots['sidebar.right.pane.tab'];
  const view = views(body)[0];
  assert.ok(view, '开着时必须有一块 webview 节点');
  return { body, view };
}

/** 原生侧送上来的那条事件（`slots-event` 的 payload）。 */
const navEvent = (url, { canGoBack = false, canGoForward = false, phase = 'finished' } = {}) => ({
  url, canGoBack, canGoForward, title: 'Second', phase,
});

/** 元素 src 的归一形态（与桥里 `absoluteUrl` 同一套字符串归一）。 */
const hrefOf = (raw) => new URL(String(raw), 'https://local.invalid').href;

test('返回键：插件历史 [A,B] 按返回 → index 回 0、IR 的 url 回 A、历史不长出第三项', async (t) => {
  const { body, view } = await exportBrowser(t);

  // 初始只有一页：后退 disabled（这同时证明插件的 navigation.status 是 known）。
  assert.equal(backButton(body)?.disabled, true);
  const first = viewElement(view.viewId);
  assert.ok(first, 'viewId 能反查到 shim 元素');
  const tabId = viewTabId(view.viewId);
  assert.ok(tabId, '这块视图必须绑着一个插件 tab（有控制器）');

  // 页内点了一个链接 → 原生 WebView 报新地址 → 插件把它记成第二项。
  const nav = await dispatchSlotEvent(view.on.navigate, navEvent('https://example.com/second', { canGoBack: true }));
  assert.equal(views(nav.ir)[0].url, 'https://example.com/second');
  assert.equal(backButton(nav.ir)?.disabled, false, '两页之后插件认为可以后退');
  assert.equal(viewNavGen(tabId), 0, '导航回传不是加载请求，代数不动');

  // 真正的断言：按返回。
  const r = await requestWebviewBack(view.viewId);
  assert.equal(r.ok, true, JSON.stringify(r));
  assert.equal(r.handled, true);
  assert.equal(r.slot, 'sidebar.right.pane.tab');
  assert.ok(r.ir, '接住之后必须回一份新 IR（界面侧靠它换掉那一条）');

  // 插件的 url 回到 A —— 这是"插件自己退了"的直接证据。
  const back = views(r.ir)[0];
  assert.equal(back.url, 'https://example.com/');
  assert.equal(addressBox(r.ir), 'https://example.com/');
  assert.equal(back.navGen, 1, '返回键 +1 代：与用户点工具栏后退同一条计数路径');

  // 历史长度：index 回到 0（后退 disabled），并且 [A,B] 后面**没有**多出一项
  // （多出来就说明插件把回退当成了新导航：index 会停在 2、后退仍然可用）。
  assert.equal(backButton(r.ir)?.disabled, true, '回到第一页后后退必须重新禁用');
  assert.equal(forwardButton(r.ir)?.disabled, false, '上一页还在，前进应当可用');

  // 插件真的重建了 iframe（新 revision，与点工具栏后退同一条路径），src 是 A。
  const after = viewElement(view.viewId);
  assert.ok(after, '同一个 viewId 上仍然挂着一块视图');
  assert.notEqual(after, first, '后退要重建 iframe');
  assert.equal(after.localName, 'iframe');
  assert.equal(hrefOf(after.src), hrefOf('https://example.com/'));

  // 再按一次返回：必须如实回 `at-start`。
  //
  // 这一条是"历史没长出第三项"的**反证**：如果插件把这次回退记成了一次新导航
  // （entries 变成 [A,B,A]、index 停在 2），第二次返回就能成功（回到 B），
  // 而不是"我在第一页"。修复前那个"越退越偏"的 bug 正是卡在这里。
  const again = await requestWebviewBack(view.viewId);
  assert.equal(again.ok, false);
  assert.equal(again.code, 'at-start', '退到第一页之后再退就是退不动了');
});

test('返回键：插件在第一页时不调 goBack（否则返回键会变成刷新）', async (t) => {
  const { body, view } = await exportBrowser(t);
  const before = viewElement(view.viewId);
  const tabId = viewTabId(view.viewId);
  assert.ok(tabId);
  assert.equal(backButton(body)?.disabled, true);
  assert.equal(view.navGen, 0);

  const r = await requestWebviewBack(view.viewId);
  assert.equal(r.ok, false);
  assert.equal(r.handled, false);
  assert.equal(r.code, 'at-start', '插件自己说退不了 —— 宿主不该替它退');
  assert.equal(r.ir, undefined, '没接住就不该重渲染');

  // 什么都没动：元素是同一块、代数还是 0。
  // 代数涨了会怎样：原生侧看到"地址没变、代数变了"→ 重新加载 —— 返回键变成刷新。
  assert.equal(viewElement(view.viewId), before);
  assert.equal(viewNavGen(tabId), 0);
});

test('返回键：没有控制器时回 no-controller（原生侧据此走 webView.goBack）', async (t) => {
  // 别家插件：自己 createElement('iframe') 并自己挂 load 监听，没有控制器可喂。
  // 这种视图的历史只有 WebView 自己有，插件那份不存在 —— 所以原生后退是对的。
  const doc = createDom();
  let el = null;
  const Panel = () => {
    React.useLayoutEffect(() => {
      el = doc.createElement('iframe');
      el.src = 'https://example.com/page';
      doc.getElementById('host').appendChild(el);
    }, []);
    return React.createElement('div', { id: 'host', style: { width: 320, height: 240 } });
  };
  setWebviewEnabled(true);
  t.after(() => { setWebviewEnabled(null); resetWebviewCache(); });
  const out = await exportSlots(fakePlugin(Panel));
  const view = views(out.slots['test.layout'])[0];
  assert.ok(view, '开关打开时应当产出 webview 节点');
  assert.equal(viewState().viewports, 0, '这条 entry 没有控制器');
  assert.equal(viewTabId(view.viewId), null, '没有控制器就没有 tab 可绑');

  const r = await requestWebviewBack(view.viewId);
  assert.equal(r.ok, false);
  assert.equal(r.handled, false);
  assert.equal(r.code, 'no-controller');
  assert.equal(el.localName, 'iframe', '插件的元素不该被这条命令动过');
});

test('返回键：viewId 不在登记表里（上一代 IR）→ no-view', async () => {
  resetNavGens();
  const r = await requestWebviewBack('n999/0');
  assert.equal(r.ok, false);
  assert.equal(r.handled, false);
  assert.equal(r.code, 'no-view');
});

test('返回键：空 viewId 直接拒绝，不猜', async () => {
  const r = await requestWebviewBack('');
  assert.equal(r.ok, false);
  assert.equal(r.code, 'no-view');
  assert.match(r.message, /viewId/);
});

test('控制器门面：canGoBack 读插件自己的快照，读不到就是 null（不知道）', () => {
  const calls = [];
  /** 形状对齐 `createBrowserControllers` 的返回值；`useBrowserState` 是 runInject 折出来的 hook。 */
  const props = (browserState) => ({
    mount: () => {},
    loadUrl: () => {},
    goBack: () => calls.push('goBack'),
    goForward: () => {},
    reload: () => {},
    ...(browserState ? { useBrowserState: browserState } : {}),
  });

  // 有快照：`BrowserControllerState.frame.canGoBack` 就是插件那个布尔。
  assert.equal(attachViewControllerBridge(props(() => ({ frame: { canGoBack: true } }))).canGoBack('tab-1'), true);
  assert.equal(attachViewControllerBridge(props(() => ({ frame: { canGoBack: false } }))).canGoBack('tab-1'), false);

  // 没有 hook（不是 sidebar-browser 的 inject）→ null = 不知道，调用方保守处理。
  assert.equal(attachViewControllerBridge(props(null)).canGoBack('tab-1'), null);

  // hook 抛错 / 快照形状不认识 → 同样 null，不把异常漏给返回键那条路。
  assert.equal(attachViewControllerBridge(props(() => { throw new Error('boom'); })).canGoBack('tab-1'), null);
  assert.equal(attachViewControllerBridge(props(() => 42)).canGoBack('tab-1'), null);

  // 门面的 goBack 走的是**被包过的那个**（计数版）：返回键与工具栏后退同一条路。
  const counted = props(null);
  const api = attachViewControllerBridge(counted);
  assert.equal(viewNavGen('tab-2'), 0);
  api.goBack('tab-2');
  assert.equal(viewNavGen('tab-2'), 1, '返回键是一次显式加载请求');
  assert.deepEqual(calls, ['goBack']);
  resetNavGens();
});
