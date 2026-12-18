// `ctx.uiSession.registerPendingInteraction()` —— 契约测试。
//
// ── 为什么这些断言长这样 ────────────────────────────────────────────────────
// 每一条都对着**上游的真实用法**写，不是对着我们的实现写：
//   * approval 的 `const register = ctx.uiSession.registerPendingInteraction(() => 0)`
//     然后 `const remove = register(pending, async () => {...})`；
//   * user-questions 的 `(pending) => pending.kind === 'plan-review' ? 2 : 1`；
//   * `PendingInteractionDomain` 的"同 key 重复注册要抛"、"remove 幂等"、
//     "拆除时 release 交出 delegate 再 await"。
//
// 上游实现：dsh-client-ui-session/lib/client.js:722（PendingInteractionDomain）
//          与 :892（registerPendingInteraction）。
import test from 'node:test';
import assert from 'node:assert/strict';

import {
  createPendingInteractionHub, createUiSession,
} from '../src/host/ui-session.mjs';

/** 一条最小的待处理交互。字段名照 approval 的 `PendingApproval`。 */
function pending(key, { sessionId = 's1', kind = 'approval', reason = null } = {}) {
  return { key, sessionId, kind, reason };
}

test('registerPendingInteraction 返回可调用的注册函数（approval 的第一句）', () => {
  const hub = createPendingInteractionHub();
  const register = hub.registerPendingInteraction(() => 0);
  assert.equal(typeof register, 'function');
  // approval 的写法：`register(pending, delegate)` 返回 remove
  const remove = register(pending('approval:1'), async () => {});
  assert.equal(typeof remove, 'function');
  assert.equal(hub.pendingCount, 1);
});

test('remove() 幂等：第二次调用什么也不做，计数不变成负数', () => {
  const hub = createPendingInteractionHub();
  const register = hub.registerPendingInteraction(() => 0);
  const remove = register(pending('approval:1'));
  assert.equal(hub.pendingCount, 1);
  remove();
  assert.equal(hub.pendingCount, 0);
  // approval 的 finally 与超时路径可能都调一次
  remove();
  assert.equal(hub.pendingCount, 0);
});

test('同一个 key 重复注册要抛（上游 publish 的行为）', () => {
  const hub = createPendingInteractionHub();
  const register = hub.registerPendingInteraction(() => 0);
  register(pending('approval:1'));
  assert.throws(
    () => register(pending('approval:1')),
    /duplicate pending interaction key 'approval:1'/,
  );
  // 抛出去之后原来那条还在，不该被顺手删掉
  assert.equal(hub.pendingCount, 1);
});

test('precedence 是函数，且**数值大的优先**（上游 docstring: larger values win）', () => {
  const hub = createPendingInteractionHub();
  // user-questions 的真实写法
  const register = hub.registerPendingInteraction(
    (p) => (p.kind === 'plan-review' ? 2 : 1),
  );
  const removeQuestion = register(pending('q1', { kind: 'question' }));
  const removeReview = register(pending('r1', { kind: 'plan-review' }));

  // 同一个 session 只投影一条：precedence 大的（plan-review）赢
  let snap = hub.snapshot();
  assert.equal(snap.count, 2, '两条都还在（count 是全设备条数）');
  assert.equal(snap.bySession.length, 1, '同一 session 只投影一条');
  assert.equal(snap.bySession[0].key, 'r1');

  // 大的那条收掉之后，小的那条立刻顶上来
  removeReview();
  snap = hub.snapshot();
  assert.equal(snap.bySession[0].key, 'q1');
  assert.equal(snap.count, 1);
  removeQuestion();
  assert.equal(hub.snapshot().count, 0);
});

test('分属两个 session 的交互各自投影一条', () => {
  const hub = createPendingInteractionHub();
  const register = hub.registerPendingInteraction(() => 0);
  register(pending('a', { sessionId: 's1' }));
  register(pending('b', { sessionId: 's2' }));
  const snap = hub.snapshot();
  assert.equal(snap.count, 2);
  assert.deepEqual(snap.bySession.map((s) => s.sessionId).sort(), ['s1', 's2']);
});

test('precedence 函数抛错时按 0 处理，不拖垮注册方', () => {
  const hub = createPendingInteractionHub();
  const register = hub.registerPendingInteraction(() => { throw new Error('boom'); });
  register(pending('x'));
  assert.equal(hub.snapshot().count, 1);
  assert.equal(hub.snapshot().bySession[0].precedence, 0);
});

test('precedence 也接受数字（老形状 / 测试）', () => {
  const hub = createPendingInteractionHub();
  hub.registerPendingInteraction(5)(pending('n', { sessionId: 's9' }));
  assert.equal(hub.snapshot().bySession[0].precedence, 5);
});

test('cancelAll() 收掉全部并逐个 await delegate', async () => {
  const hub = createPendingInteractionHub();
  const settled = [];
  const register = hub.registerPendingInteraction(() => 0);
  register(pending('a', { sessionId: 's1' }), async () => { settled.push('a'); });
  register(pending('b', { sessionId: 's2' }), async () => { settled.push('b'); });
  register(pending('c', { sessionId: 's3' }));   // 没有 delegate

  const result = await hub.cancelAll();
  assert.deepEqual(result, { cancelled: 3, failed: 0 });
  assert.deepEqual(settled.sort(), ['a', 'b']);
  assert.equal(hub.pendingCount, 0);
  assert.equal(hub.snapshot().bySession.length, 0);
});

test('cancelAll() 里某个 delegate 抛错：其余照常收，failed 记账', async () => {
  const hub = createPendingInteractionHub();
  const settled = [];
  const register = hub.registerPendingInteraction(() => 0);
  register(pending('a', { sessionId: 's1' }), async () => { throw new Error('nope'); });
  register(pending('b', { sessionId: 's2' }), async () => { settled.push('b'); });

  const result = await hub.cancelAll();
  assert.equal(result.cancelled, 2);
  assert.equal(result.failed, 1);
  assert.deepEqual(settled, ['b']);
  assert.equal(hub.pendingCount, 0);
});

test('cancelAll() 幂等：已经空了再调一次返回 0', async () => {
  const hub = createPendingInteractionHub();
  const register = hub.registerPendingInteraction(() => 0);
  register(pending('a'));
  await hub.cancelAll();
  assert.deepEqual(await hub.cancelAll(), { cancelled: 0, failed: 0 });
});

test('快照里的 title/detail 只从 pending 已有字段取，取不到就是 null', () => {
  const hub = createPendingInteractionHub();
  const register = hub.registerPendingInteraction(() => 0);
  register({
    key: 'k1', sessionId: 's1', kind: 'approval', toolName: 'bash',
    reason: 'rm -rf build', displayReason: { title: '需要确认', body: '删除构建产物' },
  });
  register({ key: 'k2', sessionId: 's2', kind: 'question' });

  const byKey = Object.fromEntries(hub.snapshot().bySession.map((s) => [s.key, s]));
  assert.equal(byKey.k1.title, '需要确认');
  assert.equal(byKey.k1.detail, '删除构建产物');
  // 没有可展示字段时不编：null
  assert.equal(byKey.k2.title, null);
  assert.equal(byKey.k2.detail, null);
});

test('setSink 每次变化推一次，传 null 拆掉', () => {
  const hub = createPendingInteractionHub();
  const seen = [];
  hub.setSink((snap) => seen.push(snap.count));
  const register = hub.registerPendingInteraction(() => 0);
  const remove = register(pending('a'));
  remove();
  assert.deepEqual(seen, [0, 1, 0]);   // 注册域 → 发布 → 撤销
  hub.setSink(null);
  register(pending('b'));
  assert.equal(seen.length, 3, '拆掉之后不再推');
});

test('没有 key 的交互补一个本次唯一的 key，而不是抛错', () => {
  const hub = createPendingInteractionHub();
  const register = hub.registerPendingInteraction(() => 0);
  register({ sessionId: 's1', kind: 'approval' });
  register({ sessionId: 's2', kind: 'approval' });
  assert.equal(hub.snapshot().count, 2);
});

test('register(非对象) 抛 TypeError', () => {
  const hub = createPendingInteractionHub();
  const register = hub.registerPendingInteraction(() => 0);
  assert.throws(() => register(null), TypeError);
});

test('createUiSession 把 hub 的方法暴露到 ctx.uiSession 上（冻结对象也要能调）', async () => {
  const hub = createPendingInteractionHub();
  const uiSession = createUiSession({ sessionId: 's1', pending: hub });
  assert.ok(Object.isFrozen(uiSession));
  assert.equal(typeof uiSession.registerPendingInteraction, 'function');

  const register = uiSession.registerPendingInteraction(() => 0);
  const remove = register({ key: 'k', sessionId: 's1', kind: 'approval' });
  // 冻结对象上的 getter 照样读得到实时值
  assert.equal(uiSession.pendingCount, 1);
  assert.equal(uiSession.pendingInteractions().count, 1);
  remove();
  assert.equal(uiSession.pendingCount, 0);

  const register2 = uiSession.registerPendingInteraction(() => 0);
  register2({ key: 'k2', sessionId: 's1', kind: 'approval' }, async () => {});
  assert.deepEqual(await uiSession.cancelAll(), { cancelled: 1, failed: 0 });
  assert.equal(uiSession.pendingCount, 0);
});

test('createUiSession 不传 hub 时落到设备级共享实例', () => {
  const a = createUiSession({ sessionId: 's1' });
  const b = createUiSession({ sessionId: 's2' });
  const remove = a.registerPendingInteraction(() => 0)({ key: 'shared:1', sessionId: 's1', kind: 'approval' });
  // 两个 uiSession 看同一个 hub：这才是"用户按返回键收掉所有卡片"的前提
  assert.equal(b.pendingCount, 1);
  remove();
  assert.equal(b.pendingCount, 0);
});
