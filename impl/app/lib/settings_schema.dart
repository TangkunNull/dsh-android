/// 设置命名空间的 schema → 表单模型。
///
/// 现状核对（2026-12-04，读 `impl/node_modules/@deepseek-ai/` 源码）：
///
///   * `settings/describe` 的 `schema` 字段**不是**标准 JSON Schema，而是
///     schemastery 的序列化信封（`Schema.prototype.toJSON()`）：
///
///     ```json
///     { "uid": 56, "refs": { "33": { "type": "string", "meta": {...} }, ... } }
///     ```
///
///     节点用 `dict` 表示对象属性、`inner` 表示数组元素，引用是数字 id。
///   * 上游 `dsh-settings` 的 `volatileForm()` 会先把 schema 裁成「有 volatile
///     字段的子树」再序列化（`agent-loop` 的 `agents` 数组因此根本不出现）。
///     所以这里拿到什么就渲染什么，不再按 volatile 过滤。
///
/// 为了不被上游格式绑死，[SettingsField.fromWire] 同时接受标准 JSON Schema
/// （`type`/`properties`/`items`/`enum`/`format`/`pattern`/`if`-`then`-`else`）
/// —— 若哪天网关把 schema 换成 JSON Schema，控件层不需要改。
///
/// `object` 与 `dict` 的区别（真实信封核对过，别搞反）：
///
///   * `{type:'object', dict:{a:1,b:2}}` —— **属性名固定**，`dict` 是属性名到
///     schema id 的映射，就是普通对象；
///   * `{type:'dict', inner:7, sKey:8}` —— **键由用户定义**，`inner` 是值的
///     schema、`sKey` 是键名（通常是 string）。信封里两者字段名不同，不会混淆。
///
/// 支持到哪一步：
///
///   * `string`（含 `pattern` 实时校验）、`number`/`integer`、`boolean`、`enum`；
///   * `array` 的元素可以是 string / number / boolean / object；
///   * `dict`（键由用户定义，值为标量或 object）；
///   * 判别式 `union`（分支都是 object，且有同名 `const` / 单值 `enum` 字段）；
///   * JSON Schema 的 `if`/`then`/`else`（`if` 只含 `properties` 的 const/enum
///     比较与 `required`）。
///
/// 其他类型（`intersect`/`tuple`/`is`/`lazy`/`transform`/非判别式 `union`、
/// `dependentSchemas`、`allOf`、`if` 的复杂写法）统一降级成
/// [SettingsFieldKind.unsupported]，并带上原因，由界面显示「这一项暂不支持编辑」
/// —— 静默不渲染会让用户以为配置里没有这个字段，硬画又会让用户以为能改。
library settings_schema;

/// 控件类型。`choice` 覆盖 enum 与 schemastery 的 const 联合。
enum SettingsFieldKind { text, integer, number, boolean, choice, object, array, dict, union, unsupported }

/// `if` / `then` / `else` 的条件。
///
/// 只覆盖两种最常见的写法，这是刻意的：条件求值要拿「草稿里的兄弟字段」比，
/// 支持的形态越多，越容易把「用户以为藏起来的值」当成合法提交。更复杂的
/// （`not` / 嵌套 `allOf` / `dependentSchemas`）由 [SettingsField.fromWire]
/// 直接判成 unsupported 并说明原因。
class SettingsCondition {
  /// 判别键 → 允许的取值（`const` 一个值，`enum` 多个）。
  final Map<String, List<Object?>> equals;

  /// 必须存在（非 null、非空白字符串、非空列表）的键。
  final List<String> required;

  /// `else` 分支：整体取反。
  final bool negate;

  const SettingsCondition({
    this.equals = const <String, List<Object?>>{},
    this.required = const <String>[],
    this.negate = false,
  });

  bool get isEmpty => equals.isEmpty && required.isEmpty;

  /// 拿**父对象的当前值**求值。非 Map 一律按空对象算（等于「条件不成立」）。
  bool test(Object? instance) {
    final map = instance is Map ? instance : const <String, Object?>{};
    var matched = true;
    for (final entry in equals.entries) {
      final actual = map[entry.key];
      var hit = false;
      for (final allowed in entry.value) {
        if (jsonEquals(allowed, actual)) {
          hit = true;
          break;
        }
      }
      if (!hit) {
        matched = false;
        break;
      }
    }
    if (matched) {
      for (final key in required) {
        final actual = map[key];
        final absent = actual == null ||
            (actual is String && actual.trim().isEmpty) ||
            (actual is List && actual.isEmpty);
        if (absent) {
          matched = false;
          break;
        }
      }
    }
    return negate ? !matched : matched;
  }

  @override
  String toString() => 'SettingsCondition(equals: $equals, required: $required, negate: $negate)';
}

/// 判别式 union 的一个分支。
class SettingsUnionBranch {
  /// 判别字段的取值（`const 'stdio'` / 单值 enum）。
  final Object? value;

  /// 这一分支的字段（`object`）。
  final SettingsField field;

  const SettingsUnionBranch(this.value, this.field);
}

/// 一个可渲染的字段节点。
class SettingsField {
  /// 字段名。根节点是空串。
  final String name;
  final SettingsFieldKind kind;

  /// `meta.description`（Schemastery）或 `description`（JSON Schema）。
  final String? description;

  /// 默认值。表单里只当占位，不写进草稿（写进去会把「没改过」变成「改过」）。
  final Object? defaultValue;
  final bool required;

  /// `role('secret')` / `format: password`。值永远不下发，只能覆盖写。
  final bool secret;
  final bool hidden;
  final bool disabled;

  /// `collapse()`：嵌套对象默认折叠。
  final bool collapsed;

  /// 数值的上下界；字符串时表示最小/最大长度。Schemastery 与 JSON Schema 同名字段。
  final num? min;
  final num? max;
  final num? step;

  /// `choice` 的可选值（原样保留类型，枚举里可能有数字）。
  final List<Object?> choices;

  /// `object` 的属性，按 schema 声明顺序（Dart 的 Map 保序）。
  final Map<String, SettingsField> fields;

  /// `array` 的元素 / `dict` 的值。
  final SettingsField? item;

  /// JSON Schema 的 `additionalProperties`。false 时不允许新增未知键 —— 本表单
  /// 本来也只会写 schema 声明过的路径，这个标志用于文案与校验。
  final bool additionalProperties;

  /// 判别式 `union`：判别字段名（例如 `transport` / `mode`）。
  final String? discriminator;

  /// 判别式 `union` 的分支，按 schema 声明顺序。
  final List<SettingsUnionBranch> branches;

  /// 正则源码：schemastery 的 `meta.pattern.source` 或 JSON Schema 的 `pattern`。
  final String? pattern;

  /// 正则 flags。JS 的 `g`/`y`/`d`/`v` 在 Dart 里没有对应物，解析时会剥掉。
  final String? patternFlags;

  /// 只在条件成立时才显示（`then` / `else` 里声明的字段）。
  final SettingsCondition? visibleWhen;

  /// 只在条件成立时才要求必填（`then.required` / `else.required`）。
  final SettingsCondition? requiredWhen;

  /// `unsupported` 的原因（给用户看的短句）。
  final String? unsupportedReason;

  const SettingsField({
    required this.name,
    required this.kind,
    this.description,
    this.defaultValue,
    this.required = false,
    this.secret = false,
    this.hidden = false,
    this.disabled = false,
    this.collapsed = false,
    this.min,
    this.max,
    this.step,
    this.choices = const <Object?>[],
    this.fields = const <String, SettingsField>{},
    this.item,
    this.additionalProperties = true,
    this.discriminator,
    this.branches = const <SettingsUnionBranch>[],
    this.pattern,
    this.patternFlags,
    this.visibleWhen,
    this.requiredWhen,
    this.unsupportedReason,
  });

  bool get isObject => kind == SettingsFieldKind.object;
  bool get isArray => kind == SettingsFieldKind.array;
  bool get isDict => kind == SettingsFieldKind.dict;
  bool get isUnion => kind == SettingsFieldKind.union;
  bool get editable => kind != SettingsFieldKind.unsupported && !disabled;

  /// `array<string>` —— 标签列表。
  bool get isStringList => isArray && item != null && item!.kind == SettingsFieldKind.text;

  /// `array<number>` / `array<integer>` —— 数字标签列表。
  bool get isNumberList =>
      isArray &&
      item != null &&
      (item!.kind == SettingsFieldKind.integer || item!.kind == SettingsFieldKind.number);

  /// `array<boolean>` —— 是/否开关列表。
  bool get isBooleanList => isArray && item != null && item!.kind == SettingsFieldKind.boolean;

  /// `array<object>` —— 重复卡片。
  bool get isObjectList => isArray && item != null && item!.isObject;

  /// 编译好的正则。`null` = 没有 pattern，或这个模式编译不过（见 [patternIssue]）。
  RegExp? get patternRegExp => _compilePattern(pattern, patternFlags);

  /// 模式本身有问题时给用户看的短句。非 null 时**跳过校验**而不是把所有输入判错：
  /// 一个写坏的正则不该让整个字段变成不可编辑。
  String? get patternIssue {
    if (pattern == null) return null;
    return patternRegExp == null ? '模式「$pattern」无效，已跳过校验' : null;
  }

  /// union 的默认判别值：`meta.default` 里的那个键，否则第一个分支。
  Object? get defaultDiscriminant {
    if (!isUnion || branches.isEmpty) return null;
    final raw = defaultValue;
    if (raw is Map && discriminator != null && raw.containsKey(discriminator)) {
      return raw[discriminator];
    }
    return branches.first.value;
  }

  /// 按判别值找分支。找不到返回 null（调用方决定是降级到第一个还是报错）。
  SettingsUnionBranch? branchFor(Object? value) {
    for (final branch in branches) {
      if (jsonEquals(branch.value, value)) return branch;
    }
    return null;
  }

  /// 当前该渲染哪个分支：认得出来就用它，认不出来用第一个。
  SettingsUnionBranch? branchForOrDefault(Object? value) => branchFor(value) ?? (branches.isEmpty ? null : branches.first);

  /// 纯展示用的类型名，出现在「不支持的字段」提示里。
  String get kindLabel {
    switch (kind) {
      case SettingsFieldKind.text:
        return 'string';
      case SettingsFieldKind.integer:
        return 'integer';
      case SettingsFieldKind.number:
        return 'number';
      case SettingsFieldKind.boolean:
        return 'boolean';
      case SettingsFieldKind.choice:
        return 'enum';
      case SettingsFieldKind.object:
        return 'object';
      case SettingsFieldKind.array:
        return 'array';
      case SettingsFieldKind.dict:
        return 'dict';
      case SettingsFieldKind.union:
        return 'union';
      case SettingsFieldKind.unsupported:
        return 'unsupported';
    }
  }

  /// 换掉「要不要必填」与条件。只给 `if/then/else` 合并字段用。
  ///
  /// 注意：可选参数传 null 等于「不改」（不是「清空」）—— 这里只需要能从
  /// 「无」变成「有」，没有反向需求。
  SettingsField copyWith({
    bool? required,
    SettingsCondition? requiredWhen,
    SettingsCondition? visibleWhen,
  }) =>
      SettingsField(
        name: name,
        kind: kind,
        description: description,
        defaultValue: defaultValue,
        required: required ?? this.required,
        secret: secret,
        hidden: hidden,
        disabled: disabled,
        collapsed: collapsed,
        min: min,
        max: max,
        step: step,
        choices: choices,
        fields: fields,
        item: item,
        additionalProperties: additionalProperties,
        discriminator: discriminator,
        branches: branches,
        pattern: pattern,
        patternFlags: patternFlags,
        visibleWhen: visibleWhen ?? this.visibleWhen,
        requiredWhen: requiredWhen ?? this.requiredWhen,
        unsupportedReason: unsupportedReason,
      );

  /// 解析 `settings/describe` 的 `schema` 字段。
  ///
  /// 返回 null = 整个 schema 读不懂（不是对象、没有 refs、类型缺失）。调用方应
  /// 显示原因，而不是画一张空表单。
  static SettingsField? fromWire(Object? raw) {
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);

    final refs = map['refs'];
    if (refs is Map && map.containsKey('uid')) {
      final table = refs.map((k, v) => MapEntry('$k', v));
      final root = table['${map['uid']}'];
      if (root is Map) {
        return _fromSchemastery(root, table, '', 0);
      }
      return null;
    }

    // 标准 JSON Schema：根必须有 type 或 properties。
    if (map.containsKey('type') || map.containsKey('properties')) {
      return _fromJsonSchema(map, '', 0);
    }
    return null;
  }

  // ---- schemastery -----------------------------------------------------------

  static SettingsField _fromSchemastery(
    Map<dynamic, dynamic> rawNode,
    Map<String, dynamic> refs,
    String name,
    int depth,
  ) {
    if (depth > 12) {
      return SettingsField(
        name: name,
        kind: SettingsFieldKind.unsupported,
        unsupportedReason: 'schema 嵌套过深',
      );
    }
    final node = Map<String, dynamic>.from(rawNode);
    final meta = node['meta'] is Map ? Map<String, dynamic>.from(node['meta'] as Map) : <String, dynamic>{};

    final description = _describeText(meta['description']);
    final required = meta['required'] == true;
    final secret = meta['role'] == 'secret';
    final hidden = meta['hidden'] == true;
    final disabled = meta['disabled'] == true;
    final collapsed = meta['collapse'] == true;
    final defaultValue = meta['default'];
    final min = meta['min'] is num ? meta['min'] as num : null;
    final max = meta['max'] is num ? meta['max'] as num : null;
    final step = meta['step'] is num ? meta['step'] as num : null;
    final pattern = _patternSource(meta['pattern']);
    final patternFlags = _patternFlags(meta['pattern']);

    SettingsField build(
      SettingsFieldKind kind, {
      List<Object?> choices = const <Object?>[],
      Map<String, SettingsField> fields = const <String, SettingsField>{},
      SettingsField? item,
      String? discriminator,
      List<SettingsUnionBranch> branches = const <SettingsUnionBranch>[],
      String? unsupportedReason,
    }) =>
        SettingsField(
          name: name,
          kind: kind,
          description: description,
          defaultValue: defaultValue,
          required: required,
          secret: secret,
          hidden: hidden,
          disabled: disabled,
          collapsed: collapsed,
          min: min,
          max: max,
          step: step,
          choices: choices,
          fields: fields,
          item: item,
          discriminator: discriminator,
          branches: branches,
          pattern: kind == SettingsFieldKind.text ? pattern : null,
          patternFlags: kind == SettingsFieldKind.text ? patternFlags : null,
          unsupportedReason: unsupportedReason,
        );

    final type = node['type'];

    switch (type) {
      case 'string':
        return build(SettingsFieldKind.text);
      case 'number':
        // schemastery 只有 number；step == 1 的语义是「整数步长」，用整数键盘
        // 与整数校验（`maxDepth` / `maxActiveSubagents` / `count` 都是这种）。
        final integer = step != null && step == 1;
        return build(integer ? SettingsFieldKind.integer : SettingsFieldKind.number);
      case 'boolean':
        return build(SettingsFieldKind.boolean);
      case 'object':
        final dict = node['dict'];
        final fields = <String, SettingsField>{};
        if (dict is Map) {
          for (final entry in dict.entries) {
            final child = _resolveRef(entry.value, refs);
            if (child == null) continue;
            final field = _fromSchemastery(child, refs, '${entry.key}', depth + 1);
            if (field.hidden) continue;
            fields['${entry.key}'] = field;
          }
        }
        return build(SettingsFieldKind.object, fields: fields);
      case 'array':
        final inner = _resolveRef(node['inner'], refs);
        final item = inner == null ? null : _fromSchemastery(inner, refs, '[]', depth + 1);
        if (item == null) {
          return build(SettingsFieldKind.unsupported, unsupportedReason: 'array 缺少元素 schema');
        }
        return build(SettingsFieldKind.array, item: item);
      case 'dict':
        // `{type:'dict', inner:N, sKey:M}`：键由用户定义，inner 是值的 schema。
        final inner = _resolveRef(node['inner'], refs);
        if (inner == null) {
          return build(SettingsFieldKind.unsupported, unsupportedReason: 'dict 缺少值的 schema');
        }
        final value = _fromSchemastery(inner, refs, '', depth + 1);
        if (!_dictValueEditable(value)) {
          return build(
            SettingsFieldKind.unsupported,
            unsupportedReason: 'dict 的值是 ${value.kindLabel}（${value.item?.kindLabel ?? '嵌套'}），暂不支持编辑',
          );
        }
        return build(SettingsFieldKind.dict, item: value);
      case 'union':
        final list = node['list'];
        if (list is List) {
          final members = <Map<String, dynamic>>[];
          for (final ref in list) {
            final child = _resolveRef(ref, refs);
            if (child == null) return build(SettingsFieldKind.unsupported, unsupportedReason: 'union 里有读不懂的分支');
            members.add(child);
          }
          final consts = <Object?>[];
          var nullable = false;
          var allConst = true;
          for (final member in members) {
            if (member['type'] == 'const') {
              consts.add(member['value']);
            } else if (member['type'] == 'null') {
              nullable = true;
            } else {
              allConst = false;
              break;
            }
          }
          if (allConst && consts.isNotEmpty) {
            return SettingsField(
              name: name,
              kind: SettingsFieldKind.choice,
              description: description,
              defaultValue: defaultValue ?? consts.first,
              required: required && !nullable,
              secret: secret,
              hidden: hidden,
              disabled: disabled,
              collapsed: collapsed,
              min: min,
              max: max,
              step: step,
              choices: consts,
            );
          }
          // 判别式 union：每个分支都是 object，且有同名、单值（const / 单值
          // enum）的字段 —— 例如 mcp-client 的 `{transport:'stdio',…}` /
          // `{transport:'streamable-http',…}`，pi-ai 的 `{mode:'normal',…}` /
          // `{mode:'always',…}`。
          if (members.every((member) => member['type'] == 'object')) {
            final discriminated = _discriminate(
              <SettingsField>[
                for (final member in members) _fromSchemastery(member, refs, name, depth + 1),
              ],
            );
            if (discriminated != null) {
              return build(
                SettingsFieldKind.union,
                discriminator: discriminated.key,
                branches: discriminated.branches,
              );
            }
          }
        }
        return build(
          SettingsFieldKind.unsupported,
          unsupportedReason: 'union（多类型联合）里没有可用的判别字段，暂不支持编辑',
        );
      case 'const':
        return build(SettingsFieldKind.choice, choices: <Object?>[node['value']]);
      case 'intersect':
        return build(SettingsFieldKind.unsupported, unsupportedReason: 'intersect（多 schema 合并）暂不支持');
      case 'tuple':
        return build(SettingsFieldKind.unsupported, unsupportedReason: 'tuple（定长元组）暂不支持');
      case 'is':
        return build(SettingsFieldKind.unsupported, unsupportedReason: 'is（构造器实例）暂不支持');
      case 'lazy':
        return build(SettingsFieldKind.unsupported, unsupportedReason: 'lazy（延迟构造）暂不支持');
      case 'any':
        return build(SettingsFieldKind.unsupported, unsupportedReason: 'any（任意值）暂不支持');
      case 'transform':
        return build(SettingsFieldKind.unsupported, unsupportedReason: 'transform（变换节点）暂不支持');
      default:
        return build(SettingsFieldKind.unsupported, unsupportedReason: 'schema 类型「${type ?? '未知'}」暂不支持');
    }
  }

  /// dict 的值支持哪些类型。`array` / `dict` / `union` 的值需要一个更复杂的
  /// 行内编辑器，现在还不如直说「不支持」。
  static bool _dictValueEditable(SettingsField value) {
    switch (value.kind) {
      case SettingsFieldKind.text:
      case SettingsFieldKind.integer:
      case SettingsFieldKind.number:
      case SettingsFieldKind.boolean:
      case SettingsFieldKind.choice:
      case SettingsFieldKind.object:
        return true;
      case SettingsFieldKind.array:
      case SettingsFieldKind.dict:
      case SettingsFieldKind.union:
      case SettingsFieldKind.unsupported:
        return false;
    }
  }

  /// 在若干 object 分支里找判别字段。返回值 = (字段名, 分支列表)；找不到返回 null。
  static _Discriminated? _discriminate(List<SettingsField> members) {
    if (members.isEmpty) return null;
    for (final member in members) {
      if (!member.isObject) return null;
    }
    for (final key in members.first.fields.keys) {
      final values = <Object?>[];
      var usable = true;
      for (final member in members) {
        final field = member.fields[key];
        // 单值 enum / const 才算判别值：多值 enum 无法反推分支。
        if (field == null || field.kind != SettingsFieldKind.choice || field.choices.length != 1) {
          usable = false;
          break;
        }
        final value = field.choices.single;
        if (value is! String && value is! num && value is! bool) {
          usable = false;
          break;
        }
        values.add(value);
      }
      if (!usable) continue;
      if (values.toSet().length != values.length) continue;
      return _Discriminated(
        key,
        <SettingsUnionBranch>[
          for (var i = 0; i < members.length; i += 1) SettingsUnionBranch(values[i], members[i]),
        ],
      );
    }
    return null;
  }

  static Map<String, dynamic>? _resolveRef(Object? ref, Map<String, dynamic> refs) {
    if (ref is Map) return Map<String, dynamic>.from(ref);
    if (ref is num) {
      final node = refs['$ref'];
      if (node is Map) return Map<String, dynamic>.from(node);
    }
    if (ref is String) {
      final node = refs[ref];
      if (node is Map) return Map<String, dynamic>.from(node);
    }
    return null;
  }

  /// `meta.pattern` 是 `{source, flags}`（`Schema.prototype.pattern` 里
  /// `pick(regexp, ['source','flags'])` 存下来的），JSON Schema 里是字符串。
  static String? _patternSource(Object? raw) {
    if (raw is String) return raw.isEmpty ? null : raw;
    if (raw is Map) {
      final source = raw['source'];
      if (source is String && source.isNotEmpty) return source;
    }
    return null;
  }

  static String? _patternFlags(Object? raw) {
    if (raw is Map) {
      final flags = raw['flags'];
      if (flags is String && flags.isNotEmpty) return flags;
    }
    return null;
  }

  // ---- JSON Schema -----------------------------------------------------------

  static SettingsField _fromJsonSchema(
    Map<String, dynamic> node,
    String name,
    int depth, {
    bool requiredByParent = false,
  }) {
    if (depth > 12) {
      return SettingsField(
        name: name,
        kind: SettingsFieldKind.unsupported,
        unsupportedReason: 'schema 嵌套过深',
      );
    }

    final rawType = node['type'];
    var type = rawType is String ? rawType : null;
    var nullable = false;
    if (rawType is List) {
      for (final t in rawType) {
        if ('$t' == 'null') {
          nullable = true;
        } else if (type == null) {
          type = '$t';
        }
      }
    }
    if (node['allOf'] is List) {
      return SettingsField(
        name: name,
        kind: SettingsFieldKind.unsupported,
        description: _describeText(node['description']),
        unsupportedReason: 'allOf 暂不支持',
      );
    }
    if (node['dependentSchemas'] is Map || node['dependentRequired'] is Map) {
      return SettingsField(
        name: name,
        kind: SettingsFieldKind.unsupported,
        description: _describeText(node['description']),
        unsupportedReason: 'dependentSchemas / dependentRequired（键间依赖）暂不支持',
      );
    }

    final description = _describeText(node['description']);
    final defaultValue = node['default'];
    final required = node['required'] == true || requiredByParent;
    final format = '${node['format'] ?? ''}';
    final secret = format == 'password' || node['writeOnly'] == true;
    final min = node['minimum'] is num
        ? node['minimum'] as num
        : (node['minLength'] is num ? node['minLength'] as num : null);
    final max = node['maximum'] is num
        ? node['maximum'] as num
        : (node['maxLength'] is num ? node['maxLength'] as num : null);
    final step = node['multipleOf'] is num ? node['multipleOf'] as num : null;
    final pattern = node['pattern'] is String && (node['pattern'] as String).isNotEmpty ? node['pattern'] as String : null;

    SettingsField unsupported(String reason) => SettingsField(
          name: name,
          kind: SettingsFieldKind.unsupported,
          description: description,
          unsupportedReason: reason,
        );

    final enumValues = node['enum'];
    if (enumValues is List && enumValues.isNotEmpty) {
      return SettingsField(
        name: name,
        kind: SettingsFieldKind.choice,
        description: description,
        defaultValue: defaultValue ?? enumValues.first,
        required: required && !nullable,
        choices: List<Object?>.from(enumValues),
      );
    }

    // 判别式 `oneOf` / `anyOf`：分支都是 object 且带同名单值字段时才认。
    for (final key in const <String>['oneOf', 'anyOf']) {
      final list = node[key];
      if (list is! List || list.isEmpty) continue;
      final branches = <SettingsField>[];
      for (final branch in list) {
        if (branch is! Map) {
          return unsupported('$key 里有读不懂的分支');
        }
        branches.add(_fromJsonSchema(Map<String, dynamic>.from(branch), name, depth + 1));
      }
      final discriminated = _discriminate(branches);
      if (discriminated == null) {
        return unsupported('$key 不是判别式联合（分支里没有同名 const / 单值 enum 字段），暂不支持');
      }
      return SettingsField(
        name: name,
        kind: SettingsFieldKind.union,
        description: description,
        defaultValue: defaultValue,
        required: required && !nullable,
        discriminator: discriminated.key,
        branches: discriminated.branches,
      );
    }

    switch (type) {
      case 'string':
        return SettingsField(
          name: name,
          kind: SettingsFieldKind.text,
          description: description,
          defaultValue: defaultValue,
          required: required && !nullable,
          secret: secret,
          min: min,
          max: max,
          pattern: pattern,
        );
      case 'integer':
        return SettingsField(
          name: name,
          kind: SettingsFieldKind.integer,
          description: description,
          defaultValue: defaultValue,
          required: required && !nullable,
          min: min,
          max: max,
          step: step,
        );
      case 'number':
        return SettingsField(
          name: name,
          kind: SettingsFieldKind.number,
          description: description,
          defaultValue: defaultValue,
          required: required && !nullable,
          min: min,
          max: max,
          step: step,
        );
      case 'boolean':
        return SettingsField(
          name: name,
          kind: SettingsFieldKind.boolean,
          description: description,
          defaultValue: defaultValue,
          required: required && !nullable,
        );
      case 'object':
        final properties = node['properties'];
        final requiredKeys = <String>[
          if (node['required'] is List)
            for (final key in node['required'] as List)
              if (key is String) key,
        ];
        final fields = <String, SettingsField>{};
        if (properties is Map) {
          for (final entry in properties.entries) {
            final child = entry.value;
            if (child is! Map) continue;
            fields['${entry.key}'] = _fromJsonSchema(
              Map<String, dynamic>.from(child),
              '${entry.key}',
              depth + 1,
              requiredByParent: requiredKeys.contains('${entry.key}'),
            );
          }
        }
        final conditional = _applyJsonConditional(node, fields, depth);
        if (conditional.issue != null) return unsupported(conditional.issue!);
        final additional = node['additionalProperties'];
        return SettingsField(
          name: name,
          kind: SettingsFieldKind.object,
          description: description,
          fields: conditional.fields,
          additionalProperties: additional != false,
        );
      case 'array':
        final items = node['items'];
        if (items is! Map) {
          return unsupported('array 缺少 items');
        }
        final itemSchema = Map<String, dynamic>.from(items);
        final item = _fromJsonSchema(itemSchema, '[]', depth + 1);
        switch (item.kind) {
          case SettingsFieldKind.text:
          case SettingsFieldKind.integer:
          case SettingsFieldKind.number:
          case SettingsFieldKind.boolean:
          case SettingsFieldKind.object:
            break;
          default:
            return unsupported('数组元素类型「${item.kindLabel}」暂不支持');
        }
        return SettingsField(
          name: name,
          kind: SettingsFieldKind.array,
          description: description,
          defaultValue: defaultValue,
          item: item,
        );
      default:
        return unsupported('schema 类型「${type ?? '未知'}」暂不支持');
    }
  }

  /// 把 `if`/`then`/`else` 折进属性表。
  ///
  /// 支持的形态（覆盖真实 schema 里绝大多数的条件显示）：
  ///
  /// ```json
  /// { "if": {"properties": {"kind": {"const": "http"}}, "required": ["url"]},
  ///   "then": {"properties": {"url": {"type": "string"}}},
  ///   "else": {"properties": {"command": {"type": "string"}}} }
  /// ```
  ///
  /// `then`/`else` 里只有 `properties` 与 `required`；`if` 里也只有这两个。
  /// 其余（`not` / 嵌套 `allOf` / `anyOf` / `oneOf` / `$ref`）判成不支持。
  static _ConditionalResult _applyJsonConditional(
    Map<String, dynamic> node,
    Map<String, SettingsField> fields,
    int depth,
  ) {
    final ifNode = node['if'];
    if (ifNode == null) return _ConditionalResult(fields);
    if (ifNode is! Map) return _ConditionalResult(fields, 'if 不是对象，暂不支持');
    final condition = _conditionFrom(Map<String, dynamic>.from(ifNode));
    if (condition == null) {
      return _ConditionalResult(
        fields,
        'if 的形态暂不支持（只支持 properties 的 const / enum 比较与 required）',
      );
    }

    final merged = Map<String, SettingsField>.from(fields);
    final steps = <_ConditionalStep>[
      _ConditionalStep('then', node['then'], false),
      _ConditionalStep('else', node['else'], true),
    ];
    for (final step in steps) {
      final issue = _mergeConditionalStep(step, condition, depth, merged);
      if (issue != null) return _ConditionalResult(fields, issue);
    }
    return _ConditionalResult(merged);
  }

  /// 把 `then` / `else` 合并进属性表。返回 null = 成功，否则是「为什么不支持」。
  static String? _mergeConditionalStep(
    _ConditionalStep step,
    SettingsCondition condition,
    int depth,
    Map<String, SettingsField> merged,
  ) {
    final raw = step.node;
    if (raw == null) return null;
    if (raw is! Map) return '${step.label} 不是对象，暂不支持';
    final branch = Map<String, dynamic>.from(raw);
    final unknown = branch.keys.where((k) => k != 'properties' && k != 'required');
    if (unknown.isNotEmpty) return '${step.label} 里的「${unknown.first}」暂不支持';
    final scoped = step.negate
        ? SettingsCondition(equals: condition.equals, required: condition.required, negate: true)
        : condition;
    final properties = branch['properties'];
    if (properties is Map) {
      for (final entry in properties.entries) {
        final child = entry.value;
        if (child is! Map) continue;
        final field =
            _fromJsonSchema(Map<String, dynamic>.from(child), '${entry.key}', depth + 1).copyWith(visibleWhen: scoped);
        merged['${entry.key}'] = field;
      }
    }
    final requiredKeys = branch['required'];
    if (requiredKeys is List) {
      for (final key in requiredKeys) {
        if (key is! String) continue;
        final existing = merged[key];
        if (existing == null) {
          return '${step.label}.required 里的「$key」没有声明对应的字段，暂不支持';
        }
        merged[key] = existing.copyWith(required: true, requiredWhen: scoped);
      }
    }
    return null;
  }

  /// `if` 节点 → 条件。含不认识的键就返回 null（= 判成不支持）。
  static SettingsCondition? _conditionFrom(Map<String, dynamic> node) {
    final unknown = node.keys.where((k) => k != 'properties' && k != 'required');
    if (unknown.isNotEmpty) return null;
    final equals = <String, List<Object?>>{};
    final properties = node['properties'];
    if (properties != null) {
      if (properties is! Map) return null;
      for (final entry in properties.entries) {
        final child = entry.value;
        if (child is! Map) return null;
        final spec = Map<String, dynamic>.from(child);
        final extra = spec.keys.where((k) => k != 'const' && k != 'enum');
        if (extra.isNotEmpty) return null;
        if (spec.containsKey('const')) {
          equals['${entry.key}'] = <Object?>[spec['const']];
        } else if (spec['enum'] is List) {
          equals['${entry.key}'] = List<Object?>.from(spec['enum'] as List);
        } else {
          return null;
        }
      }
    }
    final required = <String>[];
    final rawRequired = node['required'];
    if (rawRequired != null) {
      if (rawRequired is! List) return null;
      for (final key in rawRequired) {
        if (key is! String) return null;
        required.add(key);
      }
    }
    final condition = SettingsCondition(equals: equals, required: required);
    return condition.isEmpty ? null : condition;
  }

  /// `description` 可能是 `{locale: text}`（schemastery 的 `$description`）。
  /// 优先中文，其次空串键，最后取第一条。
  static String? _describeText(Object? raw) {
    if (raw is String) return raw.trim().isEmpty ? null : raw.trim();
    if (raw is Map) {
      for (final key in const ['zh-CN', 'zh', '']) {
        final v = raw[key];
        if (v is String && v.trim().isNotEmpty) return v.trim();
      }
      for (final v in raw.values) {
        if (v is String && v.trim().isNotEmpty) return v.trim();
      }
    }
    return null;
  }
}

/// [_applyJsonConditional] 的结果：要么是合好的属性表，要么是一句「为什么不支持」。
class _ConditionalResult {
  final Map<String, SettingsField> fields;
  final String? issue;

  const _ConditionalResult(this.fields, [this.issue]);
}

/// `then` / `else` 的一次合并。
class _ConditionalStep {
  final String label;

  /// `then` / `else` 的原始节点。
  final Object? node;

  /// `else` 的条件要取反。
  final bool negate;

  const _ConditionalStep(this.label, this.node, this.negate);
}

/// 判别式 union 的识别结果。
class _Discriminated {
  /// 判别字段名。
  final String key;
  final List<SettingsUnionBranch> branches;

  const _Discriminated(this.key, this.branches);
}

/// 编译缓存：同一份 schema 会被反复渲染（每次 setState 都重算一遍校验），
/// 正则在同一个字段上没必要重复编译。
final Map<String, RegExp?> _patternCache = <String, RegExp?>{};

RegExp? _compilePattern(String? source, String? flags) {
  if (source == null) return null;
  final key = '${flags ?? ''}\u0000$source';
  if (_patternCache.containsKey(key)) return _patternCache[key];
  RegExp? compiled;
  try {
    compiled = RegExp(source, caseSensitive: !_has(flags, 'i'), multiLine: _has(flags, 'm'), dotAll: _has(flags, 's'), unicode: _has(flags, 'u'));
  } on FormatException {
    compiled = null;
  }
  _patternCache[key] = compiled;
  return compiled;
}

bool _has(String? flags, String flag) => flags != null && flags.contains(flag);

/// JSON 结构深比较。Map 的顺序没有语义，所以不用 `jsonEncode` 比较。
///
/// 条件求值、分支匹配、草稿 diff 三处都要「同值不同序不算改动」这一个语义，
/// 所以放在这一层公开出去，别在 `settings_draft.dart` 里再抄一份。
bool jsonEquals(Object? a, Object? b) {
  if (identical(a, b)) return true;
  if (a is num && b is num) return a == b;
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final key in a.keys) {
      if (!b.containsKey(key)) return false;
      if (!jsonEquals(a[key], b[key])) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i += 1) {
      if (!jsonEquals(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}
