/// 设置 →「内置插件」库存页（上游 `dsh-client-ui-settings-plugin-inventory`）测试。
///
/// 这里锁住上游的交互与文案：
///   * 会话插件（默认展开，跟在后面的全局插件默认折叠）；
///   * 卡片标题 / identity chip / 状态 Tag / 展开详情的事实行；
///   * 搜索过滤、预设在其他预设里的匹配提示与跳转；
///   * RPC 缺席时回退 `plugins/list`（只渲染全局插件），以及错误态+重试。
library plugin_inventory_test;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/harness_client.dart';
import 'package:dsh_native/plugin_inventory.dart';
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
    return Map<String, dynamic>.from(reply as Map);
  }

  static String keyOf(Map<String, dynamic> c) {
    if (c['t'] == 'rpc') return 'rpc/${c['ns']}.${c['method']}';
    return '${c['t']}/${c['op']}';
  }
}

Map<String, dynamic> snapshotJson({
  List<Map<String, dynamic>>? entries,
  List<Map<String, dynamic>>? presets,
}) =>
    <String, dynamic>{
      'managementAvailable': true,
      'entries': entries ??
          <Map<String, dynamic>>[
            <String, dynamic>{
              'entryId': 'include:subagent',
              'moduleName': 'dsh-host-subagent',
              'meta': <String, dynamic>{
                'title': <String, String>{'zh': '子智能体', 'en': 'Subagent'},
                'description': <String, String>{'zh': '设置递归层级与模型'},
              },
              'enabled': false,
              'fiberPhase': null,
            },
            <String, dynamic>{
              'entryId': 'include:broken',
              'moduleName': 'dsh-host-broken',
              'meta': <String, dynamic>{
                'title': <String, String>{'zh': '坏组件'},
                'error': 'cannot read package.json',
              },
              'enabled': true,
              'fiberPhase': 'failed',
            },
            <String, dynamic>{
              'entryId': 'plain-module',
              'moduleName': 'dsh-client-plain-module',
              'meta': <String, dynamic>{'title': '纯文本标题', 'description': '描述'},
              'enabled': true,
              'fiberPhase': 'active',
            },
          ],
      'agentPresets': presets ??
          <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 'standard',
              'isDefault': true,
              'rows': <Map<String, dynamic>>[
                <String, dynamic>{
                  'entryId': 'include:subagent',
                  'moduleName': 'dsh-host-subagent',
                  'meta': <String, dynamic>{
                    'title': <String, String>{'zh': '子智能体'},
                  },
                  'enabled': true,
                  'fiberPhase': 'active',
                },
                <String, dynamic>{
                  'entryId': 'include:conditional',
                  'moduleName': 'cond',
                  'meta': <String, dynamic>{'title': '条件组件'},
                  'enabled': 'conditional',
                  'condition': 'env.PROD',
                },
                <String, dynamic>{
                  'entryId': 'include:local',
                  'moduleName': 'dsh-local',
                  'meta': <String, dynamic>{'title': '未启用组件'},
                  'enabled': false,
                  'fiberPhase': null,
                },
              ],
            },
            <String, dynamic>{
              'id': 'minimal',
              'isDefault': false,
              'rows': <Map<String, dynamic>>[
                <String, dynamic>{
                  'entryId': 'include:minimal-only',
                  'moduleName': 'dsh-minimal-only',
                  'meta': <String, dynamic>{'title': '仅在极简'},
                  'enabled': true,
                  'fiberPhase': 'pending',
                },
                <String, dynamic>{
                  'entryId': 'include:subagent-min',
                  'moduleName': 'dsh-host-subagent',
                  'meta': <String, dynamic>{'title': '子智能体'},
                  'enabled': true,
                  'fiberPhase': 'active',
                },
              ],
            },
          ],
    };

PluginInventorySnapshot fakeSnapshot({List<Map<String, dynamic>>? entries, List<Map<String, dynamic>>? presets}) =>
    PluginInventorySnapshot.fromJson(snapshotJson(entries: entries, presets: presets));

Map<String, dynamic> catalogReply(List<Map<String, dynamic>> bundles,
        {List<Map<String, dynamic>> plugins = const []}) =>
    <String, dynamic>{
      't': 'plugins',
      'op': 'list',
      'v': <String, dynamic>{
        'at': 1700000000000,
        'bundles': bundles,
        'plugins': plugins,
        'registries': <String, dynamic>{'registry': null, 'fallbackRegistries': <String>[], 'resolved': null},
      },
    };

Future<void> pumpInventory(
  WidgetTester tester, {
  Future<PluginInventorySnapshot> Function()? loader,
  HarnessBridge? bridge,
  Size size = const Size(420, 1600),
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(12),
        child: PluginInventorySection(loader: loader, bridge: bridge),
      ),
    ),
  ));
}

void main() {
  test('数据形状 / 文案映射逐条照上游', () {
    expect(pluginModuleShortName('@scope/dsh-host-foo'), 'foo');
    expect(pluginModuleShortName('cordis-plugin-bar'), 'bar');
    expect(pluginModuleShortName('dsh-client-baz'), 'baz');
    expect(pluginModuleShortName('@deepseek-ai/dsh-base'), 'base');
    expect(pluginEntrySubtitle('include:whale'), 'whale');
    expect(pluginIdAddsToTitle('include:subagent', '子智能体'), isTrue);
    expect(pluginIdAddsToTitle('子智能体', '子智能体'), isFalse);
    expect(pluginInventoryText(null, '@deepseek-ai/dsh-base').title, kDshBaseDisplayName);
    expect(resolveInventoryText(<String, String>{'en': 'x', 'zh-CN': '中文', 'zh': '简中'}), '简中');
    expect(resolveInventoryText(<String, String>{'en': 'x', 'zh-CN': '中文'}), '中文');
    expect(resolveInventoryText(<String, String>{'en': 'x'}), 'x');
    expect(inventoryPhaseLabel(null), '未运行');
    expect(inventoryPhaseLabel('pending'), '等待依赖');
    expect(inventoryPhaseLabel('loading'), '加载中');
    expect(inventoryPhaseLabel('active'), '运行中');
    expect(inventoryPhaseLabel('failed'), '启动失败');
    expect(inventoryPhaseLabel('unloading'), '卸载中');
    expect(inventoryShowsPhaseDot('pending'), isTrue);
    expect(inventoryShowsPhaseDot('active'), isFalse);

    final payload = snapshotJson();
    final snap = PluginInventorySnapshot.fromJson(payload);
    expect(snap.managementAvailable, isTrue);
    expect(snap.entries.first.entryId, 'include:subagent');
    expect(snap.agentPresets.first.id, 'standard');
    expect(snap.agentPresets.first.isDefault, isTrue);
    expect(snap.agentPresets.first.rows[1].enabledState, 'conditional');
    expect(snap.agentPresets.first.rows[1].condition, 'env.PROD');
    expect(PluginInventorySnapshot.fromJson(const <String, dynamic>{}).agentPresets, isEmpty);
  });

  testWidgets('加载骨架 → 会话插件默认展开、全局插件默认折叠', (tester) async {
    final gate = Completer<PluginInventorySnapshot>();
    await pumpInventory(tester, loader: () => gate.future);
    await tester.pump();

    expect(find.byKey(const Key('plugin-inventory-loading')), findsOneWidget);
    expect(find.text('会话插件'), findsNothing);

    gate.complete(fakeSnapshot());
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('plugin-inventory-loading')), findsNothing);
    expect(find.text('会话插件'), findsOneWidget);
    expect(find.text('由 Agent 预设按会话组成'), findsOneWidget);
    expect(find.text('全局插件'), findsOneWidget);
    expect(find.text('系统与所有会话共用'), findsOneWidget);
    // 预设切换器默认选中 isDefault 的 standard，文案带「（默认）」。
    expect(find.text('标准模式（默认）'), findsOneWidget);
    // 会话插件组的卡片已经显示；全局插件组默认折叠，卡片不在树上。
    expect(find.text('子智能体'), findsOneWidget);
    expect(find.text('条件组件'), findsOneWidget);
    expect(find.text('未启用组件'), findsOneWidget);
    expect(find.text('坏组件'), findsNothing);

    // identity chip：entryId 去 include: 后与标题不同才显示。
    expect(find.text('subagent'), findsOneWidget);
    // 状态 Tag：已启用不显示；条件启用 warning；已停用 neutral。
    expect(find.text('已启用'), findsNothing);
    expect(find.text('条件启用'), findsOneWidget);
    expect(find.text('已停用'), findsOneWidget);
  });

  testWidgets('点卡片展开 details：完整 entryId、完整名称、来自、配置/运行状态', (tester) async {
    await pumpInventory(tester, loader: () async => fakeSnapshot());
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('plugin-inventory-details-preset:standard:0')), findsNothing);
    await tester.tap(find.byKey(const Key('plugin-inventory-card-preset:standard:0')));
    await tester.pumpAndSettle();

    final details = find.byKey(const Key('plugin-inventory-details-preset:standard:0'));
    expect(details, findsOneWidget);
    expect(find.descendant(of: details, matching: find.text('include:subagent')), findsOneWidget);
    expect(find.descendant(of: details, matching: find.text('完整名称')), findsOneWidget);
    expect(find.descendant(of: details, matching: find.text('dsh-host-subagent')), findsOneWidget);
    expect(find.descendant(of: details, matching: find.text('来自')), findsOneWidget);
    expect(find.descendant(of: details, matching: find.text('标准模式')), findsOneWidget);
    expect(find.descendant(of: details, matching: find.text('配置状态')), findsOneWidget);
    expect(find.descendant(of: details, matching: find.text('已启用')), findsOneWidget);
    expect(find.descendant(of: details, matching: find.text('运行状态')), findsOneWidget);
    expect(find.descendant(of: details, matching: find.text('运行中')), findsOneWidget);

    // 条件启用项：有禁用条件，且 fiberPhase 为 null 时不显示运行状态行。
    await tester.tap(find.byKey(const Key('plugin-inventory-card-preset:standard:1')));
    await tester.pumpAndSettle();
    final cond = find.byKey(const Key('plugin-inventory-details-preset:standard:1'));
    expect(find.descendant(of: cond, matching: find.text('条件启用')), findsOneWidget);
    expect(find.descendant(of: cond, matching: find.text('禁用条件')), findsOneWidget);
    expect(find.descendant(of: cond, matching: find.text('env.PROD')), findsOneWidget);
    expect(find.descendant(of: cond, matching: find.text('运行状态')), findsNothing);
  });

  testWidgets('全局插件：失败条目排前、预设提供显示 preset 文案与启用于', (tester) async {
    await pumpInventory(tester, loader: () async => fakeSnapshot());
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('plugin-inventory-global-toggle')));
    await tester.pumpAndSettle();

    expect(find.text('坏组件'), findsOneWidget);
    expect(find.text('包元信息错误：cannot read package.json'), findsOneWidget);
    expect(find.text('启动失败'), findsOneWidget);
    // 全局子智能体已停用，由预设按会话提供。
    expect(find.text('预设中启用'), findsOneWidget);

    final brokenTop = tester.getTopLeft(find.byKey(const Key('plugin-inventory-card-global:include:broken'))).dy;
    final subTop = tester.getTopLeft(find.byKey(const Key('plugin-inventory-card-global:include:subagent'))).dy;
    final plainTop = tester.getTopLeft(find.byKey(const Key('plugin-inventory-card-global:plain-module'))).dy;
    expect(brokenTop, lessThan(subTop), reason: 'failed 条目必须排在前面');
    expect(subTop, lessThan(plainTop));

    await tester.tap(find.byKey(const Key('plugin-inventory-card-global:include:subagent')));
    await tester.pumpAndSettle();
    final details = find.byKey(const Key('plugin-inventory-details-global:include:subagent'));
    expect(find.descendant(of: details, matching: find.text('全局已停用，由 Agent 预设按会话提供')), findsOneWidget);
    expect(find.descendant(of: details, matching: find.text('启用于')), findsOneWidget);
    expect(find.descendant(of: details, matching: find.text('标准模式 · 极简模式')), findsOneWidget);

    // 已启用条目展开：配置状态 + 运行状态；无状态 Tag。
    await tester.tap(find.byKey(const Key('plugin-inventory-card-global:plain-module')));
    await tester.pumpAndSettle();
    final plainDetails = find.byKey(const Key('plugin-inventory-details-global:plain-module'));
    expect(find.descendant(of: plainDetails, matching: find.text('已启用')), findsOneWidget);
    expect(find.descendant(of: plainDetails, matching: find.text('运行中')), findsOneWidget);
  });

  testWidgets('预设切换器：选 minimal 后只显示 minimal 的行', (tester) async {
    await pumpInventory(tester, loader: () async => fakeSnapshot());
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('plugin-inventory-preset-switcher')));
    await tester.pumpAndSettle();
    expect(find.text('极简模式'), findsOneWidget);
    await tester.tap(find.byKey(const Key('plugin-inventory-preset-option-minimal')));
    await tester.pumpAndSettle();

    expect(find.text('极简模式'), findsOneWidget);
    expect(find.text('仅在极简'), findsOneWidget);
    expect(find.text('条件组件'), findsNothing);
    // pending 且已启用的行显示 phase dot（aria label / tooltip 为「等待依赖」）。
    expect(find.byTooltip('等待依赖'), findsOneWidget);
  });

  testWidgets('搜索：其他预设中还有 N 个匹配，可点预设名跳转；无匹配给空态', (tester) async {
    await pumpInventory(tester, loader: () async => fakeSnapshot());
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(const Key('plugin-inventory-search')), '极简');
    await tester.pumpAndSettle();
    expect(find.text('其他预设中还有 1 个匹配：'), findsOneWidget);
    expect(find.byKey(const Key('plugin-inventory-jump-minimal')), findsOneWidget);
    expect(find.text('条件组件'), findsNothing);

    await tester.tap(find.byKey(const Key('plugin-inventory-jump-minimal')));
    await tester.pumpAndSettle();
    expect(find.text('仅在极简'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('plugin-inventory-search')), 'zzz-no-such-plugin');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的插件。'), findsOneWidget);
    expect(find.text('其他预设中还有 1 个匹配：'), findsNothing);
  });

  testWidgets('空快照给「暂无插件。」', (tester) async {
    await pumpInventory(
      tester,
      loader: () async => fakeSnapshot(entries: <Map<String, dynamic>>[], presets: <Map<String, dynamic>>[]),
    );
    await tester.pumpAndSettle();
    expect(find.text('暂无插件。'), findsOneWidget);
    expect(find.text('会话插件'), findsNothing);
    expect(find.text('全局插件'), findsNothing);
  });

  testWidgets('读取失败：上游错误态 + 重试，重试成功恢复列表', (tester) async {
    var fail = true;
    await pumpInventory(tester, loader: () async {
      if (fail) throw const HarnessCommandError('gateway/unavailable', 'boom');
      return fakeSnapshot();
    });
    await tester.pumpAndSettle();
    expect(find.text('暂时无法读取插件。'), findsOneWidget);
    expect(find.byKey(const Key('plugin-inventory-retry')), findsOneWidget);

    fail = false;
    await tester.tap(find.byKey(const Key('plugin-inventory-retry')));
    await tester.pumpAndSettle();
    expect(find.text('暂时无法读取插件。'), findsNothing);
    expect(find.text('会话插件'), findsOneWidget);
  });

  testWidgets('RPC 缺席（no active Remote）回退 plugins/list 的 partList，只渲染全局插件', (tester) async {
    final bridge = FakeBridge(<String, Object>{
      'rpc/pluginInventory.list':
          const HarnessCommandError('unknown-method', 'no active Remote for pluginInventory'),
      'plugins/list': catalogReply(<Map<String, dynamic>>[
        <String, dynamic>{
          'name': 'dsh-plugin-whale-pet',
          'title': '鲸鱼宠物',
          'availability': 'profile',
          'enabled': true,
          'installed': true,
          'partList': <Map<String, dynamic>>[
            <String, dynamic>{
              'entryId': 'include:whale',
              'moduleName': 'whale-pet',
              'title': '鲸鱼',
              'description': '一只会游泳的鲸鱼',
              'enabled': true,
              'state': 'running',
            },
            <String, dynamic>{
              'entryId': 'include:whale-bad',
              'moduleName': 'whale-bad',
              'title': '坏鲸鱼',
              'enabled': true,
              'state': 'failed',
            },
          ],
        },
      ]),
    });
    await pumpInventory(tester, bridge: bridge);
    await tester.pumpAndSettle();

    expect(find.text('暂时无法读取插件。'), findsNothing);
    expect(find.text('会话插件'), findsNothing, reason: '回退快照只有全局插件');
    expect(find.text('全局插件'), findsOneWidget);
    expect(bridge.commands.map(FakeBridge.keyOf), contains('rpc/pluginInventory.list'));
    expect(bridge.commands.map(FakeBridge.keyOf), contains('plugins/list'));

    await tester.tap(find.byKey(const Key('plugin-inventory-global-toggle')));
    await tester.pumpAndSettle();
    expect(find.text('鲸鱼'), findsOneWidget);
    expect(find.text('坏鲸鱼'), findsOneWidget);
    expect(find.text('启动失败'), findsOneWidget);
    // failed 条目排前。
    expect(
      tester.getTopLeft(find.byKey(const Key('plugin-inventory-card-global:include:whale-bad'))).dy,
      lessThan(tester.getTopLeft(find.byKey(const Key('plugin-inventory-card-global:include:whale'))).dy),
    );
  });

  testWidgets('回退也可读 plugins/list 的 plugins 数组；核心包显示友好中文名', (tester) async {
    final bridge = FakeBridge(<String, Object>{
      'rpc/pluginInventory.list':
          const HarnessCommandError('unknown', 'no active Remote'),
      'plugins/list': catalogReply(<Map<String, dynamic>>[], plugins: <Map<String, dynamic>>[
        <String, dynamic>{
          'entryId': 'e-base',
          'moduleName': '@deepseek-ai/dsh-base',
          'title': '',
          'enabled': true,
          'fiberPhase': 'active',
        },
        <String, dynamic>{
          'entryId': 'e-x',
          'moduleName': 'dsh-host-x',
          'title': 'X 组件',
          'enabled': true,
          'fiberPhase': 'active',
        },
      ]),
    });
    await pumpInventory(tester, bridge: bridge);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('plugin-inventory-global-toggle')));
    await tester.pumpAndSettle();

    expect(find.text('X 组件'), findsOneWidget);
    expect(find.text('DSH 基础核心包'), findsOneWidget);
    expect(find.text('@deepseek-ai/dsh-base'), findsNothing);
  });

  testWidgets('宽屏 >520 两张卡片并排；窄屏 <=520 单列', (tester) async {
    await pumpInventory(tester, loader: () async => fakeSnapshot(), size: const Size(800, 1600));
    await tester.pumpAndSettle();
    final a = tester.getTopLeft(find.byKey(const Key('plugin-inventory-card-preset:standard:0')));
    final b = tester.getTopLeft(find.byKey(const Key('plugin-inventory-card-preset:standard:1')));
    expect(a.dy, equals(b.dy));
    expect(a.dx, lessThan(b.dx));

    await tester.binding.setSurfaceSize(const Size(420, 1600));
    await tester.pumpAndSettle();
    final c = tester.getTopLeft(find.byKey(const Key('plugin-inventory-card-preset:standard:0')));
    final d = tester.getTopLeft(find.byKey(const Key('plugin-inventory-card-preset:standard:1')));
    expect(c.dx, equals(d.dx));
    expect(c.dy, lessThan(d.dy));
  });
}
