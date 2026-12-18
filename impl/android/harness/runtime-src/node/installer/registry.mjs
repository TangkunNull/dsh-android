// packument 取回与版本选择。
//
// ── registry 为什么默认 npmmirror ───────────────────────────────────────────
// 设备在国内、包也都是国内网络更快的镜像，而 dsh 自己的插件文档就把
// `https://registry.npmmirror.com` 写成默认源。可以用 `DSH_NPM_REGISTRY` 或
// 界面传进来的 `registry` 覆盖 —— 用户填的源永远优先，这是「我的网络我说了算」。
//
// ── 版本选择用 semver 而不是自己写比较器 ───────────────────────────────────
// `^0.3.1` / `1.2.x` / `>=2 <3` / 预发布版排序这些规则，自己写一定会漏。
// 运行时里本来就有 semver（dsh 自己的依赖，pack-runtime 断言它在 zip 里），
// 所以这里只负责**找到它**，找到之后全部交给它。

import { createRequire } from 'node:module';
import path from 'node:path';

import { InstallerError } from './spec.mjs';
import { httpGet } from './fetch.mjs';

/** 默认安装源。与 dsh 文档里的公共镜像一致。 */
export const DEFAULT_REGISTRY = 'https://registry.npmmirror.com';

/** 一次 packument 请求的超时。手机上 registry 慢起来真的会到几十秒。 */
export const PACKUMENT_TIMEOUT_MS = 60_000;

/** packument 的体量上限：个别包的元数据能到几 MB，20 MB 已经是异常。 */
const MAX_PACKUMENT_BYTES = 20 * 1024 * 1024;

const require = createRequire(import.meta.url);

/** 找到 semver 的 require 函数（进程内只找一次）。 */
let semverModule = null;

/**
 * 载入 semver。
 *
 * 解析顺序是有原因的：`DSH_SEMVER_PATH` 给非常规布局留一个口子（将来宿主把
 * runtime 解到别处、node_modules 不在上层目录里时不用改代码）；正常布局下
 * 裸名解析一定能命中 `<runtime>/node_modules/semver`。
 *
 * @returns {typeof import('semver')}
 * @throws {InstallerError} `semver-missing`
 */
export function loadSemver() {
  if (semverModule) return semverModule;
  const explicit = process.env.DSH_SEMVER_PATH;
  const candidates = [];
  if (typeof explicit === 'string' && explicit.length > 0) candidates.push(explicit);
  candidates.push('semver');
  const failures = [];
  for (const candidate of candidates) {
    try {
      // DSH_SEMVER_PATH 是路径，裸名走模块解析。
      const mod = candidate === 'semver'
        ? require(candidate)
        : require(path.isAbsolute(candidate) ? candidate : path.resolve(candidate));
      if (mod && typeof mod.maxSatisfying === 'function' && typeof mod.validRange === 'function') {
        semverModule = mod;
        return mod;
      }
      failures.push(`${candidate}: 缺少 maxSatisfying/validRange`);
    } catch (e) {
      failures.push(`${candidate}: ${e?.code || e?.message}`);
    }
  }
  throw new InstallerError(
    'semver-missing',
    `运行时里找不到 semver，无法解析版本范围（${failures.join('; ')}）`,
  );
}

/**
 * 规范化安装源地址：必须 http(s)，结尾补 `/`。
 *
 * @param {string} [explicit] 界面/用户指定的源
 * @returns {string}
 * @throws {InstallerError} `unsupported-spec`（地址不合法）
 */
export function registryBase(explicit) {
  const raw = (typeof explicit === 'string' && explicit.trim().length > 0)
    ? explicit.trim()
    : (process.env.DSH_NPM_REGISTRY || DEFAULT_REGISTRY);
  let url;
  try {
    url = new URL(raw);
  } catch {
    throw new InstallerError('unsupported-spec', `安装源不是合法的 URL：${raw}`);
  }
  if (url.protocol !== 'http:' && url.protocol !== 'https:') {
    throw new InstallerError('unsupported-spec', `安装源必须是 http(s) 地址：${raw}`);
  }
  if (!url.pathname.endsWith('/')) url.pathname += '/';
  // 丢掉 query/hash：它们会让 `registry/<name>` 拼出一个不存在的地址。
  url.search = '';
  url.hash = '';
  return url.href;
}

/**
 * packument 的 URL。scoped 包要把 `/` 编码成 `%2F`，否则有的镜像会当成两段路径。
 *
 * @param {string} name 包名
 * @param {string} base 规范化后的 registry
 */
export function packumentUrl(name, base) {
  const encoded = encodeURIComponent(name).replace(/^%40/i, '@');
  return new URL(encoded, base).href;
}

/**
 * 取一个包的 packument（全版本元数据）。
 *
 * @param {string} name 包名
 * @param {object} [options]
 * @param {string} [options.registry] 覆盖安装源
 * @param {number} [options.timeoutMs]
 * @returns {Promise<{packument: object, registry: string, url: string}>}
 * @throws {InstallerError} `not-found` / `network`
 */
export async function fetchPackument(name, { registry, timeoutMs = PACKUMENT_TIMEOUT_MS } = {}) {
  const base = registryBase(registry);
  const url = packumentUrl(name, base);
  // 404 在 fetch 层已经折成 not-found，其余网络错误也已经是 network —— 这里
  // 不再包一层 try，避免把「包不存在」重新标成「网络问题」。
  const body = await httpGet(url, {
    timeoutMs,
    maxBytes: MAX_PACKUMENT_BYTES,
    headers: { accept: 'application/vnd.npm.install-v1+json, application/json' },
  });
  let packument;
  try {
    packument = JSON.parse(body.buffer.toString('utf8'));
  } catch (e) {
    throw new InstallerError('network', `安装源返回的不是 JSON：${url}`, { cause: e });
  }
  if (!packument || typeof packument !== 'object' || !packument.versions || typeof packument.versions !== 'object') {
    throw new InstallerError('not-found', `安装源上没有这个包：${name}`, { url });
  }
  return { packument, registry: base, url };
}

/**
 * 按 range / dist-tag 选一个版本。
 *
 * 规则与 npm 一致，但只取「满足范围的最高版本」，不考虑 peer/engine：
 *   * range 命中 dist-tags（`latest` / `beta`）→ 那个 tag 指的版本；
 *   * 精确版本 → 该版本；
 *   * semver 范围 → `maxSatisfying`，默认排除预发布版；
 *   * 都不命中 → `no-matching-version`。
 *
 * @param {object} packument
 * @param {string} range
 * @param {object} [semver] 注入用（测试与 loadSemver 之外没有别的来源）
 * @returns {string}
 * @throws {InstallerError} `no-matching-version`
 */
export function selectVersion(packument, range, semver = loadSemver()) {
  const versions = Object.keys(packument.versions ?? {});
  const tags = packument['dist-tags'] ?? {};
  const wanted = typeof range === 'string' && range.length > 0 ? range : 'latest';

  if (Object.hasOwn(tags, wanted) && versions.includes(tags[wanted])) return tags[wanted];

  if (semver.valid(wanted) && versions.includes(wanted)) return wanted;

  const validRange = semver.validRange(wanted);
  if (validRange !== null) {
    const best = semver.maxSatisfying(versions, validRange);
    if (best !== null && best !== undefined) return best;
    // 只有预发布版满足时，npm 也只在范围本身提到预发布版时才接受它
    // （`^1.0.0-beta` 可以，`*` 不行）—— 否则 `*` 会悄悄装上一个 beta。
    const rangeHasPrerelease = /-[0-9A-Za-z]/.test(wanted);
    if (rangeHasPrerelease) {
      const withPre = semver.maxSatisfying(versions, validRange, { includePrerelease: true });
      if (withPre !== null && withPre !== undefined) return withPre;
    }
  }

  const latest = typeof tags.latest === 'string' ? `，最新版是 ${tags.latest}` : '';
  throw new InstallerError(
    'no-matching-version',
    `${packument.name ?? '这个包'} 没有满足 ${wanted} 的版本${latest}`,
    { name: packument.name, range: wanted, versions: versions.slice(-20) },
  );
}
