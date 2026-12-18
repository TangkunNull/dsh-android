// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

/**
 * 「网页视图」内置插件的 cordis 半边。
 *
 * ## 它做什么
 *
 * 两件互不依赖的事，都只有一件：
 *
 *   1. 把能力登记成宿主服务 `webview`：`ctx.provide('webview', {...})`。
 *      宿主侧（工具、面板、将来的浏览器自动化）用它回答"这台设备现在能不能渲染
 *      网页"，而不是各自去猜 / 各自去读 settings.json。
 *   2. 把开关值同步进序列化策略（`policy.mjs` 的 `setWebviewEnabled` 只在测试里
 *      用；运行时序列化自己读文件，因为导出路径**不经过** cordis —— 见下）。
 *
 * ## 为什么序列化不依赖这个插件被 apply
 *
 * 设备的插槽导出走 `host/slot-export.mjs`：`loadPluginAsync()` 逐包加载
 * **装了哪些界面包**，与 cordis 的 profile 树是两条路。`iframe → webview` 的
 * 改写发生在 `ir.mjs` 的 serialize 里，那条链上根本没有 cordis 插件跑过。
 * 所以序列化自己读 `settings.json`（`policy.mjs`），本插件提供的是**面向其他
 * 插件的服务面**，不是那条链的开关。
 *
 * 两者读的是同一个键、同一个文件，所以不会出现"服务说开、渲染说关"。
 *
 * ## 形态
 *
 * `export { name, inject, apply }`，与 `src/phone/plugin.mjs` / 上游工具插件一致。
 * `inject` 为空：这个插件不消费任何服务 —— 它有开关就够，缺了谁的表格它也能活。
 */
import { webviewPolicy, WEBVIEW_SCHEMES, WEBVIEW_SETTINGS_KEY } from './policy.mjs';

/** 插件标识。cordis 用它认人，与 profile 里的 `id` 一致。 */
const name = 'webview';

/** 需要的服务：无。开关是本插件唯一的外部输入，而它来自文件。 */
const inject = [];

/**
 * 能力对象的形状（给其他插件用）。
 *
 * `available` 是**当前是否可用**（等价于开关打开），不是"这台设备支不支持" ——
 * 后者恒为 true（Android 系统 WebView 是系统组件），把两件事挤进一个字段会让
 * 调用方没法区分"用户关了"和"设备不支持"，而这两种情况的处理完全不同。
 */
function createCapability() {
  const snapshot = () => {
    const p = webviewPolicy();
    return {
      available: p.enabled,
      enabled: p.enabled,
      schemes: WEBVIEW_SCHEMES,
      settingsKey: WEBVIEW_SETTINGS_KEY,
      // 只有"显示 + 用户交互"：不回读页面内容、不注入 JS 桥。
      automation: false,
    };
  };
  return {
    /** 当前是否可用。每次现读（用户可能刚在设置页改过）。 */
    get available() { return webviewPolicy().enabled; },
    get enabled() { return webviewPolicy().enabled; },
    /** 允许的 scheme 白名单（只读）。 */
    schemes: WEBVIEW_SCHEMES,
    /** 开关所在的设置键（诊断与"去设置里打开"的引导用）。 */
    settingsKey: WEBVIEW_SETTINGS_KEY,
    /** 这一版不做浏览器自动化：没有 JS 桥、不回读页面内容。 */
    automation: false,
    /** 快照。`useSyncExternalStore` 可以直接订阅它。 */
    snapshot,
    getSnapshot: snapshot,
    /** 设置变化目前没有推送源（文件是唯一真值），订阅返回一个空 disposer。 */
    subscribe: () => ({ dispose() {} }),
  };
}

/**
 * 挂载。
 *
 * `ctx.provide` 而不是 `ctx.set`：`provide` 返回 disposer，插件卸载时能力会
 * 一起摘掉（`set` 不留句柄，卸载后别的插件还能看到一个死对象）。
 */
function apply(ctx) {
  if (!ctx || typeof ctx.provide !== 'function') return undefined;
  return ctx.provide(name, createCapability());
}

export { name, inject, apply, createCapability };
export default { name, inject, apply };
