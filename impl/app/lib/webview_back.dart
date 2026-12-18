// SPDX-License-Identifier: AGPL-3.0-only
/// 网页视图「返回键」的 Dart 侧接线。
///
/// ## 为什么返回键要绕到 Dart 再绕到 Node
///
/// 返回键先到**原生**（Activity 的 `onBackPressed`），而这段历史的真相在**插件**
/// 那一侧（`BrowserNavigation.entries/index`）。原生直接 `webView.goBack()` 的
/// 后果不是"少同步一次"，而是**历史被写歪**：插件不知道页面已经回去过，收到导航
/// 回传时按"用户去了一个新地址"处理，往 entries 末尾又追加一项 —— `[A,B]` 按一次
/// 返回变成 `[A,B,A]`，越退越乱（见 `impl/src/dom-bridge.mjs` 的 `requestViewBack`）。
///
/// 所以链路是：
///
/// ```
/// Activity.onBackPressed
///   → DshWebViewRegistry（原生，找到还有历史的最后一块视图）
///   → MethodChannel `ai.dsh/webview/<viewId>` 的 `back`
///   → 这里（Dart）→ 桥 `{t:'webview', op:'back', viewId}`
///   → 插件自己的 goBack(tabId)：index−1、重建 iframe
///   → 新 IR（url 变 / navGen+1）→ Flutter 下发 navigate → 原生 WebView 退一步
/// ```
///
/// 全程只有一份导航状态，而且"退一步"最终仍然由 IR 驱动 —— 与用户点插件工具栏
/// 的后退按钮走的是同一条路。
///
/// ## 为什么是一个全局路由器（与 `webview_gate.dart` 同一个理由）
///
/// 需要它的地方是 `MethodChannel` 的处理器（`renderer.dart` 里那块 PlatformView
/// 的 State），而桥只在 `main.dart` 的宿主层手里。把回调一层层穿进
/// `RightSidebar → SlotHost → IrRenderer → WebviewPlatformView` 要改五个文件的
/// 签名，而这条通路与"渲染"无关（它不参与 build）。所以留一个 `@visibleForTesting`
/// 可替换的全局：生产由 `main.dart` 接上桥，测试注入假实现就能断言
/// "有控制器时不下发原生 goBack"。
///
/// 默认 null = **没有桥**（桌面 / 单测 / 运行时未连接）：这时如实回
/// `fallback: native`，让原生退回 `webView.goBack()` —— 也就是打开这个功能之前的
/// 行为，而不是把返回键吞掉。
library webview_back;

/// 没接住时原生该走哪条路。
///
/// 这个词表是**结论**而不是原因：原生侧只做 `when` 分派，不解释插件语义。
/// 具体原因放在 [WebviewBackOutcome.reason] 里给人看（日志 / 测试）。
enum WebviewBackFallback {
  /// 退回 `webView.goBack()`：这块视图没有插件控制器（别家插件自己建的 iframe），
  /// 或者插件这条路断了 —— 「退一步」仍然有意义，且没有会被写歪的历史。
  native,

  /// 交回 Flutter（`super.onBackPressed()`）：插件明确说"我在第一页，退不了"，
  /// 这时该关的是插件面板。**不要**再动 WebView —— 它可能停在别处（两边对不齐
  /// 时），替它退一步只会让偏差更大。
  flutter,
}

/// 一次「把返回交给插件后退」的结果。
class WebviewBackOutcome {
  /// 插件接住了这次后退（它已经改了自己的历史，IR 会带着新地址回来）。
  final bool handled;

  /// 没接住时原生该走哪条路。接住了就没有意义。
  final WebviewBackFallback fallback;

  /// 原因码（`no-controller` / `at-start` / `no-view` / `no-bridge` / …）。
  ///
  /// 只用于日志与测试，原生侧**不**按它分派 —— 分派已经折进 [fallback]，
  /// 多一处字符串匹配就多一处会漂的地方。
  final String? reason;

  const WebviewBackOutcome.handled()
      : handled = true,
        fallback = WebviewBackFallback.flutter,
        reason = null;

  const WebviewBackOutcome.unhandled(this.reason, {this.fallback = WebviewBackFallback.native})
      : handled = false;

  /// 回给原生侧的那一份。`StandardMethodCodec` 只认 map / list / 基本类型。
  Map<String, dynamic> toJson() => <String, dynamic>{
        'handled': handled,
        if (!handled) 'fallback': fallback.name,
        if (reason != null) 'reason': reason,
      };

  @override
  String toString() => handled ? 'WebviewBackOutcome(handled)' : 'WebviewBackOutcome($reason → ${fallback.name})';
}

/// 把 `viewId` 变成一次插件后退。生产实现见 `main.dart`（发 `{t:'webview'}` 帧）。
typedef WebviewBackRouter = Future<WebviewBackOutcome> Function(String viewId);

/// 当前路由器。null = 没有桥。
WebviewBackRouter? kWebviewBackRouter;

/// 接上 / 摘掉路由器（`main.dart` 挂桥时设，测试注入假实现）。
void setWebviewBackRouter(WebviewBackRouter? router) {
  kWebviewBackRouter = router;
}

/// 原生 `back` 调用的处理器：回 `{handled, fallback?, reason?}`。
///
/// 任何异常都退化成本功能的**旧行为**（原生 `goBack`），不往上抛：MethodChannel
/// 的处理器抛错会让原生侧收到 `error`，而那时用户已经按下返回键了 —— 最坏的结果
/// 是"按键没反应"，那是比"退回一页"严重得多的问题。
///
/// @param viewId 这块 PlatformView 在 IR 里的稳定身份（`<宿主节点 id>/<序号>`）
Future<Map<String, dynamic>> handleWebviewBackRequest(String? viewId) async {
  final id = (viewId ?? '').trim();
  final router = kWebviewBackRouter;
  if (id.isEmpty) {
    return const WebviewBackOutcome.unhandled('no-view').toJson();
  }
  if (router == null) {
    return const WebviewBackOutcome.unhandled('no-bridge').toJson();
  }
  try {
    final outcome = await router(id);
    return outcome.toJson();
  } catch (e) {
    return WebviewBackOutcome.unhandled('request-failed: $e').toJson();
  }
}

/// 把桥的回包翻成结论。
///
/// 回包形状见 `impl/src/host/bridge-server.mjs` 的 `case 'webview'`：
///
/// ```js
/// { t: 'webview', op: 'back', id, v: { handled, code, slot, index, stale } }
/// ```
///
/// `handled:false` 时 `code` 决定下一步：
///
/// | code | 原生该做什么 | 为什么 |
/// |---|---|---|
/// | `at-start` | 交回 Flutter | 插件在历史第一页，替它退只会让两边更偏 |
/// | `no-controller` / `no-view` | 原生 `webView.goBack()` | 这块视图没有插件那份历史，退一步是唯一有意义的动作 |
/// | `plugin-threw` / 其他 / 没有 v | 原生 `webView.goBack()` | 同上是保守兜底（也是这个功能之前的行为） |
///
/// 单独成函数（而不是写在 `main.dart` 的请求里）：这段分支是这条链路里**唯一**
/// 会被"回包少了字段 / 后端换了 code"影响的地方，必须能单测钉住 —— 真机上按一次
/// 返回才知道映射错了，代价太高。
WebviewBackOutcome outcomeOfBackFrame(Map<String, dynamic> frame) {
  final v = frame['v'] is Map ? Map<String, dynamic>.from(frame['v'] as Map) : const <String, dynamic>{};
  if (v['handled'] == true) return const WebviewBackOutcome.handled();
  final code = v['code']?.toString();
  if (code == 'at-start') {
    return WebviewBackOutcome.unhandled(code, fallback: WebviewBackFallback.flutter);
  }
  // 认不出的 code 也走原生后退：那是这个功能之前的行为，不会更差。
  return WebviewBackOutcome.unhandled(code ?? frame['t']?.toString());
}
