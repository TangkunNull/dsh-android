// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

/**
 * `src/phone/client.mjs` 的三条硬约束测试（对应本轮验收要求）：
 *
 * 1. token 真的进了 `Authorization: Bearer`，且请求打在 `POST /tools/call`；
 * 2. 超时是可判定的 `phone-unavailable`，不是挂死或裸 Error；
 * 3. 错误码分流：服务端细码原样透传、401 归成 `phone-unavailable`、端点文件缺失
 *    归成 `phone-not-enabled`（这个区分决定了模型是「让用户去开开关」还是
 *    「重试一次」）。
 *
 * 服务器全部是本机真实 HTTP：这个客户端的存在意义就是「和 Kotlin 手写的 HTTP/1.1
 * 服务对得上」，mock 掉传输层等于把唯一要验的东西跳过去。
 */

import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';

import {
  ENDPOINT_FILE_NAME,
  PHONE_ERROR,
  PhoneToolError,
  callPhoneTool,
  readEndpoint,
  resolveEndpointPath,
} from '../src/phone/client.mjs';

/**
 * 起一个只服务一次请求的 HTTP 服务，跑完 [fn]，然后关掉。
 *
 * @param {(req: http.IncomingMessage, res: http.ServerResponse, body: string) => void} onRequest
 * @param {(endpoint: {port: number, token: string}) => Promise<void>} fn
 */
async function withServer(onRequest, fn) {
  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on('data', (chunk) => chunks.push(chunk));
    req.on('end', () => {
      onRequest(req, res, Buffer.concat(chunks).toString('utf8'));
    });
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const port = server.address().port;
  try {
    await fn({ port, token: 's3cret-token-0123456789abcdef' });
  } finally {
    await new Promise((resolve) => server.close(resolve));
  }
}

test('token 以 Bearer 头发出，请求打在 POST /tools/call 且 body 是 {tool,args}', async () => {
  let seen = null;
  await withServer(
    (req, res, body) => {
      seen = { method: req.method, url: req.url, auth: req.headers.authorization, body };
      const payload = JSON.stringify({ ok: true, tool: 'screen', data: { nodeCount: 2 } });
      res.writeHead(200, { 'content-type': 'application/json', 'content-length': Buffer.byteLength(payload) });
      res.end(payload);
    },
    async (endpoint) => {
      const data = await callPhoneTool('screen', { includeScreenshot: false }, { endpoint, timeoutMs: 2000 });
      assert.deepEqual(data, { nodeCount: 2 });
    },
  );
  assert.equal(seen.method, 'POST');
  assert.equal(seen.url, '/tools/call');
  assert.equal(seen.auth, 'Bearer s3cret-token-0123456789abcdef');
  assert.deepEqual(JSON.parse(seen.body), { tool: 'screen', args: { includeScreenshot: false } });
});

test('超时归成 phone-unavailable 并说明超时，不挂死', async () => {
  let closed = false;
  await withServer(
    () => {
      // 故意不回：客户端必须在自己的超时窗口内放弃。
      closed = true;
    },
    async (endpoint) => {
      const startedAt = Date.now();
      const error = await callPhoneTool('screen', {}, { endpoint, timeoutMs: 120 }).then(
        () => null,
        (err) => err,
      );
      const elapsed = Date.now() - startedAt;
      assert.ok(closed, '服务端应当收到了这次请求（否则测的是连接失败而不是超时）');
      assert.ok(error instanceof PhoneToolError, `应当抛 PhoneToolError，实际 ${error}`);
      assert.equal(error.code, PHONE_ERROR.UNAVAILABLE);
      assert.match(error.message, /超时/);
      assert.ok(elapsed < 2000, `超时没有被及时触发（${elapsed}ms）`);
    },
  );
});

test('错误码分流：服务端细码透传 / 401 → phone-unavailable / 端点缺失 → phone-not-enabled', async () => {
  // 1) 服务端业务失败：细码必须原样透传（模型要靠它区分「去开无障碍」和「去开开关」）。
  await withServer(
    (_req, res) => {
      const payload = JSON.stringify({
        ok: false,
        tool: 'tap',
        error: { code: PHONE_ERROR.A11Y_OFF, message: '无障碍服务未开启' },
      });
      res.writeHead(200, { 'content-type': 'application/json', 'content-length': Buffer.byteLength(payload) });
      res.end(payload);
    },
    async (endpoint) => {
      const error = await callPhoneTool('tap', { x: 1, y: 2 }, { endpoint }).then(
        () => null,
        (err) => err,
      );
      assert.equal(error?.code, PHONE_ERROR.A11Y_OFF);
      assert.match(error.message, /无障碍/);
    },
  );

  // 2) 鉴权失败：不给模型「token 错了」的细节，只说运行时可能重启过。
  await withServer(
    (_req, res) => {
      const payload = JSON.stringify({ ok: false, error: { code: 'unauthorized', message: 'token 不匹配' } });
      res.writeHead(401, { 'content-type': 'application/json', 'content-length': Buffer.byteLength(payload) });
      res.end(payload);
    },
    async (endpoint) => {
      const error = await callPhoneTool('screen', {}, { endpoint }).then(
        () => null,
        (err) => err,
      );
      assert.equal(error?.code, PHONE_ERROR.UNAVAILABLE);
      assert.match(error.message, /token 不匹配/);
    },
  );

  // 3) 端点文件不存在：这是「开关没开/运行时没起」，不是「服务坏了」。
  const missing = resolveEndpointPath({ DSH_WORK_DIR: path.join(os.tmpdir(), 'dsh-phone-absent') });
  assert.ok(missing.endsWith(ENDPOINT_FILE_NAME));
  const error = await callPhoneTool('screen', {}, { env: { DSH_PHONE_ENDPOINT: missing } }).then(
    () => null,
    (err) => err,
  );
  assert.equal(error?.code, PHONE_ERROR.NOT_ENABLED);
  assert.match(error.message, /未启用/);
});

test('端点路径来自 DSH_HOME 上两级（不写死 /data/data）', () => {
  const home = '/data/user/0/com.dshandroid.ai/files/runtime/dsh-home';
  assert.equal(
    resolveEndpointPath({ DSH_HOME: home }),
    '/data/user/0/com.dshandroid.ai/files/phone.endpoint.json',
  );
  assert.equal(
    resolveEndpointPath({ DSH_HOME: home, DSH_PHONE_ENDPOINT: '/tmp/x/phone.endpoint.json' }),
    '/tmp/x/phone.endpoint.json',
    '显式路径优先于推算',
  );
});

test('端点文件内容坏掉时归成 phone-unavailable，而不是当成「未启用」', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-phone-ep-'));
  const file = path.join(dir, ENDPOINT_FILE_NAME);
  fs.writeFileSync(file, '{"port": 0}');
  const error = (() => {
    try {
      readEndpoint({ endpointPath: file });
      return null;
    } catch (err) {
      return err;
    }
  })();
  assert.equal(error?.code, PHONE_ERROR.UNAVAILABLE);
  assert.match(error.message, /缺字段/);
  fs.rmSync(dir, { recursive: true, force: true });
});
