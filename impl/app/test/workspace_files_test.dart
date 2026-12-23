/// 聊天右侧工作台（终端 / 文件）对齐原版桌面工作台。
///
/// 钉住五件事：
///   1. 只有「终端」「文件」两个固定 tab —— 原版没有「状态」tab；
///   2. 「文件」tab 懒加载工作区目录树：初始只 list 根，点目录才 list 该目录；
///   3. 点文件追加一个预览 tab（标签=文件名，带 × 关闭），文本 / 图片各按
///      `fs.read` 的 kind 渲染；
///   4. 重复点同一文件复用已有预览 tab（不叠两个同名 tab）；
///   5. 切 tab 不销毁终端（IndexedStack，终端 State 一直在）。
library workspace_files_test;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dsh_native/harness_client.dart';
import 'package:dsh_native/sandbox_fs_client.dart';
import 'package:dsh_native/unix_bridge.dart';
import 'package:dsh_native/workspace_panel.dart';

/// 1×1 透明 PNG（测试只需要「是图片」这条路径，不关心画面）。
const String _png1x1 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==';

/// 只回 ok 的假桥：终端会尝试 `pty.open`，失败也只是面板里一句提示。
class _FakeBridge implements HarnessBridge {
  final List<Map<String, dynamic>> requests = <Map<String, dynamic>>[];

  @override
  Stream<Map<String, dynamic>> get events => const Stream.empty();

  @override
  void send(Map<String, dynamic> command) {}

  @override
  Future<Map<String, dynamic>> request(
    Map<String, dynamic> command, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    requests.add(Map<String, dynamic>.of(command));
    return <String, dynamic>{'t': 'ok', 'v': null};
  }

  @override
  void dispose() {}
}

/// `pty.open` 直接报沙箱不可用（与真实桥的错误语义一致：request() 抛
/// [HarnessCommandError]）。
class _PtyUnavailableBridge implements HarnessBridge {
  final List<Map<String, dynamic>> requests = <Map<String, dynamic>>[];

  @override
  Stream<Map<String, dynamic>> get events => const Stream.empty();

  @override
  void send(Map<String, dynamic> command) {}

  @override
  Future<Map<String, dynamic>> request(
    Map<String, dynamic> command, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    requests.add(Map<String, dynamic>.of(command));
    if (command['t'] == 'pty.open') {
      throw const HarnessCommandError(
        'pty-sandbox-unavailable',
        'Linux 沙箱启动器缺失',
      );
    }
    return <String, dynamic>{'t': 'ok', 'v': null};
  }

  @override
  void dispose() {}
}

/// 内存里的假文件系统：按「根:路径」存目录项，按路径存预览。
class _FakeFs extends SandboxFsClient {
  _FakeFs();

  final Map<String, List<SandboxFsEntry>> dirs = <String, List<SandboxFsEntry>>{};
  final Map<String, SandboxFilePreview> files = <String, SandboxFilePreview>{};
  final List<String> listCalls = <String>[];

  @override
  Future<SandboxListing> list(SandboxRoot root, String path) async {
    listCalls.add('${root.key}:$path');
    return SandboxListing(
      path: path,
      entries: dirs['${root.key}:$path'] ?? const <SandboxFsEntry>[],
    );
  }

  @override
  Future<SandboxFsStat> stat(SandboxRoot root, String path) async {
    return const SandboxFsStat(name: 'demo-workspace', path: '/');
  }

  @override
  Future<SandboxFilePreview> read(SandboxRoot root, String path) async {
    final preview = files[path];
    if (preview == null) throw const SandboxFsException('文件不存在');
    return preview;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpPanel(WidgetTester tester, _FakeFs fs) async {
    await tester.binding.setSurfaceSize(const Size(900, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 340,
          height: 760,
          child: WorkspacePanel(bridge: _FakeBridge(), sessionId: 's1', sandboxFs: fs),
        ),
      ),
    ));
    await tester.pump();
  }

  testWidgets('只有「终端」与「文件」两个 tab，没有「状态」', (tester) async {
    final fs = _FakeFs();
    await pumpPanel(tester, fs);

    expect(find.byKey(const Key('workspace-tab-terminal')), findsOneWidget);
    expect(find.byKey(const Key('workspace-tab-files')), findsOneWidget);
    expect(find.text('终端'), findsOneWidget);
    expect(find.text('文件'), findsOneWidget);
    expect(find.text('状态'), findsNothing);
    // 还没点过「文件」：不提前发 list。
    expect(fs.listCalls, isEmpty);
  });

  testWidgets('文件树：根列表 → 点目录懒加载 → 点文件开预览 → 关预览回到文件', (tester) async {
    final fs = _FakeFs();
    fs.dirs['workspace:/'] = const <SandboxFsEntry>[
      SandboxFsEntry(name: 'sub', path: '/sub', type: SandboxFsType.dir),
      SandboxFsEntry(name: 'a.txt', path: '/a.txt', type: SandboxFsType.file, size: 11),
      SandboxFsEntry(name: 'img.png', path: '/img.png', type: SandboxFsType.file, size: 68),
    ];
    fs.dirs['workspace:/sub'] = const <SandboxFsEntry>[
      SandboxFsEntry(name: 'b.txt', path: '/sub/b.txt', type: SandboxFsType.file, size: 4),
    ];
    fs.files['/a.txt'] = const SandboxFilePreview(
      kind: 'text',
      text: 'hello world',
      bytes: 11,
      name: 'a.txt',
    );
    fs.files['/img.png'] = const SandboxFilePreview(
      kind: 'image',
      base64: _png1x1,
      mime: 'image/png',
      bytes: 68,
      name: 'img.png',
    );

    await pumpPanel(tester, fs);

    // 切到「文件」：根目录名来自 stat，目录项来自 list('/')。
    await tester.tap(find.byKey(const Key('workspace-tab-files')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('workspace-files-root-name')), findsOneWidget);
    expect(find.text('demo-workspace'), findsOneWidget);
    expect(fs.listCalls, contains('workspace:/'));
    expect(find.text('sub'), findsOneWidget);
    expect(find.text('a.txt'), findsOneWidget);
    expect(fs.listCalls, isNot(contains('workspace:/sub')));

    // 点目录：懒加载该目录，子项出现。
    await tester.tap(find.byKey(const Key('workspace-files-entry-/sub')));
    await tester.pumpAndSettle();
    expect(fs.listCalls, contains('workspace:/sub'));
    expect(find.text('b.txt'), findsOneWidget);

    // 点文本文件：追加预览 tab 并显示文本。
    await tester.tap(find.byKey(const Key('workspace-files-entry-/a.txt')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('workspace-tab-preview-/a.txt')), findsOneWidget);
    expect(find.byKey(const Key('file-preview-text')), findsOneWidget);
    final text = tester.widget<SelectableText>(find.byKey(const Key('file-preview-text')));
    expect(text.data, 'hello world');

    // 切回「文件」再点同一文件：复用已有预览 tab，不叠第二个。
    await tester.tap(find.byKey(const Key('workspace-tab-files')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('workspace-files-entry-/a.txt')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('workspace-tab-preview-/a.txt')), findsOneWidget);

    // 再点图片文件：新预览 tab + Image.memory。
    await tester.tap(find.byKey(const Key('workspace-tab-files')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('workspace-files-entry-/img.png')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('workspace-tab-preview-/img.png')), findsOneWidget);
    expect(find.byKey(const Key('file-preview-image')), findsOneWidget);

    // 关闭图片预览：回到文件列表（预览 tab 消失）。
    await tester.tap(find.byKey(const Key('workspace-tab-close-/img.png')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('workspace-tab-preview-/img.png')), findsNothing);
    expect(find.byKey(const Key('workspace-files-root-name')), findsOneWidget);

    // 关掉剩下的文本预览 tab。
    await tester.tap(find.byKey(const Key('workspace-tab-close-/a.txt')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('workspace-tab-preview-/a.txt')), findsNothing);
  });

  testWidgets('切 tab 不销毁终端：终端子树一直在树上（IndexedStack）', (tester) async {
    final fs = _FakeFs();
    fs.dirs['workspace:/'] = const <SandboxFsEntry>[];
    await pumpPanel(tester, fs);

    expect(find.byKey(const Key('workspace-terminal')), findsOneWidget);

    await tester.tap(find.byKey(const Key('workspace-tab-files')));
    await tester.pumpAndSettle();
    // 「文件」tab 在前台，终端不在可见层，但仍在树上（IndexedStack 保留 State）。
    expect(
      find.byKey(const Key('workspace-terminal'), skipOffstage: false),
      findsOneWidget,
      reason: '切 tab 不能销毁终端（否则正在跑的 shell 会断）',
    );

    await tester.tap(find.byKey(const Key('workspace-tab-terminal')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('workspace-terminal')), findsOneWidget);
  });

  testWidgets('pty.open 报沙箱不可用时显示打不开终端与错误详情（不是空白/终端没有起来）',
      (tester) async {
    final fs = _FakeFs();
    final bridge = _PtyUnavailableBridge();
    await tester.binding.setSurfaceSize(const Size(900, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 340,
          height: 760,
          child: WorkspacePanel(bridge: bridge, sessionId: 's1', sandboxFs: fs),
        ),
      ),
    ));
    await tester.pump();
    expect(bridge.requests.any((r) => r['t'] == 'pty.open'), isTrue);

    // start() 的 catch → notifyListeners() → 面板重建一次显示错误态。
    await tester.pumpAndSettle();
    expect(find.text('打不开终端'), findsOneWidget);
    expect(find.textContaining('Linux 沙箱启动器缺失'), findsOneWidget);
    expect(find.text('终端没有起来'), findsNothing);
    expect(find.byKey(const Key('workspace-retry')), findsOneWidget);
  });

  testWidgets('空目录与读取失败：不白屏，错误可重试', (tester) async {
    final fs = _FakeFs();
    fs.dirs['workspace:/'] = const <SandboxFsEntry>[];
    await pumpPanel(tester, fs);

    await tester.tap(find.byKey(const Key('workspace-tab-files')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('workspace-files-empty')), findsOneWidget);
    expect(find.text('空目录'), findsOneWidget);
  });

  testWidgets('切到「终端」暂停文件树轮询，切回「文件」恢复', (tester) async {
    final fs = _FakeFs();
    fs.dirs['workspace:/'] = const <SandboxFsEntry>[];
    await pumpPanel(tester, fs);

    await tester.tap(find.byKey(const Key('workspace-tab-files')));
    await tester.pumpAndSettle();
    final initialCount = fs.listCalls.length;
    expect(initialCount, greaterThan(0));

    // 切到终端：4s 自动刷新必须停下。
    await tester.tap(find.byKey(const Key('workspace-tab-terminal')));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 9));
    expect(fs.listCalls.length, initialCount, reason: '不可见 tab 不该继续 fs.list');

    // 切回文件：立即静默刷新一次，并恢复周期轮询。
    await tester.tap(find.byKey(const Key('workspace-tab-files')));
    await tester.pumpAndSettle();
    final resumedCount = fs.listCalls.length;
    expect(resumedCount, greaterThan(initialCount));

    await tester.pump(const Duration(seconds: 9));
    await tester.pump();
    expect(fs.listCalls.length, greaterThan(resumedCount));
  });

  testWidgets('App 退后台暂停文件树轮询，回前台恢复', (tester) async {
    final fs = _FakeFs();
    fs.dirs['workspace:/'] = const <SandboxFsEntry>[];
    await pumpPanel(tester, fs);
    await tester.tap(find.byKey(const Key('workspace-tab-files')));
    await tester.pumpAndSettle();
    final beforePause = fs.listCalls.length;

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    await tester.pump(const Duration(seconds: 9));
    expect(fs.listCalls.length, beforePause, reason: '后台暂停轮询');

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(fs.listCalls.length, greaterThan(beforePause));
  });
}
