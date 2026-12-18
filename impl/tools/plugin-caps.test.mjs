// 本轮四类宿主能力 + IR 事件扩展的契约测试。
//
// 覆盖的每一格都是"用户能感知"的那条路径，而不是内部函数：
//   clipboard      正常读写 / 64 KB 截断（不切碎汉字）/ 没有界面时明确拒绝
//   workspaceFiles 正常 list-read-stat / `../` 逃逸 / 绝对路径 / 符号链接逃逸 / 大文件截断
//   uiSession      从 sessions 服务取 id 与标题，取不到就是 null（不编）
//   officeToPdf    明确不支持，带 code 与替代提示
//   IR             textarea 多行 + onInput / drag 四件套 / iframe src-only 结论
//   事件回传        真实插件组件里 setState → 重新序列化拿到新 value
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import { createClipboardService, truncateUtf8, CLIPBOARD_MAX_BYTES } from '../src/host/clipboard.mjs';
import { createHostRequestBus, HostRequestError } from '../src/host/host-requests.mjs';
import { createWorkspaceFiles, WORKSPACE_MAX_READ_BYTES } from '../src/host/workspace-files.mjs';
import { createUiSession, createUiWorkspace } from '../src/host/ui-session.mjs';
import { OFFICE_TO_PDF_UNSUPPORTED } from '../src/host/unsupported.mjs';
import { createServices } from '../src/services.mjs';
import { serialize, resetIds, handlers, clearHandlers } from '../src/ir.mjs';
import { loadPluginAsync } from '../src/plugin.mjs';
import { exportSlots, dispatchSlotEvent, domTypeOf } from '../src/export-slots.mjs';
import { createNode } from '../src/ir.mjs';

const here = path.dirname(fileURLToPath(import.meta.url));
const fixtures = path.join(here, '..', 'fixtures');

const tmpDir = (prefix = 'caps-') => fs.mkdtempSync(path.join(os.tmpdir(), prefix));

// ---------------------------------------------------------------- clipboard

test('clipboard：readText 走反向请求总线拿文本', async () => {
  const calls = [];
  const clip = createClipboardService({
    hostRequest: { request: async (method, params) => { calls.push([method, params]); return '你好'; } },
  });
  assert.equal(await clip.readText(), '你好');
  assert.deepEqual(calls, [['clipboardGet', {}]]);
  assert.equal(clip.lastRead.truncated, false);
  assert.deepEqual(clip.formats, ['text/plain']);
});

test('clipboard：writeText 返回字节数，超限截断并标记', async () => {
  let written = null;
  const clip = createClipboardService({
    hostRequest: { request: async (method, params) => { written = params.text; return true; } },
  });
  const small = await clip.writeText('abc');
  assert.deepEqual(small, { ok: true, bytes: 3, truncated: false });
  assert.equal(written, 'abc');

  // 40 000 个汉字 = 120 000 字节 > 64 KB
  const big = '汉'.repeat(40_000);
  const r = await clip.writeText(big);
  assert.equal(r.truncated, true);
  assert.ok(r.bytes <= CLIPBOARD_MAX_BYTES, `bytes=${r.bytes}`);
  assert.equal(gainedBytes(written), r.bytes, '写出去的就是截断后的那一份');
});

function gainedBytes(s) {
  return Buffer.from(s, 'utf8').length;
}

test('clipboard：64 KB 截断落在字符边界上，不产生替换符', () => {
  const text = '汉'.repeat(30_000) + 'a';            // 90 001 字节
  const cut = truncateUtf8(text);
  assert.equal(cut.truncated, true);
  assert.ok(cut.bytes <= CLIPBOARD_MAX_BYTES);
  assert.equal(Buffer.from(cut.text, 'utf8').length, cut.bytes);
  assert.equal(cut.text.includes('\uFFFD'), false, '截断不能把汉字切成半个');
  assert.equal(cut.originalBytes, Buffer.from(text, 'utf8').length);
});

test('clipboard：没有界面时以 E_NO_UI 拒绝，而不是返回空串', async () => {
  const bus = createHostRequestBus();          // 没有 transport
  const clip = createClipboardService({ hostRequest: bus });
  await assert.rejects(clip.readText(), (e) => {
    assert.ok(e instanceof HostRequestError);
    assert.equal(e.code, 'E_NO_UI');
    return true;
  });
});

// -------------------------------------------------------- host request bus

test('hostRequests：request → resolve 往返，超时与未知 rid 都有明确结果', async () => {
  let outbound = null;
  const bus = createHostRequestBus({ transport: (rid, method, params) => { outbound = { rid, method, params }; return true; } });
  const pending = bus.request('clipboardGet', {});
  assert.equal(outbound.method, 'clipboardGet');
  assert.equal(bus.pendingCount, 1);
  bus.resolve(outbound.rid, true, 'pasted');
  assert.equal(await pending, 'pasted');
  assert.equal(bus.pendingCount, 0);
  assert.equal(bus.resolve('nope', true, 1), false, '未知 rid 不抛，只返回 false');

  const timed = bus.request('clipboardSet', { text: 'x' }, { timeoutMs: 20 });
  await assert.rejects(timed, (e) => e.code === 'E_TIMEOUT');
  assert.equal(bus.stats().timedOut, 1);
});

test('hostRequests：transport 说发不出去时立刻拒绝（不白等）', async () => {
  const bus = createHostRequestBus({ transport: () => false });
  await assert.rejects(bus.request('clipboardGet'), (e) => e.code === 'E_NO_UI');
});

// ----------------------------------------------------------- workspaceFiles

function makeWorkspace() {
  const root = tmpDir('ws-');
  fs.mkdirSync(path.join(root, 'sub'));
  fs.writeFileSync(path.join(root, 'a.txt'), 'hello workspace');
  fs.writeFileSync(path.join(root, 'sub', 'b.txt'), 'nested');
  return root;
}

test('workspaceFiles：list / read / stat 正常路径', () => {
  const root = makeWorkspace();
  const wf = createWorkspaceFiles({ root });
  assert.equal(wf.available, true);
  assert.equal(wf.readonly, true);
  assert.equal(wf.name, path.basename(root));

  const list = wf.list();
  const names = list.entries.map((e) => e.name);
  assert.deepEqual(names.sort(), ['a.txt', 'sub']);
  assert.equal(list.entries.find((e) => e.name === 'sub').type, 'dir');

  const read = wf.read('a.txt');
  assert.equal(read.text, 'hello workspace');
  assert.equal(read.truncated, false);

  const st = wf.stat('sub/b.txt');
  assert.equal(st.type, 'file');
  assert.equal(st.size, 6);
});

test('workspaceFiles：`../` 逃逸被拒（词法闸）', () => {
  const root = makeWorkspace();
  const wf = createWorkspaceFiles({ root });
  for (const bad of ['../etc/passwd', 'sub/../../outside', './../../x']) {
    assert.throws(() => wf.read(bad), (e) => {
      assert.equal(e.code, 'E_PATH_ESCAPE', `${bad} → ${e.code}`);
      return true;
    }, bad);
  }
});

test('workspaceFiles：绝对路径被拒', () => {
  const wf = createWorkspaceFiles({ root: makeWorkspace() });
  assert.throws(() => wf.read('/etc/passwd'), (e) => e.code === 'E_PATH_ESCAPE');
});

test('workspaceFiles：符号链接指向根外被拒（realpath 闸）', () => {
  const root = makeWorkspace();
  const outside = tmpDir('outside-');
  fs.writeFileSync(path.join(outside, 'secret.txt'), 'top secret');
  fs.symlinkSync(path.join(outside, 'secret.txt'), path.join(root, 'link.txt'));

  const wf = createWorkspaceFiles({ root });
  assert.throws(() => wf.read('link.txt'), (e) => {
    assert.equal(e.code, 'E_PATH_ESCAPE');
    return true;
  });
});

test('workspaceFiles：不存在 → E_NOT_FOUND；目录当文件读 → E_IS_DIR', () => {
  const wf = createWorkspaceFiles({ root: makeWorkspace() });
  assert.throws(() => wf.read('nope.txt'), (e) => e.code === 'E_NOT_FOUND');
  assert.throws(() => wf.read('sub'), (e) => e.code === 'E_IS_DIR');
});

test('workspaceFiles：超过 1 MiB 读截断并标记', () => {
  const root = makeWorkspace();
  const big = 'x'.repeat(WORKSPACE_MAX_READ_BYTES + 1024);
  fs.writeFileSync(path.join(root, 'big.txt'), big);
  const wf = createWorkspaceFiles({ root });
  const r = wf.read('big.txt');
  assert.equal(r.truncated, true);
  assert.equal(r.bytes, WORKSPACE_MAX_READ_BYTES);
  assert.equal(r.limit, WORKSPACE_MAX_READ_BYTES);
});

test('workspaceFiles：没有 DSH_WORKSPACE_ROOT 时 available=false，调用报 E_NO_WORKSPACE', () => {
  const wf = createWorkspaceFiles({ root: null });
  assert.equal(wf.available, false);
  assert.ok(wf.reason.includes('DSH_WORKSPACE_ROOT'));
  assert.throws(() => wf.list(), (e) => e.code === 'E_NO_WORKSPACE');
});

// -------------------------------------------------------------- uiSession

test('uiSession：id 来自握手，标题从 sessions 服务取；取不到就是 null', () => {
  const sessions = { get: (id) => (id === 's1' ? { id: 's1', title: '修复登录' } : null), list: () => [] };
  const s = createUiSession({ sessionId: 's1', sessions });
  assert.deepEqual({ id: s.id, title: s.title, resolved: s.resolved }, { id: 's1', title: '修复登录', resolved: true });
  assert.ok(Object.isFrozen(s));

  const noTitle = createUiSession({ sessionId: 's2', sessions });
  assert.equal(noTitle.id, 's2');
  assert.equal(noTitle.title, null, '不能拿 id 拼一个假标题');

  const none = createUiSession({ sessionId: null, sessions });
  assert.deepEqual({ id: none.id, title: none.title, resolved: none.resolved }, { id: null, title: null, resolved: false });
});

test('uiSession：sessions.list 是数组形状时也能找到', () => {
  const list = [{ id: 's9', title: '数组里的会话' }];
  list.get = undefined;
  const s = createUiSession({ sessionId: 's9', sessions: { list } });
  assert.equal(s.title, '数组里的会话');
});

test('uiWorkspace：路径与名字来自 DSH_WORKSPACE_ROOT', () => {
  const w = createUiWorkspace({ root: '/data/user/0/ai.dsh/workspace' });
  assert.equal(w.path, '/data/user/0/ai.dsh/workspace');
  assert.equal(w.name, 'workspace');
  assert.equal(w.resolved, true);

  const empty = createUiWorkspace({ root: null });
  assert.deepEqual({ path: empty.path, name: empty.name, resolved: empty.resolved }, { path: null, name: null, resolved: false });
});

// ------------------------------------------------------------- officeToPdf

test('officeToPdf：明确不支持，带 code 与替代提示', async () => {
  const services = createServices({ slots: { list: () => [], names: () => [] } });
  const direct = await services.get('officeToPdf').convert({ path: 'a.docx' });
  assert.equal(direct.ok, false);
  assert.equal(direct.error.code, OFFICE_TO_PDF_UNSUPPORTED.code);
  assert.ok(direct.error.hint.includes('Markdown'));

  // `ctx.remote.officeToPdf.convert()` —— 插件里更常见的那条路
  const remote = await services.get('remote').officeToPdf.convert({ path: 'a.docx' });
  assert.equal(remote.ok, false);
  assert.equal(remote.error.hint, OFFICE_TO_PDF_UNSUPPORTED.hint);
  assert.equal(services.get('remote').officeToPdf.available, false);
});

// ------------------------------------------------------------------- 原子 IR

test('IR：textarea 带 multiline 与 on.input 事件 id', () => {
  resetIds();
  clearHandlers();
  const n = createNode('textarea', { value: 'hi', onInput: () => {}, rows: 3, placeholder: '说点什么' });
  const ir = serialize(n);
  assert.equal(ir.t, 'input');
  assert.equal(ir.multiline, true);
  assert.equal(ir.rows, 3);
  assert.equal(ir.placeholder, '说点什么');
  assert.equal(typeof ir.on.input, 'string');
  assert.equal(typeof handlers.get(ir.on.input), 'function');
  assert.equal(domTypeOf(ir.on.input), 'input');
});

test('IR：drop / dragStart 落成事件 id，单行 input 不标多行', () => {
  resetIds();
  clearHandlers();
  const item = createNode('div', { onDragStart: () => {}, onDrop: () => {}, 'data-index': 2 });
  const ir = serialize(item);
  assert.equal(typeof ir.on.dragStart, 'string');
  assert.equal(typeof ir.on.drop, 'string');
  assert.equal(ir.attrs['data-index'], 2);

  const single = serialize(createNode('input', { value: 'x' }));
  assert.equal(single.multiline, false);
});

test('IR：iframe 只有 src 时给出「零 WebView 策略」结论与来源域名', () => {
  resetIds();
  const ir = serialize(createNode('iframe', { src: 'https://example.com/embed?id=1' }));
  assert.equal(ir.t, 'iframe');
  assert.equal(ir.frameMode, 'src');
  assert.equal(ir.frameHost, 'example.com');
  assert.equal(ir.frameError, 'zero_webview');
  assert.ok(ir.frameNote.includes('零 WebView'));
  assert.equal(ir.frame, undefined, '不能带一份看起来能显示的 frame');

  const srcdoc = serialize(createNode('iframe', { srcDoc: '<div>内嵌</div>' }));
  assert.equal(srcdoc.frameMode, 'srcdoc');
  assert.ok(Array.isArray(srcdoc.frame.nodes));
});

// ------------------------------------------------------------ 事件回传闭环

test('事件回传：setState 之后重新序列化拿到新 value（真实插件组件）', async () => {
  const dir = fs.mkdtempSync(path.join(fixtures, '.tmp-caps-'));
  try {
    fs.writeFileSync(path.join(dir, 'package.json'), JSON.stringify({ name: 'tmp-caps-editor', version: '0.0.0' }));
    fs.writeFileSync(path.join(dir, 'client.js'), `
import * as React from 'react';

export const apply = (ctx) => {
  ctx.slots.register({ name: 'app.status', id: 'editor' }, function Editor() {
    const [v, setV] = React.useState('初始');
    return React.createElement('textarea', {
      value: v,
      'data-test': 'editor',
      onInput: (e) => setV(e.target.value),
    });
  });
};
`);

    const plugin = await loadPluginAsync(dir, { bus: null });
    assert.equal(plugin.errors.length, 0, JSON.stringify(plugin.errors));
    const bundle = await exportSlots(plugin, { frames: 1 });
    const ir = bundle.slots['app.status'];
    assert.equal(ir.multiline, true);
    const eventId = ir.on?.input;
    assert.equal(typeof eventId, 'string');
    assert.equal(ir.value, '初始');

    const r = await dispatchSlotEvent(eventId, { value: '用户输入' });
    assert.equal(r.ok, true);
    assert.equal(r.slot, 'app.status');
    assert.equal(r.ir.value, '用户输入', 'setState 之后重新序列化必须看到新值');
    assert.equal(r.ir.id, ir.id, '同一节点（不是重建）');
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('事件回传：未知 eventId 返回 E_NO_HANDLER，不抛', async () => {
  const r = await dispatchSlotEvent('n999:onInput', { value: 'x' });
  assert.equal(r.ok, false);
  assert.equal(r.code, 'E_NO_HANDLER');
});
