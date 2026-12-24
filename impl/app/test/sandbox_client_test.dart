// SPDX-License-Identifier: AGPL-3.0-only
/// SandboxConfig 模型与通道封装的单测（mock `ai.dsh/host`）。
library sandbox_client_test;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/sandbox_client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger = TestDefaultBinaryMessengerBinding.instance!.defaultBinaryMessenger;
  const channel = MethodChannel('ai.dsh/host');

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  group('SandboxConfig 模型', () {
    test('默认值与原生一致', () {
      const cfg = SandboxConfig.defaults();
      expect(cfg.enabled, true);
      expect(cfg.defaultCwd, 'root');
      expect(cfg.aptMirror, 'aliyun');
      expect(cfg.dns, 'default');
      expect(cfg.timezone, 'Asia/Shanghai');
      expect(cfg.toMap(), <String, dynamic>{
        'enabled': true,
        'defaultCwd': 'root',
        'aptMirror': 'aliyun',
        'dns': 'default',
        'timezone': 'Asia/Shanghai',
      });
    });

    test('fromMap 非法值回落默认，缺失字段稳妥', () {
      final cfg = SandboxConfig.fromMap(<String, dynamic>{
        'enabled': 'maybe',
        'defaultCwd': '/tmp',
        'aptMirror': 'ustc',
        'dns': '9.9.9.9',
        'timezone': 'Mars/Olympus',
      });
      expect(cfg, const SandboxConfig.defaults());

      final partial = SandboxConfig.fromMap(<String, dynamic>{
        'enabled': false,
        'aptMirror': 'tuna',
      });
      expect(partial.enabled, false);
      expect(partial.aptMirror, 'tuna');
      expect(partial.defaultCwd, 'root');
      expect(SandboxConfig.fromMap(null), const SandboxConfig.defaults());
    });

    test('copyWith 覆盖字段并保持合法枚举', () {
      const base = SandboxConfig.defaults();
      final changed = base.copyWith(
        enabled: false,
        defaultCwd: 'workspace',
        dns: 'google',
      );
      expect(changed.enabled, false);
      expect(changed.defaultCwd, 'workspace');
      expect(changed.dns, 'google');
      expect(changed.aptMirror, 'aliyun');
      // 非法值回落到当前字段值。
      final sanitized = changed.copyWith(aptMirror: 'bogus');
      expect(sanitized.aptMirror, 'aliyun');
    });
  });

  group('SandboxStatus 新字段', () {
    test('fromMap 解析 detail/baseReady/catalogReady/packages/selected', () {
      final status = SandboxStatus.fromMap(<String, dynamic>{
        'available': true,
        'ready': false,
        'phase': 'ready_base',
        'progress': 100,
        'receivedBytes': 28311376,
        'totalBytes': 28311376,
        'error': '',
        'rootfsPath': '/data/user/0/com.dshandroid.ai/files/sandbox/rootfs',
        'sizeBytes': 123456,
        'version': 'bookworm',
        'detail': '正在读取可选版本…',
        'baseReady': true,
        'catalogReady': true,
        'packages': <dynamic>[
          <String, dynamic>{
            'id': 'python3',
            'name': 'Python 3',
            'phase': 'done',
            'detail': 'Setting up python3',
          },
          <String, dynamic>{
            'id': 'git',
            'name': 'Git',
            'phase': 'installing',
            'detail': 'Unpacking git',
          },
          <String, dynamic>{'id': 'curl'}, // 缺 name/phase/detail
          'not a map', // 非 Map 元素被丢弃
        ],
        'selected': <String, dynamic>{'python3': '', 'git': '1:2.39.5-0+deb12u1'},
      });

      expect(status.phase, 'ready_base');
      expect(status.detail, '正在读取可选版本…');
      expect(status.baseReady, true);
      expect(status.catalogReady, true);
      expect(status.prepared, true);
      expect(status.readyBase, true);
      expect(status.ready, false);
      expect(status.busy, false);
      expect(status.packages.length, 3);

      expect(status.packages[0].id, 'python3');
      expect(status.packages[0].name, 'Python 3');
      expect(status.packages[0].done, true);
      expect(status.packages[0].detail, 'Setting up python3');

      expect(status.packages[1].busy, true);
      expect(status.installingPackage?.id, 'git');
      expect(status.doneCount, 1);

      // 缺字段的项：name 回落 id，phase 回落 pending，detail 空串。
      expect(status.packages[2].name, 'curl');
      expect(status.packages[2].phase, 'pending');
      expect(status.packages[2].detail, '');
      expect(status.packages[2].pending, true);

      expect(status.selected, <String, String>{
        'python3': '',
        'git': '1:2.39.5-0+deb12u1',
      });
    });

    test('fromMap 缺新字段时安全回落默认值', () {
      final status = SandboxStatus.fromMap(<String, dynamic>{
        'available': true,
        'ready': false,
        'phase': 'idle',
        'progress': 0,
        'error': '',
        'sizeBytes': 0,
        'receivedBytes': 0,
        'totalBytes': 0,
        'rootfsPath': '',
        'version': 'bookworm',
      });
      expect(status.detail, '');
      expect(status.baseReady, false);
      expect(status.catalogReady, false);
      expect(status.packages, isEmpty);
      expect(status.selected, isEmpty);
      expect(status.prepared, false);
      expect(status.readyBase, false);
      expect(status.installingPackage, isNull);
      // 非法类型的 packages/selected 也不能抛。
      final weird = SandboxStatus.fromMap(<String, dynamic>{
        'packages': 'oops',
        'selected': <dynamic>[1, 2],
        'detail': 42,
        'baseReady': 'yes',
        'catalogReady': 1,
      });
      expect(weird.packages, isEmpty);
      expect(weird.selected, isEmpty);
      expect(weird.detail, '');
      expect(weird.baseReady, false);
      expect(weird.catalogReady, false);
    });

    test('busy 覆盖 preparing，unavailable 默认空', () {
      const preparing = SandboxStatus(
        available: true,
        ready: false,
        phase: 'preparing',
        progress: 0,
        error: '',
        sizeBytes: 0,
        receivedBytes: 0,
        totalBytes: 0,
        rootfsPath: '',
        version: 'bookworm',
      );
      expect(preparing.busy, true);
      expect(preparing.idle, false);

      // 老代码的 const 构造（不传新字段）必须继续能编译并拿到默认值。
      const legacy = SandboxStatus(
        available: true,
        ready: true,
        phase: 'ready',
        progress: 100,
        error: '',
        sizeBytes: 1,
        receivedBytes: 1,
        totalBytes: 1,
        rootfsPath: '/r',
        version: 'bookworm',
      );
      expect(legacy.detail, '');
      expect(legacy.baseReady, false);
      expect(legacy.catalogReady, false);
      expect(legacy.packages, isEmpty);
      expect(legacy.selected, isEmpty);
      expect(legacy.ready, true);

      expect(SandboxStatus.unavailable.packages, isEmpty);
      expect(SandboxStatus.unavailable.selected, isEmpty);
      expect(SandboxStatus.unavailable.detail, '');
      expect(SandboxStatus.unavailable.prepared, false);
    });

    test('SandboxPackageProgress / SandboxCatalogPackage fromMap 容错', () {
      final pkg = SandboxPackageProgress.fromMap(<String, dynamic>{
        'id': 'git',
        'name': 'Git',
        'phase': 'failed',
        'detail': 'E: Unable to locate package git',
      });
      expect(pkg.id, 'git');
      expect(pkg.name, 'Git');
      expect(pkg.failed, true);
      expect(pkg.detail, 'E: Unable to locate package git');

      final empty = SandboxPackageProgress.fromMap(<String, dynamic>{});
      expect(empty.id, '');
      expect(empty.phase, 'pending');
      expect(empty.detail, '');

      final catalog = SandboxCatalogPackage.fromMap(<String, dynamic>{
        'id': 'python3',
        'title': 'Python 3',
        'versions': <dynamic>['3.11.2-1+b1', '3.11.2-1', 42, '3.11.2-1+b1'],
      });
      expect(catalog.id, 'python3');
      expect(catalog.title, 'Python 3');
      expect(catalog.versions, <String>['3.11.2-1+b1', '3.11.2-1']);

      final bare = SandboxCatalogPackage.fromMap(<String, dynamic>{
        'id': 'nano',
        'versions': <dynamic>[],
      });
      expect(bare.title, 'nano');
      expect(bare.versions, isEmpty);
    });
  });

  group('SandboxClient 分阶段通道', () {
    test('prepare 走 sandboxPrepare 并解析回包', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'sandboxPrepare');
        return <String, dynamic>{
          'available': true,
          'ready': false,
          'phase': 'preparing',
          'progress': 100,
          'receivedBytes': 28311376,
          'totalBytes': 28311376,
          'error': '',
          'rootfsPath': '/r',
          'sizeBytes': 10,
          'version': 'bookworm',
          'detail': 'Hit:1 http://mirrors.aliyun.com/debian bookworm InRelease',
          'baseReady': true,
          'catalogReady': false,
          'packages': <dynamic>[],
          'selected': <String, dynamic>{},
        };
      });
      final status = await const SandboxClient().prepare();
      expect(status.phase, 'preparing');
      expect(status.busy, true);
      expect(status.baseReady, true);
      expect(status.catalogReady, false);
      expect(status.prepared, false);
      expect(status.detail, contains('Hit:1'));
    });

    test('prepare 缺通道回 unavailable', () async {
      final status = await const SandboxClient().prepare();
      expect(status.available, false);
      expect(status.phase, 'unavailable');
    });

    test('catalog 解析 packages，缺通道/非 ok 回空列表', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'sandboxCatalog');
        return <String, dynamic>{
          'ok': true,
          'packages': <dynamic>[
            <String, dynamic>{
              'id': 'python3',
              'title': 'Python 3',
              'versions': <dynamic>['3.11.2-1+b1', '3.11.2-1'],
            },
            <String, dynamic>{'id': 'git', 'title': 'Git', 'versions': <dynamic>[]},
            <String, dynamic>{'title': '缺 id 的项'},
          ],
        };
      });
      final packages = await const SandboxClient().catalog();
      expect(packages.length, 2);
      expect(packages[0].id, 'python3');
      expect(packages[0].versions, <String>['3.11.2-1+b1', '3.11.2-1']);
      expect(packages[1].id, 'git');
      expect(packages[1].versions, isEmpty);

      messenger.setMockMethodCallHandler(channel, (call) async {
        return <String, dynamic>{'ok': false, 'error': '读取失败'};
      });
      expect(await const SandboxClient().catalog(), isEmpty);

      messenger.setMockMethodCallHandler(channel, null);
      expect(await const SandboxClient().catalog(), isEmpty);
    });

    test('startInstall 传 packages 参数', () async {
      MethodCall? seen;
      messenger.setMockMethodCallHandler(channel, (call) async {
        seen = call;
        return <String, dynamic>{
          'available': true,
          'ready': false,
          'phase': 'installing',
          'progress': 0,
          'receivedBytes': 28311376,
          'totalBytes': 28311376,
          'error': '',
          'rootfsPath': '/r',
          'sizeBytes': 10,
          'version': 'bookworm',
          'detail': '正在安装「Git」…',
          'baseReady': true,
          'catalogReady': true,
          'packages': <dynamic>[
            <String, dynamic>{
              'id': 'git',
              'name': 'Git',
              'phase': 'installing',
              'detail': '',
            },
          ],
          'selected': <String, dynamic>{'git': '1:2.39.5-0+deb12u1'},
        };
      });
      final status = await const SandboxClient().startInstall(
        <String, String>{'git': '1:2.39.5-0+deb12u1'},
      );
      expect(seen!.method, 'sandboxStartInstall');
      expect(seen!.arguments, <String, dynamic>{
        'packages': <String, String>{'git': '1:2.39.5-0+deb12u1'},
      });
      expect(status.phase, 'installing');
      expect(status.packages.single.name, 'Git');
      expect(status.installingPackage?.id, 'git');
      expect(status.selected['git'], '1:2.39.5-0+deb12u1');
    });

    test('startInstall 校验失败的错误从快照里带回', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        return <String, dynamic>{
          'available': true,
          'ready': false,
          'phase': 'ready_base',
          'progress': 100,
          'receivedBytes': 28311376,
          'totalBytes': 28311376,
          'error': '「Git」没有版本 9.9.9（请刷新版本列表）',
          'rootfsPath': '/r',
          'sizeBytes': 10,
          'version': 'bookworm',
          'detail': '',
          'baseReady': true,
          'catalogReady': true,
          'packages': <dynamic>[],
          'selected': <String, dynamic>{},
        };
      });
      final status = await const SandboxClient().startInstall(
        <String, String>{'git': '9.9.9'},
      );
      expect(status.phase, 'ready_base');
      expect(status.error, contains('9.9.9'));
      expect(status.packages, isEmpty);
    });

    test('startInstall 缺通道回 unavailable 不抛', () async {
      final status = await const SandboxClient().startInstall(
        <String, String>{'git': ''},
      );
      expect(status.available, false);
      expect(status.phase, 'unavailable');
    });
  });

  group('SandboxClient config 通道', () {
    test('getConfig 解析原生回包', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'sandboxGetConfig');
        return <String, dynamic>{
          'enabled': false,
          'defaultCwd': 'workspace',
          'aptMirror': 'tuna',
          'dns': '114',
          'timezone': 'UTC',
        };
      });
      final cfg = await const SandboxClient().getConfig();
      expect(cfg.enabled, false);
      expect(cfg.defaultCwd, 'workspace');
      expect(cfg.aptMirror, 'tuna');
      expect(cfg.dns, '114');
      expect(cfg.timezone, 'UTC');
    });

    test('getConfig 通道缺失回默认值', () async {
      final cfg = await const SandboxClient().getConfig();
      expect(cfg, const SandboxConfig.defaults());
    });

    test('setConfig 发送五个字段并解析 ok', () async {
      MethodCall? seen;
      messenger.setMockMethodCallHandler(channel, (call) async {
        seen = call;
        return <String, dynamic>{
          'enabled': true,
          'defaultCwd': 'root',
          'aptMirror': 'official',
          'dns': 'default',
          'timezone': 'Asia/Shanghai',
          'ok': true,
          'applyWarning': '',
        };
      });
      final saved = await const SandboxClient().setConfig(
        const SandboxConfig(aptMirror: 'official'),
      );
      expect(saved, true);
      expect(seen!.method, 'sandboxSetConfig');
      expect(seen!.arguments, <String, dynamic>{
        'enabled': true,
        'defaultCwd': 'root',
        'aptMirror': 'official',
        'dns': 'default',
        'timezone': 'Asia/Shanghai',
      });
    });

    test('setConfig ok:false 或通道缺失返回 false', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        return <String, dynamic>{'ok': false, 'error': '保存失败'};
      });
      expect(
        await const SandboxClient().setConfig(const SandboxConfig.defaults()),
        false,
      );

      messenger.setMockMethodCallHandler(channel, null);
      expect(
        await const SandboxClient().setConfig(const SandboxConfig.defaults()),
        false,
      );
    });
  });
}
