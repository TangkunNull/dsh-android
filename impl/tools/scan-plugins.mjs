// 覆盖率扫描：60 个已发布插件的「装载 / 有插槽 / 有内容」三个数。
//
// 顺序必须是 warmRealHostModules() → loadPluginAsync() → exportSlots()：
//   * 预热之前，`require("@deepseek-ai/dsh-client-ui-primitives")` 命中的是替身
//     （25 个组件），插件拿到 undefined 组件 → 整棵子树空白；
//   * 预热之后命中真包（98 个符号），这是 brand-official 从 168 字节的空盒子
//     变成 18.5 KB 鲸鱼 logo 的那一步。
// 少了第一步，量到的数字属于另一个世界 —— 上一轮的 52/26/3 就是这么来的。
//
// 用法：
//   node tools/scan-plugins.mjs                 # 表格
//   node tools/scan-plugins.mjs --json          # 机器可读
//   node tools/scan-plugins.mjs --min-bytes=400 # 改「有内容」的判定线
//   node tools/scan-plugins.mjs --only=theme    # 只看名字含 theme 的
//   node tools/scan-plugins.mjs --errors        # 逐条渲染错误（按包聚合）
//   node tools/scan-plugins.mjs --errors --json # 同上，机器可读
//
// `--errors` 回答的是另一个问题：第 16 轮之后已经没有包因为渲染错误掉线
// （每个包 27~52 条 entry，坏几条不影响过线），但**包内部**还残留一堆。
// 这一列按包列出：条目数 / 错误数 / 前 3 条错误（含属性名）/ 首次出现的节点 id。
// 有了属性名才能反查插件源码里是谁的 `.xxx` 是 undefined —— 只看
// "Cannot read properties of undefined" 什么也查不出来。`--json` 与它叠加时，
// 每一行的 `errorDetails` 带上完整明细（带栈前三行）。
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { readdirSync, existsSync, readFileSync } from 'node:fs';

import { warmRealHostModules, realHostState } from '../src/host/index.mjs';
import { loadPluginAsync } from '../src/plugin.mjs';
import { exportSlots } from './prerender.mjs';
import { HOOK_NAMES } from '../src/host/slot-props.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));
const IMPL = join(HERE, '..');
const SCOPE = join(IMPL, 'node_modules', '@deepseek-ai');

/**
 * 一个包"为什么还没内容"的归类。
 *
 * 第 15 轮之前这一列只有一句"空渲染"，看不出该修什么。现在按**证据**分五类，
 * 每一类对应一种修法：
 *
 *   platform      本机**不可能**做：要真浏览器 DOM / WebView 视口 / react-dom
 *                 挂载 / 系统选择器。见 PLATFORM_NEEDS —— 这不是缺陷，
 *                 是交付边界，要在兼容性表里写清楚。
 *   no-ui         这个包是**服务提供方**，没有客户端界面（见 NO_UI_PROVIDERS）。
 *   no-slots      apply 没注册任何插槽 → 通常是 apply 抛了（看 BLOCKED 列）
 *   render-error  插槽注册了，但组件在 render 里抛 → 缺 props / 缺 hook
 *   owner-data    渲染**没有报错**，只是一片空 → 组件自己的空状态，
 *                 要么需要持有方给真实数据，要么本来就该是空的
 *   empty-slots   注册的条目全被 select 过滤掉了
 */
export function causeOf(row) {
  if (row.platform) return 'platform';
  if (row.noUi) return 'no-ui';
  if (row.entries === 0) return 'no-slots';
  if (row.renderErrors?.length) return 'render-error';
  if (row.entries > 0 && row.nodes === 0) return 'empty-slots';
  return 'owner-data';
}

/**
 * 兼容性表：这些包在本机**不可能**有内容，以及为什么。
 *
 * 判据只有一条：缺的是"真浏览器"，不是"宿主没实现"。每一条都要能在组件源码
 * 里指出那一行（注释里写的就是行号/函数名），否则就该去补宿主而不是记在这里。
 */
export const PLATFORM_NEEDS = Object.freeze({
  // sidebar-browser 第 20 轮已经从这张表里摘掉了：tab 身份 + 挂载点都补上了
  // （见 src/dom-bridge.mjs 与 slot-contract 的 rightPaneTabDefaults）。
  // 仍然做不到的是**真实导航事件**：`load`/`error` 由宿主在挂载时补一次，
  // 之后的页面内跳转（target 变化、历史前后）不会回传 —— 工具栏的
  // 前进/后退因此恒为禁用。
  'dsh-client-ui-plugin-manager':
    '需要真实 DOM 测量（header-scroll 的 cloneNode + 布局回流算高度）',
  'dsh-client-ui-renderer':
    '需要 react-dom 挂载容器（本机渲染器是原生层，不用这个包）',
  'dsh-client-ui-directory-picker-native':
    '需要系统目录选择器（Android SAF），壳层未接 Activity result',
});

/**
 * 这些包没有客户端界面：它们的 apply 只登记服务 / 卡片体，界面在别的包里。
 * 不是"渲染失败"，所以不该出现在待修清单里。
 */
export const NO_UI_PROVIDERS = Object.freeze({
  'dsh-client-ui-session': '只提供服务：会话状态、作用域、待处理交互域',
  'dsh-client-ui-settings': '只提供设置台账服务，界面在 settings-* 各包',
  'dsh-client-ui-creation-recommendations': '只向 actionCards 注册卡片体',
  'dsh-client-ui-plugin-recommendations': '只向 actionCards / pluginNavigation 注册',
});

/** 「有内容」的判定线。
 *
 * 为什么是字节而不是节点数：一个空的 `<div style=...>` 也有 1-3 个节点，但它
 * 什么都没画。序列化后的 IR 字节数是「到底有没有东西」最直接的度量 ——
 * 空盒子 ~150 B（id/type/style 的固定开销），一个真图标/一段真文字会立刻翻倍。
 * 400 B 是这两者之间的分界，可以随 --min-bytes 调整。
 */
export const DEFAULT_MIN_BYTES = 400;

const argv = process.argv.slice(2);
const arg = (name, fallback = null) => {
  const hit = argv.find((a) => a.startsWith(`--${name}=`));
  return hit ? hit.split('=').slice(1).join('=') : fallback;
};

/** 一个包里的 client 入口（没有就不是插件，primitives / slots 这类会被排除）。 */
function clientEntry(dir) {
  const candidates = [];
  try {
    const pkg = JSON.parse(readFileSync(join(dir, 'package.json'), 'utf8'));
    const ex = pkg.exports?.['./client'];
    if (typeof ex === 'string') candidates.push(ex);
    else if (ex && typeof ex === 'object') {
      for (const k of ['default', 'require', 'import']) if (typeof ex[k] === 'string') candidates.push(ex[k]);
    }
    if (typeof pkg.dsh?.client?.entry === 'string') candidates.push(pkg.dsh.client.entry);
  } catch { /* 没 manifest 走约定 */ }
  candidates.push('client.js', 'lib/client.js');
  for (const rel of candidates) if (existsSync(join(dir, rel))) return join(dir, rel);
  return null;
}

/** 统计 IR 里的节点数。多条目 slot 是数组（exportSlots 现在按条目收进数组）。 */
function countNodes(node) {
  if (Array.isArray(node)) return node.reduce((a, n) => a + countNodes(n), 0);
  if (!node || typeof node !== 'object') return 0;
  let n = 1;
  for (const c of node.children || []) n += countNodes(c);
  return n;
}

/**
 * 从错误信息里认出是哪个 hook 挡住了。
 *
 * 插件的失败几乎只有三种形状：
 *   `useTabs is not a function`                      → 宿主没注入这个 hook
 *   `Cannot read properties of undefined (reading 'x')` → hook 返回了 undefined
 *   `ctx.slots.entriesOfSlot is not a function`       → 宿主 ctx 缺方法
 * 第一种最有价值（它是下一轮的输入），所以单独抠出来。
 */
export function hookOf(message) {
  const s = String(message || '');
  const named = s.match(/\b(use[A-Z][A-Za-z0-9]+) is not a function/);
  if (named) return named[1];
  const ctx = s.match(/ctx\.([A-Za-z0-9_$.]+) is not a function/);
  if (ctx) return `ctx.${ctx[1]}`;
  const missing = s.match(/MODULE_NOT_FOUND: ([^ (]+)/);
  if (missing) return `module:${missing[1]}`;
  return null;
}

/**
 * 从 render 错误信息里抠出**属性名**。
 *
 * 这是 `--errors` 的唯一价值所在：错误文本本身（"Cannot read properties of
 * undefined"）在 60 个包里长得一模一样，只有属性名能反查到源码里读它那一行：
 *
 *   Cannot read properties of undefined (reading 'startsWith')
 *     → 谁在读 `.startsWith`？哪个字段该是字符串却给了 undefined？
 *   Cannot read properties of null (reading 'kind')
 *     → 哪个节点的 kind 该由持有方给？
 *   `x.y is not a function`
 *     → 宿主少注入了一个方法（另一种修法）
 *
 * 认不出来就回 null，不要编一个名字 —— 编出来的属性名会把下一轮带偏。
 */
export function propertyOf(message) {
  const s = String(message || '');
  const reading = s.match(/reading ['"`]([^'"`]+)['"`]/);
  if (reading) return reading[1];
  // `'kind' in node` 的另一种拼法：`Cannot use 'in' operator to search for
  // 'kind' in undefined`。这一种不带 "reading"，漏了就会归到 <unknown>。
  const searchIn = s.match(/search for ['"`]([^'"`]+)['"`] in (undefined|null)/);
  if (searchIn) return `${searchIn[1]} (in-operator on ${searchIn[2]})`;
  // 解构：`Cannot destructure property 'text' of 'content' as it is undefined.`
  // 读的是 `content.text`，属性名是 'text'，缺的是 content 这个整体。
  const destructured = s.match(/destructure property ['"`]([^'"`]+)['"`] of ['"`]([^'"`]+)['"`]/);
  if (destructured) return `${destructured[1]} (of ${destructured[2]})`;
  const notFn = s.match(/([A-Za-z0-9_$.]+) is not a function/);
  if (notFn) return `${notFn[1]}()`;
  const notCtor = s.match(/([A-Za-z0-9_$.]+) is not a constructor/);
  if (notCtor) return `${notCtor[1]} (ctor)`;
  const undef = s.match(/^([A-Za-z0-9_$.]+) is not defined$/);
  if (undef) return `${undef[1]} (global)`;
  const invalid = s.match(/Element type is invalid/);
  if (invalid) return '<component>';
  return null;
}

/**
 * `--errors` 的主表：每个包一行，回答「这个包里还有几条渲染错误、坏在哪个属性」。
 *
 * 列的含义：
 *   ENTRIES  这个包注册了多少条插槽条目（分母 —— 52 条里坏 9 条和 3 条里坏 9 条
 *            不是一回事）
 *   ERRS     渲染期抛出的错误条数（一条 entry 抛了还会继续渲染别的 entry，所以
 *            错误数 ≠ 空白条目数）
 *   NODES    导出后 IR 的节点总数，和修之前对比用 —— 修错的典型症状是「错误数
 *            降了、节点数也降了」（把整棵子树 catch 掉），那不算修好
 *   FIRST   第一条错误的节点 id，用来在界面上定位是哪一块空着
 *   TOP3     前三条错误的「属性名 @ 插槽#序号」
 */
function printErrorReport(rows) {
  const withErr = rows.filter((r) => (r.renderErrorCount || 0) > 0)
    .sort((a, b) => b.renderErrorCount - a.renderErrorCount);
  const totalErrors = rows.reduce((a, r) => a + (r.renderErrorCount || 0), 0);
  const totalEntries = rows.reduce((a, r) => a + (r.entries || 0), 0);
  const clean = rows.filter((r) => r.entries > 0 && !(r.renderErrorCount > 0));

  console.log('');
  console.log(`渲染错误：${totalErrors} 条，分布在 ${withErr.length} 个包（有插槽的包共 ${rows.filter((r) => r.entries > 0).length} 个，`
    + `其中 ${clean.length} 个零错误；条目总数 ${totalEntries}）`);
  if (!withErr.length) {
    console.log('  没有渲染错误。');
    return;
  }
  console.log('');
  console.log(`${'PACKAGE'.padEnd(42)}${'ENTRIES'.padEnd(9)}${'ERRS'.padEnd(6)}${'NODES'.padEnd(8)}${'FIRST'.padEnd(8)}TOP3（属性 @ 插槽#序号）`);
  console.log('-'.repeat(150));
  for (const r of withErr) {
    const details = r.errorDetails || [];
    const top = details.slice(0, 3)
      .map((d) => `${d.property ?? '?'} @ ${String(d.slot).replace('dsh-client-ui-', '')}#${d.index}${d.key ? `(${String(d.key).split('/').pop()})` : ''}`)
      .join(' | ');
    console.log([
      r.pkg.padEnd(42),
      String(r.entries).padEnd(9),
      String(r.renderErrorCount).padEnd(6),
      String(r.nodes).padEnd(8),
      String(details[0]?.nodeId ?? '-').padEnd(8),
      top.slice(0, 100),
    ].join(''));
  }

  // 属性名 × 包 的倒排表：同一个属性名出现在多个包里 = 宿主少给了一个通用字段，
  // 一次修好能同时清掉好几条。这是「按属性名聚合」的全部意义。
  const byProp = new Map();
  for (const r of withErr) {
    for (const d of r.errorDetails || []) {
      const key = d.property ?? '<unknown>';
      if (!byProp.has(key)) byProp.set(key, new Map());
      const m = byProp.get(key);
      m.set(r.pkg, (m.get(r.pkg) || 0) + 1);
    }
  }
  console.log('');
  console.log(`按属性名聚合（${byProp.size} 种）：`);
  const sorted = [...byProp.entries()].sort((a, b) => {
    const sum = (m) => [...m.values()].reduce((x, y) => x + y, 0);
    return sum(b[1]) - sum(a[1]);
  });
  for (const [prop, m] of sorted) {
    const n = [...m.values()].reduce((x, y) => x + y, 0);
    const pkgs = [...m.keys()].map((p) => `${p.replace('dsh-client-ui-', '')}×${m.get(p)}`);
    console.log(`  ${String(prop).padEnd(28)} ×${String(n).padEnd(4)}${pkgs.slice(0, 6).join(', ')}${pkgs.length > 6 ? ` …+${pkgs.length - 6}` : ''}`);
  }

  // 跳过不渲染的条目：必须和错误数一起看 —— "错误少了、跳过多了"不是修好。
  const withSkip = rows.filter((r) => (r.skippedCount || 0) > 0);
  if (withSkip.length) {
    const total = withSkip.reduce((a, r) => a + r.skippedCount, 0);
    console.log('');
    console.log(`跳过（无空态分支，不渲染）${total} 条，分布在 ${withSkip.length} 个包：`);
    for (const r of withSkip) {
      for (const s of r.skipped) {
        console.log(`  ${r.pkg.replace('dsh-client-ui-', '').padEnd(26)} ${String(s.slot).padEnd(34)} key=${String(s.key).split('/').pop()}`);
        console.log(`      ${s.reason}`);
      }
    }
  }
}

async function main() {
  const warm = await warmRealHostModules();
  const state = realHostState();
  if (!argv.includes('--json')) {
    console.log(`官方包：加载 ${state.loaded.length} 个（${state.loaded.map((s) => s.replace('@deepseek-ai/', '')).join(', ')}）`);
    if (Object.keys(state.errors).length) {
      for (const [spec, msg] of Object.entries(state.errors)) console.log(`  失败 ${spec}: ${msg}`);
    }
  }

  const only = arg('only');
  const minBytes = Number(arg('min-bytes', DEFAULT_MIN_BYTES));
  // --errors 要全部条目、全部错误；默认路径保持回包形状不变（前 10 条）。
  const errorsMode = argv.includes('--errors');
  const names = existsSync(SCOPE)
    ? readdirSync(SCOPE).filter((d) => d.startsWith('dsh-client-ui-')).sort()
    : [];

  const rows = [];
  for (const name of names) {
    const dir = join(SCOPE, name);
    if (!clientEntry(dir)) continue;           // 组件库不是插件
    if (only && !name.includes(only)) continue;

    const row = {
      pkg: name, loaded: false, slots: 0, entries: 0, nodes: 0, bytes: 0,
      blocked: null, errors: [], ms: 0,
      platform: PLATFORM_NEEDS[name] ?? null,
      noUi: NO_UI_PROVIDERS[name] ?? null,
    };
    const t0 = Date.now();
    try {
      const plugin = await loadPluginAsync(dir);
      row.loaded = true;
      row.format = plugin.format || 'classic';
      const slotNames = plugin.slots.names();
      row.slots = slotNames.length;
      row.entries = slotNames.reduce((a, n) => a + plugin.slots.list(n).length, 0);
      row.errors = plugin.errors.map((e) => String(e.message)).slice(0, 3);
      row.blocked = row.errors.length ? hookOf(row.errors[0]) : null;

      if (row.entries > 0) {
        const bundle = await exportSlots(plugin, { frames: 1, fullErrors: errorsMode });
        const rendered = Object.values(bundle.slots);
        row.nodes = rendered.reduce((a, s) => a + countNodes(s), 0);
        row.bytes = JSON.stringify(bundle.slots).length;
        row.renderErrors = (bundle.renderErrors || []).map((e) => `${e.slot}: ${e.message}`).slice(0, 2);
        row.renderErrorCount = bundle.renderErrorCount || 0;
        if (!row.blocked && row.renderErrors?.length) row.blocked = hookOf(row.renderErrors[0]);
        if (errorsMode) {
          row.errorDetails = (bundle.renderErrorDetails || []).map((e) => ({
            slot: e.slot,
            index: e.index ?? -1,
            nodeId: e.nodeId ?? null,
            key: e.key ?? null,
            property: propertyOf(e.message),
            message: String(e.message),
            stack: String(e.stack || '').split('\n').slice(0, 4).join('\n'),
          }));
        }
        // 跳过（不渲染）的条目：永远记，不只 --errors 时记。
        row.skipped = (bundle.skipped || []).map((s) => ({
          slot: s.slot, index: s.index, key: s.key, reason: s.reason,
        }));
        row.skippedCount = bundle.skippedCount || 0;
      }
    } catch (e) {
      row.errors = [String(e.message)];
      row.blocked = hookOf(e.message) || String(e.message).slice(0, 90);
    }
    row.ms = Date.now() - t0;
    row.hasContent = row.bytes >= minBytes;
    rows.push(row);
  }

  const total = rows.length;
  const loaded = rows.filter((r) => r.loaded).length;
  const withSlots = rows.filter((r) => r.entries > 0).length;
  const withContent = rows.filter((r) => r.hasContent).length;

  if (argv.includes('--json')) {
    console.log(JSON.stringify({
      warm, total, loaded, withSlots, withContent, minBytes, rows,
    }, null, 2));
    return;
  }

  if (errorsMode) {
    printErrorReport(rows);
    return;
  }

  rows.sort((a, b) => b.bytes - a.bytes || b.entries - a.entries);
  console.log('');
  console.log(`${'PACKAGE'.padEnd(44)}${'LOAD'.padEnd(6)}${'SLOTS'.padEnd(8)}${'NODES'.padEnd(7)}${'BYTES'.padEnd(9)}${'MS'.padEnd(6)}BLOCKED`);
  console.log('-'.repeat(118));
  for (const r of rows) {
    const slots = `${r.slots}/${r.entries}`;
    console.log([
      r.pkg.padEnd(44),
      (r.loaded ? 'ok' : 'FAIL').padEnd(6),
      slots.padEnd(8),
      String(r.nodes).padEnd(7),
      String(r.bytes).padEnd(9),
      `${r.ms}ms`.padEnd(6),
      r.platform
        ? `platform: ${String(r.platform).slice(0, 40)}`
        : r.noUi
          ? `no-ui: ${String(r.noUi).slice(0, 38)}`
          : r.blocked
            ? String(r.blocked).slice(0, 46)
            : (r.hasContent ? '' : `${causeOf(r)}${r.renderErrors?.length ? `: ${String(r.renderErrors[0]).slice(0, 40)}` : ''}`),
    ].join(''));
  }

  console.log('');
  console.log(`total=${total}  装载=${loaded}  有插槽=${withSlots}  有内容=${withContent}（>= ${minBytes} B）`);

  // 下一轮的输入：还差什么。platform / no-ui 不是"差东西"，不进这一节。
  const blocked = rows.filter((r) => !r.hasContent && r.blocked && !r.platform && !r.noUi);
  if (blocked.length) {
    console.log(`\n被卡住的 ${blocked.length} 个，按卡点归类：`);
    const byHook = new Map();
    for (const r of blocked) {
      if (!byHook.has(r.blocked)) byHook.set(r.blocked, []);
      byHook.get(r.blocked).push(r.pkg.replace('dsh-client-ui-', ''));
    }
    for (const [hook, pkgs] of [...byHook.entries()].sort((a, b) => b[1].length - a[1].length)) {
      const known = HOOK_NAMES.includes(hook) ? '' : '（不在 HOOK_NAMES 里）';
      console.log(`  ${hook}${known}  ×${pkgs.length}: ${pkgs.slice(0, 6).join(', ')}${pkgs.length > 6 ? ' …' : ''}`);
    }
  }

  // 没有卡点、只是还没到线的那些：说明原因，别让下一轮从零开始猜。
  const short = rows.filter((r) => !r.hasContent);
  if (short.length) {
    console.log(`\n未到线的 ${short.length} 个（按原因归类）：`);
    const byCause = new Map();
    for (const r of short) {
      const cause = causeOf(r);
      if (!byCause.has(cause)) byCause.set(cause, []);
      byCause.get(cause).push(r);
    }
    for (const [cause, list] of [...byCause.entries()].sort((a, b) => b[1].length - a[1].length)) {
      console.log(`  ${cause}  ×${list.length}`);
      for (const r of list.slice(0, 10)) {
        const detail = cause === 'render-error'
          ? ` ← ${String(r.renderErrors?.[0] ?? '').slice(0, 60)}`
          : cause === 'no-slots'
            ? ` ← ${String(r.errors?.[0] ?? 'apply 没注册插槽').slice(0, 60)}`
            : cause === 'platform'
              ? ` ← ${String(r.platform).slice(0, 70)}`
              : cause === 'no-ui'
                ? ` ← ${String(r.noUi).slice(0, 70)}`
                : '';
        console.log(`      ${r.pkg.replace('dsh-client-ui-', '').padEnd(30)} ${String(r.bytes).padStart(6)}B${detail}`);
      }
      if (list.length > 10) console.log(`      … 另外 ${list.length - 10} 个`);
    }
  }

  // 兼容性表：本机做不到的和"只提供服务"的，各列一行原因。
  // 这两类都不是待修项 —— 写在最后，避免下次又从零猜一遍。
  const platform = rows.filter((r) => r.platform);
  if (platform.length) {
    console.log(`\n兼容性表：本机不可能有内容（平台限制）${platform.length} 个`);
    for (const r of platform) console.log(`  ${r.pkg.replace('dsh-client-ui-', '').padEnd(30)} → ${r.platform}`);
  }
  const providers = rows.filter((r) => r.noUi);
  if (providers.length) {
    console.log(`\n无客户端界面（服务提供方）${providers.length} 个`);
    for (const r of providers) console.log(`  ${r.pkg.replace('dsh-client-ui-', '').padEnd(30)} ${r.noUi}`);
  }
}

const invokedDirectly = process.argv[1] && join(process.argv[1]) === fileURLToPath(import.meta.url);
if (invokedDirectly) {
  // 插件的"遗留定时器"（Toast 自动消失、`setTimeout` 里的 setState）会在导出
  // 窗口关闭之后才触发。窗口在内时归因到插件（`slot: 'async'`），窗口外就是
  // 一次 uncaughtException —— 量测工具不该因此崩掉、更不该把退出码变成 1
  // （CI 里看不出是量测失败还是数值不达标）。这里只记账+打印，不算失败。
  let stray = 0;
  const noteStray = (e) => {
    stray += 1;
    const where = String(e?.stack ?? '').split('\n').slice(1, 4).map((l) => l.trim()).join(' | ');
    console.error(`  [stray] ${String(e?.message ?? e)}  ${where}`);
  };
  process.on('uncaughtException', noteStray);
  process.on('unhandledRejection', noteStray);
  main()
    .then(() => {
      if (stray > 0) console.error(`（另有 ${stray} 条插件遗留定时器错误，不计入上面的数字）`);
      process.exitCode = 0;
    })
    .catch((e) => { console.error(e); process.exit(1); });
}
