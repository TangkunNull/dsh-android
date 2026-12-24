# DSh Android：默认内核升级 0.3.0-rc.4 + DSHBox 式内核版本切换（增量架构设计）

> 角色：高见远（Gao）· 架构师。只做设计，不改代码。
> 基线提交：`c5b9d56`。所有事实均已在 `/workspace/dsh-android`、`/tmp/dsh-upgrade`、`/tmp/dshcli-030` 与 npm 镜像上亲自核实。

---

## 0. 核实结论（设计的事实基础）

| 项 | 实测值 | 说明 |
|---|---|---|
| 主工作区当前内核 | `@deepseek-ai/dsh@0.2.2-rc.1` | `/tmp/dshcli/node_modules/@deepseek-ai/dsh/package.json` |
| 主工作区 `runtime.zip` | `buildId=57809cacfa853b42`、`packages=497`、`files=18347`、`zipBytes=41678985` | `impl/.artifacts/pack-report.json` |
| `/tmp/dsh-upgrade` 产物 | `buildId=e4b5de6d6e21aaa1`、`packages=505`、`files=20485`、`uncompressedBytes=142776339`、`zipBytes=44008417` | `impl/.artifacts/pack-report.json`；**不是 39225**，以该值为准 |
| 升级版闸门 | `importGate.ok=true (70 checked)`、`bootGate.ok=true (plugins=166 / active=160 / pending=7 / gatewayMs=738)`、`verify.ok=true`、`SERVICES typertGateway=ok connection=ok fs=ok shell=ok sandbox=ok` | `pack-report.json` / `pack-verify.json` |
| `runtime-manifest.json` 的 `packages` | `388 → 396` | 它是 `--update-manifest` 当时写的**摘要字段**，不含 client 半边；权威包数是 zip 内 `runtime.json` 的 `497 → 505` |
| 0.3.0-rc.4 依赖树实测 | 650 个物理包目录（含 182 个嵌套）、仅 4 个包带 install 生命周期脚本、0 个 `gypfile`、10 个包有 `optionalDependencies`、394 个有 `peerDependencies` | `/tmp/dshcli-030/node_modules` 扫描 |
| npm `dist-tags` | `latest=0.3.0-rc.4`、`next=0.3.0-rc.5`、`alpha=0.4.0-alpha.1` | npmjs.org 与 npmmirror 一致 |
| 镜像可用性实测 | `registry.npmjs.org` 1.42s、`registry.npmmirror.com` 0.35s、`mirrors.cloud.tencent.com/npm` 0.25s、`repo.huaweicloud.com/repository/npm` 0.17s；`registry.aliyun.com/npm` 超时 | 国内镜像中 npmmirror（阿里运维）/腾讯云/华为云均可用 |
| `/tmp/dsh-upgrade` 改动 | 6 个文件、55+/41-；本质是 **2 个源文件 + 2 个 vendor 镜像 + cordis.patch.yml + runtime-manifest.json** | 见下节逐条解读 |

### 6 个适配文件的技术含义

1. `impl/android/plugin/index.js` 与 `impl/android/profile/node_modules/@dsh-android/sandbox/{index.js,package.json}`（后者由 `impl/tools/sync-plugin.mjs` 从前者同步）：
   - 0.3.0 的 `@deepseek-ai/dsh-sandbox` 删除了 `SandboxUnsupportedPolicyError`。改为 `import * as sandbox` + 命名空间解构 + `sandbox.SandboxUnsupportedPolicyError ?? class extends Error {...}` 本地兜底，保证 0.2/0.3 双版本可用。
   - `peerDependencies["@deepseek-ai/dsh-sandbox"]` 放宽为 `^0.2.2-rc.1 || ^0.3.0-rc.4` —— **这是 0.2↔0.3 可来回切换的关键**。
2. `impl/android/profile/cordis.patch.yml`：删除 `@deepseek-ai/dsh-api-account-controller` 一行（0.3.0 移除该包，留着会在 cordis 装配时引用不存在的包）。
3. `impl/android/profile/runtime-manifest.json`：`roots.live` 增删反映 0.3.0 装配表变化（`-dsh-api-account-controller, -dsh-deepseek-account-platform, -dsh-session, -dsh-tool-executor-native, -dsh-tool-working-directory`；`+dsh-agent-team, +dsh-cli-account, +dsh-deepseek-account, +dsh-deepseek-auth, +dsh-permission-presets, +dsh-session-data-persisted, +dsh-session-store, +dsh-tool-agent-team, +dsh-tool-registry-native, +dsh-upstream-skills, +dsh-working-directory-context`）；`pruned` 摘要顺序变化（0.3.0 不再命中 `test-fixtures` 1380 文件那条旧规则，改为 250 文件）。

---

## Part A：系统设计

### 1. 实现方案

#### 1.1 核心难点

1. **设备上没有可执行的 `node` / `npm`**：`libnode.so` 由 JNI 在 `:harness` 进程内加载（`NodeRuntime.kt`），进程全局仅一个 libnode 实例；`filesDir` 挂 `noexec`，Android 只允许从 `nativeLibraryDir` execve `lib*.so`。因此「用 APK 自带 Node 运行 npm CLI」**字面不可行**。`pack-runtime.mjs` 的 `importGate`/`bootGate` 之所以只在构建机跑，也正是因为 `spawnSync(process.execPath, ...)` 在设备上没有合法解释器。
2. **Android 专用垫片不是可选项**：`pty-shim`、`react-dom-shim`、`session-query`、`@dsh-android/*`（sandbox/phone-control/webview/linux-sandbox/shell-mode）、`dsh-intl-polyfill`、`dsh-intl-zh`、`@vscode/ripgrep/lib/index.js` 补丁、19 条 PRUNE 规则、34 个 Unicode 正则转译、`runtime.json` 的 `buildId` 算法 —— 漏任何一项都会表现为「能下下来、换层后启动崩溃」。
3. **0.2 ↔ 0.3 的装配表不兼容**：`cordis.patch.yml` 与 `runtime-manifest.json` 是版本强绑定的；不能拿一份静态配置覆盖所有版本。
4. **用户数据与运行时代码同树**：`HarnessService` 硬约束 `$DSH_HOME` 必须在 `runtime/` 内（插件加载器从 `$DSH_HOME/profiles/<profile>/` 向上找 `node_modules`），而 `.credentials.yaml` 等用户数据也在 `dsh-home/` 内。现有 `RuntimeUnpacker.ensure` 在 buildId 变化时 `dir.deleteRecursively()`，会连带抹掉 `dsh-home`。换层方案必须显式迁移用户数据。
5. **原子性与启动后失败**：只有在「新层真能起 harness」之后才允许提交指针；否则必须自动回退。

#### 1.2 技术选型与架构模式

| 选择 | 理由 |
|---|---|
| **纯 JS 进程内闭包安装器 + 复用 `pack-core`**（Node 侧） | 复用本仓已实机验证的 `node/installer/{fetch,registry,untar,install}.mjs` 的 `node:https`、重定向、SRI 校验、semver 选版；不引入 undici/npm/pnpm，不依赖 execve。 |
| **抽出 `impl/tools/pack-core.mjs`，构建机与设备共用同一实现** | `pack-runtime.mjs` 的 `resolveClosure / collectEntries / PRUNE / PATCHES / transpileUnicodeRegex / computeBuildId / writeZip` 是纯 JS + `node:fs/zlib/crypto`，唯一外部依赖是 `child_process`（闸门）。抽掉闸门后设备与宿主**逐字节同源**，避免维护两套垫片重放逻辑。 |
| **独立 `:kernel_updater` 进程** | 隔离 libnode 事件循环与 512 MB 堆；取消 = 杀该进程（等价于 DSHBox 的进程树 SIGKILL，无子进程）；探测与下载期间不阻塞正在运行的 harness，提交前才停 harness。 |
| **boot gate 复用 `HarnessService` 的 `EXTRA_RUNTIME_DIR` 试启** | 不动用第二套门禁；用真实生产启动路径（sandbox 探测、ICU、librg、libpty、profile staging、socket/endpoint）验证暂存层，通过才 commit；失败自动回滚。 |
| **Kotlin 编排 + 状态文件轮询（同 `SandboxManager`）** | `MethodChannel('ai.dsh/host')` 下发命令，`:kernel_updater` 原子写 `kernel-update-status.json` + `kernel-update.log`，Dart 600ms 轮询；跨进程简单、无 EventChannel 生命周期坑。 |
| **双层可靠性策略** | 主路径：从选定 npm 镜像在线拉完整依赖树 + `pack-core` 组层；保底/离线路径：预生成层包（与 APK `runtime.zip` 同源、已过 `--verify`）导入或下载。**就「换层后一定启动成功」而言，预生成层包最稳；就「无需自建 CDN 即可选源选版本」而言，在线闭包安装是唯一可落地路径。** 二者共用同一 commit/boot-gate 管线。 |

#### 1.3 关键设计决策：为什么不用 npm CLI（明确排除的 Paperware）

- 设备上 `process.execPath` 不是可 fork 的 node 可执行文件；`node -e ...` / `npm install` / `pnpm add` 均需要 execve，Android 在 `dataDir` 上直接 `EACCES`。
- npm CLI 自身约 100 个包，且依赖 `node-gyp`/lifecycle scripts；0.3.0 闭包里的 4 个带脚本包在设备上全部跳过执行（`@deepseek-ai/dsh-subprocess-local`、`koffi`、`node-pty`、`protobufjs`），它们要么被垫片替换、要么脚本仅用于桌面/原生构建。
- 因此采用「registry HTTP → tarball SRI → 流式解包 → pack-core 重放」的确定性管线，而不是在设备上跑包管理器。

---

### 2. 默认内核升至 0.3.0-rc.4：文件迁移与构建顺序

#### 2.1 需要从 `/tmp/dsh-upgrade` 挪入主工作区的文件

**必挪（4 个源文件 + 2 个由 `sync-plugin.mjs` 生成的 vendor 镜像，即 worktree 的 6 文件 diff）：**

| 相对路径 | 来源与动作 |
|---|---|
| `impl/android/plugin/index.js` | 从 `/tmp/dsh-upgrade` 复制（命名空间导入 + 错误类兜底） |
| `impl/android/plugin/package.json` | 从 `/tmp/dsh-upgrade` 复制（peer 范围放宽） |
| `impl/android/profile/cordis.patch.yml` | 从 `/tmp/dsh-upgrade` 复制（删 `account-controller`） |
| `impl/android/profile/runtime-manifest.json` | 从 `/tmp/dsh-upgrade` 复制（新 roots） |
| `impl/android/profile/node_modules/@dsh-android/sandbox/index.js` + `package.json` | 由 `node impl/tools/sync-plugin.mjs` 从 `impl/android/plugin/` 重新生成（与 worktree diff 逐字节一致），并跑 `sync-plugin.mjs --check` |

**运行期产物（二选一）：**

- 直接复制 `/tmp/dsh-upgrade/impl/android/harness/src/main/assets/runtime.zip`（44,008,417 B, `buildId=e4b5de6d6e21aaa1`）；或
- 在主工作区以 `node impl/tools/pack-runtime.mjs --modules /tmp/dshcli-030 --verify` 重建（结果 `buildId` 必须仍为 `e4b5de6d6e21aaa1`）。**推荐重建**，因为后续 T02 还要往 zip 里注入 `node/updater/` 与 `assets/layers/compat.json`。

**不要挪进仓库**：`/tmp/dshcli-030`（依赖闭包）、`impl/.artifacts/*`（派生报告，不进 git）。`/tmp/dshcli-030` 保留为 `--modules` 或 `DSH_ROOT` 的输入。

#### 2.2 严格顺序（每步都有门禁）

```bash
# 1) 源适配 + vendor 同步
cp /tmp/dsh-upgrade/impl/android/plugin/{index.js,package.json} impl/android/plugin/
cp /tmp/dsh-upgrade/impl/android/profile/{cordis.patch.yml,runtime-manifest.json} impl/android/profile/
node impl/tools/sync-plugin.mjs && node impl/tools/sync-plugin.mjs --check

# 2) 重新打包 + 三道闸门（importGate / bootGate / profile verify）
export PATH=/root/.nvm/versions/node/v24.22.3/bin:$PATH   # --update-manifest 需 Node 24
node impl/tools/pack-runtime.mjs --modules /tmp/dshcli-030 --verify
# 期望：buildId=e4b5de6d6e21aaa1, packages=505, files=20485, zipBytes=44008417

# 3) 构建前一致性校验
node impl/tools/pack-runtime.mjs --check          # buildId 与当前输入一致
node impl/tools/pack-runtime.mjs --gate-boot      # 对落盘 zip 再起一次 harness

# 4) 构建 APK（脚本内部还会查 sync-harness-assets、版本对齐、librg/libpty、Stored zip、16KB 对齐）
bash impl/tools/build_apk.sh flutter release
bash impl/tools/build_apk.sh probe release        # 可选：底层通路回归
```

#### 2.3 风险与缓解

| 风险 | 缓解 |
|---|---|
| APK 升级后 `buildId` 从 `57809cacfa853b42` 变为 `e4b5de6d6e21aaa1`，`RuntimeUnpacker` 整树重解 20,485 文件 / 142.8 MB，冷启动 30–40 s | `goForeground("starting")` 已在解压前调用；`HarnessStatus.STATE_UNPACKING` 驱动进度通知；`needsUnpack()` 决定完整加载清单是否显示 |
| 旧 `RuntimeUnpacker.ensure` 删除 `runtime/` 会抹掉 `dsh-home/.credentials.yaml` 和用户会话 | T03 将其重构为 `KernelLayerManager.prepareFromAsset`，**先迁移 `dsh-home` 用户数据再切换指针**（这也是本需求的前置修复） |
| 0.3.0 移除 `dsh-api-account-controller`，老 cordis.patch.yml 残留会装配失败 | 随 `cordis.patch.yml` 一并替换；并在 T05 加 `--gate-boot` + 真机日志 `plugins` 行校验 |
| `dsh` 0.3.0 的 `dsh-sandbox` 错误类删除影响 0.2 回滚断言 | 兜底类保留，双版本兼容已在 worktree diff 验证 |
| client 半边包数变化导致 13 MB 预算被突破 | `pack-report.json` 的 `client.overBudget` 是硬指标；0.3.0 实测 10.89 MB / 13 MB，未超 |

---

### 3. Android 设备上「选源 + 选版本」的可落地路径

#### 3.1 目录与执行上下文

在线更新在独立进程 `:kernel_updater` 内执行，入口是 `filesDir/updater/updater.js`（从当前 `runtime.zip` 的 `node/updater/` + 适配垫片在首次使用时复制到 `filesDir/updater/`，**与当前激活层解耦**，因此即使回退到 0.2.2 层，更新器本身仍是最新版）。

`NodeRuntime.start` 注入：

```
DSH_UPDATER_JOB      = filesDir/updater/job-<jobId>.json
DSH_UPDATER_STATUS   = filesDir/kernel-update-status.json
DSH_UPDATER_STAGING  = filesDir/layers/staging/<jobId>
DSH_UPDATER_SHIMS    = filesDir/updater/shims
DSH_UPDATER_CATALOG  = filesDir/updater/catalog.json
DSH_UPDATER_RESULT   = filesDir/layers/staging/<jobId>/result.json
TMPDIR               = filesDir/tmp
--max-old-space-size=768   (Updater 专用；harness 仍为 512)
```

#### 3.2 选源（并行探测）

`MirrorProbe.probeMirrors()` 用 `node/installer/fetch.mjs` 的 `httpGet`（`node:https`，自动跟重定向、限长、无 undici 依赖）并行请求 `GET <mirror>/@deepseek-ai%2fdsh`，`accept: application/vnd.npm.install-v1+json, application/json`，单镜像 4 s 超时、AbortSignal 可取消：

- 默认 4 源：`npm 官方` `https://registry.npmjs.org/`、`阿里云 npm 镜像` `https://registry.npmmirror.com/`、`腾讯云` `https://mirrors.cloud.tencent.com/npm/`、`华为云` `https://repo.huaweicloud.com/repository/npm/`；外加可配置的 `registry.aliyun.com/npm/`（实测超时，标 `optional`，探测失败不影响主流程）。
- 返回 `{id, name, url, latencyMs, ok, error, versions, distTags}`；以 `versions` 并集 + `dist-tags` 构建版本列表，并校验 `distTags[tag]` 在各源是否一致（不一致时提示「镜像同步延迟」）。
- 选源策略：默认「自动（最快可用）」；用户可手动锁定任一源；下载阶段**所有包都从同一选定源拉取**，避免跨源 SRI/元数据漂移。

#### 3.3 获取目标版本的完整依赖树（核心实现）

`KernelInstaller.installKernelTree()` 从 `impl/src/installer/` 演进而来，针对「400+ 包完整内核」做 5 处确定性改造：

1. **根集合来自版本兼容清单，而非猜测**：`CompatCatalog.forVersion(version)` 给出该版本的 `runtime-manifest.json`（`roots.live + expression + bundles + entryPackages`）与 client 半边根 + 精确版本钉死表（`compat.json` 随 APK 发布，由打包机 `pack-runtime.mjs --report` 生成）。目前内置 `0.2.2-rc.1`（v02 适配）、`0.3.0-rc.4`（v03 适配）为 `supported`；`0.3.0-rc.5`、`0.4.0-alpha.1` 标 `experimental`，UI 显示「未做真机适配」并需要额外确认。
2. **BFS 解析 + hoist/nest 布局**：沿用 `install.mjs` 的 `nodeModulesDirs / findVisible / chooseSlot / assertNoCycle`；`MAX_PACKAGES` 200 → 1000，`MAX_DEPTH` 24 → 32；`dependencies` + `peerDependencies` + `optionalDependencies` 全部入队（因为 `pack-core.resolveClosure` 会递归这三类，少一个就会在组层时丢包）；`optionalDependencies` 下载失败按平台不匹配忽略并记录 warning。
3. **生命周期脚本**：**一律不执行**（noexec + 无编译器）。对实测 4 个带脚本包建立显式放行表 `@deepseek-ai/dsh-subprocess-local / koffi / node-pty / protobufjs`；其余带 `preinstall/install/postinstall` 或 `gypfile` 的包拒绝并中止，防止静默装入需要原生构建的包。
4. **流式下载与解包，避免 OOM**：tarball 先落 `staging/tarballs/<name>@<ver>.tgz`，`verifyIntegrity(dist)`（sha512 > sha384 > sha256 > sha1，无校验值拒绝）通过后，用 `untar.mjs` 的流式变体 `streamExtractTgz` 边 gunzip 边写 `staging/modules/<rel>`，不再把 256 MB tar 全量驻留内存（现有 `extractTarGz` 是 `gunzipSync` 全缓冲，仅适合单插件）。
5. **可取消**：给 `fetch.mjs` 的 `httpGet` 增加 `signal`，取消时销毁所有在途 socket；每个包解包前检查 `signal.aborted`。

#### 3.4 重放 Android 垫片与版本适配（避免换层后启动崩溃）

这是整个方案最关键的一步，**不重写，直接复用 `pack-core.mjs`**：

```
staging/modules/          ← 从镜像拉取的完整 npm 闭包
  + replayCompat(version) ← 从 compat.json 取对应版本的 profile 三件套与适配覆盖
  + shims/                ← filesDir/updater/shims（pty-shim / react-dom-shim /
                             session-query / @dsh-android/* / intl-polyfill / intl-zh）
  + client pinned tree    ← compat.json 钉死的 client 半边版本
        │
        ▼ pack-core.buildLayerZip({ modulesDir, manifest, shimsDir, clientModulesDir, outZip })
  applyPatches  → @vscode/ripgrep/lib/index.js 指向 DSH_RG_PATH
  PRUNE(19 条)  → sourcemaps / node-pty-upstream / sharp-libvips-linux-x64 /
                  shikijs-langs-unused / react-dom-replaced-by-shim / ripgrep-platform-binaries / ...
  transpileUnicodeRegexInEntries → 34 个文件
  assertRequiredEntries → REQUIRED_ZIP_ENTRIES 全量校验
  computeBuildId → 与构建机同一 sha256 算法（路径 + 内容 + 长度，不含时间戳）
        │
        ▼
  staging/layer.zip  →  解到 staging/layer/  →  runtime.json (schema 1, buildId, files)
```

- **v02 / v03 适配以文件级 overlay 表达**：`assets/layers/profiles/0.2.2-rc.1/{cordis.patch.yml,runtime-manifest.json,adapter-plugin.js}` 与 `assets/layers/profiles/0.3.0-rc.4/...`。其中 v03 的 `adapter-plugin.js` 就是已验证的 `SandboxUnsupportedPolicyError` 命名空间兜底 + peer 放宽；v03 的 `cordis.patch.yml` 无 `account-controller` 行。
- `runtime.json` 为 schema 1，保留 `RuntimeUnpacker.parseManifest` 依赖的 `buildId`/`files` 字段，附加 `dshVersion`、`registry`、`packedBy:"device"`、`zipSha256`（对旧宿主完全向后兼容）。
- **为什么这样最稳**：构建机 `pack-runtime.mjs --verify` 证明过的闭包规则、补丁规则、正则转译、裁剪规则、buildId 算法在设备上原样执行；版本差异全部收敛到 `compat.json` + `profiles/<version>/`，不散落在 JS 分支里。

#### 3.5 预生成层包（离线 / 保底）

宿主侧用同一 `pack-core` 为每个 `supported` 版本产出 `dsh-kernel-<version>-<buildId>.zip`（即 `runtime.zip` 格式，已过 `--verify`），并生成 `assets/layers/prebuilt-index.json`（`version → {url, sha256, buildId, bytes}`）。设备端「导入层包」接受该 zip，也接受 DSHBox 形态的 `.tar.gz/.tgz/.tar/.tar.zst` 及「zip 内含单个层包」；`zst` 用 `zstd` 解包器（若首版不引入 zstd 原生库，则在 UI 明示仅支持 zip/tar.gz/tgz/tar，并在 T05 评估 `libzstd`）。

---

### 4. 层管理与原子切换

#### 4.1 目录布局

```
filesDir/
  runtime.json                    # 兼容旧路径：等于 active 层 manifest 的副本（诊断用）
  layers/
    current.json                  # 原子指针：{active, previous, dshVersion, source, updatedAt}
    current.json.bak              # 提交前备份，用于回滚
    <buildId>/                    # 激活层（不可变）：harness.js, node/, node_modules/,
                                  #   profile/, runtime.json, dsh-home/
    previous/
      dsh/                        # 单份旧层备份（DSHBox parity），最多 1 份
    staging/
      <jobId>/
        modules/  tarballs/  layer.zip  layer/  result.json
  updater/                        # 与层解耦的更新器 bootstrap
    updater.js  pack-core.mjs  kernel-installer.mjs  mirror-probe.mjs
    compat.json  shims/  unicode-regex/
  kernel-update-status.json       # Dart 轮询的唯一状态源（原子替换）
  kernel-update.log               # 实时日志（上限 512 KB，滚动截断）
  workspace/                      # 用户工作区（不动）
  llm_config.json                 # 自定义模型端点（不动）
```

`HarnessService` 不再硬编码 `File(filesDir, "runtime")`，改为 `KernelLayerManager.activeRuntimeDir(this)`；`LlmConfig.dshHome()` 同步改为 `File(KernelLayerManager.activeRuntimeDir(context), "dsh-home")`。**不使用 symlink**：`$DSH_HOME/profiles/android/` 向上找 `node_modules` 依赖真实路径在层目录内，symlink 会因 realpath 解析跳出层而集体 `ERR_MODULE_NOT_FOUND`。

#### 4.2 校验与原子提交

1. **预检**：`StatFs.availableBytes ≥ max(420 MB, uncompressedBytes × 1.35)`；`current.json` 与 active 层 `assertLayout` 完好。
2. **暂存**：全程仅在 `layers/staging/<jobId>/` 写；失败/取消/下次开机直接删该目录，当前层零污染。
3. **真机 boot gate**：`US → HarnessService.ACTION_START(EXTRA_RUNTIME_DIR=staging/layer, EXTRA_BOOT_CHECK=true)`，超时 35 s；判据为 `harness.status.json == running` 且 `harness.endpoint.json` 新鲜（复用 `MainActivity.endpointIsFresh` 语义）。此步用真实 sandbox/ICU/librg/libpty 环境，拦住 99% 的「换层后崩溃」。
4. **提交（仅在上一步 RUNNING 后）**：
   - `ACTION_STOP` 当前 harness；
   - 备份 `current.json → current.json.bak`；
   - 删除旧 `previous/dsh`，`rename(active, previous/dsh)`；
   - 迁移用户数据：把 `active/dsh-home` 中除 `profiles/android/{cordis.yml,cordis.patch.yml,package.json}` 以外的全部文件（含 `.credentials.yaml`、会话/缓存）复制到 `staging/layer/dsh-home`；
   - `rename(staging/layer, layers/<newBuildId>)`；
   - 原子写 `current.json` 并 `fsync`；
   - `ACTION_START` 以正式 active 路径重启 harness。
5. **失败回滚**：任一提交步骤失败 → 从 `previous/dsh` 逆序还原 active、恢复 `current.json.bak`、重启原 harness；日志写明原因。若重启后 30 s 内 `harness.status.json` 仍为 `failed`，自动执行同一回滚一次，UI 显示「新版本启动失败，已自动回退到 <旧版本>」。

#### 4.3 取消、日志、磁盘策略

- **取消**：`kernelCancel` → `:kernel_updater` 收到 `ACTION_CANCEL` 后设 abort 标记并 `Process.killProcess(myPid)`（无子进程，等价于 DSHBox 的进程树 SIGKILL），`KernelLayerManager` 清 `staging/<jobId>`；`current.json` 未动。
- **日志通道**：Node 每行 `console.log/error` → `KernelUpdaterService.onOutput` → 追加 `kernel-update.log` + 刷新 `kernel-update-status.json.logTail`（最近 40 行）；Dart 600ms 轮询 `kernelStatus`，`kernelLog` 取全量（≤256 KB）。
- **空间与清理**：常驻 = active(142.8 MB) + previous(≤142.8 MB) + updater bootstrap(<1 MB)；峰值 + staging(≈350 MB：tarballs 40 + modules 150 + layer.zip 44 + layer 142.8) ≈ 640 MB。策略：① 提交成功后删 `tarballs/`/`modules/`/`layer.zip`，只留 `layer/` 即 active；② 仅保留单份 `previous/dsh`；③ 启动时清理孤儿 `staging/*` 与不被 `current.json`/`previous` 引用的 `layers/<id>`；④ 可用空间 < 1.5 GB 时禁止在线构建并提示「清理旧版本备份」；⑤ 设置页提供手动「清理上一版本备份」。

---

### 5. 设置页 UI 结构与交互

在 `kSettingsSections` 新增 `SettingsSectionSpec('kernel', 'DSH 内核版本', Icons.system_update_alt_outlined, 14)`（order 14 空档，位于「沙箱设置」13 与「内置插件」15 之间）；同时在「通用设置」`kGeneralEntries` 增加 `SettingsEntrySpec(33, 'kernel-version', 'DSH 内核版本')`，点击直接 push `KernelVersionScreen` —— 满足「设置里增加一个界面按钮」。

**`KernelVersionScreen` 结构（全中文，复用 `dsh_tokens.dart` / `SettingsScreen` 卡片样式，零 WebView）**

1. **当前版本卡**：`当前内核 0.3.0-rc.4`、`buildId e4b5de6d6e21aaa1`、安装来源（内置 / 在线 / 离线导入）、占用空间；右侧「检查更新」按钮；底部「回退到上一版本」（仅 `canRollback=true` 时启用）与「清理旧版本备份」。
2. **镜像源区**：单选列表，显示镜像名 + 实测延迟（ms）+ 状态点；默认「自动（最快）」；失败源灰色 + 原因；底部可展开「自定义镜像地址」。
3. **版本列表区**：来自所选镜像 `versions` + `dist-tags` 徽章（`latest/next/alpha`），标注 `已适配` / `实验性` / `当前使用`；右侧动作按钮按 semver 与当前版本比较显示「更新」「回退」「替换」。
4. **降级二次确认**：目标版本 < 当前版本或 `experimental` 时弹 `AlertDialog`：标题「确认回退内核版本？」、正文「将把 DSH 内核从 X 回退到 Y。当前版本会保留为上一版本，可随时切回；回退后运行时将自动重启，未保存的会话可能中断。」、勾选「我已知晓版本差异」后「确认回退」才可点（DSHBox parity）。
5. **离线导入入口**：「导入本地层包」按钮 → `kernelPickLayerFile` 打开系统文件选择器 → 显示文件名/大小 → 走与在线相同的 boot gate + 提交流程；支持 `.zip/.tar.gz/.tgz/.tar`。
6. **任务面板**（进行中/失败常驻显示）：阶段文案、进度条、已下载/总字节、实时日志尾部（等宽字体、可滚动）、「取消」按钮；成功显示「切换成功，运行时已重启」；失败显示可读错误 + 「已保留原版本 / 已自动回退」+「查看完整日志」。

---

### 6. 数据结构与通道接口

#### 6.1 Kotlin ↔ Dart：`MethodChannel('ai.dsh/host')` 新增方法

| 方法 | 入参 | 返回 | 说明 |
|---|---|---|---|
| `kernelStatus` | — | `KernelUpdateStatus.toMap()` | 600ms 轮询，含 `logTail` |
| `kernelProbe` | — | `{mirrors:[...], currentVersion, currentBuildId, cachedAt}` | 并行探测 4 镜像（4–8s），结果缓存 5 min |
| `kernelStartUpdate` | `{version, mirror, confirmDowngrade}` | `{accepted, jobId}` | 主线程立即返回，作业在 `:kernel_updater` |
| `kernelImportLayer` | `{uri}` | `{accepted, jobId}` | ContentResolver 拷贝到 staging |
| `kernelPickLayerFile` | — | `String?` | 复用 `MainActivity` 的 ActivityResult 模式 |
| `kernelCancel` | — | `{cancelled}` | 杀 `:kernel_updater` + 清 staging |
| `kernelRollback` | — | `{accepted}` | `previous/dsh ↔ active` 后重启 harness |
| `kernelCleanup` | — | `{freedBytes}` | 删 `previous/dsh` 与孤儿 staging |
| `kernelLog` | — | `String` | 完整日志（≤256 KB） |

状态 JSON（`kernel-update-status.json` / `kernelStatus` 返回）：

```json
{
  "available": true, "jobId": "u-1234", "phase": "downloading",
  "progress": 42, "message": "正在下载包 (180/408)",
  "currentVersion": "0.3.0-rc.4", "currentBuildId": "e4b5de6d6e21aaa1",
  "targetVersion": "0.3.0-rc.5", "targetBuildId": null,
  "mirror": "https://registry.npmmirror.com/",
  "bytesDownloaded": 18454937, "bytesTotal": 44008417,
  "logTail": ["..."], "error": null, "canRollback": true, "updatedAt": 1730000000000
}
```

`phase` 枚举：`idle | probing | resolving | downloading | extracting | packing | verifying | switching | booting | done | failed | cancelled`。

#### 6.2 Node ↔ Kotlin：作业文件与结果文件

`job-<jobId>.json`（Kotlin 写，Node 读）：

```json
{
  "schema": 1, "jobId": "u-1234", "mode": "online|offline|probe",
  "targetVersion": "0.3.0-rc.4", "mirror": "https://registry.npmmirror.com/",
  "offlineFile": "/data/user/0/.../files/layers/staging/u-1234/import",
  "stagingDir": "/data/user/0/.../files/layers/staging/u-1234",
  "statusFile": "/data/user/0/.../files/kernel-update-status.json",
  "catalogFile": "/data/user/0/.../files/updater/compat.json",
  "shimsDir": "/data/user/0/.../files/updater/shims"
}
```

`result.json`（Node 写，Kotlin 读）：

```json
{
  "ok": true, "buildId": "e4b5de6d6e21aaa1", "dshVersion": "0.3.0-rc.4",
  "layerDir": ".../staging/u-1234/layer", "files": 20485,
  "packages": 505, "zipBytes": 44008417, "registry": "...", "warnings": []
}
```

`compat.json` 由 T01/T02 随 APK 发布，`versions` 键为 dsh 版本，值为 `{status:"supported|experimental", manifest, profile, adapter, prebuilt?}`。

#### 6.3 Unix socket JSON 桥（`:harness` ↔ Flutter）

**不新增命令**：更新期间 `:harness` 可能被停止/重启，更新通道走 `ai.dsh/host` + 状态文件；`bridge-server.mjs` 与 `harness.js` 仅需保证 `DSH_HARNESS_DIR` 指向激活层时 `node/host/*` 与 `node_modules/*` 解析不变（已由 `pack-core` 的 `REQUIRED_ZIP_ENTRIES` 与 `assertLayout` 守住）。

---

### 7. Anything UNCLEAR / 需要主理人或产品确认

1. **「阿里镜像」具体指哪个地址**：本环境 `registry.aliyun.com/npm` 超时，`registry.npmmirror.com`（阿里运维，也是本仓 `installer/registry.mjs` 的默认源）可用。设计按 npmmirror 作为阿里源，同时把 `registry.aliyun.com/npm` 列为可选自定义源。
2. **0.3.0-rc.5 / 0.4.0-alpha.1 的适配是否在本期范围**：`next` 与 `alpha` 已有版本，但没有适配验证证据（`dsh-sandbox`、cordis patch 可能再变）。设计将其标为 `experimental` 并允许「尝试 + boot gate 失败自动回退」；若产品要求只提供已验证版本，把 `compat.json` 中这两项删掉即可。
3. **预生成层包的托管地址**：在线路径不依赖自建 CDN；若启用「预生成层包下载」保底通道，需要确认托管位置（GitHub Releases / 对象存储 / 项目服务器）及签名策略。离线文件导入不依赖托管。
4. **`.tar.zst` 支持**：DSHBox README 列出 zst；本仓目前无 zstd 原生库。首版建议支持 `.zip/.tar.gz/.tgz/.tar`（覆盖 APK 同源层包与绝大多数导出形态），zst 作为 T05 可选项评估 `libzstd.so`。
5. **在线更新的最长可接受时长**：完整树 400+ 包在移动网络下预计 10–25 分钟；前台服务通知与进度已设计，但需产品确认是否设置单任务硬超时（建议 30 分钟）。

---

## Part B：任务分解

### 8. 依赖包

**Node（构建机 + 设备端共用，均已在本仓依赖中，无需新增第三方包）：**
- `semver@^7`（通过 `pack-runtime.mjs` 的 `resolveClosure` 与 `installer/registry.mjs` 使用，已在运行时闭包内）
- `node:https / node:http / node:zlib / node:crypto / node:fs`（Node 24.20.0 内置；`node:https` 是设备端唯一网络栈，避开嵌入式 undici 的不确定性）

**Android / Flutter（现有依赖即可）：**
- Kotlin：AndroidX Core、Coroutines（已在 `MainActivity` 使用）、`java.util.zip`（`ZipFile`/`ZipInputStream`）、`android.os.StatFs`
- Flutter：`flutter/services`（`MethodChannel`）、现有 `dsh_tokens.dart` / `brand_mark.dart` 设计体系

> 不引入 npm、pnpm、zstd Java 库、WebView 或任何新网络框架。

### 9. 任务列表（按依赖顺序，5 个任务）

#### T01 — 默认内核 0.3.0-rc.4 基线升级与版本兼容清单（P0，无依赖）
- **目标**：把默认内核升到 0.3.0-rc.4，建立 `compat.json` 与按版本的 profile/manifest 基线。
- **源文件**：
  - `impl/android/plugin/index.js`、`impl/android/plugin/package.json`
  - `impl/android/profile/cordis.patch.yml`、`impl/android/profile/runtime-manifest.json`
  - `impl/android/profile/node_modules/@dsh-android/sandbox/index.js`、`impl/android/profile/node_modules/@dsh-android/sandbox/package.json`（由 `sync-plugin.mjs` 生成）
  - `impl/android/harness/src/main/assets/runtime.zip`（buildId `e4b5de6d6e21aaa1`）
  - `impl/android/profile/layers/compat.json`、`impl/android/profile/layers/profiles/0.2.2-rc.1/*`、`impl/android/profile/layers/profiles/0.3.0-rc.4/*`
- **验收**：`sync-plugin.mjs --check`、`pack-runtime.mjs --check/--gate/--gate-boot/--verify` 全绿；`build_apk.sh flutter release` 通过；真机首启 `harness.log` 出现 `extracted buildId=e4b5de6d6e21aaa1` 且 `plugins` 行 active≈160。

#### T02 — 共享打包核心与设备端在线闭包安装器（P0，依赖 T01）
- **目标**：抽出 `pack-core.mjs`，实现镜像探测、400+ 包流式安装、垫片重放、层包构建与 bootstrap 同步。
- **源文件**：
  - `impl/tools/pack-core.mjs`（从 `impl/tools/pack-runtime.mjs` 抽出纯函数）、`impl/tools/pack-runtime.mjs`（改为薄封装）、`impl/tools/sync-updater-assets.mjs`
  - `impl/src/installer/fetch.mjs`（加 `signal` 取消）、`impl/src/installer/untar.mjs`（加流式子集 `streamExtractTgz`）、`impl/src/installer/registry.mjs`（可选：abort 透传）
  - `impl/src/updater/{updater.js,mirror-probe.mjs,kernel-installer.mjs,compat.mjs}`、`impl/src/updater/bundle/`（由 sync-updater-assets 注入 pack-core + unicode-regex）
  - `impl/android/harness/runtime-src/node/updater/*`（`sync-harness-assets.mjs` 产物）
- **验收**：宿主 `pack-runtime.mjs --verify` 产出的 `buildId` 与抽出前完全一致（字节级等价）；用 Node 24 在模拟 staging 目录跑 `updater.js --mode online --target 0.3.0-rc.4 --mirror registry.npmmirror.com` 生成 `runtime.json.buildId == e4b5de6d6e21aaa1`，`importGate`/`bootGate` 通过。

#### T03 — Kotlin 层管理、原子切换与 `:kernel_updater` 服务（P0，依赖 T01、T02）
- **目标**：替换 `RuntimeUnpacker` 的单树假设，实现 layers/current/previous/staging、boot gate、回滚、取消与 HostChannel。
- **源文件**：
  - `impl/android/harness/src/main/java/ai/dsh/harness/kernel/{KernelLayerManager.kt,KernelUpdaterService.kt,KernelUpdateStatus.kt,LayerInfo.kt}`
  - `impl/android/harness/src/main/java/ai/dsh/harness/RuntimeUnpacker.kt`（委托 `prepareFromAsset`）、`HarnessService.kt`（`activeRuntimeDir` + `EXTRA_RUNTIME_DIR/EXTRA_BOOT_CHECK`）、`LlmConfig.kt`（`dshHome` 跟随激活层）
  - `impl/android/harness/src/main/AndroidManifest.xml`（声明 `:kernel_updater` 前台服务）
  - `impl/app/android/app/src/main/kotlin/ai/dsh/app/MainActivity.kt`（`HostChannel` 新增 9 个 `kernel*` 方法与文件选择 ActivityResult）
- **验收**：单测覆盖 `assertLayout`、用户数据迁移、commit 回滚、孤儿清理；真机完成一次 0.3.0-rc.4 ↔ 0.2.2-rc.1 切换并验证 `.credentials.yaml` 未丢。

#### T04 — 设置页内核版本界面与 Dart 通道客户端（P1，依赖 T01、T03）
- **目标**：在设置中新增入口与完整版本管理界面（选源、选版本、降级二次确认、离线导入、进度/日志/取消/回退）。
- **源文件**：
  - `impl/app/lib/kernel_client.dart`、`impl/app/lib/kernel_version_screen.dart`
  - `impl/app/lib/settings_screen.dart`（新增 `'kernel'` 分区 + 通用设置 `'kernel-version'` 条目 + 跳转）
  - `impl/app/lib/settings_i18n.dart`（如需文案键）、`impl/app/test/kernel_version_screen_test.dart`
- **验收**：`flutter test` 通过；窄屏/宽屏均可操作；降级路径必须经过二次确认才有「确认回退」可点。

#### T05 — 端到端门禁、离线导入与回归验证（P1，依赖 T02、T03、T04）
- **目标**：补齐离线层包导入（含 zip 内含层包）、CI 门禁与全链路回归。
- **源文件**：
  - `impl/tools/kernel-layer.test.mjs`（pack-core 同源性与 compat 覆盖测试）、`impl/tools/build_apk.sh`（加 `pack-core --check`、`compat.json` 校验）、`impl/tools/apk-boot-check.mjs`（核对 `buildId`）
  - `impl/android/harness/src/test/java/ai/dsh/harness/kernel/KernelLayerManagerTest.kt`
  - `impl/app/test/kernel_client_test.dart`
  - `impl/src/updater/kernel-installer.mjs`（离线格式识别分支补强）
- **验收**：在线更新、离线导入、取消、降级、回滚、清理六条路径全通；磁盘峰值 ≤ 700 MB；自动回退在人为注入坏层时生效。

### 10. 共享约定

1. **层包唯一格式**：zip，根下必须有 `runtime.json`（`schema: 1`, `buildId`, `files`）、`harness.js`、`node/host/bridge-server.mjs`、`node_modules/@deepseek-ai/dsh`、`node_modules/@deepseek-ai/dsh-client-connection`、`profile/{cordis.yml,cordis.patch.yml,package.json}`；`buildId` 由 `pack-core.computeBuildId` 生成，与构建机一致。
2. **激活指针唯一真源**：`filesDir/layers/current.json`；任何启动路径（首启、APK 升级、在线切换、离线导入、回滚）都经 `KernelLayerManager.activeRuntimeDir()` 取目录，禁止直接 `File(filesDir, "runtime")`。
3. **用户数据白名单迁移**：`$DSH_HOME` 内除 `profiles/android/{cordis.yml,cordis.patch.yml,package.json}` 外全部随层切换迁移；`filesDir/workspace` 与 `llm_config.json` 永不触碰。
4. **原子写**：所有指针/状态 JSON 均 `tmp + rename`；失败时保留 `.bak` 并能逆序回滚。
5. **通道约定**：所有 `ai.dsh/host` 的 `kernel*` 方法返回 `Map<String, Any?>`，错误用 `{ok:false,error:"中文原因"}` 或 Flutter `PlatformException`，不抛原始 Java 栈给 UI；状态轮询 600ms；`logTail` ≤ 40 行、全量日志 ≤ 256 KB。
6. **版本兼容约定**：`compat.json` 中 `supported` 的版本必须通过 `pack-runtime --verify` + 真机 boot gate；`experimental` 必须经过降级/实验性二次确认和 boot gate 自动回退。
7. **取消语义**：取消只影响 `layers/staging/<jobId>`，永不修改 `current.json`；`kernelCancel` 必须能在 2 s 内终止在途 HTTP。
8. **零 WebView / 零 execve**：设备上不启动任何外部二进制；所有 JS 都在 `NodeRuntime.start` 的 libnode 进程内执行。

### 11. 任务依赖图

```mermaid
graph LR
    T01["T01 默认内核 0.3.0-rc.4 + compat 基线"] --> T02["T02 pack-core + 设备端在线安装器"]
    T01 --> T03["T03 Kotlin 层管理 + KernelUpdaterService"]
    T02 --> T03
    T01 --> T04["T04 设置页 UI + KernelClient"]
    T03 --> T04
    T02 --> T05["T05 门禁 / 离线导入 / 回归"]
    T03 --> T05
    T04 --> T05
```
