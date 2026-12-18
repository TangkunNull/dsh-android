// 宿主 props 注入器：把「插件组件期望从 props 拿到的那一整套东西」造出来。
//
// ── 为什么需要这一层 ────────────────────────────────────────────────────────
// 真实插件的插槽组件长这样（`dsh-client-ui-settings-plugins/lib/client.js`）：
//
//   function PluginsSettingsSection({ t, renderSlot, useTabs }) {
//     const rows = useTabs((value) => value);
//     ...
//   }
//
// 这些 `useXxx` **不是 import**，是宿主通过 props 注入的（上游的运行时把
// store / 服务 / 插槽渲染器都翻译成 hook 塞进组件）。我们只传
// `{ __ctx, sessionId }` 的话，组件第一句就 `useTabs is not a function`，
// 抛在 reconciler 的 render 里 → 整棵子树变空。这就是"装上插件什么都不显示"
// 的第二层根因（第一层是 primitives 用替身，见 host/index.mjs REAL_SPECS）。
//
// 这一轮的目标不是"让数据正确"（那要跑上游 runtime，见 roadmap），而是
// **让组件不因为拿不到 hook 而崩溃**，把能渲染的结构先渲染出来，并把
// "哪个 hook 还是空态"记录成下一轮的输入。
//
// ── 三条设计约束 ────────────────────────────────────────────────────────────
// 1. 必须是**普通对象**，不能是 Proxy。组件内部普遍 `{...props}` 再传给子组件，
//    展开只复制 own enumerable 键 —— Proxy 的 get 陷阱在展开时全部丢失，
//    动态生成的名字一个都过不去。所以所有 hook 都用 Object.defineProperties
//    写成真正的 own property。
// 2. hook 的调用形状统一为 `(selector?) => snapshot`：插件里
//    `useStore((state) => state.open)` 这种选择器调用是主流（73 处），返回整个
//    快照则兼容 `const tabs = useTabs()`。
// 3. 快照本身在模块加载时创建**一次**，不在每次调用时新建。`useSyncExternalStore`
//    一类的调用按引用比较，每次返回新对象就是无限重渲染（locale.mjs 里
//    getSnapshot 踩过同一个坑）。
//
// ── 默认值从哪来 ────────────────────────────────────────────────────────────
// HOOK_NAMES 是 `tools/extract-hooks.mjs` 从 60 个已发布插件的 lib/client.js
// 里逐字抽出来的（196 个名字，排除 React 自带的 18 个）。SHAPES 是其中能确认
// 返回值形状的那些；确认不了的一律 undefined —— 猜一个形状比返回 undefined 更糟：
// `if (!session) return null` 会因为一个假对象变成"渲染出一堆 undefined"。
import * as React from 'react';

import * as locale from './locale.mjs';
// 插槽契约：factory 出口 + 每条 entry 的 `inject()` + 持有方字段的空态表。
import {
  createRenderFactorySlot, runInject, selectEntry, storeFace, SLOT_PROP_DEFAULTS,
  EMPTY_OCCURRENCE_ACTIONS,
} from './slot-contract.mjs';

/** 插槽递归深度上限。真实 renderSlot 靠 entry 声明的 children 表做所有权校验，
 *  我们只有一张平坦的名字表，所以用深度 + 路径两道闸防止 A 渲染 A。 */
const MAX_DEPTH = 6;

/** 空列表。每个 hook 一份独立数组：组件对返回值排序/裁剪时不会污染别人。 */
const list = () => [];

/** 什么都不做的动作。`onFoo` / `install` / `refresh` 这类签名先满足"存在且可调用"。 */
const noop = () => {};

/**
 * 名字像"一组东西"的 hook → 空数组。
 *
 * 依据：`useTabs` / `usePanels` / `usePlans` / `useModels` … 在插件里几乎都是
 * `rows.map(...)` 或 `if (rows.length === 0) return <Empty/>`。返回空数组让
 * 组件走"空状态"分支 —— 那是一个真实、正确的界面，只是没有数据。
 *
 * 结尾的 `s` 要排掉 `-us` / `-is` 两种词尾：`useStatus`、`useAnalysis` 是单数，
 * 给它们空数组会让 `state.value` 这条链直接断掉（数组上没有 value）。
 */
const PLURAL = /(?:(?<![iu])s|List|Entries|Items|Rows|Steps|Views|Pages|Cards|Options|Presets|Types|Ids|Tabs|Panels|Sections|Bodies|Jobs|Plans|Models|Sessions|Workspaces|Skills|Shortcuts|Notices|Failures|Errors|Uploads|Previews|Applications|Runs|Pins|Details|Drafts|Facts|Labels|Stats|Values|Atoms)$/;

/**
 * 会话 / 会话列表 / 会话对话的三份空快照。
 *
 * 形状逐字取自上游：
 *   * `sessions.list` 的初始值 —— `dsh-client-runtime/lib/client.js:8816`
 *     `{ ids, byId, current, phase, subagentsByParent, currentAddress }`
 *     （`projectionsBySession` 由 `projectList()` 补上，同样是对象）。
 *   * `useConversation` 的 `activeTargets` 是 **Set**（`conversation/client.js:2541`
 *     `activeTargets = new Set()`，组件用 `.size` / `.has`）。
 *   * `useSessionStatus` 是 **Map**（组件写 `statuses.get(id)?.running`）。
 *
 * 为什么必须给：`subagent` 的两条插槽（`sidebar.chat.conversation` 与
 * `conversation.session.header.actions`）第一句就是
 *   `useConversation((v) => v).activeTargets.size`
 *   `Object.entries(useSessions((s) => s.projectionsBySession))`
 * 返回 undefined 时选择器抛错被吞掉 → `Object.entries(undefined)` 当场
 * "Cannot convert undefined or null to object"。给**空 store** 是诚实的：
 * 这台设备上确实没有已打开的会话，而不是"还没有会话这个概念"。
 */
const EMPTY_SESSIONS = Object.freeze({
  ids: Object.freeze([]),
  byId: Object.freeze({}),
  current: undefined,
  phase: 'ready',
  subagentsByParent: Object.freeze({}),
  currentAddress: undefined,
  projectionsBySession: Object.freeze({}),
});
const EMPTY_STATUS = Object.freeze(new Map());
const EMPTY_CONVERSATION = Object.freeze({  activeTargets: new Set(),
  messages: Object.freeze([]),
  running: false,
  phase: 'idle',
});

/**
 * 已知返回值形状的 hook。
 *
 * 每一项都来自**读真实调用点**，不是凭名字猜：
 *   useTabInfo()          -> `const { tab } = useTabInfo()` / `const { tab, panel }`
 *   usePanelInfo()        -> `const { panel } = usePanelInfo()`
 *   useDisclosure()       -> `const { expanded, toggle } = useDisclosure()`
 *   useContextMenu()      -> `const { getTriggerProps } = useContextMenu()`
 *   useTabs()             -> 元素 `{ id, label }`（settings-plugins 拿 row.id 去 renderSlot）
 *   useDiscover()         -> `state.status === 'idle' | 'loading' | 'error'`
 *   useLocale()           -> `{ active, locale }`
 *   useTheme()            -> `{ mode, isDark }`
 *   useAccess / useSessionAccess / useWorkspaceAccess / useCanOpen -> 布尔
 *   useProjection()       -> `useProjection("actionCards")` 取一个投影，空态 undefined
 */
/** 空配置台账（plugin-manager 的 `useConfigLedger`）：没有插件贡献配置项。 */
const EMPTY_LEDGER = Object.freeze({ items: Object.freeze([]), bundles: new Set(), rows: new Set() });

/**
 * 空的 Chat store 快照（`useChat`）。
 *
 * chat 的读法有四种同时存在：`useChat((s) => s.order)`（`conversation.view` 的
 * `order.map`）、`useChat((s) => s.nodes)`、`useChat((s) => s.legacy.nodes)`
 * （`useSessionStats` → `deriveStats(settledNodes)` 里 `for (const node of nodes)`）
 * 与 `useChat((s) => s.navigation.items())`。返回 undefined 时选择器抛错被吞掉，
 * 组件拿到 undefined 再自己抛 —— 三条错误（`conversation.view` /
 * `conversation.composer.dock` 各一条）。空会话 = 零条消息，这是真实状态。
 */
const EMPTY_CHAT_STORE = Object.freeze({
  order: Object.freeze([]),
  nodes: Object.freeze({}),
  legacy: Object.freeze({ nodes: Object.freeze([]) }),
  navigation: Object.freeze({ items: () => Object.freeze([]) }),
  blank: true,
  running: false,
});

/**
 * 空工作区台账（`useWorkspaces`）。
 *
 * `workspace` 包的 `WorkspaceList` 读 `useWorkspaces((state) => state.items)`；
 * 名字像复数（PLURAL 命中 `Workspaces`）时通用兜底给的是**空数组**，于是
 * `state.items` 在数组上是 undefined、`.map` 当场抛。快照必须是对象。
 * 形状取自上游 store 初始值（`items` / `phase` / `archivedSessionIds` /
 * `pinnedSessionIds`）：一件工作区都没有，台账已经读完（`phase: 'ready'`）。
 */
const EMPTY_WORKSPACES = Object.freeze({
  items: Object.freeze([]),
  phase: 'ready',
  state: 'idle',
  archivedSessionIds: Object.freeze([]),
  pinnedSessionIds: Object.freeze([]),
});

/**
 * 一个"停靠着的空面板"记录（`useTabInfo().panel` / `usePanelInfo().panel`）。
 *
 * 以前 `useTabInfo` 的 `panel` 是 null。对"这个 tab 没有所属面板"是诚实的，
 * 但侧栏的每个 tab 都**活在一个 pane 里**：`sidebar-files` 的 `FileNavigator`
 * 第二句就是 `const paneId = panel.id`，null 直接
 * "Cannot read properties of null (reading 'id')"（3 条错误）。
 * 面板 id 用固定的 `'dsh.panel'`：它是一个身份，不是数据 ——
 * `store.byPane[paneId]` 读到 undefined 就是"这个面板还没有记录"。
 */
const EMPTY_PANEL = Object.freeze({
  id: 'dsh.panel',
  title: '',
  icon: null,
  active: false,
  floating: false,
  actions: Object.freeze({ close: noop, setTitle: noop, reveal: noop }),
});

/**
 * 一份"新建的空白会话"快照（`useSession`）。
 *
 * 为什么不再返回 undefined：conversation / chat 里有 5 处
 * `useSession((s) => s.<field>)`，选择器对 undefined 抛错被 `hookFor` 接住后
 * 返回 undefined，组件再对 undefined 取字段 —— 报错点会漂到离根因很远的地方
 * （`pendingSubmissions.filter` / `session.blank`）。而"设备上有一条会话，
 * 它是新建的空会话"本来就是**真的**：`blank: true` 是上游状态机里的一档，
 * 所有 `if (!session) return null` 的分支在这台设备上本来就该走"有会话"这条路。
 */
const EMPTY_SESSION_SNAPSHOT = Object.freeze({
  id: null,
  title: null,
  blank: true,
  running: false,
  openState: 'idle',
  promptAttempted: false,
  awaitingFirstTurn: false,
  interruptRequested: false,
  subagent: null,
  pendingSubmissions: Object.freeze([]),
  phase: 'blank',
  cwd: undefined,
});

const SHAPES = {
  // ── 插槽/tab 结构 ──
  useTabs: list,
  usePluginTabs: list,
  useTabTypes: list,
  useTabNavigation: list,
  usePanels: list,
  usePanelInfo: () => ({ panel: EMPTY_PANEL, tab: null }),
  // `useTabInfo()` → `{ tab, panel }`，而 `tab.tab.navigation.address` 是
  // 右侧预览页的第一句（plan 的 `PlanPreview`：`useResource(tab.tab.navigation.address)`）。
  // 少了 `navigation` 就是 "Cannot read properties of undefined (reading 'address')"。
  // 空地址是合法值：它表示"这个 tab 还没定位到任何资源"。
  //
  // `tab.actions` / `tab.signal` 是这一轮补的：sidebar-browser 的 `BrowserBody`
  // 第一句 `tab.actions.bindCommands({ refresh })`，第二句 `signal: tab.signal`。
  // 它们是**标签页动作面**（打开/关闭/刷新/绑定命令），不是业务数据 ——
  // 空动作面 = "这一格还没有可执行的命令"，与"没有 tab"是同一件事。
  useTabInfo: () => ({
    tab: {
      id: 'dsh.tab',
      title: '',
      icon: null,
      tab: { id: '', title: '', navigation: { address: '', params: undefined } },
      navigation: { address: '', params: undefined },
      actions: {
        // 必须是**函数**：`useEffect(() => tab.actions.bindCommands({ refresh }))`
        // 的返回值就是清理函数（上游 `sidebarRight.hold()` 返回 `release`）。
        bindCommands: () => { const off = () => {}; off.dispose = off; return off; },
        openTab: noop,
        openResource: noop,
        close: noop,
        reveal: noop,
        setTitle: noop,
        setParams: noop,
      },
      signal: {
        aborted: false,
        reason: undefined,
        addEventListener: noop,
        removeEventListener: noop,
        throwIfAborted: noop,
      },
    },
    panel: EMPTY_PANEL,
  }),
  useSections: list,
  useViews: list,
  usePage: () => null,
  usePlatformPage: () => null,

  // ── 交互状态 ──
  useDisclosure: () => ({
    expanded: false, open: false, isOpen: false,
    setExpanded: noop, toggle: noop, setOpen: noop, onToggle: noop, close: noop,
  }),
  useContextMenu: () => ({ getTriggerProps: () => ({}), open: noop, close: noop, isOpen: false }),
  useContextMenuTarget: () => ({ target: null, setTarget: noop, clear: noop }),
  useMenuOpenState: () => ({ open: false, setOpen: noop, toggle: noop }),
  useDialog: () => ({ open: false, setOpen: noop, close: noop }),
  useModalLayer: () => ({ layer: 0, register: noop, unregister: noop }),
  useQuestionCard: () => null,
  useStatDialog: () => ({ open: false, openDialog: noop, closeDialog: noop }),

  // ── 插件市场 ──
  // `plugin-market` 的渲染分支完全由 status 决定：
  //   idle → 搜索框；loading → 骨架；error → 重试。给 'idle' 是最"安静"的一档。
  useDiscover: () => ({ status: 'idle', items: [], error: null, query: '', reload: noop }),
  useDetails: () => null,
  useBundleDetails: () => null,
  usePluginManager: () => ({ plugins: [], install: noop, remove: noop, refresh: noop }),
  // 后台任务表：`JobListAction` 读 `state.rows[sessionId]` 与 `state.observed`
  // （jobs/lib/client.js:324）。名字像复数但快照是**对象**，给 [] 会让
  // `[].rows['dev']` 抛 "Cannot read properties of undefined (reading 'dev')"。
  // 空表是诚实的：确实没有后台任务。
  useJobs: () => ({ rows: {}, observed: {}, byId: {} }),

  // ── locale / theme ──
  useLocale: () => ({ active: 'zh', locale: 'zh', fallback: 'en' }),
  useLocaleRevision: () => 0,
  useTheme: () => ({ mode: 'light', isDark: false, scheme: 'light' }),
  useLexicon: () => ({}),

  // ── 权限 / 可用性（布尔）──
  useAccess: () => true,
  useSessionAccess: () => true,
  useWorkspaceAccess: () => true,
  useCanOpen: () => false,
  useBrowserAvailable: () => false,
  usePermission: () => true,
  useRemoteAccess: () => true,
  useLoaded: () => true,
  useNativeDragAcceptance: () => false,
  useShowCodeDiff: () => false,
  useFoldedLandscape: () => false,

  // ── 投影 / 派生数据 ──
  useProjection: () => undefined,
  // `useResource(address)` → `{ value, status }`（plan 的预览页读 `.value`）。
  // 空态是"地址合法、资源还没加载/不存在"，不是假数据。
  useResource: () => ({ value: undefined, status: 'idle', error: null, reload: noop }),
  // ── 三条有证据的空快照 ────────────────────────────────────────────────
  // `useFailure`：file-drag 的 `FileDragFeedback` 写 `failure === null ? null : …`，
  // 即**空态就是 null**（没有任何失败提示）。返回 undefined 会让它走 else 分支
  // 去读 `failure.text`（"Cannot read properties of undefined (reading 'text')"）。
  useFailure: () => null,
  // `useClientSync`：settings-plugin-inventory 读 `.syncing` / `.failures`。
  // 空态 = 这台设备上没有"插件同步"这件事：没在同步、没有失败记录。
  useClientSync: () => ({ syncing: false, failures: [], revision: 0 }),
  // `useConfigLedger`：plugin-manager 的配置台账。形状取自上游
  // `configLedgerSource()`（`plugin-manager/lib/client.js:103`）：
  // `{ items: [], bundles: Set, rows: Set }` —— 没有任何插件贡献配置项。
  useConfigLedger: () => EMPTY_LEDGER,
  // `useTrajectory`：trajectory 读 `snapshot.eventNodes`。形状逐字取自上游
  // `EMPTY_TRAJECTORY_SNAPSHOT`（`dsh-client-ui-trajectory/lib/client.js:3309`）：
  // 没有事件、没有请求、没有正在跑的调用 —— 即"这条会话还没有轨迹"。
  useTrajectory: () => ({
    eventNodes: [],
    eventLocations: new Map(),
    requests: [],
    callSchemas: new Map(),
    partial: null,
    runningCalls: [],
  }),
  /**
   * `useFactorySlot(name, Fallback)` 见下面 createSlotProps 里的直接定义 ——
   * 它不是"快照 hook"，签名是 `(name, fallback) => Component`，放在 SHAPES
   * 里会被 `defaultFor(name)()` 以零参调用，兜底组件就变成 null 了。
   * （踩过：conversation 的 `<Views/>` 变成 undefined → "Element type is
   * invalid … Check the render method of ConversationContent"。）
   */
  // 快捷键目录：`shortcuts` 的 `ShortcutReference` 第一句 `catalog.map`。
  // 这台设备没有注册任何快捷键，空表是真实答案。
  useCatalog: list,
  useFixedCatalog: list,
  // 存档确认框：`SessionArchiveConfirmDialog` 写 `if (request === null) return null`。
  useArchiveRequest: () => null,
  // 工作区动作确认框（`WorkspaceBrowser` 的 `workspaceActionRequest.action`）：
  // `if (request !== null)` 才渲染对话框，空态就是 null。
  useWorkspaceActionRequest: () => null,
  // 快捷键的本地配置（`ShortcutReference` 读 `config.document.profiles[...]`）：
  // 没有用户改过的键位 → 空 profiles（`Object.keys({})` 是 0，走默认提示）。
  useConfig: () => ({ document: Object.freeze({ profiles: Object.freeze({}) }) }),
  usePresentation: () => undefined,
  useSnapshot: () => undefined,
  useStore: () => undefined,
  useSelector: () => undefined,
  useSession: () => EMPTY_SESSION_SNAPSHOT,
  // 会话列表 / 会话状态 / 会话对话：三份空 store（见 EMPTY_SESSIONS）。
  useSessions: () => EMPTY_SESSIONS,
  useSessionStatus: () => EMPTY_STATUS,
  useConversation: () => EMPTY_CONVERSATION,
  useChat: () => EMPTY_CHAT_STORE,
  // 工作区台账：对象快照（`state.items` / `state.phase`），不是数组。
  useWorkspaces: () => EMPTY_WORKSPACES,
  /**
   * "没有正在显示的通知" —— 这两个 hook 的**空态就是 null**，组件自己写的是
   * `if (notice === null) return null` / `if (toast === null) return null`。
   * 返回 undefined 会绕过这个判断，下一句 `notice.code` / `toast.seq` 直接抛
   * （chat 的配额提示、open-in-app 的打开提示各一条错误）。
   * null 是组件声明的哨兵值，不是宿主编的。
   */
  useNotice: () => null,
  useToast: () => null,
  // `useRenameRequest`：`SessionRenameDialog` 写 `if (request === null) return null`。
  // 没有待处理的改名请求时它就是 null（workspace 包 2 条错误）。
  useRenameRequest: () => null,
  useHost: () => undefined,
  useHostInfo: () => ({ platform: 'android', version: '0.0.0', native: true }),
  useConnectionState: () => ({ status: 'connected', online: true }),
  useTurnData: () => undefined,
  useTurnDataValue: () => undefined,
  useVirtualizer: () => ({ virtualItems: [], totalSize: 0, measureElement: noop, scrollToIndex: noop, getScrollElement: () => null }),
  useCodeHighlighter: () => ({ highlight: () => [], codeToTokens: () => ({ tokens: [] }) }),
};

/** 196 个 hook 名，`tools/extract-hooks.mjs` 生成。顺序不影响语义。 */
export const HOOK_NAMES = Object.freeze([
  'useStore', 'useSessions', 'useContextMenu', 'useTabInfo',
  'useSession', 'useProjection', 'useAnchoredPosition', 'useDismissOnOutsidePointer',
  'useShortcuts', 'usePanelInfo', 'useSessionStatus', 'useWorkspaces',
  'useAccess', 'useCatalog', 'useResource', 'useConversation',
  'useFactorySlot', 'useEntryActions', 'useEntryPins', 'useToast',
  'useDisclosure', 'useSessionAccess', 'useContextMenuTarget', 'useRemoteAccess',
  'useApiKey', 'useLocale', 'useConnectionState', 'useDeveloperTools',
  'useSnapshot', 'useHostInfo', 'useRowDragPreview', 'useAnchoredMaxHeight',
  'useClipboardCopy', 'useDetailDocumentLabels', 'useModalLayer', 'useVirtualizer',
  'usePresentation', 'useGroupAction', 'useChat', 'useSearchApi',
  'useAccount', 'useActualDuration', 'useHost', 'useChangesDiff',
  'useChatGroup', 'useEqualWidth', 'useSearchApiHint', 'usePerformanceUsage',
  'useChatNode', 'useDirectoryFlow', 'useScopeBinding', 'useTabNavigation',
  'useWorkspaceAccess', 'useInventory', 'useLoaded', 'useTheme',
  'useChatNodeBottom', 'useChatNodeProcess', 'useConfig', 'useDetails',
  'useFixedCatalog', 'useGroupHeaderAction', 'useInput', 'useRootBinding',
  'useTabTypes', 'useActiveRuns', 'useAgentPresets', 'useArchived',
  'useBusyEnter', 'useChangesSummary', 'useConversationViews', 'useDesktopUpdate',
  'useLocaleRevision', 'useMaybeIncarnation', 'useModelRows', 'useMutation',
  'usePresentedHost', 'usePresentedOpen', 'useQuestionCard', 'useStatDialog',
  'useViews', 'useFeedback', 'useFileApplications', 'useFlash',
  'useFlowTransition', 'useGoalActivation', 'useInstallComposition', 'useJobs',
  'useLongestToken', 'useNativeDragAcceptance', 'useNotices', 'usePluginManager',
  'useRelativeClock', 'useScrollFollow', 'useSessionScheduleFacts', 'useTaskDetail',
  'useTaskTabTarget', 'useTurnData', 'useAbsentSnapshot', 'useAgentPresetSeat',
  'useAgentPresetSection', 'useArchiveRequest', 'useBodies', 'useBrowserAvailable',
  'useBrowserDraft', 'useBrowserState', 'useCalendarDay', 'useCanOpen',
  'useChatNavigation', 'useChatReading', 'useChatScroll', 'useChatViewport',
  'useClientSync', 'useCollapseTiming', 'useComposerBlock', 'useDialog',
  'useDocumentPreviews', 'useDuration', 'useFactorySlotRuntime', 'useFailure',
  'useFileUploads', 'useFlowHidden', 'useFoldedLandscape', 'useFoldedReplies',
  'useGithubMirror', 'useGuideEntries', 'useInspectCall', 'useInteractionIds',
  'useInteractivePreview', 'useLexicon', 'useLinkOpening', 'useMenuLauncher',
  'useModels', 'useMotionHidden', 'useNotice', 'useOnboarding',
  'useOnboardingSteps', 'useOpenInAppApps', 'useOpenInAppChoice', 'useOpenTargetGesture',
  'usePage', 'usePanels', 'usePermission', 'usePermissionCatalog',
  'usePinned', 'usePinState', 'usePlans', 'usePlatformPage',
  'usePluginNavigation', 'useProcessScroll', 'useReleaseChange', 'useRenameRequest',
  'useRenderFailures', 'useRowWidth', 'useRunCards', 'useRunErrors',
  'useSearchableHidden', 'useSections', 'useSessionRetainInfo', 'useSessionStats',
  'useShowCodeDiff', 'useSidebarMounted', 'useStableLiveProcessTitle', 'useStableVirtualRowStructure',
  'useStopShortcut', 'useSyncExternalStoreWithSelector', 'useTabs', 'useTerminal',
  'useTextInteraction', 'useTitleMarquee', 'useTodoHistory', 'useTrajectory',
  'useTranscriptView', 'useTurnDataValue', 'useUpload', 'useUserTextRevision',
  'useWelcome', 'useWorkspaceActionRequest', 'useWorkspaceShortcuts', 'useAgentLoopCard',
  'useBoundDisclosure', 'useBundleDetails', 'useCodeHighlighter', 'useConfigLedger',
  'useConfigurations', 'useDiscover', 'useMenuOpenState', 'useOpenInAppDesktop',
  'useOpenInAppLaunch', 'usePluginTabs', 'useScrollendEvent', 'useSelector',
  'useShellCard', 'useSubagentLimitsCard', 'useSubagentModelSelectionCard', 'useWebSearchCard',
]);

/**
 * 一个 hook 的默认快照。三级判定，先具体后笼统：
 *   1. SHAPES 里点名 → 用它（唯一有证据的一级）
 *   2. 名字是复数 / *List / *Entries → 空数组（走空状态分支，是真实界面）
 *   3. 其余 → undefined（不伪造数据：假对象会让 `if (!x)` 分支失效，渲染出乱码）
 */
export function defaultFor(name) {
  if (Object.prototype.hasOwnProperty.call(SHAPES, name)) return SHAPES[name]();
  if (PLURAL.test(name.replace(/^use/, ''))) return list();
  return undefined;
}

/** 把快照包成插件期望的调用形状：`(selector?) => snapshot`。 */
function hookFor(name, snapshot) {
  return function hostHook(selector) {
    if (typeof selector === 'function') {
      // 选择器可能对空态抛错（`s => s.items.map(...)`）。此时返回 undefined 而
      // 不是让整个组件炸掉 —— 一个 hook 的选择器写死了，不该拖垮整棵子树。
      try {
        return selector(snapshot);
      } catch {
        return undefined;
      }
    }
    return snapshot;
  };
}


/**
 * 造一份插槽组件用的 props。
 *
 * @param {object} opts
 * @param {object} [opts.ctx]      插件 apply 收到的 ctx（取 locale 服务用）
 * @param {object} [opts.services] 服务表（`get(name)`）
 * @param {object} [opts.slots]    插槽注册表（`list(name)`）
 * @param {object} [opts.extra]    额外要并进 props 的字段（`sessionId` 等）
 * @returns {object} 普通对象，196 个 hook + t + renderSlot 全是 own property
 */
export function createSlotProps({ ctx = null, services = null, slots = null, extra = {} } = {}) {
  const localeService = (() => {
    const fromCtx = ctx?.locale;
    if (fromCtx && typeof fromCtx.t === 'function') return fromCtx;
    const fromTable = services?.get?.('locale');
    if (fromTable && typeof fromTable.t === 'function') return fromTable;
    return locale;
  })();

  /** `t(key, vars)`：先问 ctx 上的 locale 服务，取不到回落 key 本身。
   *  回落是刻意的 —— 显示 "settings.title" 比显示空白更容易定位缺哪条文案。 */
  const t = (key, vars) => {
    try {
      const out = localeService.t(key, vars);
      return out == null ? key : out;
    } catch {
      return key;
    }
  };

  /**
   * `renderSlot(name, props?, opts?)` —— 把某个插槽里的条目渲染出来。
   *
   * 上游签名是 `renderSlot(key, props?, { only })`，`only` 是设置页用来
   * "只渲染我这一行对应的 tab"的（`dsh-client-ui-settings-plugins` 里
   * `renderSlot("settings.plugins.tab", {}, { only: row.id })`）。
   * 这里支持 string / array / 谓词三种 `only`，因为发布产物里三种都出现过。
   *
   * 返回数组（React 直接当 children 用）或 null。空插槽返回 null 而不是 []：
   * 上游组件会用 `children && <Wrapper>` 判断，空数组是真值，会渲染出空壳。
   */
  const renderSlot = (name, extraProps = {}, opts = {}) => {
    const entries = slots?.list ? slots.list(name) : [];
    if (!entries.length) return null;

    const only = opts?.only;
    // `select` 闸：条目自己声明"只认领某种上下文"时，不认领就不渲染
    // （approval / user-questions / settings-account 都用它）。`only` 之后再判，
    // 因为 `only` 是调用方的显式指定，语义更强。
    const candidates = entries.filter((entry) => {
      const picked = selectEntry(entry);
      return !picked.declared || picked.matched != null;
    });
    const pool = candidates.length ? candidates : [];
    // keyed 插槽的分发：`renderSlot(name, props, { entryKey })` 在上游**只**渲染
    // `key === entryKey` 的那一条（ToolCallTree 用 `entryKey: toolName` 分发
    // toolview，DocumentPreview 用 `entryKey: selected.id` 分发正文渲染器）。
    // 不按 entryKey 过滤时，工具行会把 52 个 toolview 全渲染进同一个位置 ——
    // 既是错的界面，也是节点数暴涨的来源。没有匹配 = 返回 null（上游走 fallback）。
    const entryKey = opts?.entryKey;
    const keyed = typeof entryKey === 'string' ? pool.filter((entry) => entry?.meta?.key === entryKey) : pool;
    const picked = only == null ? keyed : keyed.filter((entry) => {
      const id = entry?.meta?.id ?? entry?.meta?.key ?? entry?.meta?.name ?? null;
      if (typeof only === 'function') return only(entry);
      if (Array.isArray(only)) return only.includes(id);
      return id === only;
    });
    if (!picked.length) return null;

    // 子组件拿到的是**完整的宿主 props**（t / 196 个 hook / 动作）再叠加本层的
    // 额外字段：插槽里的子组件和顶层组件是同一类东西，它们也 `{ t, useXxx }`。
    // 只传 extraProps 会让子组件第一句就 `t is not a function`。
    const base = { ...(hostProps ?? {}), ...extraProps };
    // 防自递归：路径里已经出现过同名插槽就停手。上游靠 entry 的 children
    // 声明表做所有权校验（SlotOwnershipError），我们只有平坦名字表。
    const path = Array.isArray(extraProps?.__slotPath) ? extraProps.__slotPath : [];
    const depth = Number(extraProps?.__slotDepth ?? 0);
    if (path.includes(name) || depth >= MAX_DEPTH) return null;

    return picked.map((entry, i) => {
      const Component = entry?.Component ?? entry?.component ?? null;
      if (typeof Component !== 'function' && typeof Component !== 'object') return null;
      const sel = selectEntry(entry);
      // 子条目也要过一遍 `propsForEntry`：持有方字段的空态 + 这条 entry 自己的
      // `inject()` / `store` / locale 命名空间。只用 base 的话，嵌套插槽里的组件
      // 拿不到它那一格该有的东西 —— `conversation` 的
      // `ConversationSessionView` 就是 `renderSlot("conversation.session", {})`，
      // 少了这一层，`conversation.session` 的动作面（actions / inputActions）
      // 全丢，草稿持久化的 effect 第一句就是 "actions.setDraft of undefined"。
      const entryProps = propsForEntry(base, name, entry, sel.declared ? { matched: sel.matched } : {});
      return React.createElement(Component, {
        key: `${name}#${i}`,
        ...entryProps,
        slot: name,
        meta: entry?.meta ?? null,
        __slotDepth: depth + 1,
        __slotPath: [...path, name],
      });
    }).filter(Boolean);
  };

  // ── 组装 ────────────────────────────────────────────────────────────────
  // 普通对象 + Object.defineProperties：展开（{...props}）能带走每一个键。
  // renderSlot 在上面就引用了 hostProps（`let` + 后面赋值）：插槽是在渲染期
  // 才被调用，那时它已经装好了。
  let hostProps = null;
  const props = {};
  hostProps = props;

  const define = (name, value) => {
    Object.defineProperty(props, name, {
      value, enumerable: true, configurable: true, writable: true,
    });
  };

  for (const name of HOOK_NAMES) {
    define(name, hookFor(name, defaultFor(name)));
  }

  // 插件里 `const { t } = props` 与 `useLocale()` 两种写法都要能取到文案，
  // 所以 t 同时是 props.t 和 useLocale 返回值上的 .t。
  define('t', t);
  define('renderSlot', renderSlot);
  /**
   * `useFactorySlot(name, Fallback)` —— factory 插槽的**组件**选择器。
   *
   * 上游：注册了 factory 就用注册的那个组件，否则用第二参数给的兜底组件。
   * conversation 的 `ConversationContent` 第一句是
   *   `const Views = useFactorySlot("views", ConversationSessionView)`
   * 返回 undefined 后它渲染 `<Views/>` → "Element type is invalid … got:
   * undefined"，整棵消息区变空（3 条错误）。
   *
   * 这里没有 factory 注册表，所以**永远是兜底组件** —— 正是"没人接管这个位置"
   * 时该有的界面。它必须直接定义（不能走 SHAPES：那一层的快照 hook 是零参
   * 调用的，兜底组件会被吃掉）。
   */
  define('useFactorySlot', (_name, fallback = null) => {
    if (typeof fallback !== 'function') return fallback ?? null;
    // 兜底组件渲染时**不带 props**（`ConversationContent` 写的是 `<Views/>`），
    // 而它自己期望拿到完整宿主 props（`ConversationSessionView({ renderSlot })`
    // 第一句就调 renderSlot）。所以这里绑一层：宿主 props 打底，调用方传进来的
    // 覆盖在上面 —— 正是上游 factory 出口做的事。
    return (own) => fallback({ ...(hostProps ?? {}), ...(own || {}) });
  });
  define('useFactorySlotRuntime', (_name, fallback = null) => fallback);
  // factory 插槽的出口（attachment / chat / conversation / goal / subagent /
  // sidebar-files / sidebar-documentpreview / workspace / approval 九个包在用）。
  // 不挂就是 `renderFactorySlot is not a function`，整条 entry 渲染成空盒子。
  define('renderFactorySlot', createRenderFactorySlot(renderSlot));
  // chain 子插槽的出口（`children: { x: { kind: 'chain' } }`）。上游是
  // `boundRenderSlotChain`，同样是"把这一格渲染出来"，用同一个 renderSlot 代理。
  define('renderSlotChain', createRenderFactorySlot(renderSlot));
  define('translate', t);
  define('locale', localeService?.getSnapshot?.() ?? { locale: 'zh', active: 'zh' });
  define('slots', slots);
  define('ctx', ctx);
  define('services', services);

  // ── 本轮新增的四类宿主能力 ────────────────────────────────────────────────
  // 同时挂到 props 上：插件里 `const { clipboard } = props` 与
  // `ctx.get('clipboard')` 两种写法都真实存在（前者在 uisfx / cards 里）。
  // 取不到就给 null：`if (props.uiSession)` 这种写法要能走"没有"的分支，
  // 给一个假对象会让它渲染出 null 标题。
  const serviceOf = (name) => {
    try {
      const v = services?.get?.(name);
      return v === undefined ? null : v;
    } catch {
      return null;
    }
  };
  for (const name of ['clipboard', 'workspaceFiles', 'uiSession', 'uiWorkspace']) {
    define(name, serviceOf(name));
  }

  // 动作类：`onClose` / `install` / `refresh` 这些先给可调用空实现。
  // 放在 hook 之后，避免和真实的 `useXxx` 名字撞车。
  for (const name of ACTION_NAMES) {
    if (!Object.prototype.hasOwnProperty.call(props, name)) define(name, noop);
  }

  for (const [k, v] of Object.entries(extra)) define(k, v);

  // `__ctx` 是历史包袱：prerender / 回归脚本按这个名字传 ctx，继续带上。
  if (ctx && !Object.prototype.hasOwnProperty.call(props, '__ctx')) define('__ctx', ctx);

  return props;
}

/**
 * 常用的动作名（从 60 个插件的 props 解构里出现过的）。
 *
 * 这些不是 hook，所以不进 HOOK_NAMES；但它们同样是"组件以为宿主会给"的东西，
 * 缺了就是 `install is not a function`。真正的实现在运行时那一轮。
 */
export const ACTION_NAMES = Object.freeze([
  'install', 'uninstall', 'ensure', 'openPackage', 'refresh', 'reload', 'retry',
  'onClose', 'onOpen', 'onSelect', 'onChange', 'onSubmit', 'onCancel', 'onConfirm',
  'onDismiss', 'onToggle', 'onCopy', 'onInstall', 'onRemove', 'onRetry', 'onClick',
  'onNavigate', 'onBack', 'onRestore', 'open', 'close', 'toggle',
]);

/** 诊断：这一份 props 里哪些 hook 是"空态"（值为 undefined）。下一轮按这个清单补。 */
export function emptyHooks(props) {
  return HOOK_NAMES.filter((name) => typeof props?.[name] === 'function' && props[name]() === undefined);
}

/**
 * 一条 entry 最终拿到的 props = 宿主 props ⊕ 持有方空态 ⊕ 它自己声明的 inject。
 *
 * 三层为什么是这个顺序：
 *   1. 宿主 props（t / 196 个 hook / renderSlot / renderFactorySlot）—— 兜底；
 *   2. `SLOT_PROP_DEFAULTS[name]` —— 插槽**持有方**本该给的字段的空态；
 *   3. `entry.meta.inject()` + `entry.meta.store` —— 插件自己声明的依赖。它知道
 *      得比表更清楚，所以**最后**覆盖。例如 attachment 的
 *      `inject: () => ({ fileDrag: ctx.fileDrag.actions })` 会盖掉同名缺省值。
 *
 * `store` 是注册时随 entry 声明的快照 store（`register({ name, store }, C)`）。
 * 上游渲染器把它绑成 `useStore(selector?)`；我们照做（见 slot-contract 的
 * `storeFace().hook`）。少了它，context-menu / layout / sidebar-browser 三个包的组件
 * 第一句就解构 undefined。
 *
 * 每次都新建对象（组件可能 `{...props}` 再塞自己的字段），但里面每个函数的
 * **引用**都来自上面那份 base，`useSyncExternalStore` 拿到的快照依然稳定。
 *
 * @param {object} baseProps `createSlotProps()` 造的那一份（所有 entry 共享）
 * @param {string} name 插槽名
 * @param {object|null} entry 插槽条目
 * @param {object} [extra] 额外的 props（`matched`：select 认领到的载体）
 * @returns {object}
 */
export function propsForEntry(baseProps, name, entry = null, extra = {}) {
  const base = baseProps && typeof baseProps === 'object' ? baseProps : {};
  // `SLOT_PROP_DEFAULTS[name]` 可以是函数：`tool.call.toolview` 的 `toolName` 就是
  // 这条 entry 的注册 key（keyed 插槽的分发键），静态表给不出来。
  const table = SLOT_PROP_DEFAULTS[name] ?? null;
  const defaults = typeof table === 'function' ? table(entry) : table;
  // store 实例**只建一次**：`useStore` 读它、`inject` 的 `actions` 写它，两边必须
  // 是同一份内存，否则"写进 A、界面读 B"（sidebar-browser 的 byTab 就是这样）。
  const face = storeFace(entry?.meta?.store ?? entry?.store ?? null);
  const store = face.hook;
  // `inject(bindingKey, actions)`：bindingKey **恒 undefined**，与上游对根作用域
  // 条目的写法一致（`dsh-client-ui-renderer` 的 `cachedRootInject` 就是
  // `runInject(entry, void 0, actions)`）。我们构建期没有真实会话绑定，塞一个
  // 占位 id（`'dev'` / `'s'`）会让插件走"真实会话"分支 —— 实测
  // `conversation.composer.bar` 因此去建一个需要真 DOM 的编辑器，报
  // `s.getRootNode is not a function`，节点数从 64 掉到 47。
  const injected = runInject(entry, undefined, face.actions ? { ...EMPTY_OCCURRENCE_ACTIONS, ...face.actions } : null);
  const injectedEmpty = !injected || Object.keys(injected).length === 0;
  const noLocale = !entry?.meta?.locale;
  const extraKeys = Object.keys(extra ?? {});
  if (defaults === null && injectedEmpty && noLocale && store === null && extraKeys.length === 0) return base;
  const out = {
    ...base, ...(defaults ?? {}), ...(injectedEmpty ? {} : injected), ...(extra ?? {}),
  };
  // `store` 在 inject 之后：插件若自己声明了 `hooks: { store }`，那份更具体，
  // 已经是 `useStore` 了，这里不覆盖。
  if (store !== null && out.useStore === base.useStore) out.useStore = store;
  // 每条 entry 可以声明 `locale: NS`，上游据此把 `t` 绑到那个命名空间
  // （renderer 的 `kit['t'] = localeSeat(face, entry.locale)`）。不绑的结果是
  // 组件里 `t('row.title')` 原样显示成 "row.title" —— 界面有结构但全是 key。
  const ns = entry?.meta?.locale;
  if (typeof ns === 'string' && ns.length) {
    const ctxLocale = base?.ctx?.locale ?? null;
    if (ctxLocale && typeof ctxLocale.bind === 'function') {
      const bound = ctxLocale.bind(ns);
      if (typeof bound === 'function') out.t = bound;
    }
  }
  return out;
}

export default {
  createSlotProps, HOOK_NAMES, ACTION_NAMES, defaultFor, emptyHooks, propsForEntry,
};
