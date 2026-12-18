// 真包缺的符号：宿主补上，而不是落到兜底的 Noop。
//
// ── 为什么需要这一层 ────────────────────────────────────────────────────────
// `host/index.mjs` 让「装了真包就用真包」（primitives 的 100 个组件、ui-slots 的
// 核心逻辑都比替身完整）。但插件是按**更新版本**发布的：真包少一个导出时，
// flexModule 的兜底会把它变成 `Noop`（返回 null）。这比抛错更难查：
//
//   `standardHookPropName('projection')` -> null
//     -> ui-session 报 "duplicate keyed hook 'projection' at prop 'null'"
//        一个纯函数缺失，伪装成了"钩子重名"的语义错误。
//
// 这一层的原则：**只补纯函数/常量这类有确定答案的符号**，不补组件（组件缺失是
// 渲染质量下降，补一个假组件反而会盖住问题）。每一条都注明上游语义。
import { hookName } from './slot-contract.mjs';

/** `ui-slots` 的 `standardHookPropName(name)`：`projection` -> `useProjection`。
 *  上游实现就是首字母大写 + `use` 前缀（与 slot-contract.mjs 的 hookName 同一份
 *  规则，出处是 dsh-client-runtime 的 `standardHookPropName`）。 */
const standardHookPropName = (name) => hookName(name);

/** spec -> 真包缺的导出。两种写法都写（带 scope / 不带），免得漏。 */
export const COMPAT = Object.freeze({
  '@deepseek-ai/dsh-client-ui-slots': Object.freeze({ standardHookPropName }),
  'dsh-client-ui-slots': Object.freeze({ standardHookPropName }),
});

/**
 * 把缺的符号补进一个已 flex 的命名空间。
 *
 * 判据是 **own property**：flexModule 用 `Object.create(fallback)` 让缺失的名字
 * 落到兜底原型上，所以 `hasOwnProperty` 为 false 就说明真包没导出它。已导出的一律
 * 不动（真包是权威版本）。
 *
 * @param {string} spec 包名
 * @param {object} ns flexModule 之后的命名空间（可写）
 * @returns {string[]} 补上的符号名
 */
export function applyCompat(spec, ns) {
  const table = COMPAT[spec];
  if (!table || !ns) return [];
  const added = [];
  for (const [key, value] of Object.entries(table)) {
    if (Object.prototype.hasOwnProperty.call(ns, key)) continue;
    Object.defineProperty(ns, key, { value, enumerable: true, configurable: true, writable: true });
    added.push(key);
  }
  return added;
}

export default { COMPAT, applyCompat };
