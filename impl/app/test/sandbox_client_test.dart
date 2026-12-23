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
