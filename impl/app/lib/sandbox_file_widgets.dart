// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。
/// 沙箱文件的两个可复用零件：[FilePreviewView]（文本 / 图片 / 不支持）与
/// [SandboxFileTree]（工作区懒加载目录树）。
///
/// 为什么单独抽出来：聊天右侧工作台「文件」tab 与侧栏「沙箱文件」管理器都要
/// 渲染同一份预览 —— 两处各写一份必然漂移（一处显示截断提示另一处忘掉）。
/// 这里只做 UI + 调用 [SandboxFsClient]，不做导航、不持有页面级状态。
///
/// 文案对齐上游 `@deepseek-ai/dsh-client-ui-sidebar-files` 的中文词典
/// （`lib/client.js:1834-1853`）：
///
///   * `loading`: 「正在读取…」
///   * `empty`: 「空目录」
///   * `truncated`: 「条目太多，只显示了一部分。」
///   * `reload`: 「重新读取」
///   * `autoRefresh` / `autoRefresh.enable|disable`: 「自动刷新」/「开启自动刷新」/「关闭自动刷新」
///   * `entry.noViewer`: 「没有可以打开此文件的查看器。」
///   * `error.unavailable`: 「读取失败：{message}」
library sandbox_file_widgets;

import 'dart:async';

import 'package:flutter/material.dart';

import 'dsh_icons.dart';
import 'dsh_tokens.dart';
import 'sandbox_fs_client.dart';

/// 把字节数写成可读体积（B / KB / MB / GB，1 KiB 口径）。
///
/// 与 `sandbox_client.dart` 的 `formatIcuBytes` 不同：那个只给「已装多少 MB」的
/// 设置页用，这里要显示单个文件大小（几十字节的文本也要有单位）。
String formatSandboxBytes(int bytes) {
  if (bytes < 0) return '0 B';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
}

/// 属性弹窗里的修改时间：`YYYY-MM-DD HH:mm`（本地时区）。
String formatSandboxTime(int mtimeMs) {
  if (mtimeMs <= 0) return '—';
  final d = DateTime.fromMillisecondsSinceEpoch(mtimeMs);
  String two(int v) => v.toString().padLeft(2, '0');
  return '${d.year}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
}

/// 属性弹窗里的类型文案。符号链接优先（`type` 是它指向的目标类型，
/// 但用户关心的是「这一项本身是不是链接」）。
String sandboxTypeLabel(SandboxFsType type, {bool symlink = false}) {
  if (symlink) return '符号链接';
  switch (type) {
    case SandboxFsType.dir:
      return '目录';
    case SandboxFsType.file:
      return '文件';
    case SandboxFsType.symlink:
      return '符号链接';
    case SandboxFsType.other:
      return '其他';
  }
}

const Set<String> _imageExts = <String>{
  'png', 'jpg', 'jpeg', 'gif', 'webp', 'bmp',
};

const Set<String> _textExts = <String>{
  'txt', 'md', 'markdown', 'json', 'yaml', 'yml', 'xml', 'html', 'htm',
  'css', 'js', 'mjs', 'cjs', 'ts', 'tsx', 'jsx', 'dart', 'py', 'sh', 'log',
  'csv', 'ini', 'conf', 'toml', 'kt', 'java', 'c', 'h', 'cpp', 'go', 'rs',
};

String _extensionOf(String name) {
  final dot = name.lastIndexOf('.');
  if (dot <= 0 || dot == name.length - 1) return '';
  return name.substring(dot + 1).toLowerCase();
}

/// 文件行的图标（按扩展名给文本 / 图片 / 通用文件）。目录用 `DshGlyphs`
/// 的文件夹图形，不走这里。
IconData sandboxFileIconFor(String name) {
  final ext = _extensionOf(name);
  if (_imageExts.contains(ext)) return Icons.image_outlined;
  if (_textExts.contains(ext)) return Icons.description_outlined;
  return Icons.insert_drive_file_outlined;
}

// ── 文件预览 ────────────────────────────────────────────────────────────────

/// 一个文件的只读预览。自己读 [SandboxFsClient.read]，自己处理加载 / 失败 /
/// 重试；调用方只管把它摆进页面（或工作台的预览 tab）。
class FilePreviewView extends StatefulWidget {
  final SandboxFsClient fs;
  final SandboxRoot root;
  final String path;

  const FilePreviewView({
    super.key,
    this.fs = const SandboxFsClient(),
    this.root = SandboxRoot.workspace,
    required this.path,
  });

  @override
  State<FilePreviewView> createState() => _FilePreviewViewState();
}

class _FilePreviewViewState extends State<FilePreviewView> {
  SandboxFilePreview? _preview;
  String? _error;
  bool _loading = true;

  /// 只认最后一次请求的回包（连点重试 / 切文件时旧回包可能后到）。
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant FilePreviewView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path ||
        oldWidget.root != widget.root ||
        !identical(oldWidget.fs, widget.fs)) {
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    final gen = ++_generation;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final preview = await widget.fs.read(widget.root, widget.path);
      if (!mounted || gen != _generation) return;
      setState(() {
        _preview = preview;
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
    if (_loading) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(height: 10),
            Text(
              '正在读取…',
              key: const Key('file-preview-loading'),
              style: TextStyle(fontSize: 12, color: t.labelSecondary),
            ),
          ],
        ),
      );
    }
    final error = _error;
    if (error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '读取失败：$error',
                key: const Key('file-preview-error'),
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12.5, height: 1.5, color: t.stateError),
              ),
              const SizedBox(height: 8),
              TextButton(
                key: const Key('file-preview-retry'),
                onPressed: () => unawaited(_load()),
                child: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }
    final preview = _preview;
    if (preview == null) return const SizedBox.shrink();
    if (preview.isText) return _textView(preview, t);
    if (preview.isImage) return _imageView(preview, t);
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: Text(
          preview.reason.isNotEmpty ? preview.reason : '没有可以打开此文件的查看器。',
          key: const Key('file-preview-unsupported'),
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 12.5, height: 1.5, color: t.labelSecondary),
        ),
      ),
    );
  }

  Widget _textView(SandboxFilePreview preview, DshTokens t) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (preview.truncated)
          Container(
            key: const Key('file-preview-truncated'),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            color: t.bgLayer2,
            child: Text(
              '文件较大，仅显示开头部分。',
              style: TextStyle(fontSize: 11.5, color: t.labelSecondary),
            ),
          ),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 16),
            child: SelectableText(
              preview.text,
              key: const Key('file-preview-text'),
              style: TextStyle(
                fontSize: 12,
                height: 1.5,
                fontFamily: 'monospace',
                color: t.labelPrimary,
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _imageView(SandboxFilePreview preview, DshTokens t) {
    final bytes = preview.imageBytes;
    if (bytes.isEmpty) {
      return Center(
        child: Text(
          '没有可以打开此文件的查看器。',
          key: const Key('file-preview-unsupported'),
          style: TextStyle(fontSize: 12.5, color: t.labelSecondary),
        ),
      );
    }
    return SingleChildScrollView(
      padding: const EdgeInsets.all(12),
      child: Center(
        child: Image.memory(
          bytes,
          key: const Key('file-preview-image'),
          fit: BoxFit.contain,
          errorBuilder: (context, error, stackTrace) => Text(
            '没有可以打开此文件的查看器。',
            key: const Key('file-preview-unsupported'),
            style: TextStyle(fontSize: 12.5, color: t.labelSecondary),
          ),
        ),
      ),
    );
  }
}

// ── 工作区目录树（工作台「文件」tab） ────────────────────────────────────────

/// 工作区根目录的懒加载文件树。
///
/// 只读 [SandboxRoot.workspace]（`filesDir/workspace`），对齐上游
/// `dsh-client-ui-sidebar-files` 的文件浏览：目录展开时才 `list`，结果按目录
/// 缓存；默认每 [refreshInterval]（约 4s）静默刷新已展开目录。
///
/// 不在这里做文件内容渲染 —— 点文件只回调 [onOpenFile]，由调用方决定开哪个
/// 预览 tab（工作台）或推哪个页面。
class SandboxFileTree extends StatefulWidget {
  final SandboxFsClient fs;
  final SandboxRoot root;
  final ValueChanged<SandboxFsEntry> onOpenFile;

  /// 自动刷新间隔（上游是固定节奏；这里给测试一个可缩短的口子）。
  final Duration refreshInterval;

  /// 这一棵树当前是否可见（例如工作台切到「终端」tab 时为 false）。
  ///
  /// `false` 时不启动/暂停自动刷新定时器；回到 `true` 时恢复并立即静默刷新
  /// 一次。默认 `true`，单独使用（沙箱文件页）时行为不变。
  final bool active;

  const SandboxFileTree({
    super.key,
    this.fs = const SandboxFsClient(),
    this.root = SandboxRoot.workspace,
    required this.onOpenFile,
    this.refreshInterval = const Duration(seconds: 4),
    this.active = true,
  });

  @override
  State<SandboxFileTree> createState() => _SandboxFileTreeState();
}

class _SandboxFileTreeState extends State<SandboxFileTree>
    with WidgetsBindingObserver {
  /// 已读到的目录列表，键是目录的虚拟路径（`/` 是根）。
  final Map<String, SandboxListing> _listings = <String, SandboxListing>{};

  /// 每个目录最近一次的读取失败原因（成功后清掉）。
  final Map<String, String> _errors = <String, String>{};

  /// 每个目录的请求代次：只认最后一次回包，避免旧回包覆盖新状态。
  final Map<String, int> _generations = <String, int>{};

  final Set<String> _expanded = <String>{};
  final Set<String> _loading = <String>{};

  /// 根目录名（`fs.stat(root, '/')` 的 name）；读不到就退回「工作区」。
  String _rootName = '';

  bool _autoRefresh = true;
  Timer? _timer;

  /// App 是否在前台（生命周期非 resumed 时暂停轮询，回到前台再恢复）。
  bool _appInForeground = true;

  bool get _shouldPoll =>
      widget.active && _appInForeground && _autoRefresh && mounted;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _appInForeground =
        lifecycle == null || lifecycle == AppLifecycleState.resumed;
    unawaited(_loadRootName());
    unawaited(_loadDir('/'));
    _startTimer();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final resumed = state == AppLifecycleState.resumed;
    if (resumed == _appInForeground) return;
    _appInForeground = resumed;
    if (_appInForeground) {
      _startTimer();
      if (_shouldPoll) _scheduleRefresh();
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  @override
  void didUpdateWidget(covariant SandboxFileTree oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.root != widget.root || !identical(oldWidget.fs, widget.fs)) {
      _listings.clear();
      _errors.clear();
      _generations.clear();
      _expanded.clear();
      _loading.clear();
      _rootName = '';
      unawaited(_loadRootName());
      unawaited(_loadDir('/'));
    }
    if (oldWidget.refreshInterval != widget.refreshInterval) _startTimer();
    if (oldWidget.active != widget.active) {
      if (widget.active) {
        _startTimer();
        // 回到可见时先把可能会话期间过期的列表静默刷新一次。
        if (_shouldPoll) _scheduleRefresh();
      } else {
        _timer?.cancel();
        _timer = null;
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _timer = null;
    super.dispose();
  }

  void _startTimer() {
    _timer?.cancel();
    _timer = null;
    if (!_shouldPoll) return;
    _timer = Timer.periodic(widget.refreshInterval, (_) => _refreshExpanded());
  }

  /// 下一帧再静默刷新：`didUpdateWidget` / 生命周期回调里不能直接 setState。
  void _scheduleRefresh() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _shouldPoll) _refreshExpanded();
    });
  }

  /// 静默刷新根与所有已展开的目录（用户点「重新读取」也走这里）。
  void _refreshExpanded() {
    if (!mounted) return;
    unawaited(_loadDir('/', silent: _listings.containsKey('/')));
    for (final path in _expanded.toList()) {
      unawaited(_loadDir(path, silent: _listings.containsKey(path)));
    }
  }

  Future<void> _loadRootName() async {
    try {
      final stat = await widget.fs.stat(widget.root, '/');
      if (!mounted) return;
      if (stat.name.isNotEmpty) setState(() => _rootName = stat.name);
    } on SandboxFsException {
      // 根的名字只用在标题上：读不到就退回 root.label（「工作区」），不打扰用户。
    }
  }

  Future<void> _loadDir(String path, {bool silent = false}) async {
    final gen = (_generations[path] ?? 0) + 1;
    _generations[path] = gen;
    if (!silent) {
      setState(() {
        _loading.add(path);
        _errors.remove(path);
      });
    }
    try {
      final listing = await widget.fs.list(widget.root, path);
      if (!mounted || _generations[path] != gen) return;
      setState(() {
        _loading.remove(path);
        _errors.remove(path);
        _listings[path] = listing;
      });
    } on SandboxFsException catch (e) {
      if (!mounted || _generations[path] != gen) return;
      // 自动刷新失败时，若已经有上一次的列表就保留它（临时抖动不该把树清空）。
      if (silent && _listings.containsKey(path)) return;
      setState(() {
        _loading.remove(path);
        _errors[path] = e.message;
      });
    }
  }

  void _toggleDir(SandboxFsEntry entry) {
    final path = entry.path;
    if (_expanded.contains(path)) {
      setState(() => _expanded.remove(path));
      return;
    }
    setState(() => _expanded.add(path));
    // 懒加载：第一次展开（或上次读取失败）才真的发请求；缓存过的直接显示。
    if (!_listings.containsKey(path) || _errors.containsKey(path)) {
      unawaited(_loadDir(path));
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final rootListing = _listings['/'];
    final rootError = _errors['/'];
    final rootLoading = _loading.contains('/');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _header(t),
        Expanded(child: _body(t, rootListing, rootError, rootLoading)),
      ],
    );
  }

  Widget _header(DshTokens t) {
    final name = _rootName.isEmpty ? widget.root.label : _rootName;
    return Container(
      height: 40,
      padding: const EdgeInsets.only(left: 12, right: 4),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: t.borderL1, width: DshTokens.hairline),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              name,
              key: const Key('workspace-files-root-name'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
                color: t.labelPrimary,
              ),
            ),
          ),
          Tooltip(
            message: _autoRefresh ? '关闭自动刷新' : '开启自动刷新',
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '自动刷新',
                  style: TextStyle(fontSize: 11.5, color: t.labelSecondary),
                ),
                SizedBox(
                  height: 22,
                  child: FittedBox(
                    fit: BoxFit.contain,
                    child: Switch(
                      key: const Key('workspace-files-autorefresh'),
                      value: _autoRefresh,
                      onChanged: (v) {
                        setState(() => _autoRefresh = v);
                        _startTimer();
                      },
                    ),
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            key: const Key('workspace-files-refresh'),
            iconSize: 16,
            tooltip: '重新读取',
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
            onPressed: () {
              if (_listings.containsKey('/')) {
                _refreshExpanded();
              } else {
                unawaited(_loadDir('/'));
              }
            },
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
    );
  }

  Widget _body(
    DshTokens t,
    SandboxListing? listing,
    String? error,
    bool loading,
  ) {
    if (error != null && listing == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '读取失败：$error',
                key: const Key('workspace-files-error'),
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, height: 1.5, color: t.stateError),
              ),
              const SizedBox(height: 6),
              TextButton(
                key: const Key('workspace-files-retry'),
                onPressed: () => unawaited(_loadDir('/')),
                child: const Text('重新读取'),
              ),
            ],
          ),
        ),
      );
    }
    if (listing == null) {
      return Center(
        child: Text(
          '正在读取…',
          key: const Key('workspace-files-loading'),
          style: TextStyle(fontSize: 12, color: t.labelSecondary),
        ),
      );
    }
    return ListView(
      padding: const EdgeInsets.symmetric(vertical: 4),
      children: [
        if (loading) const LinearProgressIndicator(minHeight: 2),
        if (error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '读取失败：$error',
                    key: const Key('workspace-files-error'),
                    style: TextStyle(fontSize: 11.5, color: t.stateError),
                  ),
                ),
                TextButton(
                  key: const Key('workspace-files-retry'),
                  onPressed: () => unawaited(_loadDir('/')),
                  child: const Text('重新读取'),
                ),
              ],
            ),
          ),
        if (listing.truncated)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
            child: Text(
              '条目太多，只显示了一部分。',
              key: const Key('workspace-files-truncated'),
              style: TextStyle(fontSize: 11.5, color: t.labelTertiary),
            ),
          ),
        if (listing.entries.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Center(
              child: Text(
                '空目录',
                key: const Key('workspace-files-empty'),
                style: TextStyle(fontSize: 12, color: t.labelTertiary),
              ),
            ),
          )
        else
          for (final entry in listing.entries) _entryTile(entry, t, depth: 0),
      ],
    );
  }

  Widget _entryTile(SandboxFsEntry entry, DshTokens t, {required int depth}) {
    final isDir = entry.isDir;
    final expanded = isDir && _expanded.contains(entry.path);
    final children = <Widget>[];
    if (isDir && expanded) {
      final listing = _listings[entry.path];
      final err = _errors[entry.path];
      if (err != null && listing == null) {
        children.add(_dirMessage(
          '读取失败：$err',
          key: Key('workspace-files-error-${entry.path}'),
          action: TextButton(
            key: Key('workspace-files-retry-${entry.path}'),
            onPressed: () => unawaited(_loadDir(entry.path)),
            child: const Text('重新读取'),
          ),
        ));
      } else if (listing == null) {
        children.add(_dirMessage(
          '正在读取…',
          key: Key('workspace-files-loading-${entry.path}'),
        ));
      } else {
        if (listing.truncated) {
          children.add(_dirMessage('条目太多，只显示了一部分。'));
        }
        if (listing.entries.isEmpty) {
          children.add(_dirMessage(
            '空目录',
            key: Key('workspace-files-empty-${entry.path}'),
          ));
        } else {
          for (final child in listing.entries) {
            children.add(_entryTile(child, t, depth: depth + 1));
          }
        }
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          key: Key('workspace-files-entry-${entry.path}'),
          onTap: () => isDir ? _toggleDir(entry) : widget.onOpenFile(entry),
          child: Padding(
            padding: EdgeInsets.fromLTRB(8.0 + depth * 12, 6, 8, 6),
            child: Row(
              children: [
                SizedBox(
                  width: 16,
                  child: isDir
                      ? Icon(
                          expanded ? Icons.expand_more : Icons.chevron_right,
                          size: 14,
                          color: t.labelTertiary,
                        )
                      : null,
                ),
                isDir
                    ? DshIcon(
                        expanded ? DshGlyphs.folderOpen : DshGlyphs.folderClose,
                        size: 15,
                        color: t.labelSecondary,
                      )
                    : Icon(
                        sandboxFileIconFor(entry.name),
                        size: 15,
                        color: t.labelSecondary,
                      ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    entry.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12.5, color: t.labelPrimary),
                  ),
                ),
                if (!isDir)
                  Text(
                    formatSandboxBytes(entry.size),
                    style: TextStyle(fontSize: 10.5, color: t.labelTertiary),
                  ),
              ],
            ),
          ),
        ),
        ...children,
      ],
    );
  }

  Widget _dirMessage(String text, {Key? key, Widget? action}) {
    final t = DshTokens.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(36, 2, 8, 4),
      child: Row(
        children: [
          Expanded(
            child: Text(
              text,
              key: key,
              style: TextStyle(fontSize: 11.5, color: t.labelTertiary),
            ),
          ),
          if (action != null) action,
        ],
      ),
    );
  }
}
