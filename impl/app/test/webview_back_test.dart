// SPDX-License-Identifier: AGPL-3.0-only
/// 网页视图「返回键」的 Dart 侧接线（`webview_back.dart`）。
///
/// 这一组用例钉的是**分派**，不是 UI：
///
/// ```dart
/// 原生 back  →  handleWebviewBackRequest(viewId)
///               →  kWebviewBackRouter（生产 = 桥的 {t:'webview', op:'back'}）
///               →  {handled, fallback: native|flutter, reason}
/// ```
///
/// 为什么值得单独测：这两档（`native` vs `flutter`）错了的表现分别是
/// 「按返回把插件面板关了，网页没退」和「按返回退了一页，历史从此刻开始对不齐」。
/// 两者都要真机才能看出来，而映射本身是个纯函数。
library webview_back_test;

import 'package:dsh_native/webview_back.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  tearDown(() => setWebviewBackRouter(null));

  group('handleWebviewBackRequest（原生调用入口）', () {
    test('没有桥：如实回 native，不把返回键吞掉', () async {
      final reply = await handleWebviewBackRequest('n19/0');
      expect(reply['handled'], isFalse);
      expect(reply['fallback'], 'native');
      expect(reply['reason'], 'no-bridge');
    });

    test('viewId 空：回 no-view（同样走原生后退）', () async {
      final reply = await handleWebviewBackRequest('   ');
      expect(reply['handled'], isFalse);
      expect(reply['reason'], 'no-view');
      expect(reply['fallback'], 'native');
    });

    test('插件接住：handled=true，且不带 fallback（原生什么都不做）', () async {
      setWebviewBackRouter((viewId) async {
        expect(viewId, 'n19/0');
        return const WebviewBackOutcome.handled();
      });
      final reply = await handleWebviewBackRequest('n19/0');
      expect(reply, {'handled': true});
    });

    test('路由器抛错：退化成原生后退，不往 MethodChannel 抛 error', () async {
      setWebviewBackRouter((_) async => throw StateError('socket gone'));
      final reply = await handleWebviewBackRequest('n19/0');
      expect(reply['handled'], isFalse);
      expect(reply['fallback'], 'native');
      expect(reply['reason'].toString(), contains('socket gone'));
    });
  });

  group('outcomeOfBackFrame（桥回包的映射）', () {
    test('handled=true → 插件已经退了', () {
      final outcome = outcomeOfBackFrame({
        't': 'webview',
        'op': 'back',
        'v': {'handled': true, 'code': null, 'slot': 'sidebar.right.pane.tab', 'index': 0},
      });
      expect(outcome.handled, isTrue);
      expect(outcome.toJson(), {'handled': true});
    });

    test('at-start → 交回 Flutter（插件在第一页，不能替它退）', () {
      final outcome = outcomeOfBackFrame({
        't': 'webview',
        'v': {'handled': false, 'code': 'at-start'},
      });
      expect(outcome.handled, isFalse);
      expect(outcome.fallback, WebviewBackFallback.flutter);
      expect(outcome.reason, 'at-start');
    });

    test('no-controller → 原生 goBack（这块视图没有插件那份历史）', () {
      final outcome = outcomeOfBackFrame({
        't': 'webview',
        'v': {'handled': false, 'code': 'no-controller'},
      });
      expect(outcome.fallback, WebviewBackFallback.native);
    });

    test('plugin-threw / 认不出的 code / 没有 v → 一律原生 goBack（保守兜底）', () {
      expect(
        outcomeOfBackFrame({'t': 'webview', 'v': {'handled': false, 'code': 'plugin-threw'}}).fallback,
        WebviewBackFallback.native,
      );
      expect(
        outcomeOfBackFrame({'t': 'webview', 'v': {'handled': false, 'code': '将来加的新码'}}).fallback,
        WebviewBackFallback.native,
      );
      expect(
        outcomeOfBackFrame({'t': 'webview'}).fallback,
        WebviewBackFallback.native,
        reason: '回包少字段时不能崩，也不能吞掉返回键',
      );
    });
  });
}
