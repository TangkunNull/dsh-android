// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

// 网页视图的**导航回传**（0.1.41）。
//
// 现状链路：`sidebar-browser` 的 `IframePresentation` 用
// `document.createElement('iframe')` 建出元素、`append` 到
// `getElementById(viewportId)` —— 结构桥把它落成 IR 里的 `t:'webview'` 节点，
// 原生侧据此创建一块系统 WebView。页内导航只发生在**那块 WebView 里**，
// 插件对此一无所知：
//
//   1. 它的 iframe 元素上挂着 `addEventListener('load')`，靠这个事件把
//      `navigation.status` 从 loading 翻成 known；
//   2. 它的 `canGoBack/canGoForward` **不读元素字段** —— 读的是
//      `BrowserNavigation.canGoBack(state)`（插件自己的 store：`entries`/`index`
//      与 `navigation.status`，`client.js:690`）。宿主没有任何合法方式直接写这
//      两个布尔，只能把"页面到了某个地址"喂回它自己的 `loadUrl`。
//
// 这一组用例钉的是这四段：
//   事件 → 元素上的 load 派发 → 插件控制器记下地址 → 重新导出的 IR（url /
//   地址栏 / canGoBack）。
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

import * as React from 'react';

import { warmRealHostModules } from '../src/host/index.mjs';
import { loadPluginAsync } from '../src/plugin.mjs';
import { exportSlots, dispatchSlotEvent } from '../src/export-slots.mjs';
import { viewState, viewElement, viewNavGen, resetNavGens, attachViewControllerBridge } from '../src/dom-bridge.mjs';
import { createDom } from '../src/dom.mjs';
import { setWebviewEnabled, resetWebviewCache } from '../src/webview/policy.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));
const BROWSER_DIR = join(HERE, '..', 'node_modules', '@deepseek-ai', 'dsh-client-ui-sidebar-browser');

/** 地址归一化（`new URL` 的 href，末尾补斜杠那种），用来比对"还是不是同一页"。 */
const absolute = (raw) => new URL(String(raw), 'https://local.invalid').href;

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

/**
 * 导出 sidebar-browser 的正文插槽（插件打开 + 空工作目录 = 只有它自己的默认
 * 地址）。返回 `{ body, view }`。
 */
async function exportBrowser(t) {
  await warmRealHostModules();
  const saved = process.env.DSH_WORK_DIR;
  const dir = mkdtempSync(join(tmpdir(), 'dsh-nav-'));
  // 开关的真值是 `filesDir/settings.json`，空目录 = 默认关；必须在**导出之前**
  // 设好 —— 序列化时才读它。
  process.env.DSH_WORK_DIR = dir;
  resetWebviewCache();
  setWebviewEnabled(true);
  // 导航代数表是**模块级**的（生产上跨导出继续涨，这是它的全部意义），测试之间
  // 必须清一次，否则前一条用例按过「后退」会让这条用例的基线不是 0。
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

test('导航回传：地址喂回插件自己的控制器，插件重建 iframe 并自己补上那一次 load', async (t) => {
  const { view } = await exportBrowser(t);

  // IR 必须带三样东西，缺一样这条路就断在某一头：
  //   viewId   —— 原生侧 PlatformView 的稳定 key（跨导航复用同一块 WebView）；
  //   on.load  —— 元素 load 的事件位；
  //   on.navigate —— 带 url/canGoBack 的导航事件位。
  assert.equal(typeof view.viewId, 'string');
  assert.ok(view.viewId.length > 0, 'viewId 不能是空串');
  assert.equal(typeof view.on?.load, 'string');
  assert.equal(typeof view.on?.navigate, 'string');
  assert.notEqual(view.on.load, view.on.navigate, '两个事件位必须是两个 id');

  // 结构桥登记了这块视图，并且能拿回插件真正追加的那个 shim 元素 ——
  // 插件的 `load` 监听就挂在它身上。
  assert.equal(viewState().views, 1);
  assert.equal(viewState().viewports, 1, '控制器的 mount 被接住了（viewportId → tabId）');
  const before = viewElement(view.viewId);
  assert.ok(before, 'viewId 能反查到 shim 元素');
  assert.equal(before.localName, 'iframe');

  const r = await dispatchSlotEvent(view.on.navigate, navEvent('https://example.com/second', { canGoBack: true }));
  assert.equal(r.ok, true);
  assert.equal(r.slot, 'sidebar.right.pane.tab');

  // 地址真的被喂进了插件：它调用自己的 `navigate()` → `presentation.show()` →
  // 重建 iframe。旧元素被换掉是"插件真的收下了这次导航"的直接证据。
  const after = viewElement(view.viewId);
  assert.ok(after, '同一个 viewId 上仍然挂着一块视图');
  assert.notEqual(after, before, '插件应当重建了 iframe（show → render）');
  assert.equal(after.localName, 'iframe');
  assert.equal(absolute(after.src), absolute('https://example.com/second'));

  // 而 `load` 是**新元素**在 append 时收到的（`adopt` 里补发）：插件据此把
  // `navigation.status` 从 loading 翻成 known —— 证据是后退变可用（unknown 的
  // 状态下 `BrowserNavigation.canGoBack` 恒为 false，见 client.js:690）。
  const back = backButton(r.ir);
  assert.equal(back?.disabled, false, 'load 到了 ⇒ 状态是 known ⇒ 后退可用');
});

test('导航回传：没有控制器时，load 直接派发到元素上（别家插件的 iframe）', async (t) => {
  // 不是 sidebar-browser 的 case：插件自己 createElement('iframe') 并自己挂
  // `load` 监听，没有控制器可喂。这时桥的角色退回"补一个不存在的加载引擎"，
  // 在元素上派发一次 load（与 `document.fonts.dispatch` 同一条设计）。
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

  let loads = 0;
  el.addEventListener('load', () => { loads += 1; });
  const r = await dispatchSlotEvent(view.on.navigate, navEvent('https://example.com/next'));
  assert.equal(r.ok, true);
  assert.equal(loads, 1, '没有控制器时必须把 load 补到元素上');
});

test('导航回传：IR 里的 url 跟着更新，viewId 与事件位跨导航不变', async (t) => {
  const { view } = await exportBrowser(t);
  const before = view.url;

  const r = await dispatchSlotEvent(view.on.navigate, navEvent('https://example.com/second', { canGoBack: true }));
  const after = views(r.ir)[0];
  assert.ok(after, '重渲染后必须还有一块 webview');
  assert.notEqual(after.url, before, 'url 必须换成导航事件带来的那个');
  assert.equal(after.url, 'https://example.com/second');
  // 节点 id 会变（插件每次导航都重建 iframe 元素），viewId 与事件位不能变：
  // 前者是原生侧复用同一块 WebView 的依据，后者是下一次回传能找到处理器的依据。
  assert.notEqual(after.id, view.id, '节点 id 应当变（iframe 被重建了）');
  assert.equal(after.viewId, view.viewId);
  assert.deepEqual(after.on, view.on);
});

test('导航回传：同一地址的重复上报不会把状态打成 unknown', async (t) => {
  const { body, view } = await exportBrowser(t);
  const before = viewElement(view.viewId);
  // 原生侧每次页面加载都会报 started + finished（同一个地址）。插件的状态机对
  // "同一份文档又来一次 load"的语义是 known → unknown（`client.js:781`）——
  // 宿主若照着上报补一次 load，地址栏会立刻变成"已变更"、前进后退全退成 false。
  const r = await dispatchSlotEvent(view.on.navigate, navEvent('https://example.com/'));
  assert.equal(r.ok, true);
  assert.equal(addressBox(r.ir), 'https://example.com/', '地址不能变成 unknown');
  assert.equal(backButton(r.ir)?.disabled, true, '仍然只有一页 ⇒ 后退仍然禁用');
  assert.equal(forwardButton(r.ir)?.disabled, true);
  assert.equal(viewElement(view.viewId), before, '地址没变就不该重建 iframe');
  // 界面上没有"地址已变更"那一条提示（unknown 才会出现）。
  assert.equal(collect(r.ir, (n) => n.tag === 'span' && String(n.text || '').includes('已变')).length, 0);
  assert.equal(views(r.ir).length, 1);
  assert.equal(views(body).length, 1);
});

test('导航回传：canGoBack 跟着变（后退按钮 / 前进按钮 / 地址栏）', async (t) => {
  const { body, view } = await exportBrowser(t);

  // 初始：只有一条历史，后退不可用，地址栏是插件自己的默认地址。
  assert.equal(backButton(body)?.disabled, true, '初次加载时后退必须是 disabled');
  assert.equal(forwardButton(body)?.disabled, true);
  assert.equal(addressBox(body), 'https://example.com/');

  // 1) 页内点链接 → 原生 WebView 报新地址。
  const nav = await dispatchSlotEvent(view.on.navigate, navEvent('https://example.com/second', { canGoBack: true }));
  assert.equal(backButton(nav.ir)?.disabled, false, '有上一页之后后退必须变可用');
  assert.equal(addressBox(nav.ir), 'https://example.com/second', '地址栏要跟着导航走');

  // 2) 用户点后退 → 插件自己的 `goBack()`（`navigation.back()`），不是宿主直接
  //    改 WebView：地址回到上一页，后退重新变 disabled。
  const press = backButton(nav.ir).on.press;
  assert.equal(typeof press, 'string', '后退必须是一个可回传的 press 事件');
  const back = await dispatchSlotEvent(press, {});
  assert.equal(views(back.ir)[0].url, 'https://example.com/', '后退要回到上一页');
  assert.equal(addressBox(back.ir), 'https://example.com/');
  assert.equal(backButton(back.ir)?.disabled, true, '回到第一页后后退要重新禁用');
});

test('导航回传：地址栏回车走插件自己的 loadUrl（不是宿主直接改 WebView）', async (t) => {
  const { view } = await exportBrowser(t);

  // 地址栏是一个真实表单：`onSubmit` → `loadUrl(tab.id, draft)`。
  // 这条用例证明"提交"这条路在 IR 上是通的 —— 宿主只需要把 press 送回去，
  // 不需要自己去动 WebView 的地址。
  const submit = await dispatchSlotEvent(view.on.navigate, navEvent('https://example.com/second', { canGoBack: true }));
  const form = collect(submit.ir, (n) => n.tag === 'form')[0];
  assert.ok(form, '工具栏必须是一个 form');
  assert.equal(typeof form.on?.submit, 'string', '提交要能回传');

  // 输入框的值来自插件 store（`useBrowserDraft`），不是宿主塞的。
  const input = collect(submit.ir, (n) => n.tag === 'input')[0];
  assert.equal(input.value, 'https://example.com/second');
});

// ---- 导航代数（navGen）──────────────────────────────────────────────────────
//
// 「刷新」与「同一地址的重复上报」在 IR 上看完全一样（url 都不变），原生侧必须
// 能区分：前者要再加载一次，后者必须忽略（否则插件状态机被自己打成 unknown）。
// 区分点是 `navGen` —— 只有**插件发起的加载请求**才 +1。

/** 工具栏上的刷新按钮（`aria-label: t('reload')`，中文环境是「刷新」）。 */
const reloadButton = (ir) =>
  collect(ir, (n) => n.tag === 'button' && n.attrs?.['aria-label'] === '刷新')[0] ?? null;

test('导航代数：初次导出是 0，刷新两次 0→1→2，地址始终不变', async (t) => {
  const { body, view } = await exportBrowser(t);
  assert.equal(view.navGen, 0, '插件还没发起过加载请求');

  const reload = reloadButton(body);
  assert.ok(reload, '工具栏必须有刷新按钮');
  assert.equal(typeof reload.on?.press, 'string', '刷新要能回传');
  assert.equal(reload.disabled ?? false, false, '有目标地址时刷新可用');

  // 第一次刷新：地址没变，但插件重新要了一次（新 revision → 重建 iframe）。
  const before = viewElement(view.viewId);
  const first = await dispatchSlotEvent(reload.on.press, {});
  const firstView = views(first.ir)[0];
  assert.equal(firstView.url, view.url, '刷新不改地址');
  assert.equal(firstView.navGen, 1, '刷新要涨一代，否则原生侧看不出"要重载"');
  assert.notEqual(viewElement(firstView.viewId), before, '插件真的重建了 iframe（新 revision）');
  assert.equal(firstView.viewId, view.viewId, 'viewId 跨刷新稳定（同一块 WebView）');

  // 第二次刷新：再涨一代。0→1→2 是这条链路的完整证据。
  const second = await dispatchSlotEvent(reloadButton(first.ir).on.press, {});
  const secondView = views(second.ir)[0];
  assert.equal(secondView.url, view.url);
  assert.equal(secondView.navGen, 2);
});

test('导航代数：导航事件回传不涨（否则每次回传都会再加载一次）', async (t) => {
  const { body, view } = await exportBrowser(t);
  assert.equal(view.navGen, 0);

  // 页内导航：原生 WebView 先动，回传地址 → 插件重建 iframe（地址变了）。
  const r = await dispatchSlotEvent(view.on.navigate, navEvent('https://example.com/second', { canGoBack: true }));
  const after = views(r.ir)[0];
  assert.equal(after.url, 'https://example.com/second');
  assert.equal(after.navGen, 0, '回传不是加载请求：涨了就会"导航→回传→再导航"死循环');

  // 同一地址的重复上报：地址与代数都没变 —— 宿主据此忽略，插件状态保持 known。
  const same = await dispatchSlotEvent(after.on.navigate, navEvent('https://example.com/second'));
  const again = views(same.ir)[0];
  assert.equal(again.navGen, 0);
  assert.equal(again.url, 'https://example.com/second');
  assert.equal(backButton(same.ir)?.disabled, false, '状态仍然是 known（后退可用）');
  assert.equal(views(body).length, 1);
});

test('导航代数：只有插件自己的四个动作计数，宿主门面不计数', () => {
  resetNavGens();
  const calls = [];
  const props = {
    mount: () => {},
    loadUrl: (tabId, url) => calls.push(['loadUrl', tabId, url]),
    reload: (tabId) => calls.push(['reload', tabId]),
    goBack: (tabId) => calls.push(['goBack', tabId]),
    goForward: (tabId) => calls.push(['goForward', tabId]),
  };
  const api = attachViewControllerBridge(props);
  assert.ok(api, '形状对齐时应当接住');
  assert.equal(viewNavGen('tab-1'), 0);

  props.reload('tab-1');
  assert.equal(viewNavGen('tab-1'), 1, '刷新是一次显式加载请求');
  props.loadUrl('tab-1', 'https://a.example/');
  assert.equal(viewNavGen('tab-1'), 2, '地址栏回车也是');
  props.goBack('tab-1');
  assert.equal(viewNavGen('tab-1'), 3, '后退同样是（插件先动）');

  // 宿主的门面走的是**原函数**：导航回传不算新请求。
  api.loadUrl('tab-1', 'https://b.example/');
  assert.equal(viewNavGen('tab-1'), 3, '导航回传不涨代数');

  assert.deepEqual(calls, [
    ['reload', 'tab-1'],
    ['loadUrl', 'tab-1', 'https://a.example/'],
    ['goBack', 'tab-1'],
    ['loadUrl', 'tab-1', 'https://b.example/'],
  ], '包装不能吞掉任何一次调用');

  // 重复包装同一份 props（props 被复用）不能让一次点击涨两代。
  attachViewControllerBridge(props);
  props.reload('tab-1');
  assert.equal(viewNavGen('tab-1'), 4);
  assert.equal(props.loadUrl.__dshCountsLoad, true, '标记留在函数上，重复包装靠它幂等');
  resetNavGens();
});

test('导航代数：地址栏用同一地址提交两次 → 0→1→2（同址 loadUrl 也要重载）', async (t) => {
  // 这是「刷新」的另一种形态：地址栏回车一个与当前相同的地址。插件的
  // `loadUrl` 内部会把它折成 reload（`IframeImpl.loadUrl` → 同址 → `reload()`），
  // 于是 IR 上 url 又是不变、只有代数在涨。
  const { body, view } = await exportBrowser(t);
  const addressEvent = (ir) => {
    const input = collect(ir, (n) => n.tag === 'input')[0];
    assert.ok(input, '地址栏必须是一个 input');
    const id = input.on?.change;
    assert.equal(typeof id, 'string', '地址栏的输入要能回传（onChange）');
    return id;
  };
  const submitEvent = (ir) => {
    const form = collect(ir, (n) => n.tag === 'form')[0];
    assert.ok(form, '工具栏必须是一个 form');
    return form.on?.submit;
  };

  // 第一轮：把当前地址填回地址栏（等于"用户原样再敲一遍"）再提交。
  const typed = await dispatchSlotEvent(addressEvent(body), { value: view.url });
  assert.equal(addressBox(typed.ir), view.url);
  const first = await dispatchSlotEvent(submitEvent(typed.ir), {});
  assert.equal(views(first.ir)[0].url, view.url, '同址提交不改地址');
  assert.equal(views(first.ir)[0].navGen, 1, '同址提交是一次新的加载请求');

  // 第二轮：同样的地址再提交一次 → 2。
  const typed2 = await dispatchSlotEvent(addressEvent(first.ir), { value: view.url });
  const second = await dispatchSlotEvent(submitEvent(typed2.ir), {});
  assert.equal(views(second.ir)[0].url, view.url);
  assert.equal(views(second.ir)[0].navGen, 2);
});
