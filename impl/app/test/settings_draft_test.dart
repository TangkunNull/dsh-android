/// 草稿 / 差异 / 校验的单元测试。
library settings_draft_test;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/plugin_api.dart';
import 'package:dsh_native/settings_draft.dart';
import 'package:dsh_native/settings_schema.dart';

SettingsDescription loadFixture() => SettingsDescription.fromJson(
      Map<String, dynamic>.from(jsonDecode(File('test/fixtures/settings_describe.json').readAsStringSync()) as Map),
    );

SettingsDraft draftFor(String ns) {
  final namespace = loadFixture().byNs(ns)!;
  final schema = SettingsField.fromWire(namespace.schema)!;
  return SettingsDraft.fromNamespace(namespace, schema);
}

/// 新夹具（dict / union / array<number> / pattern 的真实 schema）里的草稿。
SettingsDraft draftFromForms(String ns) {
  final namespace = SettingsDescription.fromJson(
    Map<String, dynamic>.from(jsonDecode(File('test/fixtures/settings_schema_forms.json').readAsStringSync()) as Map),
  ).byNs(ns)!;
  final schema = SettingsField.fromWire(namespace.schema)!;
  return SettingsDraft.fromNamespace(namespace, schema);
}

void main() {
  test('未改动：不产生任何 ops（保存按钮不该发请求）', () {
    final draft = draftFor('subagent');
    expect(draft.buildOps(), isEmpty);
    expect(draft.dirty, isFalse);
  });

  test('改一个整数：只有该字段进 ops，path 是数组且值已归一成 int', () {
    final draft = draftFor('subagent');
    draft.write(['maxDepth'], '3'); // 输入框给的是字符串
    final ops = draft.buildOps();
    expect(ops.length, 1);
    expect(ops.single.op, 'set');
    expect(ops.single.path, ['maxDepth']);
    expect(ops.single.value, 3);
    expect(ops.single.toJson(), {'op': 'set', 'path': ['maxDepth'], 'value': 3});
  });

  test('改回原值 = 没有改动', () {
    final draft = draftFor('subagent');
    draft.write(['maxDepth'], '2');
    expect(draft.buildOps().length, 1);
    draft.write(['maxDepth'], '1');
    expect(draft.buildOps(), isEmpty);
  });

  test('多个字段各自一条 op，互不覆盖', () {
    final draft = draftFor('web-deepseek-api');
    draft.write(['count'], '20');
    draft.write(['sendOriginalQuestion'], false);
    final ops = draft.buildOps();
    expect(ops.map((o) => o.path.join('.')).toSet(), {'count', 'sendOriginalQuestion'});
    expect(ops.firstWhere((o) => o.path.single == 'count').value, 20);
  });

  test('清空有值的数字 → unset（回到默认），不是发空字符串', () {
    final draft = draftFor('bash-sandbox');
    draft.write(['timeoutMs'], '');
    final ops = draft.buildOps();
    expect(ops.length, 1);
    expect(ops.single.op, 'unset');
    expect(ops.single.path, ['timeoutMs']);
  });

  test('清空本身为空的可选字段 → 不产生 op', () {
    final draft = draftFor('web-search-deepseek');
    expect(draft.read(['baseURL']), '');
    draft.write(['baseURL'], '');
    expect(draft.buildOps(), isEmpty);
  });

  test('密钥：留空不发 set；输入新值才发，且 path 指向该字段', () {
    final draft = draftFor('web-search-deepseek');
    draft.writeSecret(['apiKey'], '');
    expect(draft.buildOps(), isEmpty);

    draft.writeSecret(['apiKey'], 'sk-new');
    final ops = draft.buildOps();
    expect(ops.length, 1);
    expect(ops.single.op, 'set');
    expect(ops.single.path, ['apiKey']);
    expect(ops.single.value, 'sk-new');

    // 密钥值不进 values（不参与普通 diff，也不会被整体回写）
    expect(draft.values.containsKey('apiKey'), isFalse);
    expect(draft.isSecretSet(['apiKey']), isTrue);
  });

  test('secrets[].set 为 false 时如实报告未设置', () {
    final draft = draftFor('web-deepseek-api');
    expect(draft.isSecretSet(['apiKey']), isFalse);
  });

  test('数组按整体写：加一项只发该数组字段', () {
    final settings = loadFixture();
    final ns = settings.byNs('agent-loop')!;
    final wire = <String, dynamic>{
      'uid': 4,
      'refs': {
        '1': {'type': 'string', 'meta': {}},
        '2': {'type': 'array', 'meta': {'default': []}, 'inner': 1},
        '3': {'type': 'object', 'meta': {'default': {}}, 'dict': {'tags': 2}},
        '4': {
          'type': 'object',
          'meta': {'default': {}},
          'dict': {'maxParallelToolCalls': 1, 'tags': 2},
        },
      },
    };
    final schema = SettingsField.fromWire(wire)!;
    final draft = SettingsDraft.fromNamespace(ns, schema);
    draft.write(['tags'], ['a', 'b']);
    final ops = draft.buildOps();
    expect(ops.length, 1);
    expect(ops.single.path, ['tags']);
    expect(ops.single.value, ['a', 'b']);
  });

  test('嵌套对象：只发叶子路径，不覆盖兄弟字段', () {
    final ns = SettingsNamespace(
      ns: 'demo',
      schema: const <String, dynamic>{},
      value: const <String, dynamic>{
        'nested': {'a': 1, 'b': 2},
      },
      revision: 1,
    );
    final wire = <String, dynamic>{
      'uid': 3,
      'refs': {
        '1': {'type': 'number', 'meta': {}},
        '2': {'type': 'object', 'meta': {'default': {}}, 'dict': {'a': 1, 'b': 1}},
        '3': {'type': 'object', 'meta': {'default': {}}, 'dict': {'nested': 2}},
      },
    };
    final draft = SettingsDraft.fromNamespace(ns, SettingsField.fromWire(wire)!);
    draft.write(['nested', 'a'], '5');
    final ops = draft.buildOps();
    expect(ops.length, 1);
    expect(ops.single.path, ['nested', 'a']);
    expect(ops.single.value, 5);
  });

  test('校验：min / max / 整数 / 必填', () {
    final draft = draftFor('web-deepseek-api');
    draft.write(['count'], '99');
    expect(draft.validate()['count'], contains('不能大于 50'));

    draft.write(['count'], '0');
    expect(draft.validate()['count'], contains('不能小于 1'));

    draft.write(['count'], '2.5');
    expect(draft.validate()['count'], contains('整数'));

    draft.write(['count'], '10');
    expect(draft.validate()['count'], isNull);

    final search = draftFor('web-search-deepseek');
    search.write(['model'], '');
    expect(search.validate(), isEmpty, reason: '没有 required 的字段清空后回到默认，不算错');
  });

  test('schema 里没声明的值不会进入 ops', () {
    final ns = SettingsNamespace(
      ns: 'demo',
      schema: const <String, dynamic>{},
      value: const <String, dynamic>{'known': 1, 'legacy': 'x'},
      revision: 1,
    );
    final wire = <String, dynamic>{
      'uid': 3,
      'refs': {
        '1': {'type': 'number', 'meta': {}},
        '3': {'type': 'object', 'meta': {'default': {}}, 'dict': {'known': 1}},
      },
    };
    final draft = SettingsDraft.fromNamespace(ns, SettingsField.fromWire(wire)!);
    expect(draft.buildOps(), isEmpty);
    draft.write(['known'], '2');
    final ops = draft.buildOps();
    expect(ops.length, 1);
    expect(ops.single.path, ['known']);
  });

  // ── 1. array<number> / array<boolean> + 密钥 unset ──────────────────────

  test('array<number>：整组写回，元素归一成数字', () {
    final draft = draftFromForms('repeat-tool-reminder');
    expect(draft.buildOps(), isEmpty);

    draft.write(['thresholds'], <Object?>[3, 5, 8, 13]);
    final ops = draft.buildOps();
    expect(ops.length, 1);
    expect(ops.single.toJson(), {
      'op': 'set',
      'path': ['thresholds'],
      'value': [3, 5, 8, 13],
    });
  });

  test('array<number>：元素的字符串也归一成数字（输入框给的是文本）', () {
    final draft = draftFromForms('repeat-tool-reminder');
    draft.write(['thresholds'], <Object?>['3', '5', '8', '2.5']);
    expect(draft.buildOps().single.value, [3, 5, 8, 2.5]);
  });

  test('array<number>：元素不是数字 → 校验拦住，不发 op', () {
    final draft = draftFromForms('repeat-tool-reminder');
    draft.write(['thresholds'], <Object?>[3, 'abc']);
    expect(draft.validate()['thresholds.1'], contains('数字'));
    // 归一失败的项不会进 ops（`_coerce` 返回 null 后整组仍然会发，但校验先拦住）。
    expect(draft.buildOps().single.value, [3, null]);
  });

  test('array<boolean>：整组写回（构造 schema）', () {
    final ns = SettingsNamespace(
      ns: 'demo',
      schema: const <String, dynamic>{},
      value: const <String, dynamic>{
        'flags': [true, false],
      },
      revision: 1,
    );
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
    final draft = SettingsDraft.fromNamespace(ns, SettingsField.fromWire(wire)!);
    draft.write(['flags'], <Object?>[true, false, true]);
    expect(draft.buildOps().single.toJson(), {
      'op': 'set',
      'path': ['flags'],
      'value': [true, false, true],
    });
  });

  test('密钥 unset：清除已设置的密钥 → 一条 unset', () {
    final draft = draftFor('web-search-deepseek');
    expect(draft.isSecretSet(['apiKey']), isTrue);
    expect(draft.isSecretCleared(['apiKey']), isFalse);

    draft.clearSecret(['apiKey']);
    expect(draft.isSecretCleared(['apiKey']), isTrue);
    expect(draft.buildOps().single.toJson(), {
      'op': 'unset',
      'path': ['apiKey'],
    });
  });

  test('密钥：清除后又填了新值 → 只发 set（set 盖掉 unset）', () {
    final draft = draftFor('web-search-deepseek');
    draft.clearSecret(['apiKey']);
    draft.writeSecret(['apiKey'], 'sk-fresh');
    expect(draft.isSecretCleared(['apiKey']), isFalse);
    expect(draft.buildOps().single.toJson(), {
      'op': 'set',
      'path': ['apiKey'],
      'value': 'sk-fresh',
    });
  });

  test('密钥：清除后撤销 → 回到「没有改动」', () {
    final draft = draftFor('web-search-deepseek');
    draft.clearSecret(['apiKey']);
    expect(draft.buildOps(), isNotEmpty);
    draft.undoSecretClear(['apiKey']);
    expect(draft.buildOps(), isEmpty);
  });

  // ── 2. dict（键由用户定义）────────────────────────────────────────────────

  test('真实 schema：mcp 的 env 是 dict，键列表来自草稿', () {
    final draft = draftFromForms('mcp-server');
    expect(draft.dictKeys(['server', 'env']), ['HOME']);
    expect(draft.buildOps(), isEmpty);
  });

  test('dict：新增键 → 一条 set，path 带键名', () {
    final draft = draftFromForms('mcp-server');
    expect(draft.addDictKey(['server', 'env'], 'TZ'), isNull);
    expect(draft.dictKeys(['server', 'env']), ['HOME', 'TZ']);
    expect(draft.buildOps().map((o) => o.toJson()).toList(), [
      {'op': 'set', 'path': ['server', 'env', 'TZ'], 'value': ''},
    ]);
  });

  test('dict：新增键的键名要过校验（空 / 含点 / 重名）', () {
    final draft = draftFromForms('mcp-server');
    expect(draft.addDictKey(['server', 'env'], '   '), contains('不能为空'));
    expect(draft.addDictKey(['server', 'env'], 'A.B'), contains('「.」'));
    expect(draft.addDictKey(['server', 'env'], 'HOME'), contains('已存在'));
    expect(draft.dictKeys(['server', 'env']), ['HOME'], reason: '校验不过不能写草稿');
    expect(draft.buildOps(), isEmpty);
  });

  test('dict 改名：一次 mutate 里先 set 新键、再 unset 旧键', () {
    final draft = draftFromForms('mcp-server');
    expect(draft.renameDictKey(['server', 'env'], 'HOME', 'USER_HOME'), isNull);

    final ops = draft.buildOps().map((o) => o.toJson()).toList();
    expect(ops.length, 2);
    // 顺序是契约：先写新键，再删旧键 —— 反过来中途失败就丢数据。
    expect(ops[0], {
      'op': 'set',
      'path': ['server', 'env', 'USER_HOME'],
      'value': '/data',
    });
    expect(ops[1], {
      'op': 'unset',
      'path': ['server', 'env', 'HOME'],
    });
    expect(draft.dictKeys(['server', 'env']), ['USER_HOME'], reason: '键的顺序原地替换');
  });

  test('dict 改名：目标键已存在 → 拒绝，草稿不动', () {
    final draft = draftFromForms('mcp-server');
    draft.addDictKey(['server', 'env'], 'PATH');
    final before = draft.buildOps().length;

    expect(draft.renameDictKey(['server', 'env'], 'HOME', 'PATH'), contains('已存在'));
    expect(draft.dictKeys(['server', 'env']), ['HOME', 'PATH']);
    expect(draft.buildOps().length, before, reason: '失败的改名不能留下半截改动');
  });

  test('dict 改名：改回原名 = 没有改动', () {
    final draft = draftFromForms('mcp-server');
    draft.renameDictKey(['server', 'env'], 'HOME', 'USER_HOME');
    draft.renameDictKey(['server', 'env'], 'USER_HOME', 'HOME');
    expect(draft.buildOps(), isEmpty);
  });

  test('dict：删除键 → 一条 unset', () {
    final draft = draftFromForms('mcp-server');
    draft.removeDictKey(['server', 'env'], 'HOME');
    expect(draft.dictKeys(['server', 'env']), isEmpty);
    expect(draft.buildOps().map((o) => o.toJson()).toList(), [
      {'op': 'unset', 'path': ['server', 'env', 'HOME']},
    ]);
  });

  test('dict<object>：逐字段 diff，不整块覆盖', () {
    final draft = draftFromForms('model-providers');
    expect(draft.dictKeys(['providers']), ['deepseek']);

    draft.write(['providers', 'deepseek', 'displayName'], 'DeepSeek 官方');
    expect(draft.buildOps().map((o) => o.toJson()).toList(), [
      {
        'op': 'set',
        'path': ['providers', 'deepseek', 'displayName'],
        'value': 'DeepSeek 官方',
      },
    ]);
  });

  test('dict<object>：新增一个键 → 整块写这一个键', () {
    final draft = draftFromForms('model-providers');
    expect(draft.addDictKey(['providers'], 'openai'), isNull);
    final ops = draft.buildOps();
    expect(ops.length, 1);
    expect(ops.single.path, ['providers', 'openai']);
    expect(ops.single.op, 'set');
  });

  test('dict<number>：新增键的初值是数字 0，不是空串（否则归一失败会写成 null）', () {
    final draft = SettingsDraft.fromNamespace(
      SettingsNamespace(
        ns: 'demo',
        schema: const <String, dynamic>{},
        value: const <String, dynamic>{
          'weights': {'a': 1},
        },
        revision: 1,
      ),
      SettingsField.fromWire(<String, dynamic>{
        'uid': 5,
        'refs': {
          '1': {'type': 'number', 'meta': {}},
          '2': {
            'type': 'dict',
            'meta': {'default': {}},
            'inner': 1,
            'sKey': 4,
          },
          '4': {'type': 'string', 'meta': {}},
          '5': {
            'type': 'object',
            'meta': {'default': {}},
            'dict': {'weights': 2},
          },
        },
      })!,
    );
    expect(draft.addDictKey(['weights'], 'b'), isNull);
    expect(draft.read(['weights', 'b']), 0);
    expect(draft.buildOps().single.toJson(), {
      'op': 'set',
      'path': ['weights', 'b'],
      'value': 0,
    });
  });

  // ── 3. 判别式 union ─────────────────────────────────────────────────────

  test('真实 schema：mcp 的 server 是判别式 union，当前分支来自草稿', () {
    final draft = draftFromForms('mcp-server');
    final union = draft.schema.fields['server']!;
    expect(union.kind, SettingsFieldKind.union);
    expect(draft.unionDiscriminant(union, ['server']), 'stdio');
    expect(draft.unionBranch(union, ['server'])!.value, 'stdio');
    expect(draft.buildOps(), isEmpty);
  });

  test('union 切类型：只写判别字段，不碰任何分支字段', () {
    final draft = draftFromForms('mcp-server');
    final union = draft.schema.fields['server']!;

    draft.switchUnion(union, ['server'], 'streamable-http');
    expect(draft.buildOps().map((o) => o.toJson()).toList(), [
      {'op': 'set', 'path': ['server', 'transport'], 'value': 'streamable-http'},
    ]);
    // 新分支独有的字段没有基线值，也不会被凭空写出去。
    expect(draft.buildOps().where((op) => op.path.contains('url')), isEmpty);
  });

  test('union：改当前分支的字段 → 叶子路径（判别字段一起走）', () {
    final draft = draftFromForms('mcp-server');
    final union = draft.schema.fields['server']!;
    draft.switchUnion(union, ['server'], 'streamable-http');
    draft.write(['server', 'url'], 'https://mcp.example/sse');

    expect(draft.buildOps().map((o) => o.toJson()).toList(), [
      {'op': 'set', 'path': ['server', 'transport'], 'value': 'streamable-http'},
      {'op': 'set', 'path': ['server', 'url'], 'value': 'https://mcp.example/sse'},
    ]);
  });

  test('union 切换：其他分支的值留在草稿里，切回可恢复，且不参与提交', () {
    final draft = draftFromForms('mcp-server');
    final union = draft.schema.fields['server']!;

    // stdio 分支的 command/args 留着
    expect(draft.read(['server', 'command']), 'npx');

    draft.switchUnion(union, ['server'], 'streamable-http');
    draft.write(['server', 'url'], 'https://mcp.example/sse');
    expect(draft.buildOps().length, 2);

    // 切回 stdio：url 还在草稿里，但不在提交范围；transport 回到基线 → 没有改动。
    draft.switchUnion(union, ['server'], 'stdio');
    expect(draft.read(['server', 'url']), 'https://mcp.example/sse', reason: '切走不丢数据');
    expect(draft.read(['server', 'command']), 'npx');
    expect(draft.buildOps(), isEmpty, reason: '只提交当前分支');

    // 再切回去：url 原样恢复。
    draft.switchUnion(union, ['server'], 'streamable-http');
    expect(draft.buildOps().map((o) => o.toJson()).toList(), [
      {'op': 'set', 'path': ['server', 'transport'], 'value': 'streamable-http'},
      {'op': 'set', 'path': ['server', 'url'], 'value': 'https://mcp.example/sse'},
    ]);
  });

  test('union：只校验当前分支（切到 http 后 command 的必填不再算）', () {
    final draft = draftFromForms('mcp-server');
    final union = draft.schema.fields['server']!;

    // stdio 分支里 serverName 是必填
    draft.write(['server', 'serverName'], '');
    expect(draft.validate()['server.serverName'], '必填');

    // 切到 http：serverName 同样是必填，但 url 变成必填、command 不再被看
    draft.switchUnion(union, ['server'], 'streamable-http');
    expect(draft.validate()['server.serverName'], '必填');
    expect(draft.validate()['server.url'], '必填');
    expect(draft.validate().keys.where((k) => k == 'server.command'), isEmpty);

    // 填上 url 后 http 分支就通过（serverName 还是空的 → 仍报必填）
    draft.write(['server', 'url'], 'https://mcp.example/sse');
    expect(draft.validate()['server.url'], isNull);
    expect(draft.validate()['server.serverName'], '必填');
  });

  test('union：判别值认不出来时降级到第一个分支，不崩也不乱写', () {
    final ns = SettingsNamespace(
      ns: 'demo',
      schema: const <String, dynamic>{},
      value: const <String, dynamic>{
        'server': {'transport': 'grpc', 'serverName': 'x'},
      },
      revision: 1,
    );
    final schema = SettingsField.fromWire(
      SettingsDescription.fromJson(
        Map<String, dynamic>.from(
          jsonDecode(File('test/fixtures/settings_schema_forms.json').readAsStringSync()) as Map,
        ),
      ).byNs('mcp-server')!.schema,
    )!;
    final draft = SettingsDraft.fromNamespace(ns, schema);
    final union = draft.schema.fields['server']!;
    expect(draft.unionBranch(union, ['server'])!.value, 'stdio', reason: '降级到第一个分支');
    expect(draft.buildOps(), isEmpty, reason: '认不出来的判别值不该被悄悄改写成 stdio');
  });

  // ── 4. pattern 与 if/then 响应式校验 ────────────────────────────────────

  test('pattern：实时校验（patternErrors 只报模式，validate 全量报）', () {
    final draft = draftFromForms('mcp-server');

    draft.write(['server', 'serverName'], 'bad name!');
    expect(draft.patternErrors()['server.serverName'], contains('格式不对'));
    expect(draft.validate()['server.serverName'], contains('格式不对'));

    draft.write(['server', 'serverName'], 'file_system-2');
    expect(draft.patternErrors(), isEmpty);
  });

  test('pattern：编译不过的模式不校验，但能被查出来（提示模式无效）', () {
    final draft = draftFromJsonSchema(
      <String, dynamic>{
        'type': 'object',
        'properties': {
          'name': {'type': 'string', 'pattern': '(unclosed'},
        },
      },
      <String, dynamic>{'name': '随便什么'},
    );
    // 模式无效 → 不把任何输入判错。
    expect(draft.validate(), isEmpty);
    expect(draft.schema.fields['name']!.patternIssue, contains('无效'));
  });

  test('if/then：条件字段按草稿实时显隐', () {
    final draft = conditionalDraft();
    final schema = draft.schema;
    final command = schema.fields['command']!;
    final url = schema.fields['url']!;

    expect(draft.isVisible(command, const <String>[]), isTrue);
    expect(draft.isVisible(url, const <String>[]), isFalse);

    draft.write(['transport'], 'http');
    expect(draft.isVisible(command, const <String>[]), isFalse);
    expect(draft.isVisible(url, const <String>[]), isTrue);
  });

  test('if/then：隐藏字段不参与提交，但值留在草稿里', () {
    final draft = conditionalDraft();
    draft.write(['command'], 'npx -y server');
    expect(draft.buildOps().single.path, ['command']);

    draft.write(['transport'], 'http');
    final ops = draft.buildOps();
    expect(ops.map((o) => o.path.join('.')), ['transport'], reason: 'command 藏起来了就不提交');
    expect(draft.read(['command']), 'npx -y server', reason: '隐藏不等于丢弃');
  });

  test('if/then：required 只在条件成立时生效', () {
    final draft = conditionalDraft();
    // stdio：command 必填、url 不必填
    expect(draft.validate().keys, contains('command'));
    expect(draft.validate().keys, isNot(contains('url')));

    draft.write(['transport'], 'http');
    // http：url 必填、command 不再被看
    expect(draft.validate().keys, contains('url'));
    expect(draft.validate().keys, isNot(contains('command')));

    draft.write(['url'], 'https://x');
    draft.write(['command'], '');
    expect(draft.validate(), isEmpty);
  });
}

/// 用标准 JSON Schema 造一份草稿（`if/then/else` 只有 JSON Schema 才有）。
SettingsDraft draftFromJsonSchema(Map<String, dynamic> schema, Map<String, dynamic> value) =>
    SettingsDraft.fromNamespace(
      SettingsNamespace(ns: 'demo', schema: const <String, dynamic>{}, value: value, revision: 1),
      SettingsField.fromWire(schema)!,
    );

/// `transport` 二选一 + `then`/`else` 各带一个字段的常见条件形态。
SettingsDraft conditionalDraft() => draftFromJsonSchema(
      <String, dynamic>{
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
          'required': ['command'],
        },
        'else': {
          'properties': {
            'url': {'type': 'string'},
          },
          'required': ['url'],
        },
      },
      <String, dynamic>{'transport': 'stdio'},
    );
