/// 插件详情页（任务 #10）的界面测试。
///
/// 这一页回答三件事，测试也按这个分：
///
///   1. **按组件开关**：每个组件一行开关，载荷是
///      `pluginManager/setPluginEnabled {id, enabled}`（`id` 是上游 `rowId`，
///      不是 `entryId`）；成功后必须刷新并说清「要不要重启」。
///   2. **版本与更新**：进详情就查 `pluginManager/listVersions {name}`；
///      有新版本时给「可更新到 x.y.z」，点更新发
///      `pluginManager/updateBundle {name, version, options:{registry, requestId}}`。
///   3. 失败不吞：`readBundleDetail` / `listVersions` / 更新各自的失败都要带
///      `code` + 原文。
library plugin_detail_test;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/harness_client.dart';
import 'package:dsh_native/plugin_api.dart';
import 'package:dsh_native/plugin_console.dart';
import 'package:dsh_native/unix_bridge.dart' show HarnessCommandError;

/// 按 `t/op`（RPC 用 `rpc/ns.method`）取回复的假桥。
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

const Map<String, dynamic> kWhale = {
  'name': 'dsh-plugin-whale-pet',
  'title': '鲸鱼宠物',
  'description': '一只会游泳的鲸鱼',
  'version': '0.2.9',
  'availability': 'profile',
  'enabled': true,
  'installed': true,
  'removable': true,
  'source': 'dsh-plugin-whale-pet@^0.2.9',
  'parts': {'total': 2, 'running': 1, 'failed': 0, 'off': 1},
};

Map<String, dynamic> detailReply() => {
      't': 'plugins',
      'op': 'detail',
      'v': {
        ...kWhale,
        'partList': [
          {
            'entryId': 'include:whale',
            'moduleName': 'whale-pet',
            'title': '鲸鱼',
            'id': 'row-whale',
            'enabled': true,
            'state': 'running',
          },
          {
            'entryId': 'include:whale-tools',
            'moduleName': 'whale-pet/tools',
            'title': '鲸鱼工具',
            'id': 'row-tools',
            'enabled': false,
            'state': 'off',
          },
        ],
      },
    };

Map<String, dynamic> rpcReply(String ns, String method, Object? v) => {
      't': 'rpc',
      'ns': ns,
      'method': method,
      'v': v,
    };

Map<String, dynamic> versionsListed() => rpcReply('pluginManager', 'listVersions', {
      'status': 'listed',
      'installed': '0.2.9',
      'registry': 'https://registry.npmjs.org/',
      'attempts': [
        {'registry': 'https://registry.npmjs.org/'},
      ],
      'versions': [
        {
          'version': '0.3.0',
          'publishedAt': '2026-05-01T00:00:00.000Z',
          'tags': ['latest'],
          'prerelease': false,
          'bundle': true,
        },
        {
          'version': '0.24.0',
          'tags': <String>[],
          'prerelease': false,
          'bundle': true,
          'incompatible': {
            'name': 'dsh-plugin-whale-pet',
            'version': '0.24.0',
            'runtimeVersion': '0.1.32',
            'requirements': {'engines.dsh': '^0.2.0'},
          },
        },
      ],
      'omitted': 0,
    });

Widget host(Widget child) => MaterialApp(home: child);

Future<void> pumpDetail(WidgetTester tester, HarnessBridge bridge, {Size size = const Size(820, 1600)}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(host(BundleDetailPage(api: PluginApi(bridge), name: 'dsh-plugin-whale-pet')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('组件开关发出 setPluginEnabled {id, enabled}，说清要不要重启并刷新', (tester) async {
    final bridge = FakeBridge({
      'plugins/detail': detailReply(),
      'rpc/pluginManager.readBundleDetail': rpcReply('pluginManager', 'readBundleDetail', {
        'status': 'found',
        'origin': 'readme',
        'path': 'README.md',
        'markdown': '# 鲸鱼宠物\n\n一只会游泳的鲸鱼。\n\n## License: MIT',
      }),
      'rpc/pluginManager.listVersions': rpcReply('pluginManager', 'listVersions', {
        'status': 'refused',
        'problem': 'not-updatable',
        'reason': 'not a registry dependency',
        'attempts': <Map<String, dynamic>>[],
      }),
      'plugins/plugin-enabled': {
        't': 'plugins',
        'op': 'plugin-enabled',
        'v': {
          'changed': true,
          'application': 'restart-required',
          'stage': 'enable',
          'restartReason': 'no-hmr',
        },
      },
    });
    await pumpDetail(tester, bridge);

    // 两个组件各一行开关（`rowId` 有值 = 可单独开关）。
    expect(find.byKey(const Key('part-include:whale')), findsOneWidget);
    expect(find.byKey(const Key('part-switch-include:whale')), findsOneWidget);

    await tester.tap(find.byKey(const Key('part-switch-include:whale')));
    await tester.pumpAndSettle();

    final command = bridge.last('plugins/plugin-enabled');
    expect(command, isNotNull, reason: '点组件开关必须真的发命令');
    expect(command!['op'], 'plugin-enabled');
    // 载荷字段是 `pluginId`，值是上游 rowId（不是 entryId）。
    expect(command['pluginId'], 'row-whale');
    expect(command['enabled'], isFalse);

    // 成功之后要说清「需要重启运行时生效」。
    expect(find.textContaining('需要重启运行时生效'), findsOneWidget);
    // 并且重读详情：否则开关位置和真实状态会分叉。
    expect(bridge.count('plugins/detail'), greaterThan(1));
  });

  testWidgets('详情页显示说明（readBundleDetail）与版本状态', (tester) async {
    final bridge = FakeBridge({
      'plugins/detail': detailReply(),
      'rpc/pluginManager.readBundleDetail': rpcReply('pluginManager', 'readBundleDetail', {
        'status': 'found',
        'origin': 'readme',
        'path': 'README.md',
        'markdown': '# 鲸鱼宠物\n\n一只会游泳的鲸鱼，会在画布上吐泡泡。\n',
      }),
      'rpc/pluginManager.listVersions': rpcReply('pluginManager', 'listVersions', {
        'status': 'listed',
        'installed': '0.2.9',
        'registry': 'https://registry.npmjs.org/',
        'versions': <Map<String, dynamic>>[],
        'omitted': 0,
      }),
    });
    await pumpDetail(tester, bridge);

    // 说明：标题井号被去掉，正文还在。
    expect(find.textContaining('一只会游泳的鲸鱼，会在画布上吐泡泡。'), findsOneWidget);
    expect(find.textContaining('包内 README'), findsOneWidget);
    // 没有更新的版本时说的是「已是最新版本」，不是错误。
    expect(find.byKey(const Key('bundle-versions-latest')), findsOneWidget);

    // `listVersions` 的载荷只有 name（options 省略）。
    final versions = bridge.last('rpc/pluginManager.listVersions');
    expect(versions!['args'], {'name': 'dsh-plugin-whale-pet'});
    // `readBundleDetail` 必须带 language（形参必填）。
    final doc = bridge.last('rpc/pluginManager.readBundleDetail');
    expect(doc!['args'], containsPair('name', 'dsh-plugin-whale-pet'));
    expect(doc['args'], containsPair('language', 'zh-CN'));
  });

  testWidgets('有新版本：显示「可更新到」并发出 updateBundle {name, version, options}', (tester) async {
    final bridge = FakeBridge({
      'plugins/detail': detailReply(),
      'rpc/pluginManager.readBundleDetail': rpcReply('pluginManager', 'readBundleDetail', {
        'status': 'none',
      }),
      'rpc/pluginManager.listVersions': versionsListed(),
      'rpc/pluginManager.updateBundle': rpcReply('pluginManager', 'updateBundle', {
        'from': '0.2.9',
        'to': '0.3.0',
        'step': 'install',
        'result': {
          'changed': true,
          'application': 'restart-required',
          'stage': 'install',
          'target': 'dsh-plugin-whale-pet',
          'version': '0.3.0',
          'restartReason': 'no-hmr',
        },
      }),
    });
    await pumpDetail(tester, bridge);

    expect(find.byKey(const Key('bundle-update-available')), findsOneWidget);
    expect(find.text('可更新到 v0.3.0'), findsOneWidget);
    // 不兼容的版本不能当作更新目标，只作为一行说明。
    expect(find.textContaining('不兼容'), findsWidgets);

    await tester.tap(find.byKey(const Key('bundle-update-run')));
    await tester.pump(); // 打开对话框
    await tester.pump(); // 请求发出

    final command = bridge.last('rpc/pluginManager.updateBundle');
    expect(command, isNotNull, reason: '点更新必须真的发 updateBundle');
    final args = Map<String, dynamic>.from(command!['args'] as Map);
    expect(args['name'], 'dsh-plugin-whale-pet');
    expect(args['version'], '0.3.0');
    final options = Map<String, dynamic>.from(args['options'] as Map);
    // 从 listVersions 报的那个注册表装，避免跨源版本错配。
    expect(options['registry'], 'https://registry.npmjs.org/');
    expect('${options['requestId']}'.startsWith('update-'), isTrue);

    await tester.pumpAndSettle();
    expect(find.text('更新完成'), findsOneWidget);
    expect(find.textContaining('请重启 DSH 使更改生效'), findsOneWidget);

    await tester.tap(find.byKey(const Key('bundle-update-close')));
    await tester.pumpAndSettle();
    // 关掉之后重读详情与版本（旧版可能已被装回）。
    expect(bridge.count('rpc/pluginManager.listVersions'), greaterThan(1));
  });

  testWidgets('更新失败把原因说出来（不静默）', (tester) async {
    final bridge = FakeBridge({
      'plugins/detail': detailReply(),
      'rpc/pluginManager.readBundleDetail': rpcReply('pluginManager', 'readBundleDetail', {
        'status': 'none',
      }),
      'rpc/pluginManager.listVersions': versionsListed(),
      'rpc/pluginManager.updateBundle': rpcReply('pluginManager', 'updateBundle', {
        'from': '0.2.9',
        'to': '0.3.0',
        'step': 'check',
        'result': {
          'changed': false,
          'application': 'failed',
          'stage': 'install',
          'target': 'dsh-plugin-whale-pet',
          'error': {'code': 'incompatible-version', 'diagnostic': 'engines.dsh ^0.2.0'},
          'packageResult': {'exitCode': 1, 'kind': 'network', 'output': 'ECONNRESET'},
        },
      }),
    });
    await pumpDetail(tester, bridge);

    await tester.tap(find.byKey(const Key('bundle-update-run')));
    await tester.pump();
    await tester.pump();
    await tester.pumpAndSettle();

    expect(find.text('更新未完成'), findsOneWidget);
    expect(find.textContaining('更新失败'), findsOneWidget);
    expect(find.textContaining('不兼容'), findsWidgets);
  });

  testWidgets('说明读不到：给出 code + 原文，其余部分照常显示', (tester) async {
    final bridge = FakeBridge({
      'plugins/detail': detailReply(),
      'rpc/pluginManager.readBundleDetail':
          HarnessCommandError('plugin-manager/detail-unavailable', 'network unreachable'),
      'rpc/pluginManager.listVersions': rpcReply('pluginManager', 'listVersions', {
        'status': 'refused',
        'problem': 'not-found',
        'reason': 'no such package',
        'attempts': <Map<String, dynamic>>[],
      }),
    });
    await pumpDetail(tester, bridge);

    expect(find.byKey(const Key('bundle-doc-error')), findsOneWidget);
    expect(find.textContaining('plugin-manager/detail-unavailable'), findsOneWidget);
    expect(find.textContaining('network unreachable'), findsOneWidget);
    // 版本区照样显示拒绝原因（不是这一页坏了）。
    expect(find.byKey(const Key('bundle-versions-refused')), findsOneWidget);
    expect(find.textContaining('注册表里没有这个包'), findsOneWidget);
    // 组件列表在多轮请求失败之后仍然在。
    expect(find.byKey(const Key('part-include:whale')), findsOneWidget);
  });

  testWidgets('窄屏 360×640：详情的四段都不溢出', (tester) async {
    final bridge = FakeBridge({
      'plugins/detail': detailReply(),
      'rpc/pluginManager.readBundleDetail': rpcReply('pluginManager', 'readBundleDetail', {
        'status': 'found',
        'origin': 'locale',
        'path': 'docs/zh-CN/detail.md',
        'markdown': '# 鲸鱼\n\n${'很长的说明文字。' * 120}',
      }),
      'rpc/pluginManager.listVersions': versionsListed(),
    });
    await pumpDetail(tester, bridge, size: const Size(360, 640));

    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('bundle-update-run')), findsOneWidget);
    expect(find.byKey(const Key('part-include:whale')), findsOneWidget);
  });

  testWidgets('详情标题回退：@deepseek-ai/dsh-base 显示友好中文名', (tester) async {
    final bridge = FakeBridge({
      'plugins/detail': {
        't': 'plugins',
        'op': 'detail',
        'v': {
          'name': '@deepseek-ai/dsh-base',
          'title': '@deepseek-ai/dsh-base',
          'availability': 'installation',
          'enabled': true,
          'installed': false,
          'parts': {'total': 0, 'running': 0, 'failed': 0, 'off': 0},
        },
      },
      'rpc/pluginManager.readBundleDetail': rpcReply('pluginManager', 'readBundleDetail', {'status': 'none'}),
      'rpc/pluginManager.listVersions': rpcReply('pluginManager', 'listVersions', {
        'status': 'refused',
        'problem': 'not-updatable',
        'reason': 'built-in',
        'attempts': <Map<String, dynamic>>[],
      }),
    });
    await tester.binding.setSurfaceSize(const Size(820, 1600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(host(BundleDetailPage(api: PluginApi(bridge), name: '@deepseek-ai/dsh-base')));
    await tester.pumpAndSettle();

    final appBar = tester.widget<AppBar>(find.byType(AppBar));
    expect((appBar.title as Text).data, 'DSH 基础核心包');
    expect(find.text('DSH 基础核心包'), findsOneWidget);
  });
}
