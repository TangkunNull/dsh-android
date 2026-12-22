/// 设置 →「内置插件」的只读库存页（上游 `dsh-client-ui-settings-plugin-inventory`）。
///
/// 结构、文案与数据形状逐条照上游：
///   * 组件：`dsh-client-ui-settings-plugin-inventory/lib/client.js` 122–640 行；
///   * 中文文案：同文件 640–678 行的 `zh` 字典；
///   * 样式：同文件 57 行的 `qSYn7G_*` CSS；
///   * 数据：`dsh-host-plugin-inventory/lib/typert.host.js` 的
///     `pluginInventory/list` 结果（`entries` + 可缺省的 `agentPresets`）。
///
/// 这一页只读：装 / 启停 / 卸载在顶层「插件」页，两处不重复写入口。
library plugin_inventory;

import 'dart:async';

import 'package:flutter/material.dart';

import 'dsh_tokens.dart';
import 'harness_client.dart';
import 'plugin_api.dart';
import 'unix_bridge.dart' show HarnessCommandError;

// ---- 文案（上游 zh 字典 640–678 行） -----------------------------------------

const String kInventoryError = '暂时无法读取插件。';
const String kInventoryRetry = '重试';
const String kInventorySearch = '搜索插件';
const String kInventoryEmpty = '暂无插件。';
const String kInventoryEmptySearch = '没有匹配的插件。';
const String kInventoryPresetTitle = '会话插件';
const String kInventoryPresetSubtitle = '由 Agent 预设按会话组成';
const String kInventorySwitcherLabel = '选择要查看的 Agent 预设';
const String kInventoryGlobalTitle = '全局插件';
const String kInventoryGlobalSubtitle = '系统与所有会话共用';
const String kInventoryPresetProvidedDetail = '全局已停用，由 Agent 预设按会话提供';
const String kInventoryEnabledIn = '启用于';
const String kInventoryModuleLabel = '完整名称';
const String kInventoryFromPreset = '来自';
const String kInventoryCondition = '禁用条件';
const String kInventoryConfiguration = '配置状态';
const String kInventoryRuntime = '运行状态';
const String kInventoryLoading = '正在读取插件…';

const String kTagEnabled = '已启用';
const String kTagDisabled = '已停用';
const String kTagConditional = '条件启用';
const String kTagPresetEnabled = '预设中启用';
const String kTagFailed = '启动失败';

const String kPhaseUnobserved = '未运行';
const String kPhasePending = '等待依赖';
const String kPhaseLoading = '加载中';
const String kPhaseActive = '运行中';
const String kPhaseFailed = '启动失败';
const String kPhaseUnloading = '卸载中';

/// 上游 `BUILT_IN_PRESET_KEYS`（`client.js` 11–28 行）的 zh 名称。
///
/// 内置预设不发布 `name`，显示名走词典键 `presetStandardName` 等；这里把
/// `dsh-client-ui-agent-preset` 词典里的中文值抄过来。
const Map<String, String> kBuiltInPresetNames = <String, String>{
  'standard': '标准模式',
  'ptc': 'PTC 模式',
  'minimal': '极简模式',
  'cordis': '创造模式',
};

// ---- 数据模型（上游 `typert.host.js` 1–52 行） -------------------------------

/// 包的显示元信息。`title` / `description` 在 schema 里是
/// `string | Record<string, string>`，保留原样在 [PluginInventoryMeta.resolveText]
/// 时按当前中文本地化取。
class PluginInventoryMeta {
  final Object? title;
  final Object? description;

  /// base64 图片 data URL（上游说明：按图片渲染，不内联成 markup）。
  final String? icon;

  /// 包元信息的本地诊断；有它时插件仍然可管理。
  final String? error;

  const PluginInventoryMeta(
      {this.title, this.description, this.icon, this.error});

  factory PluginInventoryMeta.fromJson(Map<String, dynamic> j) =>
      PluginInventoryMeta(
        title: j['title'],
        description: j['description'],
        icon: j['icon']?.toString(),
        error: j['error']?.toString(),
      );

  static PluginInventoryMeta? maybe(Object? raw) => raw is Map
      ? PluginInventoryMeta.fromJson(Map<String, dynamic>.from(raw))
      : null;
}

/// `pluginInventory/list` 的一个 Loader entry。
class PluginInventoryEntry {
  final String entryId;
  final String moduleName;
  final PluginInventoryMeta? meta;
  final bool enabled;
  final String? fiberPhase;
  final String? diagnostic;

  const PluginInventoryEntry({
    required this.entryId,
    required this.moduleName,
    this.meta,
    this.enabled = false,
    this.fiberPhase,
    this.diagnostic,
  });

  factory PluginInventoryEntry.fromJson(Map<String, dynamic> j) =>
      PluginInventoryEntry(
        entryId: (j['entryId'] ?? '').toString(),
        moduleName: (j['moduleName'] ?? '').toString(),
        meta: PluginInventoryMeta.maybe(j['meta']),
        enabled: j['enabled'] == true,
        fiberPhase: j['fiberPhase']?.toString(),
        diagnostic: j['diagnostic']?.toString(),
      );
}

/// 某个 Agent 预设里的一行组件。`enabled` 是 `bool | 'conditional'`。
class PluginInventoryRow {
  final String? entryId;
  final String moduleName;
  final PluginInventoryMeta? meta;

  /// `true` / `false` / `conditional`。上游把 `'conditional'` 留给
  /// 未挂载组合上的 `!!js` 禁用表达式。
  final String enabledState;
  final String? condition;
  final String? fiberPhase;

  const PluginInventoryRow({
    this.entryId,
    required this.moduleName,
    this.meta,
    this.enabledState = 'false',
    this.condition,
    this.fiberPhase,
  });

  factory PluginInventoryRow.fromJson(Map<String, dynamic> j) {
    final raw = j['enabled'];
    final state =
        raw is bool ? (raw ? 'true' : 'false') : (raw ?? 'false').toString();
    return PluginInventoryRow(
      entryId: j['entryId']?.toString(),
      moduleName: (j['moduleName'] ?? '').toString(),
      meta: PluginInventoryMeta.maybe(j['meta']),
      enabledState: state,
      condition: j['condition']?.toString(),
      fiberPhase: j['fiberPhase']?.toString(),
    );
  }

  bool get enabled => enabledState == 'true';
}

/// 一个 Agent 预设的组合。`broken` 非空时 `rows` 为空，表示这份组合读不出来。
class PluginInventoryPreset {
  final String id;
  final String? name;
  final bool isDefault;
  final String? broken;
  final List<PluginInventoryRow> rows;

  const PluginInventoryPreset({
    required this.id,
    this.name,
    this.isDefault = false,
    this.broken,
    this.rows = const [],
  });

  factory PluginInventoryPreset.fromJson(Map<String, dynamic> j) =>
      PluginInventoryPreset(
        id: (j['id'] ?? '').toString(),
        name: j['name']?.toString(),
        isDefault: j['isDefault'] == true,
        broken: j['broken']?.toString(),
        rows: ((j['rows'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) =>
                PluginInventoryRow.fromJson(Map<String, dynamic>.from(e)))
            .toList(),
      );
}

/// `pluginInventory/list` 的一整份快照。
class PluginInventorySnapshot {
  final bool managementAvailable;
  final List<PluginInventoryEntry> entries;

  /// 只有部署里组合了 agent-preset roster 时才出现。
  final List<PluginInventoryPreset> agentPresets;

  const PluginInventorySnapshot({
    this.managementAvailable = false,
    this.entries = const [],
    this.agentPresets = const [],
  });

  factory PluginInventorySnapshot.fromJson(Map<String, dynamic> j) =>
      PluginInventorySnapshot(
        managementAvailable: j['managementAvailable'] == true,
        entries: ((j['entries'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) =>
                PluginInventoryEntry.fromJson(Map<String, dynamic>.from(e)))
            .toList(),
        agentPresets: ((j['agentPresets'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) =>
                PluginInventoryPreset.fromJson(Map<String, dynamic>.from(e)))
            .toList(),
      );
}

/// bridge 的 `pluginInventory/list` 调用。
class PluginInventoryApi {
  final HarnessBridge bridge;

  const PluginInventoryApi(this.bridge);

  static const Duration listTimeout = Duration(seconds: 30);

  Future<PluginInventorySnapshot> list() async {
    final frame = await bridge.request(
      <String, dynamic>{
        't': 'rpc',
        'ns': 'pluginInventory',
        'method': 'list',
        'args': <String, dynamic>{},
      },
      timeout: listTimeout,
    );
    final v = frame['v'];
    if (v is! Map)
      throw const HarnessCommandError('pluginInventory', 'list 回复缺少 v');
    return PluginInventorySnapshot.fromJson(Map<String, dynamic>.from(v));
  }
}

/// 运行时没挂 `pluginInventory` 服务（旧宿主 / 精简部署）的可识别错误。
///
/// 这时回退到 `plugins/list` 合成只有全局插件的快照，而不是把整页变成错误：
/// 用户想看的是「装了什么、跑没跑」，不是被一个可选 RPC 缺席卡住。
bool isPluginInventoryUnsupported(Object error) {
  final code = error is HarnessCommandError ? error.code.toLowerCase() : '';
  final hay = '$code ${error.toString()}'.toLowerCase();
  if (hay.contains('unknown') &&
      (hay.contains('method') ||
          hay.contains('ns') ||
          hay.contains('service'))) {
    return true;
  }
  const tokens = <String>[
    'unknown-method',
    'method-not-found',
    'no active remote',
    'no-active-remote',
    'remote-not-found',
    'service-not-found',
    'unknown-service',
    'no provider',
    'not mounted',
    'plugininventory',
  ];
  for (final token in tokens) {
    if (hay.contains(token)) {
      // `pluginInventory` 出现在 message 里是常态：只有伴随「找不到」才算缺席。
      if (token == 'plugininventory') continue;
      return true;
    }
  }
  return hay.contains('plugininventory') &&
      (hay.contains('unknown') ||
          hay.contains('not found') ||
          hay.contains('no '));
}

/// 用 `plugins/list` 的实时条目合成「只有全局插件」的快照。
///
/// 上游 `pluginInventory/list` 没有 agentPresets（可缺省）时本来就只渲染全局组；
/// 回退快照因此是同一个形状，不需要另造一套 UI。
PluginInventorySnapshot snapshotFromCatalog(PluginCatalog catalog) {
  final entries = <PluginInventoryEntry>[];
  final seen = <String>{};
  if (catalog.plugins.isNotEmpty) {
    for (final p in catalog.plugins) {
      if (!seen.add(p.entryId)) continue;
      entries.add(PluginInventoryEntry(
        entryId: p.entryId,
        moduleName: p.moduleName,
        meta: PluginInventoryMeta(
          title: p.title.isEmpty ? null : p.title,
        ),
        enabled: p.enabled,
        fiberPhase: p.fiberPhase,
      ));
    }
  } else {
    for (final b in catalog.bundles) {
      final parts = b.partList;
      if (parts == null) continue;
      for (final part in parts) {
        if (!seen.add(part.entryId)) continue;
        final phase = part.state == 'running'
            ? 'active'
            : part.state == 'failed'
                ? 'failed'
                : null;
        entries.add(PluginInventoryEntry(
          entryId: part.entryId,
          moduleName: part.moduleName,
          meta: PluginInventoryMeta(
            title: part.title.isEmpty ? null : part.title,
            description: part.description.isEmpty ? null : part.description,
          ),
          enabled: part.enabled,
          fiberPhase: phase,
        ));
      }
    }
  }
  return PluginInventorySnapshot(
    managementAvailable: true,
    entries: entries,
    agentPresets: const [],
  );
}

// ---- 文本解析（client.js 125–170 行） ----------------------------------------

/// `resolveText`：record 取 zh，其次 zh-CN、en，最后第一条非空字符串。
String resolveInventoryText(Object? value) {
  if (value == null) return '';
  if (value is String) return value;
  if (value is Map) {
    for (final locale in const ['zh', 'zh-CN', 'en']) {
      final v = value[locale];
      if (v is String && v.isNotEmpty) return v;
    }
    for (final v in value.values) {
      if (v is String && v.isNotEmpty) return v;
    }
  }
  return value.toString();
}

/// 上游 `moduleShortName`（client.js 126–128 行）：去 scope、去已知前缀。
String pluginModuleShortName(String moduleName) {
  var name = moduleName;
  if (name.startsWith('@')) {
    final slash = name.indexOf('/');
    if (slash >= 0) name = name.substring(slash + 1);
  }
  name = name.replaceFirst(RegExp(r'^cordis:'), '');
  name = name.replaceFirst(RegExp(r'^cordis-plugin-'), '');
  name = name.replaceFirst(RegExp(r'^dsh-(?:host-|client-)?'), '');
  return name;
}

/// `entrySubtitle`（client.js 130–132 行）：去掉组合专用的 `include:` 标记。
String pluginEntrySubtitle(String entryId) =>
    entryId.replaceFirst(RegExp(r'^include:'), '');

/// `idAddsToTitle`（client.js 134–136 行）：id 存在且去掉 `include:` 后与标题不同。
bool pluginIdAddsToTitle(String? entryId, String title) =>
    entryId != null && pluginEntrySubtitle(entryId) != title;

/// `@deepseek-ai/dsh-base` 的中文显示名。
const String kDshBaseDisplayName = 'DSH 基础核心包';

String _friendlyModuleTitle(String moduleName) {
  if (moduleName == '@deepseek-ai/dsh-base') return kDshBaseDisplayName;
  return pluginModuleShortName(moduleName);
}

class PluginInventoryText {
  final String title;
  final String? description;

  const PluginInventoryText(this.title, this.description);
}

/// `pluginText`（client.js 142–148 行）：标题取 meta.title 本地化，否则短名；
/// 描述取 meta.description 本地化，空串当作没有。
PluginInventoryText pluginInventoryText(
    PluginInventoryMeta? meta, String moduleName) {
  final rawTitle = meta?.title;
  String title;
  if (rawTitle is Map) {
    final resolved = resolveInventoryText(rawTitle);
    title = resolved.isEmpty ? _friendlyModuleTitle(moduleName) : resolved;
  } else if (rawTitle is String && rawTitle.isNotEmpty) {
    title = rawTitle == '@deepseek-ai/dsh-base'
        ? kDshBaseDisplayName
        : pluginModuleShortName(rawTitle);
  } else {
    title = _friendlyModuleTitle(moduleName);
  }
  final rawDescription = meta?.description;
  final desc = resolveInventoryText(rawDescription);
  return PluginInventoryText(title, desc.isEmpty ? null : desc);
}

bool _matchesInventoryText({
  required String normalizedQuery,
  required String moduleName,
  required String? entryId,
  required PluginInventoryMeta? meta,
}) {
  if (normalizedQuery.isEmpty) return true;
  final text = pluginInventoryText(meta, moduleName);
  return <String?>[moduleName, entryId, text.title, text.description].any(
      (value) =>
          value != null && value.toLowerCase().contains(normalizedQuery));
}

/// 上游 `phaseLabel`（client.js 122–124 行）。
String inventoryPhaseLabel(String? phase) {
  switch (phase) {
    case null:
      return kPhaseUnobserved;
    case 'pending':
      return kPhasePending;
    case 'loading':
      return kPhaseLoading;
    case 'active':
      return kPhaseActive;
    case 'failed':
      return kPhaseFailed;
    case 'unloading':
      return kPhaseUnloading;
    default:
      return kPhaseUnobserved;
  }
}

/// 上游 `presetDisplayText`（client.js 44–54 行）：内置预设走词典，其余用发布名或 id。
String inventoryPresetName(PluginInventoryPreset preset) {
  if (preset.name == null && kBuiltInPresetNames.containsKey(preset.id)) {
    return kBuiltInPresetNames[preset.id]!;
  }
  return preset.name ?? preset.id;
}

/// 上游 `presetLabel`（client.js 165–170 行）。
String inventoryPresetLabel(PluginInventoryPreset preset) {
  final name = inventoryPresetName(preset);
  if (preset.broken != null) return '$name（加载失败）';
  if (preset.isDefault) return '$name（默认）';
  return name;
}

/// 上游 `fallbackPreset`（client.js 161–163 行）。
PluginInventoryPreset? inventoryFallbackPreset(
    List<PluginInventoryPreset> presets) {
  for (final preset in presets) {
    if (preset.isDefault) return preset;
  }
  return presets.isEmpty ? null : presets.first;
}

/// 上游 `showsPhaseDot`（client.js 255–257 行）。
bool inventoryShowsPhaseDot(String? phase) =>
    phase == 'pending' || phase == 'loading' || phase == 'unloading';

// ---- 组件（client.js 282–635 行） --------------------------------------------

/// 设置「内置插件」分区的只读库存视图。
///
/// [loader] 供测试注入假快照；不传时走 [bridge] 的 `pluginInventory/list`，
/// 服务缺席且可识别时回退到 `plugins/list`。
class PluginInventorySection extends StatefulWidget {
  final HarnessBridge? bridge;
  final Future<PluginInventorySnapshot> Function()? loader;

  const PluginInventorySection({super.key, this.bridge, this.loader});

  @override
  State<PluginInventorySection> createState() => _PluginInventorySectionState();
}

enum _InventoryStatus { loading, ready, error }

class _PluginInventorySectionState extends State<PluginInventorySection> {
  _InventoryStatus _status = _InventoryStatus.loading;
  PluginInventorySnapshot? _snapshot;
  String _query = '';
  String? _expandedKey;
  String? _chosenPresetId;
  bool? _presetOpen;
  bool? _globalOpen;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant PluginInventorySection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.bridge, widget.bridge) ||
        !identical(oldWidget.loader, widget.loader)) {
      unawaited(_load());
    }
  }

  Future<PluginInventorySnapshot> _loadDefault() async {
    final bridge = widget.bridge;
    if (bridge == null) {
      throw const HarnessCommandError('offline', '运行时未连接');
    }
    try {
      return await PluginInventoryApi(bridge).list();
    } catch (e) {
      if (!isPluginInventoryUnsupported(e)) rethrow;
      final catalog = await PluginApi(bridge).list();
      return snapshotFromCatalog(catalog);
    }
  }

  Future<void> _load() async {
    final gen = ++_request;
    setState(() {
      _status = _InventoryStatus.loading;
      _snapshot = null;
    });
    try {
      final loader = widget.loader;
      final snapshot = loader != null ? await loader() : await _loadDefault();
      if (!mounted || gen != _request) return;
      setState(() {
        _snapshot = snapshot;
        _status = _InventoryStatus.ready;
      });
    } catch (_) {
      if (!mounted || gen != _request) return;
      setState(() {
        _status = _InventoryStatus.error;
        _snapshot = null;
      });
    }
  }

  void _toggleExpanded(String key) {
    setState(() => _expandedKey = _expandedKey == key ? null : key);
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final snapshot = _status == _InventoryStatus.ready ? _snapshot : null;
    // 上游 `.section{width:100%;max-width:760px;flex-direction:column;gap:14px}`。
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 760),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_status == _InventoryStatus.loading)
            const _InventorySkeleton(key: Key('plugin-inventory-loading')),
          if (_status == _InventoryStatus.error)
            _InventoryFailure(
                text: kInventoryError, onRetry: () => unawaited(_load())),
          if (snapshot != null) _buildCatalog(context, t, snapshot),
        ],
      ),
    );
  }

  Widget _buildCatalog(
      BuildContext context, DshTokens t, PluginInventorySnapshot snapshot) {
    final normalizedQuery = _query.trim().toLowerCase();
    final searching = normalizedQuery.isNotEmpty;
    final presets = snapshot.agentPresets;
    final entries = snapshot.entries;

    PluginInventoryPreset? selected;
    for (final preset in presets) {
      if (preset.id == _chosenPresetId) selected = preset;
    }
    selected ??= inventoryFallbackPreset(presets);

    // 上游 enabledIn（client.js 314–323 行）：哪些预设真正启用了某个 moduleName。
    final enabledIn = <String, List<PluginInventoryPreset>>{};
    for (final preset in presets) {
      for (final row in preset.rows) {
        if (!row.enabled) continue;
        final groups = enabledIn.putIfAbsent(
            row.moduleName, () => <PluginInventoryPreset>[]);
        if (!groups.contains(preset)) groups.add(preset);
      }
    }

    // 上游 325–328 行：失败条目排在前，其余保持 Loader 顺序。
    final failedEntries = <PluginInventoryEntry>[];
    final regularEntries = <PluginInventoryEntry>[];
    for (final entry in entries) {
      if (entry.fiberPhase == 'failed') {
        failedEntries.add(entry);
      } else {
        regularEntries.add(entry);
      }
    }

    bool entryMatch(PluginInventoryEntry entry) => _matchesInventoryText(
          normalizedQuery: normalizedQuery,
          moduleName: entry.moduleName,
          entryId: entry.entryId,
          meta: entry.meta,
        );
    bool rowMatch(PluginInventoryRow row) => _matchesInventoryText(
          normalizedQuery: normalizedQuery,
          moduleName: row.moduleName,
          entryId: row.entryId,
          meta: row.meta,
        );

    final filteredFailed = failedEntries.where(entryMatch).toList();
    final filteredRegular = regularEntries.where(entryMatch).toList();
    final globalCount = filteredFailed.length + filteredRegular.length;
    final selectedRows = selected == null
        ? const <PluginInventoryRow>[]
        : selected.rows.where(rowMatch).toList();
    final otherPresetMatches = searching
        ? presets
            .where((preset) =>
                !identical(preset, selected) && preset.rows.any(rowMatch))
            .toList()
        : const <PluginInventoryPreset>[];
    final otherMatchCount = otherPresetMatches.fold<int>(
      0,
      (total, preset) => total + preset.rows.where(rowMatch).length,
    );
    final presetEffectiveOpen = searching || (_presetOpen ?? true);
    final globalEffectiveOpen = searching || (_globalOpen ?? false);
    final nothingMatches = searching &&
        globalCount == 0 &&
        selectedRows.isEmpty &&
        otherPresetMatches.isEmpty;

    final children = <Widget>[
      _InventorySearch(
        initialValue: _query,
        onChanged: (value) => setState(() => _query = value),
      ),
      if (entries.isEmpty && presets.isEmpty)
        Text(kInventoryEmpty,
            style: TextStyle(
                fontSize: 13, height: 20 / 13, color: t.labelTertiary)),
      if (nothingMatches)
        Text(kInventoryEmptySearch,
            style: TextStyle(
                fontSize: 13, height: 20 / 13, color: t.labelTertiary)),
      if (selected != null)
        _buildPresetGroup(
          context,
          t,
          snapshot: snapshot,
          presets: presets,
          selected: selected,
          selectedRows: selectedRows,
          otherPresetMatches: otherPresetMatches,
          otherMatchCount: otherMatchCount,
          open: presetEffectiveOpen,
          searching: searching,
        ),
      if (entries.isNotEmpty)
        _buildGlobalGroup(
          t,
          entries: filteredFailed,
          regularEntries: filteredRegular,
          enabledIn: enabledIn,
          open: globalEffectiveOpen && globalCount > 0,
          hasBorder: selected != null,
        ),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < children.length; i += 1) ...[
          if (i > 0) const SizedBox(height: 12),
          children[i],
        ],
      ],
    );
  }

  Widget _buildPresetGroup(
    BuildContext context,
    DshTokens t, {
    required PluginInventorySnapshot snapshot,
    required List<PluginInventoryPreset> presets,
    required PluginInventoryPreset selected,
    required List<PluginInventoryRow> selectedRows,
    required List<PluginInventoryPreset> otherPresetMatches,
    required int otherMatchCount,
    required bool open,
    required bool searching,
  }) {
    final cards = <Widget>[];
    for (var i = 0; i < selectedRows.length; i += 1) {
      final row = selectedRows[i];
      final key = 'preset:${selected.id}:$i';
      final text = pluginInventoryText(row.meta, row.moduleName);
      final failed = row.fiberPhase == 'failed';
      final stateText = failed
          ? kTagFailed
          : row.enabled
              ? kTagEnabled
              : row.enabledState == 'false'
                  ? kTagDisabled
                  : kTagConditional;
      final kind = failed
          ? _TagKind.failed
          : row.enabled
              ? _TagKind.enabled
              : row.enabledState == 'false'
                  ? _TagKind.disabled
                  : _TagKind.conditional;
      cards.add(_InventoryCard(
        rowKey: key,
        moduleName: row.moduleName,
        title: text.title,
        description: text.description,
        metadataError:
            row.meta?.error == null ? null : '包元信息错误：${row.meta!.error}',
        entryId: row.entryId,
        failed: failed,
        expanded: _expandedKey == key,
        onToggle: () => _toggleExpanded(key),
        trailing: _CardTrailing(
          kind: kind,
          label: stateText,
          phase: row.enabled ? row.fiberPhase : null,
        ),
        facts: [
          MapEntry<String, String>(
              kInventoryFromPreset, inventoryPresetName(selected)),
          MapEntry<String, String>(kInventoryConfiguration, stateText),
          if (row.fiberPhase != null)
            MapEntry<String, String>(
                kInventoryRuntime, inventoryPhaseLabel(row.fiberPhase)),
          if (row.condition != null)
            MapEntry<String, String>(kInventoryCondition, row.condition!),
        ],
      ));
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _GroupTitleRow(
          toggleKey: const Key('plugin-inventory-preset-toggle'),
          title: kInventoryPresetTitle,
          open: open,
          onToggle: () => setState(() => _presetOpen = !open),
          trailing: _PresetSwitcher(
            presets: presets,
            selected: selected,
            onSelect: (id) => setState(() => _chosenPresetId = id),
          ),
        ),
        _GroupSubtitle(text: kInventoryPresetSubtitle),
        if (open) ...[
          const SizedBox(height: 10),
          Builder(builder: (context) {
            final body = <Widget>[
              if (selected.broken != null) _BrokenNote(text: selected.broken!),
              if (selectedRows.isNotEmpty) _CardsGrid(children: cards),
              if (otherMatchCount > 0)
                _MatchesHint(
                  count: otherMatchCount,
                  presets: otherPresetMatches,
                  onJump: (id) => setState(() => _chosenPresetId = id),
                ),
            ];
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < body.length; i += 1) ...[
                  if (i > 0) const SizedBox(height: 10),
                  body[i],
                ],
              ],
            );
          }),
        ],
      ],
    );
  }

  Widget _buildGlobalGroup(
    DshTokens t, {
    required List<PluginInventoryEntry> entries,
    required List<PluginInventoryEntry> regularEntries,
    required Map<String, List<PluginInventoryPreset>> enabledIn,
    required bool open,
    required bool hasBorder,
  }) {
    final cards = <Widget>[
      for (final entry in entries) _globalCard(entry, null),
      for (final entry in regularEntries)
        _globalCard(entry, entry.enabled ? null : enabledIn[entry.moduleName]),
    ];
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _GroupTitleRow(
          toggleKey: const Key('plugin-inventory-global-toggle'),
          title: kInventoryGlobalTitle,
          open: open,
          onToggle: () => setState(() => _globalOpen = !open),
        ),
        _GroupSubtitle(text: kInventoryGlobalSubtitle),
        if (open && cards.isNotEmpty) ...[
          const SizedBox(height: 10),
          _CardsGrid(children: cards),
        ],
      ],
    );
    if (!hasBorder) return body;
    return Container(
      padding: const EdgeInsets.only(top: 14),
      decoration: BoxDecoration(
        border: Border(
            top: BorderSide(color: t.borderL2, width: DshTokens.hairline)),
      ),
      child: body,
    );
  }

  Widget _globalCard(
      PluginInventoryEntry entry, List<PluginInventoryPreset>? providers) {
    final key = 'global:${entry.entryId}';
    final text = pluginInventoryText(entry.meta, entry.moduleName);
    final failed = entry.fiberPhase == 'failed';
    final stateText = failed
        ? kTagFailed
        : providers != null
            ? kTagPresetEnabled
            : entry.enabled
                ? kTagEnabled
                : kTagDisabled;
    final kind = failed
        ? _TagKind.failed
        : providers != null
            ? _TagKind.preset
            : entry.enabled
                ? _TagKind.enabled
                : _TagKind.disabled;
    final facts = <MapEntry<String, String>>[];
    if (providers != null) {
      facts.add(MapEntry<String, String>(
          kInventoryConfiguration, kInventoryPresetProvidedDetail));
      facts.add(MapEntry<String, String>(
        kInventoryEnabledIn,
        providers.map(inventoryPresetName).join(' · '),
      ));
    } else {
      facts.add(MapEntry<String, String>(
          kInventoryConfiguration, entry.enabled ? kTagEnabled : kTagDisabled));
      if (entry.enabled) {
        facts.add(MapEntry<String, String>(
            kInventoryRuntime, inventoryPhaseLabel(entry.fiberPhase)));
      }
    }
    return _InventoryCard(
      rowKey: key,
      moduleName: entry.moduleName,
      title: text.title,
      description: text.description,
      metadataError:
          entry.meta?.error == null ? null : '包元信息错误：${entry.meta!.error}',
      entryId: entry.entryId,
      failed: failed,
      expanded: _expandedKey == key,
      onToggle: () => _toggleExpanded(key),
      trailing: _CardTrailing(
        kind: kind,
        label: stateText,
        phase: entry.enabled ? entry.fiberPhase : null,
      ),
      facts: facts,
    );
  }
}

// ---- 子组件 ------------------------------------------------------------------

class _InventorySearch extends StatefulWidget {
  final String initialValue;
  final ValueChanged<String> onChanged;

  const _InventorySearch({required this.initialValue, required this.onChanged});

  @override
  State<_InventorySearch> createState() => _InventorySearchState();
}

class _InventorySearchState extends State<_InventorySearch> {
  late final TextEditingController _controller =
      TextEditingController(text: widget.initialValue);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return SizedBox(
      height: 36,
      child: TextField(
        key: const Key('plugin-inventory-search'),
        controller: _controller,
        onChanged: widget.onChanged,
        textAlignVertical: TextAlignVertical.center,
        style: TextStyle(fontSize: 13, color: t.labelPrimary),
        decoration: InputDecoration(
          isDense: true,
          contentPadding: const EdgeInsets.only(left: 36, right: 34),
          hintText: kInventorySearch,
          hintStyle: TextStyle(fontSize: 13, color: t.labelTertiary),
          prefixIcon: Icon(Icons.search, size: 16, color: t.labelTertiary),
          prefixIconConstraints:
              const BoxConstraints(minWidth: 36, minHeight: 36),
          filled: true,
          fillColor: t.bgLayer1,
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(DshTokens.radiusMd),
            borderSide:
                BorderSide(color: t.borderL4, width: DshTokens.hairline),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(DshTokens.radiusMd),
            borderSide: BorderSide(color: t.stateBusinessPrimary, width: 1),
          ),
        ),
      ),
    );
  }
}

class _GroupTitleRow extends StatelessWidget {
  final Key toggleKey;
  final String title;
  final bool open;
  final VoidCallback onToggle;
  final Widget? trailing;

  const _GroupTitleRow({
    required this.toggleKey,
    required this.title,
    required this.open,
    required this.onToggle,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 36),
      child: Row(
        children: [
          InkWell(
            key: toggleKey,
            onTap: onToggle,
            borderRadius: BorderRadius.circular(DshTokens.radiusSm),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                AnimatedRotation(
                  turns: open ? 0 : -0.25,
                  duration: const Duration(milliseconds: 140),
                  child: Icon(Icons.keyboard_arrow_down,
                      size: 12, color: t.labelTertiary),
                ),
                const SizedBox(width: 8),
                Text(
                  title,
                  style: TextStyle(
                      fontSize: 14,
                      height: 22 / 14,
                      fontWeight: FontWeight.w400,
                      color: t.labelPrimary),
                ),
              ],
            ),
          ),
          const Spacer(),
          if (trailing != null) trailing!,
        ],
      ),
    );
  }
}

class _GroupSubtitle extends StatelessWidget {
  final String text;
  const _GroupSubtitle({required this.text});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Padding(
      padding: const EdgeInsets.only(left: 20),
      child: Transform.translate(
        offset: const Offset(0, -6),
        child: Text(
          text,
          style:
              TextStyle(fontSize: 12, height: 18 / 12, color: t.labelTertiary),
        ),
      ),
    );
  }
}

class _PresetSwitcher extends StatelessWidget {
  final List<PluginInventoryPreset> presets;
  final PluginInventoryPreset selected;
  final ValueChanged<String> onSelect;

  const _PresetSwitcher(
      {required this.presets, required this.selected, required this.onSelect});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final moduleTone =
        t.raw('--dsw-alias-bg-module-platform', fallback: t.bgLayer2);
    return PopupMenuButton<String>(
      key: const Key('plugin-inventory-preset-switcher'),
      tooltip: kInventorySwitcherLabel,
      onSelected: onSelect,
      color: t.bgLayer2,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(DshTokens.radiusMd)),
      itemBuilder: (context) => [
        for (final preset in presets)
          PopupMenuItem<String>(
            key: Key('plugin-inventory-preset-option-${preset.id}'),
            value: preset.id,
            child: Text(
              inventoryPresetLabel(preset),
              style: TextStyle(fontSize: 13, color: t.labelPrimary),
            ),
          ),
      ],
      child: Container(
        height: 36,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        decoration: BoxDecoration(
            color: moduleTone,
            borderRadius: BorderRadius.circular(DshTokens.radiusMd)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 240),
              child: Text(
                inventoryPresetLabel(selected),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 14, height: 22 / 14, color: t.labelPrimary),
              ),
            ),
            const SizedBox(width: 12),
            Icon(Icons.keyboard_arrow_down, size: 12, color: t.labelTertiary),
          ],
        ),
      ),
    );
  }
}

class _CardsGrid extends StatelessWidget {
  final List<Widget> children;
  const _CardsGrid({required this.children});

  @override
  Widget build(BuildContext context) {
    if (children.isEmpty) return const SizedBox.shrink();
    // 上游 CSS 容器查询 `@container plugin-inventory (width<=520px)`：<=520 一列，
    // 否则 `repeat(2, minmax(0,1fr))`，gap 10。
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth > 520) {
          final width = (constraints.maxWidth - 10) / 2;
          return Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              for (final child in children) SizedBox(width: width, child: child)
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < children.length; i += 1) ...[
              if (i > 0) const SizedBox(height: 10),
              children[i],
            ],
          ],
        );
      },
    );
  }
}

class _InventoryCard extends StatelessWidget {
  final String rowKey;
  final String moduleName;
  final String title;
  final String? description;
  final String? metadataError;
  final String? entryId;
  final bool failed;
  final bool expanded;
  final VoidCallback onToggle;
  final Widget trailing;
  final List<MapEntry<String, String>> facts;

  const _InventoryCard({
    required this.rowKey,
    required this.moduleName,
    required this.title,
    this.description,
    this.metadataError,
    this.entryId,
    required this.failed,
    required this.expanded,
    required this.onToggle,
    required this.trailing,
    required this.facts,
  });

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final moduleTone =
        t.raw('--dsw-alias-bg-module-platform', fallback: t.bgLayer2);
    final borderColor = failed
        ? t.stateError.withOpacity(0.45)
        : expanded
            ? t.borderL3
            : t.borderL4;
    final showIdentity = pluginIdAddsToTitle(entryId, title);
    return Container(
      key: Key('plugin-inventory-card-$rowKey'),
      decoration: BoxDecoration(
        color: t.bgLayer2,
        borderRadius: BorderRadius.circular(DshTokens.radiusXl),
        border: Border.all(color: borderColor, width: DshTokens.hairline),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Material(
            color: expanded
                ? t.raw('--dsw-alias-interactive-bg-hover',
                    fallback: Colors.transparent)
                : Colors.transparent,
            child: ConstrainedBox(
              // 上游 `.cardContent{min-height:52px;padding:12px 14px}`。
              constraints: const BoxConstraints(minHeight: 52),
              child: InkWell(
                onTap: onToggle,
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Tooltip(
                              message: moduleName,
                              child: Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 14,
                                  height: 20 / 14,
                                  fontWeight: FontWeight.w500,
                                  color: t.labelPrimary,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              trailing,
                              const SizedBox(width: 8),
                              AnimatedRotation(
                                turns: expanded ? 0.5 : 0,
                                duration: const Duration(milliseconds: 140),
                                child: Icon(Icons.keyboard_arrow_down,
                                    size: 12, color: t.labelTertiary),
                              ),
                            ],
                          ),
                        ],
                      ),
                      if (description != null) ...[
                        const SizedBox(height: 2),
                        Text(
                          description!,
                          maxLines: expanded ? null : 2,
                          overflow: expanded
                              ? TextOverflow.clip
                              : TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 12,
                              height: 18 / 12,
                              color: t.labelTertiary),
                        ),
                      ],
                      if (showIdentity) ...[
                        const SizedBox(height: 6),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 1),
                            decoration: BoxDecoration(
                              color: moduleTone,
                              borderRadius:
                                  BorderRadius.circular(DshTokens.radiusXs),
                            ),
                            child: Text(
                              pluginEntrySubtitle(entryId!),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 12,
                                height: 18 / 12,
                                color: t.labelSecondary,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (metadataError != null)
            Container(
              width: double.infinity,
              color: t.stateError.withOpacity(0.08),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              child: Text(
                metadataError!,
                style: TextStyle(
                    fontSize: 12, height: 18 / 12, color: t.stateError),
              ),
            ),
          if (expanded)
            Container(
              key: Key('plugin-inventory-details-$rowKey'),
              decoration: BoxDecoration(
                color: moduleTone,
                border: Border(
                    top: BorderSide(
                        color: t.borderL2, width: DshTokens.hairline)),
              ),
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
              child: _CardFacts(
                  moduleName: moduleName, entryId: entryId, facts: facts),
            ),
        ],
      ),
    );
  }
}

class _CardFacts extends StatelessWidget {
  final String moduleName;
  final String? entryId;
  final List<MapEntry<String, String>> facts;

  const _CardFacts(
      {required this.moduleName, required this.entryId, required this.facts});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    // 上游 CardFacts（client.js 239–248 行）：完整 entryId 在最上面，dl 第一行是
    // 「完整名称 / moduleName」，再跟各卡片自己的事实行。
    final rows = <MapEntry<String, String>>[
      MapEntry<String, String>(kInventoryModuleLabel, moduleName),
      ...facts,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (entryId != null)
          Text(
            entryId!,
            style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                height: 18 / 12,
                color: t.labelPrimary),
          ),
        const SizedBox(height: 8),
        for (var i = 0; i < rows.length; i += 1) ...[
          if (i > 0) const SizedBox(height: 6),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 76,
                child: Text(
                  rows[i].key,
                  style: TextStyle(
                      fontSize: 11, height: 17 / 11, color: t.labelTertiary),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  rows[i].value,
                  style: TextStyle(
                      fontSize: 12, height: 17 / 12, color: t.labelSecondary),
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

enum _TagKind { enabled, disabled, conditional, preset, failed }

class _CardTrailing extends StatelessWidget {
  final _TagKind kind;
  final String label;
  final String? phase;

  const _CardTrailing({required this.kind, required this.label, this.phase});

  Color _tone(DshTokens t) {
    switch (kind) {
      case _TagKind.disabled:
        return t.labelSecondary;
      case _TagKind.conditional:
        return t.stateWarn;
      case _TagKind.preset:
        return t.stateBusinessPrimary;
      case _TagKind.failed:
        return t.stateError;
      case _TagKind.enabled:
        return t.labelSecondary;
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final showDot = phase != null && inventoryShowsPhaseDot(phase);
    final tone = _tone(t);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (showDot) ...[
          Tooltip(
            message: inventoryPhaseLabel(phase),
            child: Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: phase == 'pending'
                    ? t.labelTertiary
                    : t.stateBusinessPrimary,
              ),
            ),
          ),
          const SizedBox(width: 8),
        ],
        if (kind != _TagKind.enabled)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: tone.withOpacity(0.1),
              borderRadius: BorderRadius.circular(DshTokens.radiusXs),
            ),
            child: Text(label,
                style: TextStyle(fontSize: 11, height: 16 / 11, color: tone)),
          ),
      ],
    );
  }
}

class _MatchesHint extends StatelessWidget {
  final int count;
  final List<PluginInventoryPreset> presets;
  final ValueChanged<String> onJump;

  const _MatchesHint(
      {required this.count, required this.presets, required this.onJump});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Wrap(
      spacing: 8,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          '其他预设中还有 $count 个匹配：',
          style:
              TextStyle(fontSize: 12, height: 18 / 12, color: t.labelTertiary),
        ),
        for (final preset in presets)
          InkWell(
            key: Key('plugin-inventory-jump-${preset.id}'),
            onTap: () => onJump(preset.id),
            child: Text(
              inventoryPresetName(preset),
              style: TextStyle(
                  fontSize: 12, height: 18 / 12, color: t.stateBusinessPrimary),
            ),
          ),
      ],
    );
  }
}

class _BrokenNote extends StatelessWidget {
  final String text;
  const _BrokenNote({required this.text});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: t.stateError.withOpacity(0.08),
        borderRadius: BorderRadius.circular(DshTokens.radiusLg),
      ),
      child: Text(
        text,
        style: TextStyle(fontSize: 12, height: 18 / 12, color: t.stateError),
      ),
    );
  }
}

class _InventoryFailure extends StatelessWidget {
  final String text;
  final VoidCallback onRetry;

  const _InventoryFailure({required this.text, required this.onRetry});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Row(
      children: [
        Container(
            width: 6,
            height: 6,
            decoration:
                BoxDecoration(color: t.stateError, shape: BoxShape.circle)),
        const SizedBox(width: 6),
        Text(text,
            style:
                TextStyle(fontSize: 13, height: 20 / 13, color: t.stateError)),
        const SizedBox(width: 10),
        OutlinedButton(
          key: const Key('plugin-inventory-retry'),
          onPressed: onRetry,
          style: OutlinedButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            minimumSize: Size.zero,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            side: BorderSide(color: t.borderL3, width: DshTokens.hairline),
            shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(DshTokens.radiusSm)),
          ),
          child: Text(kInventoryRetry,
              style: TextStyle(fontSize: 13, color: t.labelPrimary)),
        ),
      ],
    );
  }
}

class _InventorySkeleton extends StatelessWidget {
  const _InventorySkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final skeleton = t.raw('--dsw-alias-bg-skeleton', fallback: t.borderL1);
    Widget bar() => Container(
          height: 12,
          width: double.infinity,
          decoration: BoxDecoration(
              color: skeleton,
              borderRadius: BorderRadius.circular(DshTokens.radiusXs)),
        );
    Widget card() => Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
          decoration: BoxDecoration(
            color: t.bgLayer2,
            borderRadius: BorderRadius.circular(DshTokens.radiusXl),
            border: Border.all(color: t.borderL4, width: DshTokens.hairline),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              FractionallySizedBox(widthFactor: 0.4, child: bar()),
              const SizedBox(height: 8),
              FractionallySizedBox(
                  widthFactor: 0.8,
                  child: Container(
                    height: 12,
                    decoration: BoxDecoration(
                        color: skeleton,
                        borderRadius:
                            BorderRadius.circular(DshTokens.radiusXs)),
                  )),
            ],
          ),
        );
    return Semantics(
      label: kInventoryLoading,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final twoCols = constraints.maxWidth > 520;
          final width =
              twoCols ? (constraints.maxWidth - 10) / 2 : constraints.maxWidth;
          return Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              for (var i = 0; i < 4; i += 1)
                SizedBox(width: width, child: card())
            ],
          );
        },
      ),
    );
  }
}
