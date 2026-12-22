/// schema → 控件的渲染层。
///
/// 映射表（与 `settings_schema.dart` 的 [SettingsFieldKind] 一一对应）：
///
/// | schema | 控件 | 校验 |
/// |---|---|---|
/// | `string` | 单行输入 | 必填 / `min`、`max`（长度）/ `pattern`（边打边报） |
/// | `string` + `role:secret` 或 `format:password` | 密码框（只写）+「清除」 | 非空即可 |
/// | `enum` / `const` 联合 | 下拉 | 值必须在候选里 |
/// | `integer` / `number`（`step`） | 数字键盘输入 | 必填 / 整数 / min / max / 倍数 |
/// | `boolean` | 开关 | 无 |
/// | `array<string>` | 可增删标签列表 | 元素为空不允许添加 |
/// | `array<number>` | 数字标签列表 | 添加时按 schema 校验，非法不允许添加 |
/// | `array<boolean>` | 是/否开关列表 | 无 |
/// | `array<object>` | 重复卡片 | 递归校验元素字段 |
/// | `dict`（键由用户定义） | 键列表（键名可改 + 值控件 + 删除） | 键名非空 / 不含 `.` / 不重复 |
/// | 判别式 `union` | 顶部类型下拉 + 当前分支字段 | 只校验当前分支 |
/// | `object` | 折叠面板（一层） | 递归，`if/then/else` 决定显隐 |
/// | 其他（`intersect`/`tuple`/非判别式 `union`…） | 只读提示 + 原因 | — |
///
/// 这一层只负责「怎么显示」和「怎么把输入交给草稿」，不发任何请求。
library settings_form;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'dsh_tokens.dart';
import 'settings_draft.dart';
import 'settings_i18n.dart';
import 'settings_schema.dart';

/// 表单里所有编辑动作的出口。
///
/// 打包成一个对象往下传：控件层是递归的（对象 → 数组元素 → 子对象），
/// 逐个回调传会让每个 tile 的构造签名比字段本身还长。
class SettingsFormActions {
  /// 写一个普通字段。
  final void Function(List<String> path, Object? value) onChanged;

  /// 写一个密钥的新值（空串 = 不改）。
  final void Function(List<String> path, String text) onSecretChanged;

  /// 显式清除一个已设置的密钥（保存时发 `unset`）。
  final void Function(List<String> path) onClearSecret;

  /// 撤销「清除」。
  final void Function(List<String> path) onUndoSecretClear;

  /// dict 改名。返回值 = 失败原因（null = 成功）。
  final String? Function(List<String> path, String from, String to) onRenameDictKey;

  /// dict 新增键。返回值 = 失败原因（null = 成功）。
  final String? Function(List<String> path, String key) onAddDictKey;

  /// dict 删除键。
  final void Function(List<String> path, String key) onRemoveDictKey;

  /// 一句提示（二次确认后「已清除」这类）。可选。
  final void Function(String message)? onNotice;

  const SettingsFormActions({
    required this.onChanged,
    required this.onSecretChanged,
    required this.onClearSecret,
    required this.onUndoSecretClear,
    required this.onRenameDictKey,
    required this.onAddDictKey,
    required this.onRemoveDictKey,
    this.onNotice,
  });
}

/// 一整张表单。
class SettingsForm extends StatelessWidget {
  final SettingsField schema;
  final SettingsDraft draft;

  /// 路径 → 错误文案（`SettingsDraft.validate()` 的结果）。
  final Map<String, String> errors;

  /// 保存/重载后 +1：所有输入框按新初始值重建（用户没改的字段不该残留旧文本）。
  final int generation;

  final SettingsFormActions actions;

  const SettingsForm({
    super.key,
    required this.schema,
    required this.draft,
    required this.errors,
    required this.generation,
    required this.actions,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: _childrenOf(schema, const <String>[], 0),
    );
  }

  List<Widget> _childrenOf(
    SettingsField object,
    List<String> prefix,
    int level,
  ) {
    return <Widget>[
      for (final field in object.fields.values)
        // 条件隐藏的字段不渲染（值仍留在草稿里，条件成立就能看见）。
        if (draft.isVisible(field, prefix))
          SettingsFieldTile(
            key: Key('settings-tile-${[...prefix, field.name].join('.')}'),
            field: field,
            path: <String>[...prefix, field.name],
            parentPath: prefix,
            draft: draft,
            errors: errors,
            generation: generation,
            level: level,
            actions: actions,
          ),
    ];
  }
}

/// 一个字段的控件（标题 + 控件）。
class SettingsFieldTile extends StatelessWidget {
  final SettingsField field;
  final List<String> path;

  /// 字段所在对象的路径。`if/then` 的条件要拿它读兄弟字段。
  final List<String> parentPath;
  final SettingsDraft draft;
  final Map<String, String> errors;
  final int generation;
  final int level;
  final SettingsFormActions actions;

  const SettingsFieldTile({
    super.key,
    required this.field,
    required this.path,
    required this.parentPath,
    required this.draft,
    required this.errors,
    required this.generation,
    required this.level,
    required this.actions,
  });

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(level * 10.0, 7, 0, 7),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _header(t),
          const SizedBox(height: 6),
          SettingsValueControl(
            field: field,
            path: path,
            // 界面提示也用中文名；路径 / 草稿键名仍是原始 key。
            label: settingsFieldLabel(field.name),
            draft: draft,
            errors: errors,
            generation: generation,
            level: level,
            actions: actions,
            required: draft.isRequired(field, parentPath),
          ),
        ],
      ),
    );
  }

  Widget _header(DshTokens t) {
    final label = settingsFieldLabel(field.name);
    final translated = label != field.name;
    final pathKey = path.join('.');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Flexible(
              // 中文名为主；原始 key 放小字 + tooltip，方便对照文档 / 报错。
              child: Tooltip(
                message: field.name,
                child: Text(
                  label,
                  key: Key('settings-label-$pathKey'),
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: t.labelPrimary),
                ),
              ),
            ),
            if (translated)
              Padding(
                padding: const EdgeInsets.only(left: 6),
                child: Text(
                  field.name,
                  key: Key('settings-label-key-$pathKey'),
                  style: TextStyle(
                    fontSize: 10.5,
                    fontFamily: 'monospace',
                    color: t.labelTertiary,
                  ),
                ),
              ),
            if (field.required)
              Padding(
                padding: const EdgeInsets.only(left: 3),
                child: Text('*', style: TextStyle(fontSize: 13, color: t.stateError)),
              ),
            if (field.secret)
              Padding(
                padding: const EdgeInsets.only(left: 6),
                child: _Tag(label: '密钥', tone: t.stateWarn),
              ),
            if (field.isDict)
              Padding(
                padding: const EdgeInsets.only(left: 6),
                child: _Tag(label: '键自定义', tone: t.labelTertiary),
              ),
            if (field.disabled)
              Padding(
                padding: const EdgeInsets.only(left: 6),
                child: _Tag(label: '已禁用', tone: t.labelTertiary),
              ),
          ],
        ),
        if (field.description != null)
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Text(
              field.description!,
              style: TextStyle(fontSize: 11.5, height: 1.45, color: t.labelTertiary),
            ),
          ),
      ],
    );
  }
}

/// 只有控件本身，没有标题 —— dict 的每一行要用它（键名由行自己显示）。
class SettingsValueControl extends StatelessWidget {
  final SettingsField field;
  final List<String> path;

  /// 出错文案里显示的名字。dict 行用键名，其余用字段名。
  final String label;
  final SettingsDraft draft;
  final Map<String, String> errors;
  final int generation;
  final int level;
  final SettingsFormActions actions;

  /// 必填与否（`then.required` 要按当前草稿求值，所以由上层算好传下来）。
  final bool required;

  const SettingsValueControl({
    super.key,
    required this.field,
    required this.path,
    required this.label,
    required this.draft,
    required this.errors,
    required this.generation,
    required this.level,
    required this.actions,
    this.required = false,
  });

  String get _key => path.join('.');

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    switch (field.kind) {
      case SettingsFieldKind.unsupported:
        return _UnsupportedNote(
          text: '「$label」暂不支持编辑：${field.unsupportedReason ?? '未知类型'}',
          tone: t.labelTertiary,
        );
      case SettingsFieldKind.boolean:
        return _boolean(t);
      case SettingsFieldKind.choice:
        return _choice(t);
      case SettingsFieldKind.array:
        if (field.isStringList) return _stringList(t);
        if (field.isNumberList) return _numberList(t);
        if (field.isBooleanList) return _booleanList(t);
        if (field.isObjectList) return _objectList(context, t);
        return _UnsupportedNote(
          text: '「$label」是 ${field.item?.kindLabel ?? '未知'} 数组，暂不支持编辑',
          tone: t.labelTertiary,
        );
      case SettingsFieldKind.dict:
        return _DictEditor(
          field: field,
          path: path,
          label: label,
          draft: draft,
          errors: errors,
          generation: generation,
          level: level,
          actions: actions,
        );
      case SettingsFieldKind.union:
        return _union(context, t);
      case SettingsFieldKind.object:
        return _object(context, t);
      case SettingsFieldKind.integer:
      case SettingsFieldKind.number:
        return _number(t);
      case SettingsFieldKind.text:
        return _text(context, t);
    }
  }

  // ---- 文本 -------------------------------------------------------------------

  Widget _text(BuildContext context, DshTokens t) {
    final value = draft.read(path);
    final initial = value == null ? '' : '$value';
    final defaultHint = field.defaultValue == null ? null : '默认 ${field.defaultValue}';
    final cleared = field.secret && draft.isSecretCleared(path);
    final hint = field.secret
        ? (draft.isSecretSet(path) ? '已设置（留空表示不改）' : '未设置')
        : defaultHint;

    final input = _SyncedTextField(
      fieldKey: Key('settings-field-$_key'),
      generation: generation,
      initial: field.secret ? '' : initial,
      obscure: field.secret,
      hint: hint,
      errorText: errors[_key],
      enabled: !field.disabled,
      maxLines: 1,
      onChanged: (text) {
        if (field.secret) {
          actions.onSecretChanged(path, text);
        } else {
          actions.onChanged(path, text);
        }
      },
    );

    if (!field.secret) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          input,
          if (field.patternIssue != null)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Text(
                field.patternIssue!,
                key: Key('settings-pattern-issue-$_key'),
                style: TextStyle(fontSize: 10.5, color: t.stateWarn),
              ),
            ),
        ],
      );
    }

    // 密钥：已设置时给「清除」，清除后给「撤销」。
    final canClear = draft.isSecretSet(path) && !cleared;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: input),
            if (canClear)
              Padding(
                padding: const EdgeInsets.only(left: 4),
                child: TextButton(
                  key: Key('settings-secret-clear-$_key'),
                  onPressed: field.disabled ? null : () => _confirmClear(context),
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, 36),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  child: Text('清除', style: TextStyle(fontSize: 12, color: t.stateError)),
                ),
              ),
            if (cleared)
              Padding(
                padding: const EdgeInsets.only(left: 4),
                child: TextButton(
                  key: Key('settings-secret-undo-$_key'),
                  onPressed: field.disabled ? null : () => actions.onUndoSecretClear(path),
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, 36),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  child: const Text('撤销清除', style: TextStyle(fontSize: 12)),
                ),
              ),
          ],
        ),
        if (cleared)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              kSecretClearedNotice,
              key: Key('settings-secret-cleared-$_key'),
              style: TextStyle(fontSize: 10.5, color: t.stateWarn),
            ),
          ),
      ],
    );
  }

  Future<void> _confirmClear(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清除密钥？', style: TextStyle(fontSize: 15)),
        content: Text(
          '「$label」已设置的密钥会被清除，保存后生效。清空后除非重新填写，否则不会自动恢复。',
          style: const TextStyle(fontSize: 13, height: 1.5),
        ),
        actions: [
          TextButton(
            key: const Key('settings-secret-clear-cancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消', style: TextStyle(fontSize: 13)),
          ),
          TextButton(
            key: const Key('settings-secret-clear-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('清除', style: TextStyle(fontSize: 13)),
          ),
        ],
      ),
    );
    if (ok != true) return;
    actions.onClearSecret(path);
    actions.onNotice?.call(kSecretClearedNotice);
  }

  Widget _number(DshTokens t) {
    final value = draft.read(path);
    final initial = value == null ? '' : '$value';
    final hint = field.defaultValue == null ? null : '默认 ${field.defaultValue}';
    final range = _rangeHint();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SyncedTextField(
          fieldKey: Key('settings-field-$_key'),
          generation: generation,
          initial: initial,
          hint: hint,
          errorText: errors[_key],
          enabled: !field.disabled,
          maxLines: 1,
          keyboardType: TextInputType.numberWithOptions(
            decimal: field.kind == SettingsFieldKind.number,
            signed: true,
          ),
          inputFormatters: <TextInputFormatter>[
            FilteringTextInputFormatter.allow(
              field.kind == SettingsFieldKind.integer ? RegExp(r'[0-9-]') : RegExp(r'[0-9.\-]'),
            ),
          ],
          // 存原始文本：用户输到一半（"-"、"1."）不该被强转成 null 再判成改动。
          onChanged: (text) => actions.onChanged(path, text),
        ),
        if (range != null)
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Text(range, style: TextStyle(fontSize: 10.5, color: t.labelTertiary)),
          ),
      ],
    );
  }

  String? _rangeHint() => settingsRangeHint(min: field.min, max: field.max, step: field.step);

  // ---- 开关 / 下拉 -------------------------------------------------------------

  Widget _boolean(DshTokens t) {
    final raw = draft.read(path);
    final value = raw is bool ? raw : (field.defaultValue is bool ? field.defaultValue! as bool : false);
    return Row(
      children: [
        Switch(
          key: Key('settings-switch-$_key'),
          value: value,
          activeColor: t.brandPrimary,
          onChanged: field.disabled ? null : (v) => actions.onChanged(path, v),
        ),
        const SizedBox(width: 6),
        Text(
          value ? '已开启' : '已关闭',
          style: TextStyle(fontSize: 12, color: t.labelSecondary),
        ),
      ],
    );
  }

  Widget _choice(DshTokens t) {
    final raw = draft.read(path);
    Object? selected;
    for (final choice in field.choices) {
      if (choice == raw || '$choice' == '$raw') {
        selected = choice;
        break;
      }
    }
    if (selected == null) {
      final fallback = field.defaultValue;
      for (final choice in field.choices) {
        if (choice == fallback) {
          selected = choice;
          break;
        }
      }
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: t.bgLayer1,
        borderRadius: BorderRadius.circular(DshTokens.radiusSm),
        border: Border.all(color: t.borderL3, width: DshTokens.hairline),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<Object?>(
          key: Key('settings-choice-$_key'),
          value: selected,
          isExpanded: true,
          hint: Text('未选择', style: TextStyle(fontSize: 12.5, color: t.labelTertiary)),
          style: TextStyle(fontSize: 12.5, color: t.labelPrimary),
          dropdownColor: t.bgLayer2,
          items: <DropdownMenuItem<Object?>>[
            for (final choice in field.choices)
              DropdownMenuItem<Object?>(value: choice, child: Text('$choice')),
          ],
          onChanged: field.disabled ? null : (v) => actions.onChanged(path, v),
        ),
      ),
    );
  }

  // ---- 判别式 union -----------------------------------------------------------

  /// 顶部「类型」下拉 + 当前分支的字段。
  ///
  /// 切换只写判别字段（`[...,'transport']`）：其他分支的字段既不删也不写，留在
  /// 草稿里，切回去原样恢复；保存时也只提交当前分支（见 `SettingsDraft`）。
  Widget _union(BuildContext context, DshTokens t) {
    final current = draft.unionDiscriminant(field, path);
    final branch = draft.unionBranch(field, path);
    if (branch == null) {
      return _UnsupportedNote(text: '「$label」没有任何可用分支', tone: t.stateError);
    }
    final matched = field.branchFor(current);
    final discriminator = field.discriminator;
    final branchFields = <SettingsField>[
      for (final sub in branch.field.fields.values)
        if (sub.name != discriminator && !sub.hidden) sub,
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text('类型', style: TextStyle(fontSize: 11.5, color: t.labelSecondary)),
            const SizedBox(width: 8),
            Expanded(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: t.bgLayer1,
                  borderRadius: BorderRadius.circular(DshTokens.radiusSm),
                  border: Border.all(color: t.borderL3, width: DshTokens.hairline),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<Object?>(
                    key: Key('settings-union-$_key'),
                    value: branch.value,
                    isExpanded: true,
                    style: TextStyle(fontSize: 12.5, color: t.labelPrimary),
                    dropdownColor: t.bgLayer2,
                    items: <DropdownMenuItem<Object?>>[
                      for (final option in field.branches)
                        DropdownMenuItem<Object?>(
                          value: option.value,
                          child: Text('${option.value}'),
                        ),
                    ],
                    onChanged: field.disabled || discriminator == null
                        ? null
                        : (v) => actions.onChanged(<String>[...path, discriminator], v),
                  ),
                ),
              ),
            ),
          ],
        ),
        if (matched == null && current != null)
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Text(
              '当前值「$current」不在已知分支里，先按「${branch.value}」显示',
              key: Key('settings-union-fallback-$_key'),
              style: TextStyle(fontSize: 10.5, color: t.stateWarn),
            ),
          ),
        const SizedBox(height: 4),
        for (final sub in branchFields)
          SettingsFieldTile(
            key: Key('settings-tile-$_key-${sub.name}'),
            field: sub,
            path: <String>[...path, sub.name],
            parentPath: path,
            draft: draft,
            errors: errors,
            generation: generation,
            level: level + 1,
            actions: actions,
          ),
        if (branchFields.isEmpty)
          Text('这个分支没有可编辑字段', style: TextStyle(fontSize: 11, color: t.labelTertiary)),
      ],
    );
  }

  // ---- 数组 -------------------------------------------------------------------

  Widget _stringList(DshTokens t) {
    final raw = draft.read(path);
    final items = raw is List ? raw.map((e) => '$e').toList() : <String>[];
    return _StringListEditor(
      arrayKey: _key,
      items: items,
      enabled: !field.disabled,
      errorText: errors[_key],
      onAdd: (text) => actions.onChanged(path, <Object?>[...items, text]),
      onRemove: (index) {
        final next = List<String>.from(items)..removeAt(index);
        actions.onChanged(path, next);
      },
    );
  }

  /// `array<number>`：添加时用数字键盘，并按 schema 校验（整数/小数、范围、倍数）。
  /// 非法输入**不允许添加** —— 让一个 3.5 混进 `z.number().step(1)` 的列表，
  /// 上游会在保存时整条拒绝，用户还得自己找是哪一项。
  Widget _numberList(DshTokens t) {
    final raw = draft.read(path);
    final items = raw is List ? raw : const <Object?>[];
    final item = field.item!;
    final integer = item.kind == SettingsFieldKind.integer;
    return _NumberListEditor(
      arrayKey: _key,
      items: items,
      integer: integer,
      rangeHint: _listRangeHint(item),
      enabled: !field.disabled,
      errorText: errors[_key],
      validate: (text) => _validateListItem(item, text),
      onAdd: (value) => actions.onChanged(path, <Object?>[...items, value]),
      onRemove: (index) {
        final next = List<Object?>.from(items)..removeAt(index);
        actions.onChanged(path, next);
      },
    );
  }

  String? _listRangeHint(SettingsField item) => settingsItemRangeHint(item.min, item.max);

  /// 单项校验，返回 null = 通过。
  String? _validateListItem(SettingsField item, String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return '不能为空';
    final parsed = num.tryParse(trimmed);
    if (parsed == null) return '必须是数字';
    if (item.kind == SettingsFieldKind.integer && parsed != parsed.roundToDouble()) {
      return '必须是整数';
    }
    if (item.min != null && parsed < item.min!) return '不能小于 ${item.min}';
    if (item.max != null && parsed > item.max!) return '不能大于 ${item.max}';
    final step = item.step;
    if (step != null && step > 0) {
      final quotient = parsed / step;
      if ((quotient - quotient.roundToDouble()).abs() > 1e-9) return '必须是 $step 的倍数';
    }
    return null;
  }

  /// `array<boolean>`：一组开关，元素可增删。
  Widget _booleanList(DshTokens t) {
    final raw = draft.read(path);
    final items = raw is List ? raw : const <Object?>[];
    return _BooleanListEditor(
      arrayKey: _key,
      items: items,
      enabled: !field.disabled,
      errorText: errors[_key],
      onToggle: (index, value) {
        final next = List<Object?>.from(items);
        next[index] = value;
        actions.onChanged(path, next);
      },
      onAdd: () => actions.onChanged(path, <Object?>[...items, true]),
      onRemove: (index) {
        final next = List<Object?>.from(items)..removeAt(index);
        actions.onChanged(path, next);
      },
    );
  }

  Widget _objectList(BuildContext context, DshTokens t) {
    final raw = draft.read(path);
    final items = raw is List ? raw : const <Object?>[];
    final itemFields = field.item!.fields;

    void replaceItem(int index, List<String> subPath, Object? value) {
      final next = <Object?>[
        for (final item in items) item is Map ? Map<String, Object?>.from(item) : <String, Object?>{},
      ];
      if (subPath.isEmpty) {
        next[index] = value;
        actions.onChanged(path, next);
        return;
      }
      var container = Map<String, Object?>.from(next[index] as Map);
      next[index] = container;
      for (var i = 0; i < subPath.length - 1; i += 1) {
        final segment = subPath[i];
        final child = container[segment];
        final nextChild = child is Map ? Map<String, Object?>.from(child) : <String, Object?>{};
        container[segment] = nextChild;
        container = nextChild;
      }
      container[subPath.last] = value;
      actions.onChanged(path, next);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < items.length; i += 1)
          Container(
            key: Key('settings-array-item-$_key-$i'),
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.fromLTRB(10, 6, 6, 8),
            decoration: BoxDecoration(
              color: t.bgLayer1,
              borderRadius: BorderRadius.circular(DshTokens.radiusSm),
              border: Border.all(color: t.borderL3, width: DshTokens.hairline),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Text('第 ${i + 1} 项', style: TextStyle(fontSize: 11.5, color: t.labelTertiary)),
                    const Spacer(),
                    IconButton(
                      key: Key('settings-array-item-remove-$_key-$i'),
                      icon: const Icon(Icons.close, size: 14),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                      color: t.labelTertiary,
                      tooltip: '删除这一项',
                      onPressed: field.disabled
                          ? null
                          : () {
                              final next = List<Object?>.from(items)..removeAt(i);
                              actions.onChanged(path, next);
                            },
                    ),
                  ],
                ),
                for (final sub in itemFields.values)
                  if (draft.isVisible(sub, <String>[...path, '$i']))
                    SettingsFieldTile(
                      key: Key('settings-tile-$_key-$i-${sub.name}'),
                      field: sub,
                      path: <String>[...path, '$i', sub.name],
                      parentPath: <String>[...path, '$i'],
                      draft: draft,
                      errors: errors,
                      generation: generation,
                      level: 0,
                      actions: _arrayScopedActions(i, items, replaceItem),
                    ),
                if (itemFields.isEmpty)
                  Text('这一项没有可编辑字段', style: TextStyle(fontSize: 11, color: t.labelTertiary)),
              ],
            ),
          ),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            key: Key('settings-array-add-$_key'),
            icon: const Icon(Icons.add, size: 15),
            label: const Text('添加一项', style: TextStyle(fontSize: 12)),
            onPressed: field.disabled
                ? null
                : () {
                    final next = List<Object?>.from(items);
                    final blank = <String, Object?>{};
                    for (final sub in itemFields.values) {
                      if (sub.defaultValue != null) blank[sub.name] = sub.defaultValue;
                    }
                    next.add(blank);
                    actions.onChanged(path, next);
                  },
          ),
        ),
        if (errors[_key] != null)
          Text(errors[_key]!, style: TextStyle(fontSize: 11, color: t.stateError)),
      ],
    );
  }

  /// 数组元素里的编辑要落到 `items[i]` 上，而不是落回数组字段本身。
  SettingsFormActions _arrayScopedActions(
    int index,
    List<Object?> items,
    void Function(int index, List<String> subPath, Object? value) replaceItem,
  ) {
    List<String> subOf(List<String> subPath) =>
        subPath.length > path.length + 1 ? subPath.sublist(path.length + 1) : const <String>[];
    return SettingsFormActions(
      onChanged: (subPath, value) => replaceItem(index, subOf(subPath), value),
      onSecretChanged: (subPath, text) => replaceItem(index, subOf(subPath), text),
      // 数组元素里的密钥：`describe` 的 `secrets[]` 只报顶层路径，元素里的
      // 「已设置」无从得知，「清除」按钮也不会出现（见 `isSecretSet`）。这两个
      // 回调保留成占位，别让它变成会写坏数组的假动作。
      onClearSecret: (subPath) => replaceItem(index, subOf(subPath), null),
      onUndoSecretClear: (subPath) {},
      onRenameDictKey: (subPath, from, to) {
        final target = subOf(subPath);
        final current = readPath(items[index], target);
        if (current is! Map || !current.containsKey(from) || current.containsKey(to)) {
          return '键名「$to」不可用';
        }
        final rebuilt = <String, Object?>{};
        for (final entry in current.entries) {
          if ('${entry.key}' == from) {
            rebuilt[to] = entry.value;
          } else {
            rebuilt['${entry.key}'] = entry.value;
          }
        }
        replaceItem(index, target, rebuilt);
        return null;
      },
      onAddDictKey: (subPath, key) {
        final target = subOf(subPath);
        final current = readPath(items[index], target);
        final map = current is Map ? Map<String, Object?>.from(current) : <String, Object?>{};
        if (map.containsKey(key) || key.contains('.') || key.trim().isEmpty) return '键名「$key」不可用';
        map[key] = '';
        replaceItem(index, target, map);
        return null;
      },
      onRemoveDictKey: (subPath, key) {
        final target = subOf(subPath);
        final current = readPath(items[index], target);
        if (current is! Map) return;
        final map = Map<String, Object?>.from(current)..remove(key);
        replaceItem(index, target, map);
      },
      onNotice: actions.onNotice,
    );
  }

  // ---- 对象（折叠一层） --------------------------------------------------------

  Widget _object(BuildContext context, DshTokens t) {
    return Container(
      decoration: BoxDecoration(
        color: t.bgLayer1,
        borderRadius: BorderRadius.circular(DshTokens.radiusSm),
        border: Border.all(color: t.borderL3, width: DshTokens.hairline),
      ),
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          key: Key('settings-object-$_key'),
          initiallyExpanded: !field.collapsed,
          tilePadding: const EdgeInsets.symmetric(horizontal: 10),
          childrenPadding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
          title: Text('${field.fields.length} 个字段', style: TextStyle(fontSize: 11.5, color: t.labelTertiary)),
          children: [
            for (final sub in field.fields.values)
              if (draft.isVisible(sub, path))
                SettingsFieldTile(
                  key: Key('settings-tile-$_key-${sub.name}'),
                  field: sub,
                  path: <String>[...path, sub.name],
                  parentPath: path,
                  draft: draft,
                  errors: errors,
                  generation: generation,
                  level: 1,
                  actions: actions,
                ),
            if (!field.additionalProperties)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '配置结构不允许添加未声明的键',
                  style: TextStyle(fontSize: 10, color: t.labelTertiary),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 「已清除」的提示文案。保存后由运行时重启才真正生效 —— 宁可按保守说法。
const String kSecretClearedNotice = '已清除（重启运行时后生效）';

/// dict：键列表（每行 = 键名 + 值控件 + 删除）。
///
/// 「改名」不是「删了再建」：这里只调一次 [SettingsDraft.renameDictKey]，
/// 草稿里一次搬完，ops 阶段自然产出 set(新键) → unset(旧键)。
class _DictEditor extends StatefulWidget {
  final SettingsField field;
  final List<String> path;
  final String label;
  final SettingsDraft draft;
  final Map<String, String> errors;
  final int generation;
  final int level;
  final SettingsFormActions actions;

  const _DictEditor({
    required this.field,
    required this.path,
    required this.label,
    required this.draft,
    required this.errors,
    required this.generation,
    required this.level,
    required this.actions,
  });

  @override
  State<_DictEditor> createState() => _DictEditorState();
}

class _DictEditorState extends State<_DictEditor> {
  final TextEditingController _pending = TextEditingController();
  String? _addError;

  @override
  void dispose() {
    _pending.dispose();
    super.dispose();
  }

  String get _key => widget.path.join('.');

  void _add() {
    final reason = widget.actions.onAddDictKey(widget.path, _pending.text);
    setState(() => _addError = reason);
    if (reason == null) _pending.clear();
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final keys = widget.draft.dictKeys(widget.path);
    final item = widget.field.item;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (keys.isEmpty)
          Text('（还没有键）', style: TextStyle(fontSize: 11.5, color: t.labelTertiary))
        else
          for (final key in keys)
            Container(
              key: Key('settings-dict-row-$_key-$key'),
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.fromLTRB(8, 6, 4, 8),
              decoration: BoxDecoration(
                color: t.bgLayer1,
                borderRadius: BorderRadius.circular(DshTokens.radiusSm),
                border: Border.all(color: t.borderL3, width: DshTokens.hairline),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: _DictKeyField(
                          dictKey: '$_key-$key',
                          initial: key,
                          enabled: !widget.field.disabled,
                          onRename: (raw) => widget.actions.onRenameDictKey(widget.path, key, raw),
                        ),
                      ),
                      IconButton(
                        key: Key('settings-dict-remove-$_key-$key'),
                        icon: const Icon(Icons.delete_outline, size: 15),
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                        color: t.labelTertiary,
                        tooltip: '删除这个键',
                        onPressed: widget.field.disabled
                            ? null
                            : () => widget.actions.onRemoveDictKey(widget.path, key),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  if (item == null)
                    Text('值类型未知', style: TextStyle(fontSize: 11, color: t.stateError))
                  else
                    SettingsValueControl(
                      key: Key('settings-dict-value-$_key-$key'),
                      field: item,
                      path: <String>[...widget.path, key],
                      label: key,
                      draft: widget.draft,
                      errors: widget.errors,
                      generation: widget.generation,
                      level: widget.level + 1,
                      actions: widget.actions,
                    ),
                ],
              ),
            ),
        const SizedBox(height: 2),
        Row(
          children: [
            Expanded(
              child: TextField(
                key: Key('settings-dict-add-field-$_key'),
                controller: _pending,
                enabled: !widget.field.disabled,
                style: TextStyle(fontSize: 12.5, color: t.labelPrimary),
                decoration: InputDecoration(
                  isDense: true,
                  filled: true,
                  fillColor: t.bgLayer1,
                  hintText: '新增键名…',
                  hintStyle: TextStyle(fontSize: 12, color: t.labelTertiary),
                  errorText: _addError,
                  errorStyle: TextStyle(fontSize: 10.5, color: t.stateError),
                  contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(DshTokens.radiusSm),
                    borderSide: BorderSide(color: t.borderL3, width: DshTokens.hairline),
                  ),
                ),
                onChanged: (_) {
                  if (_addError != null) setState(() => _addError = null);
                },
                onSubmitted: (_) => _add(),
              ),
            ),
            const SizedBox(width: 6),
            TextButton(
              key: Key('settings-dict-add-$_key'),
              onPressed: widget.field.disabled ? null : _add,
              child: const Text('添加键', style: TextStyle(fontSize: 12)),
            ),
          ],
        ),
        if (widget.errors[_key] != null)
          Text(widget.errors[_key]!, style: TextStyle(fontSize: 11, color: t.stateError)),
      ],
    );
  }
}

/// dict 的键名输入框。改名要显式确认（键盘 done 或右侧的 ✓），
/// 校验不过时**保留用户输入的草稿**并就地报错，不写草稿。
class _DictKeyField extends StatefulWidget {
  /// 用于 Widget key 的稳定标识：`<dict 路径>-<当前键名>`。
  final String dictKey;
  final String initial;
  final bool enabled;
  final String? Function(String raw) onRename;

  const _DictKeyField({
    required this.dictKey,
    required this.initial,
    required this.enabled,
    required this.onRename,
  });

  @override
  State<_DictKeyField> createState() => _DictKeyFieldState();
}

class _DictKeyFieldState extends State<_DictKeyField> {
  late final TextEditingController _controller = TextEditingController(text: widget.initial);
  String? _error;

  @override
  void didUpdateWidget(covariant _DictKeyField oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 改名成功 → 父层用新键名重建了这一行，把输入框同步成新键名。
    if (oldWidget.initial != widget.initial && _controller.text != widget.initial) {
      _controller.text = widget.initial;
      _error = null;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _apply() {
    final reason = widget.onRename(_controller.text);
    setState(() => _error = reason);
    if (reason == null && _controller.text != widget.initial) {
      _controller.text = _controller.text.trim();
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final dirty = _controller.text.trim() != widget.initial;
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(DshTokens.radiusSm),
      borderSide: BorderSide(color: t.borderL3, width: DshTokens.hairline),
    );
    return Row(
      children: [
        Expanded(
          child: TextField(
            key: Key('settings-dict-key-${widget.dictKey}'),
            controller: _controller,
            enabled: widget.enabled,
            style: TextStyle(fontSize: 12.5, color: t.labelPrimary),
            decoration: InputDecoration(
              isDense: true,
              filled: true,
              fillColor: t.bgLayer2,
              hintText: '键名',
              hintStyle: TextStyle(fontSize: 12, color: t.labelTertiary),
              errorText: _error,
              errorStyle: TextStyle(fontSize: 10.5, color: t.stateError),
              contentPadding: const EdgeInsets.symmetric(horizontal: 9, vertical: 9),
              border: border,
              enabledBorder: border,
              disabledBorder: border,
              focusedBorder: border.copyWith(
                borderSide: BorderSide(color: t.labelPrimary, width: DshTokens.hairline),
              ),
            ),
            // 每次输入都要重建：右侧的 ✓（「确认改名」）靠 `dirty` 显隐。
            onChanged: (_) => setState(() => _error = null),
            onSubmitted: (_) => _apply(),
          ),
        ),
        if (dirty)
          IconButton(
            key: Key('settings-dict-key-apply-${widget.dictKey}'),
            icon: Icon(Icons.check, size: 16, color: t.stateSuccess),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
            tooltip: '确认改名',
            onPressed: widget.enabled ? _apply : null,
          ),
      ],
    );
  }
}

/// 带「保存后重置」能力的输入框。
///
/// 用 controller 而不是 `initialValue`：保存成功后要把草稿值写回输入框，而普通
/// TextField 的 initialValue 只在第一次插入时生效。`generation` 变化 = 外部
/// 值换了（保存/重载），同步一次；用户逐字输入时不变，所以不会打断光标。
class _SyncedTextField extends StatefulWidget {
  final Key fieldKey;
  final int generation;
  final String initial;
  final String? hint;
  final String? errorText;
  final bool enabled;
  final bool obscure;
  final int maxLines;
  final TextInputType? keyboardType;
  final List<TextInputFormatter>? inputFormatters;
  final ValueChanged<String> onChanged;

  const _SyncedTextField({
    required this.fieldKey,
    required this.generation,
    required this.initial,
    required this.onChanged,
    this.hint,
    this.errorText,
    this.enabled = true,
    this.obscure = false,
    this.maxLines = 1,
    this.keyboardType,
    this.inputFormatters,
  });

  @override
  State<_SyncedTextField> createState() => _SyncedTextFieldState();
}

class _SyncedTextFieldState extends State<_SyncedTextField> {
  late final TextEditingController _controller = TextEditingController(text: widget.initial);

  @override
  void didUpdateWidget(covariant _SyncedTextField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.generation != widget.generation && _controller.text != widget.initial) {
      _controller.text = widget.initial;
      _controller.selection = TextSelection.collapsed(offset: _controller.text.length);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(DshTokens.radiusSm),
      borderSide: BorderSide(color: t.borderL3, width: DshTokens.hairline),
    );
    return TextField(
      key: widget.fieldKey,
      controller: _controller,
      enabled: widget.enabled,
      obscureText: widget.obscure,
      maxLines: widget.maxLines,
      keyboardType: widget.keyboardType,
      inputFormatters: widget.inputFormatters,
      style: TextStyle(fontSize: 12.5, color: t.labelPrimary),
      decoration: InputDecoration(
        isDense: true,
        filled: true,
        fillColor: t.bgLayer1,
        hintText: widget.hint,
        hintStyle: TextStyle(fontSize: 12, color: t.labelTertiary),
        errorText: widget.errorText,
        errorStyle: TextStyle(fontSize: 10.5, color: t.stateError),
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
        border: border,
        enabledBorder: border,
        disabledBorder: border,
        focusedBorder: border.copyWith(
          borderSide: BorderSide(color: t.labelPrimary, width: DshTokens.hairline),
        ),
      ),
      onChanged: widget.onChanged,
    );
  }
}

/// 可增删的字符串列表（标签 + 一个添加框）。
class _StringListEditor extends StatefulWidget {
  final String arrayKey;
  final List<String> items;
  final bool enabled;
  final String? errorText;
  final ValueChanged<String> onAdd;
  final ValueChanged<int> onRemove;

  const _StringListEditor({
    required this.arrayKey,
    required this.items,
    required this.onAdd,
    required this.onRemove,
    this.enabled = true,
    this.errorText,
  });

  @override
  State<_StringListEditor> createState() => _StringListEditorState();
}

class _StringListEditorState extends State<_StringListEditor> {
  final TextEditingController _pending = TextEditingController();

  @override
  void dispose() {
    _pending.dispose();
    super.dispose();
  }

  void _add() {
    final text = _pending.text.trim();
    if (text.isEmpty) return;
    widget.onAdd(text);
    _pending.clear();
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.items.isEmpty)
          Text('（空）', style: TextStyle(fontSize: 11.5, color: t.labelTertiary))
        else
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (var i = 0; i < widget.items.length; i += 1)
                InputChip(
                  key: Key('settings-chip-${widget.arrayKey}-$i'),
                  label: Text(widget.items[i], style: const TextStyle(fontSize: 11.5)),
                  onDeleted: widget.enabled ? () => widget.onRemove(i) : null,
                  deleteIconColor: t.labelTertiary,
                  backgroundColor: t.bgLayer1,
                  side: BorderSide(color: t.borderL3, width: DshTokens.hairline),
                  visualDensity: VisualDensity.compact,
                ),
            ],
          ),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              child: TextField(
                key: Key('settings-array-add-field-${widget.arrayKey}'),
                controller: _pending,
                enabled: widget.enabled,
                style: TextStyle(fontSize: 12.5, color: t.labelPrimary),
                decoration: InputDecoration(
                  isDense: true,
                  filled: true,
                  fillColor: t.bgLayer1,
                  hintText: '新增一项…',
                  hintStyle: TextStyle(fontSize: 12, color: t.labelTertiary),
                  contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(DshTokens.radiusSm),
                    borderSide: BorderSide(color: t.borderL3, width: DshTokens.hairline),
                  ),
                ),
                onSubmitted: (_) => _add(),
              ),
            ),
            const SizedBox(width: 6),
            TextButton(
              key: Key('settings-array-add-${widget.arrayKey}'),
              onPressed: widget.enabled ? _add : null,
              child: const Text('添加', style: TextStyle(fontSize: 12)),
            ),
          ],
        ),
        if (widget.errorText != null)
          Text(widget.errorText!, style: TextStyle(fontSize: 11, color: t.stateError)),
      ],
    );
  }
}

/// `array<number>` 的编辑器：标签 + 数字输入框（非法输入不添加，就地报错）。
class _NumberListEditor extends StatefulWidget {
  final String arrayKey;
  final List<Object?> items;
  final bool integer;
  final String? rangeHint;
  final bool enabled;
  final String? errorText;

  /// 返回 null = 可添加；否则是原因。
  final String? Function(String text) validate;
  final ValueChanged<num> onAdd;
  final ValueChanged<int> onRemove;

  const _NumberListEditor({
    required this.arrayKey,
    required this.items,
    required this.integer,
    required this.validate,
    required this.onAdd,
    required this.onRemove,
    this.rangeHint,
    this.enabled = true,
    this.errorText,
  });

  @override
  State<_NumberListEditor> createState() => _NumberListEditorState();
}

class _NumberListEditorState extends State<_NumberListEditor> {
  final TextEditingController _pending = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _pending.dispose();
    super.dispose();
  }

  void _add() {
    final text = _pending.text.trim();
    final reason = widget.validate(text);
    if (reason != null) {
      setState(() => _error = reason);
      return;
    }
    final parsed = num.tryParse(text);
    if (parsed == null) {
      setState(() => _error = '必须是数字');
      return;
    }
    widget.onAdd(parsed);
    _pending.clear();
    setState(() => _error = null);
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.items.isEmpty)
          Text('（空）', style: TextStyle(fontSize: 11.5, color: t.labelTertiary))
        else
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (var i = 0; i < widget.items.length; i += 1)
                InputChip(
                  key: Key('settings-chip-${widget.arrayKey}-$i'),
                  label: Text('${widget.items[i]}', style: const TextStyle(fontSize: 11.5)),
                  onDeleted: widget.enabled ? () => widget.onRemove(i) : null,
                  deleteIconColor: t.labelTertiary,
                  backgroundColor: t.bgLayer1,
                  side: BorderSide(color: t.borderL3, width: DshTokens.hairline),
                  visualDensity: VisualDensity.compact,
                ),
            ],
          ),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              child: TextField(
                key: Key('settings-array-add-field-${widget.arrayKey}'),
                controller: _pending,
                enabled: widget.enabled,
                keyboardType: TextInputType.numberWithOptions(decimal: !widget.integer, signed: true),
                inputFormatters: <TextInputFormatter>[
                  FilteringTextInputFormatter.allow(
                    widget.integer ? RegExp(r'[0-9-]') : RegExp(r'[0-9.\-]'),
                  ),
                ],
                style: TextStyle(fontSize: 12.5, color: t.labelPrimary),
                decoration: InputDecoration(
                  isDense: true,
                  filled: true,
                  fillColor: t.bgLayer1,
                  hintText: '新增一项（数字）…',
                  hintStyle: TextStyle(fontSize: 12, color: t.labelTertiary),
                  errorText: _error,
                  errorStyle: TextStyle(fontSize: 10.5, color: t.stateError),
                  contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(DshTokens.radiusSm),
                    borderSide: BorderSide(color: t.borderL3, width: DshTokens.hairline),
                  ),
                ),
                onChanged: (text) {
                  if (_error != null) setState(() => _error = null);
                },
                onSubmitted: (_) => _add(),
              ),
            ),
            const SizedBox(width: 6),
            TextButton(
              key: Key('settings-array-add-${widget.arrayKey}'),
              onPressed: widget.enabled ? _add : null,
              child: const Text('添加', style: TextStyle(fontSize: 12)),
            ),
          ],
        ),
        if (widget.rangeHint != null)
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Text(
              widget.rangeHint!,
              key: Key('settings-list-range-${widget.arrayKey}'),
              style: TextStyle(fontSize: 10.5, color: t.labelTertiary),
            ),
          ),
        if (widget.errorText != null)
          Text(widget.errorText!, style: TextStyle(fontSize: 11, color: t.stateError)),
      ],
    );
  }
}

/// `array<boolean>` 的编辑器：一行一个开关 + 删除，底部「添加一项」。
class _BooleanListEditor extends StatelessWidget {
  final String arrayKey;
  final List<Object?> items;
  final bool enabled;
  final String? errorText;
  final void Function(int index, bool value) onToggle;
  final VoidCallback onAdd;
  final ValueChanged<int> onRemove;

  const _BooleanListEditor({
    required this.arrayKey,
    required this.items,
    required this.onToggle,
    required this.onAdd,
    required this.onRemove,
    this.enabled = true,
    this.errorText,
  });

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (items.isEmpty)
          Text('（空）', style: TextStyle(fontSize: 11.5, color: t.labelTertiary))
        else
          for (var i = 0; i < items.length; i += 1)
            Row(
              key: Key('settings-list-item-$arrayKey-$i'),
              children: [
                Text(
                  '${i + 1}.',
                  style: TextStyle(fontSize: 11.5, color: t.labelTertiary),
                ),
                const SizedBox(width: 6),
                Switch(
                  key: Key('settings-list-switch-$arrayKey-$i'),
                  value: items[i] == true,
                  activeColor: t.brandPrimary,
                  onChanged: enabled ? (v) => onToggle(i, v) : null,
                ),
                const SizedBox(width: 4),
                Text(
                  items[i] == true ? '是' : '否',
                  style: TextStyle(fontSize: 12, color: t.labelSecondary),
                ),
                const Spacer(),
                IconButton(
                  key: Key('settings-list-remove-$arrayKey-$i'),
                  icon: const Icon(Icons.close, size: 14),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                  color: t.labelTertiary,
                  tooltip: '删除这一项',
                  onPressed: enabled ? () => onRemove(i) : null,
                ),
              ],
            ),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            key: Key('settings-array-add-$arrayKey'),
            icon: const Icon(Icons.add, size: 15),
            label: const Text('添加一项', style: TextStyle(fontSize: 12)),
            onPressed: enabled ? onAdd : null,
          ),
        ),
        if (errorText != null) Text(errorText!, style: TextStyle(fontSize: 11, color: t.stateError)),
      ],
    );
  }
}

class _UnsupportedNote extends StatelessWidget {
  final String text;
  final Color tone;

  const _UnsupportedNote({required this.text, required this.tone});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: tone.withOpacity(0.08),
        borderRadius: BorderRadius.circular(DshTokens.radiusSm),
      ),
      child: Text(text, style: TextStyle(fontSize: 11, height: 1.45, color: tone)),
    );
  }
}

class _Tag extends StatelessWidget {
  final String label;
  final Color tone;

  const _Tag({required this.label, required this.tone});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(color: tone.withOpacity(0.12), borderRadius: BorderRadius.circular(3)),
      child: Text(label, style: TextStyle(fontSize: 9.5, color: tone)),
    );
  }
}
