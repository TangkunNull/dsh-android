// SPDX-License-Identifier: AGPL-3.0-only
/// 网页视图开关的 Dart 侧闸门。
///
/// ## 为什么还要一份内存里的值
///
/// 开关的**真值**只有一份：`filesDir/settings.json` 的 `plugins.webview.enabled`
/// （Node 侧 `src/webview/policy.mjs` 读它，Dart 侧 [SettingsStore] 写它）。
/// 这里不是第二份真值，而是那份真值在本进程里的一次**快照** —— 解决的问题是：
///
///   * 用户刚在设置页关掉插件，而手上这张插槽 IR 是关闭**之前**导出的。IR 里还
///     带着 `t:'webview'` 节点，渲染器如果没有自己的判断，就会照样造一个
///     WebView 出来。需求写的是"关掉时不创建"，不是"创建后隐藏"；
///   * 导出与渲染之间隔着一条桥（导出在 Node 侧、渲染在 Flutter 侧），中间必然
///     有一个时间差，这个快照就是那段时间差里的正确答案。
///
/// 默认 `false`：**不知道就不创建**。启动时 [refresh] 读一次，设置页改完立刻
/// 再刷新一次；渲染器每次 build 读当前值，所以关掉之后下一次重建就生效。
///
/// ## 为什么不是全局可变单例类
///
/// 一个 `ValueNotifier<bool>` 就够：它可被 `ValueListenableBuilder` 订阅，也能
/// 直接 `.value` 读。测试要的是"把它设成 false 然后断言没有 AndroidView"。
library webview_gate;

import 'package:flutter/foundation.dart';

import 'settings_prefs.dart';

/// 当前是否允许渲染网页视图（Dart 侧第二道闸）。默认 false。
final ValueNotifier<bool> kWebviewEnabled = ValueNotifier<bool>(false);

/// 从 [store] 读一次并更新闸门。返回读到的值（测试与设置页都用得到）。
///
/// 不 `await store.load()`：调用方负责先 load（壳层启动时已经 load 过一次），
/// 这里只负责"读当前内存里的值"，避免在 build 路径上触发文件 IO。
bool syncWebviewGateFrom(SettingsStore store) {
  final enabled = store.boolOf(SettingsKeys.webviewEnabled, fallback: false);
  kWebviewEnabled.value = enabled;
  return enabled;
}

/// 写开关：落盘 + 立刻更新闸门。返回写入后的值。
bool setWebviewEnabled(SettingsStore store, bool enabled) {
  store.putBool(SettingsKeys.webviewEnabled, enabled);
  kWebviewEnabled.value = enabled;
  return enabled;
}

/// 测试用：把闸门恢复成默认（false），不碰任何文件。
void resetWebviewGate() {
  kWebviewEnabled.value = false;
}
