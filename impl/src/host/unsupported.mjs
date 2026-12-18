// 「本机做不到，而且不是没接线」的能力，集中在这里显式说明。
//
// 为什么要有这样一份文件：一个能力缺失有两种截然不同的原因 ——
//   (a) 还没接线（下一轮会做）；
//   (b) 这台设备上**根本做不到**（架构/策略决定）。
// 两者都表现为"调用失败"，但给用户的提示必须不一样，否则 (b) 会被当成 bug
// 反复报。这里只放 (b)，并且每条都带 `hint`（用户能做什么）。
//
// 本轮进这份表的是 `officeToPdf`：运行时里有 `librg`（文本检索），但**没有**
// 任何 office 文档转换器（docx/xlsx/pptx → pdf 需要 LibreOffice 级别的排版
// 引擎，Android 上没有）。假装支持会得到一个"永远转不出来的进度条"。

/** officeToPdf：明确不支持 + 替代路径。 */
export const OFFICE_TO_PDF_UNSUPPORTED = Object.freeze({
  code: 'E_UNSUPPORTED_ON_DEVICE',
  message: 'officeToPdf 在本机不支持：运行时没有 office 文档转换器（只有 librg 文本检索）',
  hint: '请先导出为 Markdown / 纯文本再分享；需要 PDF 时请用桌面端转换',
  available: false,
});

const refusal = (name) => ({
  ok: false,
  error: {
    code: OFFICE_TO_PDF_UNSUPPORTED.code,
    message: `${name}: ${OFFICE_TO_PDF_UNSUPPORTED.message}`,
    hint: OFFICE_TO_PDF_UNSUPPORTED.hint,
  },
});

/**
 * 一个永远返回同一个结构化失败的 callable 节点。
 *
 * 形状必须与 `remote` 的其它节点一致（可调用 + 可继续取属性），否则插件里
 * `ctx.remote.officeToPdf.convert(...)` 第一句就是 "is not a function"，
 * 而我们要传的信息（为什么不行 + 怎么办）就丢了。
 */
export function unsupportedNode(name) {
  const fn = () => Promise.resolve(refusal(name));
  return new Proxy(fn, {
    get(_t, prop) {
      if (typeof prop === 'symbol') return undefined;
      if (prop === 'then') return undefined;
      if (prop === 'available') return false;
      if (prop === 'reason') return OFFICE_TO_PDF_UNSUPPORTED;
      if (prop === '__unsupported') return name;
      if (prop === 'call') return () => Promise.resolve(refusal(name));
      return unsupportedNode(`${name}.${String(prop)}`);
    },
    apply() { return Promise.resolve(refusal(name)); },
  });
}

/**
 * 在 remote 命名空间上挂"明确不支持"的根节点。
 *
 * @param {object} remote `createRemoteNamespace()` 的产物
 * @param {string[]} names 顶层名字（如 `['officeToPdf']`）
 */
export function withUnsupportedRemotes(remote, names = ['officeToPdf']) {
  const set = new Set(names);
  return new Proxy(remote, {
    get(t, prop) {
      if (typeof prop === 'symbol') return t[prop];
      if (set.has(String(prop))) return unsupportedNode(String(prop));
      return t[prop];
    },
  });
}

/** `ctx.officeToPdf` 直接注入时的服务形状（有些插件 inject 它，而不是走 remote）。 */
export function createOfficeToPdfService() {
  return {
    ...OFFICE_TO_PDF_UNSUPPORTED,
    convert: () => Promise.resolve(refusal('officeToPdf.convert')),
    toPdf: () => Promise.resolve(refusal('officeToPdf.toPdf')),
    supported: false,
  };
}

export default {
  OFFICE_TO_PDF_UNSUPPORTED,
  unsupportedNode,
  withUnsupportedRemotes,
  createOfficeToPdfService,
};
