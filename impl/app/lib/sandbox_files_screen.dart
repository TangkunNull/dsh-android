// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。
/// 「沙箱文件」管理器（侧栏入口；宽屏主区域 / 窄屏压栈页）。
///
/// 零 WebView 的原生页面，M1 范围：浏览三个根（工作区 / 沙箱系统 / 手机存储）、
/// 进目录 / 返回上级、只读预览（复用 [FilePreviewView]）、新建文件夹、重命名、
/// 删除（二次确认）、属性（`fs.stat`）、本地排序。
///
/// 刻意**不做**多选 / 复制 / 移动 / 导入导出：那些是文件管理器的第二层能力，
/// 这一轮先把「看得见、读得到、建得了、删得掉」做扎实。
///
/// 所有通道调用都走 [SandboxFsClient]（`ai.dsh/host` 的 `sandboxFs*`）；失败是
/// 中文可读原因（[SandboxFsException.message]），直接显示在错误态 / SnackBar 里，
/// 不翻译成「操作失败」。手机存储没有全盘权限时 `list` 会抛中文错误 —— 那就是
/// 错误态 + 重试，不是白屏。
library sandbox_files_screen;

import 'dart:async';

import 'package:flutter/material.dart';

import 'dsh_icons.dart';
import 'dsh_tokens.dart';
import 'sandbox_file_widgets.dart';
import 'sandbox_fs_client.dart';

/// 页面标题（与侧栏入口同名）。
const String kSandboxFilesTitle = '沙箱文件';

/// 列表排序口径。目录始终在前（与上游文件树一致），这里只排同类型内部。
enum _SortBy { name, size, mtime }

class SandboxFilesScreen extends StatefulWidget {
  final SandboxFsClient fs;

  /// 左上角给不给返回箭头（同 `SchedulesPage.showBack`）。
  ///
  /// 宽屏主区域里的这一页**不是**一个路由：没有栈可退，`Navigator.pop()` 会把
  /// 整个主界面弹掉，所以主壳传 false；窄屏压栈进来时用默认的 true。
  final bool showBack;

  /// 首次打开落在哪个根。默认工作区（与聊天工作台「文件」tab 同一个根）。
  final SandboxRoot initialRoot;

  const SandboxFilesScreen({
    super.key,
    this.fs = const SandboxFsClient(),
    this.showBack = true,
    this.initialRoot = SandboxRoot.workspace,
  });

  @override
  State<SandboxFilesScreen> createState() => _SandboxFilesScreenState();
}

class _SandboxFilesScreenState extends State<SandboxFilesScreen> {
  late SandboxRoot _root = widget.initialRoot;

  /// 当前虚拟路径（根内绝对路径，`/` 是根）。
  String _path = '/';

  List<SandboxFsEntry> _entries = const <SandboxFsEntry>[];
  bool _truncated = false;
  bool _loading = false;
  String? _error;
  _SortBy _sort = _SortBy.name;

  /// 只认最后一次请求的回包：连点刷新 / 快速切目录时先发的那次可能后到。
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    // 让在途回包在 mounted 检查处直接丢掉（_generation 不再变化也无妨）。
    _generation++;
    super.dispose();
  }

  /// 读当前目录。
  ///
  /// [recover] 为 true 时（破坏性操作之后的刷新）如果当前目录已经读不到，
  /// 一路退回可读的上级直到根 —— 例如在目录里删掉它之后，不应该停在
  /// 「读取失败：目录不存在」上。
  Future<void> _load({bool recover = false}) async {
    final gen = ++_generation;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final listing = await widget.fs.list(_root, _path);
      if (!mounted || gen != _generation) return;
      setState(() {
        _entries = listing.entries;
        _truncated = listing.truncated;
        _loading = false;
      });
    } on SandboxFsException catch (e) {
      if (!mounted || gen != _generation) return;
      final parent = recover ? _parentOf(_path) : null;
      if (parent != null) {
        _path = parent;
        _entries = const <SandboxFsEntry>[];
        return _load(recover: true);
      }
      setState(() {
        _error = e.message;
        _loading = false;
      });
    }
  }

  /// 上级路径；已经在根时返回 null（「返回上级」按钮据此禁用）。
  String? _parentOf(String path) {
    if (path == '/' || path.isEmpty) return null;
    final trimmed = path.endsWith('/') ? path.substring(0, path.length - 1) : path;
    if (trimmed.isEmpty || trimmed == '/') return null;
    final idx = trimmed.lastIndexOf('/');
    if (idx <= 0) return '/';
    return trimmed.substring(0, idx);
  }

  void _selectRoot(SandboxRoot root) {
    if (root == _root) return;
    setState(() {
      _root = root;
      _path = '/';
      _entries = const <SandboxFsEntry>[];
      _truncated = false;
      _error = null;
    });
    unawaited(_load());
  }

  void _goUp() {
    final parent = _parentOf(_path);
    if (parent == null) return;
    setState(() {
      _path = parent;
      _entries = const <SandboxFsEntry>[];
      _truncated = false;
      _error = null;
    });
    unawaited(_load());
  }

  void _enterDir(SandboxFsEntry entry) {
    setState(() {
      _path = entry.path;
      _entries = const <SandboxFsEntry>[];
      _truncated = false;
      _error = null;
    });
    unawaited(_load());
  }

  List<SandboxFsEntry> _sorted(List<SandboxFsEntry> entries) {
    final list = List<SandboxFsEntry>.of(entries);
    int compare(SandboxFsEntry a, SandboxFsEntry b) {
      if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
      switch (_sort) {
        case _SortBy.name:
          return a.name.toLowerCase().compareTo(b.name.toLowerCase());
        case _SortBy.size:
          return b.size.compareTo(a.size);
        case _SortBy.mtime:
          return b.mtimeMs.compareTo(a.mtimeMs);
      }
    }

    list.sort(compare);
    return list;
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text, style: const TextStyle(fontSize: 13))),
    );
  }

  // ── 操作（新建 / 重命名 / 删除 / 属性 / 预览） ────────────────────────────

  Future<void> _openMkdirDialog() async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => const _NameDialog(
        dialogKey: Key('sandbox-files-mkdir-dialog'),
        title: '新建文件夹',
        confirmLabel: '创建',
        hint: '文件夹名称',
      ),
    );
    if (name == null || name.isEmpty || !mounted) return;
    try {
      await widget.fs.mkdir(_root, _path, name);
      if (!mounted) return;
      await _load(recover: true);
    } on SandboxFsException catch (e) {
      if (!mounted) return;
      _toast(e.message);
    }
  }

  Future<void> _openRenameDialog(SandboxFsEntry entry) async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _NameDialog(
        dialogKey: const Key('sandbox-files-rename-dialog'),
        title: '重命名',
        confirmLabel: '确定',
        initialValue: entry.name,
        hint: '新名称',
      ),
    );
    if (name == null || name.isEmpty || name == entry.name || !mounted) return;
    try {
      await widget.fs.rename(_root, entry.path, name);
      if (!mounted) return;
      await _load(recover: true);
    } on SandboxFsException catch (e) {
      if (!mounted) return;
      _toast(e.message);
    }
  }

  Future<void> _openDeleteDialog(SandboxFsEntry entry) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('sandbox-files-delete-dialog'),
        title: Text(
          '删除「${entry.name}」？',
          style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600),
        ),
        content: const Text(
          '目录会连同里面的内容一起删除，且无法恢复。',
          style: TextStyle(fontSize: 13, height: 1.5),
        ),
        actions: [
          TextButton(
            key: const Key('sandbox-files-delete-cancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            key: const Key('sandbox-files-delete-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await widget.fs.delete(_root, entry.path);
      if (!mounted) return;
      await _load(recover: true);
    } on SandboxFsException catch (e) {
      if (!mounted) return;
      _toast(e.message);
    }
  }

  Future<void> _openProperties(SandboxFsEntry entry) async {
    await showDialog<void>(
      context: context,
      builder: (_) => _PropertiesDialog(
        fs: widget.fs,
        root: _root,
        path: entry.path,
      ),
    );
  }

  void _openPreview(SandboxFsEntry entry) {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => _PreviewPage(
        fs: widget.fs,
        root: _root,
        path: entry.path,
        name: entry.name,
      ),
    ));
  }

  // ── 构建 ────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Scaffold(
      backgroundColor: t.bgBase,
      appBar: AppBar(
        automaticallyImplyLeading: widget.showBack,
        leading: widget.showBack
            ? IconButton(
                key: const Key('sandbox-files-back'),
                icon: const Icon(Icons.arrow_back, size: 18),
                tooltip: '返回',
                onPressed: () => Navigator.of(context).pop(),
              )
            : null,
        title: Text(
          kSandboxFilesTitle,
          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500, color: t.labelPrimary),
        ),
      ),
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _rootBar(t),
            _pathBar(t),
            Expanded(child: _listArea(t)),
          ],
        ),
      ),
    );
  }

  /// 根切换：三个根一段（`工作区` / `沙箱系统` / `手机存储`）。
  Widget _rootBar(DshTokens t) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      child: Row(
        children: [
          for (final root in SandboxRoot.values)
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                child: Material(
                  color: root == _root ? t.navActive : Colors.transparent,
                  borderRadius: BorderRadius.circular(DshTokens.radiusSm),
                  child: InkWell(
                    key: Key('sandbox-files-root-${root.key}'),
                    borderRadius: BorderRadius.circular(DshTokens.radiusSm),
                    onTap: () => _selectRoot(root),
                    child: Container(
                      height: 32,
                      alignment: Alignment.center,
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: Text(
                        root.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: root == _root ? FontWeight.w500 : FontWeight.w400,
                          color: root == _root ? t.labelPrimary : t.labelSecondary,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 路径栏：返回上级 / 当前路径 / 刷新 / 新建文件夹 / 排序。
  Widget _pathBar(DshTokens t) {
    final canUp = _parentOf(_path) != null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 4, 2, 2),
      child: Row(
        children: [
          IconButton(
            key: const Key('sandbox-files-up'),
            icon: const Icon(Icons.arrow_upward, size: 18),
            tooltip: '返回上级',
            onPressed: canUp ? _goUp : null,
          ),
          Expanded(
            child: Text(
              _path,
              key: const Key('sandbox-files-path'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontFamily: 'monospace',
                color: t.labelSecondary,
              ),
            ),
          ),
          IconButton(
            key: const Key('sandbox-files-refresh'),
            icon: const Icon(Icons.refresh, size: 18),
            tooltip: '刷新',
            onPressed: _loading ? null : () => unawaited(_load()),
          ),
          IconButton(
            key: const Key('sandbox-files-mkdir'),
            icon: const Icon(Icons.create_new_folder_outlined, size: 18),
            tooltip: '新建文件夹',
            onPressed: _openMkdirDialog,
          ),
          PopupMenuButton<_SortBy>(
            key: const Key('sandbox-files-sort'),
            tooltip: '排序',
            icon: const Icon(Icons.sort, size: 18),
            onSelected: (value) => setState(() => _sort = value),
            itemBuilder: (context) => <PopupMenuEntry<_SortBy>>[
              const PopupMenuItem<_SortBy>(
                key: Key('sandbox-files-sort-name'),
                value: _SortBy.name,
                child: Text('名称'),
              ),
              const PopupMenuItem<_SortBy>(
                key: Key('sandbox-files-sort-size'),
                value: _SortBy.size,
                child: Text('大小'),
              ),
              const PopupMenuItem<_SortBy>(
                key: Key('sandbox-files-sort-mtime'),
                value: _SortBy.mtime,
                child: Text('修改时间'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _listArea(DshTokens t) {
    final error = _error;
    if (error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '读取失败：$error',
                key: const Key('sandbox-files-error'),
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, height: 1.5, color: t.stateError),
              ),
              const SizedBox(height: 8),
              TextButton(
                key: const Key('sandbox-files-retry'),
                onPressed: () => unawaited(_load()),
                child: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }
    if (_loading && _entries.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(height: 10),
            Text(
              '正在读取…',
              key: const Key('sandbox-files-loading'),
              style: TextStyle(fontSize: 12, color: t.labelSecondary),
            ),
          ],
        ),
      );
    }
    final entries = _sorted(_entries);
    return ListView(
      key: const Key('sandbox-files-list'),
      padding: const EdgeInsets.only(bottom: 24),
      children: [
        if (_loading) const LinearProgressIndicator(minHeight: 2),
        if (_truncated)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 6, 14, 6),
            child: Text(
              '条目太多，只显示了一部分。',
              key: const Key('sandbox-files-truncated'),
              style: TextStyle(fontSize: 11.5, color: t.labelTertiary),
            ),
          ),
        if (entries.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 32),
            child: Center(
              child: Text(
                '空目录',
                key: const Key('sandbox-files-empty'),
                style: TextStyle(fontSize: 13, color: t.labelTertiary),
              ),
            ),
          )
        else
          for (final entry in entries) _entryRow(entry, t),
      ],
    );
  }

  Widget _entryRow(SandboxFsEntry entry, DshTokens t) {
    final isDir = entry.isDir;
    return InkWell(
      key: Key('sandbox-files-entry-${entry.name}'),
      onTap: () => isDir ? _enterDir(entry) : _openPreview(entry),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 9, 4, 9),
        child: Row(
          children: [
            isDir
                ? DshIcon(DshGlyphs.folderOpen, size: 18, color: t.labelSecondary)
                : Icon(sandboxFileIconFor(entry.name), size: 18, color: t.labelSecondary),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    entry.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13.5, color: t.labelPrimary),
                  ),
                  if (!isDir)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        formatSandboxBytes(entry.size),
                        style: TextStyle(fontSize: 11.5, color: t.labelTertiary),
                      ),
                    ),
                ],
              ),
            ),
            PopupMenuButton<String>(
              key: Key('sandbox-files-menu-${entry.name}'),
              tooltip: '',
              icon: Icon(Icons.more_vert, size: 18, color: t.labelTertiary),
              onSelected: (value) {
                if (value == 'properties') {
                  unawaited(_openProperties(entry));
                } else if (value == 'rename') {
                  unawaited(_openRenameDialog(entry));
                } else if (value == 'delete') {
                  unawaited(_openDeleteDialog(entry));
                }
              },
              itemBuilder: (context) => <PopupMenuEntry<String>>[
                PopupMenuItem<String>(
                  key: Key('sandbox-files-menu-${entry.name}-properties'),
                  value: 'properties',
                  child: const Text('属性'),
                ),
                PopupMenuItem<String>(
                  key: Key('sandbox-files-menu-${entry.name}-rename'),
                  value: 'rename',
                  child: const Text('重命名'),
                ),
                PopupMenuItem<String>(
                  key: Key('sandbox-files-menu-${entry.name}-delete'),
                  value: 'delete',
                  child: const Text('删除'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 「新建文件夹 / 重命名」共用的输入弹窗。自己持有 controller 并在 dispose 里
/// 释放 —— 由调用方 `showDialog` 之后立刻 dispose 会在退场动画里用到已释放对象。
class _NameDialog extends StatefulWidget {
  final Key dialogKey;
  final String title;
  final String confirmLabel;
  final String initialValue;
  final String hint;

  const _NameDialog({
    required this.dialogKey,
    required this.title,
    required this.confirmLabel,
    this.initialValue = '',
    this.hint = '',
  });

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final TextEditingController _controller =
      TextEditingController(text: widget.initialValue);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      key: widget.dialogKey,
      title: Text(
        widget.title,
        style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600),
      ),
      content: TextField(
        key: const Key('sandbox-files-name-input'),
        controller: _controller,
        autofocus: true,
        decoration: InputDecoration(hintText: widget.hint),
        onSubmitted: (value) => Navigator.of(context).pop(value.trim()),
      ),
      actions: [
        TextButton(
          key: const Key('sandbox-files-dialog-cancel'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        TextButton(
          key: const Key('sandbox-files-dialog-confirm'),
          onPressed: () => Navigator.of(context).pop(_controller.text.trim()),
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}

/// 属性弹窗：读 `fs.stat`，展示名称 / 路径 / 类型 / 大小 / 修改时间 / 符号链接目标。
/// 加载与失败都在弹窗内轻量处理（失败给原因 + 重试，不弹 SnackBar 让弹窗和
/// 提示条叠在一起）。
class _PropertiesDialog extends StatefulWidget {
  final SandboxFsClient fs;
  final SandboxRoot root;
  final String path;

  const _PropertiesDialog({
    required this.fs,
    required this.root,
    required this.path,
  });

  @override
  State<_PropertiesDialog> createState() => _PropertiesDialogState();
}

class _PropertiesDialogState extends State<_PropertiesDialog> {
  SandboxFsStat? _stat;
  String? _error;
  bool _loading = true;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _generation++;
    super.dispose();
  }

  Future<void> _load() async {
    final gen = ++_generation;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final stat = await widget.fs.stat(widget.root, widget.path);
      if (!mounted || gen != _generation) return;
      setState(() {
        _stat = stat;
        _loading = false;
      });
    } on SandboxFsException catch (e) {
      if (!mounted || gen != _generation) return;
      setState(() {
        _error = e.message;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return AlertDialog(
      key: const Key('sandbox-files-properties-dialog'),
      title: const Text('属性', style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600)),
      content: SizedBox(
        width: 320,
        child: _content(t),
      ),
      actions: [
        TextButton(
          key: const Key('sandbox-files-properties-close'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }

  Widget _content(DshTokens t) {
    if (_loading) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Text(
          '正在读取…',
          key: const Key('sandbox-files-properties-loading'),
          style: TextStyle(fontSize: 12.5, color: t.labelSecondary),
        ),
      );
    }
    final error = _error;
    if (error != null) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '读取失败：$error',
            key: const Key('sandbox-files-properties-error'),
            style: TextStyle(fontSize: 12.5, height: 1.5, color: t.stateError),
          ),
          const SizedBox(height: 6),
          TextButton(
            key: const Key('sandbox-files-properties-retry'),
            onPressed: () => unawaited(_load()),
            child: const Text('重试'),
          ),
        ],
      );
    }
    final stat = _stat;
    if (stat == null) return const SizedBox.shrink();
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _row(t, '名称', stat.name),
          _row(t, '路径', stat.path),
          _row(t, '类型', sandboxTypeLabel(stat.type, symlink: stat.symlink)),
          _row(t, '大小', formatSandboxBytes(stat.size)),
          _row(t, '修改时间', formatSandboxTime(stat.mtimeMs)),
          if (stat.linkTarget != null) _row(t, '符号链接目标', stat.linkTarget!),
        ],
      ),
    );
  }

  Widget _row(DshTokens t, String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 82,
            child: Text(label, style: TextStyle(fontSize: 12, color: t.labelSecondary)),
          ),
          Expanded(
            child: Text(
              value,
              style: TextStyle(fontSize: 12, fontFamily: 'monospace', color: t.labelPrimary),
            ),
          ),
        ],
      ),
    );
  }
}

/// 文件预览整页（管理器里点文件推入）。渲染复用 [FilePreviewView]，与聊天
/// 工作台「文件」tab 的预览完全同源。
class _PreviewPage extends StatelessWidget {
  final SandboxFsClient fs;
  final SandboxRoot root;
  final String path;
  final String name;

  const _PreviewPage({
    required this.fs,
    required this.root,
    required this.path,
    required this.name,
  });

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Scaffold(
      key: const Key('sandbox-files-preview-page'),
      backgroundColor: t.bgBase,
      appBar: AppBar(
        leading: IconButton(
          key: const Key('sandbox-files-preview-back'),
          icon: const Icon(Icons.arrow_back, size: 18),
          tooltip: '返回',
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: Text(
          name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500, color: t.labelPrimary),
        ),
      ),
      body: SafeArea(
        child: FilePreviewView(fs: fs, root: root, path: path),
      ),
    );
  }
}
