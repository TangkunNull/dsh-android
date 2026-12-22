/// 插件管理的线上协议（Dart 侧）。
///
/// 后端是 bridge 的 `plugins` 命令族（`impl/src/host/bridge-server.mjs` 的
/// `handlePlugins`），不是直接打 `pluginManager/*` RPC。差别不在风格：
///
///   * `installBundle` 会一直 await 到 pnpm 结束才返回。直接发 RPC，一次
///     20 秒超时之后界面就再也拿不到结果了（安装其实还在跑）。所以安装拆成
///     「开一条任务拿 requestId」+「按 id 轮询」，见 [PluginApi.install]。
///   * 列表在原侧就已经把 `listPlugins` 的运行态并进 bundle 了，这里不再
///     自己 join 两张大表。
//
// 字段名与后端一致（camelCase），不在这里做第二套命名 —— 两端对不上时，
// 出错的地方应该只有一处能够指认。
library plugin_api;

import 'harness_client.dart';
import 'unix_bridge.dart' show HarnessCommandError;

/// 组件计数。上游 `partsCountRunning` / `partsCountOff` / `partsCountFailed`
/// 三个标签都从这四个数出来。
class PluginParts {
  final int total;
  final int running;
  final int failed;
  final int off;

  const PluginParts({this.total = 0, this.running = 0, this.failed = 0, this.off = 0});

  factory PluginParts.fromJson(Map<String, dynamic>? j) => j == null
      ? const PluginParts()
      : PluginParts(
          total: _int(j['total']),
          running: _int(j['running']),
          failed: _int(j['failed']),
          off: _int(j['off']),
        );

  bool get isEmpty => total == 0;
}

/// 一个 bundle 里的一个组件（`rows` 的一行 + 运行态）。
class PluginPart {
  final String entryId;
  final String moduleName;
  final String title;

  /// `setPluginEnabled` 认的 id。上游 `rowId`；缺失时不能开关。
  final String? id;
  final bool enabled;

  /// `running` / `failed` / `off` —— 与 `rowPhase*` 文案一一对应。
  final String state;
  final String description;

  /// `management-required` 之类：这一项不能停用。
  final String? readOnlyReason;

  const PluginPart({
    required this.entryId,
    this.moduleName = '',
    this.title = '',
    this.id,
    this.enabled = false,
    this.state = 'off',
    this.description = '',
    this.readOnlyReason,
  });

  factory PluginPart.fromJson(Map<String, dynamic> j) => PluginPart(
        entryId: (j['entryId'] ?? '').toString(),
        moduleName: (j['moduleName'] ?? '').toString(),
        title: (j['title'] ?? j['moduleName'] ?? '').toString(),
        id: j['id']?.toString(),
        enabled: j['enabled'] == true,
        state: (j['state'] ?? 'off').toString(),
        description: (j['description'] ?? '').toString(),
        readOnlyReason: j['readOnlyReason']?.toString(),
      );

  bool get canToggle => id != null && id!.isNotEmpty;
}

/// 一个插件包。字段对应 `pluginManager/listBundles` 里界面真正用到的那些。
class PluginBundle {
  final String name;
  final String title;
  final String description;
  final String? version;

  /// `profile`（profile 声明的依赖）/ `installation`（随 DSH 安装）/ `missing`。
  final String availability;
  final bool enabled;
  final bool installed;
  final bool optional;
  final bool removable;
  final bool official;

  /// 不能停用/卸载的原因（`management-required` 等）。
  final String? readOnlyReason;

  /// profile 依赖的来源 spec；内置包为 null。
  final String? source;

  /// 包元信息的读取错误。有它时标题可能只是技术名。
  final String? metaError;
  final PluginParts parts;
  final List<PluginPart>? partList;

  const PluginBundle({
    required this.name,
    this.title = '',
    this.description = '',
    this.version,
    this.availability = 'missing',
    this.enabled = false,
    this.installed = false,
    this.optional = false,
    this.removable = false,
    this.official = false,
    this.readOnlyReason,
    this.source,
    this.metaError,
    this.parts = const PluginParts(),
    this.partList,
  });

  factory PluginBundle.fromJson(Map<String, dynamic> j) {
    final raw = j['partList'];
    return PluginBundle(
      name: (j['name'] ?? '').toString(),
      title: (j['title'] ?? j['name'] ?? '').toString(),
      description: (j['description'] ?? '').toString(),
      version: j['version']?.toString(),
      availability: (j['availability'] ?? 'missing').toString(),
      enabled: j['enabled'] == true,
      installed: j['installed'] == true,
      optional: j['optional'] == true,
      removable: j['removable'] == true,
      official: j['official'] == true,
      readOnlyReason: j['readOnlyReason']?.toString(),
      source: j['source']?.toString(),
      metaError: j['metaError']?.toString(),
      parts: PluginParts.fromJson(j['parts'] is Map ? Map<String, dynamic>.from(j['parts'] as Map) : null),
      partList: raw is List
          ? raw.map((e) => PluginPart.fromJson(Map<String, dynamic>.from(e as Map))).toList()
          : null,
    );
  }

  /// 文件读不到 ≠ 没装。两者混在一起会让用户以为要重新安装。
  bool get missingFiles => availability == 'missing';
  bool get hasFailure => parts.failed > 0;

  /// 能不能改启用状态。`removable` 是「能不能卸」，`readOnlyReason` 是「能不能改」——
  /// 上游把这两件事分得很清楚（`management-required` 的包仍可能是 enabled）。
  bool get mutable => readOnlyReason == null;
}

/// 安装源。`registry` 是配置的源，`resolved` 是 pnpm 实际用的那个 —— 两者不
/// 一致时用户看到的清单和实际下载的来源不是同一个，必须都显示。
class PluginRegistries {
  final String? registry;
  final List<String> fallbackRegistries;
  final String? resolved;

  const PluginRegistries({this.registry, this.fallbackRegistries = const [], this.resolved});

  factory PluginRegistries.fromJson(Map<String, dynamic> j) => PluginRegistries(
        registry: j['registry']?.toString(),
        fallbackRegistries:
            ((j['fallbackRegistries'] as List?) ?? const []).map((e) => e.toString()).toList(),
        resolved: j['resolved']?.toString(),
      );

  /// 界面上显示的那一个：实际生效的优先。
  String? get effective => resolved ?? registry ?? (fallbackRegistries.isEmpty ? null : fallbackRegistries.first);
}

/// 运行时条目（`listPlugins` 的精简版）。用于「谁在跑」这一层。
class PluginRuntimeEntry {
  final String entryId;
  final String moduleName;
  final String title;
  final bool enabled;
  final String? fiberPhase;

  const PluginRuntimeEntry({
    required this.entryId,
    this.moduleName = '',
    this.title = '',
    this.enabled = false,
    this.fiberPhase,
  });

  factory PluginRuntimeEntry.fromJson(Map<String, dynamic> j) => PluginRuntimeEntry(
        entryId: (j['entryId'] ?? '').toString(),
        moduleName: (j['moduleName'] ?? '').toString(),
        title: (j['title'] ?? '').toString(),
        enabled: j['enabled'] == true,
        fiberPhase: j['fiberPhase']?.toString(),
      );
}

/// `plugins/list` 的一整份结果。
class PluginCatalog {
  final List<PluginBundle> bundles;
  final List<PluginRuntimeEntry> plugins;
  final PluginRegistries? registries;
  final DateTime fetchedAt;

  const PluginCatalog({
    this.bundles = const [],
    this.plugins = const [],
    this.registries,
    required this.fetchedAt,
  });

  factory PluginCatalog.fromJson(Map<String, dynamic> j) {
    final rawBundles = (j['bundles'] as List?) ?? const [];
    final rawPlugins = (j['plugins'] as List?) ?? const [];
    final at = j['at'] is num
        ? DateTime.fromMillisecondsSinceEpoch((j['at'] as num).toInt())
        : DateTime.now();
    return PluginCatalog(
      bundles: rawBundles.map((e) => PluginBundle.fromJson(Map<String, dynamic>.from(e as Map))).toList(),
      plugins: rawPlugins.map((e) => PluginRuntimeEntry.fromJson(Map<String, dynamic>.from(e as Map))).toList(),
      registries: j['registries'] is Map
          ? PluginRegistries.fromJson(Map<String, dynamic>.from(j['registries'] as Map))
          : null,
      fetchedAt: at,
    );
  }

  /// 至少要能读出来才算「有目录」：`plugins/list` 在没有 profile 时也可能成功
  /// 但返回空，那时界面该说「还没有安装插件」而不是「加载失败」。
  bool get isEmpty => bundles.isEmpty;

  /// 「设备上真的有东西」的那一组：profile 装的、随 DSH 装的、或当前活着的。
  ///
  /// 只看 `installed` 会漏掉内置包 —— 那个字段的含义是「profile 声明了这个
  /// 依赖」，`@deepseek-ai/dsh-base` 永远是 false，但它正在跑。反过来只看
  /// `availability != 'missing'` 会把目录里的条目也算进来，那些其实没装。
  ///
  /// 先把「可选且没启用」的排掉：那些归 [optionalBundles]，两组都收会出现两行
  /// 一模一样的条目（同一个包在「已安装」和「实验性」里各一次）。
  List<PluginBundle> get installedBundles => bundles
      .where((b) => !(b.optional && !b.enabled))
      .where((b) => b.installed || b.enabled || b.availability != 'missing')
      .toList();

  /// 随 DSH 提供、但还没被启用的可选包（上游「实验性插件」那一组）。
  List<PluginBundle> get optionalBundles =>
      bundles.where((b) => b.optional && !b.enabled).toList();
}

/// 一个设置命名空间的只读视图（`settings/describe` 的一行）。
///
/// 字段名照 `dsh-api-settings-controller` 的 `namespaceView`：`ns` / `schema` /
/// `value` / `base` / `user` / `applies` / `secrets` / `revision`。这里只收界面
/// 用得到的那些 —— 其余字段（`applies`、`autoGenerate`）是给设置页做表单用的，
/// 手机端的插件页只做只读展示。
class SettingsNamespace {
  final String ns;

  /// 序列化后的 schema。形状随命名空间变，不在这里建模。
  final Map<String, dynamic>? schema;

  /// 生效值（`redactSecrets: true`，密钥字段不会出现在这里）。
  final Map<String, dynamic>? value;
  final Map<String, dynamic>? base;
  final Map<String, dynamic>? user;

  /// 哪些路径是凭据。`set` 说「有没有设过」，值本身不会下发。
  final List<SettingsSecret> secrets;
  final int revision;

  const SettingsNamespace({
    required this.ns,
    this.schema,
    this.value,
    this.base,
    this.user,
    this.secrets = const [],
    this.revision = 0,
  });

  factory SettingsNamespace.fromJson(Map<String, dynamic> j) => SettingsNamespace(
        ns: (j['ns'] ?? '').toString(),
        schema: _mapOrNull(j['schema']),
        value: _mapOrNull(j['value']),
        base: _mapOrNull(j['base']),
        user: _mapOrNull(j['user']),
        secrets: ((j['secrets'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => SettingsSecret.fromJson(Map<String, dynamic>.from(e)))
            .toList(),
        revision: _int(j['revision']),
      );

  /// `a.b.c` 形式的路径，用于展示「哪一项是凭据」。
  List<String> get secretPaths => secrets.map((s) => s.path).where((p) => p.isNotEmpty).toList();
}

/// 随 DSH 提供的核心包的友好中文显示名。
///
/// 上游这些包里有些把裸包名当标题（`@deepseek-ai/dsh-base`）。界面上任何
/// 「标题回退到包名」的地方都不过裸包名，改用这里的名字。
const Map<String, String> kBundleDisplayNames = <String, String>{
  '@deepseek-ai/dsh-base': 'DSH 基础核心包',
};

/// 包标题：逐字用给定标题；空或只是裸包名时换成友好显示名。
String bundleDisplayTitle(String? title, String name) {
  final trimmed = (title ?? '').trim();
  if (trimmed.isEmpty || trimmed == name) {
    return kBundleDisplayNames[name] ?? name;
  }
  return kBundleDisplayNames[trimmed] ?? trimmed;
}

/// 一条凭据声明。`path` 是字段路径，`set` 是「用户设过没有」。
class SettingsSecret {
  final String path;
  final bool set;

  const SettingsSecret({this.path = '', this.set = false});

  factory SettingsSecret.fromJson(Map<String, dynamic> j) {
    final raw = j['path'];
    final path = raw is List ? raw.map((e) => e.toString()).join('.') : (raw ?? '').toString();
    return SettingsSecret(path: path, set: j['set'] == true);
  }
}

/// `settings/describe` 的一整份结果。
class SettingsDescription {
  final List<SettingsNamespace> namespaces;

  /// 这个部署的设置为只读（`writable == false`）。
  final bool writable;
  final DateTime fetchedAt;

  const SettingsDescription({
    this.namespaces = const [],
    this.writable = false,
    required this.fetchedAt,
  });

  factory SettingsDescription.fromJson(Map<String, dynamic> j) {
    final raw = (j['namespaces'] as List?) ?? const [];
    return SettingsDescription(
      namespaces: raw
          .whereType<Map>()
          .map((e) => SettingsNamespace.fromJson(Map<String, dynamic>.from(e)))
          .toList(),
      writable: j['writable'] == true,
      fetchedAt: DateTime.now(),
    );
  }

  /// 按命名空间取一条。名字对不上就是 null —— 调用方必须能容忍「这个部署没装
  /// 这个插件」，而不是拿空表当成「配置为空」。
  SettingsNamespace? byNs(String ns) {
    for (final n in namespaces) {
      if (n.ns == ns) return n;
    }
    return null;
  }

  /// 按一组候选命名空间取第一条存在的（`bash-sandbox` / `pwsh-sandbox` 这类
  /// 平台互斥的两个）。
  SettingsNamespace? firstOf(List<String> candidates) {
    for (final ns in candidates) {
      final found = byNs(ns);
      if (found != null) return found;
    }
    return null;
  }
}

/// 一次变更（安装 / 卸载 / 启停）的结果。
///
/// 形状来自 `ChangeResult`。`application` 是**结果的性质**而不是成功与否：
/// `restart-required` 是成功（下次启动生效），`failed` 才是失败。
class PluginChange {
  final bool changed;
  final String application;
  final String stage;
  final String? target;
  final bool? enabled;

  /// 安装成功时包的版本（`bundle` 的 `version`）。上游把它显示在结果里。
  final String? version;

  /// 只有 `restart-required` 才有的原因码（`no-hmr` 等）。
  final String? restartReason;

  /// 失败时的 `ManagementFailure.code`，例如 `invalid-spec` / `not-bundle` /
  /// `stop-profile` / `incompatible-version`。
  final String? errorCode;
  final String? errorDiagnostic;
  final List<Map<String, dynamic>> incompatible;

  /// pnpm 的诊断：失败时唯一能说明「为什么」的东西。
  final String? packageKind;
  final String? packageOutput;
  final int? exitCode;
  final String? logPath;
  final bool timedOut;

  const PluginChange({
    this.changed = false,
    this.application = 'failed',
    this.stage = 'install',
    this.target,
    this.enabled,
    this.version,
    this.restartReason,
    this.errorCode,
    this.errorDiagnostic,
    this.incompatible = const [],
    this.packageKind,
    this.packageOutput,
    this.exitCode,
    this.logPath,
    this.timedOut = false,
  });

  factory PluginChange.fromJson(Map<String, dynamic>? j) {
    if (j == null) return const PluginChange();
    final error = j['error'] is Map ? Map<String, dynamic>.from(j['error'] as Map) : null;
    final pkg = j['packageResult'] is Map ? Map<String, dynamic>.from(j['packageResult'] as Map) : null;
    final incompatible = (error?['incompatible'] as List?) ?? const [];
    return PluginChange(
      changed: j['changed'] == true,
      application: (j['application'] ?? 'failed').toString(),
      stage: (j['stage'] ?? 'install').toString(),
      target: j['target']?.toString(),
      enabled: j['enabled'] is bool ? j['enabled'] as bool : null,
      version: j['version']?.toString(),
      restartReason: j['restartReason']?.toString(),
      errorCode: error?['code']?.toString(),
      errorDiagnostic: error?['diagnostic']?.toString(),
      incompatible: incompatible.map((e) => Map<String, dynamic>.from(e as Map)).toList(),
      packageKind: pkg?['kind']?.toString(),
      packageOutput: pkg?['output']?.toString(),
      exitCode: pkg?['exitCode'] is num ? (pkg!['exitCode'] as num).toInt() : null,
      logPath: pkg?['logPath']?.toString(),
      timedOut: pkg?['timedOut'] == true,
    );
  }

  /// 「成功」只有三种落点：立即生效、重启后生效、已保存但被更高优先级覆盖。
  /// `cancelled` 和 `failed` 都不是成功 —— 把它们算成 ok，界面就会在用户点了
  /// 「取消安装」之后显示「已安装」。
  bool get ok =>
      errorCode == null &&
      (application == 'applied' || application == 'restart-required' || application == 'overridden');

  /// 改动已经落盘，但要重启才生效。上游同样把它当成功处理（`restartNotice`）。
  bool get needsRestart => application == 'restart-required';

  bool get cancelled => application == 'cancelled';
}

/// 一条安装任务的快照。
class InstallProgress {
  /// `running` / `done` / `unknown`。
  final String state;
  final String requestId;
  final int elapsedMs;
  final PluginChange? result;

  /// 桥自己记下的失败（请求没发出去、后端抛错）。与 `result.errorCode` 不同：
  /// 那个是插件管理器判断「这次变更不能做」，这个是「这次调用没走通」。
  final String? errorCode;
  final String? errorMessage;

  const InstallProgress({
    required this.state,
    required this.requestId,
    this.elapsedMs = 0,
    this.result,
    this.errorCode,
    this.errorMessage,
  });

  factory InstallProgress.fromJson(Map<String, dynamic> j) => InstallProgress(
        state: (j['state'] ?? 'unknown').toString(),
        requestId: (j['requestId'] ?? '').toString(),
        elapsedMs: j['elapsedMs'] is num ? (j['elapsedMs'] as num).toInt() : 0,
        result: j['result'] is Map
            ? PluginChange.fromJson(Map<String, dynamic>.from(j['result'] as Map))
            : null,
        errorCode: j['error'] is Map ? (j['error'] as Map)['code']?.toString() : null,
        errorMessage: j['error'] is Map ? (j['error'] as Map)['message']?.toString() : null,
      );

  bool get running => state == 'running';
  bool get unknown => state == 'unknown';
  bool get done => state == 'done';
}

/// `pluginManager/readBundleDetail` 的结果（上游 `BundleDetail`）。
///
/// ```ts
/// type BundleDetail =
///   | { status: 'found'; origin: 'locale' | 'readme'; path: string; markdown: string }
///   | { status: 'none' };
/// ```
///
/// 形状在 `impl/node_modules/@deepseek-ai/dsh-plugin-manager/lib/types/types.d.ts`
/// 的 `BundleDetail`。`markdown` 是原样的 Markdown（没有 BOM、没有前置
/// front matter），本仓库没有 Markdown 渲染器，界面按纯文本摘要展示。
class BundleDocument {
  /// `found` / `none`。
  final String status;

  /// `locale`（`meta.detail` 指名的语言文件）/ `readme`（包自己的 README）。
  final String origin;

  /// 文档在包内的 `/` 分隔路径。
  final String path;
  final String markdown;

  const BundleDocument({
    this.status = 'none',
    this.origin = '',
    this.path = '',
    this.markdown = '',
  });

  factory BundleDocument.fromJson(Map<String, dynamic> j) => BundleDocument(
        status: (j['status'] ?? 'none').toString(),
        origin: (j['origin'] ?? '').toString(),
        path: (j['path'] ?? '').toString(),
        markdown: (j['markdown'] ?? '').toString(),
      );

  bool get found => status == 'found';

  /// 来源的人话（上游 `origin` 只有两个取值）。
  String get originLabel {
    switch (origin) {
      case 'locale':
        return '包内语言文件';
      case 'readme':
        return '包内 README';
      default:
        return origin;
    }
  }
}

/// 一个「比已装版本更新」的发布版本（上游 `PluginVersion`）。
///
/// ```ts
/// interface PluginVersion {
///   version: string; publishedAt?: string; tags: readonly string[];
///   prerelease: boolean; deprecated?: string; bundle: boolean;
///   incompatible?: IncompatiblePlugin;
/// }
/// ```
class PluginVersionOption {
  final String version;
  final String? publishedAt;

  /// 指向这个版本的 dist-tags（`latest` 等）。
  final List<String> tags;
  final bool prerelease;

  /// 注册表的弃用说明。
  final String? deprecated;

  /// 这个版本声明了 `dsh.bundle` 吗。没声明的版本不能替换一个 bundle。
  final bool bundle;

  /// 与当前 DSH 不兼容时的原因（`IncompatiblePlugin` 拍平成一行）。
  final String? incompatibleReason;

  const PluginVersionOption({
    required this.version,
    this.publishedAt,
    this.tags = const [],
    this.prerelease = false,
    this.deprecated,
    this.bundle = false,
    this.incompatibleReason,
  });

  factory PluginVersionOption.fromJson(Map<String, dynamic> j) {
    final raw = j['incompatible'];
    String? reason;
    if (raw is Map) {
      final m = Map<String, dynamic>.from(raw);
      final reqs = m['requirements'];
      final detail = reqs is Map
          ? reqs.entries.map((e) => '${e.key} ${e.value}').join('、')
          : '';
      reason = '${m['name'] ?? ''}@${m['version'] ?? ''} 需要 $detail'
          '（当前 ${m['runtimeVersion'] ?? ''}）';
    }
    return PluginVersionOption(
      version: (j['version'] ?? '').toString(),
      publishedAt: j['publishedAt']?.toString(),
      tags: ((j['tags'] as List?) ?? const []).map((e) => e.toString()).toList(),
      prerelease: j['prerelease'] == true,
      deprecated: j['deprecated']?.toString(),
      bundle: j['bundle'] == true,
      incompatibleReason: reason,
    );
  }

  /// 能直接装：声明了 bundle 且与当前 DSH 兼容。
  bool get installable => bundle && incompatibleReason == null;
}

/// `pluginManager/listVersions` 的结果（上游 `PluginVersionList`）。
///
/// ```ts
/// type PluginVersionList =
///   | { status: 'listed'; installed: string; registry: Registry;
///       attempts: RegistryAttempt[]; versions: PluginVersion[]; omitted: number }
///   | { status: 'refused';
///       problem: 'not-updatable' | 'not-found' | 'network' | 'unknown';
///       reason: string; attempts: RegistryAttempt[] };
/// ```
class PluginVersionList {
  /// `listed` / `refused`。
  final String status;

  /// 列出来的版本都是「比它更新」的那个已装版本。
  final String installed;

  /// 给出答复的注册表；更新也从它装。
  final String? registry;
  final List<PluginVersionOption> versions;

  /// 超出 `versionListLimit` 没收进列表的更新版本数。
  final int omitted;

  /// `refused` 时的分类（`not-updatable` 等）与原文原因。
  final String? problem;
  final String? reason;

  const PluginVersionList({
    this.status = 'refused',
    this.installed = '',
    this.registry,
    this.versions = const [],
    this.omitted = 0,
    this.problem,
    this.reason,
  });

  factory PluginVersionList.fromJson(Map<String, dynamic> j) {
    final raw = (j['versions'] as List?) ?? const [];
    return PluginVersionList(
      status: (j['status'] ?? 'refused').toString(),
      installed: (j['installed'] ?? '').toString(),
      registry: j['registry']?.toString(),
      versions: raw
          .whereType<Map>()
          .map((e) => PluginVersionOption.fromJson(Map<String, dynamic>.from(e)))
          .toList(),
      omitted: _int(j['omitted']),
      problem: j['problem']?.toString(),
      reason: j['reason']?.toString(),
    );
  }

  bool get listed => status == 'listed';

  /// 最新的可安装版本（列表本身按 SemVer 降序，最新在前）。
  PluginVersionOption? get newestInstallable {
    for (final v in versions) {
      if (v.installable) return v;
    }
    return null;
  }

  /// `refused` 的人话原因。`not-updatable` 是常态（内置包、git 装的包），
  /// 不该显示成错误。
  String get refusalLabel {
    switch (problem) {
      case 'not-updatable':
        return '这个包不是从注册表安装的 profile 依赖，不能在这里更新';
      case 'not-found':
        return '注册表里没有这个包';
      case 'network':
        return '连不上注册表';
      case 'unknown':
        return '读不到版本列表';
      default:
        return reason ?? problem ?? '读不到版本列表';
    }
  }
}

/// 一次更新的结果（上游 `PluginUpdateResult`）。
///
/// `result` 属于最后一个跑过的步骤（检查 / 卸载 / 安装）。`restore` 只在
/// 「装了新版失败，又把旧版装回去」时出现 —— 单独显示，否则用户会以为旧版也没了。
class PluginUpdateOutcome {
  final String from;
  final String to;

  /// `check` / `remove` / `install`。
  final String step;
  final PluginChange result;
  final PluginChange? restore;

  const PluginUpdateOutcome({
    this.from = '',
    this.to = '',
    this.step = 'check',
    this.result = const PluginChange(),
    this.restore,
  });

  factory PluginUpdateOutcome.fromJson(Map<String, dynamic> j) => PluginUpdateOutcome(
        from: (j['from'] ?? '').toString(),
        to: (j['to'] ?? '').toString(),
        step: (j['step'] ?? 'check').toString(),
        result: PluginChange.fromJson(_mapOrNull(j['result'])),
        restore: j['restore'] is Map
            ? PluginChange.fromJson(Map<String, dynamic>.from(j['restore'] as Map))
            : null,
      );

  bool get ok => result.ok;

  /// 旧版被装回来了（`restore` 成功）：界面必须说清现在是哪个版本。
  bool get restoredOldVersion => restore != null && restore!.ok;
}

/// 插件管理 API。所有方法在失败时抛 [HarnessCommandError]（带 `code`）。
class PluginApi {
  final HarnessBridge bridge;

  const PluginApi(this.bridge);

  /// 列表要等 gateway attach（后端 boot 十几秒），给足预算 —— 与 `sessions`
  /// 的 20 秒是同一个理由，这里再加 10 秒是因为还要多读两张表。
  static const listTimeout = Duration(seconds: 30);

  /// 卸载 / 启停会跑一次 pnpm。实测小包 0.4 秒，但大包要下载，给 3 分钟。
  static const mutateTimeout = Duration(minutes: 3);

  Future<Map<String, dynamic>> _call(Map<String, dynamic> command, Duration timeout) =>
      bridge.request(command, timeout: timeout);

  Future<PluginCatalog> list() async {
    final frame = await _call({'t': 'plugins', 'op': 'list'}, listTimeout);
    final v = frame['v'];
    if (v is! Map) throw const HarnessCommandError('plugins', 'list 回复缺少 v');
    return PluginCatalog.fromJson(Map<String, dynamic>.from(v));
  }

  /// 设置命名空间的只读快照（`settings/describe`）。
  ///
  /// 走的是桥的通用直通（`{t:'rpc', ns, method, args}`，见
  /// `bridge-server.mjs` 的 `case 'rpc'`），不是 `plugins` 命令族 —— 这条 RPC 属于
  /// dsh 自己的设置服务，插件管理器只是其中一个调用方。
  ///
  /// 形状（`dsh-api-settings-controller/lib/index.js` 的 `describe()`）：
  ///
  /// ```json
  /// { "writable": true, "hasDocument": true,
  ///   "namespaces": [{ "ns": "subagent", "schema": {...}, "value": {...},
  ///                    "base": {...}, "user": {...}, "applies": [...],
  ///                    "secrets": [{ "path": ["apiKey"], "set": true }],
  ///                    "revision": 3 }] }
  /// ```
  ///
  /// `describe()` 没有形参，所以 `args` 必须是空对象：typert 按方法签名校验，
  /// 多塞一个 `request`/`ns` 会被判成 `gateway/arguments-invalid`。
  ///
  /// 失败要能单独收：插件页的「内置插件配置」四项是**静态**的，配置读不到只是
  /// 详情页里说明原因，不能让整个页面变空。
  Future<SettingsDescription> describeSettings() async {
    final frame = await _call(
      {'t': 'rpc', 'ns': 'settings', 'method': 'describe', 'args': <String, dynamic>{}},
      listTimeout,
    );
    final v = frame['v'];
    if (v is! Map) throw const HarnessCommandError('settings', 'describe 回复缺少 v');
    return SettingsDescription.fromJson(Map<String, dynamic>.from(v));
  }

  /// 写一个设置命名空间（`settings/mutate`）。
  ///
  /// `ops` 是路径寻址的编辑，形如
  /// `[{op:'set', path:['maxDepth'], value:3}, {op:'unset', path:['cwd']}]`
  /// （上游 `dsh-api-settings-controller/lib/typert.host.js` 的
  /// `settings/mutate` 参数 schema：`set` 带 value、`unset` 只带 path）。
  ///
  /// `expectedRevision` 必须是**读到时**的 revision：上游把它与当前值比对，
  /// 不一致就抛 `SETTINGS_CONFLICT` → 线上 `settings/conflict`。不带它等于
  /// 「无条件覆盖」，多端同时编辑时会静默丢掉别人刚写的值，所以这里必传。
  ///
  /// 返回写后的新视图（含新的 revision 与 value），调用方应当拿它刷新页面，
  /// 而不是拿本地草稿当结果。
  Future<SettingsNamespace> mutateSettings(
    String ns,
    List<Map<String, dynamic>> ops,
    int expectedRevision,
  ) async {
    final frame = await _call(
      {
        't': 'rpc',
        'ns': 'settings',
        'method': 'mutate',
        'args': <String, dynamic>{
          'ns': ns,
          'ops': ops,
          'expectedRevision': expectedRevision,
        },
      },
      listTimeout,
    );
    final v = frame['v'];
    if (v is! Map) throw const HarnessCommandError('settings', 'mutate 回复缺少 v');
    return SettingsNamespace.fromJson(Map<String, dynamic>.from(v));
  }

  Future<PluginBundle> detail(String name) async {
    final frame = await _call({'t': 'plugins', 'op': 'detail', 'name': name}, listTimeout);
    final v = frame['v'];
    if (v is! Map) throw const HarnessCommandError('plugins', 'detail 回复缺少 v');
    return PluginBundle.fromJson(Map<String, dynamic>.from(v));
  }

  /// 开一条安装任务，立刻返回 requestId。
  ///
  /// 回复里的 `state` 通常已经是 `running`；同 id 重复调用不会重跑 pnpm
  /// （桥自己拦住了），所以调用方可以安全重试。
  Future<InstallProgress> install(
    String spec, {
    String? requestId,
    String? registry,
    bool enabled = true,
  }) async {
    final command = <String, dynamic>{
      't': 'plugins',
      'op': 'install',
      'spec': spec,
      'enabled': enabled,
      if (requestId != null) 'requestId': requestId,
      if (registry != null && registry.isNotEmpty) 'registry': registry,
    };
    final frame = await _call(command, const Duration(seconds: 20));
    final v = frame['v'];
    if (v is! Map) throw const HarnessCommandError('plugins', 'install 回复缺少 v');
    return InstallProgress.fromJson(Map<String, dynamic>.from(v));
  }

  Future<InstallProgress> installStatus(String requestId) async {
    final frame = await _call(
      {'t': 'plugins', 'op': 'install-status', 'requestId': requestId},
      const Duration(seconds: 20),
    );
    final v = frame['v'];
    if (v is! Map) throw const HarnessCommandError('plugins', 'install-status 回复缺少 v');
    return InstallProgress.fromJson(Map<String, dynamic>.from(v));
  }

  /// 取消一条安装。后端可能已经进入收尾阶段（`too-late`），此时返回的状态
  /// 就是答案，不该当成失败。
  Future<String> cancel(String requestId) async {
    final frame = await _call(
      {'t': 'plugins', 'op': 'cancel', 'requestId': requestId},
      const Duration(seconds: 30),
    );
    final v = frame['v'];
    if (v is! Map) return 'unknown';
    return (v['status'] ?? 'unknown').toString();
  }

  Future<PluginChange> remove(String name) async {
    final frame = await _call({'t': 'plugins', 'op': 'remove', 'name': name}, mutateTimeout);
    return PluginChange.fromJson(_mapOrNull(frame['v']));
  }

  Future<PluginChange> setBundleEnabled(String name, bool enabled) async {
    final frame = await _call(
      {'t': 'plugins', 'op': 'bundle-enabled', 'name': name, 'enabled': enabled},
      mutateTimeout,
    );
    return PluginChange.fromJson(_mapOrNull(frame['v']));
  }

  /// 开关单个组件。注意载荷字段叫 `pluginId`：帧里的 `id` 已经被命令关联
  /// id 占了，同名会让回包认错对象。
  Future<PluginChange> setPluginEnabled(String pluginId, bool enabled) async {
    final frame = await _call(
      {'t': 'plugins', 'op': 'plugin-enabled', 'pluginId': pluginId, 'enabled': enabled},
      mutateTimeout,
    );
    return PluginChange.fromJson(_mapOrNull(frame['v']));
  }

  // ---- pluginManager 的通用 RPC 直通 -----------------------------------------
  //
  // 下面四条走桥的 `{t:'rpc', ns:'pluginManager', method, args}`（见
  // `impl/src/host/bridge-server.mjs` 的 `case 'rpc'`），而不是 `plugins` 命令族：
  //
  //   * `plugins` 那套 op 只覆盖「装 / 卸 / 启停 / 列表」，读文档、列版本、
  //     更新这几件事桥里没有对应 op，而它们又都是 pluginManager 自己的 RPC；
  //   * `args` 按**形参名**包一层，与 `pmCall(l, 'listBundles', {})` 同一条约定
  //     （`bridge-server.mjs:627`）。形参名以
  //     `impl/node_modules/@deepseek-ai/dsh-plugin-manager/lib/typert.host.js` 的
  //     `parameters` 为准：`readBundleDetail(name, language, options?)`、
  //     `listVersions(name, options?)`、`updateBundle(name, version, options?)`、
  //     `cancelInstall(requestId)`。

  /// 注册表查询（`pnpm view`）要出网，给 60 秒。
  static const versionTimeout = Duration(seconds: 60);

  /// 读包内文档：本地目录直接读，npm 包装的包要过 CDN，同样给 60 秒。
  static const documentTimeout = Duration(seconds: 60);

  /// 更新会先查注册表、再卸载旧版、再装新版，实测几十秒、慢网络几分钟。
  /// 超时只影响界面（桥侧的调用还在跑），所以宁长勿短。
  static const updateTimeout = Duration(minutes: 10);

  Future<Map<String, dynamic>> _rpc(
    String method,
    Map<String, dynamic> args,
    Duration timeout,
  ) =>
      _call(
        {'t': 'rpc', 'ns': 'pluginManager', 'method': method, 'args': args},
        timeout,
      );

  /// 包的长说明（`meta.detail` 指名的语言文件 > 包内 README）。
  ///
  /// `language` 是必填形参：不给会被 typert 判成 `arguments-invalid`。传
  /// `zh-CN` 时上游按前缀回退到 `zh`、再回退到英文。
  Future<BundleDocument> readBundleDetail(
    String name, {
    String language = 'zh-CN',
    bool refresh = false,
  }) async {
    final frame = await _rpc(
      'readBundleDetail',
      <String, dynamic>{
        'name': name,
        'language': language,
        if (refresh) 'options': <String, dynamic>{'refresh': true},
      },
      documentTimeout,
    );
    return BundleDocument.fromJson(_mapOrNull(frame['v']) ?? const <String, dynamic>{});
  }

  /// 比已装版本更新的发布版本。
  Future<PluginVersionList> listVersions(String name, {String? registry}) async {
    final frame = await _rpc(
      'listVersions',
      <String, dynamic>{
        'name': name,
        if (registry != null && registry.isNotEmpty)
          'options': <String, dynamic>{'registry': registry},
      },
      versionTimeout,
    );
    return PluginVersionList.fromJson(_mapOrNull(frame['v']) ?? const <String, dynamic>{});
  }

  /// 把已装的注册表 bundle 换成一个更新的版本。
  ///
  /// `requestId` 不是给这次调用用的 —— 它命名这次更新里的那次安装，取消
  /// （[cancelInstall]）与日志都靠它。传一个稳定值，用户点「取消」才有东西可指。
  Future<PluginUpdateOutcome> updateBundle(
    String name,
    String version, {
    String? registry,
    String? requestId,
  }) async {
    final frame = await _rpc(
      'updateBundle',
      <String, dynamic>{
        'name': name,
        'version': version,
        if (registry != null && registry.isNotEmpty || requestId != null)
          'options': <String, dynamic>{
            if (registry != null && registry.isNotEmpty) 'registry': registry,
            if (requestId != null) 'requestId': requestId,
          },
      },
      updateTimeout,
    );
    return PluginUpdateOutcome.fromJson(_mapOrNull(frame['v']) ?? const <String, dynamic>{});
  }

  /// 停掉一次仍在跑的安装 / 更新里的安装步骤。
  ///
  /// 回 `cancelled` / `too-late` / `not-running`；`too-late` 是「已经进入应用
  /// 阶段，停不下来」，不是失败。
  Future<String> cancelInstall(String requestId) async {
    final frame = await _rpc(
      'cancelInstall',
      <String, dynamic>{'requestId': requestId},
      const Duration(seconds: 30),
    );
    final v = frame['v'];
    if (v is! Map) return 'unknown';
    return (v['status'] ?? 'unknown').toString();
  }

  /// 安装前先问一句「这个 spec 到底是谁」（`pluginManager/inspect`）。
  ///
  /// 市场条目给的 `spec` 是包名 + 版本范围，正常情况下一定 accepted；这里
  /// 主要用来在装之前把「这个包不声明 bundle」这类拒绝说清楚。
  Future<PluginSpecInspection> inspect(String spec) async {
    final frame = await _rpc(
      'inspect',
      <String, dynamic>{'spec': spec},
      versionTimeout,
    );
    return PluginSpecInspection.fromJson(_mapOrNull(frame['v']) ?? const <String, dynamic>{});
  }

  /// 这个 profile 里已保存的「版本豁免」记录（`package@version → 允许的 DSH 版本`）。
  ///
  /// 只读展示：授予豁免要用户显式接受崩溃与数据丢失的风险（`acceptRisk`），
  /// 那是桌面端的交互，手机这一轮只把已有记录列出来。
  Future<Map<String, List<String>>> listVersionExemptions() async {
    final frame = await _rpc(
      'listVersionExemptions',
      const <String, dynamic>{},
      versionTimeout,
    );
    final v = _mapOrNull(frame['v']);
    final raw = _mapOrNull(v?['exemptions']) ?? const <String, dynamic>{};
    return raw.map(
      (k, value) => MapEntry(
        k,
        value is List ? value.map((e) => e.toString()).toList() : <String>[],
      ),
    );
  }
}

/// `pluginManager/inspect` 的结果（上游 `PluginSpecInspection`）。
///
/// ```ts
/// type PluginSpecInspection =
///   | { status: 'accepted'; kind: 'registry'|'path'|'git'|'tarball';
///       name?: string; version?: string; description?: string;
///       bundle: boolean | null; registry: Registry; host?: string }
///   | { status: 'refused';
///       problem: 'invalid-spec'|'already-installed'|'not-found'|'not-a-package'
///              |'not-a-bundle'|'network'|'unknown';
///       reason: string; registries?: Registry[] };
/// ```
class PluginSpecInspection {
  final String status;
  final String kind;
  final String? name;
  final String? version;
  final String? description;

  /// 包声明了 bundle patch 吗。null = 这个 spec 形式本身说不清（git / tarball）。
  final bool? bundle;
  final String? problem;
  final String? reason;

  const PluginSpecInspection({
    this.status = 'refused',
    this.kind = '',
    this.name,
    this.version,
    this.description,
    this.bundle,
    this.problem,
    this.reason,
  });

  factory PluginSpecInspection.fromJson(Map<String, dynamic> j) => PluginSpecInspection(
        status: (j['status'] ?? 'refused').toString(),
        kind: (j['kind'] ?? '').toString(),
        name: j['name']?.toString(),
        version: j['version']?.toString(),
        description: j['description']?.toString(),
        bundle: j['bundle'] is bool ? j['bundle'] as bool : null,
        problem: j['problem']?.toString(),
        reason: j['reason']?.toString(),
      );

  bool get accepted => status == 'accepted';
  bool get isBundle => bundle == true;
}

Map<String, dynamic>? _mapOrNull(Object? v) =>
    v is Map ? Map<String, dynamic>.from(v) : null;

int _int(Object? v) => v is num ? v.toInt() : 0;
