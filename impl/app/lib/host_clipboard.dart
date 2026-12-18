/// `ai.dsh/host` 上的剪贴板两条命令，供 Node 侧（插件 `ctx.clipboard`）反向调用。
///
/// ── 为什么在 Dart 而不是直接在 Kotlin 里做 ──────────────────────────────────
/// 发起方是 Node 进程里的插件代码，它唯一能说话的对象是 Flutter（unix socket）。
/// Kotlin 那侧只有 `MethodChannel`，而 channel 的另一端必须是 Dart。所以链路是：
///   插件 → ctx.clipboard → 桥 → `host.request` 帧 → 这里 → `ai.dsh/host` → ClipboardManager
///
/// ── 为什么这里也截断 ────────────────────────────────────────────────────────
/// 业务上限（64 KB）在 Node 侧（唯一真相源，见 `src/host/clipboard.mjs`）。但
/// 一帧 NDJSON 有 4 MB 的硬上限，用户复制一整篇文章（几百 KB～几 MB）时，
/// 不在这里先截一次就会撞上"malformed frame → 断线重连"。所以这里在 512 KB
/// 处再截一次，并把**原始**字节数带回去，让 Node 侧能如实报告"被截了，原长多少"。
library host_clipboard;

import 'dart:convert';

import 'package:flutter/services.dart';

class HostClipboard {
  const HostClipboard();

  /// `ai.dsh/host` —— 与 host_boot / settings_prefs 同一个通道。
  static const MethodChannel channel = MethodChannel('ai.dsh/host');

  /// 单帧运输上限：512 KB。超过就截断，并如实上报原始长度。
  static const int transportCapBytes = 512 * 1024;

  /// 处理一条 `host.request`，返回给 Node 侧的 `value`。
  ///
  /// 未知方法抛 [PlatformException]：桥会把它转成
  /// `{ok:false,error:{code,message}}`，Node 侧因此能报出"这个方法不存在"，
  /// 而不是一个看起来像空剪贴板的空值。
  static Future<Object?> handle(String method, Map<String, dynamic> params) async {
    switch (method) {
      case 'clipboardGet':
        final text = await channel.invokeMethod<String>('clipboardGet') ?? '';
        final bytes = utf8.encode(text).length;
        if (bytes <= transportCapBytes) {
          return {'text': text, 'totalBytes': bytes, 'transportTruncated': false};
        }
        return {
          'text': truncateUtf8(text, transportCapBytes),
          'totalBytes': bytes,
          'transportTruncated': true,
        };

      case 'clipboardSet':
        final text = (params['text'] ?? '').toString();
        await channel.invokeMethod<bool>('clipboardSet', <String, dynamic>{'text': text});
        return true;

      default:
        throw PlatformException(
          code: 'E_UNKNOWN_METHOD',
          message: 'unsupported host request: $method',
        );
    }
  }

  /// 按 UTF-8 字节截断，不切碎多字节字符（与 Node 侧 `truncateUtf8` 同一规则）。
  static String truncateUtf8(String s, int maxBytes) {
    final bytes = utf8.encode(s);
    if (bytes.length <= maxBytes) return s;
    var end = maxBytes;
    // 0x80..0xBF 是续字节：说明切点落在字符中间，往前退到边界。
    while (end > 0 && (bytes[end] & 0xC0) == 0x80) {
      end--;
    }
    return utf8.decode(bytes.sublist(0, end), allowMalformed: true);
  }
}
