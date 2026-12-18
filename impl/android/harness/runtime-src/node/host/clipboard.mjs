// `ctx.clipboard` —— 纯文本剪贴板。
//
// ── 边界（都是刻意的，不是没做完）──────────────────────────────────────────
// 1. **只有文本**。图片 / HTML / 文件 URI 一律不支持：`ClipboardManager`
//    能拿到的 `ClipData` 里那几种类型，跨进程读回来需要权限与用户手势，
//    而插件里 99% 的复制是 "复制这一段文本"。
// 2. **64 KB 上限**。超了按 UTF-8 字节截断，并且**明确告诉调用方**
//    （`read()` 的 `truncated` 字段 / `readText()` 之后的 `lastRead`），
//    不静默丢数据。64 KB 的依据：一次剪贴板往返会把整段文本塞进一帧
//    NDJSON 里，几百 KB 的文本在低端机上会明显卡顿，而真实的复制场景
//    （代码片段、一段回答、一个 URL）都在 10 KB 以内。
// 3. **没有界面就没有剪贴板**。构建期与探针里 transport 为空，readText()
//    以 E_NO_UI 拒绝。返回空串会被插件当成"剪贴板是空的"，那是假信息。
import { HostRequestError } from './host-requests.mjs';

/** 单次读写的字节上限（UTF-8）。 */
export const CLIPBOARD_MAX_BYTES = 64 * 1024;

/**
 * 按 UTF-8 字节截断，且不切碎多字节字符。
 *
 * `Buffer.subarray(0, n)` 会把 3 字节的汉字切成两半，解回来是一个 U+FFFD ——
 * 用户粘贴时看到末尾有个"�"。所以从末端往回退到字符边界。
 */
export function truncateUtf8(text, maxBytes = CLIPBOARD_MAX_BYTES) {
  const str = typeof text === 'string' ? text : String(text ?? '');
  const buf = Buffer.from(str, 'utf8');
  if (buf.length <= maxBytes) return { text: str, truncated: false, bytes: buf.length, originalBytes: buf.length };
  let end = maxBytes;
  // 0x80..0xBF 是续字节：说明 cut 点落在字符中间，往前退。
  while (end > 0 && (buf[end] & 0xc0) === 0x80) end -= 1;
  return {
    text: buf.subarray(0, end).toString('utf8'),
    truncated: true,
    bytes: end,
    originalBytes: buf.length,
  };
}

/**
 * 造一个 clipboard 服务。
 *
 * @param {object} opts
 * @param {object} opts.hostRequest 反向请求总线（`request(method, params, o)`）
 * @param {Function} [opts.onLog]   截断时的留痕（一行，不刷屏）
 */
export function createClipboardService({ hostRequest = null, onLog = null } = {}) {
  let lastRead = null;

  const call = async (method, params) => {
    if (!hostRequest?.request) {
      throw new HostRequestError('clipboard needs an attached UI', { code: 'E_NO_UI', method });
    }
    return hostRequest.request(method, params);
  };

  const service = {
    /** 上限，给插件自查用（不是秘密）。 */
    limitBytes: CLIPBOARD_MAX_BYTES,
    /** 只支持纯文本：插件可以据此决定要不要显示"粘贴"按钮。 */
    formats: Object.freeze(['text/plain']),
    /** 最近一次 read() 的元信息（`{truncated, bytes, originalBytes}`），没有就是 null。 */
    get lastRead() {
      return lastRead;
    },

    /**
     * 读剪贴板文本。空剪贴板返回 `''`（Android 的 ClipData 为空就是这个语义）。
     * 超限时返回截断后的文本，元信息在 `lastRead` 里。
     */
    async readText() {
      const out = await call('clipboardGet', {});
      const raw = typeof out === 'string' ? out : (out && typeof out.text === 'string' ? out.text : '');
      // 界面侧为了不把一帧撑爆会先在 512 KB 处截一次（见 host_clipboard.dart），
      // 并把**原始**字节数带回来。有它就以它为准，否则按拿到的文本算。
      const declared = out && typeof out === 'object' && Number.isFinite(out.totalBytes)
        ? Number(out.totalBytes)
        : null;
      const cut = truncateUtf8(raw);
      lastRead = {
        truncated: cut.truncated || declared !== null && declared > cut.bytes,
        bytes: cut.bytes,
        originalBytes: declared ?? cut.originalBytes,
        limit: CLIPBOARD_MAX_BYTES,
      };
      if (lastRead.truncated) {
        onLog?.('clipboard truncated', { bytes: cut.bytes, originalBytes: lastRead.originalBytes });
      }
      return cut.text;
    },

    /** 带元信息的读：`{text, truncated, bytes, originalBytes, limit}`。 */
    async read() {
      const text = await service.readText();
      return { text, ...lastRead };
    },

    /**
     * 写剪贴板文本。返回 `{ok:true, bytes, truncated}`。
     * 超限时写的是截断后的内容 —— 调用方从 `truncated` 能看出自己丢了尾巴。
     */
    async writeText(text) {
      const cut = truncateUtf8(text);
      await call('clipboardSet', { text: cut.text });
      if (cut.truncated) {
        onLog?.('clipboard write truncated', { bytes: cut.bytes, originalBytes: cut.originalBytes });
      }
      return { ok: true, bytes: cut.bytes, truncated: cut.truncated };
    },
  };
  return service;
}

export default { createClipboardService, truncateUtf8, CLIPBOARD_MAX_BYTES };
