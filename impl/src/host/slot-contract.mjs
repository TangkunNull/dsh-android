// 插槽契约：**每条 entry** 该拿到什么 props。
//
// ── 这一层补的是什么 ────────────────────────────────────────────────────────
// 第 15 轮的扫描把「空渲染」从一句含糊的"没内容"拆成了三类可修的根因：
//
//   (1) `renderFactorySlot is not a function`
//       上游 renderer 给每个条目都塞了 `renderFactorySlot(name, props)` ——
//       它是 factory 插槽的出口（`boundRenderFactorySlot`，见
//       dsh-client-ui-renderer/lib/client.js:322）。我们从来没给过，于是
//       attachment / chat / conversation / goal / subagent / sidebar-files /
//       sidebar-documentpreview / workspace / approval 九个包里凡是走
//       factory 出口的组件第一句就抛。
//
//   (2) `entry.inject` 从来没被调用
//       注册时可以声明 `inject: () => ({ fileDrag, hooks: {...}, loadX: fn })`，
//       上游在渲染前跑它并把结果并进子组件 props（`runInject`，同上文件:435）。
//       这是插件**自己声明的**依赖，跑它不算编数据 —— 是把它要的东西给它。
//       其中 `hooks: { name: source }` 要变成 `useName(selector?)` 钩子，
//       `keyedHooks: { name: keyFn }` 变成 `useName(key, selector?)`。
//
//   (3) 插槽**持有方**给的业务字段（`turn` / `node` / `data` / `entries` …）
//       这些来自渲染这个插槽的宿主界面（消息流、工具行、文件树）。我们构建期
//       没有那个界面，所以只能给**空态**：空数组、空对象、null。
//       这里的原则是「宁可显示空状态，也不编造内容」：
//       给 `entries: []` 是诚实的（确实没有文件），给一条假文件名不是。
//       凡是给不出空态就必须真实数据的，见文件末尾 NEEDS_OWNER_DATA。
//
// ── 为什么不是一张大表 ──────────────────────────────────────────────────────
// (1)(2) 是机制，(3) 是数据。机制写一次所有包受益；数据只能一个个读组件的
// 解构签名补，所以 (3) 的表**只收已经用错误信息证明过的那几个字段**，
// 每一条都注明它修的是哪一行报错。

// tab 的标题取插件自己 locale 里的类型名（`<ns>:type.label`）—— 那是插件对
// "我是谁"的声明，不是我们编的文案。字典由插件在 apply 里 register 进这份服务。
import { t as translate } from './locale.mjs';

/** 空对象哨兵。`x.foo` 得到 undefined 而不是抛 TypeError。 */
const EMPTY = Object.freeze({});

/**
 * 插槽"这一格"的动作面（`inject(bindingKey, actions)` 的第二个参数）。
 *
 * 持有方在渲染一个条目时把这一格的释放 / 保留 / 关闭动作传进来。没有持有方
 * 实例时它们是一组空动作 —— 与 `MAIN_ACTIONS` 同一类：结构在，点了不动。
 */
const EMPTY_OCCURRENCE_ACTIONS = Object.freeze({
  forget: () => {},
  retain: () => {},
  close: () => {},
  reveal: () => {},
  save: () => {},
  restore: () => {},
});
export { EMPTY_OCCURRENCE_ACTIONS };

/** 空列表哨兵。同一个引用给所有空态用：`useMemo` / `Object.is` 比较不会抖。 */
const EMPTY_LIST = Object.freeze([]);

/**
 * 一个"什么都没有"的工具调用节点。
 *
 * `tool.call.toolview` 的组件普遍 `'kind' in node` 起手（cordis / deliverables），
 * 传 null 会抛 "Cannot use 'in' operator to search for 'kind' in undefined"。
 * `kind: null` 让它们走"不认识的工具"分支 —— 那是真实存在的分支，不是假数据。
 */
const EMPTY_TOOL_NODE = Object.freeze({ kind: null, name: null, callId: null, state: null });

/**
 * 空入参视图 —— 没有工具调用时，工具行读入参的诚实空态。
 *
 * 为什么需要它：`dsh-client-ui-action-cards` 的 `ProposeRow` 第一句是
 * `block.args.text("title")`，`block.args` 缺失就是 "Cannot read properties of
 * undefined (reading 'text')"。上游的 `args` 是一个**流式 JSON 读数器**
 * （`dsh-client-shortcuts/lib/client.js:301` 的同名实现：`has` / `complete` /
 * `text` / `stringLength` / `keys` / `closed`），不是普通对象：
 * 逐字符读半截 JSON 时字段"还没出现"就等于 `has() === false`、`text()` 为
 * undefined。没有调用时，这六个读数全是空 —— 这正好是一个真实的空读数器，
 * 而不是编造入参内容。
 *
 * 给了它，工具行会渲染出"还没有任何入参"的标题行；不给就是整棵子树抛错。
 */
const EMPTY_ARGS = Object.freeze({
  has: () => false,
  complete: () => false,
  text: () => undefined,
  value: () => undefined,
  keys: () => EMPTY_LIST,
  closed: () => true,
  stringLength: () => undefined,
  stringExceeds: () => false,
});

/**
 * 空工具调用块：`args` 空读数器 + 空结果。
 *
 * `content: []` 是 `block.content.flatMap(...)` 的前提（工具行普遍先 flatMap
 * 再拼接文本）；`isError: false` / `error: null` 表示"这次调用没有出错 ——
 * 因为它还不存在"。
 */
const EMPTY_TOOL_BLOCK = Object.freeze({
  args: EMPTY_ARGS,
  content: EMPTY_LIST,
  isError: false,
  error: null,
  // `phase: 'preparing'` 是工具行状态机的第一档（`toolRowModel` 读
  // `block.phase === 'preparing' ? 'preparing' : 'running'`）—— "调用还没产出
  // 参数"正是"没有这次调用"在界面上该有的样子。缺了它 state 会落到 'running'，
  // 把一个不存在的调用画成"正在运行"。
  phase: 'preparing',
});

/**
 * 一个"空但结构合法"的消息节点。
 *
 * 消息流（`chat` / `goal` / `workflow-run` / `reference` / `secret-mask`）里
 * 每个节点渲染器都直接 `node.data.xxx` —— 传 `{ data: {} }` 只能让第一层不抛，
 * 第二层 `data.content.length` 又会炸（`ContextInjectionRow`）。所以空态给到
 * 第二层：`content: []`（真的没有内容块）、`text: ''`、`time: 0`、
 * `producer.role: null`（来源未知）。
 */
/**
 * 工具调用节点的根调用（`node.data.root`）。
 *
 * `toolCallPhase(block)` 第一句 `'kind' in block` —— block 是 undefined 时
 * 这条 `in` 直接抛（tool 包唯一剩下的一条错误）。这里给的是"调用还没产出参数"
 * 那一档：`phase: 'preparing'` + 空入参读数器 + 空 callId/name。
 * `subCalls: []` 是"还没有子调用"。
 */
const EMPTY_TOOL_ROOT = Object.freeze({
  phase: 'preparing',
  callId: '',
  name: '',
  args: EMPTY_ARGS,
  subCalls: EMPTY_LIST,
});
const EMPTY_NODE_DATA = Object.freeze({
  content: EMPTY_LIST,
  text: '',
  display: undefined,
  time: 0,
  source: null,
  producer: Object.freeze({ role: null }),
  form: null,
  referenceLabels: undefined,
  skillNames: undefined,
  // 工作流运行节点（`WorkflowRunPanel` 读 `node.data.phases.map` + `.status`）：
  // 没有运行 = 没有阶段、没有状态。
  phases: EMPTY_LIST,
  status: null,
  // 问答回复节点（`replyClipboardText` 读 `data.questions.length`）：
  // 没有回答批次 = 零个问题。
  questions: EMPTY_LIST,
  // 助手消息节点（`AssistantMarkdown({ blocks })` 第一句 `blocks.length - 1`、
  // `blocks.some(...)`）：一条还没有任何块的助手消息。
  blocks: EMPTY_LIST,
  // 工具调用节点（ToolTree 读 `node.data.root` 交给 `toolCallPhase(block)`，
  // 后者第一句是 `'kind' in block`）：根调用停在 preparing 阶段、没有名字。
  root: EMPTY_TOOL_ROOT,
});

const EMPTY_CHAT_NODE = Object.freeze({
  kind: null,
  seq: 0,
  data: EMPTY_NODE_DATA,
  // `location` 是每个 Chat 节点都有的定位（`ConversationLocation`）。它的联合体
  // 里**本来就有** `{ kind: 'unresolved' }` 这一档 —— "这个节点定位不到"。
  // 没有它，`AssistantNodeView` 的 `node.location.kind` 与 `TurnTail` 的
  // `node.location.kind === 'turn'` 第一句就 "Cannot read properties of
  // undefined (reading 'kind')"（chat 包的 3 条错误就是这么来的）。
  // 用 'unresolved' 而不是编一个 'turn'：编出来的 turn 会让它在
  // `node.location.turn.status` 上再炸一次，而且那是真的假数据。
  location: Object.freeze({ kind: 'unresolved' }),
});

/** 消息里的行内文本节点（`conversation.user.text.node`）：`node.data.text`。
 *  密文行（`secret-mask` 的 `MaskedText`）读 `node.data.masked` —— 空串表示
 *  "这一段没有需要遮挡的字符"，`"".split(re)` 得到 `[""]`，组件走空分支。 */
const EMPTY_USER_TEXT_NODE = Object.freeze({
  kind: 'text',
  data: Object.freeze({ text: '', display: undefined, label: '', name: '', masked: '' }),
});

/**
 * 插槽条目的 `select` 上下文。
 *
 * 上游渲染器在渲染每个条目之前调 `entry.select(context)`：返回 falsy = 这个
 * 条目"不认领这次渲染"（没有待审批请求、没有待回答的问题、没有配额告警）。
 * 我们构建期没有会话，所以上下文里**如实**是"没有待处理交互"。
 */
const SELECT_CONTEXT = Object.freeze({
  sessionId: 'dev',
  pendingInteraction: null,
  activeSession: null,
  workspace: null,
  owner: null,
});

/**
 * 判断一条 entry 是否认领当前上下文。
 *
 * 这是**宿主机制**，不是空态：`conversation.composer` 这类"接管输入区"的插槽
 * 天然只能有一个条目在渲染，`approval` 与 `user-questions` 都用
 * `select: ({ pendingInteraction }) => pendingInteraction instanceof …`
 * 认领。以前我们不执行 select，把两条都渲染出来 —— 结果它们的
 * `props.matched` 是 undefined，第一句 `approval.displayReason` /
 * `question.questions` 就抛 TypeError。**正确的做法是照上游跳过**，而不是
 * 塞一张"没有请求的请求卡"。
 *
 * select 抛错按"不认领"处理：一个坏谓词不该让整棵子树崩掉。
 *
 * @param {object|null} entry
 * @param {object} [context]
 * @returns {{declared: boolean, matched: any}}
 */
export function selectEntry(entry, context = SELECT_CONTEXT) {
  const select = entry?.meta?.select;
  if (typeof select !== 'function') return { declared: false, matched: undefined };
  let matched;
  try {
    matched = select(context);
  } catch {
    matched = null;
  }
  return { declared: true, matched };
}

/**
 * 空的待处理交互（问答卡片）。
 *
 * `conversation.composer` 的条目按 `select(pendingInteraction)` 命中：有真实
 * 提问才渲染。构建期没有会话、也就没有提问，所以空态是"零个问题的批次"：
 * `questions: []` / `review: undefined`，`answer` / `dismiss` 都是立即完成的
 * 空动作（用户点不到，也点不出错）。真正的提问内容必须来自会话，这里不编。
 */
const EMPTY_PENDING = Object.freeze({
  key: '',
  questions: EMPTY_LIST,
  review: undefined,
  answerable: false,
  snapshot: () => Object.freeze({ channel: 'rpc' }),
  answer: () => Promise.resolve(),
  dismiss: () => Promise.resolve(),
  cancel: () => Promise.resolve(),
});

/**
 * `laxService` 的标记（`Symbol.for` 全局键，两边不互相 import 也能对上）。
 *
 * 缺服务的兜底代理长得像函数、也"能调用"，但它唯一的返回值是 Promise。
 * 把它并进 props 的结果是组件里 `rows.find` / `entries.find` 变成
 * "is not a function" —— 比根本没有这个字段更糟。所以带这个标记的值一律
 * **不并**，让宿主的空态继续生效。
 */
const LAX_MARK = Symbol.for('dsh.laxService');

/** 这个值是不是"看起来有值、其实什么都没有"的兜底代理。 */
function isLax(value) {
  if (typeof value !== 'function') return false;
  try {
    return value[LAX_MARK] === true;
  } catch {
    return true;
  }
}

/**
 * 插槽持有方的"会话快照"空态：一个还没有任何轮次的空白会话。
 *
 * `subagent` 的 `ConversationSlotPanel` 拿到 `useSession((v) => v)` 就直接读
 * `session.blank` / `session.running` / `session.openState` —— 返回 undefined
 * 是 "Cannot read properties of undefined (reading 'blank')"，而"没有会话"
 * 在它自己的状态机里并不是一个分支（它永远有一个被嵌入的子会话）。
 * 所以空态是 `blank: true`（新建、零轮次），那是界面真实存在的一档。
 */
const EMPTY_SESSION = Object.freeze({
  id: null,
  title: null,
  blank: true,
  running: false,
  openState: 'idle',
  promptAttempted: false,
  awaitingFirstTurn: false,
  interruptRequested: false,
  subagent: null,
  // 待提交的队列（`QueueDock` 的 `useSession((s) => s.pendingSubmissions)`）。
  pendingSubmissions: EMPTY_LIST,
});

/**
 * 空的对话快照（`conversation.session` 的 `conversation` 字段）。
 *
 * `conversationPhase(session, conversation)` 读 `conversation.phase`；空会话的
 * 阶段是 `'blank'`，与 `session.blank: true` 一起让视图层 `return null` ——
 * 新建会话本来就不画任何东西。
 */
const EMPTY_CONVERSATION = Object.freeze({
  activeTargets: new Set(),
  messages: EMPTY_LIST,
  running: false,
  phase: 'blank',
});

/** 把一份稳定快照包成 `(selector?) => snapshot`（与宿主 hook 同形状）。 */
function hookOfSnapshot(snapshot) {
  return (selector) => {
    if (typeof selector !== 'function') return snapshot;
    try {
      return selector(snapshot);
    } catch {
      return undefined;
    }
  };
}

/**
 * 主面板（`main` 插槽）的动作面。
 *
 * `main` 是**布局持有**的 keyed 插槽：布局把"切视图 / 切 tab / 关面板"这套动作
 * 作为 props 传进来（`plugin-manager` 的 `PluginManagerPage` 第一句就是
 * `const { setView, setTab } = props.actions`）。构建期没有布局实例，所以这是
 * 一个空动作面 —— 点了什么也不会发生，但界面结构完整。**不传**就是
 * "Cannot destructure property 'setView' of 'props.actions' as it is undefined"。
 */
const noop = () => {};

const MAIN_ACTIONS = Object.freeze({
  setView: noop,
  setTab: noop,
  close: noop,
  open: noop,
  retain: noop,
  setTitle: noop,
  setParams: noop,
  setBusy: noop,
});

/**
 * 空的工作区台账。
 *
 * 形状取自消费方读法：`conversation` 的 `ConversationContent` 里
 * `workspaces.items.find((workspace) => workspace.sessionIds.includes(sessionId))`、
 * `workspace` 包的 `useWorkspaces((state) => state.items)`。所以 `items` 必须是
 * 数组（`.find`/`.map` 都合法），`phase: 'ready'` 表示"台账已经读完了，只是空的"
 * —— 与 `'loading'` 不同：空台账的界面是"还没有工作区"，加载中的界面是骨架屏。
 */
const EMPTY_WORKSPACES = Object.freeze({
  items: EMPTY_LIST,
  phase: 'ready',
  state: 'idle',
  archivedSessionIds: EMPTY_LIST,
  pinnedSessionIds: EMPTY_LIST,
});

/**
 * 空的 Chat store 快照。
 *
 * `useChat((s) => s.order)` / `useChat((s) => s.legacy.nodes)` /
 * `useChat((s) => s.nodes)` 三个读法同时存在（chat 包 3 条错误）。空会话就是
 * "没有一条消息"：`order` 为空、`legacy.nodes` 为空、`nodes` 为空表。
 * 这不是假数据 —— 一条消息都没有的会话本来就长这样。
 */
const EMPTY_CHAT_STORE = Object.freeze({
  order: EMPTY_LIST,
  nodes: Object.freeze({}),
  legacy: Object.freeze({ nodes: EMPTY_LIST }),
  navigation: Object.freeze({ items: () => EMPTY_LIST }),
  blank: true,
});

/**
 * 用户消息内容的空态。
 *
 * `UserContent({ content })` 第一句
 * `const { text, attachments, extraBlocks, referenceLabels = [] } = content`，
 * 然后 `attachments.length` / `extraBlocks.length`。空消息 = 空串 + 两个空数组，
 * 组件走"没有气泡"的分支（`showBubble = false`）。
 */
const EMPTY_USER_CONTENT = Object.freeze({
  text: '',
  attachments: EMPTY_LIST,
  extraBlocks: EMPTY_LIST,
  referenceLabels: EMPTY_LIST,
});

/**
 * 设置面板的动作面（`SettingsRoot` 的 `const { close, openSection } = actions`）。
 */
const SETTINGS_ACTIONS = Object.freeze({
  close: noop,
  openSection: noop,
  openSettings: noop,
  setSection: noop,
  requestOnboarding: noop,
});

/**
 * 会话视图的动作面（`DefaultConversationViews`）。
 *
 * 它的 effect 第一句是 `bindDraftPersistence(actions.setDraft)`，第二句
 * `inputActions.persistDraft()` —— 一起把输入草稿接上持久化。没有会话就没有
 * 草稿要存：三个空动作。`bindDraftPersistence` 必须**返回解绑函数**（effect 的
 * 返回值就是它），所以它不是 noop 而是 `() => noop`。
 *
 * 四个会话视图座位（main / main.conversation / conversation.content /
 * conversation.session）共用这一份：它们渲染的是同一个
 * `DefaultConversationViews`，缺哪个座位的动作都炸在同一个 effect 里。
 */
const SESSION_VIEW_ACTIONS = Object.freeze({
  inputActions: Object.freeze({ persistDraft: noop, setDraft: noop, clearDraft: noop }),
  actions: Object.freeze({ setDraft: noop, openView: noop }),
  bindDraftPersistence: () => noop,
});

/**
 * 空文档（`DocumentContent` 的 text 臂，零页、空文本、已读完）。
 *
 * 这是"打开了一个空文件"这一档，不是假内容：`text: ''`、`pages: []`、
 * `eof: true`。正文渲染器（Text / Markdown / Code）都以
 * `content.kind !== 'text' → null` 开头，所以它只会让它们真的画出空文档。
 * 需要 `bytes`（Html）或真实文件地址（Image / Excel）的渲染器见 ENTRY_SKIPS。
 */
const EMPTY_DOCUMENT = Object.freeze({
  kind: 'text',
  text: '',
  pages: EMPTY_LIST,
  eof: true,
});

/**
 * 工作区台账的动作面（`WorkspaceBrowser` / `WorkspaceList`）。
 *
 * 这些是**侧栏持有方**的动作（新建会话、置顶、归档、拖拽排序……）。没有台账
 * 实例时它们是一组空动作 —— 和 MAIN_ACTIONS 同一类：界面结构在，点了不动。
 */
const WORKSPACE_ACTIONS = Object.freeze({
  newSession: noop,
  unarchive: noop,
  archive: noop,
  pin: noop,
  unpin: noop,
  undoArchive: noop,
  showArchived: noop,
  setArchivedFilter: noop,
  setSessionOrder: noop,
  syncSessionOrders: noop,
  setOrderBy: noop,
  setGroupBy: noop,
  setGroupExpanded: noop,
  requestSessionRename: noop,
  retainAccountKeys: noop,
});

/**
 * `sidebar-browser` 这条 entry 的注册 key —— 同时是它 tab 的 id。
 * `dsh-client-ui-sidebar-browser/lib/client.js` 里 `BROWSER_ID` 就是它。
 */
export const BROWSER_PANE_KEY = '@deepseek-ai/dsh-client-ui-sidebar-browser';

/**
 * 面板里"一个浏览器 tab"默认打开哪个地址。
 *
 * 为什么必须有一个地址，而不是留空：`IframePresentation.render()` 在
 * `this.document === undefined` 时**直接 return** —— 没有导航目标就没有任何
 * DOM 被创建，面板只剩工具栏。而这一格要证明的恰恰是"网页视图能挂上去"，
 * 所以给一个 IANA 保留的示例域名（`example.com`，永远可解析、内容微不足道），
 * 语义是"这个浏览器 tab 打开着这一页"，不是伪造用户数据。
 *
 * 它**不绕过开关**：这个地址走到 `serialize` 的 iframe 分支时，`t:'webview'`
 * 仍然要 `webview/policy.mjs` 的 `enabled === true`；关着就是 `frameError:
 * 'zero_webview'` 的占位，原生侧一个 WebView 实例都不会创建。
 */
export const BROWSER_PANE_URL = 'https://example.com';

/** 面板的"停靠身份"。tab 活着，但它所在的 pane 没有被显式指定过。 */
const EMPTY_RIGHT_PANE = Object.freeze({
  id: 'dsh.panel',
  title: '',
  icon: null,
  active: false,
  floating: false,
  actions: Object.freeze({ close: noop, setTitle: noop, reveal: noop }),
});

/**
 * tab 的动作面。
 *
 * `bindCommands` 必须返回**函数**：`BrowserBody` 第一句是
 * `useEffect(() => tab.actions.bindCommands({ refresh }), …)`，返回值就是
 * effect 的清理函数。上游（`dsh-client-ui-sidebar-right/lib/client.js`
 * `hold()` 里的 `tabActions.bindCommands`）返回的是 `release` —— 一个函数。
 * 以前这里返回 `{ dispose }`，React 每次都警告
 * "useEffect must not return anything besides a function"，而命令绑定根本没
 * 生效。同一个返回值两种写法都满足：函数本体 + `.dispose`。
 */
function emptyTabActions() {
  const release = () => {};
  release.dispose = release;
  return Object.freeze({
    bindCommands: () => release,
    openTab: noop,
    openResource: noop,
    close: noop,
    reveal: noop,
    setTitle: noop,
    setParams: noop,
  });
}

const EMPTY_TAB_ACTIONS = emptyTabActions();

/** 一个不会被 abort 的 signal 外形（`addEventListener` 收下但永远不会触发）。 */
const IDLE_SIGNAL = Object.freeze({
  aborted: false,
  reason: undefined,
  addEventListener: noop,
  removeEventListener: noop,
  throwIfAborted: noop,
  onabort: null,
});

/**
 * 这一格 tab 的标题：插件自己在 locale 里声明过的类型名。
 *
 * 键是 `<ns>:type.label`（`sidebar-browser` 的 zh 里是「浏览器」）。多一道
 * "解析成功才算数"的判断，因为 `host/locale.mjs` 的 `t()` 找不到键时**原样返回
 * key**：直接把返回值当标题，缺这个键的插件会把 `sidebarBrowser:type.label`
 * 印在面板头上 —— tab 没有标题是合法状态，泄漏内部标识不是。
 *
 * @param {string} ns 插件注册 locale 时用的命名空间（`entry.meta.locale`）
 * @returns {string} 标题；解析不出来时为空串
 */
function paneTitle(ns) {
  if (!ns) return '';
  const key = `${ns}:type.label`;
  const value = translate(key);
  return typeof value === 'string' && value !== key ? value : '';
}

/**
 * 右侧面板一格 tab 的宿主数据（`sidebar.right.pane.tab` / `…title`）。
 *
 * 上游渲染这两格时给的是"持有方真的打开了一个 tab"这件事的全部字段。构建期
 * 没有持有方，唯一诚实的版本是"这条 entry 注册的那个 tab 确实开着"：
 *   * `id` = entry 的注册 key（keyed 插槽的分发键，见 BROWSER_PANE_KEY）；
 *   * `title` = 插件自己在 locale 里声明的名字（见 `paneTitle`）；
 *   * `navigation.params` = 这个 tab 被打开时带的参数；浏览器 tab 带 `url`，
 *     其余 entry 是空参数。
 *
 * @param {object|null} entry 插槽条目
 * @returns {object} props
 */
function rightPaneTabDefaults(entry) {
  const key = typeof entry?.meta?.key === 'string' ? entry.meta.key : '';
  const ns = typeof entry?.meta?.locale === 'string' ? entry.meta.locale : '';
  const title = paneTitle(ns);
  const params = key === BROWSER_PANE_KEY ? Object.freeze({ url: BROWSER_PANE_URL }) : EMPTY;
  const navigation = Object.freeze({ address: '', params });
  const tab = Object.freeze({
    id: key,
    title,
    icon: null,
    navigation,
    tab: Object.freeze({ id: key, title, navigation }),
    actions: EMPTY_TAB_ACTIONS,
    signal: IDLE_SIGNAL,
  });
  // `address` / `tab.navigation.address` 保持空串：浏览器 tab 的地址栏是**插件
  // 自己的 UI 状态**（`useBrowserState`），不是持有方给的资源地址。
  return Object.freeze({
    address: '',
    params,
    resource: EMPTY,
    tab: Object.freeze({ id: key, title, navigation }),
    // `BrowserBody` 解构的 `useTabInfo` 来自 props；覆盖掉全局空态那一份。
    useTabInfo: () => ({ tab, panel: EMPTY_RIGHT_PANE }),
  });
}

/**
 * 插槽持有方字段的空态表。
 *
 * key = 插槽名，value = 该插槽条目缺省 props（也可以是 `(entry) => props`，
 * 用于"这一条 entry 才知道"的字段，例如 keyed 插槽的分发键）。**只放空态**，
 * 不放业务内容。
 */
export const SLOT_PROP_DEFAULTS = Object.freeze({
  // 主面板：布局持有，动作面见 MAIN_ACTIONS。`workspaces` 是会话页面的工作区
  // 台账（`ConversationContent` 第一句 `workspaces.items.find`）。
  //
  // `actions` 同时被两拨人用：布局要 `setView` / `setTab` / `close`（plugin-manager
  // 的 `PluginManagerPage`），会话视图要 `setDraft` / `openView`（草稿持久化）。
  // 所以 main 的动作面是两边的并集 —— 少任何一个都会在某一侧炸掉。
  main: Object.freeze({
    workspaces: EMPTY_WORKSPACES,
    ...SESSION_VIEW_ACTIONS,
    actions: Object.freeze({ ...MAIN_ACTIONS, setDraft: noop, openView: noop }),
  }),
  'main.conversation': Object.freeze({ workspaces: EMPTY_WORKSPACES, ...SESSION_VIEW_ACTIONS }),
  'conversation.content': Object.freeze({ workspaces: EMPTY_WORKSPACES, ...SESSION_VIEW_ACTIONS }),
  // 图廊：`MessageImagesContent({ images })` 里 `images.length`。
  'conversation.images.content': Object.freeze({ images: Object.freeze([]) }),
  // 输入区附件栏：`ComposerAttachments({ attachments })` 里 `attachments.map`。
  'conversation.input.attachments': Object.freeze({ attachments: Object.freeze([]) }),
  // 消息气泡里的图片位：`MessageImages({ images })` 只透传给 factory 出口。
  'conversation.chat.message.images': Object.freeze({ images: Object.freeze([]) }),
  'conversation.chat.user.images': Object.freeze({ images: Object.freeze([]) }),
  'conversation.trajectory.images': Object.freeze({ images: Object.freeze([]) }),
  'tool.call.images': Object.freeze({ images: Object.freeze([]) }),

  // 工具行。owner props 按契约 `ToolCallOwnerProps` 给全 —— 这一条是
  // **per-entry** 的函数，因为 `toolName` 就是这条 entry 的注册 key。
  //
  // 第 16 轮之前这里只有 `node` / `block` / `data` 三件，`toolName` 缺了。而
  // `DetailsRow` 第二句就是 `detailIcon(toolName)`，里面第一行
  // `toolName.startsWith("schedule_")` —— 40 条错误里 39 条是同一个
  // "Cannot read properties of undefined (reading 'startsWith')"，全都指这一处。
  //
  // `toolName` 不是编的数据：keyed 插槽的 `key` 就是 wire 工具名（上游注释
  // "Register with `key: '<tool name>'`; a typo never renders"），宿主正是用它
  // 把这次渲染分发到这一条 entry。把分发键还给组件，等于告诉它"你是被哪个工具名
  // 选中的" —— 这本来就是宿主知道的事。
  'tool.call.toolview': (entry) => Object.freeze({
    node: EMPTY_TOOL_NODE,
    block: EMPTY_TOOL_BLOCK,
    data: EMPTY,
    // 状态机第一档：没有这次调用。
    phase: 'preparing',
    toolName: typeof entry?.meta?.key === 'string' ? entry.meta.key : '',
    callId: '',
    cwd: '',
    home: '',
    openFile: noop,
    // `MessageImageLoader` 的签名是 `(source) => Promise<string>`：没有调用就没有
    // 可加载的图，回 null 是一个"没有结果"的完成，而不是挂起的 Promise。
    loadImage: () => Promise.resolve(null),
    inspect: undefined,
  }),

  // 轮次尾部：`selectDeliverables(props)` 读 `props.turn.data.get("deliverables")`
  // —— `turn.data` 是 `Map`（`deliverables` 包 1250 行、`schedule` 包同款）。
  // 给空对象会在 `.get` 上抛 "not a function"；给 `new Map()` 才是"这一轮没有
  // 记录任何交付物"这个真实状态。
  'conversation.chat.turnTail': Object.freeze({ turn: Object.freeze({ data: new Map() }), data: EMPTY }),

  // 文件树：`for (const e of entries)`（"entries is not iterable"）。
  'sidebar.files.tree': Object.freeze({ entries: Object.freeze([]) }),

  // 问答卡片：`pending.questions`（空 = 没有问题要问）。
  // 注意是 `pending.questions` 而不是 `questions`：`dsh-client-ui-user-questions`
  // 的 `QuestionFlow({ pending })` 第一句就是 `pending.questions`，只给顶层
  // `questions` 修不了它（上一轮就是这么改错的）。
  'conversation.composer': Object.freeze({ pending: EMPTY_PENDING, questions: EMPTY_LIST }),

  // 聊天主体的条目列表：`ChatFlow` 第一句就是 `entries.map((entry) => ...)`。
  // 空列表 = 这条会话一条消息都没有（`pendingInputs` 同理：没有待提交的输入）。
  'conversation.chat.flow': Object.freeze({
    entries: EMPTY_LIST, pendingInputs: EMPTY_LIST, lastInputTurn: undefined,
  }),

  // 用户消息内容：`UserContent({ content })` 解构 `{ text, attachments, ... }`。
  'conversation.chat.user.content': Object.freeze({ content: EMPTY_USER_CONTENT }),

  // 会话视图（`DefaultConversationViews`）：`session.blank && phase === 'blank'`
  // 时它 `return null` —— 那正是"新建的空会话"这一档。
  //
  // `inputActions` / `actions` / `bindDraftPersistence` 是这个视图的**动作面**：
  // effect 里 `bindDraftPersistence(actions.setDraft)` + `inputActions.persistDraft()`
  // 一起把输入草稿接上持久化。没有会话就没有草稿要存 —— 三个空动作
  // （`bindDraftPersistence` 必须返回一个解绑函数，effect 的返回值就是它）。
  'conversation.session': Object.freeze({
    session: EMPTY_SESSION,
    conversation: EMPTY_CONVERSATION,
    inputActions: Object.freeze({ persistDraft: noop, setDraft: noop, clearDraft: noop }),
    actions: Object.freeze({ setDraft: noop, openView: noop }),
    bindDraftPersistence: () => noop,
  }),

  // 会话视图条目（chat 的 `ChatView`）：`chatScroll` 是这条会话的滚动记忆，
  // 只有两个方法 `read()` / `save(position)`。空态是"没有记住任何位置"
  // —— `read() === null` 在上游的含义正是"跟随底部"。
  'conversation.view': Object.freeze({
    chatScroll: Object.freeze({ read: () => null, save: noop }),
    ...SESSION_VIEW_ACTIONS,
  }),

  // 侧栏工作区列表：`WorkspaceList` 读 `workspaces`（空 = 还没有工作区），
  // `WorkspaceBrowser` 从 `actions` 取台账动作（见下面 WORKSPACE_ACTIONS）。
  'sidebar.workspaces': Object.freeze({ workspaces: EMPTY_LIST, actions: WORKSPACE_ACTIONS }),
  'conversation.hero.workspace': Object.freeze({ workspaces: EMPTY_LIST }),

  // 右键菜单内容：`target.kind !== 'session' / 'tab'` 时组件自己 `return null`。
  // 没有右键目标时 `kind` 是 null —— 这不是编一个菜单类型，而是"没有类型"。
  'contextMenu.content': Object.freeze({
    target: Object.freeze({ kind: null, value: null }), dismiss: noop,
  }),
  // 菜单项图标：`ContextMenuApplicationIcon({ icon })` 读 `icon.src`，
  // 没有图标就是空串 → 它走自己的原生 glyph 分支。
  'contextMenu.icon': Object.freeze({ icon: Object.freeze({ src: '' }) }),

  // 会话头部的视图动作：`entries.map(...)`（没有折叠的视图条目）。
  'conversation.session.header.views.actions': Object.freeze({ entries: EMPTY_LIST }),

  // 计划审阅动作：`record.callId`；另加 `PlanReviewOpen` 的自动打开器 —— 没有
  // 待审阅计划时 `review.callId === undefined`，组件用 `review:${requestKey}`
  // 的临时身份，只在拿到真实计划时才打开侧栏（`openReview` 是空动作）。
  'conversation.plan-review.actions': Object.freeze({
    callId: null,
    record: EMPTY,
    review: Object.freeze({ callId: undefined }),
    requestKey: '',
    openReview: noop,
    actions: Object.freeze({ markOpened: noop }),
    target: Object.freeze({ session: Object.freeze({ kind: 'unresolved' }), callId: '' }),
  }),

  // 设置面板外壳（`SettingsRoot`）：`const { close, openSection } = actions`。
  'sidebar.settings': Object.freeze({
    actions: SETTINGS_ACTIONS, wide: false, reconnect: noop, openDesktopUpdate: noop,
  }),

  // 右侧面板 tab：`tab.tab.navigation.address`（plan 的预览页）、
  // `pane.params`、`resource.id`。地址给空串：那是一个**合法但没有目标**的
  // 地址，`startsWith` / 正则都能跑，不会像 null 那样抛。
  //
  // ── 为什么改成 per-entry 函数（第 20 轮）──────────────────────────────────
  // `useTabInfo()` 返回的 tab 以前是宿主表里一条**全局**空态（`id: 'dsh.tab'`）。
  // 但 tab id 不是随便一个身份：`sidebar-browser` 拿它当 store 的分区键
  // （`state.byTab[tab.id]`）、当控制器表的键（`controllers.get(tabId)`）、
  // 还当 `useBrowserState(tabId)` 的 key。给一个与 entry 无关的常量，等于让
  // "哪个 tab 在用这个面板"这件事永远答不上来 —— 面板能画出工具栏，但读不到
  // 任何状态，也没有可挂载的控制器。
  //
  // 面板里**唯一**诚实的 tab id 就是这条 entry 的注册 key（上游
  // `sidebar.right.pane.tab` 的 keyed 插槽正是按它分发）。标题取插件自己的
  // locale 默认值（`<ns>:type.label`，中文是"浏览器"）—— 那是插件对"我是谁"
  // 的声明，不是我们编的文案。
  'sidebar.right.pane.tab': rightPaneTabDefaults,
  'sidebar.right.pane.tab.title': rightPaneTabDefaults,

  // 文档正文渲染器（`sidebar.right.tab.document` 及它的 action / pdf 三个座位）。
  //
  // `content` 是持有方给的 `DocumentContent`（联合体，见
  // `document/contract.d.ts`）：`kind: 'text' | 'bytes' | 'renderer'`。
  // 空态用 **text 臂的空文档**：`text: ''` / `pages: []` / `eof: true`。
  // 依据与边界：
  //   * TextBody / MarkdownBody / CodeBody 都以 `content.kind !== 'text' → null`
  //     开头，空 text 臂让它们真的渲染出"一个空文档"（有结构、没有字）；
  //   * HtmlBody 要 `bytes`、ImageBody/ExcelBody 要真实文件地址 —— 那些 entry
  //     在 `ENTRY_SKIPS` 里跳过，而不是喂一个假地址；
  //   * 不伪造任何正文：`text` 是空串，`pages` 是空数组。
  'sidebar.right.tab.document': Object.freeze({
    resourceAddress: '',
    content: EMPTY_DOCUMENT,
    wrap: false,
    scrollportRef: noop,
    addResource: noop,
    setResources: noop,
  }),
  'sidebar.right.tab.document.action': Object.freeze({ content: EMPTY_DOCUMENT }),
  'sidebar.right.tab.document.office.pdf': Object.freeze({ content: EMPTY_DOCUMENT }),

  // 文件导航器（`sidebar-files` 的 `FileNavigator`）：`page`/`attach`/`placeBeside`
  // /`hold`/`toggle`/`scrolled`/`bodyDrawn`/`currentDrawn`/`navigatorDrawn` 都是
  // **面板持有方**传进来的绘制位置与回调（pane 的 factory props）。没有面板实例
  // 时它们是一组空动作：点了不动，但结构完整。
  'sidebar.files.navigator': Object.freeze({
    page: false,
    attach: noop,
    placeBeside: noop,
    hold: noop,
    toggle: noop,
    scrolled: noop,
    bodyDrawn: noop,
    currentDrawn: noop,
    navigatorDrawn: noop,
  }),

  // 设置页行与引导：`entry.value` / `snapshot.status`。
  'settings.general.item': Object.freeze({ value: null, entry: EMPTY }),
  'settings.onboarding': Object.freeze({ status: 'idle', providers: Object.freeze([]) }),

  // 会话日志行 / 通知条 / 输入浮层 / 会话头动作。
  // `catalog` 是快捷键速查表（`shortcuts` 的 `ShortcutReference` 第一句
  // `catalog.map`）：这台设备没有注册任何快捷键，空表是真实答案。
  'shell.overlay': Object.freeze({ notice: null, catalog: EMPTY_LIST }),
  // 输入浮层：commands 的 `PopupSelectView` 读 `popup.state`。`inject` 拿不到
  // session scope 时不出来，所以这里给一个"没有弹层"的空态。
  'conversation.input.overlay': Object.freeze({ popup: EMPTY, state: EMPTY }),
  'conversation.session.header.actions': Object.freeze({ activeTargets: Object.freeze([]) }),
  // 消息节点：五类节点渲染器（chat / goal / workflow-run / reference /
  // secret-mask）都直接 `node.data.xxx`。空态是一颗**没有内容**的节点，
  // 不是"没有节点" —— 后者会让整棵子树抛 TypeError（见 EMPTY_CHAT_NODE）。
  'conversation.chat.node': Object.freeze({ node: EMPTY_CHAT_NODE, data: EMPTY }),
  // 用户消息的**行内**节点：`PlainUserText({ node })` 读 `node.data.display`、
  // `SessionReference` 读 `node.data.label`。`raw` 是它的原始拼写。
  'conversation.user.text.node': Object.freeze({ node: EMPTY_USER_TEXT_NODE, raw: '' }),

  // 侧栏里嵌入的对话面板（subagent）：组件读 `useSession()` 的快照字段
  // （`.blank` / `.running` / `.openState`），不是从 props 读。空态 = 空白会话。
  'sidebar.chat.conversation': Object.freeze({ useSession: hookOfSnapshot(EMPTY_SESSION) }),

  // 目录选择流的两个座位（`directory-picker-browse` 的对话框 /
  // `directory-picker-native` 的无界面占用者）。持有方传的是"这次打开了吗 +
  // 事件三条"，空态就是"没打开、没人等你"。
  //
  // `open` 必须**显式给 false**：`ACTION_NAMES` 里有个通用的 `open: noop`，
  // 那是个**真值函数** —— native 流会把它当"已打开"，立刻 `pick()`，然后
  // `onError` 缺失当场抛（`outcome.current.onError is not a function`）。
  // 布尔型的 `open` 和动作型的 `open` 同名，只能在插槽这一层分清。
  'conversation.hero.workspace.directoryFlow': Object.freeze({
    open: false, busy: false, onPicked: noop, onCancel: noop, onError: noop,
  }),
  'sidebar.workspaces.directoryFlow': Object.freeze({
    open: false, busy: false, onPicked: noop, onCancel: noop, onError: noop,
  }),
});

/**
 * 一条 entry 的 `inject()` 结果，`hooks` / `keyedHooks` 已绑成 hook 名。
 *
 * @param {object} entry 插槽条目（`{ name, meta, Component }`）
 * @param {string|undefined} binding 这一次渲染的绑定键（会话 / tab id）
 * @param {object|null} actions 插槽**持有方**给这一格的动作面
 * @returns {object} 要并进子组件 props 的字段；没有 inject 或抛错就是 `{}`
 */
export function runInject(entry, binding, actions) {
  const inject = entry?.meta?.inject;
  if (typeof inject !== 'function') return EMPTY;
  let face;
  try {
    // 上游（`dsh-client-ui-renderer` 的 `standardKit`）传 `(bindingKey, actions)`：
    //   * `bindingKey` 是这一次渲染的绑定键（会话 / tab id）；
    //   * `actions` 是 **entry 自己声明的 store 的写动作表**（`store.actions`），
    //     不是"这一格的生命周期动作"。第 19 轮之前这里给的是
    //     `EMPTY_OCCURRENCE_ACTIONS`，后果分两层：
    //       1. `sidebar-documentpreview` 的 office 正文在 inject 里闭包了
    //          `actions.forget`，一个参都不给就是 "Cannot read properties of
    //          undefined (reading 'forget')"（当年就是为这条加的兜底）；
    //       2. 更硬的一层：`sidebar-browser` 的 `BrowserController` 把它当**持久化
    //          写入器**（`this.actions.replace(tabId, state)`），空动作面上第一句
    //          就抛 "this.actions.replace is not a function"，整个浏览器面板空。
    // 现在两件事一起满足：真实 store 动作优先，缺哪个字段再退回空动作
    // （"这一格没有可释放的资源"）。
    face = inject(binding, actions ?? EMPTY_OCCURRENCE_ACTIONS);
  } catch {
    // 插件的 inject 抛错是它自己的问题（依赖了没有的服务），不该连带整条
    // entry 不渲染：把错误留给上层 props 的缺省值兜底。
    return EMPTY;
  }
  if (!face || typeof face !== 'object') return EMPTY;
  const { hooks, keyedHooks, ...rest } = face;

  // 兜底代理（缺服务时的不透明假值）不并进去：它会让 `x.find is not a function`
  // 取代宿主的空态。这是实测换来的规则，见 LAX_MARK 注释。
  for (const [key, value] of Object.entries(rest)) {
    if (isLax(value)) delete rest[key];
  }

  for (const [name, source] of Object.entries(hooks ?? {})) {
    const hook = sourceHook(source);
    // `null` = 这个源不可用（见 sourceHook 注释）。这时**保留**宿主 props 上
    // 已有的同名 hook，而不是拿一个坏值把它盖掉。
    if (hook) rest[hookName(name)] = hook;
  }
  for (const [name, keyed] of Object.entries(keyedHooks ?? {})) {
    const hook = keyedSourceHook(keyed);
    if (hook) rest[hookName(name)] = hook;
  }
  return rest;
}

/** `changesDiff` → `useChangesDiff`（上游 `standardHookPropName`）。 */
export function hookName(name) {
  const s = String(name ?? '');
  if (!s) return 'use';
  return `use${s.charAt(0).toUpperCase()}${s.slice(1)}`;
}

/** 读一个可观察源的当前值。`getSnapshot` 优先，其次 `value`，最后原样返回。 */
function snapshotOf(source) {
  if (!source || typeof source !== 'object') return source ?? null;
  try {
    if (typeof source.getSnapshot === 'function') return source.getSnapshot();
    if ('value' in source) return source.value;
  } catch {
    return null;
  }
  return source;
}

/**
 * `hooks: { x: source }` → `useX(selector?)`；源不可用或快照为空时返回 null。
 *
 * ── 两道闸，都是实测换来的 ──────────────────────────────────────────────────
 * 1) **必须像可观察源**（有 getSnapshot / subscribe）。插件的 `inject` 常常写
 *    `hooks: { shortcuts: ctx.shortcuts.state }`，而缺服务时那是个 laxService
 *    代理（调用返回 Promise）。绑上去的结果是 sidebar 的
 *    `useShortcuts((rows) => rows.find(...))` 收到 Promise，6351 B 掉到 75 B。
 * 2) **快照不能是 null/undefined**。settings-plugins 的
 *    `useTabs((value) => value)` 拿到 null 就把 766 B 的插件页变成 44 B
 *    （`rows.find` of null）。宿主的 `[]` 是更好的空态 —— 空列表能 `.find`，
 *    null 不能。所以快照为空时**不覆盖**。
 */
function sourceHook(source) {
  const real = resolveSource(source);
  if (!real) return null;
  const seed = snapshotOf(real);
  if (seed === null || seed === undefined) return null;
  return (selector) => {
    const value = snapshotOf(real);
    return typeof selector === 'function' ? selector(value) : value;
  };
}

/** 取一次源的快照持有者；不像可观察源就返回 null。 */
function resolveSource(source) {
  if (!source) return null;
  try {
    if (typeof source === 'function') {
      const out = source();
      return isObservable(out) ? out : null;
    }
    return isObservable(source) ? source : null;
  } catch {
    return null;
  }
}

/** 有 `getSnapshot` 或有 `subscribe`，才算一个能读快照的源。 */
function isObservable(value) {
  if (!value || typeof value !== 'object') return false;
  return typeof value.getSnapshot === 'function' || typeof value.subscribe === 'function';
}

/**
 * `keyedHooks: { x: keyFn }` → `useX(key, selector?)`。
 *
 * 上游是 `source(key)` 拿到一个 per-key 源再取快照。**没有该 key 的源时返回
 * `undefined`，不是 `null`** —— 这一条是实测换来的：
 * `dsh-client-ui-sidebar-browser` 的 `BrowserBody` 写的是
 *   `const state = useBrowserState(tab.id);
 *    const restoreTarget = state === void 0 ? currentBrowserTarget(...) : state.restoreTarget;`
 * 即它把 `undefined` 当作"这个 tab 还没有控制器"，而 `null.restoreTarget`
 * 直接抛 TypeError（"Cannot read properties of null"）。`undefined` 同时满足
 * `=== void 0`、`??`、`?.` 三种写法，`null` 只满足后两种。
 *
 * 源不可用（keyFn 抛错、返回值不像可观察源）同理返回 undefined。
 */
function keyedSourceHook(keyed) {
  if (typeof keyed !== 'function') return null;
  return (key, selector) => {
    let value;
    try {
      if (key !== undefined) {
        const out = keyed(key);
        value = isObservable(out) ? snapshotOf(out) : undefined;
      }
    } catch {
      value = undefined;
    }
    return typeof selector === 'function' ? selector(value) : value;
  };
}

/**
 * 注册时随 entry 一起声明的 `store` → `useStore(selector?)`。
 *
 * `ctx.slots.register({ name, store, ... }, Component)` 是上游渲染器绑定"这一格
 * 该读哪个 store"的方式（`context-menu` / `layout` / `sidebar-browser` 三个包
 * 都在用）。**这一条漏了整整两个插件**：`context-menu` 的 `MenuOverlay` 第一句
 * `const { target, point, items } = useStore((s) => s)`，`layout` 的 `AppFrame`
 * 第一句 `useStore((state) => state.layoutInfo)` —— 宿主 props 上的 `useStore`
 * 返回 undefined，解构/取字段当场抛 TypeError，两棵子树全空。
 *
 * `store` 的形状是 `defineStore()` 的句柄（`{ spec, create }`），`create()`
 * 返回带 `getSnapshot` / `subscribe` 的实例。**实例只建一次**：插件的 store 用
 * `useSyncExternalStore` 比较快照引用，每次调用都 `create()` 会让它无限重渲染。
 *
 * `create()` 抛错（初始值里读了没有的能力，例如 `window.innerWidth`）→ 返回
 * undefined，让宿主的空态继续生效，而不是让整条 entry 崩掉。
 *
 * @param {object|null} store entry 上声明的 store 句柄
 * @returns {((selector?: Function) => any)|null}
 */
export function storeHook(store) {
  return storeFace(store).hook;
}

/**
 * 一条 entry 的 store **实例面**：`useStore` 与 `inject` 的 `actions` 都来自
 * 这里，且必须是**同一个**实例。
 *
 * ── 为什么必须同一份 ────────────────────────────────────────────────────────
 * 上游 `standardKit` 里 `actions = store.actions`，然后 `inject(binding, actions)`；
 * sidebar-browser 的 `BrowserController` 把它当**持久化写入器**用
 * （`this.actions.replace(tabId, state)`），而同一份 byTab 又被 `useStore` 读。
 * 两个实例就是两块互不相干的内存：写入进 A、界面读 B，浏览器永远显示空。
 *
 * @param {object|null} store entry 上声明的 store 句柄
 * @returns {{hook: ((selector?: Function) => any)|null, actions: object|null}}
 */
export function storeFace(store) {
  if (!store || typeof store !== 'object' || typeof store.create !== 'function') {
    return { hook: null, actions: null };
  }
  let instance = null;
  let failed = false;
  const instanceOf = () => {
    if (instance !== null || failed) return instance;
    try {
      instance = store.create();
    } catch {
      failed = true;
      instance = null;
    }
    return instance;
  };
  const hook = (selector) => {
    const inst = instanceOf();
    if (!inst || typeof inst.getSnapshot !== 'function') return undefined;
    let snapshot;
    try {
      snapshot = inst.getSnapshot();
    } catch {
      return undefined;
    }
    if (typeof selector !== 'function') return snapshot;
    try {
      return selector(snapshot);
    } catch {
      return undefined;
    }
  };
  return {
    hook,
    /**
     * 动作表**懒取**：`inject` 可能在实例建起来之前被调用，而那时取到的
     * undefined 会被插件闭包住（sidebar-browser 的 `controllers` 就是这么把
     * 一个空动作面记一辈子的）。这里的代理保证第一次真正写入时才落实例。
     */
    actions: {
      replace: (...args) => instanceOf()?.actions?.replace?.(...args),
      forget: (...args) => instanceOf()?.actions?.forget?.(...args),
      ...Object.fromEntries(Object.keys(store.spec?.actions ?? {}).map((key) => [
        key,
        (...args) => instanceOf()?.actions?.[key]?.(...args),
      ])),
    },
  };
}

/**
 * `renderFactorySlot(name, props?, options?)` —— factory 插槽的出口。
 *
 * 上游返回一个 ReactNode（`FactoryOutlet`）；我们的插槽表是平坦的静态快照，
 * 所以退化成"把该插槽的条目渲染出来"，返回值形状对 React 一样合法。
 * 名字不存在 → null（组件里 `?? null` / `&&` 都靠这个）。
 *
 * @param {(name: string, extra?: object, opts?: object) => any} renderSlot
 * @returns {(name: string, props?: object, options?: object) => any}
 */
export function createRenderFactorySlot(renderSlot) {
  if (typeof renderSlot !== 'function') return () => null;
  return (name, props = {}, options = {}) => renderSlot(name, props, options);
}

/**
 * 需要**真实业务数据**才能有意义、本轮不补的插槽。
 *
 * 这些不是"忘了补"，是补不了：空态会渲染成一张空白卡，与其假装有内容，
 * 不如在报告里列成下一轮的输入。
 */
export const NEEDS_OWNER_DATA = Object.freeze([
  'conversation.chat.turnTail',      // 需要轮次的 data.artifacts（文件清单）
  'tool.call.toolview',              // 需要真实工具调用的 node/data
  'sidebar.files.tree',              // 需要工作区文件列表
  'conversation.session.header.actions', // 需要当前会话的运行态
  'settings.onboarding',             // 需要 provider 配置快照
]);

/**
 * **不渲染**的条目：`${slot}|${key}` → 原因。
 *
 * 这是第 17 轮清渲染错误时唯一允许的"跳过"通道，判据很严：
 * 上游组件对这个输入**没有空态分支** —— 要么显式 `throw`（TurnProcessNodeView
 * 就是 `if (turnProcess === void 0) throw`），要么它的第一句就是读一个
 * 只有真实数据才有的字段（`tab.contentId` 必须是已打开的会话文件地址、
 * `node.outcome` 必须来自一次真实的压缩命令、`data.current` 必须来自一条
 * 真实的模型重试链）。
 *
 * 为什么不塞一个假值：假地址会让预览页去读一个不存在的文件（空白 + 报错），
 * 假的重试链会画出"正在重试第 0 次"的界面 —— 那比不渲染更糟。跳过等于
 * "这一格这次没有东西可显示"，与上游在没有对应数据时根本不调 renderSlot 一致。
 *
 * 每条都必须是 `owner-data`（要持有方的真实数据）或 `platform`（本机做不到）。
 */
export const ENTRY_SKIPS = Object.freeze({
  // 压缩命令节点：`CompactionCommandCard` 读 `node.outcome`（一次真实压缩的
  // 生命周期记录）。没有压缩就没有这张卡。
  'conversation.chat.node|manual-compaction':
    'owner-data: 需要一次真实压缩命令的 node.outcome',
  // 模型重试节点：`RetryNodeView` 读 `node.data.current.retryState` —— 重试链
  // 的当前节点是持有方给的，没有重试就没有链。
  'conversation.chat.node|model-retry':
    'owner-data: 需要一条真实模型重试链（data.current.retryState）',
  // Turn 过程节点：组件对 undefined 是**显式 throw**
  // （"turn-process node requires Turn process owner state"），上游只在这个
  // 位置真的被渲染时才注入 turnProcess。
  'conversation.chat.node|turn-process':
    'owner-data: 需要 Turn 过程状态（turnProcess 由持有方注入）',
  // 右侧面板的 tab 外壳：所有正文渲染器都从 `useTabInfo().tab.contentId`
  // 取"这个 tab 打开的文件地址"，没有 tab 就没有地址（`hostFileOf` 直接抛）。
  'sidebar.right.pane.tab|@deepseek-ai/dsh-client-ui-sidebar-documentpreview':
    'owner-data: 需要已打开的会话文件地址（tab.contentId）',
  'sidebar.right.pane.tab|@deepseek-ai/dsh-client-ui-deliverables':
    'owner-data: 需要已打开的会话文件地址（tab.contentId）',
  // sidebar-browser **不在**这张表里（第 20 轮）：它缺的两样都能合法给出 ——
  // tab 身份（entry key + 插件 locale 的类型名，见 `rightPaneTabDefaults`）与
  // 真实挂载点（结构桥把 `createElement('iframe')` + `append` 落回 IR 树，见
  // dom-bridge.mjs）。开关关着时序列化仍然只出占位，所以删掉这一条不代表
  // 放宽了零 WebView。
  // 正文渲染器里**只认** bytes / 真实文件地址的那三个：给 text 臂它们会
  // `return null`（Html 要 bytes）或直接抛（Image/Excel 走 hostFileOf）。
  'sidebar.right.tab.document|@deepseek-ai/dsh-client-ui-sidebar-documentpreview/image':
    'owner-data: 需要已打开的文件地址（图片正文走 hostFileOf）',
  'sidebar.right.tab.document|@deepseek-ai/dsh-client-ui-sidebar-documentpreview/excel':
    'owner-data: 需要已打开的文件地址（表格正文走 hostFileOf）',
  'sidebar.right.tab.document|@deepseek-ai/dsh-client-ui-sidebar-documentpreview/code':
    'owner-data: 需要已打开的文件地址（CodeBody 用路径判语言）',
  // 插件管理页：`attach()` 把 header 克隆进 body 后**按测量结果**回填
  // `data-plugin-header-part`（`part.element.dataset.pluginHeaderPart`）。它要的是
  // 真实布局回流算出来的自然高度/紧凑高度，本机渲染器不做回流 —— 这是
  // PLATFORM_NEEDS 里已登记的那一条，不是宿主漏字段。
  'main|plugins':
    'platform: 需要真实 DOM 测量（header-scroll 的 cloneNode + 布局回流算高度）',
});

/** 这条 entry 该不该跳过；跳过则返回原因，否则 null。 */
export function skipReasonOf(name, entry) {
  const key = entry?.meta?.key ?? null;
  if (typeof key !== 'string' || key === '') return null;
  return ENTRY_SKIPS[`${name}|${key}`] ?? null;
}

export default {
  SLOT_PROP_DEFAULTS, NEEDS_OWNER_DATA, ENTRY_SKIPS, skipReasonOf,
  runInject, hookName, createRenderFactorySlot,
};
