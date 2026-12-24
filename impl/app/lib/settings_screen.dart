// SPDX-License-Identifier: AGPL-3.0-only
/// 设置页。原生控件，不走 IR：这是壳层自己的界面。
///
/// 结构照上游 `@deepseek-ai/dsh-client-ui-settings`（`SettingsRoot.module.css` +
/// 各插件往 `settings.section` / `settings.item` 槽位注册的条目）：
///
/// ```
/// ┌ 设置 ──────────────────────────────────────── ✕ ┐
/// │ 账号与余额  │  ← 右侧是当前分区的选项            │
/// │ 通用设置    │                                    │
/// │ 模型        │                                    │
/// │ 内置插件    │                                    │
/// │ Agent 预设  │                                    │
/// └──────────────────────────────────────────────────┘
/// ```
///
/// 左栏五个分区的 id / 标题 / order 与上游一一对应（见 [kSettingsSections]）；
/// 「通用设置」下的 12 个条目同理（见 [kGeneralEntries]），顺序就是 order。
///
/// 每个条目右侧给的是**真实状态**，不是占位：
///
///   * 外观 / 字号 / 工作步骤展示 / 代码工作视图 / 链接打开方式 / 繁忙时发送
///     —— 能改，值写进 [SettingsStore]（`filesDir/settings.json`）；
///     外观还会真的切主题（走 `onDarkModeChanged`，与 `main.dart` 的既有逻辑接上）。
///   * 权限 —— **桌面端那个「文件 / 命令范围」三档**，真读真写：读
///     `permissionPresets/catalog`，写 `settings/mutate`（见 `permission_presets.dart`）。
///     点这一行本身还进移动端自己的系统授权页（通知 / 无障碍 / 电池优化），
///     两件事不混在一个控件里。
///   * 性能与用量 / 当前版本 —— 只读。
///
/// 「快捷键」「会话日志上传」两行已删除：那是桌面客户端的能力，手机上没有对应
/// 入口，留一行永远点不动的「桌面端专属」只是噪声。
///
/// 账号与余额走**浏览器授权**：点登录只拿到一个授权 URL，交给系统浏览器
/// （`ACTION_VIEW`，零 WebView），密码永远不进本进程；授权码由平台经本机
/// 回环 `127.0.0.1:7020/oauth/callback` 直接回运行时。状态机见
/// `account_client.dart`，凭证落在运行时的本机存储里。
library settings_screen;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_info.dart' as info;
import 'account_client.dart';
import 'dsh_tokens.dart';
import 'harness_client.dart';
import 'host_boot.dart';
import 'icu_data_client.dart';
import 'ir.dart';
import 'kernel_client.dart';
import 'kernel_version_screen.dart';
import 'model_providers.dart';
import 'onboarding_permissions.dart';
import 'permission_presets.dart';
import 'phone_control_screen.dart';
import 'plugin_inventory.dart';
import 'plugin_manager.dart';
import 'renderer.dart';
import 'sandbox_client.dart';
import 'sandbox_files_screen.dart';
import 'sandbox_install_screen.dart';
import 'sandbox_fs_client.dart';
import 'settings_perf.dart';
import 'settings_prefs.dart';
import 'slots.dart';
import 'theme.dart';
import 'unix_bridge.dart' show HarnessCommandError;

/// 「让 Agent 帮我创建预设模式」预填到新会话输入框的提示词。
///
/// 顺序刻意是「先问、再给草稿、草稿要确认」：预设是要长期生效的行为配置，
/// 模型自作主张生成一版直接保存，等于用户没参与决策。
const String kCreatePresetDraft =
    '帮我创建一个 Agent 预设模式：请先问我用途和限制，再给出草稿让我确认。';

// ── 分区与条目的声明 ────────────────────────────────────────────────────────
//
// 这两个表是「和原版一模一样」的唯一事实来源：渲染顺序 = 表顺序 = 上游 order。
// 测试直接断言这两张表，再断言渲染出来的东西按同样的顺序排。

/// 一个设置分区。id 与上游 `settings.section` 的注册 id 一致。
class SettingsSectionSpec {
  /// 上游注册 id（`account` / `general` / …）。
  final String id;

  /// 左栏标题。
  final String label;

  /// 左栏图标。
  final IconData icon;

  /// 上游 order，越小越靠上。
  final int order;

  const SettingsSectionSpec(this.id, this.label, this.icon, this.order);
}

/// 内置分区，按 order 升序。
///
/// `phone` 是**我们自己的**分区，不是上游的：`@deepseek-ai/dsh-client-ui-settings`
/// 里没有「手机助手」这个概念（上游是桌面端，没有无障碍权限这回事）。order 取 12
/// 是刻意的 —— 紧跟在「模型」（10）之后、「内置插件」（15）之前：它改的是模型的
/// 能力边界，和「模型」是一组，而「内置插件」讲的是插件本身的安装与开关。
///
/// `sandbox`（沙箱设置）同理是**我们自己的**分区：上游没有「手机里的 Linux 沙箱」
/// 这回事（`SandboxManager` / `SandboxConfig` 都是本项目的原生层）。order 取 13
/// 紧挨着 `phone`（12）、仍在「内置插件」（15）之前：两者都是「这台设备自己的
/// 能力」（手机助手管无障碍 / 屏幕，沙箱管终端与 AI 命令跑在哪），是一组。
const List<SettingsSectionSpec> kSettingsSections = <SettingsSectionSpec>[
  SettingsSectionSpec('account', '账号与余额', Icons.account_circle_outlined, -10),
  SettingsSectionSpec('general', '通用设置', Icons.tune, 0),
  SettingsSectionSpec('models', '模型', Icons.memory, 10),
  SettingsSectionSpec('phone', '手机助手', Icons.phone_android, 12),
  SettingsSectionSpec('sandbox', '沙箱设置', Icons.folder_outlined, 13),
  SettingsSectionSpec('kernel', 'DSH 内核版本', Icons.system_update_alt_outlined, 14),
  SettingsSectionSpec('plugins', '内置插件', Icons.extension, 15),
  SettingsSectionSpec('agent-presets', 'Agent 预设', Icons.auto_awesome_outlined, 20),
];

/// 「通用设置」下的一项。id 与上游 `settings.item` 一致。
class SettingsEntrySpec {
  final int order;
  final String id;
  final String title;

  const SettingsEntrySpec(this.order, this.id, this.title);
}

/// 「通用设置」的 12 个条目，按 order 升序。
///
/// 曾经还有 `shortcuts`（order 16）与 `session-log-upload`（order 90）两行：
/// 都是桌面客户端才有的能力，手机上永远点不动。禁用行留着是为了「让用户知道
/// 上游有这个能力」，但两行加起来的唯一作用是让人反复点到一个没反应的地方 ——
/// 现在删掉了，order 的空档（16 / 90）保留原值，新增条目插空即可。
///
/// `session-log-*` 在上游是按上传目标拆成多条（`session-log-local` 等），
/// 这里本来合成一条 `session-log-upload` —— 它们在桌面端是同一个开关的三个目标。
///
/// `icu-data`（order 31）与 `linux-sandbox`（order 32）是**我们自己的**条目，
/// 紧跟「性能与用量」：它们同样是「这台机器现在装了多少东西」的一类事实，
/// 只是可以被用户改（下载/删除）。
const List<SettingsEntrySpec> kGeneralEntries = <SettingsEntrySpec>[
  SettingsEntrySpec(-20, 'permission', '权限'),
  SettingsEntrySpec(10, 'appearance', '外观'),
  SettingsEntrySpec(11, 'font-size', '字号大小'),
  SettingsEntrySpec(12, 'transcript-view', '工作步骤展示'),
  SettingsEntrySpec(15, 'developer-tools', '显示代码工作视图'),
  SettingsEntrySpec(17, 'link-opening', '网页链接默认打开方式'),
  SettingsEntrySpec(20, 'composer-enter', '繁忙时的发送行为'),
  SettingsEntrySpec(30, 'performance-usage', '性能与用量'),
  SettingsEntrySpec(31, 'icu-data', '完整国际化数据'),
  SettingsEntrySpec(32, 'linux-sandbox', 'Linux 沙箱'),
  SettingsEntrySpec(33, 'kernel-version', 'DSH 内核版本'),
  SettingsEntrySpec(100, 'current-version', '当前版本'),
];

/// 一个「值 + 文字」的可选项。
class SettingsOption {
  final String value;
  final String label;

  const SettingsOption(this.value, this.label);
}

/// 外观三态。默认跟随系统 —— 与上游一致，也是唯一不会替用户做决定的选项。
const List<SettingsOption> kAppearanceOptions = <SettingsOption>[
  SettingsOption('light', '浅色'),
  SettingsOption('dark', '深色'),
  SettingsOption('system', '跟随系统'),
];

/// 字号三档。scale 见 [_SettingsScreenState._fontScaleValue]。
const List<SettingsOption> kFontScaleOptions = <SettingsOption>[
  SettingsOption('small', '小'),
  SettingsOption('default', '标准'),
  SettingsOption('large', '大'),
];

/// 工作步骤展示：折叠（默认）/ 展开。
const List<SettingsOption> kTranscriptOptions = <SettingsOption>[
  SettingsOption('collapsed', '折叠'),
  SettingsOption('expanded', '展开'),
];

/// 网页链接默认打开方式。
const List<SettingsOption> kLinkOpeningOptions = <SettingsOption>[
  SettingsOption('inapp', '应用内打开'),
  SettingsOption('browser', '系统浏览器'),
];

/// Agent 还在跑的时候按发送键怎么办。
const List<SettingsOption> kComposerEnterOptions = <SettingsOption>[
  SettingsOption('queue', '排队'),
  SettingsOption('interrupt', '打断'),
];

/// 一个 Agent 预设。
class AgentPreset {
  final String id;
  final String label;
  final String description;

  const AgentPreset(this.id, this.label, this.description);
}

/// 四个预设。数据来源是上游 Agent 预设的默认集合；读不到用户自定义预设时
/// 就显示这四个，并默认选中「标准」。
const List<AgentPreset> kAgentPresets = <AgentPreset>[
  AgentPreset('standard', '标准', '先规划再执行，关键步骤会先确认'),
  AgentPreset('ptc', 'PTC', 'Plan-Then-Confirm：动手前把计划交给你过一遍'),
  AgentPreset('minimal', '极简', '少说话，直接给结果'),
  AgentPreset('creative', '创造模式', '先发散多套方案，再收敛到一套'),
];

// ── 页面 ────────────────────────────────────────────────────────────────────

class SettingsScreen extends StatefulWidget {
  final PluginRegistry registry;
  final List<IrNode> pluginSections;
  final String appVersion;
  final ValueChanged<bool>? onDarkModeChanged;
  final bool darkMode;

  /// 插件管理要的运行时连接。null = 这个平台没有内嵌运行时（桌面、测试），
  /// 此时「内置插件」分区只显示一句「运行时未连接」，不假装有一份列表。
  ///
  /// 传 [HarnessBridge] 而不是 `UnixHarnessBridge`：这一页只需要 `request()`，
  /// 测试里能注入一个假实现，不必为了读几个字段拉起一个 socket。
  final HarnessBridge? bridge;

  /// 运行时状态（冷启动进度 / 已就绪）。null 表示这个平台没有内嵌运行时
  /// （桌面、测试），此时「性能与用量」那一行显示的是「未接入」而不是假的绿点。
  final ValueListenable<String>? runtimeStatus;

  /// 运行期插件 UI 导出诊断（`slots` 命令的结果摘要）。设置页的「内置插件」
  /// 分区已改为上游库存页，不再渲染诊断行；字段保留给壳层传递，避免破坏调用方。
  final ValueListenable<SlotDiagnostics?>? slotInfo;

  /// 本地偏好存储。null = 现造一个（走 `ai.dsh/host` 的 `paths` 落
  /// `filesDir/settings.json`）。测试注入一个 `SettingsStore(persist: false)`
  /// 就能拿到「点了以后存了什么」。
  final SettingsStore? store;

  /// 「通用设置 → 权限」的跳转：默认 push [OnboardingPermissionsScreen]。
  ///
  /// 这个条目以前是禁用行（「桌面端专属」）。移动端其实有它自己的权限要管 ——
  /// 通知、无障碍、电池优化，所以它现在是一个真入口：打开就是首启那一页引导，
  /// 状态现查，不是一段静态说明。
  final void Function(BuildContext context)? onOpenPermissionGuide;

  /// 「让 Agent 帮我创建预设模式」的落点。
  ///
  /// 实现方（HomeShell）负责三件事：关闭设置页、新建会话、把 [kCreatePresetDraft]
  /// 预填进输入框。设置页自己不碰导航栈 —— 它只知道「点了之后会被带回主界面」，
  /// 这样桌面/测试注入不了回调时按钮照旧可用（降级成只读说明）。
  final ValueChanged<String>? onCreateSessionWithDraft;

  /// 权限引导页用的通道客户端（测试注入假实现）。null = 现造一个。
  final PermissionsClient? permissionsClient;

  /// DeepSeek 账号登录的节奏（轮询间隔 / 总超时）。
  ///
  /// 生产值是 1 秒 / 3 分钟（见 [AccountFlowTimings.production]）。测试必须能
  /// 注入短值 —— 3 分钟的超时不可能靠真的等，而「超时分支」恰恰是最需要被
  /// 测到的一段。
  final AccountFlowTimings accountTimings;

  /// 宽窄断点：**内容宽度** ≥ 768 时用「左侧选项 / 右侧内容」。
  ///
  /// 用 LayoutBuilder 拿可用宽度而不是 `MediaQuery.size`：这个页面是被 push
  /// 进来的整页，可用宽度才是布局的真值；平板上还要减掉系统栏。
  static const double wideBreakpoint = 768;

  /// 左侧竖栏宽度 —— 上游 `SettingsRoot.module.css` 的 `.nav{width:188px}`。
  static const double navWidth = 188;

  /// 面板宽 —— 上游 `.root{width:800px}`。可用宽度不够时按 [panelGap] 收窄。
  static const double panelWidth = 800;

  /// 面板高 —— 上游 `.root{height:min(800px, 100vh - 2 * gap)}`。
  static const double panelHeight = 800;

  /// 面板与窗口边缘的间距（上游那条 `100vh - 2*gap` 里的 gap）。
  static const double panelGap = 24;

  /// 首次打开时落在哪个分区（`kSettingsSections` 里的 id）。null = 「通用设置」。
  ///
  /// 侧栏账号菜单的「登录 DeepSeek 账号」靠它直接落到 `account` 分区 ——
  /// 用户点的就是「登录」，再让他在设置里找一遍「账号与余额」是多余的一步。
  final String? initialSection;

  /// 「沙箱设置 → 打开沙箱文件」压栈时用的数据源（测试注入假实现）。
  final SandboxFsClient sandboxFs;

  /// 「DSH 内核版本」页的通道实现（测试注入假实现）。
  final KernelClient? kernelClient;

  const SettingsScreen({
    super.key,
    required this.registry,
    this.pluginSections = const [],
    this.appVersion = info.appVersion,
    this.darkMode = false,
    this.onDarkModeChanged,
    this.runtimeStatus,
    this.bridge,
    this.slotInfo,
    this.store,
    this.onOpenPermissionGuide,
    this.permissionsClient,
    this.accountTimings = AccountFlowTimings.production,
    this.onCreateSessionWithDraft,
    this.initialSection,
    this.sandboxFs = const SandboxFsClient(),
    this.kernelClient,
  });

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  // ── 主题 ──────────────────────────────────────────────────────────────
  //
  // 主题的真值在 main.dart（`_DshAppState._dark`）。这里只跟它同步 + 往上回报，
  // 不自己另存一份状态 —— 两份状态一定会有一份是错的。
  late bool _dark = widget.darkMode;

  /// 外观三态。初值从 `widget.darkMode` 推：打开时是深色就显示「深色」，
  /// 否则显示「跟随系统」（壳层没有第三种信息可推）。
  late String _appearance = widget.darkMode ? 'dark' : 'system';

  // ── 本地偏好 ──────────────────────────────────────────────────────────
  late final SettingsStore _store = widget.store ?? SettingsStore();

  late String _fontScale = 'default';
  late String _transcriptView = 'collapsed';
  late bool _codeWorkView = false;
  late String _linkOpening = 'browser';
  late String _composerEnter = 'queue';
  late String _agentPreset = 'standard';
  late String _presetDefault = 'standard';

  /// 「添加模型提供商」是否展开（`settings.item` 下面的两个子项）。
  bool _providersExpanded = false;

  /// 「性能与用量」的数据。日志读到之前是 [PerfUsage.unknown]。
  PerfUsage _perf = PerfUsage.unknown;

  /// 「完整国际化数据」的状态。null = 还没读到（首帧之前 / 通道不可用）。
  ///
  /// 为什么不像 [PerfUsage] 那样在必要时才读：这一行要显示「已安装 / 未安装」，
  /// 用户一进设置页就该看到真值，而不是先空着再跳一下。
  IcuStatus? _icu;

  /// 安装/删除请求已经发出、还没回包（挡住重复点击）。
  ///
  /// 与 [IcuStatus.busy] 分开：那个是**原生侧的真实阶段**（下载/解包/校验），
  /// 这是「本次点击的回包还没到」。两者的窗口不一样，混用会让按钮在
  /// `install` 还在路上时看起来可点。
  bool _icuRequesting = false;

  /// 下载中的轮询定时器。原生侧只有 `MethodChannel`（没有事件流），
  /// 进度靠问；`dispose` 必须停掉，否则测试会报 "Timer is still pending"。
  Timer? _icuPoll;

  /// 「Linux 沙箱」的状态。null = 还没读到 / 通道不可用（与 [_icu] 同构）。
  SandboxStatus? _sandbox;

  /// [_loadSandbox] 是否已经跑完一次（无论成功、失败还是通道缺失）。
  ///
  /// 用来区分「还在读状态」与「读完了但平台不支持」：没有这个标记时，真机
  /// 首帧 `_sandbox == null` 会先闪一下「此平台不支持」。
  bool _sandboxLoaded = false;

  /// 安装/删除请求已发出、还没回包（挡住重复点击）。
  bool _sandboxRequesting = false;

  /// 沙箱安装中的轮询定时器（600ms，同 ICU）。
  Timer? _sandboxPoll;

  /// 「沙箱设置」分区里的配置（`SandboxConfig`，落在原生 `sandbox_config.json`）。
  ///
  /// 进入分区时读一次（`_loadSandboxConfig`）；每次修改先改本地再 `setConfig`，
  /// 失败回滚并提示。通道不可用时这份值不参与渲染（那一页只显示「此平台不支持」）。
  SandboxConfig _sandboxConfig = const SandboxConfig.defaults();

  /// 最近一次**原生已确认**的配置（成功写入或 `getConfig` 读回）。写失败时
  /// 回滚到这个值，而不是盲猜「上一次的 UI 值」。
  SandboxConfig _sandboxConfigCommitted = const SandboxConfig.defaults();

  /// 用户修改代次：每次用户选择都自增。回包只有在代次仍是最新时才改 UI/toast；
  /// `_loadSandboxConfig` 的初始读回也必须比对，不能盖掉期间用户改的新值。
  int _sandboxConfigGen = 0;

  /// 串行队列是否在跑（同一时刻只有一个 `setConfig` 在途）。
  bool _sandboxConfigFlushing = false;

  /// 等待发送的最新目标配置：连点多个选项时合并成最后一次选择。
  SandboxConfig? _sandboxConfigQueued;

  /// 当前分区。默认打开「通用设置」—— 上游那里是设置面板的默认落点
  /// （order 表只给了顺序，没给默认选中项；账号分区虽然现在有「登录」这个
  /// 主动作，但它不是每次进设置都要做的事，落在通用设置上更直接）。
  /// 显式指定了 [SettingsScreen.initialSection] 时以它为准。
  late String _activeId = widget.initialSection ?? 'general';

  /// The host channel is the only place that knows the app's filesDir, so the
  /// endpoint config is read and written there. Key material never crosses this
  /// channel: the reply says "has a key", never what it is.
  static const _host = MethodChannel('ai.dsh/host');

  /// 「完整国际化数据」的通道封装。与 [_host] 同一个通道，只是把四个方法
  /// 收窄成 [IcuStatus]。
  static const IcuDataClient _icuClient = IcuDataClient();

  /// 「Linux 沙箱」的通道封装（同一个 `ai.dsh/host` 通道）。
  static const SandboxClient _sandboxClient = SandboxClient();

  final _baseUrl = TextEditingController();
  final _model = TextEditingController();
  final _apiKey = TextEditingController();

  /// 表单里那两格要能主动拿焦点：「自定义」从 BASE URL 开始填，第三方提供商
  /// 只剩 API Key 要填，各给各的。
  final _baseUrlFocus = FocusNode();
  final _apiKeyFocus = FocusNode();

  /// 「本机接入点」这一块在内容列表里的锚点 —— 点完两个入口要滚到它。
  final _endpointForm = GlobalKey();

  /// 内容列表的滚动控制器。锚点还没被懒列表建出来时（滚得很远），先用它兜底
  /// 滚到末尾再重试 ensureVisible。
  final _listScroll = ScrollController();

  String _protocol = kDefaultLlmProtocol;
  bool _hasKey = false;
  bool _saving = false;
  String? _hint;

  /// API Key 默认遮挡，右侧「显示 / 隐藏」切换。
  bool _obscureKey = true;

  /// 三格的行内错误。空对象 = 全部通过。
  LlmEndpointErrors _errors = LlmEndpointErrors.none;

  // ── DeepSeek 账号 ─────────────────────────────────────────────────────
  //
  // 真值在运行时（账号平台把凭证写进自己的 filesDir 存储）。这里只缓存最近
  // 一次 `account/getState` 的结果，以及 UI 需要的资料 / 余额 —— 三份都能被
  // 下一次读取整体替换，不做局部合并（合并过的状态没人能说清是哪一版）。
  AccountView _accountView = AccountView.signedOut;
  AccountProfile? _profile;
  AccountBalance? _balance;

  /// 登录状态机的当前帧。`idle` = 没有登录在跑。
  AccountFlowState _flowPhase = AccountFlowState.idle;

  /// 读状态 / 读余额 / 退出登录失败时的可读原因。
  String? _accountError;

  /// 正在退出登录（二次确认之后、`signOut` 返回之前）。
  bool _accountBusy = false;

  /// 进行中的登录。widget 销毁时必须 dispose，否则定时器会漏。
  AccountSignInFlow? _signIn;

  // ── 权限模式（三档）─────────────────────────────────────────────────
  //
  // 真值在 host：`permissionPresets/catalog` 的 `defaultPreset`。这里只是最近一次
  // 读取的缓存，写入成功后整体替换（不做局部合并 —— 合并过的状态没人说得清
  // 是哪一版）。null = 还没读到（读失败看 [_permissionError]）。
  PermissionCatalog? _permissionCatalog;
  bool _permissionLoading = false;

  /// 读 / 写失败的可读原因。非 null 时那一行显示原因而不是选择框。
  String? _permissionError;

  /// 正在写（挡住重复点击）。
  bool _permissionSaving = false;

  @override
  void initState() {
    super.initState();
    _loadLlmConfig();
    _applyStoredPrefs();
    _loadPerf();
    // 账号状态开机就读：用户从侧栏进来时不该先看到「未登录」再跳成已登录。
    // 没有桥（桌面 / 测试）时不发 RPC —— `_loadAccount` 自己会判。
    unawaited(_loadAccount());
    // 权限模式的默认值也在 host，开机就读一次：进设置页时「权限」那一行要么
    // 已经是真值，要么是明确的失败原因，不该先显示一个空下拉再跳。
    unawaited(_loadPermissionCatalog());
    // 完整国际化数据：读一次状态。桌面/测试没有这条通道，回 unavailable，
    // 那一行显示「未接入」而不是「未安装」——两者是不同的真相。
    unawaited(_loadIcu());
    // Linux 沙箱：同样开机读一次；通道不存在时那一行显示「当前平台不适用」。
    unawaited(_loadSandbox());
    // 直接从「沙箱设置」分区打开（`initialSection: 'sandbox'`）时把配置也读上。
    if (_activeId == 'sandbox') unawaited(_loadSandboxConfig());
  }


  @override
  void didUpdateWidget(covariant SettingsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 主题由外层决定：外层换了一边，这一页里的 IR 渲染也要跟着换。
    if (oldWidget.darkMode != widget.darkMode) {
      _dark = widget.darkMode;
    }
  }

  @override
  void dispose() {
    // 登录状态机的定时器必须在这里停：widget 走了还在轮询，等于一个看不见的
    // 后台循环，测试里会直接报「Timer is still pending」。
    _signIn?.dispose();
    _signIn = null;
    _icuPoll?.cancel();
    _icuPoll = null;
    _sandboxPoll?.cancel();
    _sandboxPoll = null;
    _baseUrl.dispose();
    _model.dispose();
    _apiKey.dispose();
    _baseUrlFocus.dispose();
    _apiKeyFocus.dispose();
    _listScroll.dispose();
    super.dispose();
  }

  /// 把 `settings.json` 里的值读回来。外观**不**在这里应用：主题归 main.dart，
  /// 这一页只负责「用户点了什么就回报什么」，重新打开时以壳层的状态为准。
  Future<void> _applyStoredPrefs() async {
    await _store.load();
    if (!mounted) return;
    setState(() {
      _fontScale = _store.stringOf(SettingsKeys.fontScale, _fontScale);
      _transcriptView = _store.stringOf(SettingsKeys.transcriptView, _transcriptView);
      _codeWorkView = _store.boolOf(SettingsKeys.codeWorkView, fallback: _codeWorkView);
      _linkOpening = _store.stringOf(SettingsKeys.linkOpening, _linkOpening);
      _composerEnter = _store.stringOf(SettingsKeys.composerEnter, _composerEnter);
      _agentPreset = _store.stringOf(SettingsKeys.agentPreset, _agentPreset);
      _presetDefault = _store.stringOf(SettingsKeys.agentPresetDefault, _presetDefault);
    });
  }

  /// 解包记录在 harness.log 里。读不到（桌面 / 测试 / 还没解包过）就保持
  /// 「尚未取得」，不编数字。
  Future<void> _loadPerf() async {
    if (!HostBootstrap.isSupported) return;
    // 解包那行在日志靠前的位置，默认的 16 KB 尾巴可能已经滚过去了。
    final log = await HostBootstrap.readLog(maxChars: 262144);
    if (!mounted) return;
    setState(() => _perf = PerfUsage.parse(log));
  }

  /// Fills the form from the saved file. A missing channel (desktop, tests) is
  /// not an error: the form just stays empty instead of blocking the screen.
  Future<void> _loadLlmConfig() async {
    try {
      final value = await _host.invokeMapMethod<String, dynamic>('llmConfig');
      if (!mounted || value == null) return;
      final protocol = value['protocol'] as String? ?? kDefaultLlmProtocol;
      setState(() {
        _baseUrl.text = (value['baseURL'] as String?) ?? '';
        _model.text = (value['model'] as String?) ?? '';
        _protocol = kLlmProtocols.contains(protocol) ? protocol : kDefaultLlmProtocol;
        _hasKey = value['hasKey'] == true;
      });
    } catch (_) {
      // Deliberately silent: this screen is also built on platforms with no
      // embedded runtime, and an unavailable setting is not a startup failure.
    }
  }

  /// Saves the endpoint.
  ///
  /// Validation runs first and blocks the write: a half-valid config would be
  /// rejected by `LlmConfig.save()` on the platform side anyway, and letting the
  /// user find that out from a generic error is worse than marking the field.
  ///
  /// Restarting the runtime from here would publish a new socket/token that the
  /// app's single bridge has no way to adopt (the notifier lives above this
  /// screen), and a half-reconnected shell is a worse bug than a manual
  /// restart. So the honest contract is: persist now, take effect when the
  /// runtime next starts — which is exactly what the platform side guarantees.
  Future<void> _saveLlmConfig() async {
    final errors = validateLlmEndpoint(
      baseURL: _baseUrl.text,
      model: _model.text,
      apiKey: _apiKey.text,
    );
    if (errors.hasError) {
      setState(() {
        _errors = errors;
        _hint = null;
        _saving = false;
      });
      return;
    }
    setState(() {
      _saving = true;
      _errors = LlmEndpointErrors.none;
      _hint = null;
    });
    try {
      await _host.invokeMethod<bool>('setLlmConfig', <String, dynamic>{
        'baseURL': _baseUrl.text.trim(),
        'model': _model.text.trim(),
        'protocol': _protocol,
        'apiKey': _apiKey.text.trim(),
      });
      if (!mounted) return;
      setState(() {
        _hasKey = _apiKey.text.trim().isNotEmpty;
        _hint = '已保存，重启运行时后生效';
      });
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() => _hint = e.message ?? '保存失败');
    } on MissingPluginException {
      if (!mounted) return;
      setState(() => _hint = '当前平台没有可配置的运行时');
    } catch (e) {
      if (!mounted) return;
      setState(() => _hint = '保存失败：$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  // ── 偏好的写入 ────────────────────────────────────────────────────────

  double get _fontScaleValue {
    if (_fontScale == 'small') return 0.875;
    if (_fontScale == 'large') return 1.15;
    return 1.0;
  }

  /// 外观切换。三种选择都要落到「壳层现在是深色还是浅色」这一件事上：
  /// 选「跟随系统」时按当前系统亮度算，然后把结果往上报。
  void _setAppearance(String value) {
    setState(() => _appearance = value);
    _store.put(SettingsKeys.appearance, value);
    final platformDark = MediaQuery.of(context).platformBrightness == Brightness.dark;
    final dark = value == 'dark' || (value == 'system' && platformDark);
    setState(() => _dark = dark);
    final notify = widget.onDarkModeChanged;
    if (notify != null) notify(dark);
  }

  void _setFontScale(String value) {
    setState(() => _fontScale = value);
    _store.put(SettingsKeys.fontScale, value);
  }

  void _setTranscriptView(String value) {
    setState(() => _transcriptView = value);
    _store.put(SettingsKeys.transcriptView, value);
  }

  void _setCodeWorkView(bool value) {
    setState(() => _codeWorkView = value);
    _store.putBool(SettingsKeys.codeWorkView, value);
  }

  void _setLinkOpening(String value) {
    setState(() => _linkOpening = value);
    _store.put(SettingsKeys.linkOpening, value);
  }

  void _setComposerEnter(String value) {
    setState(() => _composerEnter = value);
    _store.put(SettingsKeys.composerEnter, value);
  }

  void _selectPreset(String id) {
    setState(() => _agentPreset = id);
    _store.put(SettingsKeys.agentPreset, id);
  }

  void _setPresetAsDefault() {
    setState(() => _presetDefault = _agentPreset);
    _store.put(SettingsKeys.agentPresetDefault, _agentPreset);
    _toast('已设为新任务默认：${_presetLabel(_agentPreset)}');
  }

  String _presetLabel(String id) {
    for (final p in kAgentPresets) {
      if (p.id == id) return p.label;
    }
    return kAgentPresets.first.label;
  }

  String _optionLabel(List<SettingsOption> options, String value) {
    for (final o in options) {
      if (o.value == value) return o.label;
    }
    return options.isEmpty ? '' : options.first.label;
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(text, style: const TextStyle(fontSize: 13)),
      duration: const Duration(seconds: 3),
    ));
  }

  /// 读一次权限目录。没有桥（桌面 / 测试）就不发 RPC —— 那一行会显示
  /// 「运行时未连接」而不是一个空下拉。
  Future<void> _loadPermissionCatalog() async {
    final bridge = widget.bridge;
    if (bridge == null) return;
    setState(() {
      _permissionLoading = true;
      _permissionError = null;
    });
    try {
      final catalog = await PermissionPresetsClient(bridge).catalog();
      if (!mounted) return;
      setState(() {
        _permissionCatalog = catalog;
        _permissionLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _permissionLoading = false;
        _permissionError = _permissionReadable(e);
      });
    }
  }

  /// 把选中的档设为**新会话**的默认权限。
  ///
  /// 这里只改默认值，不动当前会话：`settings/mutate` 写的是
  /// `permission.defaultPreset`（Config 里那一项），而当前会话的权限是会话内
  /// 事件（`permission/preset`）。`permissionPresets/catalog` 也没有 `sessionId`
  /// 形参（`dsh-permission-presets/lib/typert.host.js:28` 的 `parameters: []`），
  /// 所以「切换当前会话」在手机端没有通道 —— 提示语因此写「新会话生效」。
  Future<void> _setPermissionPreset(String id) async {
    final bridge = widget.bridge;
    if (bridge == null) return;
    if (_permissionSaving || id == _permissionCatalog?.defaultPreset) return;
    setState(() {
      _permissionSaving = true;
      _permissionError = null;
    });
    try {
      final written = await PermissionPresetsClient(bridge).setDefaultPreset(id);
      if (!mounted) return;
      final previous = _permissionCatalog;
      setState(() {
        _permissionSaving = false;
        // 写成功后那次重读可能失败（`setDefaultPreset` 会退化成只带 id 的目录）。
        // 那时候保留上一次读到的可选项，只换当前值 —— 否则下拉会空掉。
        _permissionCatalog = written.options.isEmpty && previous != null
            ? PermissionCatalog(
                options: previous.options,
                defaultOptions: previous.defaultOptions,
                defaultPreset: written.defaultPreset,
              )
            : written;
      });
      // 文案写「新会话」不是保守，是事实：见方法头注释。
      _toast('已设为新会话默认权限：${_permissionLabel(id)}（新会话生效）');
    } catch (e) {
      if (!mounted) return;
      // 写失败**不**记进 [_permissionError]：那个字段的语义是「读不到目录」，
      // 它同时决定这一行能不能选、点一下是重试还是进系统授权页。一次写失败
      // 只该是一条提示，选择框保持原值（后端也没改，本地不该假装改了）。
      setState(() => _permissionSaving = false);
      _toast('权限模式没改成：${_permissionReadable(e)}');
    }
  }

  String _permissionLabel(String id) {
    for (final p in _permissionCatalog?.options ?? const <PermissionPreset>[]) {
      if (p.id == id) return p.label;
    }
    return id;
  }

  /// 权限读写的可读原因。`HarnessCommandError` 的 `code` 是给搜索用的稳定标识，
  /// `message` 是后端原话，两个都要露出来 —— 只说「失败了」用户没法查。
  String _permissionReadable(Object error) {
    if (error is PermissionCatalogError) return error.message;
    if (error is PermissionRevisionConflict) return '设置被另一个编辑改过，重读后仍冲突';
    if (error is HarnessCommandError) {
      if (error.code == 'gateway/service-unavailable') return '这个部署没有启用权限预设';
      return '${error.code}：${error.message}';
    }
    if (error is TimeoutException) return '运行时没有响应';
    return '$error';
  }

  /// 「通用设置 → 权限」那一行。
  ///
  /// 一行放两件事，各自有各自的控件，不混：
  ///
  ///   * 右侧下拉 = **桌面端那个三档权限范围**（文件/命令能不能写），真读真写；
  ///   * 点这一行的其余部分 = 移动端自己的系统授权页（通知 / 无障碍 / 电池优化）。
  ///
  /// 之所以还要保留第二件事：这两件事在手机上确实是两件事，而系统授权页是
  /// 首启引导的同一页（「重新查看」靠它），删掉入口等于让用户找不到回来。
  Widget _permissionRow(SettingsEntrySpec spec, DshTokens t) {
    final catalog = _permissionCatalog;
    final presetOptions = <SettingsOption>[
      for (final p in catalog?.defaultOptions ?? const <PermissionPreset>[])
        SettingsOption(p.id, p.label),
    ];
    // 读不到时的禁用原因，按「为什么」分四种，不合并成一句「不可用」。
    //
    // 标签必须**短**：它在行的右侧只占 2/5 宽，长文案会横向溢出（发布版里就是
    // 一条黄黑故障条纹）。详细原因因此放 subtitle，标签只给分类。
    String? disabledReason;
    if (widget.bridge == null) {
      disabledReason = '运行时未连接';
    } else if (_permissionError != null) {
      disabledReason = '读取失败';
    } else if (_permissionLoading || catalog == null) {
      disabledReason = '读取中';
    } else if (presetOptions.isEmpty) {
      disabledReason = '没有可用预设';
    }

    Widget control;
    if (disabledReason != null) {
      // 原因已经画成右侧标签，控件位留空 —— 不给一个点了没反应的下拉。
      control = const SizedBox.shrink();
    } else if (_permissionSaving) {
      control = const SizedBox(
        width: 14,
        height: 14,
        child: CircularProgressIndicator(strokeWidth: 1.8),
      );
    } else {
      control = _select(
        key: const Key('settings-select-permission'),
        value: catalog!.defaultPreset,
        options: presetOptions,
        onChanged: (value) => unawaited(_setPermissionPreset(value)),
      );
    }

    return _settingRow(
      id: spec.id,
      label: spec.title,
      subtitle: _permissionError != null
          // 读失败时把「点一下能救」写在同一行里，否则这一行就只剩一句抱怨。
          ? '读不到权限模式：$_permissionError（点这一行重试）'
          : (widget.bridge == null
              ? '需要连上运行时才能读写权限模式；点这一行只管系统授权'
              : '新会话的默认权限模式；点这一行管理通知 / 无障碍等系统授权'),
      control: control,
      disabledReason: disabledReason,
      // 读失败 → 点击重读；其余情况 → 进移动端的系统授权页。
      onTap: _permissionError != null && widget.bridge != null
          ? () => unawaited(_loadPermissionCatalog())
          : _openPermissionGuide,
    );
  }

  /// 打开权限引导。「重新查看」与首启是**同一页**：两套会让一处改了另一处忘。
  void _openPermissionGuide() {
    final override = widget.onOpenPermissionGuide;
    if (override != null) {
      override(context);
      return;
    }
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => OnboardingPermissionsScreen(
        client: widget.permissionsClient,
        store: _store,
      ),
    ));
  }

  // ── 构建 ──────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final items = _navItems();
    var active = items.first;
    for (final item in items) {
      if (item.id == _activeId) {
        active = item;
        break;
      }
    }
    final children = _bodyFor(active.id, t);
    final media = MediaQuery.of(context);
    final scale = media.textScaleFactor * _fontScaleValue;
    return MediaQuery(
      data: media.copyWith(textScaleFactor: scale),
      child: Builder(
        builder: (context) => Scaffold(
          backgroundColor: t.bgOverlay,
          body: SafeArea(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final wide = constraints.maxWidth >= SettingsScreen.wideBreakpoint;
                return wide
                    ? _wideBody(items, active, children, t, constraints)
                    : _narrowBody(items, active, children, t);
              },
            ),
          ),
        ),
      ),
    );
  }

  /// 左栏的项：五个内置分区 + 插件往 `settings.section` 注册的每一项。
  List<_NavItem> _navItems() {
    final items = <_NavItem>[
      for (final spec in kSettingsSections) _NavItem(spec.id, spec.label, spec.icon),
    ];
    for (final node in widget.pluginSections) {
      items.add(_NavItem('plugin-${node.id}', _sectionLabelOf(node), Icons.widgets_outlined));
    }
    return items;
  }

  /// 宽屏：800×min(800, 100vh-2gap) 的居中面板，内部是
  /// grid `"title header" / "nav options"`、列宽 `188px minmax(0,1fr)`。
  ///
  /// Flutter 没有 CSS grid，这里翻成一个 Column（标题行）+ 一个 Row（两列）；
  /// 「左窄右宽、各自独立滚动」的语义是一样的。
  Widget _wideBody(
    List<_NavItem> items,
    _NavItem active,
    List<Widget> children,
    DshTokens t,
    BoxConstraints constraints,
  ) {
    final width = math.min(
      SettingsScreen.panelWidth,
      math.max(0.0, constraints.maxWidth - 2 * SettingsScreen.panelGap),
    );
    final height = math.min(
      SettingsScreen.panelHeight,
      math.max(0.0, constraints.maxHeight - 2 * SettingsScreen.panelGap),
    );
    return Center(
      child: Container(
        key: const Key('settings-panel'),
        width: width,
        height: height,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: t.bgLayer2,
          borderRadius: BorderRadius.circular(DshTokens.radiusXl),
          border: Border.all(color: t.borderL2, width: DshTokens.hairline),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _titleRow(t),
            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(
                    key: const Key('settings-nav'),
                    width: SettingsScreen.navWidth,
                    child: _navList(items, active.id, t, vertical: true),
                  ),
                  Expanded(
                    child: Column(
                      key: const Key('settings-content'),
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(
                          child: ListView(
                            key: const Key('settings-list'),
                            controller: _listScroll,
                            // `.options{padding:0 24px 24px}` + overflow-y:auto
                            padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
                            children: children,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 窄屏：标题行 + 一行横条分区 + 内容。
  ///
  /// 上游没有这个尺寸的规则（它固定 188 竖栏 + 800 模态，窄屏只会被裁）。
  /// 这三段是本项目的移动端适配，只为让手机上的设置仍然可点。
  Widget _narrowBody(
    List<_NavItem> items,
    _NavItem active,
    List<Widget> children,
    DshTokens t,
  ) {
    return Column(
      children: [
        _header(t),
        KeyedSubtree(
          key: const Key('settings-nav'),
          child: _navList(items, active.id, t, vertical: false),
        ),
        Expanded(
          child: ListView(
            key: const Key('settings-list'),
            controller: _listScroll,
            padding: const EdgeInsets.fromLTRB(16, 2, 16, 28),
            children: children,
          ),
        ),
      ],
    );
  }

  /// 面板标题行：`padding:22px 12px 8px 24px; font-size:16px; line-height:24px`，
  /// 右侧是 28×28 / 图标 14 的关闭按钮。
  Widget _titleRow(DshTokens t) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 22, 22, 8),
      child: Row(
        children: [
          Expanded(
            child: Text(
              '设置',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w500,
                height: 24 / 16, // `.navTitle{line-height:24px}`
                color: t.labelPrimary,
              ),
            ),
          ),
          _closeButton(t),
        ],
      ),
    );
  }

  /// 28×28 的圆形关闭按钮 —— 上游 `.close{width:28px;height:28px;border-radius:28px}`，
  /// 图标 14。不用 IconButton：它自带 48 的最小点按尺寸，塞进标题行会撑高。
  Widget _closeButton(DshTokens t) {
    return InkWell(
      key: const Key('settings-close'),
      customBorder: const CircleBorder(),
      onTap: () => Navigator.of(context).maybePop(),
      child: SizedBox(
        width: 28,
        height: 28,
        child: Icon(Icons.close, size: 14, color: t.labelPrimary),
      ),
    );
  }

  /// 顶部标题行（窄屏）。原版窄屏把标题和关闭按钮放在同一行（`settings.title`
  /// 与 `settings.header` 两个格子），没有 AppBar 那条分隔线 —— 这里照做，
  /// 高度靠 padding 撑，省下一条 56px 的导航栏。
  Widget _header(DshTokens t) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 18, 12, 0),
      child: Row(
        children: [
          Text(
            '设置',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w500, color: t.labelPrimary),
          ),
          const Spacer(),
          IconButton(
            key: const Key('settings-close'),
            icon: Icon(Icons.close, size: 18, color: t.labelSecondary),
            onPressed: () => Navigator.of(context).maybePop(),
            visualDensity: VisualDensity.compact,
            tooltip: '关闭',
          ),
        ],
      ),
    );
  }

  /// 分区列表。宽屏是竖栏，窄屏是一行横条 —— 同一份 cell 定义，两个方向。
  ///
  /// 数值全部抄自上游 `SettingsRoot.module.css`：
  ///
  /// * `.nav{width:188px;padding:22px 12px 0}`
  /// * `.navList{flex-direction:column;gap:4px}` —— 竖栏里 cell 间距 4
  /// * `.navCell{height:40px;border-radius:12px;padding:9px 16px 9px 12px;
  ///   font-size:14px;line-height:22px}`
  /// * `.navCell[data-active]` 用 `--dsw-specific-sidebar-nav-item-active`
  ///   （= [DshTokens.navActive]）
  ///
  /// 窄屏没有对应的上游尺寸（上游面板最小宽度就是 800 的模态），横条沿用本
  /// App 之前的样子：cell 最小宽 108、内容居中、可横向滚动（五个分区在 360
  /// 宽的手机上放不下一行，滚动而不是溢出）。
  Widget _navList(List<_NavItem> items, String activeId, DshTokens t, {required bool vertical}) {
    return vertical
        ? ListView(
            key: const Key('settings-tabs'),
            // `.nav{padding:10px 12px 0}`：上面 10 撑开标题与列表的距离，
            // 左右各 12 让 cell 不贴边。
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
            children: [
              for (final item in items)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4), // `.navList{gap:4px}`
                  child: _navCellVertical(item, item.id == activeId, t),
                ),
            ],
          )
        : SizedBox(
            height: 66,
            child: ListView.separated(
              key: const Key('settings-tabs'),
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
              itemCount: items.length,
              separatorBuilder: (_, __) => const SizedBox(width: 4),
              itemBuilder: (context, index) =>
                  _navCellHorizontal(items[index], items[index].id == activeId, t),
            ),
          );
  }

  /// 竖栏里的一项：40 高、12 圆角、9/16/9/12 内边距、14/22 的字。
  Widget _navCellVertical(_NavItem item, bool on, DshTokens t) {
    return Material(
      color: on ? t.navActive : Colors.transparent,
      borderRadius: BorderRadius.circular(DshTokens.radiusMd),
      child: InkWell(
        key: Key('settings-tab-${item.id}'),
        borderRadius: BorderRadius.circular(DshTokens.radiusMd),
        hoverColor: t.interactiveHover,
        onTap: () => _selectSection(item.id),
        child: Container(
          height: 40,
          padding: const EdgeInsets.fromLTRB(12, 9, 16, 9),
          child: Row(
            children: [
              Icon(item.icon, size: 16, color: t.labelPrimary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  item.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w400,
                    height: 22 / 14,
                    color: t.labelPrimary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 横条里的一项（窄屏）：仍是最小宽 108、内容居中、cell 本体尺寸同上。
  Widget _navCellHorizontal(_NavItem item, bool on, DshTokens t) {
    return Material(
      color: on ? t.navActive : Colors.transparent,
      borderRadius: BorderRadius.circular(DshTokens.radiusMd),
      child: InkWell(
        key: Key('settings-tab-${item.id}'),
        borderRadius: BorderRadius.circular(DshTokens.radiusMd),
        onTap: () => _selectSection(item.id),
        child: Container(
          constraints: const BoxConstraints(minWidth: 108),
          height: 40,
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(item.icon, size: 16, color: t.labelPrimary),
              const SizedBox(width: 8),
              Text(
                item.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w400,
                  color: t.labelPrimary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 切分区。切到「沙箱设置」时补读配置；离开「沙箱」相关分区时停掉进度轮询
  /// （只有通用设置的 Linux 沙箱行与沙箱设置分区会显示进度，其它页看不见它）。
  void _selectSection(String id) {
    if (_activeId == id) return;
    setState(() => _activeId = id);
    if (id == 'sandbox') {
      unawaited(_loadSandboxConfig());
      if (_sandbox == null) {
        unawaited(_loadSandbox());
      } else if (_sandbox!.busy) {
        _startSandboxPolling();
      }
    }
    // 回到通用设置时，如果安装还在跑，把轮询接上（上面切走时停掉了）。
    if (id == 'general' && (_sandbox?.busy ?? false)) _startSandboxPolling();
    if (id != 'sandbox' && id != 'general') {
      _sandboxPoll?.cancel();
      _sandboxPoll = null;
    }
  }

  /// 当前分区的内容。**按需构建**：五个分区里有两个要拉后端（插件清单、
  /// 运行期诊断），切到别的分区时不该让它们在后台跑。
  List<Widget> _bodyFor(String id, DshTokens t) {
    if (id == 'account') return _accountBody(t);
    if (id == 'general') return _generalBody(t);
    if (id == 'models') return _modelsBody(t);
    if (id == 'phone') return _phoneBody(t);
    if (id == 'sandbox') return _sandboxSettingsBody(t);
    if (id == 'kernel') {
      return [
        Padding(
          key: const Key('settings-kernel-section'),
          padding: const EdgeInsets.only(top: 4),
          child: KernelVersionPanel(client: widget.kernelClient),
        ),
      ];
    }
    if (id == 'plugins') return _pluginsBody(t);
    if (id == 'agent-presets') return _presetsBody(t);
    final node = _pluginNode(id);
    if (node == null) return const <Widget>[];
    return [
      Padding(
        key: Key('plugin-section-${node.id}'),
        padding: const EdgeInsets.fromLTRB(4, 12, 4, 12),
        child: IrRenderer(theme: _dark ? IrTheme.darkTheme : IrTheme.light).build(node),
      ),
    ];
  }

  // ── 手机助手 ──────────────────────────────────────────────────────────

  /// 这一分区的内容就是 [PhoneControlPanel] —— 与插件页点进来的整页共用同一个
  /// widget。不复制一份界面的理由写在 phone_control_screen.dart 里：两套 UI 必然
  /// 漂移，而这个页面上的开关决定模型能不能动屏幕。
  List<Widget> _phoneBody(DshTokens _) {
    return [
      const Padding(
        padding: EdgeInsets.only(top: 4),
        child: PhoneControlPanel(),
      ),
    ];
  }

  // ── 账号与余额 ────────────────────────────────────────────────────────

  /// 账号分区。三种形态：
  ///
  ///   * 未登录：头像占位 + 「未登录」+ 「登录 DeepSeek 账号」（主操作）+
  ///     「使用 API Key」（原有弹窗，保留）；
  ///   * 登录中：主操作位换成转圈 + 状态行 + 「取消」—— 每一步等待都有文字，
  ///     不允许「点了没反应」；
  ///   * 已登录：用户名 / 头像 / 赠金余额 / 充值余额 / 充值 / 更多账号信息 /
  ///     退出登录（二次确认）。
  ///
  /// 密码不经过本 App：点登录只换回一个授权 URL 交给**系统浏览器**，用户在
  /// 浏览器里输密码，授权码由平台经 `127.0.0.1:7020/oauth/callback` 直接回
  /// 运行时；本 App 拿到的只有账号状态，没有任何 token（见 `account_client.dart`）。
  ///
  /// 赠金余额 / 充值余额在未登录时**没有值可显示**，所以是禁用行 + 「登录后可见」，
  /// 而不是 `¥0.00`（那是假数据，用户会以为账号里没钱而不是没登录）。
  List<Widget> _accountBody(DshTokens t) {
    final flow = _flowPhase;
    final signedIn = _accountView.signedIn && !flow.active;
    return [
      _accountHeader(t, signedIn: signedIn),
      if (!signedIn) ..._signedOutControls(t, flow),
      if (signedIn && _accountError != null) _accountErrorLine(t, _accountError!),
      if (signedIn) ..._signedInRows(t, _accountView),
      // 未登录时这四个入口没有值可显示，所以是禁用行 + 原因（不是 ¥0.00）。
      if (!signedIn) ...[
        _settingRow(
          id: 'balance-grant',
          label: '赠金余额',
          subtitle: '—',
          disabledReason: '登录后可见',
        ),
        _settingRow(
          id: 'balance-topup',
          label: '充值余额',
          subtitle: '—',
          disabledReason: '登录后可见',
        ),
        _settingRow(id: 'topup', label: '充值', disabledReason: '登录后可见'),
        _settingRow(id: 'more-account', label: '更多账号信息', disabledReason: '登录后可见'),
      ],
      if (signedIn)
        _settingRow(
          id: 'logout',
          label: '退出登录',
          subtitle: '只删本机凭证，不影响 API Key',
          control: _Link(
            '退出',
            key: const Key('account-signout'),
            onTap: _accountBusy ? null : _confirmSignOut,
          ),
          onTap: _accountBusy ? null : _confirmSignOut,
        )
      else
        _settingRow(id: 'logout', label: '退出登录', disabledReason: '未登录'),
      _settingRow(
        id: 'add-api-key',
        label: '添加 API Key',
        subtitle: _hasKey ? '已在本机保存过一个 key' : 'API Key 仅保存在本机',
        control: _Link(
          '添加',
          key: const Key('add-api-key-button'),
          onTap: _showApiKeyDialog,
        ),
        onTap: _showApiKeyDialog,
      ),
    ];
  }

  /// 头像 + 名字 + 副标题。已登录时副标题显示平台回的脱敏联系方式。
  Widget _accountHeader(DshTokens t, {required bool signedIn}) {
    final profile = signedIn ? _profile : null;
    final name = signedIn ? (profile?.name ?? 'DeepSeek 账号') : '未登录';
    final subtitle = signedIn
        ? (profile?.contact ?? '凭证只存在本机，退出后即删除')
        : '登录后可查看赠金与充值余额；密码在浏览器里输入，不经过本应用';
    return Padding(
      padding: const EdgeInsets.only(top: 18, bottom: 6),
      child: Row(
        children: [
          _accountAvatar(t, profile),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  name,
                  key: const Key('account-name'),
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w500,
                    color: t.labelPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  key: const Key('account-subtitle'),
                  style: TextStyle(fontSize: 12, height: 1.5, color: t.labelTertiary),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 头像。有 `avatarUrl` 就加载（加载失败/没有 URL 用首字母占位），
  /// 未登录时是灰色人形占位。
  Widget _accountAvatar(DshTokens t, AccountProfile? profile) {
    final url = profile?.avatarUrl;
    Widget fallback;
    if (profile == null) {
      fallback = Icon(Icons.person_outline, size: 22, color: t.labelTertiary);
    } else {
      fallback = Center(
        child: Text(
          profile.initial,
          key: const Key('account-avatar-initial'),
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: t.labelSecondary),
        ),
      );
    }
    return Container(
      key: const Key('account-avatar'),
      width: 44,
      height: 44,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: t.bgLayer3,
        border: Border.all(color: t.borderL3, width: DshTokens.hairline),
      ),
      child: url == null || url.isEmpty
          ? fallback
          : Image.network(
              url,
              key: const Key('account-avatar-image'),
              fit: BoxFit.cover,
              // 平台换 CDN / 图片 404 时不能让整块变成红色报错框。
              errorBuilder: (_, __, ___) => fallback,
            ),
    );
  }

  /// 未登录时的两个入口 + 登录过程中的状态行。
  List<Widget> _signedOutControls(DshTokens t, AccountFlowState flow) {
    final busy = flow.active;
    return [
      Padding(
        padding: const EdgeInsets.only(top: 12, bottom: 2),
        child: Row(
          children: [
            Expanded(
              child: SizedBox(
                height: 40,
                child: ElevatedButton(
                  key: const Key('account-sign-in'),
                  // 登录中禁用：再点一次只会换来平台侧「已有一个 attempt」。
                  onPressed: busy ? null : _startSignIn,
                  style: ElevatedButton.styleFrom(
                    elevation: 0,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
                  ),
                  child: busy
                      ? Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: t.labelSecondary,
                              ),
                            ),
                            const SizedBox(width: 8),
                            const Text('登录中…', style: TextStyle(fontSize: 13.5)),
                          ],
                        )
                      : const Text('登录 DeepSeek 账号', style: TextStyle(fontSize: 13.5)),
                ),
              ),
            ),
            const SizedBox(width: 8),
            if (busy)
              TextButton(
                key: const Key('account-cancel'),
                onPressed: _cancelSignIn,
                child: const Text('取消', style: TextStyle(fontSize: 13)),
              )
            else
              TextButton(
                key: const Key('account-api-key'),
                onPressed: _showApiKeyDialog,
                child: const Text('使用 API Key', style: TextStyle(fontSize: 13)),
              ),
          ],
        ),
      ),
      if (flow.message != null) _accountStatusLine(t, flow),
      if (!busy && _accountError != null) _accountErrorLine(t, _accountError!),
    ];
  }

  /// 登录过程中的一行状态。图标按阶段换：等地址是转圈，等浏览器是人已经出去了。
  Widget _accountStatusLine(DshTokens t, AccountFlowState flow) {
    final waitingBrowser = flow.phase == AccountFlowPhase.waitingBrowser;
    return Padding(
      key: const Key('account-status-line'),
      padding: const EdgeInsets.only(top: 6, bottom: 2),
      child: Row(
        children: [
          if (flow.active && !waitingBrowser)
            SizedBox(
              width: 12,
              height: 12,
              child: CircularProgressIndicator(strokeWidth: 1.6, color: t.labelTertiary),
            )
          else
            Icon(
              flow.settledBad ? Icons.error_outline : Icons.open_in_browser,
              size: 13,
              color: flow.settledBad ? t.stateError : t.labelTertiary,
            ),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              flow.message ?? '',
              key: const Key('account-status'),
              style: TextStyle(
                fontSize: 12,
                height: 1.5,
                color: flow.settledBad ? t.stateError : t.labelSecondary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _accountErrorLine(DshTokens t, String text) {
    return Padding(
      padding: const EdgeInsets.only(top: 6, bottom: 2),
      child: Row(
        children: [
          Icon(Icons.error_outline, size: 13, color: t.stateError),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              text,
              key: const Key('account-error'),
              style: TextStyle(fontSize: 12, height: 1.5, color: t.stateError),
            ),
          ),
        ],
      ),
    );
  }

  /// 已登录的四个入口：两个余额（只读）、充值、更多账号信息。
  ///
  /// 外链一律 `links.*`（平台拼好的），不自己拼 `/top_up` —— 平台换路由时
  /// 自己拼的那份会静默 404，而用户只会认为「点了没反应」。
  List<Widget> _signedInRows(DshTokens t, AccountView view) {
    final balance = _balance;
    final grantText = balance == null ? '暂时读不到' : balance.bonusText;
    final topUpText = balance == null ? '暂时读不到' : balance.topUpText;
    void open(String url, String what) {
      if (url.isEmpty) {
        _toast('平台没有给出$what地址');
        return;
      }
      unawaited(_openUrlInBrowser(url).catchError((Object e) {
        _toast(e is AccountOpenUrlException ? e.message : '$e');
      }));
    }

    return [
      _settingRow(
        id: 'balance-grant',
        label: '赠金余额',
        subtitle: '平台赠送的额度，不可提现',
        control: _Value(grantText, key: const Key('account-balance-grant')),
      ),
      _settingRow(
        id: 'balance-topup',
        label: '充值余额',
        subtitle: '自行充值到账的部分',
        control: _Value(topUpText, key: const Key('account-balance-topup')),
      ),
      _settingRow(
        id: 'topup',
        label: '充值',
        control: _Link(
          '去充值',
          key: const Key('account-topup'),
          onTap: () => open(view.links.topUpUrl, '充值'),
        ),
        onTap: () => open(view.links.topUpUrl, '充值'),
      ),
      _settingRow(
        id: 'more-account',
        label: '更多账号信息',
        control: _Link(
          '查看',
          key: const Key('account-usage'),
          onTap: () => open(view.links.usageUrl, '用量'),
        ),
        onTap: () => open(view.links.usageUrl, '用量'),
      ),
    ];
  }

  /// 拉一次账号状态。首帧与登录成功后都走这里，不另写第二套解析。
  Future<void> _loadAccount() async {
    final bridge = widget.bridge;
    if (bridge == null) return;
    final client = AccountClient(bridge);
    AccountView view;
    try {
      view = await client.getState();
    } catch (e) {
      if (!mounted) return;
      setState(() => _accountError = '读不到登录状态：${_readable(e)}');
      return;
    }
    if (!mounted) return;
    // 正在跑登录时不重置 `_flowPhase`：初始化那次 getState 可能比用户点登录
    // 还慢，晚到的「未登录」会把正在转圈的状态行抹掉。
    final flowRunning = _signIn?.running ?? false;
    setState(() {
      _accountView = view;
      _accountError = null;
      if (!view.signedIn) {
        _profile = null;
        _balance = null;
        if (!flowRunning) _flowPhase = AccountFlowState.idle;
      }
    });
    if (view.signedIn) await _loadAccountDetails(client);
  }

  /// 资料与余额。**分开 try**：余额接口挂了不该让用户名也变成「账号」。
  Future<void> _loadAccountDetails(AccountClient client) async {
    AccountProfile? profile;
    AccountBalance? balance;
    String? hint;
    try {
      profile = await client.getProfile();
    } catch (e) {
      hint = '账号资料读不到：${_readable(e)}';
    }
    try {
      balance = await client.getBalance();
    } catch (e) {
      hint ??= '余额读不到：${_readable(e)}';
    }
    if (!mounted) return;
    setState(() {
      _profile = profile;
      _balance = balance;
      if (hint != null) _accountError = hint;
    });
  }

  /// 点「登录 DeepSeek 账号」。
  ///
  /// `startSignIn` 之后的轮询、开浏览器、超时收尾全在 [AccountSignInFlow] 里，
  /// 这里只负责建状态机并把每帧状态画出来。
  Future<void> _startSignIn() async {
    final bridge = widget.bridge;
    if (bridge == null) {
      setState(() => _accountError = '运行时还没连上，暂时无法登录 DeepSeek 账号');
      return;
    }
    _signIn?.dispose();
    final flow = AccountSignInFlow(
      client: AccountClient(bridge),
      openUrl: _openUrlInBrowser,
      onChanged: _onAccountFlowChanged,
      timings: widget.accountTimings,
    );
    _signIn = flow;
    setState(() {
      _accountError = null;
      _flowPhase = AccountFlowState(
        phase: AccountFlowPhase.starting,
        message: '正在申请授权地址…',
      );
    });
    unawaited(flow.start());
  }

  void _onAccountFlowChanged(AccountFlowState state) {
    if (!mounted) return;
    setState(() {
      _flowPhase = state;
      if (state.phase == AccountFlowPhase.signedIn) _accountError = null;
    });
    // 登录成功：立刻拉真实状态与余额（平台此刻才刚把凭证落盘）。
    if (state.phase == AccountFlowPhase.signedIn) unawaited(_loadAccount());
  }

  void _cancelSignIn() {
    final flow = _signIn;
    if (flow == null) return;
    unawaited(flow.cancel());
  }

  /// 系统浏览器里打开外链。**只走 `ACTION_VIEW`**：任何 WebView 方案都意味着
  /// 本进程看得见用户输入的密码。
  Future<void> _openUrlInBrowser(String url) async {
    try {
      final ok = await _host.invokeMethod<bool>('openUrl', <String, dynamic>{'url': url});
      if (ok != true) throw const AccountOpenUrlException('这台设备没能打开浏览器');
    } on MissingPluginException {
      throw const AccountOpenUrlException('当前平台没有原生浏览器入口');
    } on PlatformException catch (e) {
      throw AccountOpenUrlException(e.message ?? '打不开浏览器');
    }
  }

  /// 退出登录：二次确认后调 `account/signOut`。
  Future<void> _confirmSignOut() async {
    final t = DshTokens.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('signout-dialog'),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        titlePadding: const EdgeInsets.fromLTRB(20, 18, 20, 0),
        title: const Text('退出登录', style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600)),
        contentPadding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
        content: SizedBox(
          width: 380,
          child: Text(
            '退出后本机保存的登录凭证会被删除，下次登录需要重新在浏览器里授权。'
            '已有的 API Key 不受影响。',
            style: TextStyle(fontSize: 12.5, height: 1.6, color: t.labelSecondary),
          ),
        ),
        actions: [
          TextButton(
            key: const Key('signout-cancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            key: const Key('signout-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('退出登录'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _signOut();
  }

  Future<void> _signOut() async {
    final bridge = widget.bridge;
    if (bridge == null) {
      setState(() => _accountError = '运行时还没连上，暂时无法退出登录');
      return;
    }
    setState(() {
      _accountBusy = true;
      _accountError = null;
    });
    try {
      final view = await AccountClient(bridge).signOut();
      if (!mounted) return;
      setState(() {
        _accountView = view.signedIn ? view : AccountView.signedOut;
        _profile = null;
        _balance = null;
        _flowPhase = AccountFlowState.idle;
        _accountBusy = false;
      });
      _toast('已退出登录');
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _accountBusy = false;
        _accountError = '退出登录失败：${_readable(e)}';
      });
    }
  }

  /// 错误对象 → 一句人话。桥的错误带 code，原样留着方便用户拿去搜。
  String _readable(Object error) {
    if (error is HarnessCommandError) {
      return kAccountErrorReasons[error.code] ?? error.code;
    }
    if (error is TimeoutException) return '运行时没有响应';
    return '$error';
  }


  /// 「添加 API Key」弹窗。文案里必须写清楚 key 落在哪：这个 App 没有账号体系，
  /// 用户唯一能判断「安不安全」的信息就是「它存在本机」。
  Future<void> _showApiKeyDialog() async {
    final t = DshTokens.of(context);
    final controller = TextEditingController();
    final entered = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('api-key-dialog'),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        titlePadding: const EdgeInsets.fromLTRB(20, 18, 20, 0),
        title: const Text('添加 API Key', style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600)),
        contentPadding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'API Key 仅保存在本机（filesDir/llm.json），不会上传，也不会写进日志。',
                style: TextStyle(fontSize: 12, height: 1.6, color: t.labelSecondary),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('api-key-input'),
                controller: controller,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
                decoration: const InputDecoration(
                  isDense: true,
                  hintText: 'sk-…',
                  hintStyle: TextStyle(fontSize: 12, fontFamily: 'monospace'),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '保存后需要重启 App 才生效 —— 运行时的配置在启动时读一次。',
                style: TextStyle(fontSize: 11, height: 1.5, color: t.labelTertiary),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            key: const Key('api-key-cancel'),
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          TextButton(
            key: const Key('api-key-save'),
            onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (!mounted) return;
    final key = entered ?? '';
    if (key.isEmpty) return;
    await _saveApiKeyToHost(key);
  }

  /// 把 key 交给原生侧写进 `llm.json`（与「模型 → 本机接入点」同一条路径，
  /// 保留那边已经填好的 baseURL / 模型 / 协议）。
  ///
  /// 没有原生配置（桌面 / 测试）时明说没保存 —— 不假装存下来了。
  Future<void> _saveApiKeyToHost(String apiKey) async {
    try {
      final current = await _host.invokeMapMethod<String, dynamic>('llmConfig');
      await _host.invokeMethod<bool>('setLlmConfig', <String, dynamic>{
        'baseURL': (current?['baseURL'] as String?) ?? '',
        'model': (current?['model'] as String?) ?? '',
        'protocol': (current?['protocol'] as String?) ?? kDefaultLlmProtocol,
        'apiKey': apiKey,
      });
      if (!mounted) return;
      setState(() => _hasKey = true);
      _toast('已保存到本机，重启运行时后生效');
    } on MissingPluginException {
      _toast('当前平台没有本地配置文件，API Key 未保存');
    } on PlatformException catch (e) {
      _toast(e.message ?? '保存失败');
    } catch (e) {
      _toast('保存失败：$e');
    }
  }

  // ── 通用设置 ──────────────────────────────────────────────────────────

  List<Widget> _generalBody(DshTokens t) {
    return [
      for (final spec in kGeneralEntries) _generalRow(spec, t),
    ];
  }

  /// 一个「通用设置」条目。右侧是真实状态：
  ///
  /// * 能改的给 [_SelectControl] / Switch，值写进 [SettingsStore]；
  /// * 桌面客户端才有的给禁用标签 + 原因，**不做假开关**；
  /// * 只读的给真实值（性能数据来自日志，版本来自构建参数）。
  Widget _generalRow(SettingsEntrySpec spec, DshTokens t) {
    switch (spec.id) {
      case 'permission':
        return _permissionRow(spec, t);
      case 'appearance':
        return _settingRow(
          id: spec.id,
          label: spec.title,
          subtitle: '浅色 / 深色 / 跟随系统',
          control: _select(
            key: const Key('settings-select-appearance'),
            value: _appearance,
            options: kAppearanceOptions,
            onChanged: _setAppearance,
          ),
        );
      case 'font-size':
        return _settingRow(
          id: spec.id,
          label: spec.title,
          subtitle: '设置页与对话的字号（三档）',
          control: _select(
            key: const Key('settings-select-font-size'),
            value: _fontScale,
            options: kFontScaleOptions,
            onChanged: _setFontScale,
          ),
        );
      case 'transcript-view':
        return _settingRow(
          id: spec.id,
          label: spec.title,
          subtitle: '工具调用与中间步骤怎么显示',
          control: _select(
            key: const Key('settings-select-transcript'),
            value: _transcriptView,
            options: kTranscriptOptions,
            onChanged: _setTranscriptView,
          ),
        );
      case 'developer-tools':
        return _settingRow(
          id: spec.id,
          label: spec.title,
          subtitle: '在对话里额外显示代码工作区视图',
          control: Switch(
            key: const Key('settings-switch-code-view'),
            value: _codeWorkView,
            onChanged: _setCodeWorkView,
          ),
        );
      case 'link-opening':
        return _settingRow(
          id: spec.id,
          label: spec.title,
          subtitle: '点消息里的网页链接时',
          control: _select(
            key: const Key('settings-select-link-opening'),
            value: _linkOpening,
            options: kLinkOpeningOptions,
            onChanged: _setLinkOpening,
          ),
        );
      case 'composer-enter':
        return _settingRow(
          id: spec.id,
          label: spec.title,
          subtitle: 'Agent 还在跑的时候按发送',
          control: _select(
            key: const Key('settings-select-composer-enter'),
            value: _composerEnter,
            options: kComposerEnterOptions,
            onChanged: _setComposerEnter,
          ),
        );
      case 'performance-usage':
        return _settingRow(
          id: spec.id,
          label: spec.title,
          subtitle: _perf.summary,
          control: _runtimeStatusValue(t),
          onTap: _showPerfDetails,
        );
      case 'icu-data':
        return _icuRow(spec);
      case 'linux-sandbox':
        return _sandboxRow(spec);
      case 'kernel-version':
        return _settingRow(
          id: spec.id,
          label: spec.title,
          subtitle: '选镜像、更新、回退、替换或离线导入 DSH 内核层包',
          control: const Icon(Icons.chevron_right),
          onTap: _openKernelVersion,
        );
      case 'current-version':
        return _settingRow(
          id: spec.id,
          label: '${spec.title}：${widget.appVersion}',
          subtitle: 'AGPL-3.0 · 商用须开源 · 许可证',
          control: _Link(
            'AGPL-3.0',
            key: const Key('settings-license'),
            onTap: () => _showLicenseSheet(context),
          ),
        );
    }
    return _settingRow(
      id: spec.id,
      label: spec.title,
      subtitle: '这个条目还没有接入',
      disabledReason: '未接入',
    );
  }

  /// 「通用设置 → DSH 内核版本」push 整页；分区里则直接嵌 [KernelVersionPanel]，
  /// 两处共用同一个 client 与同一份状态。
  void _openKernelVersion() {
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => KernelVersionScreen(client: widget.kernelClient),
      ),
    );
  }

  /// 运行时状态值。null = 这个平台没有内嵌运行时 → 「未接入」，不给假绿点。
  Widget _runtimeStatusValue(DshTokens t) {
    final style = TextStyle(fontSize: 12, fontFamily: 'monospace', color: t.labelSecondary);
    final listenable = widget.runtimeStatus;
    if (listenable == null) {
      return Text('未接入', key: const Key('settings-runtime-status'), style: style);
    }
    return ValueListenableBuilder<String>(
      valueListenable: listenable,
      builder: (context, value, _) => Text(
        value,
        key: const Key('settings-runtime-status'),
        style: style,
        textAlign: TextAlign.right,
      ),
    );
  }

  /// 「性能与用量」的详情。那一行放得下的只有 buildId 前 8 位，完整数字在这里。
  Future<void> _showPerfDetails() async {
    final t = DshTokens.of(context);
    final status = widget.runtimeStatus;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('perf-dialog'),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        title: const Text('性能与用量', style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600)),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                _kv('运行时状态', status == null ? '未接入' : status.value),
                _kv('buildId', _perf.buildId ?? '—'),
                _kv('解包文件数', _perf.filesLabel),
                _kv('解包体积', _perf.sizeLabel),
                _kv('解包耗时', _perf.unpackLabel),
                const SizedBox(height: 6),
                Text(
                  '数据来自 harness.log 的 `[runtime] unpacked buildId=…` 一行；'
                  '还没解包过（首次启动前）就是「—」。',
                  style: TextStyle(fontSize: 11, height: 1.6, color: t.labelTertiary),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            key: const Key('perf-close'),
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  // ── 完整国际化数据（可选下载，不进 APK）────────────────────────────────
  //
  // 为什么不随包发：libnode 是 small-icu（en+root 内嵌 3.7 MB），补全要多一张
  // 31.6 MiB 的 `icudt78l.dat`，APK 会从 80 MB 涨到 111 MB —— 对绝大多数用户
  // 是白付的下载。所以做成「点一下装」：显式同意、显式等流量，退出运行时后生效。
  //
  // 这一行要说清三件事，缺一件用户就会觉得「点了没用」：
  //   1. 现在是什么状态（未安装 / 已安装 xx MB / 正在下载 42%）；
  //   2. 装了能得到什么（更准的日期/数字/排序），代价多大（约 31 MB）；
  //   3. 什么时候生效（**重启运行时**）。

  /// 「完整国际化数据」那一行。
  ///
  /// 三种「没有数据」的状态必须分开说，否则用户看到的都是「未安装」：
  /// * `_icu == null` / `!available` —— 这个平台没有这条通道（桌面、测试）；
  /// * `!installed` —— 有通道，用户还没装；
  /// * `installed && !valid` —— 装了但校验不过（清理软件截断、手改过文件名），
  ///   运行时**不会**用它，所以显示「数据无效」+ 原因 + 「重新下载」。
  Widget _icuRow(SettingsEntrySpec spec) {
    const hint = '安装后日期、数字、排序在更多语言下更准确；需要重启运行时生效；首次启动会自动下载';
    final status = _icu;
    if (status == null || !status.available) {
      return _settingRow(
        id: spec.id,
        label: spec.title,
        subtitle: hint,
        // 句子刻意不用「未接入」：桌面 / 测试里的 node 自带全量 ICU，这条通道
        // 只存在于 Android 应用内，说「不适用」比说「没接」准确。
        disabledReason: '当前平台不适用',
      );
    }
    if (status.busy) {
      return _settingRow(
        id: spec.id,
        label: spec.title,
        subtitle: '正在下载并安装；期间可以取消，取消后不留半截文件',
        control: _icuControl(status),
      );
    }
    if (status.installed && status.valid) {
      return _settingRow(
        id: spec.id,
        label: spec.title,
        subtitle: hint,
        control: _icuControl(status),
      );
    }
    if (status.installed) {
      // 文件在但校验不过：原因来自原生侧（版本不符 / 半截 / 大端），
      // 原样显示 —— 这是用户唯一能自查的线索。
      return _settingRow(
        id: spec.id,
        label: spec.title,
        subtitle: '已下载的数据无法使用：${status.reason.isEmpty ? '校验未通过' : status.reason}',
        control: _icuControl(status),
      );
    }
    if (status.failed && status.error.isNotEmpty) {
      return _settingRow(
        id: spec.id,
        label: spec.title,
        subtitle: '安装失败：${status.error}',
        control: _icuControl(status),
      );
    }
    return _settingRow(
      id: spec.id,
      label: spec.title,
      subtitle: hint,
      control: _icuControl(status),
    );
  }

  /// 行右侧的「状态 + 按钮」。竖排而不是横排：360dp 的机器上控件区只有约
  /// 130dp，「已安装（31.6 MB）」加一个按钮横着放必然溢出。
  Widget _icuControl(IcuStatus status) {
    final t = DshTokens.of(context);
    final style = TextStyle(fontSize: 12, height: 1.4, color: t.labelSecondary);
    final String label;
    final Widget? action;
    if (status.busy) {
      label = status.phaseLabel ?? '正在安装';
      action = _icuButton('settings-icu-cancel', '取消', _icuCancel);
    } else if (status.installed && status.valid) {
      label = '已安装 · ${status.sizeLabel}';
      action = _icuButton('settings-icu-remove', '删除', _icuRemove);
    } else if (status.installed) {
      label = '数据无效 · ${status.sizeLabel}';
      action = _icuButton('settings-icu-install', '重新下载', _icuInstall);
    } else {
      label = '未安装 · ${status.sizeLabel}';
      action = _icuButton('settings-icu-install', '下载安装', _icuInstall);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          key: const Key('settings-icu-status'),
          textAlign: TextAlign.right,
          style: style,
        ),
        if (action != null) action,
      ],
    );
  }

  Widget _icuButton(String key, String label, VoidCallback onTap) {
    return TextButton(
      key: Key(key),
      // 请求在路上时禁用：连点两次会让原生侧回 false（已经在跑），
      // 用户看到的是「点了没反应」，不如直接不给点。
      onPressed: _icuRequesting ? null : onTap,
      style: TextButton.styleFrom(
        minimumSize: const Size(0, 32),
        padding: const EdgeInsets.symmetric(horizontal: 8),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      child: Text(label, style: const TextStyle(fontSize: 12)),
    );
  }

  Future<void> _loadIcu() async {
    final status = await _icuClient.read();
    if (!mounted) return;
    setState(() => _icu = status);
    // 进设置页时安装已经在别处跑过一轮（比如用户在会话页点了安装）：
    // 接着轮询，不要停在一个过期的百分比上。
    if (status.busy) _startIcuPolling();
  }

  /// 每 600 ms 问一次进度，直到原生侧不再处于下载/解包/校验阶段。
  ///
  /// 600 ms 是折中：一次通道往返是几十微秒，比 500 ms 更频繁只会烧 CPU；
  /// 1 s 以上则进度条看起来一顿一顿的。
  void _startIcuPolling() {
    if (_icuPoll != null) return;
    _icuPoll = Timer.periodic(const Duration(milliseconds: 600), (timer) async {
      final status = await _icuClient.read();
      if (!mounted) {
        timer.cancel();
        _icuPoll = null;
        return;
      }
      setState(() => _icu = status);
      if (!status.busy) {
        timer.cancel();
        _icuPoll = null;
        if (status.valid) _toast('已安装完整国际化数据，重启运行时后生效');
      }
    });
  }

  Future<void> _icuInstall() async {
    if (_icuRequesting) return;
    setState(() => _icuRequesting = true);
    IcuStatus? status;
    try {
      status = await _icuClient.install();
    } catch (e) {
      // 通道本身炸了（不是原生侧回的失败）：说出来，并且**恢复按钮**。
      // 让这一行卡在「请求已发出」等于把用户锁在点了没反应的状态里。
      if (mounted) _toast('安装请求失败：$e');
    } finally {
      if (mounted) setState(() => _icuRequesting = false);
    }
    if (!mounted || status == null) return;
    setState(() => _icu = status);
    if (!status.available) {
      _toast('当前平台不支持下载完整国际化数据');
      return;
    }
    // 已经装好且校验通过（连点两次的第二次）：install 什么都没做，直接说结论。
    if (status.valid && !status.busy) {
      _toast('已经安装好了，重启运行时后生效');
      return;
    }
    if (status.failed) {
      _toast(status.error.isEmpty ? '安装失败' : '安装失败：${status.error}');
      return;
    }
    if (status.busy) _startIcuPolling();
  }

  Future<void> _icuRemove() async {
    if (_icuRequesting) return;
    setState(() => _icuRequesting = true);
    try {
      final status = await _icuClient.remove();
      if (!mounted) return;
      setState(() => _icu = status);
      _toast('已删除，重启运行时后回到内置数据');
    } on PlatformException catch (e) {
      // 原生侧删不掉（文件被运行时占用 / ROM 不给删）必须说出来，并且把状态
      // 重读一次 —— 用户的直觉是「点了就删了」，界面不能跟着一起骗他。
      if (!mounted) return;
      _toast(e.message ?? '删除失败');
      final status = await _icuClient.read();
      if (mounted) setState(() => _icu = status);
    } finally {
      if (mounted) setState(() => _icuRequesting = false);
    }
  }

  Future<void> _icuCancel() async {
    final status = await _icuClient.cancel();
    if (!mounted) return;
    setState(() => _icu = status);
    _toast('已取消下载');
    // 原生侧只是置了取消标志：工作线程读到下一块才真的停下，那之间 phase 还是
    // `downloading`。这时**继续轮询**，等它落回 idle/failed —— 否则这一行会永远
    // 停在「正在下载」，用户以为取消没生效。
    if (status.busy) {
      _startIcuPolling();
    } else {
      _icuPoll?.cancel();
      _icuPoll = null;
    }
  }

  // ── Linux 沙箱（可选下载的 Debian rootfs，终端与 AI 命令进 Linux）──────────
  //
  // 只有终端和 AI 的 bash 命令进沙箱（都经 `libdsh-sandbox-shell.so` → PRoot）；
  // Flutter / libnode / 插件 / 手机助手继续原生 Android。
  //
  // 与 ICU 的两点不同：
  //   1. 只有沙箱一条路（不再回退系统 shell）：没装时终端/bash 工具直接报
  //      沙箱未就绪，所以这里也不再有「启用」开关；
  //   2. 删除是破坏性的（已装 apt 包一起消失），要二次确认。

  // ── 沙箱设置（独立分区，复用上面同一组状态与动作）──────────────────────────
  //
  // 为什么与「通用设置 → Linux 沙箱」共用 `_sandbox` / `_sandboxPoll` / 安装删除
  // 方法而不是各存一份：两处显示的是**同一个**后台任务的真值，各轮询各的会
  // 出现一处显示「正在下载 40%」另一处显示「未启用」。这里只换一套控件 key
  // （`sandbox-settings-*`），行为完全一致。

  Future<void> _loadSandboxConfig() async {
    final gen = _sandboxConfigGen;
    final config = await _sandboxClient.getConfig();
    if (!mounted || gen != _sandboxConfigGen) return;
    setState(() {
      _sandboxConfig = config;
      _sandboxConfigCommitted = config;
    });
  }

  /// 保存配置：先改本地（界面立刻响应），按代次串行落盘（最后一次选择为准）。
  ///
  /// 竞态点：
  ///   * 连点选项 → 旧请求回来失败时不能把新值回滚掉；这里只有代次仍是最新
  ///     才处理回包（toast / 失败回滚），旧回包直接丢掉；
  ///   * 并发落盘可能乱序 → 同一时刻只跑一个 `setConfig`，途中新选择记进
  ///     [_sandboxConfigQueued]，上一个回包后立刻发最新值；
  ///   * 失败回滚 → 回到 [_sandboxConfigCommitted]（原生已确认的真值）。
  Future<void> _saveSandboxConfig(SandboxConfig next) async {
    if (next == _sandboxConfig) return;
    setState(() => _sandboxConfig = next);
    _sandboxConfigGen++;
    _sandboxConfigQueued = next;
    if (_sandboxConfigFlushing) return;
    _sandboxConfigFlushing = true;
    try {
      while (_sandboxConfigQueued != null) {
        final target = _sandboxConfigQueued!;
        _sandboxConfigQueued = null;
        final gen = _sandboxConfigGen;
        var ok = false;
        try {
          ok = await _sandboxClient.setConfig(target);
        } catch (_) {
          ok = false;
        }
        if (!mounted) return;
        // 串行发送：这个回包对应的就是当前原生值（不论代次新旧）。
        if (ok) _sandboxConfigCommitted = target;
        if (gen != _sandboxConfigGen) continue;
        if (!ok) {
          final rollback = _sandboxConfigCommitted;
          setState(() => _sandboxConfig = rollback);
          _toast('保存失败，请重试');
        } else {
          _toast('已保存');
        }
      }
    } finally {
      _sandboxConfigFlushing = false;
    }
  }

  /// 「侧栏入口」：不调原生，只写本地偏好（侧栏读同一份 [SettingsStore]）。
  void _setSidebarSandboxFilesInMore(String value) {
    setState(() {
      _store.putBool(SettingsKeys.sidebarSandboxFilesInMore, value == 'more');
    });
  }

  void _openSandboxFilesPage() {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => SandboxFilesScreen(fs: widget.sandboxFs),
    ));
  }

  /// 「沙箱设置」分区。
  List<Widget> _sandboxSettingsBody(DshTokens t) {
    final status = _sandbox;
    // 还没读完状态：先给读取态，别在真机首帧闪「此平台不支持」。
    // 刻意不用转圈动画：状态一直不回包时持续动画会让 pumpAndSettle 永远等下去。
    if (status == null && !_sandboxLoaded) {
      return [
        Padding(
          padding: const EdgeInsets.only(top: 18),
          child: Text(
            '正在读取…',
            key: const Key('sandbox-settings-loading'),
            style: TextStyle(fontSize: 13, color: t.labelTertiary),
          ),
        ),
      ];
    }
    // 通道不可用（桌面 / 测试）时只给这一句，下面的开关不渲染 —— 没有原生层
    // 的开关是假开关，点了只会失败。
    if (status == null || !status.available) {
      return [
        Padding(
          padding: const EdgeInsets.only(top: 18),
          child: Text(
            '此平台不支持',
            key: const Key('sandbox-settings-unavailable'),
            style: TextStyle(fontSize: 13, color: t.labelTertiary),
          ),
        ),
      ];
    }
    final sidebarInMore =
        _store.boolOf(SettingsKeys.sidebarSandboxFilesInMore);
    final cfg = _sandboxConfig;
    return [
      _settingRow(
        id: 'sandbox-status',
        label: 'Linux 沙箱',
        subtitle: _sandboxHint,
        control: _sandboxSettingsControl(status),
      ),
      _settingRow(
        id: 'sandbox-config-cwd',
        label: '终端默认目录',
        control: _select(
          key: const Key('sandbox-config-cwd'),
          value: cfg.defaultCwd,
          options: const <SettingsOption>[
            SettingsOption('root', '根目录（/root）'),
            SettingsOption('workspace', '工作区'),
          ],
          onChanged: (value) => unawaited(
            _saveSandboxConfig(cfg.copyWith(defaultCwd: value)),
          ),
        ),
      ),
      _settingRow(
        id: 'sandbox-config-mirror',
        label: 'APT 软件源',
        subtitle: '下次 apt 更新时生效',
        control: _select(
          key: const Key('sandbox-config-mirror'),
          value: cfg.aptMirror,
          options: const <SettingsOption>[
            SettingsOption('aliyun', '阿里云'),
            SettingsOption('tuna', '清华大学'),
            SettingsOption('official', 'Debian 官方'),
          ],
          onChanged: (value) => unawaited(
            _saveSandboxConfig(cfg.copyWith(aptMirror: value)),
          ),
        ),
      ),
      _settingRow(
        id: 'sandbox-config-dns',
        label: 'DNS 服务器',
        control: _select(
          key: const Key('sandbox-config-dns'),
          value: cfg.dns,
          options: const <SettingsOption>[
            SettingsOption('default', '默认（阿里 / 114 / Google）'),
            SettingsOption('alidns', '阿里 223.5.5.5'),
            SettingsOption('114', '114 DNS 114.114.114.114'),
            SettingsOption('google', 'Google 8.8.8.8'),
          ],
          onChanged: (value) => unawaited(
            _saveSandboxConfig(cfg.copyWith(dns: value)),
          ),
        ),
      ),
      _settingRow(
        id: 'sandbox-config-timezone',
        label: '时区',
        control: _select(
          key: const Key('sandbox-config-timezone'),
          value: cfg.timezone,
          options: const <SettingsOption>[
            SettingsOption('Asia/Shanghai', '北京时间（Asia/Shanghai）'),
            SettingsOption('UTC', 'UTC'),
          ],
          onChanged: (value) => unawaited(
            _saveSandboxConfig(cfg.copyWith(timezone: value)),
          ),
        ),
      ),
      _settingRow(
        id: 'sandbox-config-sidebar',
        label: '侧栏入口',
        subtitle: '「沙箱文件」在左侧栏的位置',
        control: _select(
          key: const Key('sandbox-config-sidebar'),
          value: sidebarInMore ? 'more' : 'top',
          options: const <SettingsOption>[
            SettingsOption('top', '显示在侧栏'),
            SettingsOption('more', '收进「更多」菜单'),
          ],
          onChanged: _setSidebarSandboxFilesInMore,
        ),
      ),
      _settingRow(
        id: 'open-sandbox-files',
        label: '打开沙箱文件',
        subtitle: '浏览工作区 / 沙箱系统 / 手机存储里的文件',
        control: _Link(
          '打开',
          key: const Key('settings-open-sandbox-files'),
          onTap: _openSandboxFilesPage,
        ),
        onTap: _openSandboxFilesPage,
      ),
    ];
  }

  /// 沙箱是否处于失败态。`phase == 'failed'` 之外，原生侧校验失败（如
  /// `startInstall` 参数不合法）会保留 `ready_base`/`ready` 相位、只把中文原因写进
  /// `error`，所以 error 非空且不在忙时也必须按失败显示，不能让「基础环境已就绪」
  /// 盖住错误。
  bool _sandboxHasFailure(SandboxStatus status) =>
      status.failed || (status.error.isNotEmpty && !status.busy);

  /// 沙箱设置分区里的状态卡 + 按钮。逻辑与 [_sandboxControl] 一致，只换 key
  /// （`sandbox-settings-*`）—— 两处同屏时 key 不能撞。
  Widget _sandboxSettingsControl(SandboxStatus status) {
    final t = DshTokens.of(context);
    final style = TextStyle(fontSize: 12, height: 1.4, color: t.labelSecondary);
    final Widget statusText;
    final List<Widget> actions = <Widget>[];

    // 失败态优先于 ready / readyBase / prepared：展示真实错误并保留重试入口。
    if (_sandboxHasFailure(status)) {
      statusText = Text(
        status.error.isEmpty ? '安装失败' : status.error,
        key: const Key('sandbox-settings-status'),
        textAlign: TextAlign.right,
        maxLines: 3,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 12, height: 1.4, color: t.stateError),
      );
      actions.add(_sandboxSettingsButton('sandbox-settings-retry', '重试', _sandboxInstall));
      actions.add(_sandboxSettingsButton('sandbox-settings-remove', '删除', _sandboxRemove));
    } else if (status.ready || status.phase == 'ready') {
      statusText = Text(
        '已启用 · 占用 ${status.sizeLabel}',
        key: const Key('sandbox-settings-status'),
        textAlign: TextAlign.right,
        style: style,
      );
      actions.add(_sandboxSettingsButton('sandbox-settings-remove', '删除', _sandboxRemove));
    } else if (status.phase == 'downloading') {
      statusText = Text(
        status.progress > 0 ? '正在下载 ${status.progress}%' : '正在连接',
        key: const Key('sandbox-settings-status'),
        textAlign: TextAlign.right,
        style: style,
      );
      actions.add(_sandboxSettingsButton('sandbox-settings-cancel', '取消', _sandboxCancel));
    } else if (status.phase == 'extracting') {
      statusText = Text(
        '正在解压…',
        key: const Key('sandbox-settings-status'),
        textAlign: TextAlign.right,
        style: style,
      );
      actions.add(_sandboxSettingsButton('sandbox-settings-cancel', '取消', _sandboxCancel));
    } else if (status.phase == 'installing') {
      statusText = Text(
        '正在安装软件…',
        key: const Key('sandbox-settings-status'),
        textAlign: TextAlign.right,
        style: style,
      );
      actions.add(_sandboxSettingsButton('sandbox-settings-cancel', '取消', _sandboxCancel));
    } else if (status.phase == 'preparing') {
      statusText = Text(
        '正在更新软件源…',
        key: const Key('sandbox-settings-status'),
        textAlign: TextAlign.right,
        style: style,
      );
      actions.add(_sandboxSettingsButton('sandbox-settings-cancel', '取消', _sandboxCancel));
    } else if (status.readyBase || status.prepared) {
      statusText = Text(
        '基础环境已就绪',
        key: const Key('sandbox-settings-status'),
        textAlign: TextAlign.right,
        style: style,
      );
      actions.add(_sandboxSettingsButton('sandbox-settings-install', '安装', _openSandboxInstallPage));
      actions.add(_sandboxSettingsButton('sandbox-settings-remove', '删除', _sandboxRemove));
    } else {
      statusText = Text(
        '未启用',
        key: const Key('sandbox-settings-status'),
        textAlign: TextAlign.right,
        style: style,
      );
      actions.add(_sandboxSettingsButton('sandbox-settings-install', '下载安装（27 MB）', _sandboxInstall));
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      mainAxisSize: MainAxisSize.min,
      children: [
        statusText,
        ...actions,
      ],
    );
  }

  Widget _sandboxSettingsButton(String key, String label, VoidCallback onTap) {
    return TextButton(
      key: Key(key),
      onPressed: _sandboxRequesting ? null : onTap,
      style: TextButton.styleFrom(
        minimumSize: const Size(0, 32),
        padding: const EdgeInsets.symmetric(horizontal: 8),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      child: Text(label, style: const TextStyle(fontSize: 12)),
    );
  }

  /// 「Linux 沙箱」两处共用的说明（通用设置那一行与沙箱设置状态卡）。
  ///
  /// 只走沙箱、永不回退系统 shell：未安装时终端与 AI 命令不可用（报沙箱未就绪），
  /// 安装好后 apt / git / Python 都在这套迷你 Debian 里。
  static const String _sandboxHint =
      '在手机里装一个迷你 Debian；终端与 AI 命令只在 Linux 沙箱中运行（apt / git / Python）。'
      '首次启动会自动安装，也可在这里重试或删除';

  Widget _sandboxRow(SettingsEntrySpec spec) {
    const hint = _sandboxHint;
    final status = _sandbox;
    if (status == null && !_sandboxLoaded) {
      return _settingRow(
        id: spec.id,
        label: spec.title,
        subtitle: hint,
        disabledReason: '读取中',
      );
    }
    if (status == null || !status.available) {
      return _settingRow(
        id: spec.id,
        label: spec.title,
        subtitle: hint,
        // 与 ICU 的「当前平台不适用」逐字错开：两行都在同一页里，文案相同会
        // 让测试与读屏都分不清是哪一条能力不可用。
        disabledReason: '此平台不支持',
      );
    }
    return _settingRow(
      id: spec.id,
      label: spec.title,
      subtitle: hint,
      control: _sandboxControl(status),
    );
  }

  /// 行右侧的「状态 + 按钮」。竖排（同 ICU）：360dp 机器上横向放不下。
  Widget _sandboxControl(SandboxStatus status) {
    final t = DshTokens.of(context);
    final style = TextStyle(fontSize: 12, height: 1.4, color: t.labelSecondary);
    final Widget statusText;
    final List<Widget> actions = <Widget>[];

    // 失败态优先于 ready / readyBase / prepared：展示真实错误并保留重试入口。
    if (_sandboxHasFailure(status)) {
      statusText = Text(
        status.error.isEmpty ? '安装失败' : status.error,
        key: const Key('settings-sandbox-status'),
        textAlign: TextAlign.right,
        maxLines: 3,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 12, height: 1.4, color: t.stateError),
      );
      actions.add(_sandboxButton('settings-sandbox-install', '重试', _sandboxInstall));
      actions.add(_sandboxButton('settings-sandbox-remove', '删除', _sandboxRemove));
    } else if (status.ready || status.phase == 'ready') {
      statusText = Text(
        '已启用 · 占用 ${status.sizeLabel}',
        key: const Key('settings-sandbox-status'),
        textAlign: TextAlign.right,
        style: style,
      );
      actions.add(_sandboxButton('settings-sandbox-remove', '删除', _sandboxRemove));
    } else if (status.phase == 'downloading') {
      statusText = Text(
        status.progress > 0 ? '正在下载 ${status.progress}%' : '正在连接',
        key: const Key('settings-sandbox-status'),
        textAlign: TextAlign.right,
        style: style,
      );
      actions.add(_sandboxButton('settings-sandbox-cancel', '取消', _sandboxCancel));
    } else if (status.phase == 'extracting') {
      statusText = Text(
        '正在解压…',
        key: const Key('settings-sandbox-status'),
        textAlign: TextAlign.right,
        style: style,
      );
      actions.add(_sandboxButton('settings-sandbox-cancel', '取消', _sandboxCancel));
    } else if (status.phase == 'installing') {
      statusText = Text(
        '正在安装软件…',
        key: const Key('settings-sandbox-status'),
        textAlign: TextAlign.right,
        style: style,
      );
      actions.add(_sandboxButton('settings-sandbox-cancel', '取消', _sandboxCancel));
    } else if (status.phase == 'preparing') {
      statusText = Text(
        '正在更新软件源…',
        key: const Key('settings-sandbox-status'),
        textAlign: TextAlign.right,
        style: style,
      );
      actions.add(_sandboxButton('settings-sandbox-cancel', '取消', _sandboxCancel));
    } else if (status.readyBase || status.prepared) {
      statusText = Text(
        '基础环境已就绪',
        key: const Key('settings-sandbox-status'),
        textAlign: TextAlign.right,
        style: style,
      );
      actions.add(_sandboxButton('settings-sandbox-install', '安装', _openSandboxInstallPage));
      actions.add(_sandboxButton('settings-sandbox-remove', '删除', _sandboxRemove));
    } else {
      statusText = Text(
        '未启用',
        key: const Key('settings-sandbox-status'),
        textAlign: TextAlign.right,
        style: style,
      );
      actions.add(_sandboxButton('settings-sandbox-install', '下载安装（27 MB）', _sandboxInstall));
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      mainAxisSize: MainAxisSize.min,
      children: [
        statusText,
        ...actions,
      ],
    );
  }

  Widget _sandboxButton(String key, String label, VoidCallback onTap) {
    return TextButton(
      key: Key(key),
      onPressed: _sandboxRequesting ? null : onTap,
      style: TextButton.styleFrom(
        minimumSize: const Size(0, 32),
        padding: const EdgeInsets.symmetric(horizontal: 8),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      child: Text(label, style: const TextStyle(fontSize: 12)),
    );
  }

  /// 「安装」/「基础环境已就绪」→ 打开 Linux 沙箱安装页选版本并逐项安装；
  /// 返回后重读状态（可能已 ready / 取消回 ready_base / 失败）。
  Future<void> _openSandboxInstallPage() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            const SandboxInstallScreen(sandboxClient: _sandboxClient),
      ),
    );
    if (!mounted) return;
    unawaited(_loadSandbox());
  }

  Future<void> _loadSandbox() async {
    SandboxStatus status;
    try {
      status = await _sandboxClient.status();
    } catch (_) {
      status = SandboxStatus.unavailable;
    }
    if (!mounted) return;
    setState(() {
      _sandbox = status;
      // 无论成功、失败还是通道缺失，都算「尝试过了」。
      _sandboxLoaded = true;
    });
    if (status.busy) _startSandboxPolling();
  }

  /// 每 600 ms 问一次进度，直到原生侧不再处于下载/解压/安装阶段。
  void _startSandboxPolling() {
    if (_sandboxPoll != null) return;
    _sandboxPoll = Timer.periodic(const Duration(milliseconds: 600), (timer) async {
      final status = await _sandboxClient.status();
      if (!mounted) {
        timer.cancel();
        _sandboxPoll = null;
        return;
      }
      setState(() => _sandbox = status);
      if (!status.busy) {
        timer.cancel();
        _sandboxPoll = null;
        if (status.ready) _toast('Linux 沙箱已就绪，终端与命令将在 Linux 中运行');
      }
    });
  }

  Future<void> _sandboxInstall() async {
    if (_sandboxRequesting) return;
    setState(() => _sandboxRequesting = true);
    SandboxStatus? status;
    try {
      status = await _sandboxClient.install();
    } catch (e) {
      if (mounted) _toast('安装请求失败：$e');
    } finally {
      if (mounted) setState(() => _sandboxRequesting = false);
    }
    if (!mounted || status == null) return;
    setState(() => _sandbox = status);
    if (!status.available) {
      _toast('当前平台不支持 Linux 沙箱');
      return;
    }
    if (status.ready) {
      _toast('Linux 沙箱已经启用');
      return;
    }
    if (status.failed) {
      _toast(status.error.isEmpty ? '安装失败' : '安装失败：${status.error}');
      return;
    }
    if (status.busy) _startSandboxPolling();
  }

  Future<void> _sandboxCancel() async {
    final status = await _sandboxClient.cancel();
    if (!mounted) return;
    setState(() => _sandbox = status);
    _toast('已取消安装');
    if (status.busy) {
      _startSandboxPolling();
    } else {
      _sandboxPoll?.cancel();
      _sandboxPoll = null;
    }
  }

  Future<void> _sandboxRemove() async {
    if (_sandboxRequesting) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('sandbox-remove-dialog'),
        title: const Text(
          '删除 Linux 沙箱？',
          style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600),
        ),
        content: const Text(
          '删除后终端与 AI 命令将不可用，直到重新安装；已安装的 apt 包（git / Python 等）也会一起删掉。',
          style: TextStyle(fontSize: 13, height: 1.5),
        ),
        actions: [
          TextButton(
            key: const Key('settings-sandbox-remove-cancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            key: const Key('settings-sandbox-remove-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _sandboxRequesting = true);
    try {
      final status = await _sandboxClient.remove();
      if (!mounted) return;
      setState(() => _sandbox = status);
      _toast('已删除 Linux 沙箱');
    } on PlatformException catch (e) {
      if (!mounted) return;
      _toast(e.message ?? '删除失败');
      final status = await _sandboxClient.status();
      if (mounted) setState(() => _sandbox = status);
    } finally {
      if (mounted) setState(() => _sandboxRequesting = false);
    }
  }

  // ── 模型 ──────────────────────────────────────────────────────────────

  List<Widget> _modelsBody(DshTokens t) {
    // 登录状态是账号分区的真值：在「模型」里说「未登录」而账号分区显示着
    // 用户名与余额，用户会以为其中一处坏了。这里只镜像结论，不做第二套判断。
    final signedIn = _accountView.signedIn;
    return [
      _settingRow(
        id: 'deepseek-account',
        label: 'DeepSeek 账号',
        subtitle: signedIn ? '已登录 · 计费走账号，余额见「账号与余额」' : '未登录 · 可使用下方 API Key',
        disabledReason: signedIn ? null : '未登录',
        control: signedIn ? const _Value('已登录') : null,
      ),
      _providerGroup(t),
      KeyedSubtree(
        key: _endpointForm,
        child: _Section(
          icon: Icons.memory,
          title: '本机接入点',
          children: [
            _Row(
              label: '默认模型',
              subtitle: '留空则用内置路由 deepseek-official / deepseek-flash',
              control: _Value(_model.text.trim().isEmpty ? '未配置' : _model.text.trim()),
            ),
            _Divider(),
            _Field(
              label: 'BASE URL',
              child: TextField(
                key: const Key('llm-base-url'),
                controller: _baseUrl,
                focusNode: _baseUrlFocus,
                keyboardType: TextInputType.url,
                autocorrect: false,
                style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: 'http://192.168.1.10:11434/v1',
                  hintStyle: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
                  errorText: _errors.baseURL,
                  errorStyle: const TextStyle(fontSize: 11, height: 1.4),
                ),
                onChanged: (_) {
                  setState(() {
                    _errors = _errors.without(baseURL: true);
                  });
                },
              ),
            ),
            _Field(
              label: '模型名',
              child: TextField(
                key: const Key('llm-model'),
                controller: _model,
                autocorrect: false,
                style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: 'qwen2.5:7b',
                  hintStyle: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
                  errorText: _errors.model,
                  errorStyle: const TextStyle(fontSize: 11, height: 1.4),
                ),
                onChanged: (_) {
                  setState(() {
                    _errors = _errors.without(model: true);
                  });
                },
              ),
            ),
            _Field(
              label: 'API KEY',
              // key 是整体覆盖写的：留空保存会把已有的 key 抹掉，所以它是必填项，
              // 副标题也就不能写「留空即清除」。
              subtitle: _hasKey ? '已保存过一个 key（不回显）；重填才会替换' : '必填 · 只保存在本机',
              child: TextField(
                key: const Key('llm-api-key'),
                controller: _apiKey,
                focusNode: _apiKeyFocus,
                obscureText: _obscureKey,
                autocorrect: false,
                enableSuggestions: false,
                style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: 'sk-…',
                  hintStyle: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
                  errorText: _errors.apiKey,
                  errorStyle: const TextStyle(fontSize: 11, height: 1.4),
                  suffixIconConstraints:
                      const BoxConstraints(minWidth: 46, minHeight: 30),
                  suffixIcon: Align(
                    widthFactor: 1,
                    heightFactor: 1,
                    child: TextButton(
                      key: const Key('llm-api-key-toggle'),
                      onPressed: () => setState(() => _obscureKey = !_obscureKey),
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        minimumSize: const Size(0, 28),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: Text(
                        _obscureKey ? '显示' : '隐藏',
                        style: TextStyle(fontSize: 11.5, color: t.link),
                      ),
                    ),
                  ),
                ),
                onChanged: (_) {
                  setState(() {
                    _errors = _errors.without(apiKey: true);
                  });
                },
              ),
            ),
            _Field(
              label: '协议',
              subtitle: '只有这三个值（与运行时一致）',
              child: DropdownButton<String>(
                key: const Key('llm-protocol'),
                value: _protocol,
                isExpanded: true,
                underline: const SizedBox.shrink(),
                style: TextStyle(fontSize: 13, fontFamily: 'monospace', color: t.labelPrimary),
                items: [
                  for (final p in kLlmProtocols)
                    DropdownMenuItem<String>(value: p, child: Text(p)),
                ],
                onChanged: (v) => setState(() => _protocol = v ?? _protocol),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 6, 14, 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: double.infinity,
                    height: 40,
                    child: ElevatedButton(
                      key: const Key('llm-save'),
                      onPressed: _saving ? null : _saveLlmConfig,
                      style: ElevatedButton.styleFrom(
                        elevation: 0,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
                      ),
                      child: Text(_saving ? '保存中…' : '保存', style: const TextStyle(fontSize: 13.5)),
                    ),
                  ),
                  if (_hint != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Row(
                        children: [
                          Icon(
                            _hint!.startsWith('已保存') ? Icons.check_circle_outline : Icons.error_outline,
                            size: 13,
                            color: _hint!.startsWith('已保存') ? t.stateSuccess : t.stateError,
                          ),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              _hint!,
                              key: const Key('llm-hint'),
                              style: TextStyle(fontSize: 11.5, color: t.labelSecondary),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    ];
  }

  /// 「添加模型提供商」：一个展开项，下面分「第三方模型提供商」「自定义模型 API」。
  ///
  /// 两个子项都**真的做事**，落到同一个 `llm.json`（「本机接入点」那份）：
  ///
  ///   * 第三方 → 弹一张真实的提供商列表（[ModelProviderPicker]），选中即预填
  ///     BASE URL / 模型 / 协议，用户只剩 API Key 要填；
  ///   * 自定义 → 清空三格、协议回到默认，把人送到表单并聚焦 BASE URL。
  ///
  /// 两个路径都**不写入任何东西**：预填只是改草稿，落盘仍然要用户按保存，
  /// 走的是同一条 `setLlmConfig`。多一条写入路径就会多一份「到底存了哪个」的歧义。
  Widget _providerGroup(DshTokens t) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _settingRow(
          id: 'model-providers',
          label: '添加模型提供商',
          subtitle: '第三方模型提供商 / 自定义模型 API',
          control: Icon(
            _providersExpanded ? Icons.expand_less : Icons.expand_more,
            size: 18,
            color: t.labelSecondary,
          ),
          onTap: () => setState(() => _providersExpanded = !_providersExpanded),
        ),
        if (_providersExpanded) ...[
          Padding(
            padding: const EdgeInsets.only(left: 16),
            child: _settingRow(
              id: 'provider-third-party',
              label: '第三方模型提供商',
              subtitle: 'DeepSeek / OpenAI / Anthropic，选中即预填',
              control: Icon(Icons.chevron_right, size: 18, color: t.labelSecondary),
              onTap: _pickThirdPartyProvider,
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(left: 16),
            child: _settingRow(
              id: 'provider-custom-api',
              label: '自定义模型 API',
              subtitle: '自建网关，手填 BASE URL 与模型名',
              control: Icon(Icons.chevron_right, size: 18, color: t.labelSecondary),
              onTap: _startCustomEndpoint,
            ),
          ),
        ],
      ],
    );
  }

  /// 「第三方模型提供商」：列表 → 选中 → 预填 → 滚到表单、聚焦 API Key。
  Future<void> _pickThirdPartyProvider() async {
    final picked = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: DshTokens.of(context).bgLayer2,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(DshTokens.radiusXl)),
      ),
      builder: (_) => const ModelProviderPicker(),
    );
    if (!mounted || picked == null) return;
    if (picked == kCustomProviderId) {
      _startCustomEndpoint();
      return;
    }
    final spec = providerById(picked);
    if (spec == null) return;
    setState(() {
      _baseUrl.text = spec.baseURL;
      _model.text = spec.model;
      _protocol = spec.protocol;
      _apiKey.clear();
      _errors = LlmEndpointErrors.none;
      _hint = null;
      _providersExpanded = false;
      _obscureKey = true;
    });
    _toast('已预填 ${spec.name}，填好 API Key 再点保存');
    await _revealEndpointForm(focus: _apiKeyFocus);
  }

  /// 「自定义模型 API」：清空草稿、协议回默认，然后把人送到表单并聚焦 BASE URL。
  ///
  /// 清空是**草稿**，不动磁盘上的 `llm.json`：用户不点保存什么都还在原处。
  void _startCustomEndpoint() {
    setState(() {
      _baseUrl.clear();
      _model.clear();
      _apiKey.clear();
      _protocol = kDefaultLlmProtocol;
      _errors = LlmEndpointErrors.none;
      _hint = null;
      _providersExpanded = false;
      _obscureKey = true;
    });
    unawaited(_revealEndpointForm(focus: _baseUrlFocus));
  }

  /// 把「本机接入点」滚进视口，再决定要不要给某个输入框焦点。
  ///
  /// 内容区是懒构建的 ListView：滚动位置很靠下时锚点还没被建出来
  /// （`currentContext == null`），先用控制器滚到末尾兜一次，再 ensureVisible。
  Future<void> _revealEndpointForm({FocusNode? focus}) async {
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    if (_endpointForm.currentContext == null && _listScroll.hasClients) {
      _listScroll.jumpTo(_listScroll.position.maxScrollExtent);
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
    }
    final target = _endpointForm.currentContext;
    if (target != null) {
      await Scrollable.ensureVisible(
        target,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
        alignment: 0.02,
      );
    }
    if (!mounted) return;
    focus?.requestFocus();
  }

  // ── 内置插件 ──────────────────────────────────────────────────────────

  /// 上游「设置 → 内置插件」是 `dsh-client-ui-settings-plugins` 的分区头
  /// （标题 18/600 + 说明 13 tertiary）包着 `dsh-client-ui-settings-plugin-inventory`
  /// 的只读 tab。装 / 启停 / 卸载仍在顶层「插件」页，两处不重复入口。
  List<Widget> _pluginsBody(DshTokens t) {
    return [
      ConstrainedBox(
        key: const Key('plugins-settings-section'),
        constraints: const BoxConstraints(maxWidth: 760),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '内置插件',
              style: TextStyle(
                fontSize: 18,
                height: 26 / 18,
                fontWeight: FontWeight.w600,
                color: t.labelPrimary,
              ),
            ),
            const SizedBox(height: 12),
            Text(
              '查看内置部署的插件列表',
              style: TextStyle(fontSize: 13, height: 20 / 13, color: t.labelTertiary),
            ),
            const SizedBox(height: 12),
            PluginInventorySection(
              key: const Key('plugin-inventory'),
              bridge: widget.bridge,
            ),
          ],
        ),
      ),
    ];
  }

  // ── Agent 预设 ────────────────────────────────────────────────────────

  List<Widget> _presetsBody(DshTokens t) {
    return [
      for (final preset in kAgentPresets)
        _settingRow(
          id: 'preset-${preset.id}',
          label: preset.label,
          subtitle: preset.description,
          control: _agentPreset == preset.id
              ? Icon(Icons.check, key: Key('preset-check-${preset.id}'), size: 16, color: t.link)
              : null,
          onTap: () => _selectPreset(preset.id),
        ),
      _settingRow(
        id: 'preset-set-default',
        label: '设为新任务默认',
        subtitle: '当前默认：${_presetLabel(_presetDefault)}',
        control: _Link(
          '设为默认',
          key: const Key('preset-set-default-button'),
          onTap: _setPresetAsDefault,
        ),
        onTap: _setPresetAsDefault,
      ),
      _settingRow(
        id: 'preset-view-config',
        label: '查看配置',
        subtitle: '只读展示当前预设与本地偏好',
        control: Icon(Icons.chevron_right, size: 18, color: t.labelSecondary),
        onTap: _showPresetConfig,
      ),
      _settingRow(
        id: 'preset-create-by-agent',
        label: '让 Agent 帮我创建预设模式',
        subtitle: '关闭设置页并新建会话，把起草提示词预填到输入框（发送前你可以改）',
        control: Icon(Icons.chevron_right, size: 18, color: t.labelSecondary),
        onTap: () => widget.onCreateSessionWithDraft?.call(kCreatePresetDraft),
      ),
    ];
  }

  /// 只读的配置详情。全部是**真的**：预设、外观、字号、各选项的当前值，
  /// 以及本地偏好实际存了哪些键 —— 排障时这几行比翻文件快。
  Future<void> _showPresetConfig() async {
    final t = DshTokens.of(context);
    final values = _store.snapshot;
    final entries = values.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('preset-config-dialog'),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        title: const Text('Agent 预设配置', style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600)),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                _kv('当前预设', _presetLabel(_agentPreset)),
                _kv('新任务默认', _presetLabel(_presetDefault)),
                _kv('外观', _optionLabel(kAppearanceOptions, _appearance)),
                _kv('字号大小', _optionLabel(kFontScaleOptions, _fontScale)),
                _kv('工作步骤展示', _optionLabel(kTranscriptOptions, _transcriptView)),
                _kv('显示代码工作视图', _codeWorkView ? '开' : '关'),
                _kv('网页链接默认打开方式', _optionLabel(kLinkOpeningOptions, _linkOpening)),
                _kv('繁忙时的发送行为', _optionLabel(kComposerEnterOptions, _composerEnter)),
                _kv('应用版本', widget.appVersion),
                _kv('偏好存储', _store.persistent ? 'filesDir/${SettingsKeys.fileName}' : '仅内存（没有本地存储通道）'),
                const SizedBox(height: 10),
                Text(
                  '本地偏好（${entries.length} 项）',
                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: t.labelTertiary),
                ),
                const SizedBox(height: 6),
                if (entries.isEmpty)
                  Text('还没有写过任何偏好', style: TextStyle(fontSize: 11.5, color: t.labelTertiary))
                else
                  for (final e in entries)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 3),
                      child: Text(
                        '${e.key} = ${e.value}',
                        style: TextStyle(fontSize: 11, fontFamily: 'monospace', color: t.labelSecondary),
                      ),
                    ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            key: const Key('preset-config-close'),
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  /// 只读的一对「键 / 值」。
  Widget _kv(String label, String value) {
    final t = DshTokens.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 132,
            child: Text(
              label,
              style: TextStyle(fontSize: 11.5, height: 1.5, color: t.labelTertiary),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: TextStyle(fontSize: 11.5, height: 1.5, fontFamily: 'monospace', color: t.labelPrimary),
            ),
          ),
        ],
      ),
    );
  }

  // ── 通用的小零件 ──────────────────────────────────────────────────────

  /// 一个普通设置行：`padding:16px 0; border-bottom:.5px solid border-l2`。
  ///
  /// 左右按 3:2 分（Label : Control）而不是让控件吃自己的内在宽度：控件里有
  /// 长文本（运行时状态那种「启动超时：正在解压运行时 (3500/16452)」），
  /// 不定宽的话 360 宽的手机上会横向溢出。
  Widget _settingRow({
    required String id,
    required String label,
    String? subtitle,
    Widget? control,
    String? disabledReason,
    VoidCallback? onTap,
  }) {
    final t = DshTokens.of(context);
    final disabled = disabledReason != null;
    final row = Container(
      key: Key('settings-row-$id'),
      padding: const EdgeInsets.symmetric(vertical: 16),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: t.borderL2, width: DshTokens.hairline),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            flex: 3,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 14,
                    height: 22 / 14,
                    color: disabled ? t.labelTertiary : t.labelPrimary,
                  ),
                ),
                if (subtitle != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      subtitle,
                      style: TextStyle(fontSize: 12, height: 1.5, color: t.labelTertiary),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          Flexible(
            flex: 2,
            fit: FlexFit.loose,
            child: Align(
              alignment: Alignment.centerRight,
              widthFactor: 1.0,
              child: disabled
                  ? _DisabledTag(key: Key('settings-disabled-$id'), reason: disabledReason)
                  : (control ?? const SizedBox.shrink()),
            ),
          ),
        ],
      ),
    );
    if (onTap == null) return row;
    return InkWell(
      key: Key('settings-tap-$id'),
      onTap: onTap,
      hoverColor: t.interactiveHover,
      child: row,
    );
  }

  /// 值 + 箭头，点开一个选项菜单。上游这些行是 `<select>`，不是开关：
  /// 「网页链接默认打开方式」有两个以上语义明确的值，用开关会丢信息。
  Widget _select({
    required Key key,
    required String value,
    required List<SettingsOption> options,
    required ValueChanged<String> onChanged,
  }) {
    return _SelectControl(
      menuKey: key,
      value: value,
      options: options,
      onChanged: onChanged,
    );
  }

  /// 插件分区的标题：取节点子树里第一个非空文本；没有就退回插件 id。
  ///
  /// 不按类名猜（`h1` / `.title`）：协议的控件集里标题可以是任意元素，
  /// 而「第一个有文字的节点」在插件表单里几乎总是标题栏那一个。
  String _sectionLabelOf(IrNode node) {
    final queue = <IrNode>[node];
    while (queue.isNotEmpty) {
      final current = queue.removeAt(0);
      final text = current.text?.trim();
      if (text != null && text.isNotEmpty && text.length <= 12) return text;
      queue.addAll(current.children);
    }
    return node.id;
  }

  IrNode? _pluginNode(String navId) {
    if (!navId.startsWith('plugin-')) return null;
    final id = navId.substring('plugin-'.length);
    for (final node in widget.pluginSections) {
      if (node.id == id) return node;
    }
    return null;
  }
}

/// 左栏一项（内置分区或插件注册的分区）。
class _NavItem {
  final String id;
  final String label;
  final IconData icon;

  const _NavItem(this.id, this.label, this.icon);
}

/// 可选项控件：当前值 + 箭头，点开菜单。
class _SelectControl extends StatelessWidget {
  final Key menuKey;
  final String value;
  final List<SettingsOption> options;
  final ValueChanged<String> onChanged;

  const _SelectControl({
    required this.menuKey,
    required this.value,
    required this.options,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    String label = options.isEmpty ? value : options.first.label;
    for (final option in options) {
      if (option.value == value) {
        label = option.label;
        break;
      }
    }
    return PopupMenuButton<String>(
      key: menuKey,
      tooltip: '',
      offset: const Offset(0, 34),
      color: t.bgLayer2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(DshTokens.radiusSm),
        side: BorderSide(color: t.borderL2, width: DshTokens.hairline),
      ),
      onSelected: onChanged,
      itemBuilder: (context) => [
        for (final option in options)
          PopupMenuItem<String>(
            value: option.value,
            height: 38,
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    option.label,
                    style: TextStyle(fontSize: 13, color: t.labelPrimary),
                  ),
                ),
                if (option.value == value)
                  Icon(Icons.check, size: 14, color: t.link),
              ],
            ),
          ),
      ],
      child: Container(
        height: 30,
        padding: const EdgeInsets.fromLTRB(10, 0, 8, 0),
        decoration: BoxDecoration(
          border: Border.all(color: t.borderL4, width: DshTokens.hairline),
          borderRadius: BorderRadius.circular(DshTokens.radiusSm),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 选项文案可能很长（「默认（阿里 / 114 / Google）」），窄屏里必须能
            // 省略：不允许整行溢出（overflow 是渲染异常，发布版会画黄黑条）。
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13, height: 18 / 13, color: t.labelPrimary),
              ),
            ),
            const SizedBox(width: 4),
            Icon(Icons.expand_more, size: 14, color: t.labelSecondary),
          ],
        ),
      ),
    );
  }
}

/// 禁用行的原因标签。**只出现在真正不可用的行上** —— 一个能点但没有实现的
/// 开关比一句「桌面端专属」坏得多。
class _DisabledTag extends StatelessWidget {
  final String reason;

  const _DisabledTag({required this.reason, Key? key}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(6, 3, 8, 3),
      decoration: BoxDecoration(
        color: t.raw('--dsw-alias-bg-module-platform', fallback: t.bgLayer2),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.lock_outline, size: 11, color: t.labelTertiary),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              reason,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: t.labelTertiary),
            ),
          ),
        ],
      ),
    );
  }
}

/// 一个带边框的卡片区块（「本机接入点」和诊断行用）。
class _Section extends StatelessWidget {
  final IconData icon;
  final String title;
  final List<Widget> children;

  const _Section({required this.icon, required this.title, required this.children});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 2, bottom: 7),
            child: Row(
              children: [
                Icon(icon, size: 13, color: t.labelTertiary),
                const SizedBox(width: 6),
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.4,
                    color: t.labelTertiary,
                  ),
                ),
              ],
            ),
          ),
          Container(
            decoration: BoxDecoration(
              color: t.bgLayer2,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: t.borderL4, width: DshTokens.hairline),
            ),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
          ),
        ],
      ),
    );
  }
}

/// 行与行之间的分隔线。缩进对齐文字而不是图标 —— 和设置页左边的图标列无关。
class _Divider extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Divider(
      height: 1,
      thickness: DshTokens.hairline,
      indent: 14,
      endIndent: 14,
      color: DshTokens.of(context).borderL1,
    );
  }
}

class _Row extends StatelessWidget {
  final String label;
  final String? subtitle;
  final Widget control;

  const _Row({required this.label, required this.control, this.subtitle});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 11, 12, 11),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: TextStyle(fontSize: DshTokens.fontBody, color: t.labelPrimary)),
                if (subtitle != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Text(
                      subtitle!,
                      style: TextStyle(fontSize: 11, height: 1.4, color: t.labelSecondary),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          control,
        ],
      ),
    );
  }
}

/// 右侧的值。等宽 —— 版本号、模型名、路径这些东西对齐比美观重要。
class _Value extends StatelessWidget {
  final String text;
  final Color? tone;

  const _Value(this.text, {this.tone, super.key});

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: TextStyle(fontSize: 12, fontFamily: 'monospace', color: tone ?? DshTokens.of(context).labelSecondary),
    );
  }
}

/// 可点开的值。字形与 [_Value] 一致，加下划线暗示能点。
class _Link extends StatelessWidget {
  final String text;

  /// null = 暂时不可点（例如正在退出登录）。渲染成灰色文字，而不是一个
  /// 点了没反应的链接。
  final VoidCallback? onTap;

  const _Link(this.text, {required this.onTap, super.key});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(4),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 3),
        child: Text(
          text,
          style: TextStyle(
            fontSize: 12,
            fontFamily: 'monospace',
            color: onTap == null ? t.labelTertiary : t.link,
            decoration: TextDecoration.underline,
          ),
        ),
      ),
    );
  }
}

/// 一整行留给控件的字段（输入框需要整宽才好用）。
class _Field extends StatelessWidget {
  final String label;
  final String? subtitle;
  final Widget child;

  const _Field({required this.label, required this.child, this.subtitle});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                label,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                  letterSpacing: 0.2,
                  color: t.labelTertiary,
                ),
              ),
              if (subtitle != null) ...[
                const SizedBox(width: 6),
                Flexible(
                  child: Text(subtitle!, style: TextStyle(fontSize: 10.5, color: t.labelTertiary)),
                ),
              ],
            ],
          ),
          const SizedBox(height: 2),
          child,
        ],
      ),
    );
  }
}

/// 许可证摘要。
///
/// 全文 661 行法律文本不进 APK：没人会在手机上读它，dex 也不该为它变胖。
/// 这里只回答三个问题 —— 什么情况免费、什么情况必须开源、什么情况得买授权。
Future<void> _showLicenseSheet(BuildContext context) {
  final t = DshTokens.of(context);
  Widget line(IconData icon, Color color, String text) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Icon(icon, size: 14, color: color),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(text, style: TextStyle(fontSize: 12, height: 1.55, color: t.labelSecondary)),
            ),
          ],
        ),
      );

  return showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      titlePadding: const EdgeInsets.fromLTRB(20, 18, 20, 0),
      title: Row(
        children: [
          Icon(Icons.copyright_outlined, size: 16, color: t.labelSecondary),
          const SizedBox(width: 7),
          const Expanded(
            child: Text('许可证', style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600)),
          ),
        ],
      ),
      contentPadding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'AGPL-3.0',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: t.labelPrimary),
              ),
              const SizedBox(height: 2),
              Text(
                'GNU Affero 通用公共许可证 v3',
                style: TextStyle(fontSize: 11, color: t.labelTertiary),
              ),
              const SizedBox(height: 14),
              line(Icons.check, t.stateSuccess, '个人、学习、研究、非营利：免费，随便用'),
              line(Icons.sync, t.labelSecondary, '分发修改版，或做成网络服务：必须公开完整源码'),
              line(Icons.block, t.stateWarn, '想闭源商用：须先取得书面授权'),
              const SizedBox(height: 4),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                decoration: BoxDecoration(
                  color: t.bgLayer2,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  '这个许可证不挡人赚钱，只挡人藏代码。\n'
                  '全文见仓库 LICENSE；商业授权见 COMMERCIAL.md。\n'
                  'github.com/TangkunNull/dsh-android',
                  style: TextStyle(fontSize: 11, height: 1.6, fontFamily: 'monospace', color: t.labelTertiary),
                ),
              ),
              const SizedBox(height: 4),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('关闭')),
      ],
    ),
  );
}
