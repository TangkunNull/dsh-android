// 本轮新增/修复的**注册面**契约测试。
//
// 每一条都对着真实插件的调用点写（源码位置写在断言上方），不是对着实现写：
//
//   ctx.slots.register({ name, store }, C)      context-menu:1405 / layout:703 / sidebar-browser:1794
//   entry.select(context)                       approval:471 / user-questions:2261
//   ctx.uiWorkspace.listDirectory(path, signal) directory-picker-browse:1116
//   ctx.uiWorkspace.createDirectory(path, name) 同文件:575
//   ctx.remoteAccess.whenAccess(action, gen)     plugin-manager:7718 / schedule:19258 / settings-account:5160
//   ctx.remoteAccess.source(kind, id, action)    workspace:4343 / session:1127
//
// 判据统一是"**幂等**"：注册面被调用两次、dispose 两次、create 两次，都不能
// 让调用方崩或让状态翻倍 —— 插件的 apply 会被重跑（热重载 / 重新导出）。
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

import { createSlotRegistry } from '../src/slots.mjs';
import { createServices } from '../src/services.mjs';
import { selectEntry, storeHook, SLOT_PROP_DEFAULTS } from '../src/host/slot-contract.mjs';
import { createUiWorkspace } from '../src/host/ui-session.mjs';
import { createWorkspaceFiles } from '../src/host/workspace-files.mjs';
import { createSlotProps, propsForEntry } from '../src/host/slot-props.mjs';

const Comp = function Comp() { return null; };

// ---------------------------------------------------------------------------
// slots.register / dispose
// ---------------------------------------------------------------------------

test('register 的条目同时暴露 meta 与 options（上游字段名），且是同一个对象', () => {
  const slots = createSlotRegistry({ owner: 'x' });
  const options = { name: 'conversation.input.left', id: 'a', store: { create: () => ({}) } };
  slots.register(options, Comp);
  const [entry] = slots.list('conversation.input.left');
  assert.equal(entry.options, entry.meta, 'options 必须就是 meta');
  assert.equal(entry.options.id, 'a');
  // plugin-manager 的 `keysOf()` 读 `entry.options.key`
  assert.equal(entry.options.store, options.store);
});

test('register 的 dispose 幂等：调两次只删一次，不误删同名兄弟条目', () => {
  const slots = createSlotRegistry({ owner: 'x' });
  const a = slots.register({ name: 's', id: 'a' }, Comp);
  slots.register({ name: 's', id: 'b' }, Comp);
  assert.equal(slots.list('s').length, 2);
  a.dispose();
  assert.equal(slots.list('s').length, 1);
  a.dispose();                                  // 再来一次
  assert.equal(slots.list('s').length, 1, 'dispose 幂等');
  assert.equal(slots.list('s')[0].options.id, 'b', '删掉的是自己那条');
});

test('register 之后 slots.dispose() 清空，再 register 不抛（不会复活已拆除的表）', () => {
  const slots = createSlotRegistry({ owner: 'x' });
  slots.register({ name: 's' }, Comp);
  slots.dispose();
  assert.equal(slots.count(), 0);
  const handle = slots.register({ name: 's' }, Comp);
  assert.equal(typeof handle.dispose, 'function');
  assert.equal(slots.count(), 0, '拆除后的注册不再进入表里');
});

// ---------------------------------------------------------------------------
// entry.select
// ---------------------------------------------------------------------------

test('selectEntry：没有 select 的条目 = 认领（declared: false）', () => {
  const picked = selectEntry({ meta: { name: 's' } });
  assert.equal(picked.declared, false);
  assert.equal(picked.matched, undefined);
});

test('selectEntry：select 返回 null = 不认领（approval / user-questions 的写法）', () => {
  class PendingApproval {}
  const picked = selectEntry({
    meta: {
      name: 'conversation.composer',
      select: ({ pendingInteraction }) => (pendingInteraction instanceof PendingApproval ? pendingInteraction : null),
    },
  });
  assert.equal(picked.declared, true);
  assert.equal(picked.matched, null, '没有待审批请求 → 这条 entry 不该渲染');
});

test('selectEntry：select 抛错按"不认领"处理，不把异常抛给渲染器', () => {
  const picked = selectEntry({ meta: { select: () => { throw new Error('boom'); } } });
  assert.equal(picked.declared, true);
  assert.equal(picked.matched, null);
});

// ---------------------------------------------------------------------------
// store → useStore
// ---------------------------------------------------------------------------

test('storeHook：create 只跑一次（快照引用要稳，useSyncExternalStore 按引用比较）', () => {
  let created = 0;
  const store = {
    create() {
      created += 1;
      return { getSnapshot: () => ({ n: 1 }) };
    },
  };
  const useStore = storeHook(store);
  const first = useStore((s) => s);
  useStore((s) => s.n);
  useStore();
  assert.equal(created, 1, '三个调用只建一次实例');
  assert.equal(first.n, 1);
  assert.equal(useStore((s) => s.missing), undefined, '选择器读到 undefined 不抛');
});

test('storeHook：create 抛错 → 返回 undefined，而不是让整条 entry 崩', () => {
  const useStore = storeHook({ create() { throw new Error('init reads window'); } });
  assert.equal(useStore((s) => s), undefined);
  assert.equal(useStore(), undefined);
});

test('storeHook：没有 create 的 store（undefined / 空对象）→ null，不回退成假 hook', () => {
  assert.equal(storeHook(null), null);
  assert.equal(storeHook({}), null);
  assert.equal(storeHook({ create: 1 }), null);
});

test('propsForEntry：注册时声明的 store 变成 useStore（context-menu / layout 的第一句）', () => {
  const base = createSlotProps({});
  const entry = { meta: { name: 'root', store: { create: () => ({ getSnapshot: () => ({ layoutInfo: { viewportWidth: 390 } }) }) } } };
  const props = propsForEntry(base, 'root', entry);
  assert.equal(typeof props.useStore, 'function');
  assert.equal(props.useStore((s) => s.layoutInfo.viewportWidth), 390);
  // 宿主 props 的其它 hook 不受影响
  assert.equal(typeof props.t, 'function');
});

test('propsForEntry：插件自己 inject 的 useStore 优先于注册时声明的 store', () => {
  const base = createSlotProps({});
  const entry = {
    meta: {
      store: { create: () => ({ getSnapshot: () => ({ from: 'store' }) }) },
      inject: () => ({ useStore: () => ({ from: 'inject' }) }),
    },
  };
  const props = propsForEntry(base, 's', entry);
  assert.deepEqual(props.useStore(), { from: 'inject' });
});

// ---------------------------------------------------------------------------
// uiWorkspace 目录浏览
// ---------------------------------------------------------------------------

function workspaceOf(root) {
  const files = createWorkspaceFiles({ root });
  return createUiWorkspace({ root, files });
}

test('listDirectory：没有工作区根 → reject 并带原因（不是空的假列表）', async () => {
  const ws = createUiWorkspace({ root: null, files: createWorkspaceFiles({ root: null }) });
  await assert.rejects(() => ws.listDirectory('.'), (e) => e.code === 'E_NO_WORKSPACE');
});

test('listDirectory：列真目录，形状是 DirectoryListing（path/home/crumbs/entries）', async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dshws-'));
  fs.mkdirSync(path.join(dir, 'src'));
  fs.writeFileSync(path.join(dir, 'README.md'), '# x');
  const ws = workspaceOf(dir);

  const root = await ws.listDirectory('.');
  assert.equal(root.path, '.');
  assert.equal(root.home, '.');
  assert.deepEqual(root.crumbs.map((c) => c.path), ['.']);
  // 目录在前
  assert.equal(root.entries[0].name, 'src');
  assert.equal(root.entries[0].type, 'dir');

  const nested = await ws.listDirectory('src');
  assert.equal(nested.path, 'src');
  assert.deepEqual(nested.crumbs.map((c) => c.path), ['.', 'src']);
  assert.deepEqual(nested.entries, [], '空目录就是空列表');
});

test('listDirectory：signal 已 abort 时立刻 reject（组件换意图会 abort 上一次）', async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dshws-'));
  const ws = workspaceOf(dir);
  const ctl = new AbortController();
  ctl.abort();
  await assert.rejects(() => ws.listDirectory('.', ctl.signal), (e) => e.name === 'AbortError');
});

test('createDirectory：真的建目录，返回同一路径空间里的新路径；重名 reject', async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dshws-'));
  const ws = workspaceOf(dir);
  const created = await ws.createDirectory('.', 'docs');
  assert.equal(created, 'docs');
  assert.ok(fs.statSync(path.join(dir, 'docs')).isDirectory(), '磁盘上真的建了');
  await assert.rejects(() => ws.createDirectory('.', 'docs'), (e) => e.code === 'EEXIST');
});

test('createDirectory：拒绝分隔符 / .. / 空名（不做路径穿越、不做递归创建）', async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dshws-'));
  const ws = workspaceOf(dir);
  for (const bad of ['a/b', '..', '.', '', 'a\\b']) {
    // eslint-disable-next-line no-await-in-loop
    await assert.rejects(() => ws.createDirectory('.', bad), (e) => e.code === 'E_INVALID_PATH', `应拒绝 ${JSON.stringify(bad)}`);
  }
});

test('createDirectory：没有工作区根 → reject E_NO_WORKSPACE', async () => {
  const ws = createUiWorkspace({ root: null, files: createWorkspaceFiles({ root: null }) });
  await assert.rejects(() => ws.createDirectory('.', 'x'), (e) => e.code === 'E_NO_WORKSPACE');
});

test('pickDirectory：本机没有系统选择器 → 明确 reject（不是"用户取消"的空串）', async () => {
  const ws = createUiWorkspace({ root: null, files: null });
  await assert.rejects(() => ws.pickDirectory(), (e) => e.code === 'E_UNSUPPORTED');
});

// ---------------------------------------------------------------------------
// ctx.remoteAccess
// ---------------------------------------------------------------------------

function servicesOf() {
  const slots = createSlotRegistry({ owner: 'x' });
  return createServices({ slots, bus: { viewport: { width: 390, height: 844, dpr: 3 } }, dom: null });
}

test('remoteAccess.whenAccess：立即执行回调并返回它的 disposer（本机直连 = 放行）', () => {
  const ctx = { remoteAccess: servicesOf().get('remoteAccess') };
  let ran = 0;
  let disposed = 0;
  const handle = ctx.remoteAccess.whenAccess('schedule/catalog', () => {
    ran += 1;
    return { dispose() { disposed += 1; } };
  });
  assert.equal(ran, 1);
  handle.dispose();
  assert.equal(disposed, 1);
});

test('remoteAccess.whenAccess：生成器回调必须被驱动（否则插槽永远不会注册）', () => {
  const ctx = { remoteAccess: servicesOf().get('remoteAccess') };
  const registered = [];
  const handle = ctx.remoteAccess.whenAccess('pluginManager/listBundles', function* () {
    yield { dispose() { registered.pop(); } };
    registered.push('slot');
  });
  assert.deepEqual(registered, ['slot'], 'yield 之后的函数体跑了');
  handle.dispose();
  assert.deepEqual(registered, [], 'dispose 把 yield 出去的 disposer 收了');
});

test('remoteAccess.source：同一 (kind,id,action) 返回同一个快照源（不抖）', () => {
  const access = servicesOf().get('remoteAccess');
  const a = access.source('session', 's1', 'session/prompt');
  const b = access.source('session', 's1', 'session/prompt');
  assert.equal(a, b);
  assert.equal(a.getSnapshot(), true);
  assert.equal(typeof a.subscribe, 'function');
  // 不同 action 是不同源
  assert.notEqual(a, access.source('session', 's1', 'session/stop'));
});

// ---------------------------------------------------------------------------
// 空态表：这一轮新加的三条
// ---------------------------------------------------------------------------

test('tool.call.toolview：block.args 是空读数器，不是编造的入参', () => {
  // 空态表这一条是**按 entry 求值**的（`toolName` 就是 keyed 插槽的分发键），
  // 所以要点名一条 entry 才能拿到 props —— 见 slot-contract 里的注释。
  const factory = SLOT_PROP_DEFAULTS['tool.call.toolview'];
  assert.equal(typeof factory, 'function');
  const defaults = factory({ meta: { key: 'read' } });
  const args = defaults.block.args;
  assert.equal(args.has('title'), false);
  assert.equal(args.complete('title'), false);
  assert.equal(args.text('title'), undefined);
  assert.deepEqual(args.keys(), []);
  assert.equal(args.closed(), true);
  assert.equal(defaults.block.isError, false);
  assert.equal(defaults.block.error, null);
  // `toolName` 不是编的：它就是这条 entry 的注册 key（上游 "Register with
  // `key: '<tool name>'`"）。没有它就 `detailIcon(undefined).startsWith` 抛。
  assert.equal(defaults.toolName, 'read');
  // `phase: 'preparing'` 是工具状态机的第一档，"这次调用还没产出参数" ——
  // 第 17 轮加的：缺了它 skill 这类按 phase 分支的插件会把一次不存在的调用
  // 画成"已开始"（StartedSkillRow）。
  assert.equal(defaults.phase, 'preparing');
  assert.equal(defaults.block.phase, 'preparing');
  assert.equal(defaults.callId, '');
  // 没有调用就没有可加载的图，`loadImage` 必须是"已完成但没有结果"的 Promise。
  assert.equal(typeof defaults.loadImage, 'function');
  assert.equal(defaults.loadImage().then, Promise.resolve().then);
});

test('conversation.user.text.node：node.data 两层都在（text / masked / label）', () => {
  const data = SLOT_PROP_DEFAULTS['conversation.user.text.node'].node.data;
  assert.equal(data.text, '');
  assert.equal(data.masked, '');
  assert.equal(String(data.label), '');
});

test('conversation.chat.node：content 是数组、phases 是数组（第二层也要能 .map/.length）', () => {
  const data = SLOT_PROP_DEFAULTS['conversation.chat.node'].node.data;
  assert.ok(Array.isArray(data.content));
  assert.ok(Array.isArray(data.phases));
  assert.ok(Array.isArray(data.questions));
  assert.equal(data.producer.role, null);
});

test('conversation.composer：空态是零问题的待处理批次，动作都是立即完成的空动作', async () => {
  const pending = SLOT_PROP_DEFAULTS['conversation.composer'].pending;
  assert.deepEqual(pending.questions, []);
  assert.equal(pending.review, undefined);
  await pending.answer();
  await pending.dismiss();
});
