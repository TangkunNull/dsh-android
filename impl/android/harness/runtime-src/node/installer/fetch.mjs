// 网络这一层：一个 GET、一条完整性校验。
//
// ── 为什么不用全局 fetch ────────────────────────────────────────────────────
// 设备上的 node 是 nodejs-mobile 编出来的 libnode。全局 fetch 依赖内置的
// undici，而那条链在嵌入式构建里是否被裁剪、行为是否与桌面一致，都不由本仓
// 决定（这一行代码要在没有调试器的进程里跑）。`node:https` 是核心模块里最老的
// 那一层，两个平台上是同一份实现 —— 装插件这条路上，少一个不确定来源比少写
// 30 行重要。
//
// ── 为什么自己跟重定向 ──────────────────────────────────────────────────────
// npmmirror 的 tarball 经常 302 到 CDN。不跟重定向的后果不是「报错」，而是
// 「下载到一段 HTML 然后 integrity 校验失败」—— 一个能看懂但方向错的错误。

import http from 'node:http';
import https from 'node:https';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

import { InstallerError } from './spec.mjs';

/** tarball 的大小上限。手机上是 64 MB：再大就不是「装一个插件」了。 */
export const MAX_TARBALL_BYTES = 64 * 1024 * 1024;

/** 重定向上限。registry 到 CDN 一般一跳，5 跳足够且能挡住环。 */
const MAX_REDIRECTS = 5;

/** 这些 errno 一律是「网络」：界面上的建议都是「检查网络后重试」。 */
const NETWORK_CODES = new Set([
  'ENOTFOUND', 'EAI_AGAIN', 'ECONNRESET', 'ECONNREFUSED', 'ETIMEDOUT',
  'EHOSTUNREACH', 'ENETUNREACH', 'EPIPE', 'ECONNABORTED', 'ERR_SOCKET_TIMEOUT',
]);

/**
 * 一次 HTTP GET，返回完整 body。
 *
 * 只支持 http/https，不跟随 30x 之外的语义；body 超过 `maxBytes` 立刻断开，
 * 而不是先收完再判断 —— 手机上「先收 500 MB 再说太大」就是一次 OOM。
 *
 * @param {string} url 绝对 URL
 * @param {object} [options]
 * @param {number} [options.timeoutMs] 整条请求的硬超时（连接 + 传输）
 * @param {number} [options.maxBytes] body 上限
 * @param {Record<string,string>} [options.headers]
 * @param {AbortSignal} [options.signal] 取消信号；取消时销毁在途 socket
 * @returns {Promise<{buffer: Buffer, headers: Record<string,string|string[]|undefined>, url: string}>}
 * @throws {InstallerError} `network` / `too-large` / `not-found`
 */
export function httpGet(url, { timeoutMs = 60_000, maxBytes = MAX_TARBALL_BYTES, headers = {}, signal } = {}) {
  return requestOnce(url, { timeoutMs, maxBytes, headers, signal }, 0);
}

/**
 * @param {string} url
 * @param {{timeoutMs: number, maxBytes: number, headers: Record<string,string>}} options
 * @param {number} hop 已经跟了几跳
 */
function requestOnce(url, options, hop) {
  return new Promise((rawResolve, rawReject) => {
    // 一次请求只结算一次：超时、超限、socket 错误常常前后脚都到。
    let stopped = false;
    let req = null;
    const abort = () => {
      if (stopped) return;
      stopped = true;
      req?.destroy();
      reject(new InstallerError('network', `已取消下载：${url}`, { aborted: true }));
    };
    const cleanup = () => options.signal?.removeEventListener('abort', abort);
    const resolve = (v) => { cleanup(); rawResolve(v); };
    const reject = (e) => { cleanup(); rawReject(e); };
    if (options.signal?.aborted) {
      reject(new InstallerError('network', `已取消下载：${url}`, { aborted: true }));
      return;
    }
    let parsed;
    try {
      parsed = new URL(url);
    } catch {
      reject(new InstallerError('network', `安装源地址不合法：${url}`));
      return;
    }
    if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
      reject(new InstallerError('network', `只支持 http(s) 安装源：${url}`));
      return;
    }

    const client = parsed.protocol === 'https:' ? https : http;
    req = client.request(parsed, {
      method: 'GET',
      headers: {
        // 不要 Accept-Encoding: gzip —— 那样还要处理解压，而 JSON 与 tarball
        // 本身都不大。少一条解码路径就少一种「body 看起来是乱码」的 bug。
        'accept-encoding': 'identity',
        'user-agent': 'dsh-android-installer/1',
        ...options.headers,
      },
    }, (res) => {
      const status = res.statusCode ?? 0;
      const location = res.headers.location;

      if (status >= 300 && status < 400 && typeof location === 'string') {
        res.resume(); // 丢掉这一跳的 body，否则 socket 不释放
        if (hop >= MAX_REDIRECTS) {
          reject(new InstallerError('network', `重定向次数过多：${url}`));
          return;
        }
        let next;
        try {
          next = new URL(location, parsed).href;
        } catch {
          reject(new InstallerError('network', `重定向地址不合法：${location}`));
          return;
        }
        requestOnce(next, options, hop + 1).then(resolve, reject);
        return;
      }

      if (status === 404) {
        res.resume();
        reject(new InstallerError('not-found', `安装源上找不到这个包：${url}`, { status }));
        return;
      }
      if (status < 200 || status >= 300) {
        res.resume();
        const err = new InstallerError('network', `安装源返回 HTTP ${status}：${url}`, { status });
        reject(err);
        return;
      }

      const declared = Number(res.headers['content-length'] ?? 0);
      if (Number.isFinite(declared) && declared > options.maxBytes) {
        res.destroy();
        reject(tooLarge(declared, options.maxBytes));
        return;
      }

      const chunks = [];
      let total = 0;
      res.on('data', (chunk) => {
        if (stopped) return;
        total += chunk.length;
        if (total > options.maxBytes) {
          // destroy 之后还会来一个 error/close，stopped 挡住二次结算。
          stopped = true;
          res.destroy();
          reject(tooLarge(total, options.maxBytes));
          return;
        }
        chunks.push(chunk);
      });
      res.on('end', () => {
        if (stopped) return;
        resolve({ buffer: Buffer.concat(chunks), headers: res.headers, url });
      });
      res.on('error', (e) => {
        if (stopped) return;
        reject(networkError(e, url));
      });
    });

    req.setTimeout(options.timeoutMs, () => {
      if (stopped) return;
      stopped = true;
      req.destroy();
      reject(new InstallerError('network', `连接安装源超时（${Math.round(options.timeoutMs / 1000)} 秒）：${url}`));
    });
    req.on('error', (e) => {
      if (stopped) return;
      reject(networkError(e, url));
    });
    options.signal?.addEventListener('abort', abort, { once: true });
    req.end();
  });
}

/** @param {number} got @param {number} limit */
function tooLarge(got, limit) {
  return new InstallerError(
    'too-large',
    `包体积超过上限（${(got / 1048576).toFixed(1)} MB > ${(limit / 1048576).toFixed(0)} MB），已中止下载`,
    { bytes: got, limit },
  );
}

/** 把任意 socket/DNS 错误折成一条 `network`。 */
function networkError(error, url) {
  const code = typeof error?.code === 'string' ? error.code : '';
  const reason = NETWORK_CODES.has(code) ? `（${code}）` : '';
  return new InstallerError('network', `无法连接安装源${reason}：${url}`, { cause: error, errno: code });
}

/**
 * 解析 SRI 字符串（`sha512-<base64>`，可能有多条空格分隔），取最强的一条。
 *
 * @param {string} integrity
 * @returns {{algorithm: string, digest: string}|null}
 */
function strongestSri(integrity) {
  const rank = { sha512: 3, sha384: 2, sha256: 1 };
  let best = null;
  for (const token of String(integrity).trim().split(/\s+/)) {
    const dash = token.indexOf('-');
    if (dash <= 0) continue;
    const algorithm = token.slice(0, dash).toLowerCase();
    const digest = token.slice(dash + 1);
    if (!(algorithm in rank) || digest.length === 0) continue;
    if (!best || rank[algorithm] > rank[best.algorithm]) best = { algorithm, digest };
  }
  return best;
}

/**
 * 校验下载到的 tarball。
 *
 * 顺序：`dist.integrity`（sha512/384/256）优先；没有时退回 `dist.shasum`（sha1）
 * 并标记 `weak: true` —— sha1 已经不是抗碰撞的，但它至少能发现「下到一半」。
 * 两者都没有时**拒绝安装**：宁可装不上，也不要装一个没人能证明来源的包。
 *
 * @param {Buffer} buffer 下载到的字节
 * @param {{integrity?: string, shasum?: string}} dist registry 的 dist 字段
 * @returns {{algorithm: string, weak: boolean}}
 * @throws {InstallerError} `integrity`
 */
export function verifyIntegrity(buffer, dist) {
  const declared = typeof dist?.integrity === 'string' ? dist.integrity : '';
  const sri = strongestSri(declared);
  if (sri) {
    const got = createHash(sri.algorithm).update(buffer).digest('base64');
    if (got !== sri.digest) {
      throw new InstallerError(
        'integrity',
        '下载的包校验失败（内容与安装源声明的不一致），可能被篡改或下载不完整',
        { algorithm: sri.algorithm, expected: sri.digest, actual: got },
      );
    }
    return { algorithm: sri.algorithm, weak: false };
  }

  const shasum = typeof dist?.shasum === 'string' ? dist.shasum.trim().toLowerCase() : '';
  if (shasum.length > 0) {
    const got = createHash('sha1').update(buffer).digest('hex');
    if (got !== shasum) {
      throw new InstallerError(
        'integrity',
        '下载的包校验失败（sha1 与安装源声明的不一致），可能被篡改或下载不完整',
        { algorithm: 'sha1', expected: shasum, actual: got },
      );
    }
    return { algorithm: 'sha1', weak: true };
  }

  throw new InstallerError('integrity', '安装源没有提供任何校验值，拒绝安装无法验证的包');
}

/**
 * 下载并校验一个包的 tarball。
 *
 * @param {{tarball?: string, integrity?: string, shasum?: string}} dist packument 里的 dist
 * @param {object} [options]
 * @param {number} [options.timeoutMs]
 * @param {number} [options.maxBytes]
 * @returns {Promise<{buffer: Buffer, integrity: {algorithm: string, weak: boolean}, url: string}>}
 */
export async function downloadTarball(dist, { timeoutMs = 60_000, maxBytes = MAX_TARBALL_BYTES, signal } = {}) {
  const url = typeof dist?.tarball === 'string' ? dist.tarball : '';
  if (url.length === 0) {
    throw new InstallerError('bad-tarball', '安装源没有给出 tarball 地址');
  }
  const { buffer } = await httpGet(url, { timeoutMs, maxBytes, headers: { accept: 'application/octet-stream' }, signal });
  const integrity = verifyIntegrity(buffer, dist);
  return { buffer, integrity, url };
}

/**
 * 流式 HTTP GET → 落盘。tarball 可能几十 MB，不进内存。
 *
 * 与 [httpGet] 同一套重定向、超时、限长、AbortSignal 语义；完整性校验由
 * [verifyIntegrityFile] 对落盘文件流式计算，避免「下载 + gunzip + tar」三段
 * 同时驻留内存造成移动进程 OOM。
 *
 * @param {string} url
 * @param {string} dest 目标文件路径
 * @param {object} [options]
 * @returns {Promise<{bytes: number, headers: Record<string,any>, url: string}>}
 */
export function httpGetToFile(url, dest, {
  timeoutMs = 60_000, maxBytes = MAX_TARBALL_BYTES, headers = {}, signal,
} = {}) {
  return streamOnce(url, dest, { timeoutMs, maxBytes, headers, signal }, 0);
}

function streamOnce(url, dest, options, hop) {
  return new Promise((rawResolve, rawReject) => {
    let stopped = false;
    let req = null;
    let out = null;
    const cleanup = () => options.signal?.removeEventListener('abort', abort);
    const resolve = (v) => { cleanup(); rawResolve(v); };
    const reject = (e) => {
      cleanup();
      if (out) { out.destroy(); out = null; }
      try { fs.unlinkSync(dest); } catch { /* 文件可能还没创建 */ }
      rawReject(e);
    };
    const abort = () => {
      if (stopped) return;
      stopped = true;
      req?.destroy();
      reject(new InstallerError('network', `已取消下载：${url}`, { aborted: true }));
    };
    if (options.signal?.aborted) {
      reject(new InstallerError('network', `已取消下载：${url}`, { aborted: true }));
      return;
    }
    let parsed;
    try { parsed = new URL(url); }
    catch { reject(new InstallerError('network', `安装源地址不合法：${url}`)); return; }
    if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
      reject(new InstallerError('network', `只支持 http(s) 安装源：${url}`));
      return;
    }
    const client = parsed.protocol === 'https:' ? https : http;
    req = client.request(parsed, {
      method: 'GET',
      headers: {
        'accept-encoding': 'identity',
        'user-agent': 'dsh-android-installer/1',
        ...options.headers,
      },
    }, (res) => {
      const status = res.statusCode ?? 0;
      const location = res.headers.location;
      if (status >= 300 && status < 400 && typeof location === 'string') {
        res.resume();
        if (hop >= MAX_REDIRECTS) { reject(new InstallerError('network', `重定向次数过多：${url}`)); return; }
        let next;
        try { next = new URL(location, parsed).href; }
        catch { reject(new InstallerError('network', `重定向地址不合法：${location}`)); return; }
        streamOnce(next, dest, options, hop + 1).then(resolve, reject);
        return;
      }
      if (status === 404) {
        res.resume();
        reject(new InstallerError('not-found', `安装源上找不到这个包：${url}`, { status }));
        return;
      }
      if (status < 200 || status >= 300) {
        res.resume();
        reject(new InstallerError('network', `安装源返回 HTTP ${status}：${url}`, { status }));
        return;
      }
      const declared = Number(res.headers['content-length'] ?? 0);
      if (Number.isFinite(declared) && declared > options.maxBytes) {
        res.destroy();
        reject(tooLarge(declared, options.maxBytes));
        return;
      }
      fs.mkdirSync(path.dirname(dest), { recursive: true });
      out = fs.createWriteStream(dest, { mode: 0o644 });
      let bytes = 0;
      res.on('data', (chunk) => {
        if (stopped) return;
        bytes += chunk.length;
        if (bytes > options.maxBytes) {
          stopped = true;
          res.destroy();
          reject(tooLarge(bytes, options.maxBytes));
          return;
        }
        if (!out.write(chunk)) res.pause();
      });
      out.on('drain', () => { if (!stopped) res.resume(); });
      res.on('end', () => {
        if (stopped) return;
        stopped = true;
        out.end(() => { resolve({ bytes, headers: res.headers, url }); });
      });
      res.on('error', (e) => { if (!stopped) { stopped = true; reject(networkError(e, url)); } });
      out.on('error', (e) => { if (!stopped) { stopped = true; reject(networkError(e, url)); } });
    });
    req.setTimeout(options.timeoutMs, () => {
      if (stopped) return;
      stopped = true;
      req.destroy();
      reject(new InstallerError('network', `连接安装源超时（${Math.round(options.timeoutMs / 1000)} 秒）：${url}`));
    });
    req.on('error', (e) => { if (!stopped) { stopped = true; reject(networkError(e, url)); } });
    options.signal?.addEventListener('abort', abort, { once: true });
    req.end();
  });
}

/** 对落盘 tarball 流式校验 SRI / shasum，口径与 [verifyIntegrity] 完全一致。 */
export async function verifyIntegrityFile(filePath, dist) {
  const declared = typeof dist?.integrity === 'string' ? dist.integrity : '';
  const sri = strongestSri(declared);
  let algorithm = 'sha1';
  let expected = '';
  let weak = true;
  if (sri) {
    algorithm = sri.algorithm;
    expected = sri.digest;
    weak = false;
  } else {
    const shasum = typeof dist?.shasum === 'string' ? dist.shasum.trim().toLowerCase() : '';
    if (shasum.length === 0) {
      throw new InstallerError('integrity', '安装源没有提供任何校验值，拒绝安装无法验证的包');
    }
    expected = shasum;
  }
  const hash = createHash(algorithm);
  await new Promise((resolve, reject) => {
    const input = fs.createReadStream(filePath);
    input.on('data', (chunk) => hash.update(chunk));
    input.on('end', resolve);
    input.on('error', reject);
  });
  const got = weak ? hash.digest('hex') : hash.digest('base64');
  if (got !== expected) {
    throw new InstallerError(
      'integrity',
      `下载的包校验失败（${algorithm} 与安装源声明的不一致），可能被篡改或下载不完整`,
      { algorithm, expected, actual: got },
    );
  }
  return { algorithm, weak };
}
