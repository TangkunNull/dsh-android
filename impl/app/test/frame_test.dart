/// iframe srcdoc：JS 侧已经把它解析成 styled IR，这里只验证原生侧把它装进
/// 一个能滚动的裁剪框，而不是继续显示「不可用」。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/ir.dart';
import 'package:dsh_native/renderer.dart';

Widget host(IrNode node) => MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: IrRenderer().build(node),
        ),
      ),
    );

IrNode node(Map<String, dynamic> j) => IrNode.fromJson(j);

Map<String, dynamic> iframe({Map<String, dynamic>? frame}) => {
      'id': 'ifr',
      't': 'iframe',
      'tag': 'iframe',
      'layout': {'width': 320.0, 'height': 180.0},
      'frame': frame,
    };

void main() {
  test('frame 子树被解析成 IrNode，而不是留在 Map 里', () {
    final n = node(iframe(frame: {
      'nodes': [
        {
          'id': 'fifr/0',
          't': 'box',
          'tag': 'div',
          'layout': {'display': 'block', 'padding': [12.0, 12.0, 12.0, 12.0]},
          'children': [
            {'id': 'fifr/0/0', 't': 'box', 'tag': 'h3', 'text': 'Hello frame'},
          ],
        },
      ],
      'bg': {'raw': '#0b1020'},
    }));
    expect(n.frame, hasLength(1));
    expect(n.frame.first.children.first.text, 'Hello frame');
    expect(n.frameBg['raw'], '#0b1020');
  });

  testWidgets('有 frame 时渲染里面的文本，尺寸取自 iframe 节点', (tester) async {
    final n = node(iframe(frame: {
      'nodes': [
        {'id': 'fifr/0', 't': 'box', 'tag': 'p', 'text': 'inside the frame'},
      ],
    }));
    await tester.pumpWidget(host(n));
    expect(tester.takeException(), isNull);
    expect(find.text('inside the frame'), findsOneWidget);
    final size = tester.getSize(find.byType(SingleChildScrollView));
    expect(size.width, 320);
    expect(size.height, 180);
  });

  testWidgets('frame 的背景色用在容器上（body{background} 不会丢）', (tester) async {
    final n = node(iframe(frame: {
      'nodes': [
        {'id': 'fifr/0', 't': 'box', 'tag': 'p', 'text': 'x'},
      ],
      'bg': {'raw': '#0b1020'},
    }));
    await tester.pumpWidget(host(n));
    final box = tester.widget<Container>(
      find.ancestor(of: find.byType(SingleChildScrollView), matching: find.byType(Container)).first,
    );
    final deco = box.decoration as BoxDecoration?;
    expect(deco?.color, const Color(0xFF0B1020));
  });

  testWidgets('没有 frame 内容（外链 src / 空 srcdoc）给「零 WebView」占位说明', (tester) async {
    // 这一条以前断言的是通用的「iframe 区域在移动端不可用」。那句话把
    // "产品策略不支持" 说成了 "暂时坏了" —— 读的人会一直等一个不会来的实现。
    // 现在占位块要给出结论 + 原因，所以断言也跟着改。
    await tester.pumpWidget(host(node(iframe())));
    expect(find.textContaining('此插件需要内嵌网页（iframe），当前版本不支持'), findsOneWidget);
  });

  testWidgets('外链 src 的 iframe：占位块里写明来源域名与零 WebView 策略', (tester) async {
    final n = node({
      'id': 'ifr2',
      't': 'iframe',
      'tag': 'iframe',
      'src': 'https://example.com/x',
      'frameMode': 'src',
      'frameHost': 'example.com',
      'frameError': 'zero_webview',
      'frameNote': '零 WebView 策略：本版本不支持内嵌网页',
    });
    await tester.pumpWidget(host(n));
    expect(find.textContaining('零 WebView 策略'), findsOneWidget);
    expect(find.textContaining('example.com'), findsOneWidget);
    // 不能出现空白框以外的东西：没有 frame 子树，也就没有任何内嵌内容被渲染。
    expect(find.byType(SingleChildScrollView), findsNothing);
  });

  testWidgets('frame 里的节点可以嵌套滚动，不会撑破外层', (tester) async {
    final rows = List.generate(
      60,
      (i) => {'id': 'fifr/0/$i', 't': 'text', 'text': 'row $i'},
    );
    final n = node(iframe(frame: {
      'nodes': [
        {'id': 'fifr/0', 't': 'box', 'tag': 'div', 'children': rows},
      ],
    }));
    await tester.pumpWidget(host(n));
    expect(tester.takeException(), isNull);
    expect(find.byType(SingleChildScrollView), findsOneWidget);
    expect(tester.getSize(find.byType(SingleChildScrollView)).height, 180);
  });
}
