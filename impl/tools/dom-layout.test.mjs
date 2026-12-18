// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

// 外挂节点的**布局回流**（0.1.41）。
//
// 插件命令式建出来的节点（`document.createElement('iframe')` + `append`）不在
// 任何一次真布局里，`getBoundingClientRect()` 因此恒为 0。修法不是让读取路径
// 现算 —— 插件会在 effect / 循环里读，每次同步跑一遍 Yoga 是 O(n²)，而且读到的
// 是"这一次"而不是"上一次回流"，与浏览器语义相反。做法是：**导出阶段**跑一次
// 布局，结果盖在节点的 `__rect` 上，读的时候只读那份快照。
//
// 这条用例的形状就是验收条件：容器 `width:320;height:240`，里面一块 iframe，
// 两边量出来的盒子必须非零且与 CSS 一致。
import { test } from 'node:test';
import assert from 'node:assert/strict';

import * as React from 'react';

import { exportSlots } from '../src/export-slots.mjs';
import { createDom } from '../src/dom.mjs';
import { setWebviewEnabled, resetWebviewCache } from '../src/webview/policy.mjs';

/** 造一个只有一条插槽的假插件（导出路径与真插件完全一样）。 */
function fakePlugin(Component, { name = 'test.layout' } = {}) {
  const entry = { Component, meta: { name } };
  return {
    id: 'test-plugin',
    ctx: null,
    env: null,
    serviceTable: null,
    rules: [],
    slots: {
      names: () => [name],
      list: () => [entry],
    },
  };
}

test('外挂节点：导出阶段回填几何，getBoundingClientRect 与 CSS 一致', async (t) => {
  setWebviewEnabled(true);
  t.after(() => { setWebviewEnabled(null); resetWebviewCache(); });
  const doc = createDom();
  const seen = { host: null, frame: null };

  const Panel = () => {
    React.useLayoutEffect(() => {
      // 插件在布局 effect 里建节点并 append —— 与 `IframePresentation.render`
      // 的时序一致（挂载完成、提交之后）。
      seen.host = doc.getElementById('host');
      const frame = doc.createElement('iframe');
      frame.src = 'https://example.com';
      seen.frame = frame;
      seen.host.appendChild(frame);
    }, []);
    return React.createElement('div', { id: 'host', style: { width: 320, height: 240 } });
  };

  await exportSlots(fakePlugin(Panel));
  assert.ok(seen.host, 'getElementById 必须认出 React 渲染出来的宿主节点');
  assert.ok(seen.frame, 'iframe 必须被 append');

  const host = seen.host.getBoundingClientRect();
  const frame = seen.frame.getBoundingClientRect();

  // 容器：与 CSS 一致。
  assert.equal(host.width, 320);
  assert.equal(host.height, 240);
  // iframe：非零，且是替换元素的默认 300×150（HTML 规范给没有 CSS 尺寸的
  // iframe 的尺寸）—— 关键点是**不是 0**。
  assert.equal(frame.width, 300);
  assert.equal(frame.height, 150);
  assert.equal(frame.right, 300);
  assert.equal(frame.bottom, 150);
});

test('外挂节点：没量过的节点仍然回 0 并标记 __measured=false', async (t) => {
  setWebviewEnabled(true);
  t.after(() => { setWebviewEnabled(null); resetWebviewCache(); });
  const doc = createDom();
  const seen = { host: null, frame: null };

  const Panel = () => {
    React.useLayoutEffect(() => {
      const frame = doc.createElement('iframe');
      frame.src = 'https://example.com';
      seen.host = doc.getElementById('host');
      seen.frame = frame;
      seen.host.appendChild(frame);
    }, []);
    return React.createElement('div', { id: 'host', style: { width: 320, height: 240 } });
  };

  const plugin = fakePlugin(Panel);
  await exportSlots(plugin);

  // 再 append 一块**导出之后**才建的 iframe：它没有参与那次布局，读几何必须
  // 诚实地给 0（而不是拿一个瞎猜的数字），并且标记未测量。
  // 用导出时抓到的宿主节点（渲染作用域已经关了，`getElementById` 不再往 IR 树里找）。
  const late = doc.createElement('iframe');
  late.src = 'https://example.com/late';
  seen.host.appendChild(late);
  const rect = late.getBoundingClientRect();
  assert.equal(rect.width, 0);
  assert.equal(rect.height, 0);
  const ir = late.__irNode;
  assert.ok(ir, '后建的节点同样有 IR 侧身份');
  assert.equal(ir.__measured, false, '没量过就必须标记 __measured=false');
});
