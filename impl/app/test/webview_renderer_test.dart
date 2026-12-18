// SPDX-License-Identifier: AGPL-3.0-only
/// 网页视图（`t:'webview'`）的渲染契约。
///
/// 这一组用例回答的是三件事，而且都用**真的 IR JSON**（与设备上拿到的那份数据
/// 同形状），不用内部字段：
///
///   1. 插件打开时，节点真的被交给原生 PlatformView，传下去的是 url / 标题 /
///      白名单，并且带一个稳定的 key（否则每次重建都会新建 WebView，滚动位置与
///      登录态全丢）；
///   2. 插件关闭时（`webviewAllowed: false`）**不创建** —— 没有构造器调用、
///      没有 AndroidView，只有一句"已关闭"。这是"不是创建后隐藏"的直接证据；
///   3. 非 http(s) 地址一律错误页：`file://` 能读应用私有目录、`javascript:`
///      能直接执行脚本，都不该进 WebView。
///
/// 默认构造器（真 `AndroidView`）单独断言 `viewType` 与 `creationParams` ——
/// 参数写错的表现是"网页一片空白"，而那种问题在真机上极难定位。
library webview_renderer_test;

import 'package:dsh_native/ir.dart';
import 'package:dsh_native/renderer.dart';
import 'package:dsh_native/slots.dart';
import 'package:dsh_native/theme.dart';
import 'package:dsh_native/webview_gate.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show StandardMessageCodec;
import 'package:flutter_test/flutter_test.dart';

IrNode node(Map<String, dynamic> json) => IrNode.fromJson(json);

/// 一个插件嵌进来的网页（`src/ir.mjs` 在开关打开时产出的形状）。
Map<String, dynamic> webviewJson({
  String id = 'w1',
  String url = 'https://example.com/doc',
  String? title = '示例文档',
  Map<String, dynamic>? layout,
}) =>
    {
      'id': id,
      't': 'webview',
      'tag': 'iframe',
      'url': url,
      'frameMode': 'webview',
      'frameHost': 'example.com',
      if (title != null) 'frameTitle': title,
      'allows': ['http', 'https'],
      if (layout != null) 'layout': layout,
    };

Widget host(IrNode n, {WebviewViewBuilder? builder, bool allowed = true}) => MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: IrRenderer(theme: IrTheme.light, webviewBuilder: builder, webviewAllowed: allowed).build(n),
        ),
      ),
    );

void main() {
  setUp(resetWebviewGate);
  tearDown(resetWebviewGate);

  group('插件打开：交给原生 WebView', () {
    testWidgets('t:webview 交给构造器，url / 标题 / 白名单原样传下去', (tester) async {
      final seen = <WebviewRequest>[];
      await tester.pumpWidget(host(
        node(webviewJson()),
        builder: (req) {
          seen.add(req);
          return const SizedBox(key: Key('fake-webview'), width: 200, height: 120);
        },
      ));

      expect(seen, hasLength(1));
      expect(seen.single.url, 'https://example.com/doc');
      expect(seen.single.title, '示例文档');
      expect(seen.single.allows, ['http', 'https']);
      expect(find.byKey(const Key('fake-webview')), findsOneWidget);
      // 节点级 key：同一个节点重建时复用同一个 PlatformView。
      expect(find.byKey(const Key('ir-webview-w1')), findsOneWidget);
    });

    testWidgets('默认构造器是真 AndroidView，viewType 与 creationParams 对得上', (tester) async {
      // 写错一个字符的表现是"网页永远空白"，所以这里把契约钉死。
      //
      // 0.1.41 起 `defaultWebviewView` 返回的是 `WebviewPlatformView` 而不是裸
      // `AndroidView`：`creationParams` 只在创建时读一次，而"换地址"（页内导航
      // 之后插件改 src、用户按后退）必须走通道命令，不能靠重建 PlatformView
      // （重建 = 新 WebView = 页面重载 + 登录态丢失）。所以这里 pump 一次，
      // 断言**真正喂给 AndroidView 的那几个值**，比断言 widget 的类型更有意义。
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: defaultWebviewView(const WebviewRequest(
            url: 'https://a.example/x',
            title: '标题',
            allows: ['http', 'https'],
          )),
        ),
      ));
      final view = tester.widget<AndroidView>(find.byType(AndroidView));
      expect(view.viewType, 'ai.dsh/webview');
      final params = view.creationParams as Map;
      expect(params['url'], 'https://a.example/x');
      expect(params['title'], '标题');
      expect(params['allows'], ['http', 'https']);
      expect(view.creationParamsCodec, isA<StandardMessageCodec>());
    });

    testWidgets('空 url 不交给构造器，画可读错误页', (tester) async {
      var calls = 0;
      await tester.pumpWidget(host(
        node({'id': 'w2', 't': 'webview', 'tag': 'iframe'}),
        builder: (_) {
          calls += 1;
          return const SizedBox.shrink();
        },
      ));
      expect(calls, 0, reason: '没有地址就不该创建 WebView');
      expect(find.text('这个网页地址不能加载'), findsOneWidget);
      expect(find.byKey(const Key('ir-webview-notice-w2')), findsOneWidget);
    });
  });

  group('插件关闭：不创建实例', () {
    testWidgets('webviewAllowed=false 时构造器一次都不调用，改成「已关闭」', (tester) async {
      var calls = 0;
      await tester.pumpWidget(host(
        node(webviewJson()),
        allowed: false,
        builder: (_) {
          calls += 1;
          return const SizedBox.shrink();
        },
      ));

      expect(calls, 0, reason: '关掉插件 = 不创建 WebView（不是创建后隐藏）');
      expect(find.text('网页视图已关闭'), findsOneWidget);
      expect(find.byKey(const Key('ir-webview-notice-w1')), findsOneWidget);
      expect(find.byType(AndroidView), findsNothing);
    });

    testWidgets('SlotHost 读全局闸门：关着时同样不创建', (tester) async {
      kWebviewEnabled.value = false;
      final bundle = SlotBundle(
        plugin: 'test',
        // 带 layout：真机上这个宽度来自插件 CSS，测试里补上，否则 PlatformView
        // 与提示条的父级都是无界约束（Row 的 mainAxisSize.min）。
        slots: {
          'sidebar.bottom': node(webviewJson(id: 'w3', layout: {'width': 300, 'height': 150})),
        },
        errors: const [],
      );
      var calls = 0;
      // SlotHost 内部自己建 IrRenderer，所以这里用一个探针 widget 不方便 ——
      // 断言"没有 AndroidView"就够：那条路径就是创建 WebView 的唯一入口。
      Widget page() => MaterialApp(
            home: Scaffold(body: SlotHost(bundle: bundle, name: 'sidebar.bottom')),
          );
      await tester.pumpWidget(page());
      expect(calls, 0);
      expect(find.byType(AndroidView), findsNothing);
      expect(find.text('网页视图已关闭'), findsOneWidget);

      // 打开之后同一个 bundle 就会走真正的构建路径（这里是真 AndroidView）。
      kWebviewEnabled.value = true;
      await tester.pumpWidget(page());
      expect(find.text('网页视图已关闭'), findsNothing);
      expect(find.byType(AndroidView), findsOneWidget);
    });
  });

  group('scheme 白名单：不该加载的地址一律错误页', () {
    for (final entry in <String, String>{
      'file://': 'file:///data/data/ai.dsh.probe/files/.credentials.yaml',
      'javascript:': 'javascript:alert(1)',
      'content://': 'content://com.android.providers.media.documents/document/1',
    }.entries) {
      testWidgets('${entry.key} 地址不创建 WebView', (tester) async {
        var calls = 0;
        await tester.pumpWidget(host(
          node(webviewJson(id: 'w4', url: entry.value, title: null)),
          builder: (_) {
            calls += 1;
            return const SizedBox.shrink();
          },
        ));
        expect(calls, 0, reason: '${entry.key} 不许进 WebView');
        expect(find.text('这个网页地址不能加载'), findsOneWidget);
        expect(find.textContaining(entry.key.split(':').first), findsOneWidget);
      });
    }

    testWidgets('白名单里没有 http 时连 http 也挡掉（不信任上游）', (tester) async {
      var calls = 0;
      // url 是 http，白名单只有 https：渲染器必须**不信任上游**地挡掉。
      final n = node({...webviewJson(url: 'http://example.com/plain'), 'allows': ['https']});
      await tester.pumpWidget(host(
        n,
        builder: (_) {
          calls += 1;
          return const SizedBox.shrink();
        },
      ));
      expect(calls, 0);
      expect(find.textContaining('只允许 https'), findsOneWidget);
    });
  });

  group('IR 解析', () {
    test('url / frameTitle / allows 从 JSON 读进来，缺 allows 时按契约默认', () {
      final n = node(webviewJson());
      expect(n.type, 'webview');
      expect(n.url, 'https://example.com/doc');
      expect(n.frameTitle, '示例文档');
      expect(n.allows, ['http', 'https']);

      final bare = node({'id': 'w5', 't': 'webview', 'url': 'https://x.example'});
      expect(bare.allows, ['http', 'https'], reason: '缺 allows 不是"什么都不许"');
      expect(bare.frameTitle, isNull);
    });
  });
}
