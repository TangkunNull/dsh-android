// SPDX-License-Identifier: AGPL-3.0-only
/// 网页视图的**导航回传**（Flutter 这一端）。
///
/// 原生 WebView 的三条回调（onPageStarted / onPageFinished /
/// doUpdateVisitedHistory）在 `DshWebViewPlatformView` 里被翻译成一条
/// `nav` 通道调用，Dart 侧再把它变成一条插件事件送回去：
///
///   WebviewNav → WebviewRequest.onNav → IrRenderer._webviewNav → onEventPayload
///
/// 这一组用例钉的是后半段（Dart 侧）：事件位选得对不对、载荷字段全不全、
/// 节点 id 变了但 viewId 不变时 key 稳不稳。
///
/// 真机上的前半段（Kotlin 侧）没法在 widget 测试里跑 —— 那需要一块真的
/// PlatformView。这里用一个**假构造器**替代：它能拿到 `WebviewRequest`，
/// 于是可以把"WebView 报了导航"这件事直接注入进来，等价于原生侧的回调。
library webview_nav_test;

import 'package:dsh_native/ir.dart';
import 'package:dsh_native/renderer.dart';
import 'package:dsh_native/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 插件（`sidebar-browser`）的 webview 节点形状：带 viewId 与两个事件位。
Map<String, dynamic> webviewJson({
  String id = 'n25',
  String viewId = 'n19/0',
  String url = 'https://example.com/',
  int? navGen,
  Map<String, dynamic>? on,
}) =>
    {
      'id': id,
      't': 'webview',
      'tag': 'iframe',
      'url': url,
      'frameMode': 'webview',
      'frameHost': 'example.com',
      'allows': ['http', 'https'],
      'viewId': viewId,
      if (navGen != null) 'navGen': navGen,
      'on': on ??
          {
            'load': 'n19:onViewLoad',
            'navigate': 'n19:onViewNavigate',
          },
    };

/// 渲染一个 webview 节点，假构造器在挂载时立刻注入 `nav`。
///
/// 用 `onEventPayload` 收集回传（无载荷事件走 `onEvent`，导航一律带载荷）。
Widget host(
  IrNode n, {
  required List<MapEntry<String, Map<String, dynamic>?>> events,
  WebviewNav? inject,
  bool allowed = true,
}) =>
    MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: IrRenderer(
            theme: IrTheme.light,
            webviewAllowed: allowed,
            onEventPayload: (id, data) => events.add(MapEntry(id, data)),
            webviewBuilder: (req) {
              if (inject != null) req.onNav?.call(inject);
              return const SizedBox(key: Key('fake-webview'), width: 200, height: 120);
            },
          ).build(n),
        ),
      ),
    );

void main() {
  testWidgets('load 事件：finished 走 on.load，载荷带 url / 前进后退 / phase', (tester) async {
    final events = <MapEntry<String, Map<String, dynamic>?>>[];
    await tester.pumpWidget(host(
      IrNode.fromJson(webviewJson()),
      events: events,
      inject: const WebviewNav(
        url: 'https://example.com/second',
        canGoBack: true,
        canGoForward: false,
        title: '第二页',
      ),
    ));

    expect(events, hasLength(1));
    expect(events.single.key, 'n19:onViewLoad', reason: 'finished 对应元素上的 load');
    final p = events.single.value!;
    expect(p['url'], 'https://example.com/second');
    expect(p['canGoBack'], true);
    expect(p['canGoForward'], false);
    expect(p['title'], '第二页');
    expect(p['phase'], 'finished');
  });

  testWidgets('navigate 事件：started / history 走 on.navigate', (tester) async {
    for (final phase in ['started', 'history']) {
      final events = <MapEntry<String, Map<String, dynamic>?>>[];
      await tester.pumpWidget(host(
        IrNode.fromJson(webviewJson()),
        events: events,
        inject: WebviewNav(url: 'https://example.com/$phase', phase: phase),
      ));
      expect(events.single.key, 'n19:onViewNavigate', reason: '$phase 是"地址变了"');
      expect(events.single.value!['phase'], phase);
    }
  });

  testWidgets('没有事件位时不发事件（老 IR / 构建期快照）', (tester) async {
    final events = <MapEntry<String, Map<String, dynamic>?>>[];
    await tester.pumpWidget(host(
      IrNode.fromJson(webviewJson(on: const {})),
      events: events,
      inject: const WebviewNav(url: 'https://example.com/second'),
    ));
    expect(events, isEmpty, reason: '没有处理器的事件只会让桥回 E_NO_HANDLER');
  });

  testWidgets('节点 id 变了但 viewId 不变时，PlatformView 的 key 不变', (tester) async {
    // 插件每次导航都重建 iframe 元素（节点 id 变），viewId 由宿主节点算出（不变）。
    // key 跟着节点 id 变 = 每次导航都新建一块 WebView = 页面重载 + 登录态丢失。
    await tester.pumpWidget(host(IrNode.fromJson(webviewJson(id: 'n25')), events: []));
    expect(find.byKey(const Key('ir-webview-n19/0')), findsOneWidget);

    await tester.pumpWidget(host(IrNode.fromJson(webviewJson(id: 'n33')), events: []));
    expect(find.byKey(const Key('ir-webview-n19/0')), findsOneWidget,
        reason: 'viewId 稳定 ⇒ 复用同一块 PlatformView');
    expect(find.byKey(const Key('ir-webview-n33')), findsNothing);
  });

  testWidgets('WebviewRequest 带着 viewId 与回传口：两者都要进 request', (tester) async {
    WebviewRequest? seen;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: IrRenderer(
          theme: IrTheme.light,
          webviewBuilder: (req) {
            seen = req;
            return const SizedBox(width: 10, height: 10);
          },
        ).build(IrNode.fromJson(webviewJson())),
      ),
    ));
    expect(seen, isNotNull);
    expect(seen!.viewId, 'n19/0');
    expect(seen!.onNav, isNotNull, reason: '假构造器靠它注入"原生 WebView 报了导航"');
  });

  test('IR 解析：viewId 从 JSON 读进来，缺失时退回 null', () {
    expect(IrNode.fromJson(webviewJson()).viewId, 'n19/0');
    expect(IrNode.fromJson({
      'id': 'w9',
      't': 'webview',
      'url': 'https://x.example',
    }).viewId, isNull);
  });

  testWidgets('disabled 的按钮：视觉降级且不派发点击', (tester) async {
    // IR 里的 `disabled` 来自插件（`disabled={!frame.canGoBack}`）。CSS 的
    // `:disabled` 伪类我们解析不了，所以渲染器要自己给降级 —— 否则"后退不可用"
    // 这件事在界面上不可见，用户只能靠点了没反应去猜。
    final events = <MapEntry<String, Map<String, dynamic>?>>[];
    final node = IrNode.fromJson({
      'id': 'b1',
      't': 'box',
      'tag': 'button',
      'text': '后退',
      'disabled': true,
      'on': {'press': 'b1:onClick'},
    });
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: IrRenderer(
          theme: IrTheme.light,
          onEventPayload: (id, data) => events.add(MapEntry(id, data)),
        ).build(node),
      ),
    ));
    final opacity = tester.widget<Opacity>(
      find.ancestor(of: find.text('后退'), matching: find.byType(Opacity)).first,
    );
    expect(opacity.opacity, lessThan(1), reason: '禁用态要看得出来');
    await tester.tap(find.text('后退'));
    await tester.pump();
    expect(events, isEmpty, reason: '禁用的按钮不派发 click（与浏览器一致）');
  });

  test('WebviewNav 的载荷形状与 JS 侧 syntheticEvent 对齐', () {
    const nav = WebviewNav(
      url: 'https://a.example/p',
      canGoBack: true,
      canGoForward: true,
      title: 'P',
      phase: 'finished',
    );
    expect(nav.toPayload(), {
      'url': 'https://a.example/p',
      'canGoBack': true,
      'canGoForward': true,
      'title': 'P',
      'phase': 'finished',
    });
  });

  // ── 导航代数（navGen）────────────────────────────────────────────────────
  //
  // 「刷新」与「同一地址的重复上报」在 IR 上完全一样（url 都不变）。原生侧的
  // 判据是：地址**或**代数变化就下发 navigate；两者都不变就忽略。

  test('IR 解析：navGen 读进来，缺失按 0（老 IR）', () {
    expect(IrNode.fromJson(webviewJson(navGen: 3)).navGen, 3);
    expect(IrNode.fromJson(webviewJson()).navGen, 0);
    // 非法值（插件/构建期快照给的字符串）不能把渲染打崩，按 0 处理。
    expect(IrNode.fromJson({...webviewJson(), 'navGen': 'oops'}).navGen, 0);
  });

  testWidgets('navGen 一路带进 WebviewRequest', (tester) async {
    WebviewRequest? seen;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: IrRenderer(
          theme: IrTheme.light,
          webviewBuilder: (req) {
            seen = req;
            return const SizedBox(key: Key('fake-webview'));
          },
        ).build(IrNode.fromJson(webviewJson(navGen: 7))),
      ),
    ));
    expect(seen, isNotNull);
    expect(seen!.navGen, 7);
  });

  testWidgets('同址刷新也会下发 navigate；同址同代忽略', (tester) async {
    // 这条用例是「点刷新没反应」的回归钉子：
    //   旧逻辑只比 url，刷新（url 不变）什么都不做 → WebView 停在旧页面。
    //   新逻辑比 url + navGen，刷新（代数 +1）下发一次 navigate。
    // 同时钉住另一半：同一地址的**重复上报**（url 与代数都没变）必须忽略，
    // 否则每次回传都会再加载一次，插件状态机被自己打成 unknown。
    final calls = <String>[];
    Widget view({required String url, required int gen}) => MaterialApp(
          home: Scaffold(
            body: WebviewPlatformView(
              request: WebviewRequest(url: url, viewId: 'n19/0', navGen: gen),
              navigateOverride: calls.add,
            ),
          ),
        );

    await tester.pumpWidget(view(url: 'https://example.com/', gen: 0));
    expect(calls, isEmpty, reason: '初次创建走 creationParams，不下发 navigate');

    // 刷新：地址不变，代数 0 → 1。
    await tester.pumpWidget(view(url: 'https://example.com/', gen: 1));
    expect(calls, ['https://example.com/'], reason: '刷新必须下发一次');

    // 同一地址、同一代数的重复上报：不能再下发。
    await tester.pumpWidget(view(url: 'https://example.com/', gen: 1));
    expect(calls, hasLength(1), reason: '同一地址的重复上报必须忽略');

    // 第二次刷新：各一次，累计两次。
    await tester.pumpWidget(view(url: 'https://example.com/', gen: 2));
    expect(calls, hasLength(2), reason: '每次刷新各下发一次（不合并、不漏发）');

    // 插件换地址：地址变了也要下发（这条是旧逻辑就有的，别改坏）。
    await tester.pumpWidget(view(url: 'https://example.com/next', gen: 2));
    expect(calls, hasLength(3));
    expect(calls.last, 'https://example.com/next');
  });
}
