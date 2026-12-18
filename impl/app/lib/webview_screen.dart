// SPDX-License-Identifier: AGPL-3.0-only
/// 设置 → 插件 → 内置插件配置 → 网页视图。
///
/// 原生控件，不走 IR：这是壳层自己的界面（与「手机助手」同一个分工）。
///
/// ## 这一页要回答的三个问题
///
/// 用户点进「网页视图」，心里想的通常是三件事，页面按这个顺序答：
///
///   1. **它是干什么的** —— 需要内嵌网页的插件（浏览器、文档预览）能显示网页了；
///   2. **会不会把整个应用变成浏览器** —— 不会。核心界面仍然是原生渲染；只有
///      打开这类插件、并且真的遇到需要网页的节点时，才会创建一块系统 WebView；
///   3. **有什么风险** —— 网页是外部内容。这一版只做「显示 + 用户交互」：不注入
///      JS 桥、不回读页面内容、只加载 http/https。这三点写在页面上，而不是只写在
///      代码注释里 —— 用户有权利知道自己的手机能加载什么、不能加载什么。
///
/// ## 开关写在哪
///
/// `filesDir/settings.json` 的 `plugins.webview.enabled`（[SettingsKeys.webviewEnabled]）。
/// 与 Node 侧 `src/webview/policy.mjs` 读的是**同一个键**：设置页说打开了，序列化
/// 下一次就产出 `t:'webview'` 节点；说关掉了，下一次就还是原来那块占位。
///
/// 关闭时**不会创建 WebView 实例**（不是创建后隐藏）：序列化根本不产出那种节点，
/// 原生侧没有节点就没有 `AndroidView`，`DshWebViewFactory.create` 一次都不会被调用。
library webview_screen;

import 'package:flutter/material.dart';

import 'dsh_tokens.dart';
import 'settings_prefs.dart';
import 'webview_gate.dart';

/// 独立整页（插件页 / 设置页点进来时用）。
class WebviewScreen extends StatelessWidget {
  /// 注入点：测试传一个内存 store，就能断言"点了以后写了什么键"。
  final SettingsStore? store;

  const WebviewScreen({super.key, this.store});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Scaffold(
      backgroundColor: t.bgOverlay,
      appBar: AppBar(
        title: const Text('网页视图', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w500)),
        backgroundColor: t.bgLayer2,
        foregroundColor: t.labelPrimary,
        elevation: 0,
        scrolledUnderElevation: 0,
      ),
      body: SafeArea(
        child: ListView(
          key: const Key('webview-page'),
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
          children: [
            WebviewPanel(store: store),
          ],
        ),
      ),
    );
  }
}

/// 「网页视图」分区的内容，也是整页的主体。
///
/// 两个入口共用同一个 widget（与 `PhoneControlPanel` 同一个理由）：分成两套 UI
/// 必然漂移 —— 一处加了开关另一处忘了，这在这个仓库里已经踩过。
class WebviewPanel extends StatefulWidget {
  final SettingsStore? store;

  const WebviewPanel({super.key, this.store});

  @override
  State<WebviewPanel> createState() => _WebviewPanelState();
}

class _WebviewPanelState extends State<WebviewPanel> {
  /// 壳层启动时已经建过一个 store 的话，用 [HomeShell] 那份（同一个实例才不会
  /// 互相盖键）；单独进来时自造一个。
  late final SettingsStore _store = widget.store ?? SettingsStore();

  bool _enabled = false;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    await _store.load();
    if (!mounted) return;
    setState(() {
      _enabled = _store.boolOf(SettingsKeys.webviewEnabled, fallback: false);
      _loading = false;
    });
    // 让渲染器那道闸跟上用户的实际设置（页面可能是从「已关闭」状态打开的）。
    kWebviewEnabled.value = _enabled;
  }

  void _setEnabled(bool value) {
    setState(() => _enabled = value);
    // 写盘 + 立刻更新闸门：关掉之后，即使手上这张 IR 还带着 webview 节点，
    // 下一次重建也不会再造 WebView。
    setWebviewEnabled(_store, value);
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _card(t, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('启用网页视图',
                          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: t.labelPrimary)),
                      const SizedBox(height: 3),
                      Text(
                        '启用后，需要内嵌网页的插件会创建系统 WebView。'
                        '仅在打开这类插件时加载，核心界面不使用 WebView。',
                        key: const Key('webview-desc'),
                        style: TextStyle(fontSize: 11.5, height: 1.45, color: t.labelTertiary),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                Switch(
                  key: const Key('webview-switch'),
                  value: _enabled,
                  onChanged: _loading ? null : _setEnabled,
                ),
              ],
            ),
          ),
        ]),
        const SizedBox(height: 14),
        _sectionTitle('这一版能做什么', t),
        _card(t, children: [
          _bullet(t, Icons.public, '显示 http / https 网页', '插件嵌进来的网页会被真正加载：可以滚动、点击、输入。'),
          _bullet(t, Icons.block, '只加载 http 与 https', 'file://、content://、javascript: 一律拦下并显示原因 —— 前两者能读本机私有文件，后者能直接执行脚本。'),
          _bullet(t, Icons.keyboard_return, '网页里能后退就后退', '返回键优先走网页自己的历史；网页没有历史时才把返回交给应用。'),
        ]),
        const SizedBox(height: 14),
        _sectionTitle('这一版不做什么', t),
        _card(t, children: [
          _bullet(t, Icons.no_encryption_outlined, '不注入 JS 桥', '网页拿不到任何通往应用的通道：没有 addJavascriptInterface，就没有"网页调用应用方法"这条路。'),
          _bullet(t, Icons.visibility_off_outlined, '不把页面内容回传给模型', '这一版只做「显示 + 用户交互」。浏览器自动化（读页面、代点）是下一轮的事。'),
          _bullet(t, Icons.memory, '不影响没有网页的界面', '会话、设置、插件页都不经过 WebView；关掉这个开关时，连实例都不会创建（不是创建后隐藏）。'),
        ]),
        const SizedBox(height: 14),
        _sectionTitle('状态', t),
        _card(t, children: [
          _kv(t, '当前状态', _loading ? '读取中…' : (_enabled ? '已启用' : '已关闭（默认）')),
          _kv(t, '存储位置',
              _store.persistent ? 'filesDir/${SettingsKeys.fileName}' : '仅内存（没有本地存储通道）'),
          _kv(t, '设置键', SettingsKeys.webviewEnabled),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 4, 14, 12),
            child: Text(
              _enabled
                  ? '关掉之后，下一次界面刷新就会退回「不支持内嵌网页」的占位块。'
                  : '开关关闭时，插件里的网页会显示成一块说明清楚的占位（零 WebView）。',
              style: TextStyle(fontSize: 11, height: 1.45, color: t.labelTertiary),
            ),
          ),
        ]),
      ],
    );
  }

  Widget _card(DshTokens t, {required List<Widget> children}) {
    return Container(
      decoration: BoxDecoration(
        color: t.bgLayer2,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: t.borderL1),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
    );
  }

  Widget _sectionTitle(String text, DshTokens t) {
    return Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 6),
      child: Text(text, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: t.labelTertiary)),
    );
  }

  Widget _bullet(DshTokens t, IconData icon, String title, String detail) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 15, color: t.labelSecondary),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: TextStyle(fontSize: 12.5, color: t.labelPrimary)),
                const SizedBox(height: 2),
                Text(detail, style: TextStyle(fontSize: 11, height: 1.45, color: t.labelTertiary)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _kv(DshTokens t, String key, String value) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 4),
      child: Row(
        children: [
          Expanded(child: Text(key, style: TextStyle(fontSize: 12, color: t.labelSecondary))),
          Text(value, style: TextStyle(fontSize: 12, color: t.labelPrimary)),
        ],
      ),
    );
  }
}
