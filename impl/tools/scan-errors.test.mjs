// `--errors` 这一列的两个纯函数，加一条"跳过必须归类"的守门。
//
// 为什么要专门的测试：这两个函数是**诊断工具的读数**。读错了不会让程序崩，
// 只会让报告把 40 条相同的错误写成 40 条不同的 <unknown>，下一轮就得从 60 个
// 包里重新猜一遍。它们的输入形状来自真实错误文本，所以逐条钉住。
import test from 'node:test';
import assert from 'node:assert/strict';

import { propertyOf, hookOf, causeOf } from './scan-plugins.mjs';
import { ENTRY_SKIPS, skipReasonOf, SLOT_PROP_DEFAULTS } from '../src/host/slot-contract.mjs';

test('propertyOf：从 TypeError 里认出被读的属性名', () => {
  assert.equal(propertyOf("Cannot read properties of undefined (reading 'startsWith')"), 'startsWith');
  assert.equal(propertyOf('Cannot read properties of null (reading \'kind\')'), 'kind');
  // 解构形状带上"缺的是哪个整体"：`text` 不够，`text (of content)` 才能定位到
  // 是 content 整个对象没给。
  assert.equal(
    propertyOf("Cannot destructure property 'text' of 'content' as it is undefined."),
    'text (of content)',
  );
});

test('propertyOf：`in` 运算符的形状（不带 reading）也要认', () => {
  // `'kind' in block` 抛的是 "Cannot use 'in' operator to search for 'kind' in
  // undefined" —— 没有 "reading"，按 reading 匹配就掉进 <unknown>。
  assert.equal(
    propertyOf("Cannot use 'in' operator to search for 'kind' in undefined"),
    'kind (in-operator on undefined)',
  );
});

test('propertyOf：方法缺失 / 全局缺失 / 组件无效', () => {
  assert.equal(propertyOf('require.async is not a function'), 'require.async()');
  assert.equal(propertyOf('document is not defined'), 'document (global)');
  assert.match(propertyOf('Element type is invalid: expected a string ...'), /<component>/);
});

test('propertyOf：认不出来就回 null，不编一个名字', () => {
  assert.equal(propertyOf('turn-process node requires Turn process owner state'), null);
  assert.equal(propertyOf(''), null);
  assert.equal(propertyOf(undefined), null);
});

test('hookOf：三种卡点形状仍然各自可辨（--errors 不能把这一列改坏）', () => {
  assert.equal(hookOf('useTabs is not a function'), 'useTabs');
  assert.equal(hookOf('ctx.slots.entriesOfSlot is not a function'), 'ctx.slots.entriesOfSlot');
  assert.equal(hookOf('MODULE_NOT_FOUND: foo (required by bar)'), 'module:foo');
});

test('causeOf：错误数归零之后，包按"有内容 / 空槽"归类，不再落回 render-error', () => {
  const base = { platform: null, noUi: null, entries: 2, nodes: 10, bytes: 1000 };
  assert.equal(causeOf({ ...base, renderErrors: [] }), 'owner-data');
  assert.equal(causeOf({ ...base, entries: 0, nodes: 0 }), 'no-slots');
  assert.equal(causeOf({ ...base, nodes: 0 }), 'empty-slots');
  assert.equal(causeOf({ ...base, renderErrors: ['x'] }), 'render-error');
});

test('ENTRY_SKIPS：每一条都必须能归到 owner-data 或 platform', () => {
  const entries = Object.entries(ENTRY_SKIPS);
  assert.ok(entries.length > 0);
  for (const [key, reason] of entries) {
    assert.match(key, /^[a-z][\w.]*\|.+/i, `${key} 的键形状必须是 slot|key`);
    assert.match(
      String(reason),
      /^(owner-data|platform): /,
      `${key} 的跳过原因必须以 owner-data: 或 platform: 开头（否则就是"为了消错藏起来"）`,
    );
    // 原因要能指向具体字段/组件，不能是一句"跳过了"。
    assert.ok(String(reason).length > 12, `${key} 的原因太笼统：${reason}`);
  }
});

test('skipReasonOf：只对表里点名的 (slot, key) 生效，其余一律不跳', () => {
  assert.match(
    String(skipReasonOf('conversation.chat.node', { meta: { key: 'model-retry' } })),
    /^owner-data: /,
  );
  assert.equal(skipReasonOf('conversation.chat.node', { meta: { key: 'assistant-step' } }), null);
  assert.equal(skipReasonOf('conversation.chat.node', { meta: {} }), null);
  assert.equal(skipReasonOf('unknown.slot', { meta: { key: 'model-retry' } }), null);
});

test('tool.call.toolview：toolName 逐条来自注册 key（不是全局常量）', () => {
  const factory = SLOT_PROP_DEFAULTS['tool.call.toolview'];
  assert.equal(factory({ meta: { key: 'bash' } }).toolName, 'bash');
  assert.equal(factory({ meta: { key: 'schedule_create' } }).toolName, 'schedule_create');
  // 没有 key 的条目（理论上不该出现）落到空串：`''.startsWith(...)` 合法，
  // 不是 undefined —— 错误就消失了，而不是把一个 undefined 藏进分支里。
  assert.equal(factory({ meta: {} }).toolName, '');
  assert.equal(factory(null).toolName, '');
});
