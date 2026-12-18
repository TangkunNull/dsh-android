// SPDX-License-Identifier: AGPL-3.0-only
/// 权限三档的协议层：展示名、目录过滤、写入载荷。
///
/// 这里锁三件会「静默错」的事：
///
///   1. 三档的中文名来自上游词典（`dsh-client-ui-permission-presets`），不是
///      本仓库另起一套 —— 一个叫「只读」一个叫「仅可查看」会让两端口径分叉；
///   2. `auto` 不进手机端列表（它需要那个集成在线，选了就炸）；
///   3. `settings/mutate` 的形参名是 `expectedRevision`，写成 `revision` 会被
///      typert 判成 `gateway/arguments-invalid` —— 这种错误只有真机才看得见，
///      所以必须在载荷上断言。
library permission_presets_test;

import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/harness_client.dart';
import 'package:dsh_native/permission_presets.dart';
import 'package:dsh_native/unix_bridge.dart' show HarnessCommandError;

/// 记录每一次 RPC 的假桥。
class _Bridge implements HarnessBridge {
  _Bridge({this.conflicts = 0});

  /// 前 N 次 `settings.mutate` 回 revision 冲突。
  int conflicts;

  final List<Map<String, dynamic>> commands = <Map<String, dynamic>>[];

  /// describe 里给的 revision，冲突时自增（模拟别人先写了一版）。
  int revision = 3;

  /// 当前默认档；写入会改它。
  String defaultPreset = 'workspace-write';

  @override
  Stream<Map<String, dynamic>> get events => const Stream<Map<String, dynamic>>.empty();

  @override
  void send(Map<String, dynamic> command) {}

  @override
  void dispose() {}

  static String keyOf(Map<String, dynamic> c) => '${c['ns']}.${c['method']}';

  int count(String key) => commands.where((c) => keyOf(c) == key).length;

  Map<String, dynamic>? last(String key) {
    for (final c in commands.reversed) {
      if (keyOf(c) == key) return c;
    }
    return null;
  }

  @override
  Future<Map<String, dynamic>> request(
    Map<String, dynamic> command, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    commands.add(command);
    switch (keyOf(command)) {
      case 'permissionPresets.catalog':
        final tiers = <Map<String, dynamic>>[
          <String, dynamic>{'value': 'read-only', 'name': 'read-only'},
          <String, dynamic>{'value': 'workspace-write', 'name': 'workspace-write'},
          <String, dynamic>{'value': 'danger-full-access', 'name': 'danger-full-access'},
        ];
        return <String, dynamic>{
          'v': <String, dynamic>{
            'options': <Map<String, dynamic>>[
              ...tiers,
              <String, dynamic>{'value': 'auto', 'name': 'Auto review'},
            ],
            'defaultOptions': tiers,
            'defaultPreset': defaultPreset,
          },
        };
      case 'settings.describe':
        return <String, dynamic>{
          'v': <String, dynamic>{
            'namespaces': <Map<String, dynamic>>[
              <String, dynamic>{'ns': 'permission', 'revision': revision},
            ],
          },
        };
      case 'settings.mutate':
        if (conflicts > 0) {
          conflicts -= 1;
          revision += 1;
          throw const HarnessCommandError('settings/conflict', 'revision moved');
        }
        final args = Map<String, dynamic>.from(command['args'] as Map);
        for (final op in (args['ops'] as List).whereType<Map>()) {
          if (op['op'] == 'set') defaultPreset = '${op['value']}';
        }
        revision += 1;
        return <String, dynamic>{
          'v': <String, dynamic>{'ns': 'permission', 'revision': revision},
        };
    }
    throw HarnessCommandError('not-a-fixture', keyOf(command));
  }
}

void main() {
  group('展示名（照上游 displayPermissionPreset）', () {
    test('三档的默认名走中文词典', () {
      expect(displayPermissionPreset('read-only', 'read-only'), '仅可查看');
      expect(displayPermissionPreset('workspace-write', 'workspace-write'), '工作区内修改');
      expect(displayPermissionPreset('danger-full-access', 'danger-full-access'), '完全权限');
    });

    test('host 给的英文默认名也算「没改过名字」', () {
      expect(displayPermissionPreset('read-only', 'Read Only'), '仅可查看');
      expect(displayPermissionPreset('workspace-write', 'Workspace Write'), '工作区内修改');
      expect(displayPermissionPreset('danger-full-access', 'Full access'), '完全权限');
    });

    test('部署自己起的名字原样尊重，不硬套三档文案', () {
      expect(displayPermissionPreset('read-only', '只读沙箱'), '只读沙箱');
      expect(displayPermissionPreset('workspace-write', 'Workspace Sandbox'), 'Workspace Sandbox');
    });

    test('不认识的值退化成 Title Case（kebab → 单词）', () {
      expect(displayPermissionPreset('my-preset', 'my-preset'), 'My Preset');
      expect(displayPresetName('a-b-c'), 'A B C');
      // 不是 kebab 的原样返回：中文名拆词会变成乱码一样的空格串。
      expect(displayPresetName('只读'), '只读');
    });
  });

  group('目录解析', () {
    test('auto 被滤掉，三档按声明顺序保留', () {
      final catalog = PermissionCatalog.fromJson(<String, dynamic>{
        'options': <Map<String, dynamic>>[
          <String, dynamic>{'value': 'read-only', 'name': 'read-only'},
          <String, dynamic>{'value': 'workspace-write', 'name': 'workspace-write'},
          <String, dynamic>{'value': 'danger-full-access', 'name': 'danger-full-access'},
          <String, dynamic>{'value': 'auto', 'name': 'Auto review'},
        ],
        'defaultOptions': <Map<String, dynamic>>[
          <String, dynamic>{'value': 'read-only', 'name': 'read-only'},
        ],
        'defaultPreset': 'workspace-write',
      });

      expect(catalog.options.map((p) => p.id).toList(), <String>[
        'read-only',
        'workspace-write',
        'danger-full-access',
      ]);
      expect(catalog.options.map((p) => p.label).toList(), <String>[
        '仅可查看',
        '工作区内修改',
        '完全权限',
      ]);
      expect(catalog.defaultPreset, 'workspace-write');
      expect(catalog.isEmpty, isFalse);
    });

    test('没有 defaultOptions 时退回全部可选项，不出现空下拉', () {
      final catalog = PermissionCatalog.fromJson(<String, dynamic>{
        'options': <Map<String, dynamic>>[
          <String, dynamic>{'value': 'read-only', 'name': 'read-only'},
        ],
        'defaultPreset': 'read-only',
      });
      expect(catalog.defaultOptions.length, 1);
    });

    test('description 空串当没有，不显示一句空副标题', () {
      final p = PermissionPreset.fromJson(<String, dynamic>{
        'value': 'read-only',
        'name': 'read-only',
        'description': '',
      });
      expect(p.description, isNull);
    });
  });

  group('读取与写入', () {
    test('catalog 读的是 permissionPresets/catalog，且发空 args', () async {
      final bridge = _Bridge();
      final catalog = await PermissionPresetsClient(bridge).catalog();

      expect(catalog.options.length, 3);
      final sent = bridge.last('permissionPresets.catalog')!;
      expect(sent['args'], isEmpty, reason: '无参方法多塞字段会被判 arguments-invalid');
    });

    test('写：ns=permission / ops=set(defaultPreset) / expectedRevision 来自 describe', () async {
      final bridge = _Bridge();
      final written = await PermissionPresetsClient(bridge).setDefaultPreset('read-only');

      final payload = bridge.last('settings.mutate')!;
      expect(payload['ns'], 'settings');
      expect(payload['method'], 'mutate');
      expect(payload['args'], <String, dynamic>{
        'ns': 'permission',
        'ops': [
          {
            'op': 'set',
            'path': ['defaultPreset'],
            'value': 'read-only',
          }
        ],
        'expectedRevision': 3,
      });
      // 写成功后重读目录：默认档跟着后端走。
      expect(written.defaultPreset, 'read-only');
      expect(bridge.count('permissionPresets.catalog'), 1);
    });

    test('revision 冲突：重读一次后重试，最多重试一次', () async {
      final bridge = _Bridge(conflicts: 1);
      final written = await PermissionPresetsClient(bridge).setDefaultPreset('danger-full-access');

      expect(bridge.count('settings.describe'), 2);
      expect(bridge.count('settings.mutate'), 2);
      expect(bridge.last('settings.mutate')!['args']['expectedRevision'], 4);
      expect(written.defaultPreset, 'danger-full-access');
    });

    test('连冲突两次就抛出，不无限重试', () async {
      final bridge = _Bridge(conflicts: 2);
      await expectLater(
        PermissionPresetsClient(bridge).setDefaultPreset('read-only'),
        throwsA(isA<PermissionRevisionConflict>()),
      );
      // 第一次 describe + 第一次 mutate + 重试的 describe + 重试的 mutate，到此为止。
      expect(bridge.count('settings.describe'), 2);
      expect(bridge.count('settings.mutate'), 2);
    });

    test('这个部署没有 permission 命名空间：说清楚，不发注定被拒的写', () async {
      final bridge = _NoPermissionBridge();
      await expectLater(
        PermissionPresetsClient(bridge).setDefaultPreset('read-only'),
        throwsA(isA<PermissionCatalogError>()),
      );
      expect(bridge.count('settings.mutate'), 0);
    });
  });
}

/// describe 里没有 `permission` 命名空间的部署。
class _NoPermissionBridge extends _Bridge {
  @override
  Future<Map<String, dynamic>> request(
    Map<String, dynamic> command, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    if (_Bridge.keyOf(command) == 'settings.describe') {
      commands.add(command);
      return <String, dynamic>{
        'v': <String, dynamic>{
          'namespaces': <Map<String, dynamic>>[
            <String, dynamic>{'ns': 'llm-deepseek', 'revision': 1},
          ],
        },
      };
    }
    return super.request(command, timeout: timeout);
  }
}
