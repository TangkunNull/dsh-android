// 内置安装器的入口。桥只认这一个函数。
//
// ── 为什么还要一层 index ────────────────────────────────────────────────────
// 桥需要的是「给我一个 spec，装进当前 profile」；它不应该知道 packument、
// staging 目录、profile manifest 这些细节。把默认值（profile 位置、安装源、
// 超时）收在这里，桥那边就只有一行调用 —— 将来安装器换实现，桥不用改。
//
// ── 失败码与 pnpm 路径对齐 ──────────────────────────────────────────────────
//   unsupported-spec         git / 本地目录 / file: / 远程 URL / 非法包名
//   network                  连不上安装源、超时、5xx
//   not-found                安装源上没有这个包（HTTP 404）
//   no-matching-version      没有满足范围的版本
//   integrity                下载的包与安装源声明的校验值不一致
//   native-build-unsupported 包需要跑安装脚本 / node-gyp 编译
//   dependency-cycle         依赖成环且每层换版本（嵌套也装不出稳定的树）
//   broken-package           包装上了但入口解析不出来（`main`/`exports` 指向
//                            不存在的文件）—— 该次安装已整棵回滚
//   unsafe-entry             tar 里有越界路径、符号链接、设备节点
//   bad-tarball              不是有效的 gzip/tar，或包内 manifest 不对
//   too-large                超过体积/条目上限
//
// 已退役的码：`version-conflict`。同名不同版本不再是错误 —— 现在按 npm 的
// 嵌套语义装到 `node_modules/<依赖方>/node_modules/<name>`（见 install.mjs 的
// 文件头）。界面里那条文案保留着，是为了让旧版本装上来的历史记录仍能显示。
//   disk-full / permission / write-failed
//                            写不进 profile（空间、权限、路径冲突）
//   profile-missing          找不到当前 profile 目录
//   semver-missing           运行时里没有 semver（打包错了）
// 这张表是界面文案与排查手册的共同来源，新增一个码就要在这张表里出现。
import path from 'node:path';

import { installPackage } from './install.mjs';
import { InstallerError } from './spec.mjs';

export { InstallerError } from './spec.mjs';
export { installPackage } from './install.mjs';
// 布局与自检：`nodeModulesDirs` 是「Node 会怎么找包」的那条规则本身，
// `verifyResolvable` 是装完后的入口自检 —— 两个都单独导出，测试才能分别钉住
// 「解析顺序」和「坏包判定」而不用每次都跑一次真实安装。
export { nodeModulesDirs, verifyResolvable, MAX_DEPTH } from './install.mjs';
export { DEFAULT_REGISTRY, loadSemver, registryBase } from './registry.mjs';
export { extractTarGz } from './untar.mjs';
export { downloadTarball, MAX_TARBALL_BYTES } from './fetch.mjs';

/**
 * 当前 profile 目录。
 *
 * 设备上由宿主设 `DSH_HOME`（app 私有目录），profile 名默认 `android`。
 * 与 `host/slot-export.mjs` 的 `defaultProfileDir()` 是同一条规则 —— 插件的
 * 安装位置和插件的加载位置必须是同一个，否则「装上了但看不到」。
 *
 * @param {string} [explicit] 显式覆盖（测试、或将来多 profile）
 * @returns {string}
 * @throws {InstallerError} `profile-missing`
 */
export function resolveProfileDir(explicit) {
  if (typeof explicit === 'string' && explicit.length > 0) return path.resolve(explicit);
  const home = process.env.DSH_HOME;
  if (typeof home !== 'string' || home.length === 0) {
    throw new InstallerError(
      'profile-missing',
      '找不到当前 profile：DSH_HOME 没有设置，内置安装器不知道把包装到哪里',
    );
  }
  const profile = process.env.DSH_PROFILE || 'android';
  return path.join(home, 'profiles', profile);
}

/**
 * 装一个插件（npm 包）到当前 profile。
 *
 * @param {string} spec 用户输入：`name` / `name@range` / `@scope/name@version`
 * @param {object} [options]
 * @param {string} [options.registry] 安装源；缺省用 `DSH_NPM_REGISTRY` 或 npmmirror
 * @param {Function} [options.onLog] 进度回调 `{stage, message, ...}`，
 *   stage 依次是 resolving → downloading → extracting → done
 * @param {string} [options.profileDir] profile 目录（缺省由 DSH_HOME 推）
 * @param {number} [options.timeoutMs] 单次 HTTP 超时
 * @param {object} [options.semver] 注入 semver（测试）
 * @returns {Promise<{root: {name: string, version: string},
 *                    installed: Array<{name: string, version: string, direct: boolean}>,
 *                    warnings: Array<{code: string, message: string}>}>}
 * @throws {InstallerError} 见文件头的失败码表
 */
export async function installPlugin(spec, options = {}) {
  const profileDir = resolveProfileDir(options.profileDir);
  const onLog = typeof options.onLog === 'function' ? options.onLog : () => {};
  const started = Date.now();
  const report = await installPackage(spec, {
    profileDir,
    registry: options.registry,
    onLog,
    timeoutMs: options.timeoutMs,
    semver: options.semver,
  });
  return { ...report, profileDir, elapsedMs: Date.now() - started };
}
