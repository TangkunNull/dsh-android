/// 设置界面的展示层中文化：命名空间 id / 字段 key → 中文显示名。
///
/// 这里是**纯展示映射**：RPC、ops 的 `path`、草稿里的键名一律仍用原始 key
/// （`apiKey` / `maxDepth` / `web-search-deepseek`…）。改这一张表不会影响
/// `settings/mutate` 的载荷，只是让用户在表单上先看到人话。
///
/// 映射不到（项目自己定义的字段、上游新加的字段）一律回退成原始 key ——
/// 宁可露出一个英文 key，也不要显示一个编出来的中文名。
///
/// 中文名的来源（上游 `zh` 词典，改字之前先去那边搜一遍）：
///
///   * `dsh-client-ui-settings-subagent/lib/client.js:60-71`
///     —— 标题「子智能体」、`subagentMaxDepth`「最大递归深度」等；
///   * `dsh-client-ui-settings-agent-loop/lib/client.js:28`
///     —— 标题「Agent 循环」；
///   * `dsh-client-ui-settings-shell/lib/client.js:30-34`
///     —— 标题「终端」、`timeoutMs`「命令超时（毫秒）」、
///     `maxOutputBytes`「单流输出上限（字节）」；
///   * `dsh-client-ui-settings-web-search/lib/client.js:44-61`
///     —— 标题「网页搜索」、`apiKey`「API Key」、`maxUses`「单次请求最多搜索次数」、
///     `count`「每次搜索结果数」、`baseUrl`「Messages API 基础地址」等；
///   * `dsh-client-ui-settings-models/lib/client.js:3558-3574`
///     —— `model`「模型」、`maxTokens`「最大输出 token 数」、`contextWindow`「上下文窗口」。
///
/// 上游字典里没有单独条目的（`maxActiveSubagents`、`maxParallelToolCalls`、
/// `apiKeyEnv`、终端其余字段、`web` 命名空间等）按同一套术语自拟，注释里标了
/// 依据，不冒充上游原文。
library settings_i18n;

/// 字段 key → 中文标签。
///
/// 覆盖五个内置命名空间 schema 的真实 property 名 + 常见通用字段：
///   * `subagent`：`maxDepth` / `maxActiveSubagents`
///   * `web-search-deepseek`：`apiKey` / `apiKeyEnv` / `baseURL` / `model` /
///     `apiVersion` / `maxTokens` / `maxUses`
///   * `web-deepseek-api`：`apiKey` / `apiKeyEnv` / `baseURL` / `count` /
///     `sendOriginalQuestion`
///   * `agent-loop`：`maxParallelToolCalls`
///   * `bash-sandbox` / `pwsh-sandbox`：`cwd` / `timeoutMs` / `maxTimeoutMs` /
///     `maxOutputBytes` / `maxSpillBytes` / `graceMs`
const Map<String, String> kSettingsFieldLabels = <String, String>{
  // ── 凭据与接口 ────────────────────────────────────────────────────────
  'apiKey': 'API 密钥',
  'apiKeyEnv': 'API 密钥环境变量',
  'apiKeyHeader': 'API 密钥请求头',
  'baseURL': '接口地址（Base URL）',
  'baseUrl': '接口地址（Base URL）',
  'endpoint': '服务地址',
  'url': '地址（URL）',
  'host': '主机',
  'port': '端口',
  'headers': '请求头',
  'extraHeaders': '附加请求头',
  'apiVersion': 'API 版本',
  'model': '模型',
  'models': '模型目录',
  'modelOverrides': '模型覆盖',
  'provider': '提供方',
  'providers': '提供方列表',
  'searchProvider': '搜索提供方',
  'fetchProvider': '抓取提供方',
  'name': '名称',
  'displayName': '显示名称',
  'description': '说明',
  'enabled': '启用',

  // ── 请求预算 / 超时 ───────────────────────────────────────────────────
  'maxTokens': '最大输出 token 数',
  'defaultMaxTokens': '默认最大输出 token 数',
  'temperature': '温度',
  'contextWindow': '上下文窗口',
  'defaultContextWindow': '默认上下文窗口',
  'timeout': '超时时间',
  'timeoutMs': '命令超时（毫秒）',
  'maxTimeoutMs': '最长超时（毫秒）',
  'graceMs': '宽限时间（毫秒）',
  'streamIdleTimeoutMs': '流空闲超时（毫秒）',
  'websocketConnectTimeoutMs': 'WebSocket 连接超时（毫秒）',
  'maxOutputBytes': '单流输出上限（字节）',
  'maxSpillBytes': '溢出转存上限（字节）',
  'maxUses': '单次请求最多搜索次数',
  'count': '每次搜索结果数',
  'sendOriginalQuestion': '发送原始问题',

  // ── 子智能体 / Agent 循环 ─────────────────────────────────────────────
  'maxDepth': '最大递归深度',
  'maxActiveSubagents': '最大并发子智能体数',
  'maxParallelToolCalls': '最大并发工具调用数',

  // ── 终端 / 工具 ───────────────────────────────────────────────────────
  'cwd': '工作目录',
  'workdir': '工作目录',
  'command': '命令',
  'args': '参数',
  'env': '环境变量',
  'allowedTools': '允许的工具',

  // ── 其他常见字段 ──────────────────────────────────────────────────────
  'id': '标识',
  'transport': '传输方式',
  'server': '服务器',
  'thresholds': '阈值',
  'include': '包含规则',
  'exclude': '排除规则',
  'argumentsPreviewChars': '参数预览字数',
  'retryPolicy': '重试策略',
  'reasoning': '推理',
  'reasoningEfforts': '推理等级',
};

/// 字段 key → 中文标签；映射不到时回退成原始 key。
String settingsFieldLabel(String key) => kSettingsFieldLabels[key] ?? key;

/// 这个字段有没有中文标签（没有时界面只显示原始 key，不重复画两份）。
bool settingsFieldLabeled(String key) => kSettingsFieldLabels.containsKey(key);

/// 「中文名 · 原 key」的对照写法，方便用户拿 key 去查文档。
String settingsFieldLabelWithKey(String key) {
  final label = settingsFieldLabel(key);
  return label == key ? key : '$label · $key';
}

/// 命名空间 id → 中文显示名。
///
/// 上游各设置页 `plugins.item` 的标题只到「页面」一级（「网页搜索」「终端」），
/// 而一个页面下面挂的命名空间是多个（`web-search-deepseek` /
/// `web-deepseek-api` / `web`），所以括号里带上协议/平台限定，用户才分得清
/// 现在在改的是哪一块。
///
/// `web` 是 `dsh-web` 服务的选择命名空间（`searchProvider` / `fetchProvider`，
/// 见 `dsh-client-ui-settings-web-search/lib/client.js:377-398`），上游没有给它
/// 单独的中文名，这里按它的职责叫「网页服务提供方」。
const Map<String, String> kSettingsNamespaceLabels = <String, String>{
  'subagent': '子智能体',
  'web-search-deepseek': '网页搜索（DeepSeek）',
  'web-deepseek-api': '网页搜索 API（DeepSeek）',
  'web': '网页服务提供方',
  'agent-loop': 'Agent 循环',
  'bash-sandbox': '终端（Bash）',
  'pwsh-sandbox': '终端（PowerShell）',
  // 其他会出现在设置快照里的命名空间（插件/模型页用）。
  'mcp-server': 'MCP 服务器',
  'model-providers': '模型提供方',
  'repeat-tool-reminder': '重复工具提醒',
  'subagent-model-selection': '子智能体模型选择',
};

/// 命名空间 id → 中文显示名；映射不到时回退成原始 id。
String settingsNamespaceLabel(String ns) => kSettingsNamespaceLabels[ns] ?? ns;

/// 「中文名 · 原 id」的对照写法（只读卡片、错误说明里用）。
String settingsNamespaceLabelWithId(String ns) {
  final label = settingsNamespaceLabel(ns);
  return label == ns ? ns : '$label · $ns';
}

/// JS 的 `Number.MAX_SAFE_INTEGER`（2^53 - 1）。
///
/// schemastery 给没有上限的数字字段填的就是这个值（见
/// `test/fixtures/settings_describe.json` 里 `subagent.*` 的 `max`）。它表示
/// 「没设上限」，不是用户需要读的一个数 —— 界面上要按「无上限」处理。
const num kJsMaxSafeInteger = 9007199254740991;

/// 上限是不是「没上限」（JS 安全整数上限及以上）。
bool settingsRangeUnbounded(num? max) => max != null && max >= kJsMaxSafeInteger;

/// 单个数字字段的范围提示。
///
/// 规则：
///   * 有上下限（正常范围）→ `范围 a – b`；
///   * 上限是 JS 安全整数上限 → 只显示 `≥ a`（用户不需要看到 9007199254740991）；
///   * 只有下限 → `不小于 a`（保持原样）；
///   * 只有上限 → `不大于 b`；上限是 JS 安全整数上限时不出提示（没有信息量）；
///   * 都没有 → 有步长给 `步长 s`，否则不出提示。
String? settingsRangeHint({num? min, num? max, num? step}) {
  final unbounded = settingsRangeUnbounded(max);
  if (min != null && max != null) {
    if (unbounded) return '≥ ${_formatNum(min)}';
    return '范围 ${_formatNum(min)} – ${_formatNum(max)}';
  }
  if (min != null) return '不小于 ${_formatNum(min)}';
  if (max != null) {
    if (unbounded) return null;
    return '不大于 ${_formatNum(max)}';
  }
  if (step != null && step > 1) return '步长 ${_formatNum(step)}';
  return null;
}

/// 数字数组「每一项」的范围提示（措辞与单字段不同：`每项在 a – b 之间`）。
String? settingsItemRangeHint(num? min, num? max) {
  final unbounded = settingsRangeUnbounded(max);
  if (min != null && max != null) {
    if (unbounded) return '每项 ≥ ${_formatNum(min)}';
    return '每项在 ${_formatNum(min)} – ${_formatNum(max)} 之间';
  }
  if (min != null) return '每项不小于 ${_formatNum(min)}';
  if (max != null) {
    if (unbounded) return null;
    return '每项不大于 ${_formatNum(max)}';
  }
  return null;
}

String _formatNum(num n) => n == n.roundToDouble() ? '${n.toInt()}' : '$n';
