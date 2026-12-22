/// 「内置插件配置」的可编辑详情页。
///
/// 数据通路（与上游 `dsh-client-ui-settings-*` 一致）：
///
///   * 读：`settings/describe` → 对应命名空间的 `schema` + `value` + `revision`；
///   * 写：`settings/mutate`，`ops` 只带变化过的字段路径，`expectedRevision`
///     用读到时的那一个；
///   * 冲突：`settings/conflict`（或 message 里的 "changed since it was read"）
///     → 提示「配置已被其他端修改」并给「重新加载」，**不**用本地草稿覆盖。
///     草稿原样留着：rename 之类的「两条 op 成一组」的改动要么整体生效、要么整体
///     不生效（`expectedRevision` 保证），重试时不用自己重敲一遍。
///
/// 保存成功后的提示是「已保存，重启运行时后生效」：这些命名空间的 `applies`
/// 是 `live`，但原生侧在启动时读一次配置（`settings` 文档在 boot 阶段装载），
/// 所以运行中改的值要等下次启动才真正作用到 agent/终端上。提示宁可按保守说法。
library builtin_config_editor;

import 'dart:async';

import 'package:flutter/material.dart';

import 'dsh_tokens.dart';
import 'plugin_api.dart';
import 'plugin_center.dart' show BuiltinConfigItem;
import 'settings_draft.dart';
import 'settings_form.dart';
import 'settings_i18n.dart';
import 'settings_schema.dart';
import 'unix_bridge.dart' show HarnessCommandError;

/// 文案常量集中在这里，测试按原文断言。
const String kTConfigConflict = '配置已被其他端修改';
const String kTConfigReload = '重新加载';
const String kTConfigSaved = '已保存，重启运行时后生效';
const String kTConfigReadOnly = '这个部署的设置为只读（settings/describe 返回 writable: false），无法从手机端修改。';
const String kTConfigNoChanges = '没有改动';
const String kTConfigOtherPlatforms = '其他平台（只读）';

/// 一个内置项的配置编辑器。
class BuiltinConfigEditorPage extends StatefulWidget {
  final BuiltinConfigItem item;

  /// null = 这个平台没有内嵌运行时；此时只显示列表页带来的快照/错误。
  final PluginApi? api;

  /// 插件页已经读到的 describe 快照，用来立刻画一帧（进入页面时仍会重读一次
  /// 拿最新 revision —— 列表可能是几分钟前拉的）。
  final SettingsDescription? initialSettings;
  final String? initialError;

  const BuiltinConfigEditorPage({
    super.key,
    required this.item,
    this.api,
    this.initialSettings,
    this.initialError,
  });

  @override
  State<BuiltinConfigEditorPage> createState() => _BuiltinConfigEditorPageState();
}

class _BuiltinConfigEditorPageState extends State<BuiltinConfigEditorPage> {
  SettingsDescription? _settings;
  String? _loadError;
  bool _loading = false;

  /// 当前编辑的命名空间。平台互斥项固定取第一个存在的；其余多项（网页搜索
  /// 的搜索 API / 抓取 API）由页面顶部的切换器决定。
  String? _selectedNs;

  /// 每个命名空间一份草稿：切走再切回来不会丢掉刚改的内容。
  final Map<String, SettingsDraft> _drafts = <String, SettingsDraft>{};

  SettingsNamespace? get _namespace {
    final ns = _selectedNs;
    if (ns == null) return null;
    return _settings?.byNs(ns);
  }

  SettingsField? get _schema {
    final ns = _namespace;
    if (ns == null) return null;
    return SettingsField.fromWire(ns.schema);
  }

  SettingsDraft? get _draft {
    final ns = _selectedNs;
    if (ns == null) return null;
    return _drafts[ns];
  }

  Map<String, String> _errors = <String, String>{};

  /// 保存/重载/切换命名空间后 +1：所有输入框按新初始值重建。
  int _generation = 0;

  bool _saving = false;
  bool _conflict = false;
  String? _saveError;
  bool _saved = false;

  @override
  void initState() {
    super.initState();
    _settings = widget.initialSettings;
    _loadError = widget.api == null ? widget.initialError : null;
    _applySnapshot();
    if (widget.api != null) {
      unawaited(_reload(announce: false));
    }
  }

  /// 从快照里挑命名空间并（重新）建草稿。
  void _applySnapshot() {
    _drafts.clear();
    _errors = <String, String>{};
    final settings = _settings;
    if (settings == null) {
      _selectedNs = null;
      return;
    }
    final present = _presentNamespaces(settings);
    if (present.isEmpty) {
      _selectedNs = null;
      return;
    }
    final keep = !widget.item.platformExclusive &&
        _selectedNs != null &&
        present.any((ns) => ns.ns == _selectedNs);
    if (!keep) _selectedNs = present.first.ns;
    _ensureDraft();
  }

  void _ensureDraft() {
    final ns = _namespace;
    if (ns == null) return;
    final schema = SettingsField.fromWire(ns.schema);
    if (schema == null || schema.kind != SettingsFieldKind.object) return;
    _drafts.putIfAbsent(ns.ns, () => SettingsDraft.fromNamespace(ns, schema));
  }

  /// 这一项在这一部署里真实存在的命名空间，按声明顺序。
  ///
  /// 顺序即优先级：`shell` 的 `['bash-sandbox', 'pwsh-sandbox']` 在 Android 上
  /// 先命中 bash；平台互斥项只取第一个。
  List<SettingsNamespace> _presentNamespaces(SettingsDescription settings) {
    final out = <SettingsNamespace>[];
    for (final name in widget.item.namespaces) {
      final found = settings.byNs(name);
      if (found != null) out.add(found);
    }
    return widget.item.platformExclusive ? out.take(1).toList() : out;
  }

  Future<void> _reload({bool announce = true}) async {
    final api = widget.api;
    if (api == null) return;
    setState(() {
      _loading = true;
      if (announce) _loadError = null;
    });
    try {
      final settings = await api.describeSettings();
      if (!mounted) return;
      setState(() {
        _settings = settings;
        _loading = false;
        _loadError = null;
        _conflict = false;
        _saveError = null;
        _saved = false;
        _generation += 1;
        _applySnapshot();
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = _reasonOf(e);
      });
    }
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text, style: const TextStyle(fontSize: 13))),
    );
  }

  void _onChanged(List<String> path, Object? value) {
    final draft = _draft;
    if (draft == null) return;
    setState(() {
      draft.write(path, value);
      _saved = false;
      // 改过的字段重新校验，别让旧的红色提示赖着不走。
      //
      // 还没点过保存时只报 `pattern`：必填缺失不该在用户一个字都没填的时候
      // 先红一片（那是保存时的结论，不是此刻的输入问题）。
      _errors = _errors.isNotEmpty ? draft.validate() : draft.patternErrors();
    });
  }

  void _onSecretChanged(List<String> path, String text) {
    final draft = _draft;
    if (draft == null) return;
    setState(() {
      draft.writeSecret(path, text);
      _saved = false;
    });
  }

  /// 密钥「清除」：只改草稿（保存时发 `unset`），并如实说清什么时候生效。
  void _onClearSecret(List<String> path) {
    final draft = _draft;
    if (draft == null) return;
    setState(() {
      draft.clearSecret(path);
      _saved = false;
    });
  }

  void _onUndoSecretClear(List<String> path) {
    final draft = _draft;
    if (draft == null) return;
    setState(() {
      draft.undoSecretClear(path);
      _saved = false;
    });
  }

  /// dict 改名：只做一次草稿变更，ops 阶段自然产出 set(新键) → unset(旧键)。
  /// 返回失败原因时界面保留用户的输入，不写草稿。
  String? _onRenameDictKey(List<String> path, String from, String to) {
    final draft = _draft;
    if (draft == null) return '草稿还没准备好';
    final reason = draft.renameDictKey(path, from, to);
    if (reason != null) return reason;
    setState(() {
      _saved = false;
      _errors = <String, String>{};
    });
    return null;
  }

  String? _onAddDictKey(List<String> path, String key) {
    final draft = _draft;
    if (draft == null) return '草稿还没准备好';
    final reason = draft.addDictKey(path, key);
    if (reason != null) return reason;
    setState(() {
      _saved = false;
      _errors = <String, String>{};
    });
    return null;
  }

  void _onRemoveDictKey(List<String> path, String key) {
    final draft = _draft;
    if (draft == null) return;
    setState(() {
      draft.removeDictKey(path, key);
      _saved = false;
    });
  }

  SettingsFormActions get _actions => SettingsFormActions(
        onChanged: _onChanged,
        onSecretChanged: _onSecretChanged,
        onClearSecret: _onClearSecret,
        onUndoSecretClear: _onUndoSecretClear,
        onRenameDictKey: _onRenameDictKey,
        onAddDictKey: _onAddDictKey,
        onRemoveDictKey: _onRemoveDictKey,
        onNotice: _toast,
      );

  Future<void> _save() async {
    final api = widget.api;
    final draft = _draft;
    final ns = _namespace;
    if (api == null || draft == null || ns == null || _saving) return;

    final errors = draft.validate();
    if (errors.isNotEmpty) {
      setState(() => _errors = errors);
      _toast('有 ${errors.length} 个字段需要修正');
      return;
    }

    final ops = draft.buildOps();
    if (ops.isEmpty) {
      _toast(kTConfigNoChanges);
      return;
    }

    setState(() {
      _saving = true;
      _saveError = null;
      _conflict = false;
    });

    try {
      final updated = await api.mutateSettings(
        ns.ns,
        ops.map((op) => op.toJson()).toList(),
        ns.revision,
      );
      if (!mounted) return;
      setState(() {
        _saving = false;
        _saved = true;
        _generation += 1;
        _replaceNamespace(updated);
        final schema = SettingsField.fromWire(updated.schema);
        if (schema != null && schema.kind == SettingsFieldKind.object) {
          _drafts[updated.ns] = SettingsDraft.fromNamespace(updated, schema);
        }
        _errors = <String, String>{};
      });
      _toast(kTConfigSaved);
    } on HarnessCommandError catch (e) {
      if (!mounted) return;
      final conflict = _isConflict(e);
      setState(() {
        _saving = false;
        _conflict = conflict;
        _saveError = conflict ? null : _reasonOf(e);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _saveError = _reasonOf(e);
      });
    }
  }

  /// 切换到同一项下的另一个命名空间（网页搜索的搜索 API / 抓取 API）。
  ///
  /// 每个命名空间的草稿都留着：切走再切回来能接着改，不会因为「看一眼另一个
  /// 标签」就丢掉输入。
  void _selectNamespace(String ns) {
    if (ns == _selectedNs) return;
    final hadChanges = _draft?.dirty ?? false;
    setState(() {
      _selectedNs = ns;
      _errors = <String, String>{};
      _generation += 1;
      _saved = false;
      _saveError = null;
      _conflict = false;
      _ensureDraft();
    });
    if (hadChanges) _toast('已切换命名空间；刚才那些没保存的修改还留在上一个标签里');
  }

  void _replaceNamespace(SettingsNamespace updated) {
    final settings = _settings;
    if (settings == null) return;
    final next = <SettingsNamespace>[
      for (final row in settings.namespaces)
        if (row.ns == updated.ns) updated else row,
    ];
    // 返回的 view 可能是一个之前不存在的命名空间（第一次写），补进去更稳。
    if (!next.any((row) => row.ns == updated.ns)) next.add(updated);
    _settings = SettingsDescription(
      namespaces: next,
      writable: settings.writable,
      fetchedAt: DateTime.now(),
    );
  }

  /// 冲突判定：上游用 `settings/conflict`，message 是
  /// `settings namespace "x" changed since it was read (expected …, now …)`。
  /// 有些代理层会把它包成通用 code，所以 message 也认一次。
  bool _isConflict(HarnessCommandError e) {
    final code = e.code.toLowerCase();
    if (code.contains('conflict')) return true;
    return e.message.contains('changed since it was read');
  }

  String _reasonOf(Object error) {
    if (error is HarnessCommandError) {
      final code = error.code;
      if (code == 'settings/rejected') return '服务端拒绝了这次修改：${error.message}';
      if (code == 'gateway/unavailable') return '运行时还没连上：${error.message}';
      if (code == 'gateway/bad-request') return '请求被判定为非法：${error.message}';
      return error.message;
    }
    return '$error';
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final draft = _draft;
    final editable = widget.api != null && _settings != null && _settings!.writable && draft != null;

    return Scaffold(
      backgroundColor: t.bgBase,
      appBar: AppBar(
        leading: IconButton(
          key: const Key('builtin-detail-back'),
          icon: const Icon(Icons.arrow_back, size: 18),
          tooltip: '插件',
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: Text(
          widget.item.title,
          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500, color: t.labelPrimary),
        ),
        actions: [
          if (widget.api != null)
            IconButton(
              key: const Key('builtin-config-refresh'),
              icon: const Icon(Icons.refresh, size: 17),
              tooltip: kTConfigReload,
              onPressed: _loading ? null : () => unawaited(_reload()),
            ),
        ],
      ),
      body: ListView(
        key: const Key('builtin-detail-list'),
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: _body(t, draft, editable),
      ),
      bottomNavigationBar: editable ? _saveBar(t, draft) : null,
    );
  }

  List<Widget> _body(DshTokens t, SettingsDraft? draft, bool editable) {
    final children = <Widget>[
      Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Text(
          widget.item.description,
          style: TextStyle(fontSize: DshTokens.fontSecondary, height: 1.5, color: t.labelSecondary),
        ),
      ),
    ];

    if (_loading && _settings == null) {
      children.add(_Skeleton(label: '正在读取配置…'));
      return children;
    }

    if (_loadError != null) {
      children.add(_Notice(
        key: const Key('builtin-detail-error'),
        text: '读不到设置服务，这一项无法在这里修改。\n$_loadError',
        tone: t.stateError,
        action: widget.api == null
            ? null
            : _TextAction(
                key: const Key('builtin-config-retry'),
                label: kTConfigReload,
                icon: Icons.refresh,
                onTap: () => unawaited(_reload()),
              ),
      ));
      return children;
    }

    final settings = _settings;
    if (settings == null) {
      children.add(_Notice(
        key: const Key('builtin-detail-error'),
        text: widget.api == null ? '运行时未连接，配置要等后端启动后才能读取。' : '还没有读到配置。',
        tone: t.labelTertiary,
        action: widget.api == null
            ? null
            : _TextAction(
                key: const Key('builtin-config-retry'),
                label: kTConfigReload,
                icon: Icons.refresh,
                onTap: () => unawaited(_reload()),
              ),
      ));
      return children;
    }

    if (!settings.writable) {
      children.add(_Notice(
        key: const Key('builtin-config-readonly'),
        text: kTConfigReadOnly,
        tone: t.labelTertiary,
      ));
      return children;
    }

    final present = _presentNamespaces(settings);
    if (present.length > 1) {
      children.add(_NamespaceSwitcher(
        namespaces: present,
        selected: _selectedNs,
        onSelected: _selectNamespace,
      ));
    }

    final ns = _namespace;
    if (ns == null) {
      children.add(_Notice(
        key: const Key('builtin-detail-missing'),
        text: '这个部署没有提供 '
            '${widget.item.namespaces.map(settingsNamespaceLabelWithId).join(' / ')} '
            '命名空间（插件未加载，或这个版本还没有这个配置项），因此没有可改的字段。',
        tone: t.labelTertiary,
      ));
      return children;
    }

    if (_schema == null) {
      children.add(_Notice(
        key: const Key('builtin-config-schema-unknown'),
        text: '命名空间「${settingsNamespaceLabel(ns.ns)}」的配置结构读不懂，无法生成表单。',
        tone: t.stateError,
      ));
      return children;
    }
    if (_schema!.kind != SettingsFieldKind.object) {
      children.add(_Notice(
        key: const Key('builtin-config-schema-unknown'),
        text: '命名空间「${settingsNamespaceLabel(ns.ns)}」的配置结构根节点不是对象'
            '（是 ${_schema!.kindLabel}），无法生成表单。',
        tone: t.stateError,
      ));
      return children;
    }
    if (_schema!.fields.isEmpty) {
      children.add(_Notice(
        key: const Key('builtin-config-empty'),
        text: '命名空间「${settingsNamespaceLabel(ns.ns)}」的配置结构里没有可编辑字段。',
        tone: t.labelTertiary,
      ));
      return children;
    }

    if (_conflict) {
      children.add(_Notice(
        key: const Key('builtin-config-conflict'),
        text: '$kTConfigConflict。本地草稿没有覆盖服务端：重新加载后再改一次。',
        tone: t.stateWarn,
        action: _TextAction(
          key: const Key('builtin-config-reload'),
          label: kTConfigReload,
          icon: Icons.refresh,
          onTap: () => unawaited(_reload()),
        ),
      ));
    }
    if (_saved) {
      children.add(_Notice(
        key: const Key('builtin-config-saved'),
        text: '$kTConfigSaved（修订 ${ns.revision}）',
        tone: t.stateSuccess,
      ));
    }
    if (_saveError != null) {
      children.add(_Notice(
        key: const Key('builtin-config-save-error'),
        text: '保存失败：$_saveError',
        tone: t.stateError,
      ));
    }

    children.add(_MetaRow(ns: ns, schema: _schema!));

    if (draft != null) {
      children.add(SettingsForm(
        key: const Key('builtin-config-form'),
        schema: _schema!,
        draft: draft,
        errors: _errors,
        generation: _generation,
        actions: _actions,
      ));
    }

    final others = _otherPlatformNamespaces(settings);
    if (others.isNotEmpty) {
      children.add(_OtherPlatforms(namespaces: others));
    }
    return children;
  }

  /// 平台互斥的另一半（`pwsh-sandbox` 之于 Android 上的 `bash-sandbox`）。
  ///
  /// 非平台互斥的多命名空间项（网页搜索）走顶部切换器，两边都能编辑，所以这里
  /// 不返回任何东西 —— 把「同一项的第二块配置」标成「其他平台」是错的。
  List<SettingsNamespace> _otherPlatformNamespaces(SettingsDescription settings) {
    if (!widget.item.platformExclusive) return const <SettingsNamespace>[];
    final chosen = _selectedNs;
    return <SettingsNamespace>[
      for (final ns in widget.item.namespaces)
        if (ns != chosen && settings.byNs(ns) != null) settings.byNs(ns)!,
    ];
  }

  Widget _saveBar(DshTokens t, SettingsDraft draft) {
    final ops = draft.buildOps();
    final dirty = ops.isNotEmpty;
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
        decoration: BoxDecoration(
          color: t.bgLayer2,
          border: Border(top: BorderSide(color: t.borderL4, width: DshTokens.hairline)),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                dirty ? '${ops.length} 处未保存的修改' : kTConfigNoChanges,
                key: const Key('builtin-config-dirty'),
                style: TextStyle(
                  fontSize: 11.5,
                  color: dirty ? t.stateWarn : t.labelTertiary,
                ),
              ),
            ),
            TextButton(
              key: const Key('builtin-config-revert'),
              onPressed: _saving
                  ? null
                  : () {
                      setState(() {
                        _applySnapshot();
                        _generation += 1;
                        _saved = false;
                        _saveError = null;
                      });
                    },
              child: const Text('撤销修改', style: TextStyle(fontSize: 12)),
            ),
            const SizedBox(width: 6),
            ElevatedButton(
              key: const Key('builtin-config-save'),
              onPressed: _saving ? null : () => unawaited(_save()),
              style: ElevatedButton.styleFrom(
                primary: t.primaryFill,
                onPrimary: t.onPrimary,
                elevation: 0,
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500),
              ),
              child: _saving
                  ? const SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(strokeWidth: 1.6),
                    )
                  : const Text('保存'),
            ),
          ],
        ),
      ),
    );
  }
}

/// 同一项下多个**非平台互斥**命名空间的切换器（网页搜索：搜索 API / 抓取 API）。
class _NamespaceSwitcher extends StatelessWidget {
  final List<SettingsNamespace> namespaces;
  final String? selected;
  final ValueChanged<String> onSelected;

  const _NamespaceSwitcher({
    required this.namespaces,
    required this.selected,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        children: [
          for (final ns in namespaces)
            ChoiceChip(
              key: Key('builtin-config-ns-${ns.ns}'),
              // 中文名做主标签，原始 id 留在 tooltip 里方便对照文档。
              label: Tooltip(
                message: ns.ns,
                child: Text(settingsNamespaceLabel(ns.ns), style: const TextStyle(fontSize: 11.5)),
              ),
              selected: ns.ns == selected,
              onSelected: (_) => onSelected(ns.ns),
              selectedColor: t.markdownTag,
              backgroundColor: t.bgLayer2,
              labelStyle: TextStyle(
                fontSize: 11.5,
                color: ns.ns == selected ? t.labelPrimary : t.labelSecondary,
              ),
              side: BorderSide(color: t.borderL4, width: DshTokens.hairline),
              visualDensity: VisualDensity.compact,
            ),
        ],
      ),
    );
  }
}

/// 命名空间 / revision / 密钥状态的一行元信息。
class _MetaRow extends StatelessWidget {
  final SettingsNamespace ns;
  final SettingsField schema;

  const _MetaRow({required this.ns, required this.schema});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final secrets = _secretPaths(schema);
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Wrap(
        spacing: 8,
        runSpacing: 4,
        children: [
          Tooltip(
            message: ns.ns,
            child: _Pill(text: settingsNamespaceLabel(ns.ns), tone: t.labelSecondary),
          ),
          _Pill(text: '修订 ${ns.revision}', tone: t.labelTertiary),
          _Pill(text: '${schema.fields.length} 个字段', tone: t.labelTertiary),
          if (secrets.isNotEmpty) _Pill(text: '密钥 ${secrets.length} 个（只写）', tone: t.stateWarn),
        ],
      ),
    );
  }

  static List<String> _secretPaths(SettingsField parent, [List<String> prefix = const <String>[]]) {
    final out = <String>[];
    for (final field in parent.fields.values) {
      final path = <String>[...prefix, field.name];
      if (field.secret) {
        out.add(path.join('.'));
      } else if (field.isObject) {
        out.addAll(_secretPaths(field, path));
      }
    }
    return out;
  }
}

/// 平台互斥的另一半（`pwsh-sandbox` 之于 Android 上的 `bash-sandbox`）。
class _OtherPlatforms extends StatelessWidget {
  final List<SettingsNamespace> namespaces;

  const _OtherPlatforms({required this.namespaces});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            kTConfigOtherPlatforms,
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: t.labelSecondary),
          ),
          const SizedBox(height: 4),
          Text(
            '这些命名空间由另一个平台的执行器提供，只读展示，改动不会在这里生效。',
            style: TextStyle(fontSize: 11, height: 1.45, color: t.labelTertiary),
          ),
          const SizedBox(height: 8),
          for (final ns in namespaces)
            Container(
              key: Key('builtin-config-other-${ns.ns}'),
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
              decoration: BoxDecoration(
                color: t.bgLayer2,
                borderRadius: BorderRadius.circular(DshTokens.radiusSm),
                border: Border.all(color: t.borderL4, width: DshTokens.hairline),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Tooltip(
                    message: ns.ns,
                    child: Text(
                      settingsNamespaceLabel(ns.ns),
                      style: TextStyle(fontSize: 11.5, color: t.labelSecondary),
                    ),
                  ),
                  const SizedBox(height: 6),
                  if (ns.value == null || ns.value!.isEmpty)
                    Text('未设置（全部使用默认值）', style: TextStyle(fontSize: 11, color: t.labelTertiary))
                  else
                    for (final entry in ns.value!.entries)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          '${entry.key}: ${_renderValue(entry.value)}',
                          style: TextStyle(fontSize: 11, height: 1.4, color: t.labelTertiary),
                        ),
                      ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  static String _renderValue(Object? value) {
    if (value == null) return '（未设置）';
    if (value is String) return value.isEmpty ? '（空）' : value;
    if (value is num || value is bool) return '$value';
    if (value is List) return value.isEmpty ? '（空列表）' : value.map(_renderValue).join('、');
    if (value is Map) {
      return value.isEmpty ? '（空对象）' : value.entries.map((e) => '${e.key}: ${_renderValue(e.value)}').join('；');
    }
    return '$value';
  }
}

class _Pill extends StatelessWidget {
  final String text;
  final Color tone;

  const _Pill({required this.text, required this.tone});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: tone.withOpacity(0.08),
        borderRadius: BorderRadius.circular(DshTokens.radiusXs),
      ),
      child: Text(text, style: TextStyle(fontSize: 10.5, color: tone)),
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
    final t = DshTokens.of(context);
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(
        color: t.bgLayer2,
        borderRadius: BorderRadius.circular(DshTokens.radiusSm),
        border: Border.all(color: tone.withOpacity(0.35), width: DshTokens.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(text, style: TextStyle(fontSize: 11.5, height: 1.5, color: tone)),
          if (action != null)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Align(alignment: Alignment.centerLeft, child: action!),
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
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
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

class _Skeleton extends StatelessWidget {
  final String label;

  const _Skeleton({required this.label});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 18),
      child: Row(
        children: [
          SizedBox(width: 11, height: 11, child: CircularProgressIndicator(strokeWidth: 1.6, color: t.labelTertiary)),
          const SizedBox(width: 8),
          Text(label, style: TextStyle(fontSize: 12, color: t.labelTertiary)),
        ],
      ),
    );
  }
}
