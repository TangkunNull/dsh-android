/// schema → 表单模型的解析测试。
///
/// 夹具 `test/fixtures/settings_describe.json` 不是手捏的：`schema` 字段是
/// 用上游真实包 `Config.toJSON()` 打出来的（`@deepseek-ai/dsh-subagent`、
/// `dsh-web-search-deepseek`、`dsh-web-deepseek-api`、`dsh-agent-loop`、
/// `dsh-bash-local`），再按 `dsh-settings` 的 `volatileForm()` 裁一遍
/// （`agent-loop` 的 `agents` 数组因此不在结果里）。`value` 是按 `redactSecrets`
/// 的规则写的：密钥字段不出现，只在 `secrets` 里留「设过没有」。
///
/// 夹具 `test/fixtures/settings_schema_forms.json` 同样是真实的：三个命名空间的
/// `schema` 分别来自 `Config.toJSON()` ——
///
///   * `dsh-repeat-tool-reminder`（`array<number>` + `array<string>`）
///   * `dsh-mcp-client`（判别式 `union` + `dict<string>` + `pattern`）
///   * `dsh-llm-pi-ai`（`dict<object>` + 嵌套判别式 `union`）
///
/// 唯一的构造部分：`dsh-mcp-client` 的根直接是 union，而编辑器的契约是「命名空间
/// schema 的根是 object」，所以在一份真实的 refs 上面加了一个 `{server: <union>}`
/// 的根节点（其余节点原样）。
library settings_schema_test;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/plugin_api.dart';
import 'package:dsh_native/settings_schema.dart';

SettingsDescription loadFixture() => SettingsDescription.fromJson(
      Map<String, dynamic>.from(jsonDecode(File('test/fixtures/settings_describe.json').readAsStringSync()) as Map),
    );

/// 新的表单夹具（dict / union / array<number> / pattern 的真实来源）。
SettingsDescription loadForms() => SettingsDescription.fromJson(
      Map<String, dynamic>.from(jsonDecode(File('test/fixtures/settings_schema_forms.json').readAsStringSync()) as Map),
    );

SettingsField formsSchema(String ns) => SettingsField.fromWire(loadForms().byNs(ns)!.schema)!;

void main() {
  test('真实 describe 夹具：每个命名空间的字段数与 schema 属性数一致', () {
    final settings = loadFixture();
    final expected = <String, int>{
      'subagent': 2,
      'web-search-deepseek': 7,
      'web-deepseek-api': 5,
      'agent-loop': 1,
      'bash-sandbox': 6,
    };

    for (final entry in expected.entries) {
      final ns = settings.byNs(entry.key);
      expect(ns, isNotNull, reason: entry.key);
      final schema = SettingsField.fromWire(ns!.schema);
      expect(schema, isNotNull, reason: '${entry.key} 的 schema 读不懂');
      expect(schema!.kind, SettingsFieldKind.object, reason: entry.key);
      expect(schema.fields.length, entry.value, reason: entry.key);
    }
  });

  test('真实 schema 的类型映射：integer / boolean / secret / 无默认值文本', () {
    final settings = loadFixture();

    final subagent = SettingsField.fromWire(settings.byNs('subagent')!.schema)!;
    expect(subagent.fields['maxDepth']!.kind, SettingsFieldKind.integer);
    expect(subagent.fields['maxDepth']!.min, 0);
    expect(subagent.fields['maxDepth']!.defaultValue, 1);
    expect(subagent.fields['maxActiveSubagents']!.kind, SettingsFieldKind.integer);

    final search = SettingsField.fromWire(settings.byNs('web-search-deepseek')!.schema)!;
    expect(search.fields['apiKey']!.secret, isTrue, reason: "role('secret')");
    expect(search.fields['apiKey']!.defaultValue, isNull);
    expect(search.fields['model']!.kind, SettingsFieldKind.text);
    expect(search.fields['model']!.defaultValue, 'deepseek-v4-flash');
    expect(search.fields['maxTokens']!.kind, SettingsFieldKind.integer);

    final api = SettingsField.fromWire(settings.byNs('web-deepseek-api')!.schema)!;
    expect(api.fields['sendOriginalQuestion']!.kind, SettingsFieldKind.boolean);
    expect(api.fields['count']!.max, 50);

    final bash = SettingsField.fromWire(settings.byNs('bash-sandbox')!.schema)!;
    expect(bash.fields['timeoutMs']!.kind, SettingsFieldKind.number,
        reason: 'step 不是 1 的 number 不该被当成整数');
    expect(bash.fields['cwd']!.defaultValue, isNull);
  });

  test('agent-loop 被 volatileForm 裁到只剩 maxParallelToolCalls', () {
    final settings = loadFixture();
    final schema = SettingsField.fromWire(settings.byNs('agent-loop')!.schema)!;
    expect(schema.fields.keys, ['maxParallelToolCalls']);
  });

  test('schemastery 的 const 联合 → 下拉；unknown union → unsupported', () {
    final enumSchema = <String, dynamic>{
      'uid': 5,
      'refs': {
        '2': {'type': 'const', 'meta': {'required': true}, 'value': 'native'},
        '4': {'type': 'const', 'meta': {'required': true}, 'value': 'ptc'},
        '5': {
          'type': 'union',
          'meta': {'default': 'native'},
          'list': [2, 4],
        },
      },
    };
    final field = SettingsField.fromWire(enumSchema)!;
    expect(field.kind, SettingsFieldKind.choice);
    expect(field.choices, ['native', 'ptc']);
    expect(field.defaultValue, 'native');

    final mixedUnion = <String, dynamic>{
      'uid': 9,
      'refs': {
        '8': {'type': 'string', 'meta': {}},
        '7': {'type': 'number', 'meta': {}},
        '9': {
          'type': 'union',
          'meta': {},
          'list': [8, 7],
        },
      },
    };
    final mixed = SettingsField.fromWire(mixedUnion)!;
    expect(mixed.kind, SettingsFieldKind.unsupported);
    expect(mixed.unsupportedReason, contains('union'));
  });

  test('嵌套对象 / 数组元素 / hidden 字段', () {
    final wire = <String, dynamic>{
      'uid': 12,
      'refs': {
        '1': {'type': 'string', 'meta': {}},
        '2': {'type': 'boolean', 'meta': {'default': true}},
        '3': {'type': 'object', 'meta': {'default': {}}, 'dict': {'on': 2}},
        '4': {
          'type': 'array',
          'meta': {'default': []},
          'inner': 3,
        },
        '9': {'type': 'string', 'meta': {'hidden': true}},
        '12': {
          'type': 'object',
          'meta': {'default': {}},
          'dict': {'name': 1, 'nested': 3, 'rows': 4, 'secretFlag': 9},
        },
      },
    };
    final root = SettingsField.fromWire(wire)!;
    expect(root.fields.keys, ['name', 'nested', 'rows'], reason: 'hidden 字段不渲染');
    expect(root.fields['nested']!.isObject, isTrue);
    expect(root.fields['nested']!.fields['on']!.kind, SettingsFieldKind.boolean);
    expect(root.fields['rows']!.isArray, isTrue);
    expect(root.fields['rows']!.isObjectList, isTrue);
  });

  test('description 支持本地化 map，优先中文', () {
    final wire = <String, dynamic>{
      'uid': 2,
      'refs': {
        '1': {
          'type': 'string',
          'meta': {
            'description': {'en': 'Timeout', 'zh-CN': '超时时间'},
          },
        },
        '2': {
          'type': 'object',
          'meta': {'default': {}},
          'dict': {'timeout': 1},
        },
      },
    };
    expect(SettingsField.fromWire(wire)!.fields['timeout']!.description, '超时时间');
  });

  test('标准 JSON Schema 也能吃：enum / integer / password / array / object', () {
    final schema = <String, dynamic>{
      'type': 'object',
      'additionalProperties': false,
      'properties': {
        'mode': {'type': 'string', 'enum': ['fast', 'slow'], 'default': 'fast'},
        'retries': {'type': 'integer', 'minimum': 0, 'maximum': 10},
        'token': {'type': 'string', 'format': 'password'},
        'hosts': {
          'type': 'array',
          'items': {'type': 'string'},
        },
        'limits': {
          'type': 'object',
          'properties': {
            'rps': {'type': 'number', 'multipleOf': 0.5},
          },
        },
      },
    };

    final root = SettingsField.fromWire(schema)!;
    expect(root.additionalProperties, isFalse);
    expect(root.fields['mode']!.kind, SettingsFieldKind.choice);
    expect(root.fields['mode']!.choices, ['fast', 'slow']);
    expect(root.fields['retries']!.kind, SettingsFieldKind.integer);
    expect(root.fields['retries']!.min, 0);
    expect(root.fields['token']!.secret, isTrue);
    expect(root.fields['hosts']!.isStringList, isTrue);
    expect(root.fields['limits']!.isObject, isTrue);
    expect(root.fields['limits']!.fields['rps']!.kind, SettingsFieldKind.number);
    expect(root.fields['limits']!.fields['rps']!.step, 0.5);
  });

  test('oneOf / anyOf → unsupported（带原因，不静默丢弃）', () {
    final root = SettingsField.fromWire(<String, dynamic>{
      'type': 'object',
      'properties': {
        'either': {
          'oneOf': [
            {'type': 'string'},
            {'type': 'number'},
          ],
        },
      },
    })!;
    expect(root.fields['either']!.kind, SettingsFieldKind.unsupported);
    expect(root.fields['either']!.unsupportedReason, contains('oneOf'));
  });

  test('读不懂的 schema 返回 null（调用方显示原因，不画空表单）', () {
    expect(SettingsField.fromWire(null), isNull);
    expect(SettingsField.fromWire(<String, dynamic>{'foo': 1}), isNull);
    expect(SettingsField.fromWire(<String, dynamic>{'refs': <String, dynamic>{}, 'uid': 3}), isNull);
  });

  // ── 1. array<number> / array<boolean> ────────────────────────────────────

  test('真实 schema：thresholds 是 array<number>，include/exclude 是 array<string>', () {
    final root = formsSchema('repeat-tool-reminder');

    final thresholds = root.fields['thresholds']!;
    expect(thresholds.isArray, isTrue);
    expect(thresholds.isNumberList, isTrue, reason: 'inner 是 number');
    expect(thresholds.isStringList, isFalse);
    expect(thresholds.item!.kind, SettingsFieldKind.number);
    expect(thresholds.defaultValue, [3, 5, 8]);

    expect(root.fields['include']!.isStringList, isTrue);
    expect(root.fields['include']!.isNumberList, isFalse);
    expect(root.fields['argumentsPreviewChars']!.kind, SettingsFieldKind.number);
  });

  test('array<boolean>：构造（真实包里没有这种形态）', () {
    final wire = <String, dynamic>{
      'uid': 5,
      'refs': {
        '1': {'type': 'boolean', 'meta': {}},
        '2': {
          'type': 'array',
          'meta': {'default': []},
          'inner': 1,
        },
        '5': {
          'type': 'object',
          'meta': {'default': {}},
          'dict': {'flags': 2},
        },
      },
    };
    final flags = SettingsField.fromWire(wire)!.fields['flags']!;
    expect(flags.isBooleanList, isTrue);
    expect(flags.isNumberList, isFalse);
    expect(flags.isStringList, isFalse);
    expect(flags.item!.kind, SettingsFieldKind.boolean);
  });

  // ── 3. 判别式 union / 2. dict ────────────────────────────────────────────

  test('真实 schema：`{type:dict}` 与 `{type:object, dict:{…}}` 不混淆', () {
    final root = formsSchema('mcp-server');
    final union = root.fields['server']!;
    expect(union.kind, SettingsFieldKind.union);
    expect(union.discriminator, 'transport');
    expect(union.branches.map((b) => b.value), ['stdio', 'streamable-http']);

    final stdio = union.branchFor('stdio')!.field;
    final env = stdio.fields['env']!;
    expect(env.kind, SettingsFieldKind.dict, reason: '`type: dict` + inner/sKey = 键可变的 dict');
    expect(env.isDict, isTrue);
    expect(env.item!.kind, SettingsFieldKind.text);

    final reconnect = stdio.fields['reconnect']!;
    expect(reconnect.isObject, isTrue, reason: '`type: object` + dict{…} = 属性名固定的 object');
    expect(reconnect.isDict, isFalse);
    expect(reconnect.fields.keys, contains('maxAttempts'));
  });

  test('真实 schema：pi-ai 的 providers 是 dict<object>，里面有嵌套判别式 union', () {
    final root = formsSchema('model-providers');
    final providers = root.fields['providers']!;
    expect(providers.isDict, isTrue);
    expect(providers.item!.isObject, isTrue, reason: 'providers.* 是 provider 的 object');

    final retry = providers.item!.fields['retryPolicy']!;
    expect(retry.kind, SettingsFieldKind.union);
    expect(retry.discriminator, 'mode');
    expect(retry.branches.map((b) => b.value), ['normal', 'always']);
    // 分支里除了判别字段还有别的字段：切类型时这些字段是「各分支自己的」。
    expect(retry.branches.first.field.fields.keys, contains('maxRetries'));
    expect(retry.branches[1].field.fields.keys, isNot(contains('maxRetries')));

    expect(providers.item!.fields['headers']!.isDict, isTrue, reason: 'headers 也是 dict<string>');
    expect(providers.item!.fields['api']!.kind, SettingsFieldKind.choice, reason: 'const 联合 → 下拉');
  });

  test('union 没有共同判别字段 / 分支不是 object → 仍是 unsupported', () {
    final noDiscriminant = <String, dynamic>{
      'uid': 9,
      'refs': {
        '1': {'type': 'string', 'meta': {}},
        '2': {'type': 'number', 'meta': {}},
        '3': {
          'type': 'object',
          'meta': {},
          'dict': {'a': 1},
        },
        '4': {
          'type': 'object',
          'meta': {},
          'dict': {'b': 2},
        },
        '5': {
          'type': 'object',
          'meta': {},
          'dict': {'mode': 1},
        },
        '9': {
          'type': 'union',
          'meta': {},
          'list': [3, 4],
        },
      },
    };
    final field = SettingsField.fromWire(noDiscriminant)!;
    expect(field.kind, SettingsFieldKind.unsupported);
    expect(field.unsupportedReason, contains('判别字段'));
  });

  test('dict 的值是 array/dict/union → unsupported（不画半个编辑器）', () {
    final wire = <String, dynamic>{
      'uid': 6,
      'refs': {
        '1': {'type': 'string', 'meta': {}},
        '2': {
          'type': 'array',
          'meta': {'default': []},
          'inner': 1,
        },
        '3': {
          'type': 'dict',
          'meta': {'default': {}},
          'inner': 2,
        },
        '6': {
          'type': 'object',
          'meta': {'default': {}},
          'dict': {'matrix': 3},
        },
      },
    };
    final field = SettingsField.fromWire(wire)!.fields['matrix']!;
    expect(field.kind, SettingsFieldKind.unsupported);
    expect(field.unsupportedReason, contains('dict'));
  });

  // ── 4. pattern / if-then ─────────────────────────────────────────────────

  test('真实 schema：serverName 的 pattern 解析成可用的正则', () {
    final union = formsSchema('mcp-server').fields['server']!;
    final stdio = union.branchFor('stdio')!.field;
    final serverName = stdio.fields['serverName']!;
    expect(serverName.pattern, r'^[A-Za-z0-9_-]{1,32}$');
    expect(serverName.patternIssue, isNull);
    expect(serverName.patternRegExp!.hasMatch('filesystem'), isTrue);
    expect(serverName.patternRegExp!.hasMatch('bad name!'), isFalse);
    expect(serverName.patternRegExp!.hasMatch('a' * 33), isFalse);
  });

  test('pattern 编译不过：跳过校验，但要能说清「模式无效」', () {
    final field = SettingsField.fromWire(<String, dynamic>{
      'type': 'object',
      'properties': {
        'name': {'type': 'string', 'pattern': '(unclosed'},
      },
    })!.fields['name']!;
    expect(field.pattern, '(unclosed');
    expect(field.patternRegExp, isNull);
    expect(field.patternIssue, contains('无效'));
  });

  test('if/then/else：then/else 的 properties 变成带条件的字段', () {
    final root = SettingsField.fromWire(<String, dynamic>{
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
        'required': ['transport'],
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
    })!;

    expect(root.fields['transport']!.kind, SettingsFieldKind.choice);
    final command = root.fields['command']!;
    final url = root.fields['url']!;
    expect(command.visibleWhen, isNotNull);
    expect(url.visibleWhen, isNotNull);
    expect(command.visibleWhen!.negate, isFalse);
    expect(url.visibleWhen!.negate, isTrue);

    expect(command.visibleWhen!.test({'transport': 'stdio'}), isTrue);
    expect(url.visibleWhen!.test({'transport': 'stdio'}), isFalse);
    expect(url.visibleWhen!.test({'transport': 'http'}), isTrue);
    expect(command.visibleWhen!.test({'transport': 'http'}), isFalse);
    // `if.required` 也算条件的一部分：transport 没填 → 条件不成立。
    expect(command.visibleWhen!.test(<String, Object?>{}), isFalse);
    expect(url.visibleWhen!.test(<String, Object?>{}), isTrue);
  });

  test('if 里出现不支持的写法 → 整个 object 标不支持并说明原因', () {
    final root = SettingsField.fromWire(<String, dynamic>{
      'type': 'object',
      'properties': {
        'a': {'type': 'string'},
      },
      'if': {
        'not': {'required': ['a']},
      },
      'then': {
        'properties': {
          'b': {'type': 'string'},
        },
      },
    })!;
    expect(root.kind, SettingsFieldKind.unsupported);
    expect(root.unsupportedReason, contains('if'));
  });

  test('dependentSchemas / allOf 嵌套仍标不支持', () {
    final dependent = SettingsField.fromWire(<String, dynamic>{
      'type': 'object',
      'properties': {
        'a': {'type': 'string'},
      },
      'dependentSchemas': {
        'a': {'properties': {'b': {'type': 'string'}}},
      },
    })!;
    expect(dependent.kind, SettingsFieldKind.unsupported);
    expect(dependent.unsupportedReason, contains('dependentSchemas'));

    final allOf = SettingsField.fromWire(<String, dynamic>{
      'type': 'object',
      'allOf': [
        {'properties': {'a': {'type': 'string'}}},
      ],
    })!;
    expect(allOf.kind, SettingsFieldKind.unsupported);
    expect(allOf.unsupportedReason, contains('allOf'));
  });
}
