// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

/**
 * `src/phone/plugin.mjs` 里「文本输入」这一层的三条约束（本轮 #13 验收）：
 *
 * 1. **不再拒中文**：`virtual_text` / `phone_text` 的描述里不能再说「仅 ASCII」
 *    或「non-ascii 会返回错误」——那句话会让模型主动放弃一条已经通的路；
 * 2. **透传**：模型给什么就送什么，JSON 里必须是原文（UTF-8 不被截断/改写），
 *    走 shell 还是走输入法由原生侧决定（`via` 字段告诉模型）；
 * 3. **错误码文案**：`ime-unavailable` / `ime-commit-timeout` 这类码原样透传，
 *    中文说明一字不改（模型靠这句话决定「去让用户启用输入法」还是「先点输入框」）。
 *
 * 服务端是本机真实 HTTP：这一层的价值就在于「和 Kotlin 手写的 HTTP/1.1 服务对得上」，
 * mock 掉传输层等于把唯一要验的东西跳过去。
 */

import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';

import { PhoneToolError } from '../src/phone/client.mjs';
import { apply } from '../src/phone/plugin.mjs';

/**
 * 用假 ctx 跑一次 `apply`，把注册出来的工具收进 Map。
 *
 * 不做成完整的 cordis 上下文：这一层要验的是「描述怎么写、参数怎么翻译」，
 * 而 `apply` 里真正被用到的只有 `tools.register` / `systemPrompt.section` /
 * `ctx.get('approval')` 三处。
 */
function applyPlugin() {
  const tools = new Map();
  const ctx = {
    tools: { register: (tool) => tools.set(tool.name, tool) },
    systemPrompt: { section: () => {} },
    get: () => undefined,
  };
  apply(ctx);
  return { tools };
}

/**
 * 起一个只服务一次请求的 HTTP 服务，记录收到的 body，跑完 [fn] 后关掉。
 *
 * @param {(body: string) => object} reply 收到 body 后返回的 JSON 响应
 * @param {(seen: {body: string, auth: string}) => Promise<void>} fn
 */
async function withPhoneServer(reply, fn) {
  const seen = { body: '', auth: '' };
  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on('data', (chunk) => chunks.push(chunk));
    req.on('end', () => {
      seen.body = Buffer.concat(chunks).toString('utf8');
      seen.auth = String(req.headers.authorization ?? '');
      const payload = JSON.stringify(reply(seen.body));
      res.writeHead(200, { 'content-type': 'application/json; charset=utf-8' });
      res.end(payload);
    });
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const port = server.address().port;
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-phone-ime-'));
  const endpoint = path.join(dir, 'phone.endpoint.json');
  fs.writeFileSync(endpoint, JSON.stringify({ port, token: 'test-token-0123456789', pid: process.pid }));
  const settings = path.join(dir, 'phone-settings.json');
  fs.writeFileSync(settings, JSON.stringify({ enabled: true, confirm: 'always' }));
  const previous = { endpoint: process.env.DSH_PHONE_ENDPOINT, settings: process.env.DSH_PHONE_SETTINGS };
  process.env.DSH_PHONE_ENDPOINT = endpoint;
  process.env.DSH_PHONE_SETTINGS = settings;
  try {
    await fn(seen);
  } finally {
    if (previous.endpoint === undefined) delete process.env.DSH_PHONE_ENDPOINT;
    else process.env.DSH_PHONE_ENDPOINT = previous.endpoint;
    if (previous.settings === undefined) delete process.env.DSH_PHONE_SETTINGS;
    else process.env.DSH_PHONE_SETTINGS = previous.settings;
    fs.rmSync(dir, { recursive: true, force: true });
    await new Promise((resolve) => server.close(resolve));
  }
}

/** 取插件注册出来的某个工具（按名字）。 */
function toolOf(tools, name) {
  const tool = tools.get(name);
  assert.ok(tool !== undefined, `插件没有注册 ${name}`);
  return tool;
}

test('virtual_text 不再拒中文：描述里没有「仅 ASCII」「non-ascii」', () => {
  const { tools } = applyPlugin();
  const tool = toolOf(tools, 'virtual_text');
  assert.ok(tool.description.includes('中文'), '描述必须说明中文可用（否则模型会主动放弃）');
  assert.ok(!/仅 ASCII|non-ascii|virtual-text-non-ascii/.test(tool.description), tool.description);
  assert.ok(/via/.test(tool.description), '描述要说明 via 字段，模型才知道走的是哪条路');
  assert.ok(tool.description.includes('ime-commit-timeout'), '超时码与处置方式要写在描述里');
});

test('phone_text 描述说明中文可用与 ime-unavailable 的处置', () => {
  const { tools } = applyPlugin();
  const tool = toolOf(tools, 'phone_text');
  assert.ok(tool.description.includes('中文'), tool.description);
  assert.ok(tool.description.includes('ime-unavailable'), tool.description);
  assert.ok(tool.description.includes('DSH 输入法'), tool.description);
});

test('virtual_text 把中文原样透传给原生（UTF-8 不被改写）', async () => {
  await withPhoneServer(
    () => ({ ok: true, tool: 'virtual_text', data: { length: 6, displayId: 3, via: 'ime' } }),
    async (seen) => {
      const { tools } = applyPlugin();
      const value = await tools.get('virtual_text').execute({ text: '你好，小窗' });
      const payload = JSON.parse(seen.body);
      assert.equal(payload.tool, 'virtual_text');
      assert.equal(payload.args.text, '你好，小窗', '中文必须原样到达原生侧');
      assert.equal(value.via, 'ime', 'via 原样回给模型');
      assert.equal(value.length, 6);
      assert.equal(seen.auth, 'Bearer test-token-0123456789');
    },
  );
});

test('virtual_text 的 ASCII 也照常透传（走 shell 快路径由原生判断）', async () => {
  await withPhoneServer(
    () => ({ ok: true, tool: 'virtual_text', data: { length: 5, displayId: 3, via: 'shell' } }),
    async (seen) => {
      const { tools } = applyPlugin();
      const value = await tools.get('virtual_text').execute({ text: 'hello' });
      assert.equal(JSON.parse(seen.body).args.text, 'hello');
      assert.equal(value.via, 'shell');
    },
  );
});

test('错误码文案原样透传：ime-unavailable 与 ime-commit-timeout 的中文说明一字不改', async () => {
  const cases = [
    {
      code: 'ime-unavailable',
      message: 'DSH 输入法还没在系统里启用：到「系统设置 → 输入法」里打开「DSH 输入法」',
    },
    {
      code: 'ime-commit-timeout',
      message: 'DSH 输入法 900ms 内没有收到文本：先用点击工具点中输入框再试',
    },
  ];
  for (const item of cases) {
    await withPhoneServer(
      () => ({ ok: false, tool: 'virtual_text', error: { code: item.code, message: item.message } }),
      async () => {
        const { tools } = applyPlugin();
        await assert.rejects(
          () => tools.get('virtual_text').execute({ text: '中文' }),
          (error) => {
            assert.ok(error instanceof PhoneToolError, `应该是 PhoneToolError，收到 ${error?.name}`);
            assert.equal(error.code, item.code, '错误码不能被归并成 phone-unavailable');
            assert.equal(error.message, item.message, '中文说明必须原样到达模型');
            return true;
          },
        );
      },
    );
  }
});

test('text 不是字符串时在 schema 层就被拒绝，不发请求', async () => {
  const { tools } = applyPlugin();
  // defineTool 会在进 execute 之前做一次参数校验：非法类型根本不会变成一次网络调用。
  // 这条断言同时钉住了「参数校验没有被绕过」——它比 execute 里那句 typeof 更靠前。
  await assert.rejects(
    () => tools.get('virtual_text').execute({ text: 42 }),
    /must be a string/,
  );
});
