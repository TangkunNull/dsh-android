// SPDX-License-Identifier: AGPL-3.0-only
/// 「添加模型提供商」用的目录 + 接入点表单的校验规则。
///
/// 这个文件只有**数据**和**纯函数**：提供商预填表、协议枚举、校验规则，外加一张
/// 选择列表。界面编排留在 `settings_screen.dart` —— 但规则留在这里，因为校验是
/// 最需要单测、又最不该为了写测试去搭一棵 widget 树的那部分。
///
/// 表里的每个值都必须能指到出处，不许临时编：
///
///   * 三个协议值 = 原生侧 `LlmConfig.PROTOCOLS`
///     （`impl/android/harness/src/main/java/ai/dsh/harness/LlmConfig.kt:38`）。
///     多一个少一个都会在 boot 时被那句「protocol "…" 不受支持」拒掉，
///     所以这里就是那份集合的 Dart 副本，改一边必须改另一边。
///   * 默认协议 = `LlmConfig.DEFAULT_PROTOCOL`（同文件 :35，
///     「绝大多数自建服务说这个」）。
///   * DeepSeek 的 BASE URL 与仓库里已有的占位一致：
///     `impl/fixtures/plugins/dsh-plugin-cards/client.js:648` 的
///     `https://api.deepseek.com/v1`；模型 id `deepseek-chat` 是官方 OpenAI 兼容
///     路由的模型名。
///   * OpenAI 的 `https://api.openai.com/v1` / `gpt-4o-mini`、Anthropic 的
///     `https://api.anthropic.com` / `claude-sonnet-4-5` 是各自官方文档里的公开
///     端点与模型 id（仓库里没有这两个常量，故只在这里定义一次）。
///
/// 为什么只给这三家：能预填的前提是「协议在 pi-ai 里真的有实现」。pi-ai 只认
/// openai-completions / openai-responses / anthropic-messages 三种，所以列表里
/// 不该出现第四种协议的服务 —— 一个选了必然失败的选项比没有这个选项更糟。
library model_providers;

import 'package:flutter/material.dart';

import 'dsh_tokens.dart';

// ── 协议 ────────────────────────────────────────────────────────────────────

/// OpenAI Chat Completions。自建服务（Ollama / vLLM / LM Studio / one-api）
/// 绝大多数说这个，所以它也是默认值。
const String kProtocolOpenAICompletions = 'openai-completions';

/// OpenAI Responses。
const String kProtocolOpenAIResponses = 'openai-responses';

/// Anthropic Messages（官方端点与 DeepSeek 的 `/anthropic` 路由都说这个）。
const String kProtocolAnthropicMessages = 'anthropic-messages';

/// 下拉框里的三个协议，顺序即展示顺序。与 `LlmConfig.PROTOCOLS` 一一对应。
const List<String> kLlmProtocols = <String>[
  kProtocolOpenAICompletions,
  kProtocolOpenAIResponses,
  kProtocolAnthropicMessages,
];

/// 缺省协议，与 `LlmConfig.DEFAULT_PROTOCOL` 相同。
const String kDefaultLlmProtocol = kProtocolOpenAICompletions;

// ── 提供商目录 ──────────────────────────────────────────────────────────────

/// 选择列表里「自定义」那一条的 id。
///
/// 它不是提供商，而是一个**动作**：把用户送到「自己填 BASE URL / 模型名」的流程。
/// 放在同一张表里返回，是为了让调用方只有一条分支要写。
const String kCustomProviderId = 'custom';

/// 一个可预填的第三方提供商。
///
/// [model] 为空表示「这家没有能替用户决定的模型名」—— 那种情况下表单会把它留空，
/// 由用户填（校验会拦住空值，不会静默保存一个调不通的配置）。
class ModelProviderSpec {
  /// 稳定 id，同时是列表项的 Key（`provider-option-<id>`）。
  final String id;

  /// 列表里的名字。
  final String name;

  /// 选中后写进「本机接入点」的 BASE URL。
  final String baseURL;

  /// 选中后预填的模型名；空串 = 留空由用户填。
  final String model;

  /// 写进 `llm.json` 的 protocol，必须属于 [kLlmProtocols]。
  final String protocol;

  /// 列表里的一行说明：协议名 + key 在哪拿。
  final String note;

  const ModelProviderSpec({
    required this.id,
    required this.name,
    required this.baseURL,
    required this.model,
    required this.protocol,
    required this.note,
  });
}

/// 三家可预填的提供商。
///
/// 顺序是刻意的：DeepSeek 在最前（这个 App 的默认路由就是它），然后是另外两家
/// 主流兼容服务。「自定义」不在表里 —— 它不是提供商。
const List<ModelProviderSpec> kThirdPartyProviders = <ModelProviderSpec>[
  ModelProviderSpec(
    id: 'deepseek',
    name: 'DeepSeek 官方 API',
    baseURL: 'https://api.deepseek.com/v1',
    model: 'deepseek-chat',
    protocol: kProtocolOpenAICompletions,
    note: 'OpenAI 兼容 · key 在 platform.deepseek.com 创建',
  ),
  ModelProviderSpec(
    id: 'openai',
    name: 'OpenAI',
    baseURL: 'https://api.openai.com/v1',
    model: 'gpt-4o-mini',
    protocol: kProtocolOpenAICompletions,
    note: 'OpenAI 兼容 · key 在 platform.openai.com 创建',
  ),
  ModelProviderSpec(
    id: 'anthropic',
    name: 'Anthropic',
    baseURL: 'https://api.anthropic.com',
    model: 'claude-sonnet-4-5',
    protocol: kProtocolAnthropicMessages,
    note: 'Anthropic Messages · 模型名可换成你账号里的 id',
  ),
];

/// 按 id 找一家；找不到返回 null（列表里混进未知 id 时不该炸）。
ModelProviderSpec? providerById(String id) {
  for (final spec in kThirdPartyProviders) {
    if (spec.id == id) return spec;
  }
  return null;
}

// ── 校验 ────────────────────────────────────────────────────────────────────

/// 一次校验的结果：三个字段各自的错误，null 表示这一格通过。
///
/// 分字段而不是只给一句话，是因为错误要显示在**对应的输入框下面**：把「请填写
/// API Key」摆在保存按钮旁边，用户还得自己找是哪一格空着。
class LlmEndpointErrors {
  /// BASE URL 的问题。
  final String? baseURL;

  /// 模型名的问题。
  final String? model;

  /// API Key 的问题。
  final String? apiKey;

  const LlmEndpointErrors({this.baseURL, this.model, this.apiKey});

  /// 全部通过。
  static const LlmEndpointErrors none = LlmEndpointErrors();

  /// 是否有任何一格不合格。
  bool get hasError => baseURL != null || model != null || apiKey != null;

  /// 第一个错误，给「保存」按钮旁边那行用（逐格错误已经在输入框下面了）。
  String? get first => baseURL ?? model ?? apiKey;

  /// 去掉某一格的错误（用户开始改这一格时调用，避免红字一直挂着）。
  LlmEndpointErrors without({bool baseURL = false, bool model = false, bool apiKey = false}) {
    return LlmEndpointErrors(
      baseURL: baseURL ? null : this.baseURL,
      model: model ? null : this.model,
      apiKey: apiKey ? null : this.apiKey,
    );
  }
}

/// 校验「本机接入点」的三个必填项。
///
/// 规则与原生侧 `LlmConfig.save()` 的拒绝条件对齐（那里是最后一道闸，这里是让
/// 用户在点保存之前就看到问题的那一道）：
///
///   * BASE URL 必须 http(s)，并且有主机名、不带 query / fragment ——
///     pi-ai 用 Fetch 发请求，后两种会被下游直接拒；
///   * 模型名不能只由空格组成；
///   * API Key 必须非空：`llm.json` 里的 key 是整体覆盖写的，留空保存等于把
///     已有的 key 抹掉，那不该是一次点击的副作用。
LlmEndpointErrors validateLlmEndpoint({
  required String baseURL,
  required String model,
  required String apiKey,
}) {
  final url = baseURL.trim();
  final name = model.trim();
  final key = apiKey.trim();
  return LlmEndpointErrors(
    baseURL: _urlProblem(url),
    model: name.isEmpty ? '请填写模型名' : null,
    apiKey: key.isEmpty ? '请填写 API Key' : null,
  );
}

/// BASE URL 的问题；null = 通过。文案照抄原生侧，用户搜得到同一个说法。
String? _urlProblem(String url) {
  if (url.isEmpty) return '请填写 BASE URL';
  if (!url.startsWith('http://') && !url.startsWith('https://')) {
    return 'BASE URL 必须以 http:// 或 https:// 开头';
  }
  final uri = Uri.tryParse(url);
  if (uri == null || uri.host.isEmpty) return 'BASE URL 缺少主机名';
  if (uri.query.isNotEmpty) return 'BASE URL 不能带查询参数（?…）';
  if (uri.hasFragment) return 'BASE URL 不能带片段（#…）';
  return null;
}

// ── 选择列表 ────────────────────────────────────────────────────────────────

/// 「第三方模型提供商」点开后那张列表。
///
/// 每一项都写清楚**协议**和**能预填什么**：用户点之前就该知道选完会得到什么，
/// 而不是点完才发现协议不对。返回值是 [ModelProviderSpec.id]，或
/// [kCustomProviderId]（最后那一条是「自定义」的动作，不是一家提供商）。
class ModelProviderPicker extends StatelessWidget {
  const ModelProviderPicker({Key? key}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 14, 18, 18),
          child: Column(
            key: const Key('provider-picker'),
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '选择模型提供商',
                style: TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w600,
                  color: t.labelPrimary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '选中后会预填 BASE URL、模型与协议，你只需要再填 API Key。',
                style: TextStyle(fontSize: 11.5, height: 1.6, color: t.labelTertiary),
              ),
              const SizedBox(height: 12),
              for (final spec in kThirdPartyProviders) ...[
                _ProviderOption(
                  optionKey: Key('provider-option-${spec.id}'),
                  name: spec.name,
                  note: spec.note,
                  detail: '${spec.model} · ${spec.protocol}',
                  onTap: () => Navigator.of(context).pop(spec.id),
                ),
                const SizedBox(height: 8),
              ],
              Divider(height: 9, thickness: DshTokens.hairline, color: t.borderL2),
              _ProviderOption(
                optionKey: const Key('provider-option-$kCustomProviderId'),
                name: '自定义',
                note: '自建网关 / 其他兼容服务：自己填 BASE URL 与模型名',
                detail: 'openai-completions 起步',
                onTap: () => Navigator.of(context).pop(kCustomProviderId),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 列表里的一行：名字 + 说明 + 「模型 · 协议」。
///
/// 三行竖排而不是「左文字右详情」：360 宽的手机上右对齐那一列会把名字挤成两行，
/// 而模型 id + 协议名加起来有 30 多个字符，横排必然溢出。
class _ProviderOption extends StatelessWidget {
  final Key optionKey;
  final String name;
  final String note;
  final String detail;
  final VoidCallback onTap;

  const _ProviderOption({
    required this.optionKey,
    required this.name,
    required this.note,
    required this.detail,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return InkWell(
      key: optionKey,
      borderRadius: BorderRadius.circular(DshTokens.radiusMd),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
        decoration: BoxDecoration(
          color: t.bgLayer1,
          borderRadius: BorderRadius.circular(DshTokens.radiusMd),
          border: Border.all(color: t.borderL4, width: DshTokens.hairline),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name,
                    style: TextStyle(fontSize: 14, height: 20 / 14, color: t.labelPrimary),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    note,
                    style: TextStyle(fontSize: 11, height: 1.5, color: t.labelTertiary),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    detail,
                    style: TextStyle(
                      fontSize: 10.5,
                      height: 1.5,
                      fontFamily: 'monospace',
                      color: t.labelSecondary,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(Icons.chevron_right, size: 18, color: t.labelSecondary),
            ),
          ],
        ),
      ),
    );
  }
}
