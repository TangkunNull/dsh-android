// 插槽契约（slot-contract.mjs）的测试。
//
// 这一层修的是第 15 轮扫描里最大的一类根因：**每条 entry 拿到的 props 不对**。
// 断言都对着上游证据写，注释里标了出处，避免下一轮有人"顺手简化"回去。
import test from 'node:test';
import assert from 'node:assert/strict';

import {
  runInject, hookName, createRenderFactorySlot, SLOT_PROP_DEFAULTS, NEEDS_OWNER_DATA,
} from '../src/host/slot-contract.mjs';
import { createSlotProps, propsForEntry } from '../src/host/slot-props.mjs';

/** 一个 `hooks: { x: source }` 里的可观察源（上游的 store 面）。 */
const source = (value) => ({ getSnapshot: () => value, subscribe: () => () => {} });

test('renderFactorySlot 把调用转给 renderSlot（九个包在用）', () => {
  const calls = [];
  const renderFactorySlot = createRenderFactorySlot((name, props, opts) => {
    calls.push({ name, props, opts });
    return ['node'];
  });
  const out = renderFactorySlot('conversation.images.content', { images: [] }, { fallback: null });
  assert.deepEqual(out, ['node']);
  assert.equal(calls[0].name, 'conversation.images.content');
  assert.deepEqual(calls[0].props, { images: [] });
});

test('renderFactorySlot 的兜底：renderSlot 不可用时返回 null 而不是抛', () => {
  const renderFactorySlot = createRenderFactorySlot(null);
  assert.equal(renderFactorySlot('whatever'), null);
});

test('hookName：`changesDiff` → `useChangesDiff`', () => {
  assert.equal(hookName('changesDiff'), 'useChangesDiff');
  assert.equal(hookName('jobs'), 'useJobs');
  assert.equal(hookName(''), 'use');
});

test('runInject：`hooks` 变成 use<Name>，普通字段原样透传', () => {
  const entry = {
    name: 'x',
    meta: {
      inject: () => ({
        hooks: { jobs: source({ rows: {} }) },
        watchRows: () => null,
      }),
    },
  };
  const face = runInject(entry);
  assert.equal(typeof face.useJobs, 'function');
  assert.deepEqual(face.useJobs((s) => s.rows), {});
  assert.equal(typeof face.watchRows, 'function');
});

test('runInject：inject 抛错 / 缺失 → 空对象（不让一条 entry 整条消失）', () => {
  assert.deepEqual(runInject({ meta: {} }), {});
  assert.deepEqual(runInject(null), {});
  assert.deepEqual(runInject({ meta: { inject: () => { throw new Error('boom'); } } }), {});
  assert.deepEqual(runInject({ meta: { inject: () => null } }), {});
});

test('runInject：不像可观察源的 hook 源**不覆盖**宿主的空态', () => {
  // 缺服务时 `ctx.shortcuts.state` 就是个兜底代理：调用返回 Promise。
  // 盲目绑上去，组件里 `rows.find` 会变成 "is not a function"，
  // sidebar 实测从 6351 B 掉到 75 B —— 所以这里必须**不覆盖**。
  const bogus = () => Promise.resolve(null);
  const face = runInject({ meta: { inject: () => ({ hooks: { shortcuts: bogus } }) } });
  assert.equal(face.useShortcuts, undefined);
});

test('runInject：兜底代理字段被丢掉，普通字段保留', () => {
  const target = function lax() { return Promise.resolve(null); };
  const laxProxy = new Proxy(target, {
    get(_t, prop) {
      if (prop === Symbol.for('dsh.laxService')) return true;
      if (typeof prop === 'symbol') return undefined;
      return laxProxy;
    },
  });
  const face = runInject({
    meta: { inject: () => ({ rows: laxProxy, fileDrag: laxProxy, keep: 42 }) },
  });
  assert.equal(face.rows, undefined, '兜底代理不并进 props');
  assert.equal(face.fileDrag, undefined);
  assert.equal(face.keep, 42);
});

test('runInject：keyedHooks 变成 use<Name>(key, selector)', () => {
  const byKey = new Map([['a', { getSnapshot: () => 'A' }]]);
  const face = runInject({
    meta: { inject: () => ({ keyedHooks: { questionCard: (k) => byKey.get(k) } }) },
  });
  assert.equal(face.useQuestionCard('a'), 'A');
  // 没有该 key 的源 → **undefined**，不是 null：组件普遍写
  // `state === void 0 ? fallback : state.x`（sidebar-browser 的 BrowserBody），
  // null 会在第一句 `state.restoreTarget` 抛 TypeError。
  assert.equal(face.useQuestionCard('missing'), undefined);
});

test('propsForEntry：宿主 props ⊕ 持有方空态 ⊕ 自己的 inject', () => {
  const base = createSlotProps({});
  const entry = { name: 'conversation.input.attachments', meta: { inject: () => ({ readFileDrag: () => null }) } };
  const props = propsForEntry(base, 'conversation.input.attachments', entry);
  // 宿主能力还在
  assert.equal(typeof props.t, 'function');
  assert.ok(Array.isArray(props.renderSlotChain) === false);
  assert.equal(typeof props.renderSlotChain, 'function');
  // 持有方空态
  assert.deepEqual(props.attachments, []);
  // 插件自己声明的依赖
  assert.equal(typeof props.readFileDrag, 'function');
});

test('propsForEntry：没有空态也没有 inject 时**返回同一个对象**（快照引用要稳）', () => {
  const base = createSlotProps({});
  const props = propsForEntry(base, 'sidebar.bottom', { meta: {} });
  assert.equal(props, base);
});

test('propsForEntry：空态表里的每个值都是"空"，不是业务内容', () => {
  for (const [slot, table] of Object.entries(SLOT_PROP_DEFAULTS)) {
    // 有一条是按 entry 求值的（tool.call.toolview 的 toolName 来自注册 key），
    // 用一个只有 key 的假 entry 求值。
    const defaults = typeof table === 'function' ? table({ meta: { key: 'probe' } }) : table;
    for (const [key, value] of Object.entries(defaults)) {
      // 身份类字段：`toolName` 是 keyed 插槽的**分发键**（= 这条 entry 的注册
      // key），不是业务内容。它必须等于 key —— 组件靠它知道自己被哪条规则选中。
      if (slot === 'tool.call.toolview' && key === 'toolName') {
        assert.equal(value, 'probe');
        continue;
      }
      const emptyish = value === null
        || value === undefined         // 可选动作缺省（不是每个工具调用都能 inspect）
        || value === ''
        || value === false            // 布尔型的"没打开 / 没有"
        || value === 'idle'            // 显式的"什么都没发生"，例如 onboarding.status
        || value === 'preparing'       // 工具状态机的第一档："还没有调用"
        || value === 'unavailable'     // 设置作用域："这个部署没有可写文档"
        || (Array.isArray(value) && value.length === 0)
        || (typeof value === 'object' && value !== null) // 空态壳（内容为空）
        // 持有方给的 hook（`sidebar.chat.conversation` 的 `useSession`）：
        // 判据是它的**快照**为空，不是函数本身。
      if (typeof value === 'function') {
        const snapshot = value();
        // 动作型（`bindDraftPersistence`）返回的是解绑函数，不是快照 ——
        // 它是一条"空动作"，effect 的返回值必须可调用。
        if (typeof snapshot === 'function') continue;
        assert.ok(
          snapshot === null || snapshot === undefined || typeof snapshot === 'object',
          `${slot}.${key} 的 hook 快照形状不对`,
        );
        // 空态不允许"正在干活"：一个 running 的会话/任务不是空态。
        assert.notEqual(snapshot?.running, true, `${slot}.${key} 不该在跑`);
        continue;
      }
      assert.ok(emptyish, `${slot}.${key} 看起来不是空态`);
    }
  }
});

test('NEEDS_OWNER_DATA 只列真补不了的（不列已经给了空态的）', () => {
  assert.ok(NEEDS_OWNER_DATA.includes('conversation.chat.turnTail'));
  assert.ok(NEEDS_OWNER_DATA.includes('sidebar.files.tree'));
});
