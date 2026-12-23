/// 「沙箱文件」管理器（侧栏入口）：根切换 / 目录导航 / 预览 / 新建 / 重命名 /
/// 删除 / 属性 / 错误重试。
///
/// 全部用假 [SandboxFsClient]：断言的是「点了什么、发了哪个通道方法、界面变成
/// 什么样」，不依赖真机上的 sandboxFs 通道。
library sandbox_files_screen_test;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dsh_native/sandbox_files_screen.dart';
import 'package:dsh_native/sandbox_fs_client.dart';

/// 内存里的假文件系统。
class _FakeFs extends SandboxFsClient {
  _FakeFs();

  /// 键是 `根:路径`。
  final Map<String, List<SandboxFsEntry>> dirs = <String, List<SandboxFsEntry>>{};
  final Map<String, SandboxFilePreview> files = <String, SandboxFilePreview>{};

  /// 下一次读该目录抛的错误（一次性）。
  final Map<String, String> listErrors = <String, String>{};

  String? deleteError;
  String? renameError;
  String? mkdirError;

  final List<String> calls = <String>[];

  @override
  Future<SandboxListing> list(SandboxRoot root, String path) async {
    final key = '${root.key}:$path';
    calls.add('list:$key');
    final err = listErrors.remove(key);
    if (err != null) throw SandboxFsException(err);
    return SandboxListing(
      path: path,
      entries: dirs[key] ?? const <SandboxFsEntry>[],
    );
  }

  @override
  Future<SandboxFilePreview> read(SandboxRoot root, String path) async {
    calls.add('read:${root.key}:$path');
    final preview = files[path];
    if (preview == null) throw const SandboxFsException('文件不存在');
    return preview;
  }

  @override
  Future<SandboxFsStat> stat(SandboxRoot root, String path) async {
    calls.add('stat:${root.key}:$path');
    return SandboxFsStat(
      name: path.split('/').last,
      path: path,
      type: SandboxFsType.file,
      size: 42,
      mtimeMs: DateTime(2026, 4, 25, 12, 30).millisecondsSinceEpoch,
    );
  }

  @override
  Future<String> mkdir(SandboxRoot root, String parentPath, String name) async {
    calls.add('mkdir:${root.key}:$parentPath:$name');
    final err = mkdirError;
    if (err != null) throw SandboxFsException(err);
    final path = parentPath == '/' ? '/$name' : '$parentPath/$name';
    final key = '${root.key}:$parentPath';
    dirs[key] = <SandboxFsEntry>[
      ...(dirs[key] ?? const <SandboxFsEntry>[]),
      SandboxFsEntry(name: name, path: path, type: SandboxFsType.dir),
    ];
    return path;
  }

  @override
  Future<String> rename(SandboxRoot root, String path, String newName) async {
    calls.add('rename:${root.key}:$path:$newName');
    final err = renameError;
    if (err != null) throw SandboxFsException(err);
    final idx = path.lastIndexOf('/');
    final parent = idx <= 0 ? '/' : path.substring(0, idx);
    final key = '${root.key}:$parent';
    final newPath = parent == '/' ? '/$newName' : '$parent/$newName';
    dirs[key] = <SandboxFsEntry>[
      for (final e in dirs[key] ?? const <SandboxFsEntry>[])
        if (e.path == path)
          SandboxFsEntry(name: newName, path: newPath, type: e.type, size: e.size)
        else
          e,
    ];
    return newPath;
  }

  @override
  Future<void> delete(SandboxRoot root, String path) async {
    calls.add('delete:${root.key}:$path');
    final err = deleteError;
    if (err != null) throw SandboxFsException(err);
    final idx = path.lastIndexOf('/');
    final parent = idx <= 0 ? '/' : path.substring(0, idx);
    final key = '${root.key}:$parent';
    dirs[key] = <SandboxFsEntry>[
      for (final e in dirs[key] ?? const <SandboxFsEntry>[])
        if (e.path != path) e,
    ];
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpScreen(
    WidgetTester tester,
    _FakeFs fs, {
    SandboxRoot initialRoot = SandboxRoot.workspace,
  }) async {
    await tester.binding.setSurfaceSize(const Size(420, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      home: SandboxFilesScreen(fs: fs, initialRoot: initialRoot),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('标题、三个根与路径栏都在；根切换重置到 / 并重新加载', (tester) async {
    final fs = _FakeFs();
    fs.dirs['workspace:/'] = const <SandboxFsEntry>[
      SandboxFsEntry(name: 'ws.txt', path: '/ws.txt', type: SandboxFsType.file, size: 5),
    ];
    fs.dirs['sandbox:/'] = const <SandboxFsEntry>[
      SandboxFsEntry(name: 'etc', path: '/etc', type: SandboxFsType.dir),
    ];
    await pumpScreen(tester, fs);

    expect(find.text(kSandboxFilesTitle), findsOneWidget);
    for (final root in SandboxRoot.values) {
      expect(find.byKey(Key('sandbox-files-root-${root.key}')), findsOneWidget);
    }
    expect(find.text('ws.txt'), findsOneWidget);
    expect(find.byKey(const Key('sandbox-files-up')), findsOneWidget);
    expect(find.byKey(const Key('sandbox-files-refresh')), findsOneWidget);
    expect(find.byKey(const Key('sandbox-files-mkdir')), findsOneWidget);
    expect(find.byKey(const Key('sandbox-files-sort')), findsOneWidget);

    await tester.tap(find.byKey(const Key('sandbox-files-root-sandbox')));
    await tester.pumpAndSettle();

    expect(fs.calls, contains('list:sandbox:/'));
    expect(find.text('etc'), findsOneWidget);
    expect(find.text('ws.txt'), findsNothing);
    expect(tester.widget<Text>(find.byKey(const Key('sandbox-files-path'))).data, '/');
  });

  testWidgets('进入目录 / 返回上级：根上「返回上级」禁用', (tester) async {
    final fs = _FakeFs();
    fs.dirs['workspace:/'] = const <SandboxFsEntry>[
      SandboxFsEntry(name: 'docs', path: '/docs', type: SandboxFsType.dir),
    ];
    fs.dirs['workspace:/docs'] = const <SandboxFsEntry>[
      SandboxFsEntry(name: 'readme.md', path: '/docs/readme.md', type: SandboxFsType.file, size: 12),
    ];
    await pumpScreen(tester, fs);

    expect(
      tester.widget<IconButton>(find.byKey(const Key('sandbox-files-up'))).onPressed,
      isNull,
      reason: '已经在根目录：没有上级可回',
    );

    await tester.tap(find.byKey(const Key('sandbox-files-entry-docs')));
    await tester.pumpAndSettle();

    expect(fs.calls, contains('list:workspace:/docs'));
    expect(tester.widget<Text>(find.byKey(const Key('sandbox-files-path'))).data, '/docs');
    expect(find.text('readme.md'), findsOneWidget);
    expect(
      tester.widget<IconButton>(find.byKey(const Key('sandbox-files-up'))).onPressed,
      isNotNull,
    );

    await tester.tap(find.byKey(const Key('sandbox-files-up')));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(find.byKey(const Key('sandbox-files-path'))).data, '/');
    expect(find.text('docs'), findsOneWidget);
  });

  testWidgets('文本预览：点文件进预览页，显示文本与返回键', (tester) async {
    final fs = _FakeFs();
    fs.dirs['workspace:/'] = const <SandboxFsEntry>[
      SandboxFsEntry(name: 'note.txt', path: '/note.txt', type: SandboxFsType.file, size: 11),
    ];
    fs.files['/note.txt'] = const SandboxFilePreview(
      kind: 'text',
      text: 'hello 沙箱',
      bytes: 11,
      name: 'note.txt',
    );
    await pumpScreen(tester, fs);

    await tester.tap(find.byKey(const Key('sandbox-files-entry-note.txt')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('sandbox-files-preview-page')), findsOneWidget);
    expect(find.text('note.txt'), findsWidgets, reason: '预览页标题=文件名');
    final text = tester.widget<SelectableText>(find.byKey(const Key('file-preview-text')));
    expect(text.data, 'hello 沙箱');

    await tester.tap(find.byKey(const Key('sandbox-files-preview-back')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('sandbox-files-preview-page')), findsNothing);
    expect(find.byKey(const Key('sandbox-files-entry-note.txt')), findsOneWidget);
  });

  testWidgets('新建文件夹：输入名称 → mkdir → 刷新列表', (tester) async {
    final fs = _FakeFs();
    fs.dirs['workspace:/'] = const <SandboxFsEntry>[];
    await pumpScreen(tester, fs);
    expect(find.text('空目录'), findsOneWidget);

    await tester.tap(find.byKey(const Key('sandbox-files-mkdir')));
    await tester.pumpAndSettle();
    expect(find.text('新建文件夹'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('sandbox-files-name-input')), '新建目录');
    await tester.tap(find.byKey(const Key('sandbox-files-dialog-confirm')));
    await tester.pumpAndSettle();

    expect(fs.calls, contains('mkdir:workspace:/:新建目录'));
    expect(find.text('新建目录'), findsOneWidget, reason: '创建成功后刷新列表');
  });

  testWidgets('重命名：输入框预填原名，确认后 rename 并刷新', (tester) async {
    final fs = _FakeFs();
    fs.dirs['workspace:/'] = const <SandboxFsEntry>[
      SandboxFsEntry(name: 'old.txt', path: '/old.txt', type: SandboxFsType.file, size: 3),
    ];
    await pumpScreen(tester, fs);

    await tester.tap(find.byKey(const Key('sandbox-files-menu-old.txt')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sandbox-files-menu-old.txt-rename')));
    await tester.pumpAndSettle();

    final field = tester.widget<TextField>(find.byKey(const Key('sandbox-files-name-input')));
    expect(field.controller!.text, 'old.txt');

    await tester.enterText(find.byKey(const Key('sandbox-files-name-input')), 'new.txt');
    await tester.tap(find.byKey(const Key('sandbox-files-dialog-confirm')));
    await tester.pumpAndSettle();

    expect(fs.calls, contains('rename:workspace:/old.txt:new.txt'));
    expect(find.text('new.txt'), findsOneWidget);
    expect(find.text('old.txt'), findsNothing);
  });

  testWidgets('删除：二次确认才删；失败用 SnackBar 显示中文原因', (tester) async {
    final fs = _FakeFs();
    fs.dirs['workspace:/'] = const <SandboxFsEntry>[
      SandboxFsEntry(name: 'gone.txt', path: '/gone.txt', type: SandboxFsType.file, size: 3),
    ];
    await pumpScreen(tester, fs);

    // 取消：一个请求都不发。
    await tester.tap(find.byKey(const Key('sandbox-files-menu-gone.txt')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sandbox-files-menu-gone.txt-delete')));
    await tester.pumpAndSettle();
    expect(find.text('删除「gone.txt」？'), findsOneWidget);
    expect(find.textContaining('目录会连同里面的内容一起删除'), findsOneWidget);
    await tester.tap(find.byKey(const Key('sandbox-files-delete-cancel')));
    await tester.pumpAndSettle();
    expect(fs.calls.where((c) => c.startsWith('delete:')), isEmpty);

    // 确认但失败：SnackBar 显示原因，列表不动。
    fs.deleteError = '删除失败：权限不足';
    await tester.tap(find.byKey(const Key('sandbox-files-menu-gone.txt')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sandbox-files-menu-gone.txt-delete')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sandbox-files-delete-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('删除失败：权限不足'), findsOneWidget);
    expect(find.text('gone.txt'), findsOneWidget);

    // 再删成功：从列表消失。
    fs.deleteError = null;
    await tester.tap(find.byKey(const Key('sandbox-files-menu-gone.txt')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sandbox-files-menu-gone.txt-delete')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sandbox-files-delete-confirm')));
    await tester.pumpAndSettle();
    expect(fs.calls, contains('delete:workspace:/gone.txt'));
    expect(find.text('gone.txt'), findsNothing);
    expect(find.text('空目录'), findsOneWidget);
  });

  testWidgets('属性：读 stat 并显示名称 / 路径 / 类型 / 大小 / 修改时间', (tester) async {
    final fs = _FakeFs();
    fs.dirs['workspace:/'] = const <SandboxFsEntry>[
      SandboxFsEntry(name: 'a.txt', path: '/a.txt', type: SandboxFsType.file, size: 42),
    ];
    await pumpScreen(tester, fs);

    await tester.tap(find.byKey(const Key('sandbox-files-menu-a.txt')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sandbox-files-menu-a.txt-properties')));
    await tester.pumpAndSettle();

    expect(fs.calls, contains('stat:workspace:/a.txt'));
    expect(find.byKey(const Key('sandbox-files-properties-dialog')), findsOneWidget);
    expect(find.text('属性'), findsOneWidget);
    expect(find.text('/a.txt'), findsWidgets);
    expect(find.text('文件'), findsOneWidget);
    expect(find.text('42 B'), findsWidgets);
    expect(find.text('2026-04-25 12:30'), findsOneWidget);

    await tester.tap(find.byKey(const Key('sandbox-files-properties-close')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('sandbox-files-properties-dialog')), findsNothing);
  });

  testWidgets('读取失败：错误态 + 重试；手机存储无权限也走这条路', (tester) async {
    final fs = _FakeFs();
    fs.listErrors['storage:/'] = '没有存储权限，请在系统设置里开启「所有文件访问权限」';
    await pumpScreen(tester, fs, initialRoot: SandboxRoot.storage);

    expect(find.byKey(const Key('sandbox-files-error')), findsOneWidget);
    expect(find.textContaining('没有存储权限'), findsOneWidget);

    fs.dirs['storage:/'] = const <SandboxFsEntry>[
      SandboxFsEntry(name: 'Download', path: '/Download', type: SandboxFsType.dir),
    ];
    await tester.tap(find.byKey(const Key('sandbox-files-retry')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('sandbox-files-error')), findsNothing);
    expect(find.text('Download'), findsOneWidget);
  });

  testWidgets('截断提示：条目太多时显示「条目太多，只显示了一部分。」', (tester) async {
    // 用专用 fake 返回 truncated。
    final fs = _TruncatedFs();
    await tester.binding.setSurfaceSize(const Size(420, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: SandboxFilesScreen(fs: fs)));
    await tester.pumpAndSettle();
    expect(find.text('条目太多，只显示了一部分。'), findsOneWidget);
  });
}

class _TruncatedFs extends SandboxFsClient {
  @override
  Future<SandboxListing> list(SandboxRoot root, String path) async {
    return const SandboxListing(
      path: '/',
      entries: <SandboxFsEntry>[
        SandboxFsEntry(name: 'a', path: '/a', type: SandboxFsType.file),
      ],
      truncated: true,
    );
  }
}
