// 本轮新增的原生渲染能力：可编辑区域（含 150ms 防抖）、拖拽、iframe 占位。
//
// 三组用例都从 IR JSON 出发（与设备上拿到的那份数据同形状），断言的是
// "用户看得见/摸得到"的结果 + "回传给 JS 的那条事件"，不是内部字段。
import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/ir.dart';
import 'package:dsh_native/renderer.dart';
import 'package:dsh_native/theme.dart';

Widget host(IrNode node, {void Function(String, Map<String, dynamic>?)? onPayload}) {
  return MaterialApp(
    home: Scaffold(
      body: Align(
        alignment: Alignment.topLeft,
        child: IrRenderer(theme: IrTheme.light, onEventPayload: onPayload).build(node),
      ),
    ),
  );
}

IrNode node(Map<String, dynamic> json) => IrNode.fromJson(json);

void main() {
  group('可编辑区域', () {
    testWidgets('textarea 渲染成多行输入框，输入 150ms 后按 eventId 回传值', (tester) async {
      final events = <MapEntry<String, Map<String, dynamic>?>>[];
      final ir = node({
        'id': 'n5',
        't': 'input',
        'tag': 'textarea',
        'value': '初始',
        'multiline': true,
        'rows': 4,
        'placeholder': '说点什么',
        'on': {'input': 'n5:onInput'},
      });
      await tester.pumpWidget(host(ir, onPayload: (id, data) => events.add(MapEntry(id, data))));

      final field = tester.widget<TextField>(find.byKey(const Key('ir-input-field-n5')));
      expect(field.maxLines, isNull, reason: 'textarea 必须多行（maxLines:null）');
      expect(field.minLines, 4);
      expect(find.text('说点什么'), findsOneWidget, reason: 'placeholder 要显示');

      await tester.enterText(find.byKey(const Key('ir-input-field-n5')), '你好世界');
      // 防抖窗口内不该有回传
      await tester.pump(const Duration(milliseconds: 80));
      expect(events, isEmpty, reason: '150ms 内的输入要合并，不能每个字符一趟往返');

      await tester.pump(kIrInputDebounce + const Duration(milliseconds: 20));
      expect(events.length, 1);
      expect(events.single.key, 'n5:onInput');
      expect(events.single.value?['value'], '你好世界');
    });

    testWidgets('连续输入只回传一次（取最后的值）', (tester) async {
      final events = <Map<String, dynamic>?>[];
      final ir = node({
        'id': 'n6',
        't': 'input',
        'kind': 'text',
        'value': '',
        'on': {'input': 'n6:onInput'},
      });
      await tester.pumpWidget(host(ir, onPayload: (id, data) => events.add(data)));

      final finder = find.byKey(const Key('ir-input-field-n6'));
      await tester.enterText(finder, 'a');
      await tester.pump(const Duration(milliseconds: 40));
      await tester.enterText(finder, 'ab');
      await tester.pump(const Duration(milliseconds: 40));
      await tester.enterText(finder, 'abc');
      await tester.pump(kIrInputDebounce + const Duration(milliseconds: 20));

      expect(events.length, 1);
      expect(events.single?['value'], 'abc');
    });

    testWidgets('没有 onInput 的输入框只读（不让用户往黑洞里打字）', (tester) async {
      final ir = node({'id': 'n7', 't': 'input', 'value': '只读内容'});
      await tester.pumpWidget(host(ir));
      final field = tester.widget<TextField>(find.byKey(const Key('ir-input-field-n7')));
      expect(field.readOnly, isTrue);
      expect(field.onChanged, isNull);
      expect(find.text('只读内容'), findsOneWidget);
    });
  });

  group('拖拽', () {
    IrNode listOf3() => node({
          'id': 'list1',
          't': 'box',
          'layout': {'display': 'flex', 'flexDirection': 'column'},
          'children': [
            for (var i = 0; i < 3; i++)
              {
                'id': 'item$i',
                't': 'box',
                'text': ['A', 'B', 'C'][i],
                'on': {'dragStart': 'item$i:onDragStart', 'drop': 'item$i:onDrop'},
              },
          ],
        });

    testWidgets('长按拖动 A 到 C：回传 fromIndex/toIndex，dataTransfer 明确为 null', (tester) async {
      final events = <MapEntry<String, Map<String, dynamic>?>>[];
      await tester.pumpWidget(host(listOf3(), onPayload: (id, data) => events.add(MapEntry(id, data))));

      final start = tester.getCenter(find.text('A'));
      final target = tester.getCenter(find.text('C'));
      final gesture = await tester.startGesture(start);
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 20));
      await gesture.moveTo(target);
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      final starts = events.where((e) => e.key == 'item0:onDragStart').toList();
      expect(starts, isNotEmpty, reason: '拖起来时要上报 dragStart');
      expect(starts.first.value?['fromIndex'], 0);

      final drops = events.where((e) => e.key == 'item2:onDrop').toList();
      expect(drops, isNotEmpty, reason: '落到 C 上要上报 drop');
      expect(drops.last.value?['fromIndex'], 0);
      expect(drops.last.value?['toIndex'], 2);
      expect(drops.last.value!.containsKey('dataTransfer'), isTrue);
      expect(drops.last.value?['dataTransfer'], isNull, reason: 'DOM 的 dataTransfer 在原生侧没有对应物，明确给 null');
    });

    testWidgets('拖到原位不产生 drop（避免无意义的排序）', (tester) async {
      final events = <String>[];
      await tester.pumpWidget(host(listOf3(), onPayload: (id, _) => events.add(id)));

      // 拖起来之后 overlay 里还有一份 ghost 也写着 'B'，所以取第一个。
      final center = tester.getCenter(find.text('B').first);
      final gesture = await tester.startGesture(center);
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 20));
      await gesture.moveTo(center);
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      expect(events.where((e) => e.contains('onDrop')), isEmpty);
    });
  });

  group('iframe（零 WebView）', () {
    testWidgets('只有 src 的 iframe 画占位块，写明策略与来源域名', (tester) async {
      final ir = node({
        'id': 'n9',
        't': 'iframe',
        'src': 'https://example.com/embed/login',
        'frameMode': 'src',
        'frameHost': 'example.com',
        'frameError': 'zero_webview',
        'frameNote': '零 WebView 策略：本版本不支持内嵌网页',
      });
      await tester.pumpWidget(host(ir));

      expect(find.text('此插件需要内嵌网页（iframe），当前版本不支持'), findsOneWidget);
      expect(find.textContaining('零 WebView 策略'), findsOneWidget);
      expect(find.textContaining('example.com'), findsOneWidget);
      expect(find.byKey(const Key('ir-iframe-placeholder-n9')), findsOneWidget);
    });

    testWidgets('srcdoc 解析出来的内容照常渲染，不显示占位', (tester) async {
      final ir = node({
        'id': 'n10',
        't': 'iframe',
        'frameMode': 'srcdoc',
        'frame': {
          'nodes': [
            {'id': 'f10/1', 't': 'text', 'text': '内嵌文档里的文字'},
          ],
        },
      });
      await tester.pumpWidget(host(ir));
      expect(find.text('内嵌文档里的文字'), findsOneWidget);
      expect(find.text('此插件需要内嵌网页（iframe），当前版本不支持'), findsNothing);
    });

    testWidgets('空 iframe 也给一句原因，不留白', (tester) async {
      final ir = node({
        'id': 'n11',
        't': 'iframe',
        'frameMode': 'empty',
        'frameError': 'no_content',
        'frameNote': 'iframe 没有内容（既无 srcDoc 也无 src）',
      });
      await tester.pumpWidget(host(ir));
      expect(find.textContaining('iframe 没有内容'), findsOneWidget);
    });
  });
}
