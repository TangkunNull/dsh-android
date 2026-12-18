/// 插件市场（任务 #9）的界面测试。
///
/// 这一页的 payload 有三条，全部按 typert 的形参名发：
///
/// ```
/// pluginMarket/listIndexes     args {}
/// pluginMarket/search          args {url, query:{text?, sort, offset, limit}}
/// pluginMarket/setIndexes      args {urls}
/// pluginMarket/readEntryDetail args {url, name, version, language}
/// ```
///
/// 安装本身复用 `plugin_console.dart` 的安装框，所以这里断言的是「点市场里的
/// 安装按钮，最终发出去的 `plugins/install` 用的是市场条目给的 spec + registry」。
library market_page_test;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/harness_client.dart';
import 'package:dsh_native/market_page.dart';
import 'package:dsh_native/plugin_api.dart';
import 'package:dsh_native/unix_bridge.dart' show HarnessCommandError;

class FakeBridge implements HarnessBridge {
  final Map<String, Object> replies;
  final List<Map<String, dynamic>> commands = [];

  FakeBridge(this.replies);

  @override
  Stream<Map<String, dynamic>> get events => const Stream<Map<String, dynamic>>.empty();

  @override
  void send(Map<String, dynamic> command) => commands.add(command);

  @override
  void dispose() {}

  @override
  Future<Map<String, dynamic>> request(
    Map<String, dynamic> command, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    commands.add(command);
    final key = keyOf(command);
    final reply = replies[key];
    if (reply == null) throw HarnessCommandError('unknown', 'no canned reply for $key');
    if (reply is Exception) throw reply;
    if (reply is Completer) return Map<String, dynamic>.from(await reply.future as Map);
    return Map<String, dynamic>.from(reply as Map);
  }

  static String keyOf(Map<String, dynamic> command) {
    final t = command['t'];
    if (t == 'rpc') return 'rpc/${command['ns']}.${command['method']}';
    return '$t/${command['op']}';
  }

  Map<String, dynamic>? last(String key) {
    for (final c in commands.reversed) {
      if (keyOf(c) == key) return c;
    }
    return null;
  }

  int count(String key) => commands.where((c) => keyOf(c) == key).length;
}

const String kIndexUrl = 'https://market.example.com/plugins.json';

Map<String, dynamic> rpcReply(String ns, String method, Object? v) => {
      't': 'rpc',
      'ns': ns,
      'method': method,
      'v': v,
    };

Map<String, dynamic> indexesReply({String? error}) => rpcReply('pluginMarket', 'listIndexes', [
      {
        'url': kIndexUrl,
        'title': {'zh': '官方索引', 'en': 'Official index'},
        'description': {'zh': '社区插件', 'en': 'Community plugins'},
        if (error != null) 'error': error,
      },
    ]);

Map<String, dynamic> entryJson() => {
      'name': 'dsh-plugin-whale-pet',
      'title': {'zh': '鲸鱼宠物', 'en': 'Whale pet'},
      'description': {'zh': '一只会游泳的鲸鱼', 'en': 'A swimming whale'},
      'author': 'someone',
      'homepage': 'https://example.com/whale',
      'repository': {'url': 'https://github.com/example/whale'},
      'metadata': {
        'category': 'fun',
        'keywords': ['whale', 'pet'],
        'labels': ['ui'],
      },
      'defaultVersion': '0.3.0',
      'versions': [
        {
          'version': '0.3.0',
          'publishTimestamp': 1777000000,
          'source': {'type': 'npm'},
          'engines': <String, dynamic>{},
          'install': {'spec': 'dsh-plugin-whale-pet@0.3.0', 'registry': 'https://registry.npmjs.org/'},
          'compatibility': {'compatible': true},
        },
        {
          'version': '0.4.0',
          'publishTimestamp': 1778000000,
          'source': {'type': 'npm'},
          'engines': <String, dynamic>{},
          'install': {'spec': 'dsh-plugin-whale-pet@0.4.0'},
          'compatibility': {
            'compatible': false,
            'runtimeVersion': '0.1.32',
            'requirements': {'engines.dsh': '^0.2.0'},
            'exempted': false,
          },
        },
      ],
      'installation': {'status': 'not-installed'},
    };

Map<String, dynamic> searchReply(List<Map<String, dynamic>> entries) =>
    rpcReply('pluginMarket', 'search', {
      'url': kIndexUrl,
      'title': {'zh': '官方索引'},
      'metadata': {'categories': {}, 'labels': {}, 'sortKeys': {}},
      'fetchedAt': 1777000000000,
      'entries': entries,
      'total': entries.length,
      'nextOffset': null,
    });

Widget host(Widget child) => MaterialApp(home: child);

Future<void> pumpMarket(
  WidgetTester tester,
  HarnessBridge? bridge, {
  Size size = const Size(820, 1400),
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(host(PluginMarketPage(api: bridge == null ? null : PluginApi(bridge))));
  await tester.pumpAndSettle();
}

Map<String, dynamic> installStarted(String requestId) => {
      't': 'plugins',
      'op': 'install',
      'v': {'requestId': requestId, 'state': 'running', 'elapsedMs': 0},
    };

Map<String, dynamic> installDone(String requestId) => {
      't': 'plugins',
      'op': 'install-status',
      'v': {
        'requestId': requestId,
        'state': 'done',
        'result': {
          'changed': true,
          'application': 'restart-required',
          'stage': 'install',
          'target': 'dsh-plugin-whale-pet',
          'version': '0.3.0',
          'restartReason': 'no-hmr',
        },
      },
    };

void main() {
  testWidgets('搜索结果渲染索引字段：标题 / 包名 / 作者 / 版本 / 安装口', (tester) async {
    final bridge = FakeBridge({
      'rpc/pluginMarket.listIndexes': indexesReply(),
      'rpc/pluginMarket.search': searchReply([entryJson()]),
    });
    await pumpMarket(tester, bridge);

    expect(find.text('鲸鱼宠物'), findsOneWidget);
    expect(find.text('dsh-plugin-whale-pet'), findsOneWidget);
    expect(find.textContaining('一只会游泳的鲸鱼'), findsOneWidget);
    expect(find.textContaining('作者 someone'), findsOneWidget);
    expect(find.textContaining('v0.3.0'), findsOneWidget);
    expect(find.byKey(const Key('market-install-dsh-plugin-whale-pet')), findsOneWidget);

    // search 的载荷：url + query（sort/offset/limit 是 MarketQuery 的必填字段）。
    final command = bridge.last('rpc/pluginMarket.search');
    expect(command, isNotNull);
    final args = Map<String, dynamic>.from(command!['args'] as Map);
    expect(args['url'], kIndexUrl);
    final query = Map<String, dynamic>.from(args['query'] as Map);
    expect(query['sort'], {'kind': 'relevance'});
    expect(query['offset'], 0);
    expect(query['limit'], 20);
    // 没输入文字时不发 text（模糊匹配空串会等价于「全部」，但那不是我们的语义）。
    expect(query.containsKey('text'), isFalse);
  });

  testWidgets('点「安装」→ 复用安装框，plugins/install 用市场条目给的 spec + registry', (tester) async {
    final bridge = FakeBridge({
      'rpc/pluginMarket.listIndexes': indexesReply(),
      'rpc/pluginMarket.search': searchReply([entryJson()]),
      'plugins/install': installStarted('r1'),
      'plugins/install-status': installDone('r1'),
    });
    await pumpMarket(tester, bridge);

    await tester.tap(find.byKey(const Key('market-install-dsh-plugin-whale-pet')));
    await tester.pumpAndSettle();

    // 安装框里 spec 已经预填成市场条目的 install.spec（不让用户重打一遍包名）。
    expect(find.byKey(const Key('install-spec')), findsOneWidget);
    final field = tester.widget<TextField>(find.byKey(const Key('install-spec')));
    expect(field.controller?.text, 'dsh-plugin-whale-pet@0.3.0');

    await tester.tap(find.byKey(const Key('install-run')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 800));
    await tester.pumpAndSettle();

    final command = bridge.last('plugins/install');
    expect(command, isNotNull, reason: '点安装必须真的发 plugins/install');
    expect(command!['spec'], 'dsh-plugin-whale-pet@0.3.0');
    // 市场条目指定的注册表要透下去：否则装的是另一个源上的同名包。
    expect(command['registry'], 'https://registry.npmjs.org/');
    expect(command['enabled'], isTrue);

    expect(find.text('已安装'), findsOneWidget);
    await tester.tap(find.byKey(const Key('install-close')));
    await tester.pumpAndSettle();
    // 装完重搜：安装状态跟着变。
    expect(bridge.count('rpc/pluginMarket.search'), greaterThan(1));
  });

  testWidgets('详情弹层：readEntryDetail 的四个形参 + 说明摘要 + 许可证', (tester) async {
    final bridge = FakeBridge({
      'rpc/pluginMarket.listIndexes': indexesReply(),
      'rpc/pluginMarket.search': searchReply([entryJson()]),
      'rpc/pluginMarket.readEntryDetail': rpcReply('pluginMarket', 'readEntryDetail', {
        'status': 'found',
        'origin': 'repository',
        'markdown': '# 鲸鱼宠物\n\n一只会游泳的鲸鱼，会在画布上吐泡泡。\n\n**License:** MIT\n',
        'document': 'doc-1',
      }),
    });
    await pumpMarket(tester, bridge);

    await tester.tap(find.byKey(const Key('market-entry-dsh-plugin-whale-pet')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('market-detail-sheet')), findsOneWidget);
    expect(find.textContaining('会在画布上吐泡泡'), findsOneWidget);
    // 许可证：索引格式里没有 license 字段，只能从说明里读出来。
    expect(find.textContaining('MIT'), findsWidgets);
    expect(find.byKey(const Key('market-detail-install')), findsOneWidget);

    final command = bridge.last('rpc/pluginMarket.readEntryDetail');
    final args = Map<String, dynamic>.from(command!['args'] as Map);
    expect(args['url'], kIndexUrl);
    expect(args['name'], 'dsh-plugin-whale-pet');
    // 用的是索引里的默认版本（不是列表里第一个——虽然这里恰好相同）。
    expect(args['version'], '0.3.0');
    // language 是必填形参。
    expect(args['language'], 'zh-CN');
  });

  testWidgets('说明读不到：给出 code + 原文，安装按钮仍在', (tester) async {
    final bridge = FakeBridge({
      'rpc/pluginMarket.listIndexes': indexesReply(),
      'rpc/pluginMarket.search': searchReply([entryJson()]),
      'rpc/pluginMarket.readEntryDetail':
          HarnessCommandError('plugin-market/detail-unavailable', 'reason: network'),
    });
    await pumpMarket(tester, bridge);

    await tester.tap(find.byKey(const Key('market-entry-dsh-plugin-whale-pet')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('market-detail-error')), findsOneWidget);
    expect(find.textContaining('plugin-market/detail-unavailable'), findsOneWidget);
    expect(find.byKey(const Key('market-detail-install')), findsOneWidget);
  });

  testWidgets('索引管理：勾选/取消后 setIndexes 发的是 {urls}', (tester) async {
    final bridge = FakeBridge({
      'rpc/pluginMarket.listIndexes': indexesReply(),
      'rpc/pluginMarket.search': searchReply([entryJson()]),
      'rpc/pluginMarket.setIndexes': rpcReply('pluginMarket', 'setIndexes', null),
    });
    await pumpMarket(tester, bridge);

    await tester.tap(find.byKey(const Key('market-indexes')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('market-index-sheet')), findsOneWidget);
    expect(find.text('官方索引'), findsOneWidget);

    // 添加一个新索引（启用顺序即保存顺序）。
    await tester.enterText(find.byKey(const Key('market-index-url')), 'https://other.example.com/x.json');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('market-index-add')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('market-index-save')));
    await tester.pumpAndSettle();

    final command = bridge.last('rpc/pluginMarket.setIndexes');
    expect(command, isNotNull, reason: '保存索引必须真的发 setIndexes');
    expect(command!['args'], {
      'urls': [kIndexUrl, 'https://other.example.com/x.json'],
    });
  });

  testWidgets('搜索框：输入后防抖一次，text 进 query', (tester) async {
    final bridge = FakeBridge({
      'rpc/pluginMarket.listIndexes': indexesReply(),
      'rpc/pluginMarket.search': searchReply([entryJson()]),
    });
    await pumpMarket(tester, bridge);
    final before = bridge.count('rpc/pluginMarket.search');

    await tester.enterText(find.byKey(const Key('market-search')), '鲸鱼');
    // 防抖 350ms：只等 200ms 时不该发请求。
    await tester.pump(const Duration(milliseconds: 200));
    expect(bridge.count('rpc/pluginMarket.search'), before);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();

    expect(bridge.count('rpc/pluginMarket.search'), before + 1);
    final command = bridge.last('rpc/pluginMarket.search');
    final query = Map<String, dynamic>.from(
      Map<String, dynamic>.from(command!['args'] as Map)['query'] as Map,
    );
    expect(query['text'], '鲸鱼');
  });

  testWidgets('空结果 / 全部索引失败 / 没配索引：三种说法不一样', (tester) async {
    // 空结果
    final emptyBridge = FakeBridge({
      'rpc/pluginMarket.listIndexes': indexesReply(),
      'rpc/pluginMarket.search': searchReply(const []),
    });
    await pumpMarket(tester, emptyBridge);
    expect(find.byKey(const Key('market-empty')), findsOneWidget);

    // 全部索引失败：页面级错误 + 重试
    final errorBridge = FakeBridge({
      'rpc/pluginMarket.listIndexes': indexesReply(error: 'unreachable'),
      'rpc/pluginMarket.search': HarnessCommandError('plugin-market/fetch-failed', 'connect timeout'),
    });
    await tester.pumpWidget(host(const SizedBox.shrink()));
    await tester.pumpWidget(host(PluginMarketPage(api: PluginApi(errorBridge))));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('market-error')), findsOneWidget);
    expect(find.textContaining('plugin-market/fetch-failed'), findsOneWidget);
    expect(find.byKey(const Key('market-retry')), findsOneWidget);

    // 一个索引都没配：给添加入口，不是「没有匹配的插件」
    final noIndexBridge = FakeBridge({
      'rpc/pluginMarket.listIndexes': rpcReply('pluginMarket', 'listIndexes', const []),
    });
    await tester.pumpWidget(host(const SizedBox.shrink()));
    await tester.pumpWidget(host(PluginMarketPage(api: PluginApi(noIndexBridge))));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('market-no-index')), findsOneWidget);
    expect(find.byKey(const Key('market-add-index')), findsOneWidget);
  });

  testWidgets('没有运行时：说未连接', (tester) async {
    await pumpMarket(tester, null);
    expect(find.byKey(const Key('market-offline')), findsOneWidget);
  });

  testWidgets('窄屏 360×640：列表与详情弹层都不溢出', (tester) async {
    final bridge = FakeBridge({
      'rpc/pluginMarket.listIndexes': indexesReply(),
      'rpc/pluginMarket.search': searchReply([entryJson()]),
      'rpc/pluginMarket.readEntryDetail': rpcReply('pluginMarket', 'readEntryDetail', {
        'status': 'found',
        'origin': 'readme',
        'markdown': '# 鲸鱼\n\n${'很长的说明文字。' * 200}',
        'document': 'doc-1',
      }),
    });
    await pumpMarket(tester, bridge, size: const Size(360, 640));

    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('market-results')), findsOneWidget);

    await tester.tap(find.byKey(const Key('market-entry-dsh-plugin-whale-pet')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('market-detail-sheet')), findsOneWidget);
  });
}
