// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

/**
 * `src/phone/approval.mjs` 的三档确认闸门测试（对应本轮验收要求）：
 *
 * 1. `always` —— 直接执行，审批服务**一次都不被请求**；
 * 2. `each` —— 每次状态变更类调用都请求；用户拒绝 → `phone-approval-denied`；
 * 3. `session` —— 同一个 `sessionId` 只请求一次，第二次直接放行；
 * 4. 审批服务缺失 / 抛错 / 返回越界值 → `phone-approval-unavailable`，**不吞成成功**；
 * 5. 只读类工具（phone_screen 等）任何档位都不请求；
 * 6. 审批文案包含动作名 + 关键参数 + 当前前台包名。
 *
 * `resolveApproval` 是注入的假审批服务：它记录每次 `request` 的实参，
 * 让「请求字段长什么样」也在这组测试里被钉住。
 */

import assert from 'node:assert/strict';
import test from 'node:test';

import { createApprovalGate, buildApprovalReason, READ_ONLY_TOOLS } from '../src/phone/approval.mjs';
import { PhoneToolError } from '../src/phone/client.mjs';

/** 假审批服务：每次请求记下来，按 [outcome] 回话。 */
function fakeApproval(outcome = 'allowed-once') {
  const requests = [];
  return {
    requests,
    service: {
      async request(req) {
        requests.push(req);
        if (outcome instanceof Error) throw outcome;
        return typeof outcome === 'function' ? outcome() : outcome;
      },
    },
  };
}

function gate(options = {}) {
  const fake = fakeApproval(options.outcome);
  return {
    fake,
    gate: createApprovalGate({
      readSettings: () => ({ confirm: options.confirm ?? 'each' }),
      resolveApproval: () => (options.noService ? undefined : fake.service),
      foreground: async () => (options.foregroundError ? (() => { throw new Error('boom'); })() : options.foreground ?? 'com.example.chat'),
    }),
  };
}

const AGENT = { session: { id: 'sess-1' } };

test('always：不请求审批，直接放行', async () => {
  const { fake, gate: g } = gate({ confirm: 'always' });
  await g.ensure({ tool: 'phone_tap', args: { x: 10, y: 20 }, exec: { agent: AGENT } });
  assert.equal(fake.requests.length, 0, 'always 档连审批服务都不该碰');
});

test('each：每次都请求；allowed-once 放行', async () => {
  const { fake, gate: g } = gate({ confirm: 'each' });
  await g.ensure({ tool: 'phone_tap', args: { x: 10, y: 20 }, exec: { agent: AGENT } });
  await g.ensure({ tool: 'phone_key', args: { key: 'back' }, exec: { agent: AGENT } });
  assert.equal(fake.requests.length, 2, 'each 档每次状态变更类调用都要问一次');
});

test('each：用户拒绝 → phone-approval-denied，不是成功', async () => {
  const { gate: g } = gate({ confirm: 'each', outcome: 'rejected' });
  await assert.rejects(
    g.ensure({ tool: 'phone_tap', args: { x: 10, y: 20 }, exec: { agent: AGENT } }),
    (e) => e instanceof PhoneToolError && e.code === 'phone-approval-denied',
  );
});

test('session：同一个会话只请求一次，之后不再问', async () => {
  const { fake, gate: g } = gate({ confirm: 'session' });
  const exec = { agent: AGENT };
  await g.ensure({ tool: 'phone_tap', args: { x: 1, y: 2 }, exec });
  await g.ensure({ tool: 'phone_swipe', args: { from: { x: 1, y: 2 }, to: { x: 3, y: 4 } }, exec });
  assert.equal(fake.requests.length, 1, 'session 档批准过的会话不该再问');
});

test('session：换了会话 id 要重新问', async () => {
  const { fake, gate: g } = gate({ confirm: 'session' });
  await g.ensure({ tool: 'phone_tap', args: { x: 1, y: 2 }, exec: { agent: { session: { id: 'a' } } } });
  await g.ensure({ tool: 'phone_tap', args: { x: 1, y: 2 }, exec: { agent: { session: { id: 'b' } } } });
  assert.equal(fake.requests.length, 2);
});

test('只读工具在任何档位都不请求审批', async () => {
  for (const tool of READ_ONLY_TOOLS) {
    const { fake, gate: g } = gate({ confirm: 'each' });
    await g.ensure({ tool, args: {}, exec: { agent: AGENT } });
    assert.equal(fake.requests.length, 0, `${tool} 是只读的，不该被审批`);
  }
});

test('审批服务缺失 → phone-approval-unavailable，动作不执行', async () => {
  const { gate: g } = gate({ confirm: 'each', noService: true });
  await assert.rejects(
    g.ensure({ tool: 'phone_tap', args: { x: 10, y: 20 }, exec: { agent: AGENT } }),
    (e) => e instanceof PhoneToolError && e.code === 'phone-approval-unavailable',
  );
});

test('审批服务抛错 → phone-approval-unavailable，且原因带出来', async () => {
  const { gate: g } = gate({ confirm: 'each', outcome: new Error('bridge down') });
  await assert.rejects(
    g.ensure({ tool: 'phone_tap', args: { x: 10, y: 20 }, exec: { agent: AGENT } }),
    (e) => e instanceof PhoneToolError && e.code === 'phone-approval-unavailable',
  );
});

test('审批返回越界值 → phone-approval-unavailable（没得到明确同意就不能放行）', async () => {
  const { gate: g } = gate({ confirm: 'each', outcome: 'unavailable' });
  await assert.rejects(
    g.ensure({ tool: 'phone_tap', args: { x: 10, y: 20 }, exec: { agent: AGENT } }),
    (e) => e instanceof PhoneToolError && e.code === 'phone-approval-unavailable',
  );
});

test('读前台包名失败不影响审批（文案里如实说「未知」）', async () => {
  const { fake, gate: g } = gate({ confirm: 'each', foregroundError: true });
  await g.ensure({ tool: 'phone_tap', args: { x: 10, y: 20 }, exec: { agent: AGENT } });
  assert.equal(fake.requests.length, 1);
  assert.match(fake.requests[0].reason, /前台包名未知/);
});

test('审批请求字段：agent/toolName/reason 齐全，reason 含动作+参数+前台包名', async () => {
  const { fake, gate: g } = gate({ confirm: 'each', foreground: 'com.example.chat' });
  await g.ensure({
    tool: 'phone_open_app',
    args: { app: 'com.example.maps' },
    exec: { agent: AGENT, callId: 'call-9' },
  });
  const req = fake.requests[0];
  assert.equal(req.agent, AGENT);
  assert.equal(req.toolName, 'phone_open_app');
  assert.equal(req.callId, 'call-9');
  assert.match(req.reason, /启动应用/);
  assert.match(req.reason, /com\.example\.maps/);
  assert.match(req.reason, /com\.example\.chat/);
});

test('buildApprovalReason：未知工具用工具名兜底，不让审批卡死', () => {
  const reason = buildApprovalReason('phone_future_tool', { a: 1 }, 'com.example.x');
  assert.match(reason, /phone_future_tool/);
  assert.match(reason, /com\.example\.x/);
});

test('phone_text 的审批文案不回显内容（可能是密码/验证码），只报长度', () => {
  const reason = buildApprovalReason('phone_text', { text: 'secret-123' }, 'com.example.chat');
  assert.ok(!reason.includes('secret-123'), '文本内容不能出现在审批卡片里');
  assert.match(reason, /10 个字符/);
});
