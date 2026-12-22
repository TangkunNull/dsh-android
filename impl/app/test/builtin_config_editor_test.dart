/// 内置插件配置编辑器（schema 表单 + 保存/冲突/密钥）的界面测试。
///
/// 桥是 `HarnessBridge`，「断言 payload」= 断言 `request()` 收到的命令对象。
library builtin_config_editor_test;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/builtin_config_editor.dart';
import 'package:dsh_native/harness_client.dart';
import 'package:dsh_native/plugin_api.dart';
import 'package:dsh_native/plugin_center.dart';
import 'package:dsh_native/settings_form.dart' show kSecretClearedNotice;
import 'package:dsh_native/settings_schema.dart';
import 'package:dsh_native/unix_bridge.dart' show HarnessCommandError;

class FakeBridge implements HarnessBridge {
  /// key → 回复队列（多于一条时按顺序消费，最后一条复用）。
  final Map<String, List<Object>> replies;

  final List<Map<String, dynamic>> commands = [];

  FakeBridge(Map<String, Object> single)
      : replies = single.map((k, v) => MapEntry(k, <Object>[v]));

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
    final queue = replies[key];
    if (queue == null || queue.isEmpty) {
      throw HarnessCommandError('unknown', 'no canned reply for $key');
    }
    final reply = queue.length > 1 ? queue.removeAt(0) : queue.first;
    if (reply is Exception) throw reply;
    return Map<String, dynamic>.from(reply as Map);
  }

  static String keyOf(Map<String, dynamic> command) {
    if (command['t'] == 'rpc') return 'rpc/${command['ns']}.${command['method']}';
    return '${command['t']}/${command['op']}';
  }

  Map<String, dynamic>? last(String key) {
    for (final c in commands.reversed) {
      if (keyOf(c) == key) return c;
    }
    return null;
  }

  bool sent(String key) => commands.any((c) => keyOf(c) == key);
}

Map<String, dynamic> fixture() =>
    Map<String, dynamic>.from(jsonDecode(File('test/fixtures/settings_describe.json').readAsStringSync()) as Map);

/// dict / union / array<number> / pattern 的真实 schema 夹具
/// （见 `settings_schema_test.dart` 顶部对来源的说明）。
Map<String, dynamic> formsFixture() => Map<String, dynamic>.from(
      jsonDecode(File('test/fixtures/settings_schema_forms.json').readAsStringSync()) as Map,
    );

/// 只留一个命名空间的 describe 回复，让测试直接命中它。
Map<String, dynamic> onlyNamespace(Map<String, dynamic> payload, String ns) {
  final rows = (payload['namespaces'] as List).cast<Map>();
  return <String, dynamic>{
    'writable': payload['writable'],
    'namespaces': <Object?>[rows.firstWhere((r) => r['ns'] == ns)],
  };
}

Map<String, dynamic> namespaceRow(Map<String, dynamic> payload, String ns) => Map<String, dynamic>.from(
      (payload['namespaces'] as List).cast<Map>().firstWhere((r) => r['ns'] == ns),
    );

/// 测试用的内置项：命名空间不存在于 `kBuiltinConfigItems` 里也能编辑。
BuiltinConfigItem itemFor(String ns) => BuiltinConfigItem(
      id: ns,
      title: ns,
      description: '测试用命名空间',
      namespaces: <String>[ns],
      icon: Icons.extension_outlined,
      order: 10,
    );

Map<String, dynamic> describeReply(Map<String, dynamic> payload) =>
    {'t': 'rpc', 'ns': 'settings', 'method': 'describe', 'v': payload};

Map<String, dynamic> mutateReply(Map<String, dynamic> view) =>
    {'t': 'rpc', 'ns': 'settings', 'method': 'mutate', 'v': view};

BuiltinConfigItem itemById(String id) => kBuiltinConfigItems.firstWhere((i) => i.id == id);

Widget host(Widget child) => MaterialApp(
      theme: ThemeData(useMaterial3: false),
      home: child,
    );

Future<void> pumpEditor(
  WidgetTester tester,
  BuiltinConfigItem item,
  HarnessBridge bridge,
) async {
  await tester.binding.setSurfaceSize(const Size(820, 1600));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(host(BuiltinConfigEditorPage(item: item, api: PluginApi(bridge))));
  await tester.pumpAndSettle();
}

SettingsField schemaOf(Map<String, dynamic> payload, String ns) {
  final namespaces = (payload['namespaces'] as List).cast<Map>();
  final row = namespaces.firstWhere((r) => r['ns'] == ns);
  return SettingsField.fromWire(row['schema'])!;
}

/// 顶层字段是否都有控件：逐个按 tile key 找，数量必须等于 schema 的字段数。
void expectAllTopLevelFieldsRendered(WidgetTester tester, SettingsField schema) {
  var found = 0;
  for (final name in schema.fields.keys) {
    final finder = find.byKey(Key('settings-tile-$name'));
    if (finder.evaluate().isNotEmpty) found += 1;
  }
  expect(found, schema.fields.length, reason: 'schema 字段数 ${schema.fields.length}，渲染出 $found 个');
}

void main() {
  testWidgets('真实 schema 夹具：子智能体的字段全部渲染，数量与 schema 属性数一致', (tester) async {
    final payload = fixture();
    await pumpEditor(tester, itemById('subagent'), FakeBridge({'rpc/settings.describe': describeReply(payload)}));

    final schema = schemaOf(payload, 'subagent');
    expect(schema.fields.length, 2);
    expectAllTopLevelFieldsRendered(tester, schema);

    // 两个 integer 字段都是数字键盘输入，默认值当占位。
    expect(find.byKey(const Key('settings-field-maxDepth')), findsOneWidget);
    expect(find.byKey(const Key('settings-field-maxActiveSubagents')), findsOneWidget);
    expect(find.text('默认 1'), findsOneWidget);
    expect(find.textContaining('修订 4'), findsOneWidget);
  });

  testWidgets('改一个字段 → 只有该字段进 ops，path 正确、值归一成 int', (tester) async {
    final payload = fixture();
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply(payload),
      'rpc/settings.mutate': mutateReply({
        'ns': 'subagent',
        'schema': ((payload['namespaces'] as List)[0] as Map)['schema'],
        'value': {'maxDepth': 3, 'maxActiveSubagents': 8},
        'revision': 5,
        'secrets': <Map<String, dynamic>>[],
      }),
    });
    await pumpEditor(tester, itemById('subagent'), bridge);

    await tester.enterText(find.byKey(const Key('settings-field-maxDepth')), '3');
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();

    final command = bridge.last('rpc/settings.mutate');
    expect(command, isNotNull, reason: '保存必须真的发 mutate');
    expect(command!['args'], {
      'ns': 'subagent',
      'ops': [
        {
          'op': 'set',
          'path': ['maxDepth'],
          'value': 3,
        }
      ],
      'expectedRevision': 4,
    });

    // 保存成功用返回的新 view 刷新 + 明确说「重启后生效」。
    expect(find.textContaining(kTConfigSaved), findsWidgets);
    expect(find.textContaining('修订 5'), findsWidgets);
  });

  testWidgets('未改动：不发 mutate，只提示「没有改动」', (tester) async {
    final bridge = FakeBridge({'rpc/settings.describe': describeReply(fixture())});
    await pumpEditor(tester, itemById('subagent'), bridge);

    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();

    expect(bridge.sent('rpc/settings.mutate'), isFalse);
    expect(find.text('没有改动'), findsWidgets);
  });

  testWidgets('冲突：提示被其他端修改 + 给重新加载，不用草稿覆盖', (tester) async {
    final payload = fixture();
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply(payload),
      'rpc/settings.mutate': HarnessCommandError(
        'settings/conflict',
        'settings namespace "subagent" changed since it was read (expected revision 4, now 9)',
      ),
    });
    await pumpEditor(tester, itemById('subagent'), bridge);

    await tester.enterText(find.byKey(const Key('settings-field-maxDepth')), '5');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('builtin-config-conflict')), findsOneWidget);
    expect(find.textContaining('配置已被其他端修改'), findsOneWidget);
    expect(find.byKey(const Key('builtin-config-reload')), findsOneWidget);
    // 没有「已保存」，也没有偷偷重发一次。
    expect(find.textContaining(kTConfigSaved), findsNothing);
    expect(bridge.commands.where((c) => FakeBridge.keyOf(c) == 'rpc/settings.mutate').length, 1);
    // 草稿保留：用户还能看到自己输入的值。
    expect(find.text('5'), findsWidgets);
  });

  testWidgets('冲突后重新加载：拿到新 revision 与新值，草稿被服务端值替换', (tester) async {
    final first = fixture();
    final second = fixture();
    // 第二份：别人把 maxDepth 改成了 7，revision 9。
    final rows = (second['namespaces'] as List).cast<Map>();
    final subagent = rows.firstWhere((r) => r['ns'] == 'subagent');
    subagent['value'] = {'maxDepth': 7, 'maxActiveSubagents': 8};
    subagent['revision'] = 9;

    final bridge = FakeBridge({'rpc/settings.describe': describeReply(first)});
    bridge.replies['rpc/settings.describe'] = <Object>[describeReply(first), describeReply(second)];
    bridge.replies['rpc/settings.mutate'] = <Object>[
      HarnessCommandError('settings/conflict', 'changed since it was read'),
    ];

    await pumpEditor(tester, itemById('subagent'), bridge);
    await tester.enterText(find.byKey(const Key('settings-field-maxDepth')), '5');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('builtin-config-conflict')), findsOneWidget);

    await tester.tap(find.byKey(const Key('builtin-config-reload')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('builtin-config-conflict')), findsNothing);
    expect(find.textContaining('修订 9'), findsOneWidget);
    expect(find.text('7'), findsWidgets, reason: '输入框换成服务端的新值');
  });

  testWidgets('密钥已设置：输入框为空、不显示原值；输入新值才发 set', (tester) async {
    final payload = fixture();
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply(payload),
      'rpc/settings.mutate': mutateReply({
        'ns': 'web-search-deepseek',
        'schema': ((payload['namespaces'] as List)[1] as Map)['schema'],
        'value': ((payload['namespaces'] as List)[1] as Map)['value'],
        'revision': 12,
        'secrets': [
          {'path': ['apiKey'], 'set': true}
        ],
      }),
    });
    await pumpEditor(tester, itemById('web-search'), bridge);

    final field = tester.widget<TextField>(find.byKey(const Key('settings-field-apiKey')));
    expect(field.controller!.text, isEmpty, reason: '已有密钥不下发，也不回填');
    expect(find.text('已设置（留空表示不改）'), findsOneWidget);

    // 只改一个普通字段：ops 里不该出现 apiKey。
    await tester.enterText(find.byKey(const Key('settings-field-maxUses')), '6');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();

    var ops = (bridge.last('rpc/settings.mutate')!['args'] as Map)['ops'] as List;
    expect(ops.length, 1);
    expect((ops.single as Map)['path'], ['maxUses']);

    // 输入新密钥：只有它进 ops，且 path 指向该字段。
    await tester.enterText(find.byKey(const Key('settings-field-apiKey')), 'sk-new');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();

    ops = (bridge.last('rpc/settings.mutate')!['args'] as Map)['ops'] as List;
    expect(ops.length, 1);
    expect(ops.single, {
      'op': 'set',
      'path': ['apiKey'],
      'value': 'sk-new',
    });
  });

  testWidgets('网页搜索的两个命名空间都能改：切换器换到 web-deepseek-api 后保存用该 ns', (tester) async {
    final payload = fixture();
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply(payload),
      'rpc/settings.mutate': mutateReply({
        'ns': 'web-deepseek-api',
        'schema': ((payload['namespaces'] as List)[2] as Map)['schema'],
        'value': {
          'apiKeyEnv': 'DEEPSEEK_API_KEY',
          'baseURL': 'https://api.deepseek.com/v1/tools',
          'count': 20,
          'sendOriginalQuestion': true,
        },
        'revision': 8,
        'secrets': [
          {'path': ['apiKey'], 'set': false}
        ],
      }),
    });
    await pumpEditor(tester, itemById('web-search'), bridge);

    // 默认选中第一个命名空间（搜索 API）。
    expect(find.byKey(const Key('builtin-config-ns-web-search-deepseek')), findsOneWidget);
    expect(find.byKey(const Key('settings-field-maxUses')), findsOneWidget);

    await tester.tap(find.byKey(const Key('builtin-config-ns-web-deepseek-api')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('settings-field-maxUses')), findsNothing);
    expect(find.byKey(const Key('settings-field-count')), findsOneWidget);
    expect(find.byKey(const Key('settings-switch-sendOriginalQuestion')), findsOneWidget);

    await tester.enterText(find.byKey(const Key('settings-field-count')), '20');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();

    final args = bridge.last('rpc/settings.mutate')!['args'] as Map;
    expect(args['ns'], 'web-deepseek-api');
    expect(args['expectedRevision'], 7);
    expect(args['ops'], [
      {
        'op': 'set',
        'path': ['count'],
        'value': 20,
      }
    ]);
  });

  testWidgets('密钥未设置：提示「未设置」，不是「已设置」', (tester) async {
    final payload = fixture();
    final only = <String, dynamic>{
      'writable': true,
      'namespaces': [
        ((payload['namespaces'] as List)[2] as Map),
      ],
    };
    await pumpEditor(tester, itemById('web-search'), FakeBridge({'rpc/settings.describe': describeReply(only)}));
    expect(find.text('未设置'), findsOneWidget);
    expect(find.text('已设置（留空表示不改）'), findsNothing);
  });

  testWidgets('只读部署（writable:false）给原因，不画空表单', (tester) async {
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply({'writable': false, 'namespaces': fixture()['namespaces']}),
    });
    await pumpEditor(tester, itemById('subagent'), bridge);

    expect(find.byKey(const Key('builtin-config-readonly')), findsOneWidget);
    expect(find.textContaining('只读'), findsWidgets);
    expect(find.byKey(const Key('settings-field-maxDepth')), findsNothing);
    expect(find.byKey(const Key('builtin-config-save')), findsNothing);
  });

  testWidgets('命名空间不在列表里：说明原因，不画空表单', (tester) async {
    final partial = <String, dynamic>{
      'writable': true,
      'namespaces': [
        ((fixture()['namespaces'] as List)[0] as Map),
      ],
    };
    await pumpEditor(tester, itemById('shell'), FakeBridge({'rpc/settings.describe': describeReply(partial)}));

    expect(find.byKey(const Key('builtin-detail-missing')), findsOneWidget);
    expect(find.textContaining('bash-sandbox'), findsWidgets);
    expect(find.byKey(const Key('builtin-config-save')), findsNothing);
  });

  testWidgets('终端：Android 用 bash-sandbox 编辑，pwsh-sandbox 折叠在「其他平台」只读', (tester) async {
    final payload = fixture();
    final rows = (payload['namespaces'] as List).cast<Map>();
    rows.add({
      'ns': 'pwsh-sandbox',
      'schema': rows.last['schema'],
      'value': {'pwshPath': '/usr/bin/pwsh', 'timeoutMs': 60000},
      'secrets': <Map<String, dynamic>>[],
      'revision': 1,
    });
    await pumpEditor(tester, itemById('shell'), FakeBridge({'rpc/settings.describe': describeReply(payload)}));

    expect(find.byKey(const Key('settings-field-timeoutMs')), findsOneWidget);
    expect(find.text(kTConfigOtherPlatforms), findsOneWidget);
    expect(find.byKey(const Key('builtin-config-other-pwsh-sandbox')), findsOneWidget);
    expect(find.textContaining('pwshPath: /usr/bin/pwsh'), findsOneWidget);
  });

  testWidgets('schema 读不懂：给原因而不是空表单', (tester) async {
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply({
        'writable': true,
        'namespaces': [
          {
            'ns': 'subagent',
            'schema': {'oops': true},
            'value': <String, dynamic>{},
            'secrets': <Map<String, dynamic>>[],
            'revision': 1,
          }
        ],
      }),
    });
    await pumpEditor(tester, itemById('subagent'), bridge);

    expect(find.byKey(const Key('builtin-config-schema-unknown')), findsOneWidget);
    expect(find.textContaining('配置结构读不懂'), findsOneWidget);
  });

  testWidgets('枚举渲染成下拉，切换后 ops 里是新值', (tester) async {
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply({
        'writable': true,
        'namespaces': [
          {
            'ns': 'subagent',
            'schema': {
              'uid': 6,
              'refs': {
                '2': {'type': 'const', 'meta': {'required': true}, 'value': 'native'},
                '4': {'type': 'const', 'meta': {'required': true}, 'value': 'ptc'},
                '5': {
                  'type': 'union',
                  'meta': {'default': 'native', 'description': '执行模式'},
                  'list': [2, 4],
                },
                '6': {
                  'type': 'object',
                  'meta': {'default': {}},
                  'dict': {'mode': 5},
                },
              },
            },
            'value': {'mode': 'native'},
            'secrets': <Map<String, dynamic>>[],
            'revision': 2,
          }
        ],
      }),
      'rpc/settings.mutate': mutateReply({
        'ns': 'subagent',
        'schema': {'oops': true},
        'value': {'mode': 'ptc'},
        'revision': 3,
        'secrets': <Map<String, dynamic>>[],
      }),
    });
    await pumpEditor(tester, itemById('subagent'), bridge);

    expect(find.text('执行模式'), findsOneWidget, reason: 'description 作为字段说明');
    await tester.tap(find.byKey(const Key('settings-choice-mode')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('ptc').last);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();

    expect((bridge.last('rpc/settings.mutate')!['args'] as Map)['ops'], [
      {
        'op': 'set',
        'path': ['mode'],
        'value': 'ptc',
      }
    ]);
  });

  testWidgets('布尔开关：切换进 ops', (tester) async {
    final payload = fixture();
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply(payload),
      'rpc/settings.mutate': mutateReply({
        'ns': 'web-deepseek-api',
        'schema': ((payload['namespaces'] as List)[2] as Map)['schema'],
        'value': ((payload['namespaces'] as List)[2] as Map)['value'],
        'revision': 8,
        'secrets': <Map<String, dynamic>>[],
      }),
    });
    // 只留 web-deepseek-api，让 web-search 这一项直接命中它。
    final only = <String, dynamic>{
      'writable': true,
      'namespaces': [((payload['namespaces'] as List)[2] as Map)],
    };
    bridge.replies['rpc/settings.describe'] = <Object>[describeReply(only)];

    await pumpEditor(tester, itemById('web-search'), bridge);
    await tester.tap(find.byKey(const Key('settings-switch-sendOriginalQuestion')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();

    expect((bridge.last('rpc/settings.mutate')!['args'] as Map)['ops'], [
      {
        'op': 'set',
        'path': ['sendOriginalQuestion'],
        'value': false,
      }
    ]);
  });

  testWidgets('字符串数组：加一项后整组写回', (tester) async {
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply({
        'writable': true,
        'namespaces': [
          {
            'ns': 'subagent',
            'schema': {
              'uid': 3,
              'refs': {
                '1': {'type': 'string', 'meta': {}},
                '2': {'type': 'array', 'meta': {'default': []}, 'inner': 1},
                '3': {
                  'type': 'object',
                  'meta': {'default': {}},
                  'dict': {'tags': 2},
                },
              },
            },
            'value': {'tags': ['a']},
            'secrets': <Map<String, dynamic>>[],
            'revision': 1,
          }
        ],
      }),
      'rpc/settings.mutate': mutateReply({
        'ns': 'subagent',
        'schema': {'oops': true},
        'value': {'tags': ['a', 'b']},
        'revision': 2,
        'secrets': <Map<String, dynamic>>[],
      }),
    });
    await pumpEditor(tester, itemById('subagent'), bridge);

    expect(find.byKey(const Key('settings-chip-tags-0')), findsOneWidget);
    await tester.enterText(find.byKey(const Key('settings-array-add-field-tags')), 'b');
    await tester.tap(find.byKey(const Key('settings-array-add-tags')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();

    expect((bridge.last('rpc/settings.mutate')!['args'] as Map)['ops'], [
      {
        'op': 'set',
        'path': ['tags'],
        'value': ['a', 'b'],
      }
    ]);
  });

  testWidgets('数组对象：添加一项生成带默认值的卡片，改字段整组写回', (tester) async {
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply({
        'writable': true,
        'namespaces': [
          {
            'ns': 'subagent',
            'schema': {
              'uid': 6,
              'refs': {
                '1': {'type': 'string', 'meta': {'required': true}},
                '2': {'type': 'boolean', 'meta': {'default': true}},
                '3': {
                  'type': 'object',
                  'meta': {'default': {}},
                  'dict': {'id': 1, 'on': 2},
                },
                '4': {'type': 'array', 'meta': {'default': []}, 'inner': 3},
                '6': {
                  'type': 'object',
                  'meta': {'default': {}},
                  'dict': {'rows': 4},
                },
              },
            },
            'value': {'rows': []},
            'secrets': <Map<String, dynamic>>[],
            'revision': 1,
          }
        ],
      }),
    });
    await pumpEditor(tester, itemById('subagent'), bridge);

    await tester.tap(find.byKey(const Key('settings-array-add-rows')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('settings-array-item-rows-0')), findsOneWidget);
    expect(find.byKey(const Key('settings-switch-rows.0.on')), findsOneWidget);

    await tester.enterText(find.byKey(const Key('settings-field-rows.0.id')), 'worker-1');
    await tester.pumpAndSettle();

    // 必填校验：id 有了值，保存应发出 rows 整组。
    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();

    final ops = (bridge.last('rpc/settings.mutate')!['args'] as Map)['ops'] as List;
    expect(ops.length, 1);
    expect((ops.single as Map)['path'], ['rows']);
    expect((ops.single as Map)['value'], [
      {'id': 'worker-1', 'on': true}
    ]);
  });

  // ── 1. array<number> / array<boolean> + 密钥 unset ──────────────────────

  testWidgets('array<number>（真实 schema）：数字标签逐个渲染，非法输入不允许添加', (tester) async {
    final payload = onlyNamespace(formsFixture(), 'repeat-tool-reminder');
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply(payload),
      'rpc/settings.mutate': mutateReply({
        'ns': 'repeat-tool-reminder',
        'schema': namespaceRow(payload, 'repeat-tool-reminder')['schema'],
        'value': {
          'thresholds': [3, 5, 8, 13],
          'include': [],
          'exclude': [],
          'argumentsPreviewChars': 500,
        },
        'revision': 4,
        'secrets': <Map<String, dynamic>>[],
      }),
    });
    await pumpEditor(tester, itemFor('repeat-tool-reminder'), bridge);

    // 三个已有元素各一个标签，数字键盘是小数（schema 里 threshold 是 number，没有 step）。
    expect(find.byKey(const Key('settings-chip-thresholds-0')), findsOneWidget);
    expect(find.byKey(const Key('settings-chip-thresholds-2')), findsOneWidget);
    final input = tester.widget<TextField>(find.byKey(const Key('settings-array-add-field-thresholds')));
    expect(input.keyboardType, TextInputType.numberWithOptions(decimal: true, signed: true));

    // 空输入：报错且不添加。
    await tester.tap(find.byKey(const Key('settings-array-add-thresholds')));
    await tester.pumpAndSettle();
    expect(find.text('不能为空'), findsOneWidget);
    expect(find.byKey(const Key('settings-chip-thresholds-3')), findsNothing);

    // 合法输入：加进去，保存时整组写回。
    await tester.enterText(find.byKey(const Key('settings-array-add-field-thresholds')), '13');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-array-add-thresholds')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('settings-chip-thresholds-3')), findsOneWidget);

    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();
    expect((bridge.last('rpc/settings.mutate')!['args'] as Map)['ops'], [
      {
        'op': 'set',
        'path': ['thresholds'],
        'value': [3, 5, 8, 13],
      }
    ]);
  });

  testWidgets('array<number>：超出 schema 范围的值不允许添加', (tester) async {
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply({
        'writable': true,
        'namespaces': [
          {
            'ns': 'demo',
            'schema': {
              'uid': 4,
              'refs': {
                '1': {
                  'type': 'number',
                  'meta': {'step': 1, 'min': 1, 'max': 10},
                },
                '2': {'type': 'array', 'meta': {'default': []}, 'inner': 1},
                '4': {
                  'type': 'object',
                  'meta': {'default': {}},
                  'dict': {'retries': 2},
                },
              },
            },
            'value': {'retries': [1]},
            'secrets': <Map<String, dynamic>>[],
            'revision': 1,
          }
        ],
      }),
    });
    await pumpEditor(tester, itemFor('demo'), bridge);

    expect(find.text('每项在 1 – 10 之间'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('settings-array-add-field-retries')), '99');
    await tester.tap(find.byKey(const Key('settings-array-add-retries')));
    await tester.pumpAndSettle();

    expect(find.text('不能大于 10'), findsOneWidget);
    expect(find.byKey(const Key('settings-chip-retries-1')), findsNothing);

    await tester.enterText(find.byKey(const Key('settings-array-add-field-retries')), '3');
    await tester.tap(find.byKey(const Key('settings-array-add-retries')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('settings-chip-retries-1')), findsOneWidget);
  });

  testWidgets('array<boolean>：开关列表可增删，保存整组写回', (tester) async {
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply({
        'writable': true,
        'namespaces': [
          {
            'ns': 'demo',
            'schema': {
              'uid': 5,
              'refs': {
                '1': {'type': 'boolean', 'meta': {}},
                '2': {'type': 'array', 'meta': {'default': []}, 'inner': 1},
                '5': {
                  'type': 'object',
                  'meta': {'default': {}},
                  'dict': {'flags': 2},
                },
              },
            },
            'value': {
              'flags': [true, false],
            },
            'secrets': <Map<String, dynamic>>[],
            'revision': 1,
          }
        ],
      }),
    });
    await pumpEditor(tester, itemFor('demo'), bridge);

    expect(find.byKey(const Key('settings-list-item-flags-0')), findsOneWidget);
    expect(find.byKey(const Key('settings-list-item-flags-1')), findsOneWidget);
    expect(find.text('是'), findsOneWidget);
    expect(find.text('否'), findsOneWidget);

    // 切换第二项 true → false
    await tester.tap(find.byKey(const Key('settings-list-switch-flags-1')));
    await tester.pumpAndSettle();
    expect(find.text('否'), findsNothing);

    // 加一项（默认「是」），删掉第一项
    await tester.tap(find.byKey(const Key('settings-array-add-flags')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('settings-list-item-flags-2')), findsOneWidget);
    await tester.tap(find.byKey(const Key('settings-list-remove-flags-0')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();
    expect((bridge.last('rpc/settings.mutate')!['args'] as Map)['ops'], [
      {
        'op': 'set',
        'path': ['flags'],
        'value': [true, true],
      }
    ]);
  });

  testWidgets('密钥已设置：点「清除」要二次确认，确认后发 unset 并提示重启后生效', (tester) async {
    final payload = fixture();
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply(payload),
      'rpc/settings.mutate': mutateReply({
        'ns': 'web-search-deepseek',
        'schema': namespaceRow(payload, 'web-search-deepseek')['schema'],
        'value': namespaceRow(payload, 'web-search-deepseek')['value'],
        'revision': 12,
        'secrets': [
          {'path': ['apiKey'], 'set': false}
        ],
      }),
    });
    await pumpEditor(tester, itemById('web-search'), bridge);

    expect(find.byKey(const Key('settings-secret-clear-apiKey')), findsOneWidget);

    // 取消：什么都不发生。
    await tester.tap(find.byKey(const Key('settings-secret-clear-apiKey')));
    await tester.pumpAndSettle();
    expect(find.text('清除密钥？'), findsOneWidget);
    await tester.tap(find.byKey(const Key('settings-secret-clear-cancel')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('settings-secret-cleared-apiKey')), findsNothing);
    expect(find.text('已设置（留空表示不改）'), findsOneWidget);

    // 确认：标记待清除，并说明什么时候生效。
    await tester.tap(find.byKey(const Key('settings-secret-clear-apiKey')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-secret-clear-confirm')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('settings-secret-cleared-apiKey')), findsOneWidget);
    expect(find.text(kSecretClearedNotice), findsWidgets);

    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();
    expect((bridge.last('rpc/settings.mutate')!['args'] as Map)['ops'], [
      {'op': 'unset', 'path': ['apiKey']}
    ]);
  });

  testWidgets('清空普通字段仍然是「清空 = unset」（密钥的清除按钮不改变这条规则）', (tester) async {
    final payload = fixture();
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply(payload),
      'rpc/settings.mutate': mutateReply({
        'ns': 'bash-sandbox',
        'schema': namespaceRow(payload, 'bash-sandbox')['schema'],
        'value': namespaceRow(payload, 'bash-sandbox')['value'],
        'revision': 3,
        'secrets': <Map<String, dynamic>>[],
      }),
    });
    await pumpEditor(tester, itemById('shell'), bridge);

    await tester.enterText(find.byKey(const Key('settings-field-timeoutMs')), '');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();

    expect((bridge.last('rpc/settings.mutate')!['args'] as Map)['ops'], [
      {'op': 'unset', 'path': ['timeoutMs']}
    ]);
  });

  // ── 2. dict（键由用户定义）──────────────────────────────────────────────

  testWidgets('dict（真实 schema 的 env）：每行是「键名 + 值 + 删除」', (tester) async {
    final payload = onlyNamespace(formsFixture(), 'mcp-server');
    final bridge = FakeBridge({'rpc/settings.describe': describeReply(payload)});
    await pumpEditor(tester, itemFor('mcp-server'), bridge);

    // 外层是判别式 union（transport = stdio），env 是它的 dict 字段。
    expect(find.byKey(const Key('settings-dict-row-server.env-HOME')), findsOneWidget);
    expect(find.byKey(const Key('settings-dict-key-server.env-HOME')), findsOneWidget);
    expect(find.byKey(const Key('settings-dict-remove-server.env-HOME')), findsOneWidget);

    final keyField = tester.widget<TextField>(find.byKey(const Key('settings-dict-key-server.env-HOME')));
    expect(keyField.controller!.text, 'HOME');
    final valueField = tester.widget<TextField>(find.byKey(const Key('settings-field-server.env.HOME')));
    expect(valueField.controller!.text, '/data');
  });

  testWidgets('dict 改名：一次 mutate 里先 set 新键、再 unset 旧键', (tester) async {
    final payload = onlyNamespace(formsFixture(), 'mcp-server');
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply(payload),
      'rpc/settings.mutate': mutateReply({
        'ns': 'mcp-server',
        'schema': namespaceRow(payload, 'mcp-server')['schema'],
        'value': {
          'server': {
            'transport': 'stdio',
            'env': {'USER_HOME': '/data'},
          },
        },
        'revision': 8,
        'secrets': <Map<String, dynamic>>[],
      }),
    });
    await pumpEditor(tester, itemFor('mcp-server'), bridge);

    await tester.enterText(find.byKey(const Key('settings-dict-key-server.env-HOME')), 'USER_HOME');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-dict-key-apply-server.env-HOME')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('settings-dict-row-server.env-USER_HOME')), findsOneWidget);
    expect(find.byKey(const Key('settings-dict-row-server.env-HOME')), findsNothing);

    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();

    final ops = (bridge.last('rpc/settings.mutate')!['args'] as Map)['ops'] as List;
    expect(ops.length, 2, reason: '改名恰好两条 op');
    expect(ops[0], {
      'op': 'set',
      'path': ['server', 'env', 'USER_HOME'],
      'value': '/data',
    });
    expect(ops[1], {
      'op': 'unset',
      'path': ['server', 'env', 'HOME'],
    });
  });

  testWidgets('dict 改名失败：键名就地报错，草稿不动（不会变成「删了没写」）', (tester) async {
    final payload = onlyNamespace(formsFixture(), 'mcp-server');
    final bridge = FakeBridge({'rpc/settings.describe': describeReply(payload)});
    await pumpEditor(tester, itemFor('mcp-server'), bridge);

    await tester.enterText(find.byKey(const Key('settings-dict-key-server.env-HOME')), 'A.B');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-dict-key-apply-server.env-HOME')));
    await tester.pumpAndSettle();

    expect(find.text('键名不能包含「.」'), findsOneWidget);
    expect(find.byKey(const Key('settings-dict-row-server.env-HOME')), findsOneWidget);
    expect(find.text(kTConfigNoChanges), findsOneWidget, reason: '失败的改名不留任何改动');
  });

  testWidgets('dict 添加键：键名非法不建行，合法则建行并可填值', (tester) async {
    final payload = onlyNamespace(formsFixture(), 'mcp-server');
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply(payload),
      'rpc/settings.mutate': mutateReply({
        'ns': 'mcp-server',
        'schema': namespaceRow(payload, 'mcp-server')['schema'],
        'value': {
          'server': {
            'transport': 'stdio',
            'env': {'HOME': '/data', 'TZ': 'Asia/Shanghai'},
          },
        },
        'revision': 8,
        'secrets': <Map<String, dynamic>>[],
      }),
    });
    await pumpEditor(tester, itemFor('mcp-server'), bridge);

    // 重名 → 报错，不建行
    await tester.enterText(find.byKey(const Key('settings-dict-add-field-server.env')), 'HOME');
    await tester.tap(find.byKey(const Key('settings-dict-add-server.env')));
    await tester.pumpAndSettle();
    expect(find.text('键名「HOME」已存在'), findsOneWidget);

    // 合法 → 建行 + 保存时一条 set
    await tester.enterText(find.byKey(const Key('settings-dict-add-field-server.env')), 'TZ');
    await tester.tap(find.byKey(const Key('settings-dict-add-server.env')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('settings-dict-row-server.env-TZ')), findsOneWidget);

    await tester.enterText(find.byKey(const Key('settings-field-server.env.TZ')), 'Asia/Shanghai');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();

    expect((bridge.last('rpc/settings.mutate')!['args'] as Map)['ops'], [
      {
        'op': 'set',
        'path': ['server', 'env', 'TZ'],
        'value': 'Asia/Shanghai',
      }
    ]);
  });

  testWidgets('dict 改名在保存时失败（revision 冲突）：整体不生效，草稿与新键名都留着', (tester) async {
    final payload = onlyNamespace(formsFixture(), 'mcp-server');
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply(payload),
      'rpc/settings.mutate': HarnessCommandError(
        'settings/conflict',
        'settings namespace "mcp-server" changed since it was read (expected revision 7, now 9)',
      ),
    });
    await pumpEditor(tester, itemFor('mcp-server'), bridge);

    await tester.enterText(find.byKey(const Key('settings-dict-key-server.env-HOME')), 'USER_HOME');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-dict-key-apply-server.env-HOME')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();

    // 冲突：明确说被别处改了，并给「重新加载」，不用草稿覆盖。
    expect(find.byKey(const Key('builtin-config-conflict')), findsOneWidget);
    expect(bridge.commands.where((c) => FakeBridge.keyOf(c) == 'rpc/settings.mutate').length, 1);
    // 草稿保留：新键名还在，旧键名没有回来。
    expect(find.byKey(const Key('settings-dict-row-server.env-USER_HOME')), findsOneWidget);
    expect(find.byKey(const Key('settings-dict-row-server.env-HOME')), findsNothing);
    final value = tester.widget<TextField>(find.byKey(const Key('settings-field-server.env.USER_HOME')));
    expect(value.controller!.text, '/data', reason: '值跟着键一起搬过去了，没丢');
  });

  testWidgets('dict 删除键：发一条 unset', (tester) async {
    final payload = onlyNamespace(formsFixture(), 'mcp-server');
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply(payload),
      'rpc/settings.mutate': mutateReply({
        'ns': 'mcp-server',
        'schema': namespaceRow(payload, 'mcp-server')['schema'],
        'value': {
          'server': {'transport': 'stdio', 'env': <String, dynamic>{}},
        },
        'revision': 8,
        'secrets': <Map<String, dynamic>>[],
      }),
    });
    await pumpEditor(tester, itemFor('mcp-server'), bridge);

    await tester.tap(find.byKey(const Key('settings-dict-remove-server.env-HOME')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('settings-dict-row-server.env-HOME')), findsNothing);

    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();
    expect((bridge.last('rpc/settings.mutate')!['args'] as Map)['ops'], [
      {'op': 'unset', 'path': ['server', 'env', 'HOME']}
    ]);
  });

  testWidgets('dict<object>（真实 schema 的 providers）：改 provider 的一个字段只发叶子路径', (tester) async {
    final payload = onlyNamespace(formsFixture(), 'model-providers');
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply(payload),
      'rpc/settings.mutate': mutateReply({
        'ns': 'model-providers',
        'schema': namespaceRow(payload, 'model-providers')['schema'],
        'value': {
          'providers': {
            'deepseek': {'displayName': 'DeepSeek 官方'},
          },
        },
        'revision': 13,
        'secrets': <Map<String, dynamic>>[],
      }),
    });
    await pumpEditor(tester, itemFor('model-providers'), bridge);

    expect(find.byKey(const Key('settings-dict-row-providers-deepseek')), findsOneWidget);
    // 值控件是这个 provider 的 object 面板（折叠面板的子节点在树里，改字段不需要
    // 先展开；展开只是为了看见它）。
    expect(find.byKey(const Key('settings-object-providers.deepseek')), findsOneWidget);

    await tester.enterText(find.byKey(const Key('settings-field-providers.deepseek.displayName')), 'DeepSeek 官方');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();

    expect((bridge.last('rpc/settings.mutate')!['args'] as Map)['ops'], [
      {
        'op': 'set',
        'path': ['providers', 'deepseek', 'displayName'],
        'value': 'DeepSeek 官方',
      }
    ]);
  });

  // ── 3. 判别式 union ─────────────────────────────────────────────────────

  testWidgets('判别式 union（真实 schema）：顶部类型下拉 + 当前分支字段', (tester) async {
    final payload = onlyNamespace(formsFixture(), 'mcp-server');
    final bridge = FakeBridge({'rpc/settings.describe': describeReply(payload)});
    await pumpEditor(tester, itemFor('mcp-server'), bridge);

    expect(find.byKey(const Key('settings-union-server')), findsOneWidget);
    // stdio 分支：有 command，没有 url
    expect(find.byKey(const Key('settings-field-server.command')), findsOneWidget);
    expect(find.byKey(const Key('settings-field-server.url')), findsNothing);
    // 判别字段本身不再单独渲染成一个只有一项的下拉
    expect(find.byKey(const Key('settings-choice-server.transport')), findsNothing);
  });

  testWidgets('union 切类型：换分支字段；切走的数据留在草稿里，切回能恢复', (tester) async {
    final payload = onlyNamespace(formsFixture(), 'mcp-server');
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply(payload),
      'rpc/settings.mutate': mutateReply({
        'ns': 'mcp-server',
        'schema': namespaceRow(payload, 'mcp-server')['schema'],
        'value': {
          'server': {
            'transport': 'streamable-http',
            'url': 'https://mcp.example/sse',
          },
        },
        'revision': 8,
        'secrets': <Map<String, dynamic>>[],
      }),
    });
    await pumpEditor(tester, itemFor('mcp-server'), bridge);

    await tester.tap(find.byKey(const Key('settings-union-server')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('streamable-http').last);
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('settings-field-server.url')), findsOneWidget);
    expect(find.byKey(const Key('settings-field-server.command')), findsNothing);

    await tester.enterText(find.byKey(const Key('settings-field-server.url')), 'https://mcp.example/sse');
    await tester.pumpAndSettle();

    // 切回 stdio：url 不在界面上，但也没丢
    await tester.tap(find.byKey(const Key('settings-union-server')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('stdio').last);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('settings-field-server.command')), findsOneWidget);
    expect(find.byKey(const Key('settings-field-server.url')), findsNothing);
    expect(find.text(kTConfigNoChanges), findsOneWidget, reason: '切回去 = 没有改动');

    // 再切到 http：刚填的 url 还在
    await tester.tap(find.byKey(const Key('settings-union-server')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('streamable-http').last);
    await tester.pumpAndSettle();
    final url = tester.widget<TextField>(find.byKey(const Key('settings-field-server.url')));
    expect(url.controller!.text, 'https://mcp.example/sse');

    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();

    // 只提交当前分支 + 判别字段（stdio 独有的 command/args 一条都不发）。
    expect((bridge.last('rpc/settings.mutate')!['args'] as Map)['ops'], [
      {'op': 'set', 'path': ['server', 'transport'], 'value': 'streamable-http'},
      {'op': 'set', 'path': ['server', 'url'], 'value': 'https://mcp.example/sse'},
    ]);
  });

  testWidgets('非判别式 union 仍然只显示「暂不支持」及原因', (tester) async {
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply({
        'writable': true,
        'namespaces': [
          {
            'ns': 'demo',
            'schema': {
              'uid': 10,
              'refs': {
                '1': {'type': 'string', 'meta': {}},
                '2': {'type': 'number', 'meta': {}},
                '3': {
                  'type': 'object',
                  'meta': {'default': {}},
                  'dict': {'a': 1},
                },
                '4': {
                  'type': 'object',
                  'meta': {'default': {}},
                  'dict': {'b': 2},
                },
                '9': {
                  'type': 'union',
                  'meta': {},
                  'list': [3, 4],
                },
                '10': {
                  'type': 'object',
                  'meta': {'default': {}},
                  'dict': {'either': 9},
                },
              },
            },
            'value': {
              'either': {'a': 'x'},
            },
            'secrets': <Map<String, dynamic>>[],
            'revision': 1,
          }
        ],
      }),
    });
    await pumpEditor(tester, itemFor('demo'), bridge);

    // 两个 object 分支没有共同的单值字段 → 不硬做，明说原因。
    expect(find.byKey(const Key('settings-union-either')), findsNothing);
    expect(find.textContaining('「either」暂不支持编辑'), findsOneWidget);
    expect(find.textContaining('没有可用的判别字段'), findsOneWidget);
  });

  // ── 4. pattern 与 if/then 响应式校验 ────────────────────────────────────

  testWidgets('pattern（真实 schema）：边打边报，行内报错，其他字段照样能改', (tester) async {
    final payload = onlyNamespace(formsFixture(), 'mcp-server');
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply(payload),
      'rpc/settings.mutate': mutateReply({
        'ns': 'mcp-server',
        'schema': namespaceRow(payload, 'mcp-server')['schema'],
        'value': {
          'server': {'transport': 'stdio', 'serverName': 'filesystem'},
        },
        'revision': 8,
        'secrets': <Map<String, dynamic>>[],
      }),
    });
    await pumpEditor(tester, itemFor('mcp-server'), bridge);

    await tester.enterText(find.byKey(const Key('settings-field-server.serverName')), 'bad name!');
    await tester.pumpAndSettle();

    // 没点保存就已经标红。
    expect(find.textContaining('格式不对'), findsOneWidget);
    expect(find.textContaining('builtin-config-save'), findsNothing); // 只是保证 finder 有约束

    // 其他字段不被阻塞：照样能输入。
    await tester.enterText(find.byKey(const Key('settings-field-server.command')), 'node server.js');
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byKey(const Key('settings-field-server.command'))).controller!.text,
      'node server.js',
    );

    // 但有错就不许保存。
    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();
    expect(bridge.sent('rpc/settings.mutate'), isFalse);
    expect(find.textContaining('需要修正'), findsOneWidget);

    // 改对之后错误消失，保存通过。
    await tester.enterText(find.byKey(const Key('settings-field-server.serverName')), 'filesystem2');
    await tester.pumpAndSettle();
    expect(find.textContaining('格式不对'), findsNothing);

    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();
    final ops = (bridge.last('rpc/settings.mutate')!['args'] as Map)['ops'] as List;
    expect(ops.map((o) => (o as Map)['path']), [
      ['server', 'serverName'],
      ['server', 'command'],
    ]);
  });

  testWidgets('pattern 编译不过：说明模式无效、跳过校验，保存不被它挡住', (tester) async {
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply({
        'writable': true,
        'namespaces': [
          {
            'ns': 'demo',
            'schema': {
              'type': 'object',
              'properties': {
                'name': {'type': 'string', 'pattern': '(unclosed'},
              },
            },
            'value': {'name': 'x'},
            'secrets': <Map<String, dynamic>>[],
            'revision': 1,
          }
        ],
      }),
      'rpc/settings.mutate': mutateReply({
        'ns': 'demo',
        'schema': {
          'type': 'object',
          'properties': {
            'name': {'type': 'string'},
          },
        },
        'value': {'name': '随便什么'},
        'revision': 2,
        'secrets': <Map<String, dynamic>>[],
      }),
    });
    await pumpEditor(tester, itemFor('demo'), bridge);

    expect(find.byKey(const Key('settings-pattern-issue-name')), findsOneWidget);
    expect(find.textContaining('无效，已跳过校验'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('settings-field-name')), '随便什么');
    await tester.pumpAndSettle();
    expect(find.textContaining('格式不对'), findsNothing);

    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();
    expect((bridge.last('rpc/settings.mutate')!['args'] as Map)['ops'], [
      {
        'op': 'set',
        'path': ['name'],
        'value': '随便什么',
      }
    ]);
  });

  testWidgets('if/then/else：控制字段显隐，隐藏字段不提交但值留在草稿里', (tester) async {
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply({
        'writable': true,
        'namespaces': [
          {
            'ns': 'demo',
            'schema': {
              'type': 'object',
              'properties': {
                'transport': {
                  'type': 'string',
                  'enum': ['stdio', 'http'],
                },
              },
              'if': {
                'properties': {
                  'transport': {'const': 'stdio'},
                },
              },
              'then': {
                'properties': {
                  'command': {'type': 'string'},
                },
              },
              'else': {
                'properties': {
                  'url': {'type': 'string'},
                },
              },
            },
            'value': {'transport': 'stdio', 'command': 'npx -y server'},
            'secrets': <Map<String, dynamic>>[],
            'revision': 1,
          }
        ],
      }),
      'rpc/settings.mutate': mutateReply({
        'ns': 'demo',
        'schema': {'type': 'object', 'properties': <String, dynamic>{}},
        'value': {'transport': 'http', 'url': 'https://x'},
        'revision': 2,
        'secrets': <Map<String, dynamic>>[],
      }),
    });
    await pumpEditor(tester, itemFor('demo'), bridge);

    expect(find.byKey(const Key('settings-field-command')), findsOneWidget);
    expect(find.byKey(const Key('settings-field-url')), findsNothing);

    await tester.tap(find.byKey(const Key('settings-choice-transport')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('http').last);
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('settings-field-command')), findsNothing);
    expect(find.byKey(const Key('settings-field-url')), findsOneWidget);
    expect(find.text('1 处未保存的修改'), findsOneWidget, reason: '只有 transport 变了，藏起来的 command 不算');

    await tester.enterText(find.byKey(const Key('settings-field-url')), 'https://x');
    await tester.pumpAndSettle();

    // 切回 stdio：command 的值还在（隐藏不等于丢弃）
    await tester.tap(find.byKey(const Key('settings-choice-transport')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('stdio').last);
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byKey(const Key('settings-field-command'))).controller!.text,
      'npx -y server',
    );

    // 再切到 http 保存：只提交 transport + url
    await tester.tap(find.byKey(const Key('settings-choice-transport')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('http').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();

    expect((bridge.last('rpc/settings.mutate')!['args'] as Map)['ops'], [
      {'op': 'set', 'path': ['transport'], 'value': 'http'},
      {'op': 'set', 'path': ['url'], 'value': 'https://x'},
    ]);
  });

  testWidgets('中文化：字段名显示中文标签 + 原 key 小字，命名空间按钮显示中文名', (tester) async {
    final payload = fixture();
    await pumpEditor(tester, itemById('web-search'), FakeBridge({'rpc/settings.describe': describeReply(payload)}));

    // 字段标签：中文为主，原 key 仍作为小字留着（方便对照文档/报错）。
    expect(find.text('API 密钥'), findsOneWidget);
    expect(find.byKey(const Key('settings-label-key-apiKey')), findsOneWidget);
    expect(find.text('接口地址（Base URL）'), findsOneWidget);
    expect(find.text('API 密钥环境变量'), findsOneWidget);
    expect(find.text('模型'), findsOneWidget);
    expect(find.text('API 版本'), findsOneWidget);
    expect(find.text('单次请求最多搜索次数'), findsOneWidget);

    // 值是值：模型名 / 日期 / 环境变量名不是标签，原样保留。
    expect(
      tester.widget<TextField>(find.byKey(const Key('settings-field-model'))).controller!.text,
      'deepseek-v4-flash',
    );
    expect(
      tester.widget<TextField>(find.byKey(const Key('settings-field-apiVersion'))).controller!.text,
      '2023-06-01',
    );
    expect(
      tester.widget<TextField>(find.byKey(const Key('settings-field-apiKeyEnv'))).controller!.text,
      'DEEPSEEK_API_KEY',
    );

    // 命名空间切换器：中文名（原 id 在 key / tooltip 里）。
    expect(find.text('网页搜索（DeepSeek）'), findsWidgets);
    expect(find.text('网页搜索 API（DeepSeek）'), findsOneWidget);
    expect(find.byKey(const Key('builtin-config-ns-web-search-deepseek')), findsOneWidget);
  });

  testWidgets('元信息用「修订」，JS 安全整数上限只显示 ≥ 下限', (tester) async {
    final payload = fixture();
    final row = Map<String, dynamic>.from((payload['namespaces'] as List)[0] as Map);
    row['revision'] = 0;
    final only = <String, dynamic>{
      'writable': true,
      'namespaces': [row],
    };
    await pumpEditor(tester, itemById('subagent'), FakeBridge({'rpc/settings.describe': describeReply(only)}));

    expect(find.text('修订 0'), findsOneWidget);
    expect(find.text('最大递归深度'), findsOneWidget);
    expect(find.text('最大并发子智能体数'), findsOneWidget);
    // maxDepth: min 0, max 2^53-1 → 只说「≥ 0」；maxActiveSubagents: min 1 → 「≥ 1」。
    expect(find.text('≥ 0'), findsOneWidget);
    expect(find.text('≥ 1'), findsOneWidget);
    expect(find.textContaining('9007199254740991'), findsNothing);
  });

  testWidgets('中文化只改展示层：保存 payload 的 ns 与 ops.path 仍是原始 key', (tester) async {
    final payload = fixture();
    final row = (payload['namespaces'] as List)[1] as Map;
    final bridge = FakeBridge({
      'rpc/settings.describe': describeReply(payload),
      'rpc/settings.mutate': mutateReply({
        'ns': 'web-search-deepseek',
        'schema': row['schema'],
        'value': row['value'],
        'revision': 12,
        'secrets': [
          {'path': ['apiKey'], 'set': true}
        ],
      }),
    });
    await pumpEditor(tester, itemById('web-search'), bridge);
    expect(find.text('API 密钥'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('settings-field-apiKey')), 'sk-zh');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('builtin-config-save')));
    await tester.pumpAndSettle();

    final args = bridge.last('rpc/settings.mutate')!['args'] as Map;
    expect(args['ns'], 'web-search-deepseek');
    expect(args['expectedRevision'], 11);
    expect(args['ops'], [
      {'op': 'set', 'path': ['apiKey'], 'value': 'sk-zh'}
    ]);
  });
}
