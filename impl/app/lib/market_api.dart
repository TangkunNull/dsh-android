/// 插件市场（`pluginMarket` 命名空间）的 Dart 侧协议。
///
/// 与 `schedule_api.dart` 同一条路：桥的通用直通
/// （`{t:'rpc', ns:'pluginMarket', method, args}`），`args` 按形参名包一层。
///
/// 形参表以 `impl/node_modules/@deepseek-ai/dsh-plugin-market/lib/typert.host.js`
/// 的 `TYPERT.invocations` 为准：
///
/// ```
/// pluginMarket/listIndexes      params=[]                      → MarketIndexSummary[]
/// pluginMarket/setIndexes       params=['urls']                → void
/// pluginMarket/search           params=['url', 'query']        → MarketSearchResult
/// pluginMarket/readEntryDetail  params=['url','name','version','language','options']
///                                                              → PluginDetail
/// ```
///
/// `search` 的 `query` 是 `MarketQuery`（`lib/types/types.d.ts`）：
///
/// ```ts
/// interface MarketQuery {
///   text?: string; category?: string; labels?: readonly string[];
///   sort: MarketSort; offset: number; limit: number;
///   refresh?: boolean; fetchedAt?: number;
/// }
/// type MarketSort = { kind: 'index' } | { kind: 'relevance' }
///   | { kind: 'published'; direction: 'asc'|'desc' }
///   | { kind: 'key'; id: string; direction: 'asc'|'desc' };
/// ```
///
/// **索引里没有星标 / 下载量字段**（`MarketPlugin` 只有 name / title /
/// description / icon / author / homepage / repository / metadata / versions），
/// 所以界面不显示这两个数 —— 不是漏了，是这个格式不提供。
library market_api;

import 'harness_client.dart';

/// 本地化文本（上游 `LocalizedText = string | {en, [locale]}`）。
///
/// 索引里的标题/描述都是这个形状，取值顺序与桥里的 `pickText` 一致：
/// `zh` → `zh-CN` → `en` → 第一个。
String localizeText(Object? raw) {
  if (raw == null) return '';
  if (raw is String) return raw;
  if (raw is Map) {
    for (final key in const ['zh', 'zh-CN', 'en']) {
      final v = raw[key];
      if (v is String && v.isNotEmpty) return v;
    }
    for (final v in raw.values) {
      if (v is String && v.isNotEmpty) return v;
    }
  }
  return '';
}

/// 一个配置好的索引源（上游 `MarketIndexSummary`）。
class MarketIndex {
  final String url;

  /// 上一次成功读取时的市场标题 / 描述。
  final String title;
  final String description;

  /// 上一次读取失败的原文。非 null 时这个索引列在界面上但不可搜。
  final String? error;

  const MarketIndex({
    required this.url,
    this.title = '',
    this.description = '',
    this.error,
  });

  factory MarketIndex.fromJson(Map<String, dynamic> j) => MarketIndex(
        url: (j['url'] ?? '').toString(),
        title: localizeText(j['title']),
        description: localizeText(j['description']),
        error: j['error']?.toString(),
      );

  bool get usable => error == null;

  /// 界面上那一行：有标题用标题，没有就用 URL 的 host。
  String get label => title.isNotEmpty ? title : url;
}

/// 一个版本的安装参数（上游 `MarketInstallTarget`）+ 兼容性。
class MarketVersionEntry {
  final String version;

  /// `pnpm add` 认的 spec。市场条目里的包名 + 版本都由它给，界面不自己拼。
  final String spec;

  /// 要优先问的注册表；null = 用 pnpm 自己的配置。
  final String? registry;

  /// 与当前 DSH 不兼容时的原因（`engines.dsh` / 依赖 peers 不满足）。
  final String? incompatibleReason;

  const MarketVersionEntry({
    required this.version,
    required this.spec,
    this.registry,
    this.incompatibleReason,
  });

  factory MarketVersionEntry.fromJson(Map<String, dynamic> j) {
    final install = j['install'] is Map ? Map<String, dynamic>.from(j['install'] as Map) : null;
    final compat = j['compatibility'] is Map ? Map<String, dynamic>.from(j['compatibility'] as Map) : null;
    String? reason;
    if (compat != null && compat['compatible'] == false) {
      final reqs = compat['requirements'];
      final detail = reqs is Map
          ? reqs.entries.map((e) => '${e.key} ${e.value}').join('、')
          : '';
      reason = '需要 $detail（当前 ${compat['runtimeVersion'] ?? ''}）'
          '${compat['exempted'] == true ? '，已为本机豁免' : ''}';
    }
    return MarketVersionEntry(
      version: (j['version'] ?? '').toString(),
      spec: (install?['spec'] ?? '').toString(),
      registry: install?['registry']?.toString(),
      incompatibleReason: reason,
    );
  }

  bool get compatible => incompatibleReason == null;
}

/// 索引里的一个插件（上游 `MarketListingEntry`）。
class MarketEntry {
  /// 这个条目来自哪个索引 URL —— `readEntryDetail` 与 `search` 都要它。
  final String indexUrl;
  final String name;
  final String title;
  final String description;
  final String author;
  final String? homepage;
  final String? repositoryUrl;

  /// 分类 id 与标签 id（显示用原文，索引没声明就不显示）。
  final String? category;
  final List<String> labels;
  final List<String> keywords;

  /// 每个版本的安装参数与兼容性，按 SemVer 降序。
  final List<MarketVersionEntry> versions;

  /// 索引给的「默认版本」：最高的、兼容的、不带预发布后缀的那个。
  final String? defaultVersion;

  /// `not-installed` / `installed` / `update-available` / `different-version` / `provided`。
  final String installationStatus;
  final String? installedVersion;

  const MarketEntry({
    required this.indexUrl,
    required this.name,
    this.title = '',
    this.description = '',
    this.author = '',
    this.homepage,
    this.repositoryUrl,
    this.category,
    this.labels = const [],
    this.keywords = const [],
    this.versions = const [],
    this.defaultVersion,
    this.installationStatus = 'not-installed',
    this.installedVersion,
  });

  factory MarketEntry.fromJson(Map<String, dynamic> j, {required String indexUrl}) {
    final meta = j['metadata'] is Map ? Map<String, dynamic>.from(j['metadata'] as Map) : null;
    final repo = j['repository'] is Map ? Map<String, dynamic>.from(j['repository'] as Map) : null;
    final install = j['installation'] is Map ? Map<String, dynamic>.from(j['installation'] as Map) : null;
    final rawVersions = (j['versions'] as List?) ?? const [];
    return MarketEntry(
      indexUrl: indexUrl,
      name: (j['name'] ?? '').toString(),
      title: localizeText(j['title']),
      description: localizeText(j['description']),
      author: (j['author'] ?? '').toString(),
      homepage: j['homepage']?.toString(),
      repositoryUrl: repo?['url']?.toString(),
      category: meta?['category']?.toString(),
      labels: ((meta?['labels'] as List?) ?? const []).map((e) => e.toString()).toList(),
      keywords: ((meta?['keywords'] as List?) ?? const []).map((e) => e.toString()).toList(),
      versions: rawVersions
          .whereType<Map>()
          .map((e) => MarketVersionEntry.fromJson(Map<String, dynamic>.from(e)))
          .toList(),
      defaultVersion: j['defaultVersion']?.toString(),
      installationStatus: (install?['status'] ?? 'not-installed').toString(),
      installedVersion: install?['installedVersion']?.toString(),
    );
  }

  /// 显示标题：索引没给标题就用包名。
  String get label => title.isNotEmpty ? title : name;

  /// 装哪个版本：优先索引指定的 `defaultVersion`，否则取第一个兼容的版本。
  MarketVersionEntry? get installTarget {
    final wanted = defaultVersion;
    if (wanted != null) {
      for (final v in versions) {
        if (v.version == wanted && v.compatible) return v;
      }
    }
    for (final v in versions) {
      if (v.compatible) return v;
    }
    return null;
  }

  /// 已装 / 可更新 / 未装 的人话。
  String get installationLabel {
    switch (installationStatus) {
      case 'installed':
        return installedVersion == null ? '已安装' : '已安装 v$installedVersion';
      case 'update-available':
        return installedVersion == null ? '可更新' : '可更新（已装 v$installedVersion）';
      case 'different-version':
        return installedVersion == null ? '已装其他版本' : '已装 v$installedVersion';
      case 'provided':
        return '随 DSH 提供';
      default:
        return '未安装';
    }
  }

  /// 随 DSH 提供 / 已是最新的条目不必再给安装按钮。
  bool get installable =>
      installationStatus != 'provided' &&
      installationStatus != 'installed' &&
      installTarget != null;
}

/// `pluginMarket/search` 的一页（上游 `MarketSearchResult`）。
class MarketSearchPage {
  final String url;
  final String title;
  final List<MarketEntry> entries;
  final int total;
  final int? nextOffset;

  const MarketSearchPage({
    this.url = '',
    this.title = '',
    this.entries = const [],
    this.total = 0,
    this.nextOffset,
  });

  factory MarketSearchPage.fromJson(Map<String, dynamic> j, {required String fallbackUrl}) {
    final url = (j['url'] ?? fallbackUrl).toString();
    final raw = (j['entries'] as List?) ?? const [];
    return MarketSearchPage(
      url: url,
      title: localizeText(j['title']),
      entries: raw
          .whereType<Map>()
          .map((e) => MarketEntry.fromJson(Map<String, dynamic>.from(e), indexUrl: url))
          .toList(),
      total: j['total'] is num ? (j['total'] as num).toInt() : raw.length,
      nextOffset: j['nextOffset'] is num ? (j['nextOffset'] as num).toInt() : null,
    );
  }
}

/// 一个条目的长说明（上游 `PluginDetail`）。
///
/// ```ts
/// type PluginDetail =
///   | { status: 'found'; origin: 'locale'|'readme'|'repository';
///       markdown: string; document: string }
///   | { status: 'none' };
/// ```
class MarketDetail {
  final String status;

  /// `locale` / `readme` / `repository`。
  final String origin;
  final String markdown;

  const MarketDetail({this.status = 'none', this.origin = '', this.markdown = ''});

  factory MarketDetail.fromJson(Map<String, dynamic> j) => MarketDetail(
        status: (j['status'] ?? 'none').toString(),
        origin: (j['origin'] ?? '').toString(),
        markdown: (j['markdown'] ?? '').toString(),
      );

  bool get found => status == 'found' && markdown.trim().isNotEmpty;

  String get originLabel {
    switch (origin) {
      case 'locale':
        return '包内语言文件';
      case 'readme':
        return '包内 README';
      case 'repository':
        return '仓库 README';
      default:
        return origin;
    }
  }
}

/// 插件市场 RPC 客户端。失败时抛 [HarnessCommandError]（带 `code`）。
class MarketApi {
  final HarnessBridge bridge;

  const MarketApi(this.bridge);

  /// 索引读取只是一次 HTTP + JSON（本地缓存在服务侧），给 30 秒。
  static const Duration readTimeout = Duration(seconds: 30);

  /// `search` 会拉索引文档；冷缓存时可能要等一次网络往返。
  static const Duration searchTimeout = Duration(seconds: 60);

  /// 详情要读 npm file CDN 或 clone 仓库（服务端有缓存），给足。
  static const Duration detailTimeout = Duration(seconds: 90);

  /// 一页最多 100（上游 `limit` 的合法区间是 1..100）。
  static const int pageSize = 20;

  Future<Object?> _call(
    String method,
    Map<String, dynamic> args,
    Duration timeout,
  ) async {
    final frame = await bridge.request(
      <String, dynamic>{
        't': 'rpc',
        'ns': 'pluginMarket',
        'method': method,
        'args': args,
      },
      timeout: timeout,
    );
    return frame['v'];
  }

  /// 已配置的索引源（不触发抓取）。
  Future<List<MarketIndex>> listIndexes() async {
    final v = await _call('listIndexes', const <String, dynamic>{}, readTimeout);
    if (v is! List) return const <MarketIndex>[];
    return v
        .whereType<Map>()
        .map((e) => MarketIndex.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  /// 整体替换索引源列表（`urls` 是形参名，顺序即显示顺序）。
  Future<void> setIndexes(List<String> urls) async {
    await _call('setIndexes', <String, dynamic>{'urls': urls}, readTimeout);
  }

  /// 在一个索引里搜一页。
  Future<MarketSearchPage> search(
    String url, {
    String text = '',
    int offset = 0,
    int limit = pageSize,
    bool refresh = false,
  }) async {
    final v = await _call(
      'search',
      <String, dynamic>{
        'url': url,
        'query': <String, dynamic>{
          if (text.trim().isNotEmpty) 'text': text.trim(),
          // `sort` / `offset` / `limit` 都是必填字段（`MarketQuery` 里没有 `?`）。
          'sort': <String, dynamic>{'kind': 'relevance'},
          'offset': offset,
          'limit': limit,
          if (refresh) 'refresh': true,
        },
      },
      searchTimeout,
    );
    if (v is! Map) return MarketSearchPage(url: url);
    return MarketSearchPage.fromJson(Map<String, dynamic>.from(v), fallbackUrl: url);
  }

  /// 读一个条目的长说明。`version` 必须是索引里列出的版本。
  Future<MarketDetail> readEntryDetail({
    required String url,
    required String name,
    required String version,
    String language = 'zh-CN',
    bool refresh = false,
  }) async {
    final v = await _call(
      'readEntryDetail',
      <String, dynamic>{
        'url': url,
        'name': name,
        'version': version,
        // 四个 string 形参都是必填的；`options` 才是可省的。
        'language': language,
        if (refresh) 'options': <String, dynamic>{'refresh': true},
      },
      detailTimeout,
    );
    if (v is! Map) return const MarketDetail();
    return MarketDetail.fromJson(Map<String, dynamic>.from(v));
  }
}
