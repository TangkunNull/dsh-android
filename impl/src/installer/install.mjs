// 内置安装器：不依赖 pnpm 的一条安装路径。
//
// ── 它解决的问题 ────────────────────────────────────────────────────────────
// 设备上没有 pnpm（runtime.zip 里没有 node_modules/pnpm，也没有任何可执行的
// node），而 pnpm 又是 `pluginManager.installBundle` 唯一的实现。于是「装插件」
// 在手机上 100% 失败于 `pnpm-missing`。这里用**同一个 libnode 进程**里的纯 JS
// 走完 npm 安装的最小闭环：解析 spec → 取 packument → 选版本 → 下载 tarball →
// 校验 → 解包 → 落进 profile 的 node_modules。
//
// ── 为什么现在是「嵌套」而不是「扁平 + 拒绝冲突」────────────────────────────
// 扁平布局只允许一个版本出现在顶层，于是「插件 A 要 shared@1，插件 B 要
// shared@2」只能整体中止。现实里这种树很常见（两个插件各自钉了不同大版本的
// 同一个工具库），中止等于「装了 A 就装不了 B」—— 用户无法解决，只能卸掉一个。
//
// 改成 npm 的嵌套语义后，冲突不再是错误而是一种布局：
//   * 顶层空位优先（hoist）：能让所有人看到的版本放顶层，全树只有一份；
//   * 顶层被别的版本占着 → 装到**依赖方自己的** node_modules 下
//     （`node_modules/a/node_modules/b`），只有 a 的子树看得到；
//   * 查询顺序照 Node 的解析规则「由近及远」：从依赖方目录出发逐级向上找
//     `node_modules/<name>`，第一个满足范围的实例就复用（这就是「去重」：
//     同版本的实例只要在可见链上，一份就够）；
//   * **直接安装**（用户在装某个插件）永远替换顶层那份 —— 升级不是嵌套；
//   * 真正的环（A→B→A→B… 每层都换版本，谁也不满足谁）会一直往下嵌 —— 那是
//     无解的树，必须终止并说清楚，见 `MAX_DEPTH` / `assertNoCycle`。
//
// ── 为什么装完还要做一次「可解析性检查」───────────────────────────────────
// tarball 里 `main` 写错、`exports` 指向不存在的文件、或者解包丢了文件，都是
// 「装得上、加载就崩」的包：屏幕上只会看到某个插件渲染成空白，排查要一路翻到
// 节点的 MODULE_NOT_FOUND。所以落盘之后按 Node 自己的规则（`createRequire` 指向
// 该包的父 node_modules）解析一次入口；解析不出来就**整棵树回滚**并报
// `broken-package`。回滚范围是本次安装的所有包而不是单个包：半棵树与没装等价，
// 留下它只会让 profile 处于「pnpm 认为没装、Node 却能看到一半」的状态。
//
// ── 为什么一律不跑 lifecycle script ────────────────────────────────────────
// preinstall/install/postinstall 是任意代码执行，而且 node-gyp 那条链需要
// python + 编译器和可写的构建目录 —— 这台设备三个都没有（数据目录 noexec）。
// 「装到一半再失败」会让 profile 留下一个半成品包，所以策略是**在下载之前**
// 就看 manifest：有脚本或有 gypfile 直接拒绝，把包名和脚本名报给用户。
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';

import { InstallerError, parseSpec } from './spec.mjs';
import { fetchPackument, loadSemver, selectVersion } from './registry.mjs';
import { downloadTarball, MAX_TARBALL_BYTES } from './fetch.mjs';
import { extractTarGz, writeFailure } from './untar.mjs';

/** npm 的三个安装钩子。有任何一个非空就当原生构建处理。 */
export const LIFECYCLE_SCRIPTS = ['preinstall', 'install', 'postinstall'];

/** 一次安装最多收多少个**实例**（不是包名）。正常插件树是 0~10 个，200 已经是异常。 */
export const MAX_PACKAGES = 200;

/**
 * 嵌套层数上限。超过它只可能是「环 + 每层换版本」—— 那种树按 npm 规则会无限
 * 往下嵌（每层都有一个「可见链上都不满足」的版本），不可能装到稳定状态。
 * 正常插件的嵌套深度是 0~3，24 已经是异常值。
 */
export const MAX_DEPTH = 24;

/** tarball 的内存缓存上限：同一个 name@version 在树里出现多次时不必重复下载。 */
const TARBALL_CACHE_BYTES = 32 * 1024 * 1024;

/**
 * 安装布局：**相对 profileDir** 的路径 → 已放置的实例。
 *
 * 路径一律用 `/` 分隔（跨平台比较与报告输出都靠它），真正的文件操作再转成
 * 平台分隔符。顶层实例的路径是 `node_modules/<name>`，嵌套的是
 * `node_modules/<parent>/node_modules/<name>`。
 */
class InstallLayout {
  constructor() {
    /** @type {Map<string, object>} */
    this.slots = new Map();
  }

  get(rel) {
    return this.slots.get(rel) ?? null;
  }

  has(rel) {
    return this.slots.has(rel);
  }

  put(instance) {
    this.slots.set(instance.path, instance);
    return instance;
  }

  list() {
    return [...this.slots.values()];
  }

  get size() {
    return this.slots.size;
  }
}

/**
 * 从某个包目录出发，Node 会依次查找的 `node_modules` 目录（**由近及远**）。
 *
 * 实现的是 Node 的 `NODE_MODULES_PATHS`：从目录开始逐段向上，跳过本来就叫
 * `node_modules` 的段（否则会拼出 `node_modules/node_modules`）。
 *
 * 例：`node_modules/a/node_modules/b` →
 *   [`node_modules/a/node_modules/b/node_modules`,
 *    `node_modules/a/node_modules`,
 *    `node_modules`]
 *
 * @param {string} fromRel 依赖方包目录（`''` = profile 根）
 * @returns {string[]}
 */
export function nodeModulesDirs(fromRel) {
  const parts = fromRel === '' || fromRel == null ? [] : String(fromRel).split('/').filter(Boolean);
  const out = [];
  for (let i = parts.length; i >= 0; i -= 1) {
    if (i > 0 && parts[i - 1] === 'node_modules') continue;
    const prefix = parts.slice(0, i).join('/');
    out.push(prefix === '' ? 'node_modules' : `${prefix}/node_modules`);
  }
  return out;
}

/**
 * 把**已经在磁盘上**的包登记进布局。
 *
 * ── 为什么必须先做这一步 ────────────────────────────────────────────────────
 * 不登记的话，解析只看得见"这一次要装的树"，于是第二次装插件时顶层看起来是
 * 空的：新插件要 `shared@2` 就被放到顶层，把上一个插件正在用的 `shared@1`
 * **顶掉**了 —— 装 B 悄悄弄坏 A，用户在下一个插件渲染成空白时才发现。npm 不会
 * 这样：它在既有 node_modules 上做增量，冲突的版本嵌到新依赖方自己下面。
 *
 * 递归只为"复用"服务：嵌套的旧实例也该能被可见链命中（否则会白装第三份）。
 * 深度由 `MAX_DEPTH` 兜底，`node_modules` 里只有目录才算候选。
 *
 * 登记进去的实例带 `installed: true`：它们**不参与**下载/解包/自检（那三件只
 * 对本次新装的实例做），但参与选版本与选位置的判断。
 *
 * @param {InstallLayout} layout
 * @param {string} profileDir
 */
function seedLayout(layout, profileDir) {
  /** 一个 scope 目录（`@scope`）下的包名。 */
  const scopedNames = (nmAbs, scope) => {
    try {
      return fs.readdirSync(path.join(nmAbs, scope), { withFileTypes: true })
        .filter((e) => e.isDirectory())
        .map((e) => `${scope}/${e.name}`);
    } catch {
      return [];
    }
  };

  const walk = (nmAbs, nmRel, depth) => {
    if (depth > MAX_DEPTH) return;
    let entries = [];
    try {
      entries = fs.readdirSync(nmAbs, { withFileTypes: true });
    } catch {
      return; // node_modules 还不存在 = 空布局
    }
    for (const entry of entries) {
      if (!entry.isDirectory()) continue;
      // `.dsh-install-*` 是 staging/backup，不是包。
      if (entry.name.startsWith('.')) continue;
      const names = entry.name.startsWith('@') ? scopedNames(nmAbs, entry.name) : [entry.name];
      for (const name of names) {
        const pkgRel = nmRel === '' ? `node_modules/${name}` : `${nmRel}/node_modules/${name}`;
        if (layout.has(pkgRel)) continue;
        const dir = path.join(profileDir, ...pkgRel.split('/'));
        const manifest = readJson(path.join(dir, 'package.json'));
        if (!manifest || typeof manifest.version !== 'string') continue; // 坏目录当空位
        layout.put({
          name,
          version: manifest.version,
          path: pkgRel,
          direct: false,
          requiredBy: '已安装',
          requesters: ['已安装'],
          chain: [],
          dependencies: resolvableDependencies(manifest),
          nested: pkgRel !== `node_modules/${name}`,
          installed: true,
        });
        walk(path.join(dir, 'node_modules'), pkgRel, depth + 1);
      }
    }
  };

  walk(path.join(profileDir, 'node_modules'), '', 0);
}

/**
 * 一个 manifest 里**需要解析**的依赖（只留 `dependencies`，去掉同时在
 * `optionalDependencies` 里的那些 —— 那是 npm 的"可选"写法）。
 *
 * 单独抽出来是因为两处都要同一份结果：新放置的实例（来自 packument）与磁盘上
 * 已有的实例（来自 tarball 里的 package.json）。两处口径不同的话，第二次安装
 * 会对同一棵树算出不同的依赖集合。
 *
 * @param {object} manifest 包的 package.json
 * @returns {Record<string, string>}
 */
function resolvableDependencies(manifest) {
  const optional = new Set(Object.keys(manifest?.optionalDependencies ?? {}));
  const out = {};
  for (const [name, range] of Object.entries(manifest?.dependencies ?? {})) {
    if (optional.has(name)) continue;
    out[name] = String(range);
  }
  return out;
}

/**
 * 在可见链上找第一个满足范围的已装实例（「就近复用」）。
 *
 * @param {InstallLayout} layout
 * @param {string} name 包名
 * @param {string} range 版本范围（`latest` 这类 dist-tag 一律当满足）
 * @param {string} fromRel 依赖方目录
 * @param {object} semver
 * @returns {object|null}
 */
function findVisible(layout, name, range, fromRel, semver) {
  for (const nmDir of nodeModulesDirs(fromRel)) {
    const hit = layout.get(`${nmDir}/${name}`);
    if (hit && satisfies(hit.version, range, semver)) return hit;
  }
  return null;
}

/**
 * 给一个新解析出来的版本选落点。
 *
 * 规则（与 npm 的 hoist 语义一致，只是没有 symlink）：
 *   0. **直接安装**（依赖方是根）→ 永远落顶层，换掉旧的那份。用户点「更新插件」
 *      期望的是升级，不是"在旧版本里面再嵌一层"（那棵树的 require 永远命中旧版本）；
 *   1. 顶层空着 → 放顶层（所有人可见，全树只有一份）；
 *   2. 顶层被**同一个版本**占着 → 复用（调用方会看到 `reuse`）；
 *   3. 顶层被别的版本占着 → 放依赖方自己的 `node_modules/<name>`；
 *   4. 那个位置也被**同一个版本**占着 → 复用；
 *   5. 被别的版本占着（同一个依赖方要了两个不同版本的同名包，极少见）→
 *      继续往那个实例的 `node_modules` 里嵌，直到找到空位。
 *
 * @param {InstallLayout} layout
 * @param {string} name
 * @param {string} version
 * @param {string} fromRel
 * @returns {{path: string, reuse: boolean}}
 */
function chooseSlot(layout, name, version, fromRel) {
  const top = `node_modules/${name}`;
  const occupant = layout.get(top);
  // 直接安装（`fromRel === ''`）永远落在顶层：升级就是把顶层那份换掉 —— 与扁平
  // 安装时的行为一致，也是用户点「更新插件」时期望的那件事。这里**不复用**：
  // 返回值必须是"根包的一个实例"，`installPackage` 要靠它给 report.root 定版本。
  if (fromRel === '') return { path: top, reuse: false };
  if (!occupant) return { path: top, reuse: false };
  if (occupant.version === version) return { path: top, reuse: true };

  let candidate = `${fromRel}/node_modules/${name}`;
  // 同一个依赖方要两个不同版本：第一层在它自己的 node_modules 里，第二层只能
  // 嵌在第一个实例里面。循环有界（MAX_DEPTH），不会跑飞。
  for (let depth = 0; depth <= MAX_DEPTH; depth += 1) {
    if (!layout.has(candidate)) return { path: candidate, reuse: false };
    const taken = layout.get(candidate);
    if (taken.version === version) return { path: candidate, reuse: true };
    candidate = `${taken.path}/node_modules/${name}`;
  }
  throw new InstallerError(
    'dependency-cycle',
    `${name}@${version} 找不到落点：同名包在同一依赖方下已经嵌了 ${MAX_DEPTH} 层`,
    { name, version },
  );
}

/**
 * 环检测：解析链上出现同一个 `name@version` 说明这棵树无解。
 *
 * 为什么这个判据成立：正常树里同名同版本第二次出现时，可见链上一定有它（不是
 * 顶层就是祖先的 node_modules），于是走「复用」分支、根本不入队。只有当每一层
 * 都因为「可见链上全是别的版本」而被迫再嵌一层时，才会以同样的 `name@version`
 * 重新进入解析 —— 那就是环。
 *
 * @param {string[]} chain 解析链（祖先的 `name@version`）
 * @param {string} name
 * @param {string} version
 */
function assertNoCycle(chain, name, version) {
  const key = `${name}@${version}`;
  if (chain.includes(key)) {
    const cycle = [...chain.slice(chain.indexOf(key)), key].join(' → ');
    throw new InstallerError(
      'dependency-cycle',
      `依赖成环：${cycle}（每一层都要不同的版本，扁平与嵌套都装不出稳定的树）`,
      { name, version, chain: chain.slice(), cycle },
    );
  }
  if (chain.length >= MAX_DEPTH) {
    throw new InstallerError(
      'dependency-cycle',
      `依赖嵌套超过 ${MAX_DEPTH} 层（${chain.slice(0, 4).join(' → ')} → …），`
        + '通常是环依赖且每一层都换版本，已中止以免无限下载',
      { name, version, chain: chain.slice() },
    );
  }
}

/**
 * 遍历整棵依赖树，给每个**实例**选出路径与版本。
 *
 * 只读 registry 的 packument，**不下载**：native 判定（scripts/gypfile）在
 * manifest 里就能做完，先把不可装的包拒掉，避免白下几十 MB。
 *
 * @param {{name: string, range: string, raw?: string}} root 已解析的根 spec
 * @param {object} context
 * @param {string} context.registry 安装源
 * @param {string} context.profileDir profile 目录（用于把**已装**的包登记进布局）
 * @param {number} context.timeoutMs
 * @param {object} context.semver
 * @param {Function} context.onLog
 * @returns {Promise<{packages: Array<object>, warnings: Array<object>,
 *                    stats: {instances: number, nested: number, reused: number}}>}
 */
async function resolveTree(root, context) {
  const { registry, profileDir, timeoutMs, semver, onLog } = context;
  const layout = new InstallLayout();
  // 先登记磁盘上已有的包：解析必须看见它们，否则"新插件要另一个版本"会去顶
  // 顶层那份，把上一个插件依赖的版本顶掉（见 seedLayout 的说明）。
  seedLayout(layout, profileDir);
  /** name -> packument，避免同一个包取两遍 */
  const packuments = new Map();
  const warnings = [];
  let reused = 0;
  /** 本次**新放置**的实例数（已装的不计入 MAX_PACKAGES，否则老 profile 会无法再装）。 */
  let placed = 0;
  /** @type {Array<{name: string, range: string, fromRel: string, direct: boolean,
   *                 requiredBy: string|null, chain: string[]}>} */
  const queue = [{ name: root.name, range: root.range, fromRel: '', direct: true, requiredBy: null, chain: [] }];

  const packumentFor = async (name, requiredBy) => {
    if (packuments.has(name)) return packuments.get(name);
    onLog({ stage: 'resolving', message: `查询 ${name}`, name });
    try {
      const { packument } = await fetchPackument(name, { registry, timeoutMs });
      packuments.set(name, packument);
      return packument;
    } catch (e) {
      if (e instanceof InstallerError) {
        // 依赖里的失败要带上是**谁**要的，否则用户只看到一个陌生包名。
        e.requiredBy = requiredBy;
        if (requiredBy) e.message = `${requiredBy} 依赖的 ${name} 取不到：${e.message}`;
      }
      throw e;
    }
  };

  while (queue.length > 0) {
    const request = queue.shift();
    const { name, range, fromRel, direct, requiredBy, chain } = request;

    // 传递依赖也走一遍 spec 校验：`file:` / git / URL 形式的依赖同样拒绝，
    // 而不是拿它去拼一个不存在的 packument URL。
    const parsed = assertRegistryDependency(name, range, requiredBy);

    // 1) 就近复用：可见链上已经有满足范围的实例，不再装第二份。
    //
    // 根请求（`direct`）例外：`report.root` 必须来自**本次放置**的实例（它的版本
    // 就是用户这次点名要的版本），所以根永远走"选版本 → 放顶层"那条路。已经装着
    // 同一个版本时，`materialize` 会按 `skipped` 处理 —— 一样不重新下载。
    const visible = direct === true ? null : findVisible(layout, parsed.name, parsed.range, fromRel, semver);
    if (visible) {
      reused += 1;
      // `inTree`：这份实例属于"这次安装要保证的树"。报告里要列出它（用户问的
      // 是"装了什么"，不是"这次写了几个文件"），但磁盘上已经有了，所以后面会被
      // 标成 skipped —— 不下载、不解包、不参与自检。
      visible.inTree = true;
      visible.requesters.push(requiredBy ?? root.raw ?? '直接安装');
      // 已装的实例也要**展开一次**它的依赖。不展开的话，"这次保证的树"会漏掉它
      // 下面那些也在磁盘上的包：报告里的包数会随安装次数漂移（第一次 4 个、第二
      // 次 3 个），而且磁盘上被谁删掉的依赖不会被发现。`expanded` 保证每个实例
      // 至多展开一次，队列因此一定收敛。
      if (visible.expanded !== true) {
        visible.expanded = true;
        for (const [depName, depRange] of Object.entries(visible.dependencies ?? {})) {
          queue.push({
            name: depName,
            range: String(depRange),
            fromRel: visible.path,
            direct: false,
            requiredBy: `${visible.name}@${visible.version}`,
            chain: visible.chain ?? [],
          });
        }
      }
      onLog({
        stage: 'resolving',
        message: `复用 ${parsed.name}@${visible.version}`,
        name: parsed.name,
        version: visible.version,
      });
      continue;
    }

    if (placed >= MAX_PACKAGES) {
      throw new InstallerError('too-large', `依赖树超过 ${MAX_PACKAGES} 个包，已中止`);
    }

    const packument = await packumentFor(parsed.name, requiredBy);
    const version = selectVersion(packument, parsed.range, semver);
    const manifest = packument.versions?.[version];
    if (!manifest || typeof manifest !== 'object') {
      throw new InstallerError('not-found', `${parsed.name}@${version} 的 manifest 不完整`, { name: parsed.name, version });
    }
    assertNoBuild(manifest, parsed.name, version);
    if (!manifest.dist || typeof manifest.dist !== 'object') {
      throw new InstallerError('bad-tarball', `${parsed.name}@${version} 没有 dist（安装源元数据不完整）`, { name: parsed.name, version });
    }

    // 2) 环 / 嵌套上限：必须在**选了版本之后**判，判据是 name@version。
    assertNoCycle(chain, parsed.name, version);

    // 3) 选落点（顶层空位优先 → 依赖方自己的 node_modules）
    const slot = chooseSlot(layout, parsed.name, version, fromRel);
    if (slot.reuse) {
      reused += 1;
      layout.get(slot.path).requesters.push(requiredBy ?? root.raw ?? '直接安装');
      onLog({
        stage: 'resolving',
        message: `复用 ${parsed.name}@${version}`,
        name: parsed.name,
        version,
      });
      continue;
    }

    const instance = layout.put({
      name: parsed.name,
      version,
      path: slot.path,
      direct: direct === true,
      requiredBy,
      requesters: [requiredBy ?? root.raw ?? '直接安装'],
      chain: [...chain, `${parsed.name}@${version}`],
      dist: manifest.dist,
      manifest,
      // 只留**要解析的**依赖：同时在 optionalDependencies 里的等于可选（npm 语义）。
      dependencies: resolvableDependencies(manifest),
      // 嵌套与否只影响报告与日志，不影响装法。
      nested: slot.path !== `node_modules/${parsed.name}`,
      inTree: true,
      expanded: true,
    });
    placed += 1;
    onLog({
      stage: 'resolving',
      message: `选定 ${parsed.name}@${version}${instance.nested ? `（嵌套：${slot.path}）` : ''}`,
      name: parsed.name,
      version,
      path: slot.path,
    });

    const optional = manifest.optionalDependencies ?? {};
    const optionalNames = new Set(Object.keys(optional));
    if (optionalNames.size > 0) {
      warnings.push({
        code: 'optional-skipped',
        name: parsed.name,
        version,
        message: `${parsed.name}@${version} 的可选依赖已跳过：${[...optionalNames].join('、')}`,
      });
    }
    for (const [depName, depRange] of Object.entries(instance.dependencies)) {
      queue.push({
        name: depName,
        range: String(depRange),
        fromRel: instance.path,
        direct: false,
        requiredBy: `${instance.name}@${instance.version}`,
        chain: instance.chain,
      });
    }
    for (const [peerName, peerRange] of Object.entries(manifest.peerDependencies ?? {})) {
      const optionalPeer = manifest.peerDependenciesMeta?.[peerName]?.optional === true;
      if (optionalPeer) continue;
      warnings.push({
        code: 'peer-dependency',
        name: parsed.name,
        version,
        message: `${parsed.name}@${version} 声明了 peer ${peerName}@${peerRange}（内置安装器不自动安装 peer）`,
      });
    }
  }

  // 这次安装要保证的整棵树：新放置的实例 + 复用的已装实例。已装但**没被这次
  // 依赖到的**（别的插件的东西）不在里面 —— 报告不该把不相干的包算进来。
  const packages = layout.list().filter((p) => p.inTree === true);
  return {
    packages,
    warnings,
    stats: {
      instances: packages.length,
      nested: packages.filter((p) => p.nested).length,
      reused,
    },
  };
}

/**
 * 传递依赖的 spec 校验。
 *
 * 直接复用 parseSpec：依赖写 `file:../x`、`git+https://…`、`https://…tgz` 时，
 * 它会在版本位那一步带着原因拒绝。这里只负责把「是谁要的」补进错误里。
 *
 * @param {string} name
 * @param {string} range
 * @param {string|null} requiredBy
 * @returns {{name: string, range: string}}
 */
function assertRegistryDependency(name, range, requiredBy) {
  const raw = `${name}@${range}`;
  try {
    return parseSpec(raw);
  } catch (e) {
    if (e instanceof InstallerError && e.code === 'unsupported-spec') {
      e.requiredBy = requiredBy;
      e.message = `${requiredBy ?? '直接安装'} 依赖的 ${raw} 无法安装：${e.message}`;
    }
    throw e;
  }
}

/**
 * 一条 range 是否被某个已选版本满足。
 *
 * dist-tag（`latest`）无法在本地判断，按「满足」处理：同一个 tag 在一次安装里
 * 不会指向两个版本，而真正的冲突会由精确范围那条分支抓到。
 *
 * @param {string} version
 * @param {string} range
 * @param {object} semver
 */
function satisfies(version, range, semver) {
  const wanted = typeof range === 'string' && range.length > 0 ? range : 'latest';
  if (semver.validRange(wanted) === null) return true;
  return semver.satisfies(version, wanted, { includePrerelease: true });
}

/**
 * 这个包在手机上装不了（需要构建）。
 *
 * @param {object} manifest 包的 package.json
 * @param {string} name
 * @param {string} version
 * @throws {InstallerError} `native-build-unsupported`
 */
function assertNoBuild(manifest, name, version) {
  const scripts = manifest.scripts ?? {};
  const blocked = LIFECYCLE_SCRIPTS.filter(
    (key) => typeof scripts[key] === 'string' && scripts[key].trim().length > 0,
  );
  if (blocked.length > 0) {
    throw new InstallerError(
      'native-build-unsupported',
      `${name}@${version} 需要运行安装脚本（${blocked.join('、')}），手机上不执行安装脚本，已拒绝安装`,
      { name, version, scripts: blocked },
    );
  }
  if (manifest.gypfile === true) {
    throw new InstallerError(
      'native-build-unsupported',
      `${name}@${version} 声明了 gypfile（需要 node-gyp 编译原生模块），手机上无法构建，已拒绝安装`,
      { name, version, scripts: ['gypfile'] },
    );
  }
}

/**
 * 下载 → 校验 → 解包到 staging。**不移动**已存在的包，全部成功之后才换。
 *
 * 每个实例解到 `staging/pkg/<index>`：staging 在 `node_modules` 里面，与目标
 * 同一个文件系统，最后的 rename 是原子操作；失败时删掉这一个目录就等于什么都
 * 没发生（不会在 node_modules 里留半截树）。
 *
 * @param {Array<object>} packages resolveTree 的结果
 * @param {object} context
 * @returns {Promise<void>}
 */
async function materialize(packages, context) {
  const { profileDir, staging, timeoutMs, maxBytes, onLog } = context;
  /** name@version -> 已下载的 gzip 字节（同一个版本可能在树里出现多次） */
  const cache = new Map();
  let cacheBytes = 0;

  for (let index = 0; index < packages.length; index += 1) {
    const pkg = packages[index];
    const target = path.join(profileDir, ...pkg.path.split('/'));

    // 已经装着同一个版本：不重复下载（安装是幂等的，用户可以反复点）。
    const installedVersion = readInstalledVersion(target);
    if (installedVersion === pkg.version) {
      pkg.skipped = true;
      onLog({
        stage: 'extracting',
        message: `${pkg.name}@${pkg.version} 已存在，跳过`,
        name: pkg.name,
        version: pkg.version,
        path: pkg.path,
        index,
        total: packages.length,
      });
      continue;
    }

    const cacheKey = `${pkg.name}@${pkg.version}`;
    let buffer = cache.get(cacheKey) ?? null;
    if (buffer === null) {
      onLog({
        stage: 'downloading',
        message: `下载 ${pkg.name}@${pkg.version}`,
        name: pkg.name,
        version: pkg.version,
        path: pkg.path,
        index,
        total: packages.length,
      });
      const downloaded = await downloadTarball(pkg.dist, { timeoutMs, maxBytes: maxBytes ?? MAX_TARBALL_BYTES });
      pkg.integrity = downloaded.integrity;
      buffer = downloaded.buffer;
      if (cacheBytes + buffer.length <= TARBALL_CACHE_BYTES) {
        cache.set(cacheKey, buffer);
        cacheBytes += buffer.length;
      }
    } else {
      pkg.fromCache = true;
    }

    onLog({
      stage: 'extracting',
      message: `解包 ${pkg.name}@${pkg.version}`,
      name: pkg.name,
      version: pkg.version,
      path: pkg.path,
      index,
      total: packages.length,
    });
    const dir = path.join(staging, 'pkg', String(index));
    fs.mkdirSync(dir, { recursive: true, mode: 0o755 });
    const result = extractTarGz(buffer, dir);
    pkg.entries = result.files;

    // tarball 自己的 package.json 才是将要被加载的那份。registry 的 manifest
    // 与它不一致时，以 tarball 为准重新判一次「能不能装」。
    const manifest = readJson(path.join(dir, 'package.json'));
    if (manifest === null) {
      throw new InstallerError(
        'bad-tarball',
        `${pkg.name}@${pkg.version} 的 tarball 里没有 package.json`
          + '（npm 的 tarball 应当把包内容放在 package/ 目录下）',
        { name: pkg.name, version: pkg.version },
      );
    }
    if (manifest.name !== pkg.name) {
      throw new InstallerError(
        'bad-tarball',
        `tarball 的包名与安装源不一致（源上是 ${pkg.name}，包里是 ${String(manifest.name)}）`,
        { name: pkg.name, version: pkg.version, actual: manifest.name },
      );
    }
    assertNoBuild(manifest, pkg.name, pkg.version);
    if (fs.existsSync(path.join(dir, 'binding.gyp'))) {
      // gypfile 没声明但文件在：npm 会把它当原生模块尝试构建，我们同样拒绝。
      throw new InstallerError(
        'native-build-unsupported',
        `${pkg.name}@${pkg.version} 的 tarball 里有 binding.gyp（需要 node-gyp 编译），手机上无法构建，已拒绝安装`,
        { name: pkg.name, version: pkg.version, scripts: ['binding.gyp'] },
      );
    }
    if (typeof manifest.version === 'string' && manifest.version !== pkg.version) {
      pkg.versionMismatch = manifest.version;
    }
    pkg.stagingDir = dir;
    pkg.pkgJson = manifest;
  }
}

/**
 * 把 staging 里的包换到最终位置。
 *
 * 顺序是硬的：**浅的先放**（父包先落位，子包才有地方嵌）。被替换掉的旧版本
 * 先挪进 `staging/backup/<n>`，万一后面的可解析性检查失败还能原样换回来。
 *
 * @param {Array<object>} packages
 * @param {{profileDir: string, staging: string}} context
 * @returns {{installed: Array<object>, backups: Array<{target: string, backup: string|null}>}}
 */
function commit(packages, { profileDir, staging }) {
  const ordered = [...packages].sort((a, b) => depthOf(a.path) - depthOf(b.path));
  const installed = [];
  /** @type {Array<{target: string, backup: string|null}>} */
  const backups = [];

  for (const pkg of ordered) {
    const target = path.join(profileDir, ...pkg.path.split('/'));
    if (!pkg.skipped) {
      let backup = null;
      try {
        if (fs.existsSync(target)) {
          // 旧版本先挪到 backup（不是直接删）：回滚路径要有东西可还原。
          backup = path.join(staging, 'backup', String(backups.length));
          fs.mkdirSync(path.dirname(backup), { recursive: true, mode: 0o755 });
          fs.renameSync(target, backup);
        }
        fs.mkdirSync(path.dirname(target), { recursive: true, mode: 0o755 });
        fs.renameSync(pkg.stagingDir, target);
        pkg.stagingDir = null;
      } catch (e) {
        // 这棵树已经改了一半：先尽力还原，再把原始写盘错误抛出去。
        try {
          rollback([...backups, { target, backup }]);
        } catch { /* best effort：原始错误更重要 */ }
        throw writeFailure(target, e);
      }
      backups.push({ target, backup });
    }
    installed.push({
      name: pkg.name,
      version: pkg.version,
      direct: pkg.direct === true,
      path: pkg.path,
      nested: pkg.nested === true,
    });
  }
  return { installed, backups };
}

/**
 * 回滚：逆序把 new 目录删掉、把 backup 换回来。
 *
 * 逆序很重要 —— 子包在父包里面，先还原父包会把子包的目录一起换掉。
 *
 * @param {Array<{target: string, backup: string|null}>} backups
 */
function rollback(backups) {
  for (let i = backups.length - 1; i >= 0; i -= 1) {
    const { target, backup } = backups[i];
    try {
      fs.rmSync(target, { recursive: true, force: true });
      if (backup && fs.existsSync(backup)) {
        fs.mkdirSync(path.dirname(target), { recursive: true, mode: 0o755 });
        fs.renameSync(backup, target);
      }
    } catch { /* best effort：回滚失败不能盖掉真正的失败原因 */ }
  }
}

/** 路径深度：`node_modules/a` = 1，`node_modules/a/node_modules/b` = 2。 */
function depthOf(rel) {
  return String(rel).split('/node_modules/').length;
}

/**
 * `exports` 里能用于 `import` 的那个目标（只取一条，用于 ESM-only 包的存在性检查）。
 *
 * @param {object} manifest
 * @returns {string|null} 相对包目录的路径；判不出来返回 null
 */
function exportsTarget(manifest) {
  const exportsField = manifest?.exports;
  if (typeof exportsField === 'string') return exportsField;
  if (!exportsField || typeof exportsField !== 'object' || Array.isArray(exportsField)) return null;
  const dot = Object.hasOwn(exportsField, '.') ? exportsField['.'] : exportsField;
  if (typeof dot === 'string') return dot;
  if (!dot || typeof dot !== 'object' || Array.isArray(dot)) return null;
  for (const condition of ['require', 'import', 'node', 'default']) {
    const value = dot[condition];
    if (typeof value === 'string') return value;
    if (value && typeof value === 'object' && typeof value.default === 'string') return value.default;
  }
  return null;
}

/**
 * 一个刚装好的实例能不能被 Node 加载到入口。
 *
 * 判据是 **`require.resolve`**（与运行时同一条解析规则），而不是"文件在不在"：
 * `exports` 的条件、`main` 的目录化（`main: "lib"` → `lib/index.js`）都只有
 * resolver 知道。`createRequire` 指向该包的**父 node_modules**，所以解析出来
 * 的必须是这个位置的副本 —— 落到上层另一份拷贝上时同样算坏（那说明这里的包
 * 根本加载不到）。
 *
 * 两类包走豁免：`require.resolve` 对 ESM-only 的 `exports` 会报
 * ERR_PACKAGE_PATH_NOT_EXPORTED（不是包坏，是 CJS 看不见它），这时按
 * `exports` 的 import/default 目标做文件存在性检查；完全没有入口声明的包
 * （纯类型 / 纯资源包）直接跳过。
 *
 * @param {object} pkg 实例（`path` / `name` / `pkgJson`）
 * @param {string} profileDir
 * @returns {{ok: boolean, skipped?: boolean, resolved?: string, reason?: string, error?: Error}}
 */
export function verifyResolvable(pkg, profileDir) {
  const dir = path.join(profileDir, ...pkg.path.split('/'));
  const manifest = pkg.pkgJson ?? readJson(path.join(dir, 'package.json')) ?? {};
  const hasExports = manifest.exports !== undefined && manifest.exports !== null;
  const hasMain = typeof manifest.main === 'string' && manifest.main.length > 0;
  const hasIndex = ['index.js', 'index.json', 'index.node']
    .some((file) => fs.existsSync(path.join(dir, file)));
  if (!hasExports && !hasMain && !hasIndex) {
    return { ok: true, skipped: true, reason: 'no-entry' };
  }

  // pkg.path 形如 `node_modules/a/node_modules/@scope/name`，父 node_modules
  // 就是去掉末尾 `/name` 的那一段。
  const nmRel = pkg.path.slice(0, pkg.path.length - pkg.name.length - 1);
  const base = path.join(profileDir, ...nmRel.split('/'), '__dsh_resolve__.js');
  try {
    const req = createRequire(base);
    const resolved = req.resolve(pkg.name);
    // `Module._pathCache` 会按「请求名 + 祖先目录」缓存解析结果，而这里连着两
    // 次用的是**同一个** base 目录（覆盖安装前一份拷贝时）：第二次会拿到上一次
    // 的旧路径，哪怕那个文件已经被换掉。所以缓存命中也要回头看一眼磁盘 ——
    // 这正是「装上、加载时崩」的那一类坏包，不能因为 resolver 报了个路径就放过。
    if (!fs.existsSync(resolved)) {
      return {
        ok: false,
        resolved,
        reason: 'resolve-failed',
        error: new Error(`解析结果是上一次安装的旧路径，文件已不存在：${resolved}`),
      };
    }
    if (!resolved.startsWith(`${dir}${path.sep}`)) {
      return {
        ok: false,
        resolved,
        reason: 'resolved-elsewhere',
        error: new Error(`解析到了另一份拷贝：${resolved}`),
      };
    }
    return { ok: true, resolved };
  } catch (e) {
    const target = exportsTarget(manifest);
    if (target !== null) {
      const candidate = path.resolve(dir, target);
      if (fs.existsSync(candidate)) return { ok: true, resolved: candidate, reason: 'esm-exports' };
    }
    return { ok: false, reason: 'resolve-failed', error: e };
  }
}

/**
 * 落盘之后的可解析性检查。第一个坏包就中止 —— 后面不再逐个跑（一棵树里坏一个
 * 就够了，报一串只是噪声）。
 *
 * @param {Array<object>} packages
 * @param {string} profileDir
 * @returns {Array<{pkg: object, result: object}>} 空数组 = 全好
 */
function verifyTree(packages, profileDir) {
  const broken = [];
  for (const pkg of packages) {
    if (pkg.skipped) continue;
    const result = verifyResolvable(pkg, profileDir);
    if (!result.ok) {
      broken.push({ pkg, result });
      break;
    }
  }
  return broken;
}

/**
 * 更新 profile 的 package.json（只写根包的精确版本）。
 *
 * 用 tmp + rename：写到一半被杀掉时，profile 不能变成半截 JSON —— 那是整个
 * profile 起不来的故障，比「这次安装没记上」严重得多。
 *
 * @param {string} profileDir
 * @param {string} name
 * @param {string} version
 */
function recordDependency(profileDir, name, version) {
  const file = path.join(profileDir, 'package.json');
  const manifest = readJson(file);
  if (manifest === null) {
    throw new InstallerError('profile-missing', `profile 的 package.json 读不出来：${file}`);
  }
  manifest.dependencies = { ...(manifest.dependencies ?? {}), [name]: version };
  const tmp = `${file}.${process.pid}.tmp`;
  try {
    fs.writeFileSync(tmp, `${JSON.stringify(manifest, null, 2)}\n`, { mode: 0o644 });
    fs.renameSync(tmp, file);
  } catch (e) {
    try { fs.rmSync(tmp, { force: true }); } catch { /* best effort */ }
    throw writeFailure(file, e);
  }
}

/**
 * 安装一个 npm 包到 profile。
 *
 * @param {string} specInput 用户输入（`name` / `name@range` / `@scope/name@version`）
 * @param {object} options
 * @param {string} options.profileDir profile 目录（含 package.json、node_modules）
 * @param {string} [options.registry] 安装源
 * @param {Function} [options.onLog] 进度回调：`{stage, message, name?, version?, path?, index?, total?}`
 * @param {number} [options.timeoutMs] 单次 HTTP 超时（默认 60 秒）
 * @param {number} [options.maxBytes] 单个 tarball 上限
 * @param {object} [options.semver] 注入 semver（测试用；默认从运行时加载）
 * @returns {Promise<{root: {name: string, version: string},
 *                    installed: Array<{name: string, version: string, direct: boolean,
 *                                      path: string, nested: boolean}>,
 *                    warnings: Array<object>,
 *                    stats: {instances: number, nested: number, reused: number}}>}
 * @throws {InstallerError}
 */
export async function installPackage(specInput, options = {}) {
  const {
    profileDir,
    registry,
    onLog = () => {},
    timeoutMs = 60_000,
    maxBytes = MAX_TARBALL_BYTES,
    semver = loadSemver(),
  } = options;

  if (typeof profileDir !== 'string' || profileDir.length === 0) {
    throw new InstallerError('profile-missing', '找不到当前 profile 目录（DSH_HOME 未设置？）');
  }
  if (!fs.existsSync(path.join(profileDir, 'package.json'))) {
    throw new InstallerError('profile-missing', `profile 目录里没有 package.json：${profileDir}`);
  }

  const root = parseSpec(specInput);
  onLog({ stage: 'resolving', message: `解析 ${root.raw}`, name: root.name });

  const { packages, warnings, stats } = await resolveTree(root, {
    registry, profileDir, timeoutMs, semver, onLog,
  });
  const rootPath = `node_modules/${root.name}`;
  const rootPackage = packages.find((pkg) => pkg.name === root.name && pkg.path === rootPath);
  if (!rootPackage) {
    throw new InstallerError('not-found', `没有解析出 ${root.name} 的版本`);
  }

  const nodeModules = path.join(profileDir, 'node_modules');
  fs.mkdirSync(nodeModules, { recursive: true, mode: 0o755 });
  // staging 放在 node_modules 里面：同一个文件系统，rename 是原子的；而且
  // 失败时删掉这一个目录就等于什么都没发生（不会在 node_modules 里留半截）。
  const staging = fs.mkdtempSync(path.join(nodeModules, '.dsh-install-'));
  let installed;
  try {
    await materialize(packages, { profileDir, staging, timeoutMs, maxBytes, onLog });
    const committed = commit(packages, { profileDir, staging });
    installed = committed.installed;

    // 装完的树必须真的能被 Node 加载：坏一个就整棵树回滚（半棵树与没装等价，
    // 而「pnpm 说没装、Node 却看到一半」是最难查的状态）。
    const broken = verifyTree(packages, profileDir);
    if (broken.length > 0) {
      rollback(committed.backups);
      const { pkg, result } = broken[0];
      throw new InstallerError(
        'broken-package',
        `${pkg.name}@${pkg.version} 装上了但入口解析不出来（${result.reason}）：`
          + `${result.error?.message ?? '未知原因'}。已回滚这次安装`,
        { name: pkg.name, version: pkg.version, path: pkg.path, reason: result.reason },
      );
    }
  } finally {
    fs.rmSync(staging, { recursive: true, force: true });
  }

  recordDependency(profileDir, rootPackage.name, rootPackage.version);

  for (const pkg of packages) {
    if (pkg.versionMismatch) {
      warnings.push({
        code: 'version-mismatch',
        name: pkg.name,
        message: `${pkg.name} 的 tarball 里写的是 ${pkg.versionMismatch}，安装源标注的是 ${pkg.version}`,
      });
    }
    if (pkg.integrity?.weak) {
      warnings.push({
        code: 'weak-integrity',
        name: pkg.name,
        message: `${pkg.name}@${pkg.version} 只有 sha1 校验值（安装源没有提供 sha512），完整性保护较弱`,
      });
    }
  }

  onLog({
    stage: 'done',
    message: `已安装 ${installed.length} 个包${stats.nested > 0 ? `（其中 ${stats.nested} 个嵌套）` : ''}`,
    name: rootPackage.name,
    version: rootPackage.version,
    total: installed.length,
  });

  return {
    root: { name: rootPackage.name, version: rootPackage.version },
    installed,
    warnings,
    stats,
  };
}

/** 读一个已安装包的版本；目录不在或 manifest 坏了都返回 null（当成没装）。 */
function readInstalledVersion(dir) {
  const manifest = readJson(path.join(dir, 'package.json'));
  return typeof manifest?.version === 'string' ? manifest.version : null;
}

/** 读 JSON；不存在或解析失败都返回 null（调用方按自己的语义报错）。 */
function readJson(file) {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch {
    return null;
  }
}
