/// 插件市场（Discover）。
///
/// 数据来自 `pluginMarket` RPC（见 `market_api.dart`）：
///
/// ```
/// 插件市场                            索引 2 个
/// [ 搜索插件                                    ]
/// ─────────────────────────────────────────────
///  鲸鱼宠物  dsh-plugin-whale-pet        v0.2.9
///  一只会游泳的鲸鱼 · 作者 someone       [安装]
///  ...
/// ```
///
/// 三条与这一轮其它页面一致的要求：
///
///   1. **安装不另造流程**：走 `plugin_console.dart` 的 `showInstallDialog`
///      （预填市场条目给的 `install.spec` + `install.registry`）。安装是长任务，
///      进度、取消、`too-late` 这些边角只该有一份实现。
///   2. 空 / 加载 / 错误三态分开；某个索引读失败要说清是哪个 URL 失败，
///      不能让整页变成「没有结果」。
///   3. 索引里**没有**星标 / 下载量字段（`MarketPlugin` 只有 name / title /
///      description / icon / author / homepage / repository / metadata /
///      versions），所以不显示这两个数 —— 显示一个编出来的数字比留空更糟。
library market_page;

import 'dart:async';

import 'package:flutter/material.dart';

import 'dsh_tokens.dart';
import 'market_api.dart';
import 'plugin_api.dart';
import 'plugin_console.dart';

const String kMarketTitle = '插件市场';
const String kMarketSearchHint = '搜索插件名称、作者或关键词';
const String kMarketIntro = '按已配置的索引搜索插件；装之前可以看说明和版本。';
const String kMarketEmpty = '没有匹配的插件。';
const String kMarketEmptyHint = '换个词试试，或者检查索引里是否有内容。';
const String kMarketNoIndex = '还没有配置任何插件索引。';
const String kMarketNoIndexHint = '插件索引是一个 JSON 文档，由市场维护者提供；点右上角「索引」可以添加。';
const String kMarketUnavailable = '运行时未连接，插件市场要等后端启动后才能读取。';

/// 插件市场页。`api == null` 时（没有内嵌运行时）如实说「未连接」。
class PluginMarketPage extends StatefulWidget {
  /// 插件管理 API：安装对话框要用它（`plugins/install` 那套长任务协议）。
  final PluginApi? api;

  /// 安装源，直接透给安装对话框。
  final PluginRegistries? registries;

  const PluginMarketPage({super.key, this.api, this.registries});

  @override
  State<PluginMarketPage> createState() => _PluginMarketPageState();
}

class _PluginMarketPageState extends State<PluginMarketPage> {
  MarketApi? _market;

  List<MarketIndex> _indexes = const [];

  /// 本地记住「曾经配置过」的索引 URL。
  ///
  /// `setIndexes` 是**整体替换**：关掉一个索引之后它就再也不会出现在
  /// `listIndexes` 里，用户无法在界面上把它打开回来。所以关掉时把 URL 记在
  /// 这里，管理面板里仍然列出它（只是未勾选）。
  final Set<String> _remembered = <String>{};

  List<MarketEntry> _entries = const [];

  /// 每个索引各自的失败原文（URL → message）。某个索引挂掉不该让整页变空白。
  final Map<String, String> _indexErrors = <String, String>{};

  bool _loading = false;
  String? _error;

  /// 只认最后一次搜索的回包（打字快时先发的可能后到）。
  int _generation = 0;

  final TextEditingController _search = TextEditingController();
  Timer? _debounce;

  /// 这次进来装成功过至少一个包 —— 返回时让插件页重拉列表。
  bool _didInstall = false;

  @override
  void initState() {
    super.initState();
    final api = widget.api;
    _market = api == null ? null : MarketApi(api.bridge);
    if (_market != null) unawaited(_bootstrap());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  Future<void> _bootstrap({bool announce = false}) async {
    final market = _market;
    if (market == null) return;
    setState(() {
      _loading = true;
      if (announce) _error = null;
    });
    try {
      final indexes = await market.listIndexes();
      if (!mounted) return;
      setState(() {
        _indexes = indexes;
        for (final i in indexes) {
          _remembered.add(i.url);
        }
      });
      await _runSearch();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = errorLabel(e);
      });
    }
  }

  /// 在**所有已配置索引**里搜一次，按包名去重合并。
  ///
  /// 上游 `search` 一次只吃一个 url，没有「跨索引搜」的方法。合并策略：同一个
  /// 包名在多个索引里出现时保留第一个（即配置顺序在前的那一个），因为
  /// 「哪个索引先声明」就是用户配置的优先级。
  Future<void> _runSearch() async {
    final market = _market;
    if (market == null) return;
    final gen = ++_generation;
    final urls = _indexes.map((i) => i.url).toList();
    if (urls.isEmpty) {
      setState(() {
        _entries = const [];
        _indexErrors.clear();
        _loading = false;
        _error = null;
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    final merged = <String, MarketEntry>{};
    final failures = <String, String>{};
    for (final url in urls) {
      try {
        final page = await market.search(url, text: _search.text);
        for (final e in page.entries) {
          merged.putIfAbsent(e.name, () => e);
        }
      } catch (e) {
        failures[url] = errorLabel(e);
      }
    }
    if (!mounted || gen != _generation) return;
    setState(() {
      _entries = merged.values.toList();
      _indexErrors
        ..clear()
        ..addAll(failures);
      _loading = false;
      // 全部索引都失败才算页面级错误；只有一部分失败时留在列表上方提示。
      _error = failures.length == urls.length
          ? failures.values.first
          : null;
    });
  }

  void _onQueryChanged(String _) {
    _debounce?.cancel();
    // 350ms：比键盘连打慢一点，比「按回车才搜」快 —— 手机上回车键常被当成换行。
    _debounce = Timer(const Duration(milliseconds: 350), () => unawaited(_runSearch()));
    setState(() {});
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text, style: const TextStyle(fontSize: 13))),
    );
  }

  Future<void> _install(MarketEntry entry) async {
    final api = widget.api;
    if (api == null) {
      _toast(kMarketUnavailable);
      return;
    }
    final target = entry.installTarget;
    if (target == null) {
      _toast('这个条目没有可安装的版本（索引里列出的版本都与当前 DSH 不兼容）。');
      return;
    }
    try {
      final installed = await showInstallDialog(
        context,
        api: api,
        registries: widget.registries,
        // 默认 spec 用市场条目给的 `install.spec`（包名 + 版本范围由索引决定，
        // 不在这里拼字符串），registry 也照它给的优先源传下去。
        initialSpec: target.spec,
        registry: target.registry,
      );
      if (!mounted) return;
      if (installed) {
        _didInstall = true;
        _toast('已安装 ${entry.title.isEmpty ? entry.name : entry.title}');
        await _runSearch();
      }
    } catch (e) {
      if (!mounted) return;
      _toast('安装没有完成：${errorLabel(e)}');
    }
  }

  Future<void> _openEntry(MarketEntry entry) async {
    final market = _market;
    if (market == null) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: DshTokens.of(context).bgBase,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(DshTokens.radiusLg)),
      ),
      builder: (_) => _EntrySheet(
        market: market,
        entry: entry,
        onInstall: () {
          Navigator.of(context).pop();
          unawaited(_install(entry));
        },
      ),
    );
  }

  Future<void> _openIndexSheet() async {
    final market = _market;
    if (market == null) return;
    final saved = await showModalBottomSheet<List<String>>(
      context: context,
      isScrollControlled: true,
      backgroundColor: DshTokens.of(context).bgBase,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(DshTokens.radiusLg)),
      ),
      builder: (_) => _IndexSheet(configured: _indexes, known: _remembered),
    );
    if (!mounted || saved == null) return;
    try {
      await market.setIndexes(saved);
      for (final url in saved) {
        _remembered.add(url);
      }
      if (!mounted) return;
      _toast('索引已更新');
      await _bootstrap();
    } catch (e) {
      if (!mounted) return;
      _toast('保存索引失败：${errorLabel(e)}');
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return WillPopScope(
      // Flutter 3.0 没有 PopScope（那是 3.12+）。系统返回键的结果拿不到，
      // 所以装成功过就先把结果塞回上一层：调用方靠 `true` 决定要不要刷新。
      onWillPop: () async {
        if (_didInstall) Navigator.of(context).pop(true);
        return !_didInstall;
      },
      child: Scaffold(
        backgroundColor: t.bgBase,
        appBar: AppBar(
          leading: IconButton(
            key: const Key('market-back'),
            icon: const Icon(Icons.arrow_back, size: 18),
            tooltip: '返回插件',
            onPressed: () => Navigator.of(context).pop(_didInstall),
          ),
          title: Text(
            kMarketTitle,
            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500, color: t.labelPrimary),
          ),
          actions: [
            if (_market != null)
              TextButton.icon(
                key: const Key('market-indexes'),
                onPressed: () => unawaited(_openIndexSheet()),
                icon: const Icon(Icons.tune, size: 16),
                label: Text(
                  '索引 ${_indexes.length}',
                  style: const TextStyle(fontSize: DshTokens.fontCaption),
                ),
              ),
          ],
        ),
        body: SafeArea(child: _body(t)),
      ),
    );
  }

  Widget _body(DshTokens t) {
    if (_market == null) {
      return ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          _Notice(key: const Key('market-offline'), text: kMarketUnavailable, tone: t.labelTertiary),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: TextField(
            key: const Key('market-search'),
            controller: _search,
            onChanged: _onQueryChanged,
            onSubmitted: (_) => unawaited(_runSearch()),
            style: const TextStyle(fontSize: DshTokens.fontSecondary),
            decoration: InputDecoration(
              isDense: true,
              hintText: kMarketSearchHint,
              hintStyle: const TextStyle(fontSize: DshTokens.fontCaption),
              prefixIcon: const Icon(Icons.search, size: 18),
              suffixIcon: _search.text.isEmpty
                  ? null
                  : IconButton(
                      key: const Key('market-search-clear'),
                      icon: const Icon(Icons.close, size: 16),
                      onPressed: () {
                        _search.clear();
                        setState(() {});
                        unawaited(_runSearch());
                      },
                    ),
              filled: true,
              fillColor: t.bgLayer2,
              contentPadding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(DshTokens.radiusMd),
                borderSide: BorderSide.none,
              ),
            ),
          ),
        ),
        Expanded(child: _results(t)),
      ],
    );
  }

  Widget _results(DshTokens t) {
    if (_loading && _entries.isEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        child: Column(
          key: const Key('market-loading'),
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('正在读取插件市场…', style: TextStyle(fontSize: DshTokens.fontCaption, color: t.labelTertiary)),
          ],
        ),
      );
    }
    if (_error != null && _entries.isEmpty) {
      return ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          _Notice(
            key: const Key('market-error'),
            text: '读不到插件市场\n$_error',
            tone: t.stateError,
            action: _TextAction(
              key: const Key('market-retry'),
              label: '重试',
              icon: Icons.refresh,
              onTap: () => unawaited(_bootstrap(announce: true)),
            ),
          ),
        ],
      );
    }
    if (_indexes.isEmpty) {
      return ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          _Notice(
            key: const Key('market-no-index'),
            text: kMarketNoIndex,
            tone: t.labelTertiary,
            action: Text(
              kMarketNoIndexHint,
              style: TextStyle(fontSize: DshTokens.fontMicro, height: 1.5, color: t.labelTertiary),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: ElevatedButton(
                key: const Key('market-add-index'),
                onPressed: () => unawaited(_openIndexSheet()),
                child: const Text('添加索引'),
              ),
            ),
          ),
        ],
      );
    }
    return ListView(
      key: const Key('market-results'),
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 28),
      children: [
        if (_indexErrors.isNotEmpty)
          _Notice(
            key: const Key('market-index-error'),
            text: '有 ${_indexErrors.length} 个索引读失败，结果可能不完整：\n'
                '${_indexErrors.entries.map((e) => '${e.key} — ${e.value}').join('\n')}',
            tone: t.stateWarn,
          ),
        if (_loading)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(children: [
              SizedBox(width: 11, height: 11, child: CircularProgressIndicator(strokeWidth: 1.6, color: t.labelTertiary)),
              const SizedBox(width: 8),
              Text('正在搜索…', style: TextStyle(fontSize: DshTokens.fontMicro, color: t.labelTertiary)),
            ]),
          ),
        if (_entries.isEmpty)
          _EmptyResult(key: const Key('market-empty'), query: _search.text)
        else ...[
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              '${_entries.length} 个插件 · $kMarketIntro',
              style: TextStyle(fontSize: DshTokens.fontMicro, height: 1.5, color: t.labelTertiary),
            ),
          ),
          for (final entry in _entries)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: _EntryCard(
                key: Key('market-entry-${entry.name}'),
                entry: entry,
                        onTap: () => unawaited(_openEntry(entry)),
                onInstall: entry.installable ? () => unawaited(_install(entry)) : null,
              ),
            ),
        ],
      ],
    );
  }
}

/// 搜索结果的一行。
class _EntryCard extends StatelessWidget {
  final MarketEntry entry;
  final VoidCallback onTap;
  final VoidCallback? onInstall;

  const _EntryCard({
    super.key,
    required this.entry,
    required this.onTap,
    this.onInstall,
  });

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final target = entry.installTarget;
    return Container(
      decoration: BoxDecoration(
        color: t.bgLayer2,
        borderRadius: BorderRadius.circular(DshTokens.radiusMd),
        border: Border.all(color: t.borderL4, width: DshTokens.hairline),
      ),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(DshTokens.radiusMd),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          entry.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            height: 22 / 14,
                            fontWeight: FontWeight.w500,
                            color: t.labelPrimary,
                          ),
                        ),
                        Text(
                          entry.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 10.5, fontFamily: 'monospace', color: t.labelTertiary),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 6),
                  if (onInstall != null)
                    TextButton(
                      key: Key('market-install-${entry.name}'),
                      onPressed: onInstall,
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                        minimumSize: const Size(0, 28),
                      ),
                      child: const Text('安装', style: TextStyle(fontSize: DshTokens.fontCaption)),
                    )
                  else
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        entry.installationLabel,
                        style: TextStyle(fontSize: DshTokens.fontMicro, color: t.labelTertiary),
                      ),
                    ),
                ],
              ),
              if (entry.description.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Text(
                    entry.description,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: DshTokens.fontCaption, height: 1.45, color: t.labelSecondary),
                  ),
                ),
              const SizedBox(height: 4),
              Wrap(
                spacing: 8,
                runSpacing: 2,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (entry.author.isNotEmpty)
                    Text(
                      '作者 ${entry.author}',
                      style: TextStyle(fontSize: DshTokens.fontMicro, color: t.labelTertiary),
                    ),
                  if (target != null)
                    Text(
                      'v${target.version}',
                      style: TextStyle(fontSize: DshTokens.fontMicro, fontFamily: 'monospace', color: t.labelTertiary),
                    ),
                  Text(
                    entry.installationLabel,
                    style: TextStyle(fontSize: DshTokens.fontMicro, color: t.labelTertiary),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 一个条目的详情（底部弹层）：说明摘要 + 版本 + 许可证 + 安装。
class _EntrySheet extends StatefulWidget {
  final MarketApi market;
  final MarketEntry entry;
  final VoidCallback onInstall;

  const _EntrySheet({
    required this.market,
    required this.entry,
    required this.onInstall,
  });

  @override
  State<_EntrySheet> createState() => _EntrySheetState();
}

class _EntrySheetState extends State<_EntrySheet> {
  MarketDetail? _detail;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    final entry = widget.entry;
    // `readEntryDetail` 的 version 必填，且必须是索引里列出的版本。
    final version = entry.installTarget?.version ??
        (entry.versions.isEmpty ? '' : entry.versions.first.version);
    if (version.isEmpty) {
      setState(() {
        _loading = false;
        _error = '索引没有为这个条目列出任何版本';
      });
      return;
    }
    try {
      final detail = await widget.market.readEntryDetail(
        url: entry.indexUrl,
        name: entry.name,
        version: version,
      );
      if (!mounted) return;
      setState(() {
        _detail = detail;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = errorLabel(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final entry = widget.entry;
    final detail = _detail;
    final license = detail == null ? null : licenseOf(detail.markdown);
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.8),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
          child: Column(
            key: const Key('market-detail-sheet'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          entry.label,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: t.labelPrimary),
                        ),
                        Text(
                          entry.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 10.5, fontFamily: 'monospace', color: t.labelTertiary),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    key: const Key('market-detail-close'),
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const SizedBox(height: 2),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    if (entry.description.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Text(
                          entry.description,
                          style: TextStyle(fontSize: DshTokens.fontSecondary, height: 1.5, color: t.labelSecondary),
                        ),
                      ),
                    _InfoRow(label: '索引', value: entry.indexUrl),
                    if (entry.author.isNotEmpty) _InfoRow(label: '作者', value: entry.author),
                    if (entry.category != null && entry.category!.isNotEmpty)
                      _InfoRow(label: '分类', value: entry.category!),
                    if (entry.labels.isNotEmpty) _InfoRow(label: '标签', value: entry.labels.join('、')),
                    if (entry.keywords.isNotEmpty) _InfoRow(label: '关键词', value: entry.keywords.join('、')),
                    if (entry.homepage != null && entry.homepage!.isNotEmpty)
                      _InfoRow(label: '主页', value: entry.homepage!),
                    if (entry.repositoryUrl != null && entry.repositoryUrl!.isNotEmpty)
                      _InfoRow(label: '仓库', value: entry.repositoryUrl!),
                    _InfoRow(label: '安装状态', value: entry.installationLabel),
                    if (license != null) _InfoRow(label: '许可证', value: license),
                    const SizedBox(height: 6),
                    _SectionLabel(text: '版本', tone: t.labelSecondary),
                    if (entry.versions.isEmpty)
                      Text('索引没有列出任何版本。',
                          style: TextStyle(fontSize: DshTokens.fontCaption, color: t.labelTertiary))
                    else
                      for (final v in entry.versions.take(8))
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 3),
                          child: Row(
                            children: [
                              Text(
                                'v${v.version}',
                                style: TextStyle(fontSize: DshTokens.fontCaption, fontFamily: 'monospace', color: t.labelPrimary),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  v.compatible
                                      ? (v.spec.isEmpty ? '可安装' : v.spec)
                                      : '与当前 DSH 不兼容：${v.incompatibleReason}',
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: DshTokens.fontMicro,
                                    color: v.compatible ? t.labelTertiary : t.stateWarn,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                    const SizedBox(height: 10),
                    _SectionLabel(text: '说明', tone: t.labelSecondary),
                    if (_loading)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        child: Text('正在读取说明…',
                            style: TextStyle(fontSize: DshTokens.fontCaption, color: t.labelTertiary)),
                      )
                    else if (_error != null)
                      _Notice(
                        key: const Key('market-detail-error'),
                        text: '读不到说明\n$_error',
                        tone: t.stateError,
                        action: _TextAction(label: '重试', icon: Icons.refresh, onTap: () => unawaited(_load())),
                      )
                    else if (detail == null || !detail.found)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Text(
                          '这个插件没有提供长说明（既没有语言文件也没有 README）。',
                          key: const Key('market-detail-none'),
                          style: TextStyle(fontSize: DshTokens.fontCaption, height: 1.5, color: t.labelTertiary),
                        ),
                      )
                    else
                      Container(
                        padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                        decoration: BoxDecoration(
                          color: t.bgLayer2,
                          borderRadius: BorderRadius.circular(DshTokens.radiusSm),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '来源：${detail.originLabel}',
                              style: TextStyle(fontSize: DshTokens.fontMicro, color: t.labelTertiary),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              summaryOf(detail.markdown, maxChars: 1200),
                              key: const Key('market-detail-markdown'),
                              style: TextStyle(fontSize: DshTokens.fontCaption, height: 1.55, color: t.labelSecondary),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      widget.entry.installTarget == null
                          ? '没有可安装的版本'
                          : '将安装 ${widget.entry.installTarget!.spec}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: DshTokens.fontMicro, fontFamily: 'monospace', color: t.labelTertiary),
                    ),
                  ),
                  const SizedBox(width: 8),
                  ElevatedButton(
                    key: const Key('market-detail-install'),
                    onPressed: widget.entry.installTarget == null ? null : widget.onInstall,
                    child: const Text('安装'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 索引管理（底部弹层）：勾选启用哪些索引 + 手动添加一个 URL。
///
/// 返回 `null` = 用户取消；返回列表 = 要保存的 URL 顺序（即显示顺序）。
class _IndexSheet extends StatefulWidget {
  final List<MarketIndex> configured;

  /// 本地记得的所有 URL（含已关闭的）。
  final Set<String> known;

  const _IndexSheet({required this.configured, required this.known});

  @override
  State<_IndexSheet> createState() => _IndexSheetState();
}

class _IndexSheetState extends State<_IndexSheet> {
  late final List<String> _order;
  late final Set<String> _selected;
  final TextEditingController _newUrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    final configuredUrls = widget.configured.map((i) => i.url).toList();
    _order = <String>[...configuredUrls, ...widget.known.where((u) => !configuredUrls.contains(u))];
    _selected = configuredUrls.toSet();
  }

  @override
  void dispose() {
    _newUrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final byUrl = {for (final i in widget.configured) i.url: i};
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(
          left: 16,
          right: 16,
          top: 12,
          bottom: 16 + MediaQuery.of(context).viewInsets.bottom,
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.8),
          child: Column(
            key: const Key('market-index-sheet'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text('插件索引',
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: t.labelPrimary)),
                  ),
                  IconButton(
                    key: const Key('market-index-close'),
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    if (_order.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        child: Text(
                          kMarketNoIndexHint,
                          style: TextStyle(fontSize: DshTokens.fontCaption, height: 1.5, color: t.labelTertiary),
                        ),
                      ),
                    for (final url in _order)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    byUrl[url]?.label ?? url,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: DshTokens.fontCaption, color: t.labelPrimary),
                                  ),
                                  Text(
                                    url,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 10, fontFamily: 'monospace', color: t.labelTertiary),
                                  ),
                                  if (byUrl[url]?.error != null)
                                    Text(
                                      '读取失败：${byUrl[url]!.error}',
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 10, color: t.stateWarn),
                                    ),
                                ],
                              ),
                            ),
                            Switch(
                              key: Key('market-index-toggle-$url'),
                              value: _selected.contains(url),
                              onChanged: (v) => setState(() {
                                if (v) {
                                  _selected.add(url);
                                } else {
                                  _selected.remove(url);
                                }
                              }),
                            ),
                          ],
                        ),
                      ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            key: const Key('market-index-url'),
                            controller: _newUrl,
                            autocorrect: false,
                            enableSuggestions: false,
                            style: const TextStyle(fontSize: DshTokens.fontCaption, fontFamily: 'monospace'),
                            decoration: const InputDecoration(
                              isDense: true,
                              hintText: 'https://example.com/plugins.json',
                              hintStyle: TextStyle(fontSize: DshTokens.fontMicro, fontFamily: 'monospace'),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        TextButton(
                          key: const Key('market-index-add'),
                          onPressed: () {
                            final url = _newUrl.text.trim();
                            if (url.isEmpty || !url.startsWith('http')) return;
                            setState(() {
                              if (!_order.contains(url)) _order.add(url);
                              _selected.add(url);
                              _newUrl.clear();
                            });
                          },
                          child: const Text('添加'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('取消'),
                  ),
                  const SizedBox(width: 8),
                  ElevatedButton(
                    key: const Key('market-index-save'),
                    // 顺序就是配置顺序：显示/搜索优先级都按它。
                    onPressed: () => Navigator.of(context).pop(
                      _order.where(_selected.contains).toList(),
                    ),
                    child: const Text('保存'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EmptyResult extends StatelessWidget {
  final String query;

  const _EmptyResult({super.key, required this.query});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 36),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.storefront_outlined, size: 26, color: t.labelCaption),
          const SizedBox(height: 10),
          Text(
            query.trim().isEmpty ? '索引里还没有插件。' : kMarketEmpty,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: DshTokens.fontSecondary, color: t.labelSecondary),
          ),
          const SizedBox(height: 6),
          Text(
            kMarketEmptyHint,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: DshTokens.fontCaption, height: 1.55, color: t.labelTertiary),
          ),
        ],
      ),
    );
  }
}

class _SectionLabel extends StatelessWidget {
  final String text;
  final Color tone;

  const _SectionLabel({required this.text, required this.tone});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Text(
        text,
        style: TextStyle(fontSize: DshTokens.fontMicro, fontWeight: FontWeight.w600, color: tone),
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  final String label;
  final String value;

  const _InfoRow({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 62,
            child: Text(label, style: TextStyle(fontSize: DshTokens.fontMicro, color: t.labelTertiary)),
          ),
          Expanded(
            child: Text(
              value,
              style: TextStyle(fontSize: DshTokens.fontCaption, height: 1.45, color: t.labelSecondary),
            ),
          ),
        ],
      ),
    );
  }
}

class _TextAction extends StatelessWidget {
  final String label;
  final IconData icon;
  final VoidCallback? onTap;

  const _TextAction({super.key, required this.label, required this.icon, this.onTap});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final enabled = onTap != null;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(DshTokens.radiusSm),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, size: 13, color: enabled ? t.labelPrimary : t.labelTertiary),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(fontSize: DshTokens.fontCaption, color: enabled ? t.labelPrimary : t.labelTertiary),
          ),
        ]),
      ),
    );
  }
}

class _Notice extends StatelessWidget {
  final String text;
  final Color tone;
  final Widget? action;

  const _Notice({super.key, required this.text, required this.tone, this.action});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: tone.withOpacity(0.05),
        borderRadius: BorderRadius.circular(DshTokens.radiusMd),
        border: Border.all(color: tone.withOpacity(0.18), width: DshTokens.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(text, style: TextStyle(fontSize: DshTokens.fontCaption, height: 1.5, color: tone)),
          if (action != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Align(alignment: Alignment.centerLeft, child: action!),
            ),
        ],
      ),
    );
  }
}

// ---- 文本工具 ---------------------------------------------------------------

/// 错误的可读形态：`[code] message` 原样（`HarnessCommandError.toString()`）。
String errorLabel(Object e) => e is Exception || e is Error ? '$e' : e.toString();

/// Markdown → 纯文本摘要。
///
/// 本仓库没有 Markdown 渲染器（`pubspec.yaml` 里一个第三方依赖都没有，这是为了
/// 能在 AGP 7.4 / Flutter 3.0 的旧工具链上稳定构建）。这里只做「读得懂」需要的
/// 最小处理：去掉代码围栏、标题井号、图片、链接的 URL 部分，压缩空行。
String summaryOf(String markdown, {int maxChars = 600}) {
  var text = markdown;
  text = text.replaceAll(RegExp(r'```[\s\S]*?```'), '（代码块）');
  text = text.replaceAll(RegExp(r'!\[[^\]]*\]\([^)]*\)'), '');
  text = text.replaceAllMapped(RegExp(r'\[([^\]]*)\]\([^)]*\)'), (m) => m.group(1) ?? '');
  text = text.replaceAll(RegExp(r'^\s{0,3}#{1,6}\s*', multiLine: true), '');
  text = text.replaceAll(RegExp(r'^\s*[-*+]\s+', multiLine: true), '· ');
  text = text.replaceAll(RegExp(r'[`*_>]'), '');
  text = text.replaceAll(RegExp(r'\n{3,}'), '\n\n');
  text = text.trim();
  if (text.length <= maxChars) return text;
  return '${text.substring(0, maxChars).trimRight()}…';
}

/// 从说明里捞许可证。
///
/// 索引格式**没有** license 字段（`MarketPlugin` 里没有，`PluginDetail` 也只有
/// markdown），所以只能从文档里读：优先匹配 `License: MIT` / `许可证：MIT`
/// 这类显式行，其次找独立的 `MIT License` / `AGPL-3.0` 之类。
/// 找不到就返回 null —— 界面不显示这一行，而不是写「未知」。
String? licenseOf(String markdown) {
  if (markdown.trim().isEmpty) return null;
  final explicit = RegExp(
    r'^\s*(?:#{1,6}\s*)?(?:\*\*)?\s*(?:license|licence|许可证|授权协议)\s*(?:\*\*)?\s*[:：]\s*(.+)$',
    multiLine: true,
    caseSensitive: false,
  ).firstMatch(markdown);
  if (explicit != null) {
    final raw = explicit.group(1)!.replaceAll(RegExp(r'[`*_\[\]]'), '').trim();
    if (raw.isNotEmpty) return raw.split(RegExp(r'\s{2,}')).first;
  }
  final named = RegExp(
    r'\b(AGPL-3\.0(?:-only|-or-later)?|GPL-3\.0(?:-only|-or-later)?|LGPL-3\.0|Apache-2\.0|MPL-2\.0|BSD-[23]-Clause|ISC|MIT)\b',
  ).firstMatch(markdown);
  return named?.group(1);
}
