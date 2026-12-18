// `workspace-state` 命令的契约测试。
//
// 归档集合不在 `SessionSummary` 里，也不是 unary 方法：它是 `workspace/follow`
// 这条 stream 的第一帧 baseline。桥只读第一帧、读完就关流 —— 这组测试钉住三件
// 事：读到的集合形状对、只读一帧且关流、失败/超时不会把命令挂死。

import test from 'node:test';
import assert from 'node:assert/strict';
import net from 'node:net';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

import { createBridgeServer, PROTO } from '../src/host/bridge-server.mjs';

function tmpSocketPath() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dshws-'));
  return { dir, socketPath: path.join(dir, 's.sock') };
}

function fakeLink() {
  return {
    models: [],
    start: async () => {},
    stop: () => {},
    send: async () => ({ accepted: true }),
    cancel: async () => ({ cancelled: true }),
    resolveApproval: async () => ({ ok: true }),
    loadModels: async () => ({ models: [], selected: null }),
  };
}

async function connect(socketPath, token) {
  const socket = net.connect(socketPath);
  const frames = [];
  const waiters = [];
  let buf = '';
  socket.setEncoding('utf8');
  socket.on('data', (chunk) => {
    buf += chunk;
    let i;
    while ((i = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, i);
      buf = buf.slice(i + 1);
      if (!line.trim()) continue;
      const f = JSON.parse(line);
      frames.push(f);
      const w = waiters.shift();
      if (w) w(f);
    }
  });
  socket.on('error', () => {});
  const client = {
    write(obj) { socket.write(`${JSON.stringify(obj)}\n`); },
    next(pred = () => true, timeoutMs = 2_000) {
      const hit = frames.find(pred);
      if (hit) return Promise.resolve(hit);
      return new Promise((resolve) => {
        const timer = setTimeout(() => resolve(null), timeoutMs);
        const poll = (f) => {
          if (f && pred(f)) { clearTimeout(timer); resolve(f); } else waiters.push(poll);
        };
        waiters.push(poll);
      });
    },
    async hello() {
      client.write({ t: 'hello', proto: PROTO, token, sessionId: 's1' });
      return client.next((f) => f.t === 'welcome' || (f.t === 'error' && f.code === 'handshake'));
    },
    close() { socket.destroy(); },
  };
  return client;
}

async function makeServer(over = {}) {
  const { dir, socketPath } = tmpSocketPath();
  const server = createBridgeServer({
    socketPath,
    token: 'test-token-0123456789',
    createLink: () => fakeLink(),
    handshakeTimeoutMs: 300,
    ...over,
  });
  await server.listen();
  const client = await connect(socketPath, 'test-token-0123456789');
  await client.hello();
  return { dir, socketPath, server, client };
}

test('workspace-state：读 baseline 第一帧，只读一帧就关流', async () => {
  const calls = [];
  const peerCalls = [];
  let nextCalls = 0;
  let returnCalls = 0;
  const gateway = {
    invoke: async () => ({}),
    stream(opts) {
      calls.push(opts);
      let i = 0;
      const frames = [
        {
          type: 'baseline',
          value: {
            items: [],
            archivedSessionIds: ['s1', 's2'],
            pinnedSessionIds: ['s2'],
          },
        },
        { type: 'archived', archivedSessionIds: ['s3'] },
      ];
      return {
        next() {
          nextCalls += 1;
          if (i >= frames.length) return Promise.resolve({ done: true });
          return Promise.resolve({ value: frames[i++], done: false });
        },
        return() {
          returnCalls += 1;
          return Promise.resolve({ done: true });
        },
      };
    },
  };
  const connection = {
    createPeer(opts) {
      peerCalls.push(opts);
      return { principal: opts.principal };
    },
  };
  const { server, client } = await makeServer({ gateway, connection });
  try {
    client.write({ t: 'workspace-state', id: 7 });
    const reply = await client.next((f) => f.id === 7);

    assert.ok(reply, '应该收到 workspace-state 回复');
    assert.equal(reply.t, 'workspace-state');
    assert.deepEqual(reply.v, {
      archivedSessionIds: ['s1', 's2'],
      pinnedSessionIds: ['s2'],
    });

    assert.equal(calls.length, 1);
    assert.equal(calls[0].namespace, 'workspace');
    assert.equal(calls[0].method, 'follow');
    assert.deepEqual(calls[0].args, {});
    assert.deepEqual(peerCalls, [{ principal: { kind: 'owner' } }]);

    // 第二帧没读，流已经 return 掉。
    assert.equal(nextCalls, 1);
    assert.equal(returnCalls, 1);
    assert.equal(calls[0].signal.aborted, true, '关流时也要 abort 信号');
  } finally {
    client.close();
    await server.close();
  }
});

test('workspace-state：超时返回可读错误码，不挂死，并关闭流', async () => {
  let returnCalls = 0;
  const gateway = {
    invoke: async () => ({}),
    stream() {
      return {
        next() { return new Promise(() => {}); },
        return() {
          returnCalls += 1;
          return Promise.resolve({ done: true });
        },
      };
    },
  };
  const connection = { createPeer: () => ({}) };
  const { server, client } = await makeServer({
    gateway,
    connection,
    workspaceStateTimeoutMs: 40,
  });
  try {
    const started = Date.now();
    client.write({ t: 'workspace-state', id: 9 });
    const reply = await client.next((f) => f.id === 9, 1_000);

    assert.ok(reply, '超时后必须回一帧，而不是一直沉默');
    assert.equal(reply.t, 'error');
    assert.equal(reply.code, 'workspace-state-timeout');
    assert.match(reply.message, /baseline/, '错误信息要说清卡在哪一步');
    assert.ok(Date.now() - started < 1_000);
    assert.equal(returnCalls, 1, '超时路径也要关流');
  } finally {
    client.close();
    await server.close();
  }
});

test('workspace-state：首帧不是 baseline 时报坏帧', async () => {
  let returnCalls = 0;
  const gateway = {
    invoke: async () => ({}),
    stream() {
      return {
        next() {
          return Promise.resolve({
            done: false,
            value: { type: 'archived', archivedSessionIds: ['s1'] },
          });
        },
        return() {
          returnCalls += 1;
          return Promise.resolve({ done: true });
        },
      };
    },
  };
  const connection = { createPeer: () => ({}) };
  const { server, client } = await makeServer({ gateway, connection });
  try {
    client.write({ t: 'workspace-state', id: 11 });
    const reply = await client.next((f) => f.id === 11);
    assert.equal(reply.t, 'error');
    assert.equal(reply.code, 'workspace-state-bad-frame');
    assert.equal(returnCalls, 1);
  } finally {
    client.close();
    await server.close();
  }
});

test('workspace-state：没有 gateway 时明确返回不支持，不假装成功', async () => {
  const { server, client } = await makeServer({});
  try {
    client.write({ t: 'workspace-state', id: 13 });
    const reply = await client.next((f) => f.id === 13);
    assert.equal(reply.t, 'error');
    assert.equal(reply.code, 'workspace-state-unsupported');
  } finally {
    client.close();
    await server.close();
  }
});
