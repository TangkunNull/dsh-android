// `ctx.uiConversation` 的注册面：events / views / groups / userText / interactions。
//
// ── 为什么需要它 ────────────────────────────────────────────────────────────
// 上游 `dsh-client-ui-conversation` 在 apply() 里 `new UiConversation(ctx, sessions)`，
// 那个对象提供五个**注册表**。插件把"我认识这类事件""我要画这个目标""这条文本
// 规则归我"登记进去，聊天流才有节点可渲染：
//
//   ctx.uiConversation.views.register(chatViewDefinition)     // chat / trajectory
//   ctx.uiConversation.events.register(goalCommandInputDefinition) // goal / chat
//   ctx.uiConversation.userText.register(rule)                // reference / secret-mask / skill / goal
//
// 我们之前只给了一个 `{ messages, send, subscribe, events }` 的空壳，于是这 6 个包
// 的 apply 在**第一句**就抛 `Cannot read properties of undefined (reading 'register')`
// —— 插槽数 0，扫描里是一行 "no-slots"。
//
// ── 契约（读自上游 lib/types/client/conversation/*.d.ts）─────────────────────
//   register(definition) -> () => void       幂等 disposer
//   registerFallback(definition) -> () => void   仅 events 有
//   entries() -> readonly Definition[]       注册顺序、引用稳定
//   subscribe(listener) -> unsubscribe       低频失效通知（不是逐事件）
//
// 每个注册表的 key 不同：views 用 `target`，events 用 `kind`，userText 用 `id`。
// 重复 key 在上游是**抛错**（`... is already registered`），这里保留该行为 ——
// 静默覆盖会让两个插件互相顶掉，而报错至少能看出是谁。
//
// 注意这些是**注册面**，不是数据面：注册成功不等于有内容。聊天流要真的渲染，
// 还需要会话事件（`conversation` 服务）真的往里喂 —— 那是设备上跑起真 Host 之后
// 的事。这里的目标是"别再让 apply 死在第一句"，让插件的插槽真的注册上。
import { notifySubscribers } from './client-store.mjs';

/** 空数组常量：`entries()` 没有条目时返回同一个引用（uSES 按引用比较）。 */
const EMPTY_ENTRIES = Object.freeze([]);

/** 把 definition 归一成一个非空 key；认不出就给一个稳定的序号 key（不抛）。 */
function keyOf(definition, index, fields) {
  for (const f of fields) {
    const v = definition?.[f];
    if (typeof v === 'string' && v.length) return v;
  }
  return `#${index}`;
}

/**
 * 建一个定义注册表。
 *
 * @param {object} [opts]
 * @param {string[]} [opts.keyFields] 取 key 的字段顺序（views: ['target']，events: ['kind']）
 * @param {string} [opts.label] 错误信息里的名字（`uiConversation.views`）
 * @param {boolean} [opts.fallback] 是否支持 registerFallback（只有 events）
 */
export function createDefinitionRegistry({ keyFields = ['id', 'kind', 'target', 'name'], label = 'registry', fallback = false } = {}) {
  /** key -> definition。Map 保留插入顺序，`entries()` 直接复用。 */
  const definitions = new Map();
  const listeners = new Set();
  let fallbackDefinition;
  // 缓存：`entries()` 每次新建数组会让 uSES 无限重渲染（locale.mjs 踩过同一个坑）。
  let cached = EMPTY_ENTRIES;

  const refresh = () => {
    cached = definitions.size === 0 ? EMPTY_ENTRIES : Object.freeze([...definitions.values()]);
    notifySubscribers(listeners, `${label}: invalidate`);
  };

  const insert = (definition) => {
    if (!definition || typeof definition !== 'object') {
      throw new TypeError(`${label}.register: definition must be an object`);
    }
    const key = keyOf(definition, definitions.size, keyFields);
    if (definitions.has(key)) {
      throw new Error(`${label}: definition "${key}" is already registered`);
    }
    definitions.set(key, definition);
    refresh();
    let active = true;
    return function dispose() {
      if (!active) return;               // 幂等：插件常在自己的 disposer 里再调一次
      active = false;
      if (!definitions.delete(key)) return;
      if (fallbackDefinition === definition) fallbackDefinition = undefined;
      refresh();
    };
  };

  const registry = {
    register: insert,
    entries: () => cached,
    /** 引用稳定的快照：`hooks: { x: uiConversation.views }` 的用法要求它像 store。 */
    getSnapshot: () => cached,
    subscribe: (listener) => {
      if (typeof listener !== 'function') return () => {};
      listeners.add(listener);
      return () => { listeners.delete(listener); };
    },
    /** 诊断用：注册了几个、分别是什么 key。 */
    keys: () => [...definitions.keys()],
    size: () => definitions.size,
  };
  if (fallback) {
    registry.registerFallback = (definition) => {
      if (fallbackDefinition !== undefined) {
        throw new Error(`${label}: fallback is already registered`);
      }
      fallbackDefinition = definition;
      refresh();
      let active = true;
      return function dispose() {
        if (!active) return;
        active = false;
        if (fallbackDefinition !== definition) return;
        fallbackDefinition = undefined;
        refresh();
      };
    };
    registry.fallbackEntry = () => fallbackDefinition;
  }
  return registry;
}

/**
 * 文本规则表（`userText`）。
 *
 * 比上面多三个方法，都是上游 `UserTextRegistry` 真有的：
 *   `getSnapshot()`  —— `useUserTextRevision` 靠它判断"规则表变了，重算"
 *   `createEvaluator()` —— 把一次文本过一遍所有规则，返回匹配集合
 *
 * 求值器只做**规则表的调度**（按 order 排序、逐个 `match`），不解释规则本身：
 * 规则是插件给的函数，它们认识自己的语法。
 */
export function createUserTextRegistry({ label = 'uiConversation.userText' } = {}) {
  const base = createDefinitionRegistry({ keyFields: ['id', 'name'], label });
  // 规则按 `order` 升序执行（上游 user-text 规则的 order 是数字，默认 0）。
  const ordered = () => [...base.entries()].sort((a, b) => (a?.order ?? 0) - (b?.order ?? 0));
  return {
    ...base,
    /**
     * 过一遍所有规则。
     *
     * `context.read(name)` 是规则的共享上下文接口；这里给的是**空读取器**：
     * 没有 durable session，就没有可读的既有事实（命令表、引用表都是宿主侧
     * 会话状态）。规则拿到 undefined 会走"没有可引用的东西"分支，那是真实答案。
     */
    createEvaluator: () => (text, from = 0) => {
      const matches = [];
      const context = { read: () => undefined, sessionId: null };
      for (const rule of ordered()) {
        try {
          const hit = rule.match?.(String(text ?? ''), from, context);
          if (hit !== undefined) matches.push({ id: rule.id ?? null, order: rule.order ?? 0, match: hit });
        } catch {
          // 单条规则抛错不该让整段文本不可解析（上游也是逐条隔离）。
        }
      }
      return matches;
    },
  };
}

/**
 * 组装一个 `uiConversation` 服务。
 *
 * 只提供**注册面**与少量只读查询；`binding(sessionId)` 返回 undefined —— 没有
 * 会话绑定就是没有，返回一个空对象会让插件以为绑定存在、去读 `.session`
 * （那才是真正难查的一类空指针）。
 */
export function createUiConversation() {
  const events = createDefinitionRegistry({ keyFields: ['kind', 'id'], label: 'uiConversation.events', fallback: true });
  const views = createDefinitionRegistry({ keyFields: ['target', 'id'], label: 'uiConversation.views' });
  const groups = createDefinitionRegistry({ keyFields: ['id', 'kind'], label: 'uiConversation.groups' });
  const userText = createUserTextRegistry({});
  const interactions = createDefinitionRegistry({ keyFields: ['id', 'kind'], label: 'uiConversation.interactions' });

  const conversation = {
    events,
    views,
    groups,
    userText,
    interactions,
    /** 会话绑定：设备上没有绑定时就是 undefined（不编一个空壳）。 */
    binding: () => undefined,
    /** 图片地址：没有历史图片缓存，取不到就是 undefined。 */
    imageUrl: () => undefined,
    peekImageUrl: () => undefined,
    /** 系统提示词 / 请求体的检视面：需要真实会话日志，构建期没有。 */
    inspectSystemPrompt: () => undefined,
    inspectRequestPrompt: () => undefined,
    /** 诊断：五个注册表各注册了多少条。 */
    stats: () => ({
      events: events.size(), views: views.size(), groups: groups.size(),
      userText: userText.size(), interactions: interactions.size(),
    }),
  };
  return conversation;
}

export default { createDefinitionRegistry, createUserTextRegistry, createUiConversation };
