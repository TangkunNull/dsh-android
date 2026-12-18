/// 设置表单的草稿与差异（schema 驱动）。
///
/// 四条硬规则：
///
///   1. 进入页面时用 `describe` 的 `value` 做基线，用户改动只落在本地草稿里，
///      不发请求 —— 逐字发 `mutate` 会把「正在输入」变成一串写盘。
///   2. 保存时只发**与基线不同**的字段，`path` 是字段路径数组（
///      `['maxDepth']`、`['nested','enabled']`），不是点号字符串：上游
///      `applyPathOp` 逐段解析，点号会被当成键名的一部分。
///   3. 密钥字段永远不比基线、不读原值：只有用户输入了非空新值才发 `set`；
///      显式「清除」才发 `unset`。
///   4. 条件隐藏（`if/then/else`）与 union 的非当前分支**不参与提交**，但它们的
///      值留在草稿里不动 —— 切回去还能看见自己填过什么。
///
/// 数组按「整个列表」比较与写入（`{op:'set', path:[field], value:[...]}`）：
/// 增删元素用下标 diff 会产生「先删后插」的中间态，整体写更不容易写坏。
///
/// `dict`（键由用户定义）反过来是**逐键写**：每个键一条自己的 op，路径带上键名。
/// 这样改名才能做到「一次 mutate 里先写新键、再删旧键」——见 [renameDictKey]。
library settings_draft;

import 'plugin_api.dart' show SettingsNamespace;
import 'settings_schema.dart';

/// 一条写给 `settings/mutate` 的编辑。只有上游声明的两种 op。
class SettingsOp {
  final String op;

  /// 字段路径。逐段，不能用点号拼接后传。
  final List<String> path;
  final Object? value;

  const SettingsOp.set(this.path, this.value) : op = 'set';

  const SettingsOp.unset(this.path)
      : op = 'unset',
        value = null;

  Map<String, dynamic> toJson() => op == 'set'
      ? <String, dynamic>{'op': 'set', 'path': List<String>.from(path), 'value': value}
      : <String, dynamic>{'op': 'unset', 'path': List<String>.from(path)};
}

/// 一份可编辑草稿。
class SettingsDraft {
  /// 读到这份草稿时的命名空间视图（`revision` 用它，保存时回传）。
  final SettingsNamespace namespace;

  /// 已裁过的表单 schema（根是 object）。
  final SettingsField schema;

  /// 进入页面时的值，深拷贝。差异比较只信它。
  final Map<String, Object?> baseline;

  /// 当前编辑值。
  final Map<String, Object?> values;

  /// 密钥字段的新值，key 是 `path.join('.')`。空串 = 不改。
  final Map<String, String> secretInputs = <String, String>{};

  /// 被用户显式清除的密钥，key 是 `path.join('.')`。保存时发 `unset`。
  final Set<String> secretUnsets = <String>{};

  SettingsDraft._(this.namespace, this.schema, this.baseline, this.values);

  factory SettingsDraft.fromNamespace(SettingsNamespace ns, SettingsField schema) {
    final base = _deepCopyMap(ns.value ?? const <String, dynamic>{});
    return SettingsDraft._(ns, schema, base, _deepCopyMap(base));
  }

  int get revision => namespace.revision;

  /// `secrets[].path` → 是否已设置。schema 里的 `role('secret')` 是权威的
  /// 「这是密钥」，这里的 `set` 是权威的「有没有设过」。
  Map<String, bool> get secretState {
    final out = <String, bool>{};
    for (final secret in namespace.secrets) {
      if (secret.path.isEmpty) continue;
      out[secret.path] = secret.set;
    }
    return out;
  }

  bool isSecretSet(List<String> path) {
    final state = secretState[path.join('.')];
    if (state != null) return state;
    return false;
  }

  /// 用户点了「清除」但还没保存。
  bool isSecretCleared(List<String> path) => secretUnsets.contains(path.join('.'));

  // ---- 读写路径 ---------------------------------------------------------------

  /// 读一个路径的当前值。
  Object? read(List<String> path) => readPath(values, path);

  /// 读基线上的值（差异比较、撤销时用）。
  Object? readBaseline(List<String> path) => readPath(baseline, path);

  /// 写一个路径。路径不存在时按需补对象/列表。
  void write(List<String> path, Object? value) {
    if (path.isEmpty) {
      if (value is Map) {
        values
          ..clear()
          ..addAll(_deepCopyMap(value));
      }
      return;
    }
    _writePath(values, path, 0, _deepCopy(value));
  }

  /// 记一个密钥输入。空串表示「不改」，不会生成 op。
  ///
  /// 输入新值等于撤销之前的「清除」：两者只有一个能生效。
  void writeSecret(List<String> path, String text) {
    final key = path.join('.');
    if (text.isEmpty) {
      secretInputs.remove(key);
    } else {
      secretInputs[key] = text;
      secretUnsets.remove(key);
    }
  }

  String secretInput(List<String> path) => secretInputs[path.join('.')] ?? '';

  /// 显式清除一个已设置的密钥 → 保存时发 `{op:'unset'}`。
  void clearSecret(List<String> path) {
    final key = path.join('.');
    secretInputs.remove(key);
    secretUnsets.add(key);
  }

  /// 撤销「清除」（用户在二次确认里点了取消，或想反悔）。
  void undoSecretClear(List<String> path) => secretUnsets.remove(path.join('.'));

  // ---- 条件显示 ---------------------------------------------------------------

  /// 这一字段在当前草稿下是否显示。
  ///
  /// `if/then/else` 的 `then` / `else` 字段带条件；条件不成立时既不渲染，也不
  /// 提交、也不校验 —— 但值仍然留在 [values] 里（切回去还在）。
  bool isVisible(SettingsField field, List<String> parentPath) {
    final condition = field.visibleWhen;
    if (condition == null) return true;
    return condition.test(read(parentPath));
  }

  /// 必填与否要按当前草稿求值：`then.required` 只在条件成立时才算必填。
  bool isRequired(SettingsField field, List<String> parentPath) {
    final when = field.requiredWhen;
    if (when == null) return field.required;
    return when.test(read(parentPath));
  }

  // ---- dict（键由用户定义） ----------------------------------------------------

  /// 当前键列表，按草稿里的顺序（新增的排后面，改名原地替换）。
  List<String> dictKeys(List<String> path) {
    final raw = read(path);
    if (raw is! Map) return const <String>[];
    return <String>[for (final key in raw.keys) '$key'];
  }

  /// 键名校验。返回 null = 合法；否则是人话原因。
  ///
  /// [current] 是「改名」时的原键名（与原键同名不算重复）。
  String? validateDictKey(List<String> path, String raw, {String? current}) {
    final name = raw.trim();
    if (name.isEmpty) return '键名不能为空';
    if (name.contains('.')) return '键名不能包含「.」';
    for (final key in dictKeys(path)) {
      if (key == current) continue;
      if (key == name) return '键名「$name」已存在';
    }
    return null;
  }

  /// 新增一个键，值取元素 schema 的默认值。返回 null = 成功，否则是失败原因。
  String? addDictKey(List<String> path, String raw) {
    final reason = validateDictKey(path, raw);
    if (reason != null) return reason;
    final map = <String, Object?>{..._dictOf(path)};
    map[raw.trim()] = _blankValue(fieldAt(path)?.item);
    write(path, map);
    return null;
  }

  /// 删除一个键 → 保存时发 `{op:'unset', path:[...,键]}`。
  void removeDictKey(List<String> path, String key) {
    final map = <String, Object?>{..._dictOf(path)};
    if (!map.containsKey(key)) return;
    map.remove(key);
    write(path, map);
  }

  /// 改名。
  ///
  /// **不做「先删后写」**：这里只有一次同步的草稿变更（旧键的值搬到新键名下，
  /// 位置不变），差异阶段自然会产出
  /// `[{op:'set', path:[...,新键]}, {op:'unset', path:[...,旧键]}]` —— set 在前。
  /// 到达上游时是同一个 `mutate` 里的两条 op，`expectedRevision` 保证要么整体
  /// 生效、要么整体不生效，中途失败不会留下「键没了、值也没了」的中间态。
  String? renameDictKey(List<String> path, String from, String to) {
    final name = to.trim();
    if (name == from) return null;
    final reason = validateDictKey(path, name, current: from);
    if (reason != null) return reason;
    final current = _dictOf(path);
    if (!current.containsKey(from)) return '键「$from」不存在';
    final rebuilt = <String, Object?>{};
    for (final entry in current.entries) {
      if (entry.key == from) {
        rebuilt[name] = entry.value;
      } else {
        rebuilt['${entry.key}'] = entry.value;
      }
    }
    write(path, rebuilt);
    return null;
  }

  Map<String, Object?> _dictOf(List<String> path) {
    final raw = read(path);
    if (raw is! Map) return <String, Object?>{};
    return <String, Object?>{for (final entry in raw.entries) '${entry.key}': entry.value};
  }

  /// 按路径找声明过的字段。
  ///
  /// 要穿过三层「不是普通属性」的节点：`dict` 的一段是键名（值 schema 在
  /// `item` 上）、`union` 的那一段属于当前分支（要先按判别值选分支，且**不推进**
  /// 下标 —— 这一段还没被消费）。
  SettingsField? fieldAt(List<String> path) {
    var current = schema;
    var index = 0;
    var guard = 0;
    while (index < path.length) {
      if (guard > 64) return null;
      guard += 1;
      if (current.isUnion) {
        final branch = unionBranch(current, path.sublist(0, index));
        if (branch == null) return null;
        current = branch.field;
        continue;
      }
      if (current.isDict) {
        final item = current.item;
        if (item == null) return null;
        current = item;
        index += 1;
        continue;
      }
      final next = current.fields[path[index]];
      if (next == null) return null;
      current = next;
      index += 1;
    }
    return current;
  }

  // ---- union（判别式） ---------------------------------------------------------

  /// 当前判别值：草稿里的 > `meta.default` > 第一个分支。
  Object? unionDiscriminant(SettingsField union, List<String> path) {
    final name = union.discriminator;
    if (name == null) return union.defaultDiscriminant;
    final current = readPath(values, <String>[...path, name]);
    if (current != null) return current;
    return union.defaultDiscriminant;
  }

  /// 当前要渲染的分支。
  SettingsUnionBranch? unionBranch(SettingsField union, List<String> path) =>
      union.branchForOrDefault(unionDiscriminant(union, path));

  /// 切换类型。只写判别字段：其他分支的字段**不删**，留在草稿的隐藏区。
  void switchUnion(SettingsField union, List<String> path, Object? value) {
    final name = union.discriminator;
    if (name == null) return;
    write(<String>[...path, name], value);
  }

  // ---- 差异 → ops -------------------------------------------------------------

  bool get dirty => buildOps().isNotEmpty;

  /// 只包含声明过、且真的变了的字段。
  ///
  /// `object` / `union` 递归到叶子（一次只写用户改的那个键，不覆盖同一对象下
  /// 别人写的值）；`array` 整体写；`dict` 逐键写。
  List<SettingsOp> buildOps() {
    final ops = <SettingsOp>[];
    _collectObject(schema, const <String>[], ops);
    return ops;
  }

  void _collectObject(SettingsField object, List<String> prefix, List<SettingsOp> ops, {String? skip}) {
    for (final child in object.fields.values) {
      if (skip != null && child.name == skip) continue;
      if (child.hidden) continue;
      final path = <String>[...prefix, child.name];
      if (!isVisible(child, prefix)) continue;

      if (child.secret) {
        final key = path.join('.');
        if (secretUnsets.contains(key)) {
          ops.add(SettingsOp.unset(path));
          continue;
        }
        final input = secretInputs[key] ?? '';
        if (input.isNotEmpty) ops.add(SettingsOp.set(path, input));
        continue;
      }

      if (child.isDict) {
        _collectDict(child, path, ops);
        continue;
      }
      if (child.isUnion) {
        _collectUnion(child, path, ops);
        continue;
      }
      if (child.isObject) {
        _collectObject(child, path, ops);
        continue;
      }

      // 编辑值可能是用户正在输入的原始文本（数字框），比较与下发都先按 schema
      // 归一到声明类型，否则「10」和 10 会被当成改动、发出去还会被 z.number() 拒。
      final before = _coerce(child, readPath(baseline, path));
      final after = _coerce(child, readPath(values, path));
      if (jsonEquals(before, after)) continue;
      if (after == null) {
        // 只有基线里原本有值才能 unset（否则是空操作，上游会当成合法但无意义）。
        if (before != null) ops.add(SettingsOp.unset(path));
      } else {
        ops.add(SettingsOp.set(path, after));
      }
    }
  }

  /// 判别式 union：先写判别字段，再只遍历**当前分支**的字段。
  ///
  /// 其他分支的值留在 [values] 里，`_collectObject` 走不到它们，于是既不会被写、
  /// 也不会被 unset —— 「切走时保留、切回可恢复」就是这么来的。
  void _collectUnion(SettingsField union, List<String> path, List<SettingsOp> ops) {
    final branch = unionBranch(union, path);
    if (branch == null) return;
    final name = union.discriminator;
    if (name != null) {
      final discPath = <String>[...path, name];
      final discField = branch.field.fields[name];
      final raw = unionDiscriminant(union, path);
      final before = discField == null ? readPath(baseline, discPath) : _coerce(discField, readPath(baseline, discPath));
      final after = discField == null ? raw : _coerce(discField, raw);
      if (!jsonEquals(before, after)) ops.add(SettingsOp.set(discPath, after));
    }
    _collectObject(branch.field, path, ops, skip: name);
  }

  /// dict：逐键比，**set 全部排在 unset 前面**。
  ///
  /// 改名 = 「新增键 + 删除旧键」。顺序必须是先写新键再删旧键：反过来的话，
  /// 一旦中途出问题（revision 冲突、上游校验拒绝），用户就丢了那条数据。
  void _collectDict(SettingsField field, List<String> path, List<SettingsOp> ops) {
    final beforeRaw = readPath(baseline, path);
    final afterRaw = readPath(values, path);
    final before = beforeRaw is Map ? beforeRaw : const <String, Object?>{};
    final after = afterRaw is Map ? afterRaw : const <String, Object?>{};
    final item = field.item;

    final sets = <SettingsOp>[];
    final unsets = <SettingsOp>[];

    for (final entry in after.entries) {
      final key = '${entry.key}';
      final childPath = <String>[...path, key];
      if (!before.containsKey(key)) {
        // 新键：整值写（没有「旧值」可以逐字段比）。
        final value = _coerce(item, entry.value);
        // 值还归一不出来（数字键刚建、用户还没填）就先不发 —— 发个 null 上去等于
        // 把一个「还没填」写成「显式空值」。
        if (value != null) sets.add(SettingsOp.set(childPath, value));
        continue;
      }
      if (item != null && item.isObject) {
        _collectObject(item, childPath, sets);
        continue;
      }
      final previous = _coerce(item, before[key]);
      final next = _coerce(item, entry.value);
      if (jsonEquals(previous, next)) continue;
      if (next == null) {
        if (previous != null) sets.add(SettingsOp.unset(childPath));
      } else {
        sets.add(SettingsOp.set(childPath, next));
      }
    }

    for (final key in before.keys) {
      if (after.containsKey(key)) continue;
      unsets.add(SettingsOp.unset(<String>[...path, '$key']));
    }

    ops.addAll(sets);
    ops.addAll(unsets);
  }

  // ---- 校验 -------------------------------------------------------------------

  /// 路径 → 人话原因。保存前必须为空；界面上逐字段显示。
  Map<String, String> validate() => _validate(patternOnly: false);

  /// 只查 `pattern`。输入过程中用它做实时校验：正则不匹配立刻标红，必填缺失
  /// 留到保存时再说（否则一进页面就红一片）。
  Map<String, String> patternErrors() => _validate(patternOnly: true);

  Map<String, String> _validate({required bool patternOnly}) {
    final errors = <String, String>{};
    _validateFields(schema, const <String>[], errors, patternOnly);
    if (!patternOnly) {
      for (final entry in secretInputs.entries) {
        if (entry.value.isEmpty) continue;
        final field = fieldAt(entry.key.split('.'));
        if (field != null && field.min != null && entry.value.length < field.min!) {
          errors[entry.key] = '至少 ${field.min} 个字符';
        }
      }
    }
    return errors;
  }

  void _validateFields(
    SettingsField parent,
    List<String> prefix,
    Map<String, String> errors,
    bool patternOnly, {
    String? skip,
  }) {
    for (final child in parent.fields.values) {
      if (skip != null && child.name == skip) continue;
      if (child.hidden || child.kind == SettingsFieldKind.unsupported) continue;
      if (!isVisible(child, prefix)) continue;
      _validateField(child, <String>[...prefix, child.name], errors, patternOnly, parentPath: prefix);
    }
  }

  void _validateField(
    SettingsField field,
    List<String> path,
    Map<String, String> errors,
    bool patternOnly, {
    List<String>? parentPath,
  }) {
    final key = path.join('.');

    if (field.isObject) {
      _validateFields(field, path, errors, patternOnly);
      return;
    }
    if (field.isUnion) {
      final branch = unionBranch(field, path);
      if (branch != null) {
        _validateFields(branch.field, path, errors, patternOnly, skip: field.discriminator);
      }
      return;
    }
    if (field.isDict) {
      final raw = readPath(values, path);
      final item = field.item;
      if (item == null || raw is! Map) return;
      for (final entry in raw.entries) {
        _validateField(item, <String>[...path, '${entry.key}'], errors, patternOnly);
      }
      return;
    }
    if (field.isArray) {
      final raw = readPath(values, path);
      final list = raw is List ? raw : const <Object?>[];
      if (!patternOnly && isRequired(field, parentPath ?? const <String>[]) && list.isEmpty) {
        errors[key] = '必填';
        return;
      }
      if (field.isObjectList) {
        for (var i = 0; i < list.length; i += 1) {
          _validateFields(field.item!, <String>[...path, '$i'], errors, patternOnly);
        }
        return;
      }
      final item = field.item;
      if (item != null) {
        for (var i = 0; i < list.length; i += 1) {
          _validateScalar(
            item,
            list[i],
            <String>[...path, '$i'],
            errors,
            patternOnly,
            required: false,
          );
        }
      }
      return;
    }

    if (field.secret) return; // 空 = 不改；长度在 _validate 里单独看
    _validateScalar(
      field,
      readPath(values, path),
      path,
      errors,
      patternOnly,
      required: isRequired(field, parentPath ?? const <String>[]),
    );
  }

  void _validateScalar(
    SettingsField field,
    Object? value,
    List<String> path,
    Map<String, String> errors,
    bool patternOnly, {
    required bool required,
  }) {
    final key = path.join('.');
    final empty = value == null || (value is String && value.trim().isEmpty);

    if (!patternOnly) {
      if (empty) {
        if (required) errors[key] = '必填';
        return;
      }
      switch (field.kind) {
        case SettingsFieldKind.text:
          final text = '$value';
          if (field.min != null && text.length < field.min!) {
            errors[key] = '至少 ${field.min} 个字符';
          } else if (field.max != null && text.length > field.max!) {
            errors[key] = '最多 ${field.max} 个字符';
          }
          break;
        case SettingsFieldKind.integer:
          final n = _asNum(value);
          if (n == null || n != n.roundToDouble()) {
            errors[key] = '必须是整数';
          } else {
            _checkRange(field, n, errors, key);
          }
          break;
        case SettingsFieldKind.number:
          final n = _asNum(value);
          if (n == null) {
            errors[key] = '必须是数字';
          } else {
            _checkRange(field, n, errors, key);
          }
          break;
        case SettingsFieldKind.choice:
          if (!field.choices.any((c) => jsonEquals(c, value))) {
            errors[key] = '不在可选值里';
          }
          break;
        default:
          break;
      }
    }

    // pattern 在两种模式下都查：它是唯一需要「边打边报」的规则。
    if (field.kind == SettingsFieldKind.text && !empty) {
      final regexp = field.patternRegExp;
      if (regexp != null && !regexp.hasMatch('$value')) {
        errors[key] = '格式不对：需匹配 ${field.pattern}';
      }
    }
  }

  void _checkRange(SettingsField field, num value, Map<String, String> errors, String key) {
    if (field.min != null && value < field.min!) {
      errors[key] = '不能小于 ${_fmtNum(field.min!)}';
    } else if (field.max != null && value > field.max!) {
      errors[key] = '不能大于 ${_fmtNum(field.max!)}';
    } else if (field.step != null && field.step! > 0) {
      final step = field.step!;
      final quotient = value / step;
      if ((quotient - quotient.roundToDouble()).abs() > 1e-9) {
        errors[key] = '必须是 ${_fmtNum(step)} 的倍数';
      }
    }
  }

  /// 按元素 schema 造一个「新键」的初始值：有默认值用默认值，否则按类型给空。
  static Object? _blankValue(SettingsField? item) {
    if (item == null) return null;
    if (item.defaultValue != null) return _deepCopy(item.defaultValue);
    switch (item.kind) {
      case SettingsFieldKind.text:
        return '';
      case SettingsFieldKind.integer:
      case SettingsFieldKind.number:
        // 数字键的初值给 0 而不是空串：空串归一不成数字，会让这一行「看起来能填、
        // 实际发不出去」。0 是类型正确的占位，range 不合适时行内会直接报出来。
        return 0;
      case SettingsFieldKind.boolean:
        return false;
      case SettingsFieldKind.choice:
        return item.choices.isEmpty ? '' : item.choices.first;
      case SettingsFieldKind.object:
        return <String, Object?>{};
      case SettingsFieldKind.array:
      case SettingsFieldKind.dict:
      case SettingsFieldKind.union:
      case SettingsFieldKind.unsupported:
        return null;
    }
  }
}

/// 读一个 JSON 结构里的路径。数组下标用十进制字符串。
Object? readPath(Object? root, List<String> path) {
  Object? current = root;
  for (final segment in path) {
    if (current is Map) {
      current = current[segment];
    } else if (current is List) {
      final index = int.tryParse(segment);
      if (index == null || index < 0 || index >= current.length) return null;
      current = current[index];
    } else {
      return null;
    }
    if (current == null) return null;
  }
  return current;
}

void _writePath(Object? container, List<String> path, int index, Object? value) {
  if (container is! Map && container is! List) return;
  final segment = path[index];
  final last = index == path.length - 1;

  if (container is Map) {
    if (last) {
      container[segment] = value;
      return;
    }
    var child = container[segment];
    if (child is! Map && child is! List) {
      child = <String, Object?>{};
      container[segment] = child;
    }
    _writePath(child, path, index + 1, value);
    return;
  }

  final list = container as List;
  final position = int.tryParse(segment);
  if (position == null || position < 0) return;
  if (last) {
    if (position == list.length) {
      list.add(value);
    } else if (position < list.length) {
      list[position] = value;
    }
    return;
  }
  if (position >= list.length) return;
  var child = list[position];
  if (child is! Map && child is! List) {
    child = <String, Object?>{};
    list[position] = child;
  }
  _writePath(child, path, index + 1, value);
}

Map<String, Object?> _deepCopyMap(Map<dynamic, dynamic> source) =>
    Map<String, Object?>.from(_deepCopy(source) as Map);

Object? _deepCopy(Object? value) {
  if (value is Map) {
    return value.map((k, v) => MapEntry('$k', _deepCopy(v)));
  }
  if (value is List) return value.map<Object?>(_deepCopy).toList();
  return value;
}

num? _asNum(Object? value) {
  if (value is num) return value;
  if (value is String) return num.tryParse(value.trim());
  return null;
}

/// 把草稿里的原始值归一到 schema 声明的类型。无法归一的（还在输入中的数字）
/// 返回 null —— 校验会拦住，不会发出去。
Object? _coerce(SettingsField? field, Object? value) {
  if (field == null) return value;
  if (value == null) return null;
  switch (field.kind) {
    case SettingsFieldKind.integer:
      final n = _asNum(value);
      if (n == null || n != n.roundToDouble()) return null;
      return n.toInt();
    case SettingsFieldKind.number:
      return _asNum(value);
    case SettingsFieldKind.text:
      return '$value';
    case SettingsFieldKind.boolean:
      return value is bool ? value : null;
    case SettingsFieldKind.array:
      if (value is! List) return null;
      final item = field.item;
      if (item == null) return value;
      // 元素也按 schema 归一：字符串列表 → 字符串，数字列表 → 数字。
      return value.map<Object?>((element) => _coerce(item, element)).toList();
    default:
      return value;
  }
}

String _fmtNum(num n) => n == n.roundToDouble() ? '${n.toInt()}' : '$n';
