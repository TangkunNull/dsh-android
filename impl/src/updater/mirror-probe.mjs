// 并行探测 npm 镜像，给「选源」提供真实延迟、可用性与版本列表。
//
// 只用 node:https（经 installer/fetch.mjs 的 httpGet），不依赖全局 fetch/undici：
// 设备上的 libnode 可能裁掉 undici，而 node:https 在构建机与设备上同一实现。
// 单镜像 4 s 超时，AbortSignal 可取消；abbreviated metadata 让一次探测只拉几十 KB。

import { httpGet } from '../installer/fetch.mjs';

export const PROBE_TIMEOUT_MS = 4_000;
export const PROBE_PATH = '/@deepseek-ai%2fdsh';
export const PROBE_ACCEPT = 'application/vnd.npm.install-v1+json, application/json';

export const DEFAULT_MIRRORS = Object.freeze([
  { id: 'npmjs', name: 'npm 官方', url: 'https://registry.npmjs.org/' },
  { id: 'npmmirror', name: '阿里云 npm 镜像', url: 'https://registry.npmmirror.com/' },
  { id: 'tencent', name: '腾讯云', url: 'https://mirrors.cloud.tencent.com/npm/' },
  { id: 'huawei', name: '华为云', url: 'https://repo.huaweicloud.com/repository/npm/' },
]);

/**
 * 探测单个镜像。
 *
 * @param {{id: string, name: string, url: string}} mirror
 * @param {{timeoutMs?: number, signal?: AbortSignal}} [options]
 * @returns {Promise<{id: string, name: string, url: string, latencyMs: number, ok: boolean,
 *                    error?: string, versions: string[], distTags: Record<string,string>}>}
 */
export async function probeMirror(mirror, { timeoutMs = PROBE_TIMEOUT_MS, signal } = {}) {
  const base = mirror.url.endsWith('/') ? mirror.url : `${mirror.url}/`;
  const url = new URL(PROBE_PATH.replace(/^\//, ''), base).href;
  const t0 = Date.now();
  try {
    const { buffer } = await httpGet(url, {
      timeoutMs,
      maxBytes: 5 * 1024 * 1024,
      headers: { accept: PROBE_ACCEPT },
      signal,
    });
    const doc = JSON.parse(buffer.toString('utf8'));
    const versions = Array.isArray(doc.versions)
      ? Object.keys(doc.versions)
      : (doc.versions && typeof doc.versions === 'object' ? Object.keys(doc.versions) : []);
    const distTags = (doc['dist-tags'] && typeof doc['dist-tags'] === 'object')
      ? { ...doc['dist-tags'] } : {};
    return {
      id: mirror.id,
      name: mirror.name,
      url: base,
      latencyMs: Date.now() - t0,
      ok: true,
      versions,
      distTags,
    };
  } catch (e) {
    return {
      id: mirror.id,
      name: mirror.name,
      url: base,
      latencyMs: Date.now() - t0,
      ok: false,
      error: e?.message || String(e),
      versions: [],
      distTags: {},
    };
  }
}

/**
 * 并行探测多个源，返回与输入同序的结果。
 *
 * 单个源失败不影响其余源；AbortSignal 取消时所有在途请求立即销毁。
 * 返回的 `versions` / `distTags` 并集可用于构建版本列表，并在 `dist-tag`
 * 各源不一致时由调用方提示「镜像同步延迟」。
 */
export async function probeMirrors({
  mirrors = DEFAULT_MIRRORS,
  timeoutMs = PROBE_TIMEOUT_MS,
  signal,
} = {}) {
  return Promise.all(mirrors.map((m) => probeMirror(m, { timeoutMs, signal })));
}
