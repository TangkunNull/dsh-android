# 发布清单

> APK 不入库（`out/*.apk` 在 `.gitignore` 内），由 GitHub Releases 分发。
> 装机先看这张表，不要靠文件名猜。

## 1. 当前版本

| 制品 | 体积 | versionCode | libnode | 下载 |
|---|---|---|---|---|
| `dsh-android-0.1.59-release.apk` | 80 MB | 55 | full（small-icu） | 本地待测（未发布） |
| `dsh-android-0.1.58-release.apk` | 80 MB | 54 | full（small-icu） | 本地待测（未发布） |
| `dsh-android-0.1.57-release.apk` | 80 MB | 53 | full（small-icu） | 本地待测（未发布） |
| `dsh-android-0.1.56-release.apk` | 80 MB | 52 | full（small-icu） | 本地待测（未发布） |
| `dsh-android-0.1.55-release.apk` | 80 MB | 51 | full（small-icu） | 本地待测（未发布） |
| `dsh-android-0.1.54-release.apk` | 80 MB | 50 | full（small-icu） | [Release v0.1.54](https://github.com/TangkunNull/dsh-android/releases/tag/v0.1.54) |
| `dsh-android-0.1.53-release.apk` | 80 MB | 47 | full（small-icu） | 本地待测（未发布） |
| `dsh-android-0.1.52-release.apk` | 80 MB | 47 | full（small-icu） | 本地待测（未发布） |
| `dsh-android-0.1.51-release.apk` | 80 MB | 47 | full（small-icu） | 本地待测（未发布） |
| `dsh-android-0.1.50-release.apk` | 80 MB | 46 | full（small-icu） | 本地待测（未发布） |
| `dsh-android-0.1.49-release.apk` | 80 MB | 45 | full（small-icu） | 本地待测（未发布） |
| `dsh-android-0.1.48-release.apk` | 80 MB | 44 | full（small-icu） | 本地待测（未发布） |
| `dsh-android-0.1.47-release.apk` | 80 MB | 43 | full（small-icu） | 本地待测（未发布） |
| `dsh-android-0.1.46-release.apk` | 80 MB | 42 | full（small-icu） | 本地待测（未发布） |
`dsh-android-0.1.45-release.apk` | 80 MB | 41 | full（small-icu） | 本地待测（未发布） |
`dsh-android-0.1.44-release.apk` | 80 MB | 40 | full（small-icu） | 本地待测（未发布） |
`dsh-android-0.1.43-release.apk` | 80 MB | 39 | full（small-icu） | 本地待测（未发布） |
`dsh-android-0.1.42-release.apk` | 80 MB | 38 | full（small-icu） | 本地待测（未发布） |
`dsh-android-0.1.41-release.apk` | 80 MB | 37 | full（small-icu） | 本地待测（未发布） |
| `dsh-android-0.1.40-release.apk` | 80 MB | 36 | full（small-icu） | 本地待测（未发布） |
`dsh-android-0.1.39-release.apk` | 80 MB | 35 | full（small-icu） | 本地待测（未发布） |
`dsh-android-0.1.38-release.apk` | 80 MB | 34 | full（small-icu） | 本地待测（未发布） |
`dsh-android-0.1.37-release.apk` | 80 MB | 33 | full（small-icu） | 本地待测（未发布） |
`dsh-android-0.1.36-release.apk` | 79 MB | 32 | full（small-icu） | 本地待测（未发布） |
`dsh-android-0.1.35-release.apk` | 79 MB | 31 | full（small-icu） | 本地待测（未发布） |
`dsh-android-0.1.34-release.apk` | 79 MB | 30 | full（small-icu） | 本地待测（未发布） |
`dsh-android-0.1.33-release.apk` | 79 MB | 29 | full（small-icu） | 本地待测（未发布） |
`dsh-android-0.1.31-release.apk` | 79 MB | 27 | full（small-icu） | 本地待测（未发布） |
| `dsh-android-0.1.30-release.apk` | 79 MB | 26 | full（small-icu） | 本地待测（未发布） |
| `dsh-android-0.1.29-release.apk` | 78 MB | 25 | full（small-icu） | 本地待测（未发布） |
| `dsh-android-0.1.27-release.apk` | 78 MB | 23 | full（small-icu） | 本地待测（未发布，运行时闭包不完整，勿用） |
| `dsh-android-0.1.26-release.apk` | 73 MB | 22 | full（small-icu） | 本地待测（未发布） |
| `dsh-android-0.1.25-release.apk` | 73 MB | 21 | full（small-icu） | 本地待测（未发布） |
| `dsh-android-0.1.24-release.apk` | 73 MB | 20 | full（small-icu） | [Release v0.1.24](https://github.com/TangkunNull/dsh-android/releases/tag/v0.1.24) |
| `dsh-probe-0.1.17-release.apk` | 54 MB | 13 | full（small-icu） | 本地产出（未发 Release） |

主应用（`com.dshandroid.ai`，0.1.54 起；此前为 `ai.dsh.app`）：Flutter 原生 UI，桌面名称 **DSH Android**，连同一套 harness，是最终交付形态。
探针版（`ai.dsh.probe`）：点「生成报告」，导出环境与启动日志，用于没有 adb 时定位问题。

产物命名：主应用 `dsh-android-<版本>-release.apk`，探针 `dsh-probe-<版本>-release.apk`。
两者 versionName / versionCode 始终对齐（0.1.59 / 55）；主应用包名 0.1.54 起为 `com.dshandroid.ai`（此前 `ai.dsh.app`；旧版无法覆盖升级），避免"哪个包对应哪次修复"说不清。
0.1.18 起只重打主应用：改动在 Flutter / Kotlin 壳层与 host 桥，探针包无需重出。
运行时的 buildId 是 `57809cacfa853b42`（0.1.59 起；`runtime.zip` 41.68 MB）——本版改了 profile（permission 始终挂载、非 Landlock 用 `@dsh-android/shell-mode` 提供 `sandboxMode`），覆盖安装后首次启动会重解包一次（30~40 秒，属预期），随后进入首次启动界面完成能力检测与沙箱安装。
minSdk 28（Android 9+），arm64-v8a。

## 2. 台账

| 文件 | 体积 | SHA-256 | versionCode | 运行时 buildId |
|---|---|---|---|---|
| `dsh-android-0.1.59-release.apk` | 80 MB | `c3868294119d908447cd4bbe5c3e2110916d3fddc5aab32d55e8728301bf4313` | 55 | `57809cacfa853b42` |
| `dsh-android-0.1.58-release.apk` | 80 MB | `93a446fc63f8c3fce0fa378cf49a99575a27756d31eb254d4854803f37a8c4bd` | 54 | `68415b17ed430719`（未变） |
| `dsh-android-0.1.57-release.apk` | 80 MB | `87fbba60be8d9c4d74b58f6b0c518ba74d0149c7cf2a5a9bfeac1d68ad27b03d` | 53 | `68415b17ed430719` |
| `dsh-android-0.1.56-release.apk` | 80 MB | `e35a12d9f25ddc2b9854cd184ce145de3e396cf9723934cc05bd18a6afc0e149` | 52 | `5d81e8cf119bd8f4` |
| `dsh-android-0.1.55-release.apk` | 80 MB | `0a39448353d3351d7d902f1e6cf24dd35d12d3651ddb03aa80fa888f91ee3d95` | 51 | `b10d51dd75b3e422` |
| `dsh-android-0.1.54-release.apk` | 80 MB | `cbddd93c2079bebcae7490c055742ec79cb67a3e9b1b950950ac78b6a6c82394` | 50 | `703ae2e03cf51167`（未变） |
| `dsh-android-0.1.53-release.apk` | 80 MB | `cd3700337ec92fa59d3fb06c2a3c606aa7c9ee3dfd34edba9247c9c9512774e3` | 47 | `703ae2e03cf51167`（未变） |
| `dsh-android-0.1.52-release.apk` | 80 MB | `e487b3570dac0dd1fda428b0179429ea5748ec96d677250bfed1ebc2875a66a1` | 47 | `703ae2e03cf51167`（未变） |
| `dsh-android-0.1.51-release.apk` | 80 MB | `d4529a2cc313b7df0f6e3731d3410601628631596762962a86f7b204a2427f0a` | 47 | `703ae2e03cf51167` |
| `dsh-android-0.1.50-release.apk` | 80 MB | `c9fa40df1dcc79e2be16c5ff90c769449528f6ab2f455e713c7d4594b485eac2` | 46 | `8e35020d45bfccae`（未变） |
| `dsh-android-0.1.49-release.apk` | 80 MB | `9a55d1e078c9521e58623d9d363ac822b2b3844e23697ad0f1d74b0abbd742cc` | 45 | `8e35020d45bfccae`（未变） |
| `dsh-android-0.1.48-release.apk` | 80 MB | `60e91de86ca20ee65f89d1e8a86fd7b9f453caf51de57e3ca70a2c1e52ef1da8` | 44 | `8e35020d45bfccae` |
| `dsh-android-0.1.47-release.apk` | 80 MB | `6afab03f5f0594124ece7bcc09aaebc9d9d222fc402df0e2600e4e0f2d351118` | 43 | `625f3307131ef892`（未变） |
| `dsh-android-0.1.46-release.apk` | 80 MB | `b4670a7413d43c8901142534fb351c3b8dd0694fb43566c24610a34fa3572399` | 42 | `625f3307131ef892` |
| `dsh-android-0.1.45-release.apk` | 80 MB | `281723d5914364835a2f50f0baed3412bb5ec4c235b9bff2fa9ef85256b17f3e` | 41 | `afd90ef206797b9c` |
| `dsh-android-0.1.44-release.apk` | 80 MB | `5c9c3f27f97b9407edd5fcc00bf836de42eeb7085a05bb04f9d56d3a690fd0b2` | 40 | `01cbf59d733263dc` |
| `dsh-android-0.1.43-release.apk` | 80 MB | `f8584376c5bdcf5ec18c5fe0b9565e8ac1d1b7ec807dbfce5ad0b45090ebf451` | 39 | `4043708568b4420d`（未变） |
| `dsh-android-0.1.42-release.apk` | 80 MB | `0c2367d93f77920e48f758d4457b0913b527a9efe824a3f7dad1601977f0619c` | 38 | `4043708568b4420d`（未变） |
| `dsh-android-0.1.41-release.apk` | 80 MB | `62b10d6c9dd924355581344760d100f49c8d1a762a536db4eb9d1864fb910255` | 37 | `4043708568b4420d`（18331 文件） |
| `dsh-android-0.1.40-release.apk` | 80 MB | `cc1f6fa3ab68bf6cb55f3b175783ebf2ac507824564538421d2a91f3b55b899d` | 36 | `7b3db7be7bad32bb` |
| `dsh-android-0.1.39-release.apk` | 80 MB | `4bd2981bc0f3e653beedc1b255f9be3634972b334600e6fbd8449c29156570e6` | 35 | `87902de1aaabb20c` |
| `dsh-android-0.1.38-release.apk` | 80 MB | `7be4427dcc536ac5ea932c8f1ca97af15f7d6d1f8c77c56599291affdc5fbcbf` | 34 | `471c61f1803b847f` |
| `dsh-android-0.1.37-release.apk` | 80 MB | `0470ab66be08620cd2a97d34f1215f3a883704ac7e3f21713a0b24e9d809792d` | 33 | `74de401eacaeeab6` |
| `dsh-android-0.1.36-release.apk` | 79 MB | `48c635ecb0635540e19305132c8b74eff31f89f0d5d0467d57d4fd70389e4258` | 32 | `118b71c72a7885a8`（18047+ 文件） |
| `dsh-android-0.1.35-release.apk` | 79 MB | `9c202dd6c727b3ff1878492b48859c9217b88f011d19e04a20136b366d1eeb9b` | 31 | 见包内 runtime.json |
| `dsh-android-0.1.34-release.apk` | 79 MB | `ef60eff30fb5081e1acf2e4c20a0c598c325d796a91b6af80d08d80d988f8dc6` | 30 | `fa5bfc870d4a5d98`（18047 文件） |
| `dsh-android-0.1.33-release.apk` | 79 MB | `6eb4316bc4d99ca9931434acdc43b69dcb665d38e0bd536abd553080a6716cad` | 29 | `26f69585c6d36c4c`（18047 文件） |
| `dsh-android-0.1.32-release.apk` | 79 MB | `a577e0fb6b1c6c61490662f2a08c9e9d3e2a11af80334d747d6b11a9385cca4c` | 28 | `3085a04b7e086766`（17943 文件） |
| `dsh-android-0.1.31-release.apk` | 79 MB | `0966147def5551924eaa44a6080010310504db0df4320a0c96da5b76326afd89` | 27 | `3085a04b7e086766`（17943 文件，未重解包） |
| `dsh-android-0.1.30-release.apk` | 79 MB | `3aed73cf1b3f3cca88180e8625d6d6d03b9bb3d45f6342e0d1c0ec8f79e34230` | 26 | `3085a04b7e086766`（17774 文件） |
| `dsh-android-0.1.29-release.apk` | 78 MB | `237131830b826176aad49e7ff5e0aa36848c1fad14fc0dbf389a6e4d40f14fed` | 25 | `a9f2c267d40e808d`（17774 文件） |
| `dsh-android-0.1.27-release.apk` | 78 MB | `254efca9fcfca9390cec48c43db2628f6115687447aabdd126b47bd4135112fd` | 23 | `a87c63610e157f72`（17710 文件） |
| `dsh-android-0.1.26-release.apk` | 73 MB | `2f31aefe45c67aa9deb687f851eeeb4d2f8b85f7e02a2e68d50edb0e8ceb86fa` | 22 | `2944f33cca95ae26`（17710 文件） |
| `dsh-android-0.1.25-release.apk` | 73 MB | `f11714901ad860ca67586fa746e049fa8c9650944c4d5f1dd21c9c009a3ca436` | 21 | `8dea81ae75f731d1`（17710 文件） |
| `dsh-android-0.1.24-release.apk` | 73 MB | `be4caae99405ccf2c14f22255f28d24295b5f3b0212fd5c5e1f5f5f35eda2474` | 20 | `edbb393520aedf1f`（17698 文件） |
| `dsh-android-0.1.23-release.apk` | 73 MB | `961f84fb6133029a3fbd877cdd1da458f653b9b9483f9bdfa95e78cf7bac54bb` | 19 | `edbb393520aedf1f`（17698 文件） |
| `dsh-android-0.1.22-release.apk` | 73 MB | `ea05e2e08e472ef56e315c99fe7a1e282737e4f4bc68f42f8400a54aeeb26cbf` | 18 | `4ecb93f5e4566766`（**已损坏，勿装**：runtime 缺 react-reconciler，启动必失败） |
| `dsh-android-0.1.21-release.apk` | 73 MB | `e1c4596ab15790bcd81e323bc06e96f9a5fce2b19df1c51cf6d26896c772e482` | 17 | `4ecb93f5e4566766`（**已损坏，勿装**：解包器父目录缺失，启动必失败） |
| `dsh-android-0.1.20-release.apk` | 63 MB | `4249dcd575b1e97cfecdd9d3fa11b12761bd04e5aaed6c735e4565a6fecdc443` | 16 | `cb897b8cef4df269`（16433 文件） |
| `dsh-android-0.1.19-release.apk` | 63 MB | `ec7333f4b56a68acb2e8c3c8ed42919927cd7053aff8405e309604176257b5b3` | 15 | `8100fb8ec3fc5af7`（16433 文件） |
| `dsh-android-0.1.18-release.apk` | 63 MB | `a9a710a5b938662a1771bff9528937c429604e5284e3629a0ca14af059381d3c` | 14 | `8100fb8ec3fc5af7`（16433 文件） |
| `dsh-android-0.1.17-release.apk` | 63 MB | `c4069ec7ff8e77460d072d9aee95cdc3077601542308c235c4858457bf8ae9f0` | 13 | `8100fb8ec3fc5af7`（16433 文件） |
| `dsh-probe-0.1.17-release.apk` | 54 MB | `1a966f74bca0fc70426f171ee50a612ab5c7a7ec763f930079a775c7f12c3cec` | 13 | `8100fb8ec3fc5af7`（16433 文件） |

### 0.1.59 改了什么

修复无内核沙箱设备的「权限」读取失败；彻底只走 Linux 沙箱；首次启动界面整合系统能力检测与沙箱安装；修复 dpkg 中断安装失败：

| 项 | 内容 |
|---|---|
| 权限读取修复 | 以前 `DSH_SANDBOX_ANDROID !== 'landlock'` 时 `@deepseek-ai/dsh-permission-presets` 不挂载，`permissionPresets/catalog` 端点不存在 → 通用设置→权限「读取失败」。现在该插件始终挂载；非 Landlock 用新插件 `@dsh-android/shell-mode`（`LocalShellModeExecutor` 继承 `LocalBashExecutor`）暴露 `sandboxMode = sandboxPolicy.defaultMode`，满足上游构造前置；三档权限（仅可查看/工作区内修改/完全权限）可读可写，`settings/mutate` 的 `permission.defaultPreset` 生效；文件写入围栏仍由 `fs-sandbox` 执行 |
| 只用沙箱 | `sandbox_shell.c` 未安装/未就绪/缺 proot 或 loader 时不再 exec `/system/bin/sh`，改为中文报错并 exit 127；`BashShim` 缺垫片不建链接并删除旧 `runtime/bin/bash` 链接；`pty.open(sandbox:true)` 缺垫片返回 `pty-sandbox-unavailable` 错误并在工作台终端显示；Node `PATH` 收窄为仅 `runtime/bin`；设置→沙箱设置移除「启用 Linux 沙箱」开关；旧 `enabled:false` 配置自动迁移强制启用 |
| 首次启动界面 | `BootScreen` 首次启动（需要解包，或未写 `onboarding.firstRunSetupDone` 且沙箱可用）显示完整清单：既有「检测系统能力」等九步 + 新增「安装 Linux 沙箱」步骤（下载中 xx% / 解压中 / 安装 git / Python… / 已就绪）；自动开始安装，失败显示错误 +「重试」「稍后再说」；启动完成且沙箱就绪才进入主界面并写入 `firstRunSetupDone`。权限引导页移除 Linux 沙箱卡片与自动安装，只保留通知/无障碍/电池优化 |
| dpkg 修复 | `SandboxManager` 安装命令在 apt 前先执行 `dpkg --configure -a` 与 `apt-get -f install -y`，修复上次被取消/中断留下的 dpkg interrupted；`.dsh-base` 重试路径无需重新下载 |
| 测试 | Flutter 862 passed / 3 skipped / 0 failed；Kotlin harness 79；Node 权限/垫片/pty 49 + 17；`flutter analyze` 仅原 2 条 info；runtime buildId `57809cacfa853b42` |

### 0.1.58 改了什么

聊天右侧工作台对齐原版（加文件与预览）+ 左侧栏「沙箱文件」管理器 + 设置「沙箱设置」分区：

| 项 | 内容 |
|---|---|
| 右侧工作台 | `workspace_panel.dart` 去掉「状态」tab，固定「终端 / 文件」；文件 tab 是工作区只读懒加载目录树（自动刷新 4s、重新读取、空/错/截断态、目录展开缓存）；点文件追加预览 tab（等宽文本 / 图片 / 不支持查看器提示，可多开、重复点复用、带关闭）；切到终端 tab 或 App 退后台暂停轮询 |
| 左侧栏入口 | 侧栏面板列表在「自动化任务」与「更多」之间新增「沙箱文件」（`panel-sandbox-files`）；设置里可切换为收进「更多」菜单（`sidebar.sandboxFilesInMore`，`more-sandbox-files`）；宽屏主区切换、窄屏压栈 |
| 沙箱文件管理器 | 新 `sandbox_files_screen.dart`：三个根（工作区 / 沙箱系统 rootfs / 手机存储）、路径栈与上级、排序（名称/大小/时间）、新建文件夹、重命名、删除二次确认、属性、文本/图片预览、空/错/截断态与重试；rootfs 走虚拟 chroot 解析（绝对符号链接留在 rootfs 内、40 跳防环），删除符号链接只删链接本身；原生 `SandboxFs` 经 `ai.dsh/host` `sandboxFsList/Read/Stat/Mkdir/Rename/Delete` |
| 设置沙箱分区 | 设置侧栏新增「沙箱设置」（order 13）：「Linux 沙箱」状态/下载/取消/重试/删除卡 + 配置：启用开关（关闭后终端与 AI bash 回退系统 sh，Debian 保留）、终端默认目录（`/root` / 工作区）、APT 源（阿里云/清华/官方）、DNS（默认/阿里/114/Google）、时区（上海/UTC）、侧栏入口（侧栏/更多）、打开沙箱文件；配置存 `filesDir/sandbox_config.json` 并写 `sandbox_config.env` 给 C 垫片按次读取，改源/DNS/时区立即应用到 rootfs |
| 垫片 | `sandbox_shell.c` 读 `DSH_SANDBOX_CONFIG`：`ENABLED=0` 回退 `/system/bin/sh`；`DEFAULT_CWD=workspace` 且未指定目录时 `-w <workspace>`；其余保持原逻辑 |
| 测试 | Kotlin 73（+25）；Node sandbox-shell 6；Flutter 858 passed / 3 skipped / 0 failed（+28）；`flutter analyze` 仅原 2 条 info |

### 0.1.57 改了什么

两个沙箱插件在 DSH 里显示名分开：

| 项 | 内容 |
|---|---|
| `@dsh-android/sandbox` | 新增 `locale/zh.json`、`en.json`：标题「命令隔离（Landlock）」（英文 `Command Isolation (Landlock)`），说明只做内核 Landlock 写入范围限制、不提供 Linux 用户空间；package exports 补 `./locale/*.json`，sync-plugin 与 pack-runtime 收录 |
| `@dsh-android/linux-sandbox` | 保持「Linux 沙箱」不变 |
| 其它 | 服务名与行为均未改（`ctx.sandbox` vs `ctx.linuxSandbox`）；runtime buildId `68415b17ed430719`；Node 30 项相关测试通过 |

### 0.1.56 改了什么

沙箱进入首启默认下载流程 + 做成 DSH 插件（通过 `@dsh-android/linux-sandbox` 与 DSH 连接）：

| 项 | 内容 |
|---|---|
| 首启默认下载 | 权限引导页新增「Linux 沙箱」卡片，开关默认 ON；点完成/稍后/关闭时写 `onboarding.sandboxFirstRunHandled` 并按开关触发后台安装（页内状态读到前点完成也不漏装）；已过引导的老用户升级后首次启动自动安装一次（先落盘标记、只一次、失败不自动重试）；删除后不再自动装；设置→通用设置「Linux 沙箱」保留重试/删除 |
| DSH 插件 | 新增 `@dsh-android/linux-sandbox`（Cordis 插件 `linux-sandbox`，provide `linuxSandbox` 只读状态服务：ready/installed/rootfs/workspace/proot/shell/distro），profile insert 挂载；带 `locale/zh.json`/`en.json` 元信息，设置→内置插件库存会显示「Linux 沙箱」；只读，不含命令/文件操作 |
| 打包 | profile 空壳包 + `src/linux-sandbox/plugin.mjs` 进 runtime.zip；pack-runtime 增必检条目；新 runtime buildId `5d81e8cf119bd8f4` |
| 测试 | Kotlin 48；Node 插件/打包相关 17；Flutter 815 passed / 3 skipped / 0 failed（新增 7 条）；analyze 仅 2 条既有 info |

### 0.1.55 改了什么

轻量 Linux 沙箱（PRoot + Debian，仅终端与 AI bash 使用；轻量版不做整套 DSH 搬家）：

| 项 | 内容 |
|---|---|
| 沙箱内容 | PRoot（Termux 预编译 `libdsh-proot.so` + loader + libtalloc + libandroid-shmem，GPL/LGPL/BSD 许可与全文已入 `NOTICE.md` / `impl/third_party/proot`）+ 自编启动垫片 `libdsh-sandbox-shell.so`；Debian bookworm-slim arm64 rootfs 按需下载（27 MB，已作为附件放在 [v0.1.54](https://github.com/TangkunNull/dsh-android/releases/tag/v0.1.54)，size 28311376 / sha256 `4c5abe04…`），解压 3265 文件/506 符号链接/2 硬链接并校验 SHA-256 |
| 安装流程 | 设置 → 通用设置新增「Linux 沙箱」（order 32）：下载（可取消/重试）→ 解压 → 配阿里云 apt 源/公共 DNS → PRoot 内 `apt-get install git python3 ca-certificates curl` → 写 `.dsh-ready`；失败保留已解压基础可重试；删除二次确认，不跟随符号链接；tar 解压防同名符号链接逃逸与 `..` 越界 |
| 终端 | 工作台终端走 `pty.open sandbox:true` → 垫片；沙箱未就绪自动回退 `/system/bin/sh`；就绪后 PRoot `--root-id --kill-on-exit`，挂载 `/dev /proc /sys /storage` 与 app workspace（同路径），cwd 在 workspace/storage 时沿用，否则 `/root`；bash 登录交互 |
| AI bash | `runtime/bin/bash` 符号链接指向垫片（`BashShim`），无需重启；Landlock provider 在 `.dsh-ready` 存在时追加 `--rw rootfs`，仍保留 `--ro /` 与 workspace-only 写入 |
| 边界 | Flutter / libnode / 插件 / 手机助手仍原生；不迁移旧会话数据；不隐藏宿主只读（Landlock 外层）；PRoot 需真机验证 SELinux/apt 硬链接 |
| 测试 | Kotlin harness 48；Node 37；Flutter 808 passed / 3 skipped / 0 failed；`flutter analyze` 仅 2 条既有 info；runtime buildId `b10d51dd75b3e422` |

### 0.1.54 改了什么

应用包名改为 `com.dshandroid.ai`（用户指定，原 `com.dsh android.ai` 去掉空格）：

| 项 | 内容 |
|---|---|
| applicationId | `impl/app/android/app/build.gradle` 改 `com.dshandroid.ai`；namespace/Kotlin 包仍 `ai.dsh.app`，MethodChannel（`ai.dsh/host` 等）不变 |
| 后果 | 新包名是**新应用**：不能覆盖升级旧 `ai.dsh.app`；旧版会话/设置/已装插件/权限不会迁移；首次启动重新解包运行时并需重新授权（通知、全盘文件、无障碍、输入法、悬浮窗、Shizuku/无线调试） |
| 清单校验 | `aapt2 dump badging`：package `com.dshandroid.ai`，versionCode 50，versionName 0.1.54；Shizuku authority 自动为 `com.dshandroid.ai.shizuku`；组件类仍 `ai.dsh.app.*`（正常） |
| 版本记录更正 | 0.1.52 / 0.1.53 的 `app/build.gradle` 仍写死 `versionCode 47`（构建脚本只校验了 versionName），实际 APK 为 47；0.1.54 起改为 50 并与探针对齐 |
| 仓库 Release | 删除旧包名 Release（v0.1.24 / v0.1.23 / v0.1.15-probe）及标签；只保留新包名 Release v0.1.54 |

### 0.1.53 改了什么

内置插件图标、插件页隐藏核心包、设置「内置插件」改为上游库存页：

| 项 | 内容 |
|---|---|
| 插件插画 | 新增 9 张 36dp（108px@3x）原版彩色插画：终端/循环/子智能体/搜索/默认占位（上游 `PluginArtwork*`）+ 语音输入/插件市场/自动授权审查/Forge（四个实验包 `icon.svg`）；内置配置与实验性插件行改用 `Image.asset` 36×36 |
| 插件页过滤 | 按上游 `HIDDEN_BUNDLES`（8 项，含 `@deepseek-ai/dsh-base`）从「已安装插件」隐藏核心内置包；过滤后为空走现有空态 + 添加插件入口；其余实验性/自装插件不变 |
| 设置内置插件 | 重做 `_pluginsBody`：标题「内置插件」+ 说明「查看内置部署的插件列表」+ 上游 `dsh-client-ui-settings-plugin-inventory` 只读库存页：搜索框、会话插件（按 Agent 预设切换）与全局插件两分组、可展开卡片（完整名称/来自/配置状态/运行状态/禁用条件）、状态点与 Tag、骨架/错误重试/空态，文案与样式逐条对齐上游 |
| 数据 | 新 `plugin_inventory.dart` 通过桥通用 RPC `pluginInventory/list` 读取 entries + agentPresets；服务未挂载时回退 `PluginApi.list()` 合成仅全局快照 |
| 命名 | `@deepseek-ai/dsh-base` 的标题回退统一为「DSH 基础核心包」（不再裸显示 scope 包名）；核心包只在设置库存里以组件形式出现 |
| 测试 | 新增 `plugin_inventory_test.dart` 等；`flutter test` 802 passed / 3 skipped / 0 failed，`flutter analyze` 0 error（仅 2 条既有 info） |

### 0.1.52 改了什么

新对话（空会话）界面对齐官方桌面端 HeroShell + InputBar：

| 项 | 内容 |
|---|---|
| 空态 Hero | `NewSessionView`：鲸鱼标 34px +「探索未至之境」26/500 +「预览版」徽标（`state-business-tertiary` 底 / `label-primary-bluish` 字 / 12px 等宽）；整体垂直居中，上限宽 780 |
| 工作区行 | 文件夹图标 16 + 名称 13/500 + chevron 12（宽 360 上限）；名称取 `cwd` basename，`cwd` 为空显示「默认工作区」，仍可直接输入 |
| 输入卡 | 圆角 28、`input-major` 底、elevation-soft 阴影；输入字号 16/行高 24（触屏口径），hero 占位「描述你想要构建的内容, / 调用指令, @ 文件或对话」，普通占位「发消息或创建任务, / 调用指令, @ 文件或对话」 |
| 底部工具行 | 左：28 圆「+」钮（selector 底，空输入点它插入 `/`）；右：模型选择器移入卡内 + 34 圆发送钮（`#4176E6` 蓝底、上游 16px 实心箭头、空输入 0.4 透明度） |
| 图标 | `dsh_icons.dart` 补 `folder-open-outline` / `folder-close`（上游 bundle 逐字 path）与 `arrow-up`；token 补 `stateBusinessTertiary` / `labelPrimaryBluish` / `buttonInfoFill` / `selectorFill` |
| 宽屏空白页 | `_BlankConversation` 复用同一套 hero；输入并发送会新建会话并自动发送首条（`sendInitialDraft`，只发一次、dispose 后不触发） |
| 测试 | 新增 hero 展示/发送、自动发送去重、宽屏空白页发送用例；`flutter test` 792 passed / 3 skipped / 0 failed，`flutter analyze` 仅既有 info |

### 0.1.51 改了什么

| 项 | 内容 |
|---|---|
| PTY 修复 | `build_pty.sh` 把 `libnode.so` 加为 NEEDED（复用进程内已加载的 libnode，解决 `napi_create_function` 找不到导致终端打不开）；错误文案改中文；已用 readelf 验证 NEEDED |
| 右侧工作台 | 默认收起；宽屏点 `open-workspace` 切换 340 宽列（之前宽屏是 no-op），切会话也收起 |
| 侧栏面板切换 | 宽屏下点「插件 / 自动化任务」在主区域换页（对话页 Offstage 保留），侧栏不动；窄屏仍压栈整页；面板打开时右栏隐藏 |
| 左下角账号 | 换成原版 AccountMenu：已登录显示圆形头像 + 名字，未登录省略号 + 「更多」；菜单含设置 / 登录或退出登录（二次确认） |
| 图标 | 新增 `dsh_icons.dart`：从上游 primitives 的 ICON_ARTWORK 逐字提取 path，侧栏面板/工作区头/设置/新建会话/收起展开/三点等换成原版图标 |
| 配置页中文化 | `settings_i18n.dart`：字段中文名 + 原 key 小字（apiKey→API 密钥等）、命名空间中文名、`修订 N`、超大上限显示 `≥ 0`；RPC/ops 仍用原 key |
| 截屏低版本 | `ScreenshotPlanner`：API < 30 的 a11y 模式自动回退 MediaProjection 会话（首次弹一次授权并保持）；API≥30 无障碍失败也回退；设置文案更新 |
| 全盘文件权限 | manifest 加 MANAGE_EXTERNAL_STORAGE / READ / WRITE（maxSdk）+ `requestLegacyExternalStorage`；`allFilesAccess` / `requestAllFilesAccess` 通道；选目录 `path-unresolvable` 时弹框引导授权，授权后自动重选 |
| 运行时 | 含 host 桥 pty 文案与 phone 工具描述更新，buildId `703ae2e03cf51167`（覆盖安装会重解包） |

### 0.1.50 改了什么

归档当前打开的会话时联动关闭（B1）：

| 项 | 内容 |
|---|---|
| 宽屏 | `ArchiveStore` 监听：`_selected` 被归档 → 清空中栏（`_BlankConversation`），右栏随之消失；从对话页三点菜单或侧栏行内归档当前会话都生效；归档失败/取消不动 |
| 窄屏 | 对话页三点菜单归档成功 → 出栈回列表（`onArchived` 只给窄屏 push 的实例）；默认「仅未归档」下该行已消失，且不会自动再进新会话 |
| 抽屉 | 手机竖屏抽屉里归档当前会话 → 先关抽屉再弹出对话页，回到列表根页 |
| 恢复 | 恢复已归档会话不自动切回该会话 |

### 0.1.49 改了什么

侧栏与对话页顶栏的响应式布局：

| 形态 | 判定 | 表现 |
|---|---|---|
| 手机竖屏（宽 < 600） | 窄屏 | 对话页左上角是展开侧边栏图标（`keyboard_double_arrow_right`，不再是菜单图标），点开抽屉滑出 `SessionListScreen` |
| 平板竖屏（宽 ≥ 600） | 宽屏 | 三栏，左侧栏常驻，自带 `keyboard_double_arrow_left` 收起键，收起成 rail 可再展开；不显示左上展开按钮 |
| 横屏（手机/平板） | 宽屏 | 同平板竖屏 |

对话页 AppBar 右侧新增三点菜单（`chat-more`，横竖屏都有）：归档会话 / 恢复会话（按当前归档状态切换，运行中归档需确认并带 `stopActivity`）、新建会话、设置。

### 0.1.48 改了什么

会话归档真接上（上一轮误判为「后端不提供」，实际是工作区控制器能力）。

| 项 | 内容 |
|---|---|
| 桥 | 新增 `workspace-state`：走 `inproc.gateway.stream` 开 `workspace/follow`，读首帧 baseline 取 `archivedSessionIds` / `pinnedSessionIds`，读完即关流；5 秒超时、错误码明确 |
| 归档/恢复 | `workspace/archiveSession` / `workspace/unarchiveSession`（`args.request.sessionId`），返回的完整集合整体替换本地 |
| 交互 | 长按会话行 → 「归档」/「恢复」；运行中会话归档先确认再带 `stopActivity:true`；仅归档视图有显式「恢复」按钮；失败 Toast 不删行 |
| 筛选 | 三项启用：全部 / 仅未归档（默认，对齐上游）/ 仅归档，按归档集合过滤 |
| 已知 | 归档当前打开的会话时未联动关闭对话页（只更新列表）；「全部」下已归档行也显示恢复按钮 |

### 0.1.47 改了什么

| 项 | 内容 |
|---|---|
| 完整国际化数据（ICU） | 设为可选下载，不进 APK：设置 → 通用设置 → 完整国际化数据，一键从镜像取 `icudt78l.dat`（约 31 MB），校验后落 `filesDir/icu/`；启动时存在且校验通过才注入 `NODE_ICU_DATA`，坏文件回落 small-icu；可删除、可取消 |
| 工作区目录选择 | 新建工作区走系统目录选择器：SAF treeId → 真实路径（`primary:` → `/storage/emulated/0`，支持 SD 卡卷），`canRead/canWrite` 校验；无法映射时提示换内部存储目录；取消静默 |
| 工作区分组 | 用 `SessionSummary.cwd` 分组（组标题取目录名、null 归「未指定工作区」、组内保持当前排序、组间按最新排序、可折叠且折叠状态持久化）；单组不显示组头；组头不提供新建（当前工作区是全局的） |
| 归档筛选 | 确认 `session/list` 无 archived 字段、`session/*` 无 archive 端点；菜单项禁用并写明「归档状态由桌面端维护，手机端不显示」，不自造本地标记 |

### 0.1.46 改了什么

| 项 | 内容 |
|---|---|
| 返回键 | 优先走插件自己的后退（新增 `webview/back` 命令，按 viewId 找到控制器调 goBack），插件 entries/index 与 WebView 同步；无控制器时退回原生 goBack |
| 任务编辑 | 自动化任务卡片加「编辑」，复用新建表单预填，保存走 `schedule/edit`；提示按实际语义写（同一 durable 写入，不需重启） |

### 0.1.45 改了什么

两条线并行：表单能力补全 + 工具链收口。

| 项 | 内容 |
|---|---|
| 表单 | `array<number>/<boolean>`、密钥「清除」（`unset`）、`dict`（含改名原子性：set 在前 unset 在后，一次 mutate）、判别式 union（切换只写判别字段，其他分支值保留）、`pattern` 实时校验、`if/then/else` 显隐 |
| 安装器 | 同名多版本改为**嵌套安装**（`a/node_modules/b`）、去重、环依赖检测、`broken-package` 回滚 |
| WebView | IR 增加 `navGen`：显式加载请求递增，刷新可重载；导航回传不改代数 |
| ICU | 评估入档：`NODE_ICU_DATA` 在本二进制可用，但 full-icu 数据 +31 MB；现状 small-icu + 中文补丁 |

### 0.1.44 改了什么

设备端插件安装不再依赖 pnpm（运行时本来就没有 pnpm，安装一律 `pnpm-missing` 失败）。

| 项 | 内容 |
|---|---|
| 安装器 | 新增 `src/installer/`：spec 解析 → npmmirror packument → semver 选版 → tarball 下载 + sha512 校验 → 自写 gunzip/untar（拦路径穿越与软链）→ 写入 profile node_modules 与 package.json |
| 降级 | 桥先试 pnpm，命中 `pnpm-missing` 自动走内置安装器，阶段仍按现有 install-status 上报 |
| 拒绝 | git/本地目录 spec、含 install/postinstall 或 gypfile 的包（不在手机上跑构建）、同名不同版本冲突 |
| 实测 | 端到端装 `dsh-e2e-plugin@1.4.2` 成功，profile 依赖与 `plugins list` 均可见；安装器单测 18 条 |

### 0.1.43 改了什么（#11）

内置插件配置从只读改成可编辑。

| 项 | 内容 |
|---|---|
| Schema 解析 | `describe.schema` 实际是 **schemastery 序列化信封**（`uid/refs/dict/inner/list`），不是标准 JSON Schema；解析器两种都吃 |
| 表单 | string/enum/secret/number/boolean/array<string>/array<object>/object；union/oneOf/tuple 等无安全控件形态的显示原因而非猜测 |
| 写回 | 草稿 diff → `ops`（set/unset，path 数组）+ `expectedRevision`；冲突不覆盖、给「重新加载」；成功提示「重启运行时后生效」 |
| 密钥 | 永不回填；`secrets[].set` 决定提示；只有输入新值才发 set |
| 平台 | 终端按平台取 `bash-sandbox`，`pwsh-sandbox` 折叠只读；网页搜索两个命名空间用切换器而不是「其他平台」 |

### 0.1.42 改了什么

右侧栏（`sidebar.right`）落地：插件右栏面板终于有挂载点。

| 项 | 内容 |
|---|---|
| 宽屏 | 移植上游 `computeColumns`：右栏宽度按偏好 45%、被中栏最小 400 收住、夹在 [300, viewport×0.7]；放不下（<900 或中栏不够）不建列 |
| 窄屏 | 聊天页顶部按钮打开全屏面板，输入框让位，返回键回对话 |
| 数据 | 每个 tab **自带正文**（`sidebar.right.pane.tab` 的每条 entry），标题取 `sidebar.right.pane.tab.title`，缺标题退回正文首段文字；空壳条目（`{id:root,t:box}`）不占位 |
| WebView | 右栏里的 `t:'webview'` 走既有渲染器，仍受 `plugins.webview.enabled` 控制；关闸不建实例 |

### 0.1.41 改了什么

网页视图的三条尾巴：导航回传、外挂节点几何、地址栏同步。

| 项 | 内容 |
|---|---|
| 导航回传 | `t:'webview'` 节点带 `viewId`（宿主节点算出，跨导航稳定）与 `on:{load,navigate}` 两个事件位；原生 `WebViewClient` 在 `onPageStarted`/`onPageFinished`/`doUpdateVisitedHistory` 经 `ai.dsh/webview/<viewId>` 通道上报 `{url,canGoBack,canGoForward,title,phase}`，Dart 转成 `slots-event` 送回 Node |
| 插件契约 | 插件的 `canGoBack` **不读元素字段**，读自己的 `BrowserNavigation`（`client.js:690`：`status !== 'unknown' && index > 0`）。宿主不写这个布尔，而是把观察到的地址喂回插件自己的 `loadUrl`（`createBrowserControllers().loadUrl(tabId,url)`），entries 因此增长、`canGoBack` 自己变 true |
| 不重复 load | 同一地址的重复上报**不补 load**：插件状态机对"同一份文档又来一次 load"的语义是 known → unknown（`client.js:781`），照补会把刚拿到的状态打成未知 |
| 重渲染 | 事件处理完强制重渲染该条目再导出（宿主的 `useX(key)` 只读快照、不订阅），`slots-patch` 推给 Flutter 替换那一条 |
| 几何回流 | 导出阶段对 `__fromDom` 子树跑一次 `layoutIR`（yoga），结果盖在 `__rect` 上；`getBoundingClientRect()` 读最近一次结果，没量过回 0 且 `__measured=false`；替换元素（iframe/webview/canvas/video）按 HTML 规范补 300×150 默认尺寸 |
| 地址栏 | 值来自插件 store（`useBrowserDraft(target?.url, addressRevision)`），导航后随重渲染更新；手输提交走插件的 `loadUrl`，宿主只把 IR 的新地址用 `navigate` 命令送进 WebView（历史相邻则 `goBack`/`goForward`，不是重新加载） |
| 已知 | 插件工具栏的「刷新」只重建它自己的 iframe，不会真的让 WebView 重新加载（IR 里地址没变，Dart 侧无从区分"刷新"与"重复上报"）；网页视图面板在 App 里仍没有挂载点（`sidebar.right` 右栏未实现），这一层只能在插件预览/导出的 IR 上验 |

### 0.1.40 改了什么

DOM↔IR 桥 + 标签页宿主：`sidebar-browser` 从 1 节点 / 253 B 变成 22 节点 / 7046 B，有内容 38→39。

| 项 | 内容 |
|---|---|
| 桥 | 新建 `src/dom-bridge.mjs`：`getElementById` 在 shim 树找不到时按 `props.id` 找 IR 节点并装结构门面；`appendChild/insertBefore/removeChild/append/prepend` 把 shim 子树转成 IR（保留 class/style/文本/深子树），顺序与移动语义照 DOM |
| 标签页宿主 | `rightPaneTabDefaults(entry)`：tab.id = entry 注册 key、title 取插件 locale（解析不出给空串，不泄露 key）、navigation.params.url、bindCommands 返回清理函数、不 abort 的 signal |
| 开关 | 关：`t:'iframe'` + `frameError:'zero_webview'`；开：`t:'webview'` + url。`webview` 计数关 0 / 开 1 |
| 已知 | 页面内导航不回传（`addEventListener` 仍空实现，桥只补发一次 load），前进/后退恒禁用；外挂节点无布局回流，`getBoundingClientRect` 为 0 |

### 0.1.39 改了什么

内置可选插件 `dsh-android-webview`：默认关闭，核心界面不使用 WebView。

| 项 | 内容 |
|---|---|
| 插件 | `@dsh-android/webview`：profile insert + `src/webview/{plugin,policy}.mjs`；`ctx.provide('webview', …)` |
| 开关 | `settings.json` 的 `plugins.webview.enabled`（默认 false），插件页「网页视图」一项；Node 读文件、Dart 读同一键，关闭时不产生 `t:'webview'` 节点、不创建实例 |
| 序列化 | 开：`iframe src=http(s)` → `t:'webview'` + url；关：保持「零 WebView」占位；非 http(s)/坏地址 → 明确错误节点 |
| WebView | 仅 http(s)、JS 与 DOM Storage 开、混合内容 NEVER_ALLOW、禁 file/content 访问、无 `addJavascriptInterface`、Safe Browsing 开；错误页与重试 |
| 已知 | sidebar-browser 仍是空：它的 iframe 是 `document.createElement` 命令式创建 + 需要标签页宿主，不是开关问题；需 DOM↔IR 桥，下一轮 |

### 0.1.38 改了什么（#15 第二阶段）

包内渲染错误 **90 → 0**（271 条 entry，节点数 944 → 1513）。

| 项 | 内容 |
|---|---|
| 机制级 | `toolview` 的 toolName 按 entry 注册 key 逐条给（39 条 `startsWith` 一次修掉）；`useFactorySlot` 绑定宿主 props；`renderSlot` 支持 keyed 分发；refdom 补 `toggleAttribute/cloneNode/append`；loader 支持 `require.async` 分包；会话 ctx 补 `inject` |
| 空态 | chat 的 `kind:'unresolved'`、documentpreview 的 `content:{kind:'text'}`、workspace 的 `target.kind:null`、`blocks/root` 空结构、`useChat/useWorkspaces` 空 store |
| 跳过 | 10 条不渲染，每条带归类（`owner-data:` / `platform:`）并有测试钉住，防止用「跳过」当消错手段 |
| 扫描器 | 新增 `--errors` 模式：按包聚合错误、属性倒排、跳过账单 |

### 0.1.37 改了什么（#15 收尾）

插件 UI 渲染错误清零、有内容 **20 → 38**（60 装载 / 55 有插槽 / render-error 0）。

| 项 | 内容 |
|---|---|
| 空态形状 | action-cards 的 block 读数器、user-questions 的 pending 批次、workflow-run/chat 的二层 data、trajectory 空快照（抄上游常量）、file-drag 的 failure=null |
| 注册面 | `ctx.remoteAccess.{whenAccess,whenResourceAccess,source,follow}`（驱动生成器，本机直连恒放行）、`uiWorkspace.listDirectory/createDirectory/pickDirectory`（真 fs + 三道越权闸） |
| 幽灵卡 | 执行 `entry.select(context)`：插件不认领就跳过，不再硬画带 TypeError 的空壳（approval/subagent 各 −1 节点） |
| 定时器 | 插件回调包 try/catch（浏览器语义）+ ref 版定时器，修掉 12 条 `latestOnDone.current is not a function` |
| directory-picker-browse | 不再强开对话框（`open:false`），真实空态 |

剩余：缺真实数据 14 个、平台不可能 4 个（WebView/DOM/SAF/react-dom 容器）、无客户端界面 4 个。

### 0.1.36 改了什么（#15 第二批）

插件 UI 有内容数 **13 → 20**（60 装载 / 35 有插槽），已通过的 13 个无回退。

| 项 | 内容 |
|---|---|
| uiSession.pendingInteraction | 真实现（register/remove 幂等、precedence 大者优先、cancelAll、跨会话投影）→ approval 从 0B 到 2063B，user-questions 可注册 |
| 插槽契约 | 新增 `slot-contract.mjs`：注入源必须是真观察源且快照非 null 才覆盖宿主空态，避免「坏源把好内容盖掉」 |
| 空态表 | toolview 的 `block/data`、composer overlay 的 `popup`、`useJobs/useTabInfo/useResource` 形状 → cordis 168→7046B、deliverables/plan/subagent 有真实卡片 |
| 文案 | 每条 entry 的 `t` 绑到自身 locale，`"row.title"` 变中文（字节略降但节点数不变） |

### 0.1.35 改了什么（#15 第一批）

| 能力 | 处理 |
|---|---|
| clipboard | 真实现：`ctx.clipboard.readText/writeText`，走宿主↔界面反向请求总线（`host.request` 帧），界面侧 512KB 截断 |
| workspaceFiles | 真实现：`list/read/stat`，根为 `DSH_WORKSPACE_ROOT`，realpath 防穿越，只读 |
| uiSession / uiWorkspace | 只读上下文（会话 id 来自握手），取不到给 null，不给假对象 |
| contenteditable | IR `input` 支持 `onInput`（150ms 防抖），Dart 侧可编辑并回传 |
| drag | IR 支持 `onDragStart/Over/Drop/End`，载荷 `{fromIndex,toIndex,dataTransfer:null}`（不伪造 DOM DragEvent） |
| iframe | 零 WebView 策略，**不支持**；渲染明确占位（含来源域名与原因），不再空白 |
| officeToPdf | 不支持，明确提示替代方案 |

### 0.1.34 改了什么

| 项 | 内容 |
|---|---|
| 设置项收敛 | 通用设置只保留「权限」，快捷键与会话日志上传两行移除 |
| 权限模式 | 真读真写：`permissionPresets/catalog` 取部署的三档（仅可查看 / 工作区内修改 / 完全权限），写 `settings.mutate`（ns `permission`，`defaultPreset`，带 `expectedRevision`，冲突重读重试一次）；「新会话生效」写明 |
| 时区 | 原生 `timezone` 通道返回 `TimeZone.getDefault().id`；定时任务支持 定点/每天/每周/cron（周几 ISO、cron 五段本地校验），拿不到时区时降级只留延时/间隔 |
| 手动排序 | 可拖动排序，顺序存 `sessions.manualOrder`，blank 新会话插最前，可恢复默认（写空数组） |
| 工作区分组 / 归档筛选 | 按真实字段判断可用性：`session/list` 不返回 workspace 与 archived，菜单项禁用并写明原因，字段一出现自动启用 |
| 中文输入 | 内置 `PhoneImeService`：非 ASCII 文本走 shell 切 IME → 广播 base64 提交 → finally 恢复原输入法 |
| 悬浮条 | `PhoneOverlay`（TYPE_APPLICATION_OVERLAY）：操作时顶部胶囊显示当前动作，可拖动、3 分钟无操作自动隐藏、停止按钮；需要悬浮窗权限，无权限给引导 |

### 0.1.33 改了什么

| 项 | 内容 |
|---|---|
| 自动化任务（#8） | `schedule` 服务挂进 profile；任务页从说明页改成真列表（列表/启停/删除/历史）；新建支持「延时 N 秒」「固定间隔」，写路径实测落库 |
| 插件市场（#9） | `pluginMarket` 服务挂进 profile；新页面：索引配置、搜索、条目详情、安装复用现有流程；`listIndexes`/`setIndexes` 实测可用 |
| 插件详情（#10） | 版本列表、可更新提示与 `updateBundle`、按组件 `setPluginEnabled`、README 详情 |
| 运行时 | 新增 `dsh-schedule` / `dsh-plugin-market` / `dsh-plugin-market-index` / `minisearch` 等，闭包 497 包；buildId `26f69585c6d36c4c`（首次启动重解包） |

### 0.1.31 改了什么

DeepSeek 账号登录（浏览器授权，零 WebView）。密码不经过 App，凭证只存本机。

| 项 | 之前 | 现在 |
|---|---|---|
| 账号分区 · 未登录 | 头像占位 + 「未登录」+ 一句「下一轮接入」 | 头像占位 + 「未登录」+ 「登录 DeepSeek 账号」（主操作）+ 「使用 API Key」 |
| 登录链路 | 无 | `account/startSignIn` → 1 秒轮询 `account/getState`（最长 3 分钟，可取消）→ 拿到 `attempt.authorizeUrl` 就交给系统浏览器（`ACTION_VIEW`） |
| 账号分区 · 已登录 | 无 | 用户名 / 头像（有 URL 就加载，否则首字母）/ 赠金余额 / 充值余额（`getBalance`）/ 充值（`links.topUpUrl`）/ 更多账号信息（`links.usageUrl`） |
| 失败与超时 | 无 | 「登录已取消」/「登录超时，请重试」/ 平台错误码（`network` 等给中文原因，未知码原样显示）；都调 `cancelSignIn` 收尾 |
| 退出登录 | 禁用行 | 二次确认后调 `account/signOut`，回到未登录态（只删本机凭证，不动 API Key） |
| 原生 | — | `ai.dsh/host` 新增 `openUrl`：`ACTION_VIEW`，只放行 http/https，失败回可读错误（`open-url`） |
| 「模型 → DeepSeek 账号」 | 固定写「未登录」 | 镜像账号真值（已登录 / 未登录），不再自相矛盾 |

**只能真机验**：`startSignIn` 之后的授权 URL 什么时候出现取决于平台出网（沙箱里被限，
一直停在 `initializing`），所以「浏览器真的弹出来、回调真的落到 7020、凭证真的落盘」
这三步本机无法验证；测试只覆盖到「发出什么 RPC、收到什么之后画了什么」。

已知限制：

* 登录态只在本机：换设备要重新授权（这是账号平台的设计，不是本 App 的取舍）。
* 余额要联网现取；离线时显示「暂时读不到」，不显示旧的 `¥0.00`。
* 账号额度是否用于模型调用，取决于运行时侧 `dsh-llm-deepseek-account` 的配置，
  本版只做「登录 + 看余额」，没有改模型路由。

### 0.1.30 改了什么

| 项 | 之前 | 现在 |
|---|---|---|
| 截图方式 · 每次录屏授权 | 标「下一轮接入」，只存值 | 真接 MediaProjection：每次截图弹系统授权框，抓一帧即释放 |
| 截图方式 · 保持录屏授权 | 同上 | 授权一次保持到手动停止；设置页显示授权状态与「立即授权 / 停止授权」 |
| 确认方式 | 只记录档位不生效 | 中断审批真接运行时 approval 服务：每次/本会话一次/始终三档；拒绝返回 `phone-approval-denied` |
| 受保护应用名单 | 只有默认名单无入口 | 手机助手页可查看、添加、移除 |
| 让 Agent 帮我创建预设模式 | 只弹说明 | 跳到新会话并预填提示词 |
| 创建你的插件 | toast「桌面端完成」 | 跳到新会话并预填提示词 |

### 0.1.29 改了什么

修复 0.1.27 的「连不上运行时」：runtime.zip 的宿主闭包少了 20 余个包（`@deepseek-ai/cordis-plugin-group`、`dsh-attachment`、`dsh-jobs`、`dsh-shell`、`dsh-fs`、`dsh-compaction`、`dsh-spill`、`dsh-llm-deepseek`、`eventsource-parser` 等），`harness.js` 启动 dsh 时第一个 import 就崩，网关永远起不来，表现为侧栏 `[sessions] fetch failed`、插件页 `[plugin-manager] fetch failed`。

| 项 | 内容 |
|---|---|
| 闭包 | 合并完整的 `@deepseek-ai` 安装树（332 包）+ 第三方依赖；本机实跑 `harness.js` 达到 `gateway attached`、142 插件 / 141 active |
| 打包闸门 | 新增「真启动一次」闸门：解 zip → 按设备环境起 `harness.js` → 25 秒内必须出现 `gateway attached`、无 `dsh boot failed` / `ERR_MODULE_NOT_FOUND`、`active > 0`，否则打包失败。反向验证：删掉 `cordis-plugin-group` 后闸门红并打印缺失包名 |
| 模型提供商 | 「第三方模型提供商」变成真实列表（DeepSeek 官方 / OpenAI / Anthropic / 自定义），选中预填 BASE URL 与模型；「自定义模型 API」直接滚到本机接入点表单；删除「下一轮接入」占位弹窗；校验（http(s)、模型名、API Key 必填）行内报错；保存提示「重启运行时后生效」 |
| 手机助手 | 确认 `phone-control` 为 active，14 个 phone/virtual 工具已注册（`pending: 2` 是上游目录选择器与文件引用，android profile 设计内不挂） |

### 0.1.27 改了什么

「手机助手」加入虚拟屏小窗（像 mika 那样把别的应用放进对话里操作）：

| 项 | 内容 |
|---|---|
| shell 通道 | Shizuku（UserService，13.x 无 `newProcess`）优先；无线调试（`libadb-android` 2.2.2 配对 + 连接）次之；都没有时工具返回 `phone-shell-unavailable` |
| 虚拟屏 | `DisplayManager` 先尝试 PUBLIC 屏，失败回退私有屏；`ImageReader` 单通路同时喂界面与截图；启动应用走 `am start --display`，API ≤29 可回退 `setLaunchDisplayId` |
| 输入 | `input --display <id> tap/swipe/keyevent/text`，文本限可见 ASCII（中文明确不支持） |
| 界面 | 手机助手 →「虚拟屏」：选应用打开小窗，PlatformView 内原生渲染（画面不过 Flutter 通道），点按/滑动按比例换算 |
| Agent 工具 | `virtual_open / virtual_close / virtual_screen / virtual_tap / virtual_swipe / virtual_text / virtual_key` |
| 受保护应用 | 拒绝把小窗开到名单内的应用 |

构建修复：`libadb-android 3.1.1` 会让当前 D8 抛 NPE，降到 2.2.2；Kotlin 1.7.10 → 1.9.24（libadb/spake2 的 metadata 需要）。

### 0.1.26 改了什么

| 项 | 内容 |
|---|---|
| 首启权限引导 | 首次进入主界面后展示四项：通知（API 33+ 走运行时授权，28–32 跳应用通知设置）、无障碍（手机助手）、忽略电池优化（已允许则显示「已允许」）、后台运行说明（不可跳）。每项点击直接跳系统页，返回后自动刷新状态；`settings.json` 记 `onboarding.permissionsDone`，设置 → 通用设置 → 权限 可随时重看 |
| 手机操控 → 手机助手 | 全部展示文案改名（页面、设置分区、插件页内置项、无障碍服务标签「DSH 手机助手」、无障碍说明、运行时错误提示）；类名/键名/文件路径/通道方法保持不变 |
| 开启即跳无障碍 | 打开总开关后若无障碍未授权，立即跳系统无障碍页；进入页面时若已开但未授权也只跳一次；跳转失败回退到应用详情页并显示原因 |
| 通知权限时序 | 首装不再在 `onCreate` 弹授权框（交给引导页），老用户升级仍按原逻辑请求 |

### 0.1.25 改了什么

内置「手机操控」插件 v1（零 WebView，无障碍自动提权）：

| 项 | 内容 |
|---|---|
| 无障碍服务 | `PhoneAccessibilityService`：读窗口节点（上限 2000 节点 / 深度 50）、手势点按滑动、`ACTION_SET_TEXT`、全局动作、API 30+ 无障碍截图；`isAccessibilityTool=false` |
| 本地工具服务 | `127.0.0.1` 随机端口 + 每次启动随机 token，端点写 `filesDir/phone.endpoint.json`（0600）；401 不区分「没带/带错」 |
| Agent 工具 | `phone_screen / phone_tap / phone_swipe / phone_text / phone_key / phone_screenshot / phone_open_app / phone_apps`，描述里写明先读屏、坐标基准、密码验证码支付系统设置不代做 |
| 隐私 | 银行卡 13-19 位、身份证 18 位、手机号 11 位在读屏结果里打码（保留前后各 4）；受保护应用名单默认含系统设置与主要银行/支付包，派发前二次拦截 |
| 设置 | 新增「手机操控」分区：总开关、无障碍状态与跳转、通知权限、截图模式（无障碍 / 每次录屏 / 保持录屏）、确认方式（每次 / 本任务 / 始终）、安全说明 |
| 打包闸门 | 新增 `dsh-scope` 依赖（上游 `dsh-tools` 漏声明），运行期 49 个入口真实 import 全通过 |

未做：MediaProjection 两种截图模式只存值（返回 `phone-screenshot-mode-pending`）、中断式审批、悬浮条、受保护名单 UI。

### 0.1.24 改了什么

| 项 | 之前 | 现在 |
|---|---|---|
| 最近任务应用名 | 显示 `dsh` | `DSH Android`。根因是 Flutter 的 `Title` 每帧调 `setApplicationSwitcherDescription` 覆盖任务描述；`MaterialApp.title`、两个 Activity 的 `android:label`、`onCreate` 的 `setTaskDescription` 三处一起改才有用 |
| 侧栏结构 | 品牌行 + 新会话 + 会话列表 | 增加「插件 / 自动化任务 / 更多」面板行（36px、左右 9、圆角 12、选中底色内缩 3px）；工作区头带搜索/筛选/新建；空态「暂无会话」；更多菜单两项 |
| 插件页 | 藏在设置里的兼容性矩阵 | 顶层「插件」页：标题/副标题/刷新/添加插件，内置插件配置（子智能体/网页搜索/Agent 循环/终端，读 `settings.describe`）、实验性插件（4 个 bundle 开关走 `setBundleEnabled`）、已安装插件（保留兼容性诊断） |
| 设置页 | 顶部横条 + 自造条目 | 左栏五个分区对齐上游：账号与余额(-10)/通用设置(0)/模型(10)/内置插件(15)/Agent 预设(20)；通用设置 11 条按上游 order 排列，禁用项写明「桌面端专属」；外观/字号/四个偏好真能改并落 `settings.json` |

### 0.1.23 改了什么

| 项 | 现象 | 修复 |
|---|---|---|
| 启动失败 `Cannot find package 'react-reconciler'` | `export-slots.mjs` 从 `tools/` 搬进 `src/`（进 runtime）后，`reconciler.mjs` 顶层的 `react-reconciler`、`layout.mjs` 的 `yoga-layout` 没有跟着进闭包。0.1.22 解包成功但 Node 起不来 | `CLIENT_ROOTS` 显式补 `react` / `react-reconciler` / `scheduler` / `yoga-layout`（1.73 MB）；新增三条死重裁剪规则（react profiling、katex TS 源、yoga 源码）把严格口径压回 11.4 MB / 预算 12 MB，没有放宽阈值 |
| 同类问题缺少拦截 | 缺包只能等真机启动才炸 | `pack-runtime` 新增 `gateRuntimeImports()`：打包后把 zip 解到临时目录，对 `node/` 下 47 个 `.mjs` 逐个真 `import()`，任一失败打包非零退出并打出缺的包名。反向验证：删掉 `react-reconciler` 后 7 个文件连带报红、exit=1 |
| 「查看日志」点了没反应 | `log` 方法其实存在，但日志为空时弹层正文只有 3×14 像素——只剩标题和一片空白遮罩 | 按钮改 `下载日志`：Kotlin 新增 `saveLog`，API ≥29 走 `MediaStore.Downloads` 落 `下载/DSH Android/dsh-log-<时间>.txt`（零权限），API 28 退回应用外部目录；日志为空时保存九步状态+原始 status+错误拼成的诊断文本，绝不存空文件；成功 SnackBar 显示原生返回的真实路径，失败显示原因，保存期间按钮禁用防连点 |

### 0.1.22 改了什么

| 项 | 现象 | 修复 |
|---|---|---|
| 解包必失败 | `unpack failed: entry node/css.mjs failed after 1/17756 files: ENOENT`。0.1.21 的 runtime.zip 优化后不再写显式目录条目（0 个），解包器的目录预建只认目录条目，父目录全没建，第一个文件就炸 | `RuntimeUnpacker.kt`：目录来源改为「文件条目父路径 ∪ 显式目录条目」，仍一次性预建、写文件线程内无 mkdirs，性能优化保持；与 zip 产生方是否写目录条目解耦 |
| 启动文案残留 | 「正在启动 agent」「正在连接 agent」「正在启动…」 | 全部并入 `Loading plugins...`（解包完成到界面连上之间的统一窗口文案）；解包真实进度与失败态中文不变 |

### 0.1.21 改了什么

路线 A（零 WebView）的第二阶段：插件 UI 从「构建期快照」变成「运行期导出」。

| 项 | 之前 | 现在 |
|---|---|---|
| 组件库 | 手写替身（25 个组件），插件拿不到的名字是 `undefined`，整棵子树变空白 | 接入官方 `@deepseek-ai/dsh-client-ui-primitives`（约 100 个组件，508KB ESM），client 半边闭包打进 runtime.zip（裁剪后 8.2 MB，预算 12 MB 内） |
| 插件 UI 数据 | `assets/slots.json` 构建期快照（5 槽位、12KB、旧 schema），与设备上装的插件无关 | bridge 新增 `slots` 命令：枚举已装插件 → React 渲染成 IR → 合并返回（60 包 / 70 槽位 / 174 条目 / 265 节点 / 57KB，桌面实测约 1s，20s 硬超时，进程内缓存） |
| Flutter 消费端 | 只在 initState 读一次 assets | bridge 就绪后异步拉取运行期结果替换，失败/超时/空静默回退 assets；设置页「插件」分区显示「UI 导出：N 包 / M 槽位 / K 错误」诊断行 |
| 插件渲染 blocked | 7 个包因缺 `zod` / `@tanstack/react-virtual` 装载失败 | 补齐依赖，60 包 blocked 清零 |
| 宿主 props | 只给 `__ctx`，146 个自定义 hook 全部 not a function | `slot-props.mjs` 注入器：hook 空态表 + `t` + `renderSlot`（普通对象，支持 `{...props}` 展开） |
| 崩溃防护 | 一个坏插件异步抛错直接杀 node 进程 | crash-guard 守护窗口内记账、按插件归属，不再进程级放大；reconciler 补齐 react-reconciler 0.34.0 全部必填 host config 字段（含 `suspendOnActiveViewTransition`），并固化字段审计测试 |

注意：60 个真插件包**不随 APK 分发**（runtime.zip 内只有 primitives / slots 两个 client-ui 包），设备端插件靠运行期安装——全新安装后 `slots` 返回已装插件的导出，没装插件就是空，界面回退 assets 快照，属预期。

### 0.1.20 改了什么

| 项 | 之前 | 现在 |
|---|---|---|
| 插件安装入口 | 设置里只有构建期兼容性矩阵，不能装/卸/启停 | 设置 → 插件：列出已装 bundle 与组件、安装（npm spec）、卸载、启用/禁用；走 `pluginManager/*` RPC，21 个中文字串逐条对齐上游 zh 词典 |
| 插件 UI 渲染 | 不知道装上的插件为什么不出 UI | 已查明：IR 是构建期烘焙，runtime 里没有 React；60 个真实插件实测 0 个能导出非空 IR。界面里明写原因，不再让用户反复重装 |
| 桥命令 | — | 新增 `plugins`（list / detail / install / install-status / cancel / remove / bundle-enabled / plugin-enabled），安装结果由桥自己保留 10 分钟供轮询 |

### 0.1.19 改了什么

| 项 | 之前 | 现在 |
|---|---|---|
| 覆盖安装后握手失败 | 读到上次运行残留的 `harness.endpoint.json`（旧 token），界面报「运行时拒绝了握手」 | 启动前清理 endpoint/status/socket 残留；就绪判定加「记录必须是本次写的」；Dart 侧再被拒时重读 endpoint 重连一次 |
| 设置页 | 顶部横向分区条 | ≥768 左侧 188 竖向分区、右侧内容（上游 `SettingsRoot` 的 `.nav{width:188}` + `.content{flex:1}`）；<768 仍是三段式移动端适配 |
| 通知栏 | `Agent runtime` / `dsh` / `agent runtime: starting` | 渠道 `DSH 运行时`、标题 `DSH Android`、正文中文（正在解压运行时 (n/total) / 运行时已就绪 / 运行时启动失败…）；渠道 ID 改 `dsh.harness.v2` 并删除旧渠道 |

### 0.1.18 改了什么

| 项 | 之前 | 现在 |
|---|---|---|
| 启动字标 | `HARNESS` | `HARNESS ANDROID` |
| 启动状态行 | 中文「正在启动本地运行时」，全程一句 | 解包阶段给真实进度 `正在解压运行时 (n/total)`；解包完成到连上界面前显示 `Loading plugins...`；失败仍是中文原文 |
| 新建会话 | `args:{}` 被后端拒（`missing "request"`） | `args:{request:{}}`，真机链路实测通过 |
| 启动落点 | 停在会话列表 | 直接进空白新会话（先复用 `blank` 会话，没有才建，不会堆积） |
| 侧栏左上角 | 自绘黑方块 + 闪电图标 + `dsh` 文字 | 上游 `FishLogo`（鲸鱼）+ `BrandWordmark`，path 逐字符取自 `dsh-web-frontend` bundle，左缘 16px |
| 收起态 rail | 黑底白闪电 | 透明底鲸鱼，36×36，hover 才出底色 |
| 会话标题 | 全退化成「未命名会话」 | 读 `projections.values.title`；blank 显示「新会话」，无标题显示「未命名」（对齐上游 locale） |
| 后端 socket 已死 | 卡「正在读取会话…」约 194 秒 | 毫秒级报「运行时未连接」，重试只对可恢复错误生效 |

### 静态门禁（构建期已跑）

```
Node 版本            v24.20.0                     ✅
V8 版本              13.6.233.17-node.53          ✅
SONAME               libnode.so                   ✅
LOAD 对齐            0x4000                       ✅
napi_* 导出          145 个                        ✅
ICU 符号             6 个（full）                  ✅
sqlite3 符号         23 个（full）                 ✅
runtime.zip 内 zh.mjs 与源码一致                   ✅
pack-runtime --check 一致                          ✅
```

复跑：

```bash
node impl/tools/pack-runtime.mjs --check
DSH_INTL_ZH=force node impl/tools/intl-zh/test-independent.mjs   # 210 pass / 0 fail
unzip -o out/dsh-android-0.1.17-release.apk 'lib/arm64-v8a/libnode.so' -d /tmp/x
bash deliverables/libnode-rebuild/verify-libnode.sh /tmp/x/lib/arm64-v8a/libnode.so
```

## 3. 这一版的内容

运行时：libnode 24.20.0 full flavor（原生 `Intl` + SQLite + inspector），外加 38 KB 的
`dsh-intl-zh` 中文日期补丁。

| 调用 | 无补丁（small-icu 默认） | 有补丁 |
|---|---|---|
| `new Date().toLocaleString()` | `11/20/2026, 2:30:00 PM` | `2026/11/20 14:30:00` |
| `Intl.DateTimeFormat('zh-CN',{month:'long'})` | `November` | `11月` |
| `{weekday:'long'}` | `Friday` | `星期五` |
| `formatRange` 同日 1 小时 | 两端各一份日期 | `2026年11月20日 14:30 – 15:30` |
| `toLocaleString('en-US')` | 英文 | 英文（**原样透传，未改**） |

补丁的启用条件是自检：`Intl.DateTimeFormat('zh-CN',{month:'long'})` 输出**不含中文**才启用。
所以在带完整 ICU 的构建上会自动跳过，不会重复改一遍已经正确的东西。

日志里的证据行：

```
I [harness] intl zh patch {"enabled":true,"reason":"small-icu: Intl present but only en locale data",...}
```

### 0.1.17 新增

- **许可证**：AGPL-3.0 + 商业授权（ADR-0003）。设置 → 关于 → 许可证 可查摘要；文案已编入 `libapp.so`（按 UTF-16LE 校验）。
- **`build_apk.sh probe` 默认出 release 包并落盘 `out/`**。此前该分支只打印 APK 路径，`out/` 里的探针包是手工 cp 的，台账哈希无法复现。

## 4. 已知边界（不是 bug）

| # | 边界 | 现象 | 处置 |
|---|---|---|---|
| 1 | 沙箱降级 no-sandbox | 日志一行 `[sandbox] degraded …`（E 级） | 内核 4.14 无 landlock，无解。缓解见 `deliverables/libnode-rebuild/README.md` 边界 2 |
| 2 | 非中文 locale / 拼音排序 / CLDR 货币 | 静默按 en 输出，不报错 | 需 `--with-intl=full-icu` 自编，APK +25 MB |
| 3 | 厂商后台冻结 | 锁屏后 `:harness` 被冻，表现为"没响应" | 手动开「应用启动管理 → 允许自启动/后台活动」 |

## 5. 版本沿革

| 版本 | 关键变化 |
|---|---|
| 0.1.10 | 打包期转译 `\p{...}`，无 ICU 的 V8 首次能加载插件 |
| 0.1.11 | 解包失败现场全量埋点（保留 `harness.prev.log`） |
| 0.1.12 | 解包改三段硬校验 + 注入 Intl polyfill，端到端贯通 |
| 0.1.13 | libnode 换 full flavor（原生 Intl + SQLite + inspector） |
| 0.1.14 | 新增 `dsh-intl-zh` 中文日期补丁 |
| 0.1.15 | 修 Proxy 不变量：`prototype` 拦截导致 11 个插件 import 失败 |
| 0.1.16 | 诊断可读性：插件装配统计行、`NARB_TRACE` 默认关、信号死亡按 SIGSYS 归类；Flutter 版与探针版版本号对齐；启动页（首次九步清单 / 平时桌面版品牌态） |
| 0.1.17 | 命名与标识：主应用改称 `dsh-android-<版本>-release.apk`、桌面名 `DSH Android`、补齐自适应图标接入点；`build_apk.sh flutter release` 直接出带版本号的包；许可证定为 AGPL-3.0 + 商业授权，设置页可查（ADR-0003） |

## 6. 相关文档

- `docs/07-harmonyos.md` §5：设备侧约束与解法索引
- `docs/05-limits.md` §3.5：三个边界的成因与代价
- `docs/01-runtime.md`：libnode 版本 / 体积 / 符号表
- `deliverables/libnode-rebuild/README.md`：换 so / 自编 full-icu 的完整操作

## 7. 许可证

采用 **AGPL-3.0 + 商业授权** 双轨（决策见 `docs/adr/0003-revert-to-agpl.md`）：

| 用途 | 要做什么 |
|---|---|
| 自己用、学习、研究、非营利 | 无义务 |
| 分发修改版 / 卖给他人 | ✅ 但必须公开完整源码，并以 AGPL-3.0 授权 |
| 部署成网络服务（SaaS、云手机） | ✅ 但须向使用者提供源码获取方式（第 13 条） |
| 闭源商用 | ❌ 须先取得书面授权（`COMMERCIAL.md`） |

APK 内可查：设置 → 关于 → 许可证。全文见 `LICENSE`（661 行，与 gnu.org 一致）；第三方组件归属见 `NOTICE.md`。
