/// 设置界面展示层中文化的映射表与范围提示规则。
library settings_i18n_test;

import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/settings_i18n.dart';

void main() {
  group('字段标签映射', () {
    test('核心字段有中文标签，可回查原 key', () {
      expect(settingsFieldLabel('apiKey'), 'API 密钥');
      expect(settingsFieldLabel('apiKeyEnv'), 'API 密钥环境变量');
      expect(settingsFieldLabel('baseURL'), '接口地址（Base URL）');
      expect(settingsFieldLabel('model'), '模型');
      expect(settingsFieldLabel('apiVersion'), 'API 版本');
      expect(settingsFieldLabel('maxDepth'), '最大递归深度');
      expect(settingsFieldLabel('maxActiveSubagents'), '最大并发子智能体数');
      expect(settingsFieldLabel('maxParallelToolCalls'), '最大并发工具调用数');
      expect(settingsFieldLabelWithKey('apiKey'), 'API 密钥 · apiKey');
    });

    test('五个内置命名空间 schema 的字段都有中文标签', () {
      const keys = <String>[
        'maxDepth', 'maxActiveSubagents', // subagent
        'apiKey', 'apiKeyEnv', 'baseURL', 'model', 'apiVersion', 'maxTokens', 'maxUses', // web-search-deepseek
        'count', 'sendOriginalQuestion', // web-deepseek-api
        'maxParallelToolCalls', // agent-loop
        'cwd', 'timeoutMs', 'maxTimeoutMs', 'maxOutputBytes', 'maxSpillBytes', 'graceMs', // bash-sandbox
      ];
      for (final key in keys) {
        expect(settingsFieldLabeled(key), isTrue, reason: key);
        expect(settingsFieldLabel(key), isNot(key), reason: key);
      }
    });

    test('映射不到的 key 回退成原始 key', () {
      expect(settingsFieldLabel('someBrandNewField'), 'someBrandNewField');
      expect(settingsFieldLabeled('someBrandNewField'), isFalse);
      expect(settingsFieldLabelWithKey('someBrandNewField'), 'someBrandNewField');
    });
  });

  group('命名空间显示名', () {
    test('内置命名空间有中文名，保留原 id 的对照写法', () {
      expect(settingsNamespaceLabel('subagent'), '子智能体');
      expect(settingsNamespaceLabel('web-search-deepseek'), '网页搜索（DeepSeek）');
      expect(settingsNamespaceLabel('web-deepseek-api'), '网页搜索 API（DeepSeek）');
      expect(settingsNamespaceLabel('web'), '网页服务提供方');
      expect(settingsNamespaceLabel('agent-loop'), 'Agent 循环');
      expect(settingsNamespaceLabel('bash-sandbox'), '终端（Bash）');
      expect(settingsNamespaceLabel('pwsh-sandbox'), '终端（PowerShell）');
      expect(settingsNamespaceLabelWithId('bash-sandbox'), '终端（Bash） · bash-sandbox');
    });

    test('不认识的命名空间回退成原始 id', () {
      expect(settingsNamespaceLabel('custom-ns'), 'custom-ns');
      expect(settingsNamespaceLabelWithId('custom-ns'), 'custom-ns');
    });
  });

  group('范围提示', () {
    test('普通范围保持「范围 a – b」', () {
      expect(settingsRangeHint(min: 1, max: 10), '范围 1 – 10');
      expect(settingsItemRangeHint(1, 10), '每项在 1 – 10 之间');
    });

    test('上限是 JS 安全整数上限时只显示 ≥ 下限', () {
      expect(settingsRangeHint(min: 0, max: kJsMaxSafeInteger), '≥ 0');
      expect(settingsRangeHint(min: 1, max: kJsMaxSafeInteger), '≥ 1');
      expect(settingsItemRangeHint(0, kJsMaxSafeInteger), '每项 ≥ 0');
    });

    test('只有下限保持「不小于 a」；只有超大上限不出提示', () {
      expect(settingsRangeHint(min: 1), '不小于 1');
      expect(settingsRangeHint(max: kJsMaxSafeInteger), isNull);
      expect(settingsRangeHint(max: 50), '不大于 50');
      expect(settingsRangeHint(step: 5), '步长 5');
      expect(settingsRangeHint(), isNull);
    });
  });
}
