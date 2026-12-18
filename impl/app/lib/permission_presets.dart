// SPDX-License-Identifier: AGPL-3.0-only
/// 「权限模式」三档的协议、文案与写入口。
///
/// 两件事都在这里，因为它们是同一个功能的读写两面，拆开会让「读到的 id」和
/// 「写出去的 id」有可能来自两套硬编码：
///
///   * **读**：`rpc ns:'permissionPresets' method:'catalog'`（无参）。
///     命名空间不是 `permission` —— typert 的 namespace 是 Service 的
///     `typertRemote.namespace`，而 `PermissionPresetService` 的构造是
///     `super(ctx, 'permissionPresets')`（`dsh-permission-presets/lib/index.js:173`，
///     没有第三个 `{namespace}` 参数）。方法端点因此是 `permissionPresets/catalog`
///     （`dsh-permission-presets/lib/typert.host.js:24`）。
///     反例：`settings` 的 Service key 是 `settingsController`，但它显式传了
///     `{namespace:'settings'}`（`dsh-api-settings-controller/lib/index.js:383`），
///     所以端点是 `settings/describe`。**namespace 认的是声明值，不是 Service key。**
///
///   * **写**：`settings/mutate`，命名空间是这个 profile 里 `permission` 那一行
///     的 entry id（`impl/android/profile/cordis.patch.yml:101`），要改的字段是
///     `['defaultPreset']` —— 它是 `permission-presets` Config 里唯一带
///     `.volatile()` 的字段（`dsh-permission-presets/lib/index.js:159`），也是
///     `settings.describe` 为这个命名空间生成的表单里**唯一**一项
///     （`dsh-settings/lib/index.js:122` 的 `volatileForm` 只保留 volatile 节点）。
///
/// 形参名照 typert 描述符，不是猜的（`dsh-api-settings-controller/lib/typert.host.js:284-336`）：
/// `ns: string` / `ops: [{op:'set', path:[...], value}]` / `expectedRevision?: number`。
/// **第三项叫 `expectedRevision`，不叫 `revision`** —— 发成 `revision` 会被
/// `assertExactArguments` 判成 `gateway/arguments-invalid`。
library permission_presets;

import 'harness_client.dart';

/// 读 `permissionPresets.catalog` 的命名空间。
const String kPermissionPresetsNamespace = 'permissionPresets';

/// 写 `settings/mutate` 的命名空间（profile 里那一行的 entry id）。
const String kPermissionSettingsNamespace = 'permission';

/// 这一档在三档里的 key（`settings.describe` 表单里的字段名）。
const String kPermissionDefaultPath = 'defaultPreset';

/// 实验性的「自动审查」预设 id。**不进手机端列表**：它是 per-call 审查的集成
/// 钩子，只有注册了 `registerAuto` 的部署才会出现在 `catalog.options` 里
/// （`dsh-permission-presets/lib/index.js:245`），选它需要那个集成在线，否则恢复
/// 会话时会抛出（同文件 380 行）。一个选了就炸的档位不是设置项。
const String kAutoPermissionPreset = 'auto';

/// 预置 id → 上游中文词典的键。
///
/// 逐字来自 `dsh-client-ui-permission-presets/lib/client.js:445-449`：
/// ```js
/// const PRESET_LABEL_KEYS = new Map([
///   ["read-only", "preset.readOnly"],
///   ["workspace-write", "preset.workspaceWrite"],
///   [FULL_ACCESS_PRESET, "preset.fullAccess"]   // FULL_ACCESS_PRESET = "danger-full-access"
/// ]);
/// ```
const Map<String, String> kPresetLabelKeys = <String, String>{
  'read-only': 'preset.readOnly',
  'workspace-write': 'preset.workspaceWrite',
  'danger-full-access': 'preset.fullAccess',
};

/// 上游中文词典（`dsh-client-ui-permission-presets/lib/client.js:164-166`，同一个
/// 文件 192-194 行的「当前会话」词典也是这三个词）。
const Map<String, String> kPresetLabelsZh = <String, String>{
  'preset.readOnly': '仅可查看',
  'preset.workspaceWrite': '工作区内修改',
  'preset.fullAccess': '完全权限',
};

/// 上游英文词典（同文件 179-181 行）。只用来判断「host 给的名字是不是默认名」，
/// 与 `displayPermissionPreset` 的第二条比较逐字对齐。
const Map<String, String> kPresetLabelsEn = <String, String>{
  'preset.readOnly': 'Read Only',
  'preset.workspaceWrite': 'Workspace Write',
  'preset.fullAccess': 'Full access',
};

/// 三档之外的名字怎么显示。
///
/// 逐字照 `displayPresetName`（`dsh-client-ui-permission-presets/lib/client.js:462`）：
/// kebab-case 的键转 Title Case，不是 kebab 的原样返回（部署可以给任意
/// `name`，比如中文，那种不该被拆词）。
String displayPresetName(String name) {
  if (!RegExp(r'^[a-z0-9]+(-[a-z0-9]+)*$').hasMatch(name)) return name;
  return name
      .split('-')
      .map((w) => w.isEmpty ? w : '${w[0].toUpperCase()}${w.substring(1)}')
      .join(' ');
}

/// 一档权限在界面上的名字。
///
/// 逐字照 `displayPermissionPreset`（`dsh-client-ui-permission-presets/lib/client.js:470-474`）：
///
/// ```js
/// const key = PRESET_LABEL_KEYS.get(value);
/// if (key !== void 0 && (name === value || name === DEFAULT_PRESET_LABELS[key])) return t?.(key) ?? DEFAULT_PRESET_LABELS[key];
/// return displayPresetName(name);
/// ```
///
/// 也就是说：只有「host 没改过名字」（`name` 等于 id，或等于英文默认名）时才用
/// 产品词；部署自己起了名字就尊重部署。这一条很重要 —— 直接按 id 硬编码中文会
/// 让部署自定义的名字永远显示不出来。
String displayPermissionPreset(String value, String name) {
  final key = kPresetLabelKeys[value];
  if (key != null) {
    final en = kPresetLabelsEn[key] ?? '';
    if (name == value || name == en) return kPresetLabelsZh[key] ?? en;
  }
  return displayPresetName(name);
}

/// 一档可选权限（上游 `PresetOption`）。
class PermissionPreset {
  /// 写进 `defaultPreset` 的值，就是预设 id。
  final String id;

  /// host 给的名字（`PresetOption.name`）。
  final String upstreamName;

  /// 界面上显示的名字（[displayPermissionPreset] 的结果）。
  final String label;

  /// host 给的一句话说明。dsh-base 的三档没有配 `description`，此时为 null，
  /// 界面就不显示副标题 —— 不编一句「这个能改什么」的文案。
  final String? description;

  const PermissionPreset({
    required this.id,
    required this.upstreamName,
    required this.label,
    this.description,
  });

  factory PermissionPreset.fromJson(Map<String, dynamic> j) {
    final id = (j['value'] ?? '').toString();
    final name = (j['name'] ?? '').toString();
    final d = j['description']?.toString();
    return PermissionPreset(
      id: id,
      upstreamName: name.isEmpty ? id : name,
      label: displayPermissionPreset(id, name.isEmpty ? id : name),
      description: (d == null || d.isEmpty) ? null : d,
    );
  }
}

/// `permissionPresets/catalog` 的一份结果（上游 `PermissionCatalog`）。
class PermissionCatalog {
  /// 当前可选的全部预设，按 host 的声明顺序。
  final List<PermissionPreset> options;

  /// 可以当作「新会话默认」的那几档（上游 `defaultOptions`）。
  final List<PermissionPreset> defaultOptions;

  /// 当前默认档的 id。
  final String defaultPreset;

  const PermissionCatalog({
    this.options = const [],
    this.defaultOptions = const [],
    this.defaultPreset = '',
  });

  /// 地址是空的 —— 这个部署没装 / 没启用权限预设。
  bool get isEmpty => options.isEmpty;

  factory PermissionCatalog.fromJson(Map<String, dynamic> j) {
    List<PermissionPreset> parse(Object? raw) => ((raw as List?) ?? const [])
        .whereType<Map>()
        .map((e) => PermissionPreset.fromJson(Map<String, dynamic>.from(e)))
        // `auto` 不进手机端列表，理由见 [kAutoPermissionPreset]。
        .where((p) => p.id.isNotEmpty && p.id != kAutoPermissionPreset)
        .toList();
    final options = parse(j['options']);
    final defaults = parse(j['defaultOptions']);
    return PermissionCatalog(
      options: options,
      // 上游允许 `defaultOptions` 缺省（老版本只有 `options`）：空表时退回全部
      // 可选项，而不是给一个选不了任何东西的下拉。
      defaultOptions: defaults.isEmpty ? options : defaults,
      defaultPreset: (j['defaultPreset'] ?? '').toString(),
    );
  }
}

/// 读 / 写「新会话默认权限」。
///
/// 写入是**两跳**，不是一跳：`settings/mutate` 要 `expectedRevision`，而
/// revision 只能从 `settings/describe` 的对应命名空间读。因此每次写之前先读一次
/// — 这样并发冲突（别人刚改过）会被后端拒掉而不是静默覆盖。
class PermissionPresetsClient {
  final HarnessBridge bridge;

  const PermissionPresetsClient(this.bridge);

  /// 读目录。后端 boot 期间会被挂住，预算与 `sessions` 同一档（见
  /// `session_repository.dart` 的 20 秒依据）。
  static const Duration readTimeout = Duration(seconds: 20);

  /// 写盘 + 重读命名空间视图，留足预算。
  static const Duration mutateTimeout = Duration(seconds: 30);

  Future<Object?> _rpc(String ns, String method, Map<String, dynamic> args, Duration timeout) async {
    final frame = await bridge.request(
      <String, dynamic>{'t': 'rpc', 'ns': ns, 'method': method, 'args': args},
      timeout: timeout,
    );
    return frame['v'];
  }

  /// 读一次预设目录。
  Future<PermissionCatalog> catalog() async {
    // 无参方法必须发空对象：typert 的 `assertExactArguments` 对多出来的字段
    // 同样报 `gateway/arguments-invalid`。
    final v = await _rpc(kPermissionPresetsNamespace, 'catalog', <String, dynamic>{}, readTimeout);
    if (v is! Map) throw const PermissionCatalogError('后端没有返回权限预设目录');
    return PermissionCatalog.fromJson(Map<String, dynamic>.from(v));
  }

  /// 把 [id] 设为新会话的默认权限，返回写后的目录。
  ///
  /// `revision` 冲突会**重读后重试一次**：并发的另一个设置编辑（比如插件页刚
  /// 改完某个命名空间）会让 revision 前进，用户不该看到一次「重试」按钮就能
  /// 解决的失败。
  Future<PermissionCatalog> setDefaultPreset(String id) async {
    try {
      return await _setDefaultPreset(id);
    } on PermissionRevisionConflict {
      // 重读一次拿新 revision 再来；再失败就如实抛给界面。
      return _setDefaultPreset(id);
    }
  }

  Future<PermissionCatalog> _setDefaultPreset(String id) async {
    final revision = await _readRevision();
    try {
      await _rpc(
        'settings',
        'mutate',
        <String, dynamic>{
          'ns': kPermissionSettingsNamespace,
          // `ops` 是数组：上游支持一次改多条路径，这里只有一条。
          'ops': <Map<String, dynamic>>[
            <String, dynamic>{
              'op': 'set',
              'path': <String>[kPermissionDefaultPath],
              'value': id,
            },
          ],
          // 名参是 `expectedRevision`，不是 `revision`。
          'expectedRevision': revision,
        },
        mutateTimeout,
      );
    } on Object catch (e) {
      if (_isRevisionConflict(e)) throw PermissionRevisionConflict('$e');
      rethrow;
    }
    // 写成功后重读目录：`defaultPreset` 的真值在 host，本地的选择框跟着它走。
    // 读失败不该让「已经写成功」变成失败提示，所以退回「用已知的 id 拼一份」。
    try {
      return await catalog();
    } on Object catch (_) {
      return PermissionCatalog(defaultPreset: id);
    }
  }

  /// `settings/describe` 里 `permission` 命名空间的 revision。
  Future<int> _readRevision() async {
    final v = await _rpc('settings', 'describe', <String, dynamic>{}, readTimeout);
    if (v is! Map) throw const PermissionCatalogError('后端没有返回设置说明');
    final raw = (v['namespaces'] as List?) ?? const [];
    for (final item in raw) {
      if (item is! Map) continue;
      if ((item['ns'] ?? '').toString() != kPermissionSettingsNamespace) continue;
      final rev = item['revision'];
      if (rev is num) return rev.toInt();
      return 0;
    }
    // 这个部署没启用权限预设（`permission` 那一行是 disabled 时，sandbox 走的是
    // 无 landlock 的组合，`permission-presets` 根本不挂载）。说清楚，别发一个
    // 注定被拒的写。
    throw const PermissionCatalogError('这个部署没有启用权限预设（settings 里没有 permission 命名空间）');
  }

  static bool _isRevisionConflict(Object e) {
    final text = '$e';
    return text.contains('settings/conflict') || text.contains('conflict');
  }
}

/// 读不到 / 写不了的可读原因。
class PermissionCatalogError implements Exception {
  final String message;
  const PermissionCatalogError(this.message);
  @override
  String toString() => message;
}

/// `settings/mutate` 的 revision 冲突。单独一个类型是为了让 [PermissionPresetsClient]
/// 能「只对这一种失败重试一次」。
class PermissionRevisionConflict implements Exception {
  final String message;
  const PermissionRevisionConflict(this.message);
  @override
  String toString() => message;
}
