// SPDX-License-Identifier: AGPL-3.0-only
/// 「网页视图」这个内置插件的设置面。
///
/// 三件事必须钉住，它们分别是三个用户的真实问题：
///
///   1. **它在哪**：插件页 →「内置插件配置」里第 6 项，标题「网页视图」。找不到
///      就等于这个功能不存在；
///   2. **默认是什么**：关闭。零 WebView 是默认态，不是"打开之后才关"；
///   3. **改了之后落到哪**：`filesDir/settings.json` 的 `plugins.webview.enabled`
///      —— 与 Node 侧 `src/webview/policy.mjs` 读的是**同一个键**。测试断言的是
///      这个键名本身：改名会让序列化永远读不到开关（表现为"开关点了没反应"）。
library webview_settings_test;

import 'package:dsh_native/plugin_center.dart';
import 'package:dsh_native/settings_prefs.dart';
import 'package:dsh_native/webview_gate.dart';
import 'package:dsh_native/webview_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Widget host(Widget child) => MaterialApp(home: child);

void main() {
  setUp(resetWebviewGate);
  tearDown(resetWebviewGate);

  testWidgets('「内置插件配置」第 6 项是网页视图，说明写清"只在打开这类插件时加载"', (tester) async {
    await tester.binding.setSurfaceSize(const Size(820, 2400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    // 没有运行时：内置项是静态表，配置服务缺失也要看得见（这正是它的分工）。
    await tester.pumpWidget(host(const PluginCenterScreen()));
    await tester.pump();

    final item = kBuiltinConfigItems.firstWhere((i) => i.id == 'webview');
    expect(item.title, '网页视图');
    expect(item.description, contains('仅在打开这类插件时加载，核心界面不使用 WebView'));
    expect(item.description, contains('默认关闭'));
    expect(item.order, greaterThan(50), reason: '排在「手机助手」之后');
    expect(find.byKey(const Key('builtin-webview')), findsOneWidget);
    expect(find.text('网页视图'), findsOneWidget);

    // 六项都在（前四项是上游 id，后两项是本项目自己的）。
    expect(kBuiltinConfigItems.length, 6);
  });

  testWidgets('点进「网页视图」是设置页（有真开关），不是只读详情', (tester) async {
    await tester.binding.setSurfaceSize(const Size(820, 2400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    // 注入内存 store：测试里没有 `ai.dsh/host` 通道，真 store 的 load() 会一直等
    // 那个不存在的 `paths` 回调（真机上它存在）。
    await tester.pumpWidget(host(PluginCenterScreen(settingsStore: SettingsStore(persist: false))));
    await tester.pump();

    await tester.tap(find.byKey(const Key('builtin-webview')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('webview-page')), findsOneWidget);
    expect(find.byKey(const Key('webview-switch')), findsOneWidget);
    // 默认关闭：开关是关的。
    final sw = tester.widget<Switch>(find.byKey(const Key('webview-switch')));
    expect(sw.value, isFalse, reason: '零 WebView 是默认态');
    // 状态区在页面下半部分（ListView 只建可见项），滚下去再断言。
    await tester.drag(find.byKey(const Key('webview-page')), const Offset(0, -700));
    await tester.pumpAndSettle();
    expect(find.text('已关闭（默认）'), findsOneWidget);
  });

  testWidgets('打开开关：写 plugins.webview.enabled，并立刻更新 Dart 侧闸门', (tester) async {
    final store = SettingsStore(persist: false);
    await tester.pumpWidget(host(WebviewScreen(store: store)));
    await tester.pumpAndSettle();

    expect(kWebviewEnabled.value, isFalse);

    await tester.tap(find.byKey(const Key('webview-switch')));
    await tester.pumpAndSettle();

    // 键名就是契约：Node 侧 `WEBVIEW_SETTINGS_KEY` 逐字相同。
    expect(SettingsKeys.webviewEnabled, 'plugins.webview.enabled');
    expect(store.value(SettingsKeys.webviewEnabled), 'true');
    expect(store.boolOf(SettingsKeys.webviewEnabled), isTrue);
    expect(kWebviewEnabled.value, isTrue, reason: '闸门要跟着走，否则要等下次启动才生效');
    expect(find.text('已启用'), findsOneWidget);

    // 再关回去：必须真的变回 false（"关掉时保持现有占位"靠的就是这个值）。
    await tester.tap(find.byKey(const Key('webview-switch')));
    await tester.pumpAndSettle();
    expect(store.boolOf(SettingsKeys.webviewEnabled), isFalse);
    expect(kWebviewEnabled.value, isFalse);
    expect(find.text('已关闭（默认）'), findsOneWidget);
  });

  testWidgets('页面上写明安全边界：只 http/https、不注入 JS 桥、不回读内容', (tester) async {
    await tester.binding.setSurfaceSize(const Size(820, 2400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(host(const WebviewScreen(store: null)));
    await tester.pumpAndSettle();

    expect(find.textContaining('只加载 http 与 https'), findsOneWidget);
    expect(find.textContaining('不注入 JS 桥'), findsOneWidget);
    expect(find.textContaining('不把页面内容回传给模型'), findsOneWidget);
    expect(find.textContaining('连实例都不会创建'), findsOneWidget);
  });
}
