// 从 npm 镜像下载目标版本的完整内核依赖树，铺成 pack-core 可消费的 node_modules。
//
// 与插件安装器（impl/src/installer/install.mjs）同源的 hoist/nest 布局 + SRI 校验，
// 但针对「400+ 包完整内核」做了 5 处确定性改造：
//   1. 根集合来自 compat.json 对应版本的 runtime-manifest.json（不是用户 spec）；
//   2. MAX_PACKAGES 200→1000、MAX_DEPTH 24→32；
//   3. dependencies + peerDependencies + optionalDependencies 全部入队；
//   4. tarball 流式落 staging/tarballs，gunzip+untar 流式写 staging/modules；
//   5. 一律不执行生命周期脚本，除 4 个已实测放行包外其余带脚本/gypfile 直接拒绝。
//
// 全程零 execve / 零 npm / 零 pnpm，AbortSignal 可取消。

import fs from 'node:fs';
import path from 'node:path';

import { loadSemver, packumentUrl, registryBase } from '../installer/registry.mjs';
import { httpGet, httpGetToFile, verifyIntegrityFile } from '../installer/fetch.mjs';
import { nodeModulesDirs } from '../installer/install.mjs';
import { streamExtractTgz } from '../installer/untar.mjs';
import { InstallerError } from '../installer/spec.mjs';

export const MAX_PACKAGES = 1000;
export const MAX_DEPTH = 32;
export const PACKUMENT_TIMEOUT_MS = 30_000;
export const TARBALL_TIMEOUT_MS = 120_000;
export const PACKUMENT_MAX_BYTES = 30 * 1024 * 1024;
export const TARBALL_MAX_BYTES = 128 * 1024 * 1024;

/** 已实测 0.2/0.3 闭包里带脚本且无需在设备上执行的 4 个包。 */
export const ALLOWED_SCRIPTS = new Set([
  '@deepseek-ai/dsh-subprocess-local',
  'koffi',
  'node-pty',
  'protobufjs',
]);
export const LIFECYCLE_SCRIPTS = ['preinstall', 'install', 'postinstall'];

function satisfies(version, range, semver) {
  if (!range || range === '*' || range === 'latest') return true;
  try {
    return semver.satisfies(version, range, { includePrerelease: true });
  } catch {
    return false;
  }
}

/** 在可见链上找第一个满足范围的已布局实例（复用 install.mjs 的 nodeModulesDirs）。 */
function findVisible(layout, name, range, fromRel, semver) {
  for (const nmDir of nodeModulesDirs(fromRel)) {
    const hit = layout.get(`${nmDir}/${name}`);
    if (hit && satisfies(hit.version, range, semver)) return hit;
  }
  return null;
}

/** npm hoist 语义：沿可见链向上找最浅的空位，冲突时落到最近一层祖先的 node_modules。 */
function chooseSlot(layout, name, version, fromRel) {
  const dirs = nodeModulesDirs(fromRel);
  for (const nmDir of [...dirs].reverse()) {
    const slot = `${nmDir}/${name}`;
    const taken = layout.get(slot);
    if (!taken || taken.version === version) return slot;
  }
  throw new InstallerError('dependency-cycle', `${name}@${version} 找不到落点（嵌套超过 ${MAX_DEPTH} 层）`);
}

/** 从 packument 选版本；pinnedVersions 优先，保证 client 半边与构建机逐字节同源。 */
export function pickVersion(doc, range, name, semver, pinnedVersions = {}, forcedVersion = null) {
  if (forcedVersion && doc.versions?.[forcedVersion]) return forcedVersion;
  const pinned = pinnedVersions[name];
  // pin 只在满足当前依赖范围时生效；否则退回 semver 解析（例如 ms@2.0.0 不能满足 ^2.1.3）。
  if (pinned && doc.versions?.[pinned] && satisfies(pinned, range, semver)) return pinned;
  const tag = typeof range === 'string' ? doc['dist-tags']?.[range] : null;
  if (tag && doc.versions?.[tag]) return tag;
  const versions = Object.keys(doc.versions ?? {});
  if (versions.length === 0) throw new InstallerError('not-found', `安装源上 ${name} 没有任何版本`);
  const exact = semver.valid(range);
  if (exact && doc.versions?.[exact]) return exact;
  const max = semver.maxSatisfying(versions, range || '*', { includePrerelease: true });
  if (max) return max;
  if (doc['dist-tags']?.latest && doc.versions?.[doc['dist-tags'].latest]) return doc['dist-tags'].latest;
  throw new InstallerError('not-found', `找不到满足 ${name}@${range} 的版本`);
}

/** 并发执行有界任务，结果按输入顺序返回；任一失败立即中止其余（signal 取消）。 */
async function mapLimit(items, limit, worker, signal) {
  const results = new Array(items.length);
  let next = 0;
  const run = async () => {
    while (next < items.length) {
      if (signal?.aborted) throw new InstallerError('network', '已取消安装', { aborted: true });
      const i = next++;
      results[i] = await worker(items[i], i);
    }
  };
  await Promise.all(Array.from({ length: Math.min(limit, items.length) }, run));
  return results;
}

/**
 * 拉取目标版本的完整依赖树并流式铺到 `stagingDir/modules`。
 *
 * @param {object} opts
 * @param {string} opts.version 目标 dsh 版本（仅用于日志/进度）
 * @param {string} opts.registry 选定镜像 base URL
 * @param {string} opts.stagingDir 暂存根目录
 * @param {object} opts.manifest runtime-manifest.json（roots.live/expression/bundles/entryPackages）
 * @param {string[]} [opts.clientRoots] client 半边根包
 * @param {Record<string,string>} [opts.pinnedVersions] 精确版本钉死表
 * @param {Record<string,Record<string,string>>} [opts.nestedPinned] 按父包路径指定的嵌套版本覆盖
 * @param {AbortSignal} [opts.signal]
 * @param {(evt: object) => void} [opts.onProgress]
 * @param {(warning: object) => void} [opts.onWarning]
 * @param {number} [opts.concurrency]
 * @returns {Promise<{modulesDir: string, packages: Array<object>, warnings: Array<object>, tarballs: number}>}
 */
export async function installKernelTree({
  version,
  registry,
  stagingDir,
  manifest,
  clientRoots = [],
  pinnedVersions = {},
  nestedPinned = {},
  signal,
  onProgress = () => {},
  onWarning = () => {},
  concurrency = 12,
  targetOs = 'android',
  targetCpu = 'arm64',
}) {
  const semver = loadSemver();
  const base = registryBase(registry);
  const modulesDir = path.join(stagingDir, 'modules');
  const tarballsDir = path.join(stagingDir, 'tarballs');
  fs.mkdirSync(modulesDir, { recursive: true });
  fs.mkdirSync(tarballsDir, { recursive: true });

  // compat.json 里按可读包名记（如 compression），布局里 fromRel 带 node_modules/ 前缀。
  const nestedPins = Object.fromEntries(
    Object.entries(nestedPinned).map(([k, v]) => [k.startsWith('node_modules/') ? k : `node_modules/${k}`, v]),
  );
  const vendored = new Set(manifest.roots.vendored ?? []);
  const shallow = new Set(manifest.roots.entryPackages ?? []);
  const roots = [
    ...(manifest.roots.live ?? []).map((name) => ({ name, soft: false })),
    ...(manifest.roots.expression ?? []).map((name) => ({ name, soft: false })),
    ...(manifest.roots.bundles ?? []).map((name) => ({ name, soft: false })),
    ...(manifest.roots.entryPackages ?? []).map((name) => ({ name, soft: false })),
    // client 半边与 pack-core.resolveClientClosure 一致用 soft：少数仅存在于本地
    // 工作区的依赖（如 @deepseek-ai/dsh-compact）上游镜像根本没发版，缺失不中止。
    ...clientRoots.map((name) => ({ name, soft: true })),
  ].filter((item) => !vendored.has(item.name));

  const packuments = new Map();
  const getPackument = async (name) => {
    if (packuments.has(name)) return packuments.get(name);
    const url = packumentUrl(name, base);
    const { buffer } = await httpGet(url, {
      timeoutMs: PACKUMENT_TIMEOUT_MS,
      maxBytes: PACKUMENT_MAX_BYTES,
      headers: { accept: 'application/vnd.npm.install-v1+json, application/json' },
      signal,
    });
    const doc = JSON.parse(buffer.toString('utf8'));
    packuments.set(name, doc);
    return doc;
  };

  const layout = new Map();
  const warnings = [];
  const warn = (code, message, extra = {}) => {
    const w = { code, message, ...extra };
    warnings.push(w);
    onWarning(w);
  };
  const seenEdges = new Set();
  let queue = roots.map(({ name, soft }) => ({
    name, range: '*', fromRel: '', depth: 0, optional: false, soft, chain: [],
  }));

  for (let level = 0; queue.length > 0; level += 1) {
    if (signal?.aborted) throw new InstallerError('network', '已取消安装', { aborted: true });
    const batch = [];
    for (const item of queue) {
      const forced = nestedPins[item.fromRel]?.[item.name] ?? null;
      const key = `${item.fromRel}|${item.name}|${item.range}|${forced ?? ''}`;
      if (seenEdges.has(key)) continue;
      seenEdges.add(key);
      if (!forced && findVisible(layout, item.name, item.range, item.fromRel, semver)) continue;
      batch.push({ ...item, forced });
    }
    if (batch.length === 0) break;

    const resolved = await mapLimit(batch, concurrency, async (item) => {
      let doc;
      let selected;
      try {
        doc = await getPackument(item.name);
        selected = pickVersion(doc, item.range, item.name, semver, pinnedVersions, item.forced);
      } catch (e) {
        if (item.soft && (e.code === 'not-found' || e.code === 'aborted')) {
          warn('soft-missing', `client 半边依赖 ${item.name} 在镜像上不存在，已跳过：${e.message}`, {
            name: item.name,
          });
          return null;
        }
        throw e;
      }
      const meta = doc.versions?.[selected] ?? {};
      // npm 只装与当前平台匹配的可选依赖（sharp/libreoffice 等平台包）；
      // 按 Android arm64 过滤，避免把 linux-x64 的 100 MB 包拉进设备。
      if (item.optional) {
        const os = Array.isArray(meta.os) ? meta.os : (typeof meta.os === 'string' ? [meta.os] : null);
        const cpu = Array.isArray(meta.cpu) ? meta.cpu : (typeof meta.cpu === 'string' ? [meta.cpu] : null);
        if ((os && !os.includes(targetOs)) || (cpu && !cpu.includes(targetCpu))) {
          warn('optional-platform', `可选依赖 ${item.name}@${selected} 与 ${targetOs}/${targetCpu} 平台不匹配，已跳过`, {
            name: item.name, version: selected,
          });
          return null;
        }
      }
      if (item.chain.includes(`${item.name}@${selected}`)) {
        throw new InstallerError('dependency-cycle', `依赖成环：${[...item.chain, `${item.name}@${selected}`].join(' → ')}`);
      }
      if (item.depth > MAX_DEPTH) {
        throw new InstallerError('dependency-cycle', `依赖深度超过 ${MAX_DEPTH}：${item.name}@${selected}`);
      }
      const scripts = meta.scripts ?? {};
      const hasLifecycle = LIFECYCLE_SCRIPTS.some((s) => typeof scripts[s] === 'string' && scripts[s].length > 0);
      if ((hasLifecycle || meta.gypfile === true) && !ALLOWED_SCRIPTS.has(item.name)) {
        throw new InstallerError(
          'lifecycle-script',
          `包 ${item.name}@${selected} 含安装脚本或 gypfile，设备上禁止执行，已中止`,
          { name: item.name, version: selected },
        );
      }
      return { ...item, version: selected, meta };
    }, signal);

    const present = resolved.filter((x) => x !== null);
    present.sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0)
      || (a.fromRel < b.fromRel ? -1 : a.fromRel > b.fromRel ? 1 : 0));
    const next = [];
    for (const item of present) {
      if (!item.forced && findVisible(layout, item.name, item.range, item.fromRel, semver)) continue;
      const rel = item.forced
        ? `${item.fromRel}/node_modules/${item.name}`
        : chooseSlot(layout, item.name, item.version, item.fromRel);
      if (layout.size >= MAX_PACKAGES) {
        throw new InstallerError('too-large', `内核依赖树超过 ${MAX_PACKAGES} 个包，已中止`);
      }
      const placed = {
        name: item.name,
        version: item.version,
        path: rel,
        dist: item.meta.dist ?? {},
        optional: item.optional,
      };
      layout.set(rel, placed);
      const chain = [...item.chain, `${item.name}@${item.version}`];
      // 与 pack-core.resolveClosure 一致：`entryPackages` 只取包自身，不递归它
      // 声明的 90 个 CLI/浏览器 UI 依赖（那些在 client 半边里，不能带进宿主闭包）。
      if (shallow.has(item.name)) continue;
      // npm 不安装 peerDependenciesMeta[name].optional 的 peer（如 ws 的 bufferutil），
      // 也不把 dependenciesMeta[name].optional 当必需依赖；否则会把原生编译包带进设备。
      const depMeta = item.meta.dependenciesMeta ?? {};
      const peerMeta = item.meta.peerDependenciesMeta ?? {};
      const optDeps = item.meta.optionalDependencies ?? {};
      const deps = [
        ...Object.entries(item.meta.dependencies ?? {})
          // npmmirror 的 abbreviated metadata 会把 optionalDependencies 同时抄进
          // dependencies；npm 语义是 optionalDependencies 覆盖 dependencies。
          .filter(([name]) => !(name in optDeps) && depMeta[name]?.optional !== true)
          .map(([name, range]) => ({ name, range, optional: false })),
        ...Object.entries(item.meta.peerDependencies ?? {})
          .filter(([name]) => peerMeta[name]?.optional !== true)
          .map(([name, range]) => ({ name, range, optional: false })),
        ...Object.entries(optDeps)
          .map(([name, range]) => ({ name, range, optional: true })),
      ];
      for (const dep of deps) {
        next.push({
          ...dep,
          fromRel: rel,
          depth: item.depth + 1,
          optional: item.optional || dep.optional,
          soft: item.soft,
          chain,
        });
      }
    }
    onProgress({ phase: 'resolve', level, packages: layout.size, total: batch.length });
    queue = next;
  }

  const ordered = [...layout.values()].sort((a, b) => (a.path < b.path ? -1 : a.path > b.path ? 1 : 0));
  let done = 0;
  await mapLimit(ordered, concurrency, async (pkg) => {
    if (signal?.aborted) throw new InstallerError('network', '已取消安装', { aborted: true });
    const safe = `${pkg.name.replace(/[\/@]/g, '_')}@${pkg.version}`;
    const tgz = path.join(tarballsDir, `${safe}.tgz`);
    try {
      const url = pkg.dist.tarball;
      if (!url) throw new InstallerError('bad-tarball', `${pkg.name}@${pkg.version} 没有 tarball 地址`);
      await httpGetToFile(url, tgz, {
        timeoutMs: TARBALL_TIMEOUT_MS,
        maxBytes: TARBALL_MAX_BYTES,
        signal,
      });
      try {
        await verifyIntegrityFile(tgz, pkg.dist);
      } catch (e) {
        throw new InstallerError('integrity', `${pkg.name}@${pkg.version} 校验失败：${e.message}`, {
          name: pkg.name, version: pkg.version, integrity: e.details,
        });
      }
      const dest = path.join(modulesDir, pkg.path);
      fs.mkdirSync(dest, { recursive: true });
      await streamExtractTgz(tgz, dest, { signal });
      // 落盘后再查一次 package.json，防止 abbreviated metadata 漏报脚本。
      const localPkg = JSON.parse(fs.readFileSync(path.join(dest, 'package.json'), 'utf8'));
      const localScripts = localPkg.scripts ?? {};
      if (LIFECYCLE_SCRIPTS.some((s) => typeof localScripts[s] === 'string') && !ALLOWED_SCRIPTS.has(pkg.name)) {
        throw new InstallerError('lifecycle-script', `包 ${pkg.name}@${pkg.version} 含安装脚本，已中止`);
      }
      if (fs.existsSync(path.join(dest, 'binding.gyp')) && !ALLOWED_SCRIPTS.has(pkg.name)) {
        throw new InstallerError('lifecycle-script', `包 ${pkg.name}@${pkg.version} 含 binding.gyp，已中止`);
      }
    } catch (e) {
      if (pkg.optional) {
        warn('optional-failed', `可选依赖 ${pkg.name}@${pkg.version} 跳过（平台不匹配或下载失败）：${e.message}`, {
          name: pkg.name, version: pkg.version,
        });
        return;
      }
      throw e;
    } finally {
      done += 1;
      if (done % 25 === 0 || done === ordered.length) {
        onProgress({ phase: 'download', done, total: ordered.length, version });
      }
    }
  }, signal);

  return {
    // pack-core.resolveClosure 以 dirname(modulesDir) 为解析起点，故必须返回
    // .../node_modules 本身，而不是它的父目录；与 --modules /tmp/dshcli-030/node_modules 同形。
    modulesDir: path.join(modulesDir, 'node_modules'),
    packages: ordered.filter((p) => fs.existsSync(path.join(modulesDir, p.path, 'package.json'))),
    warnings,
    tarballs: done,
  };
}
