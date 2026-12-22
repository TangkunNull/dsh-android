/// 目录选择：原生回包 → Dart 结果 → 用户看得懂的那句话。
///
/// 真机才能验的部分（系统选择器长什么样、用户能不能选到 SD 卡）不在这里；
/// 这里钉的是**回包形状**与**失败文案**：
///
///   * `path-unresolvable` → 「该位置无法被应用直接访问，请选择内部存储下的目录，
///     或授予「所有文件访问权限」」
///     （Android 10+ 的 scoped storage 让真实路径访问共享存储必然失败，所以这句
///     话是常态而不是异常）；
///   * `unknown-volume` → 指向网络盘 / 云盘 / 拔掉的卡；
///   * `invalid-path` → 带上 treeId，用户截图时能带给我们；
///   * 取消 / 成功 → **没有**红线（`failureText` 为 null）。
library workspace_picker_test;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/workspace_picker.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger = TestDefaultBinaryMessengerBinding.instance!.defaultBinaryMessenger;
  const channel = MethodChannel('ai.dsh/host');

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  void mockPick(Future<Object?> Function(MethodCall call) handler) {
    messenger.setMockMethodCallHandler(channel, handler);
  }

  // ── 回包解析 ──────────────────────────────────────────────────────────

  test('成功回包：拿到真实路径与 treeId', () {
    final result = WorkspacePickResult.fromMap(<String, dynamic>{
      'ok': true,
      'cancelled': false,
      'path': '/storage/emulated/0/Documents/foo',
      'treeId': 'primary:Documents/foo',
      'volume': 'primary',
      'relative': 'Documents/foo',
      'persisted': true,
      'message': '',
    });
    expect(result.ok, isTrue);
    expect(result.path, '/storage/emulated/0/Documents/foo');
    expect(result.treeId, 'primary:Documents/foo');
    // 成功不该有错误文案 —— 调用方据此决定要不要画那一行红字。
    expect(result.failureText, isNull);
  });

  test('取消：不是错误，没有文案', () {
    final result = WorkspacePickResult.fromMap(<String, dynamic>{
      'ok': false,
      'cancelled': true,
    });
    expect(result.cancelled, isTrue);
    expect(result.ok, isFalse);
    expect(result.failureText, isNull);
  });

  test('路径解析不出来：就是那句「请选择内部存储下的目录」', () {
    final result = WorkspacePickResult.fromMap(<String, dynamic>{
      'ok': false,
      'cancelled': false,
      'treeId': 'primary:Documents/foo',
      'reason': WorkspacePickReason.unresolvable,
      'message': '',
    });
    expect(
      result.failureText,
      '该位置无法被应用直接访问，请选择内部存储下的目录，或授予「所有文件访问权限」',
    );
    // 原生侧给了更具体的原因时用原生的（里面已经包含同一句话的引导）。
    final withDetail = WorkspacePickResult.fromMap(<String, dynamic>{
      'ok': false,
      'cancelled': false,
      'treeId': 'primary:Documents/foo',
      'reason': WorkspacePickReason.unresolvable,
      'message': '该位置无法被应用直接访问（应用没有这个目录的写权限），请选择内部存储下的目录',
    });
    expect(withDetail.failureText, contains('写权限'));
  });

  test('卷没挂载：指向网络盘/云盘/拔出的卡', () {
    final result = WorkspacePickResult.fromMap(<String, dynamic>{
      'ok': false,
      'cancelled': false,
      'treeId': '9Z9Z-0000:foo',
      'reason': WorkspacePickReason.unknownVolume,
      'message': '',
    });
    expect(result.failureText, contains('网络盘'));
    expect(result.failureText, contains('内部存储'));
  });

  test('treeId 不成立：把原始标识说出来', () {
    final result = WorkspacePickResult.fromMap(<String, dynamic>{
      'ok': false,
      'cancelled': false,
      'treeId': 'nocolon',
      'reason': WorkspacePickReason.invalidPath,
      'message': '',
    });
    expect(result.failureText, contains('nocolon'));
  });

  // ── 通道调用 ──────────────────────────────────────────────────────────

  test('pick()：把 pickDirectory 的回包翻成结果', () async {
    mockPick((call) async {
      expect(call.method, 'pickDirectory');
      return <String, dynamic>{
        'ok': true,
        'cancelled': false,
        'path': '/storage/emulated/0/DCIM',
        'treeId': 'primary:DCIM',
      };
    });
    final result = await const WorkspacePicker().pick();
    expect(result.path, '/storage/emulated/0/DCIM');
  });

  test('pick()：没有通道（桌面 / 测试）给可读原因，不抛异常', () async {
    // 直接让通道抛 MissingPluginException —— 与「这个平台没有原生实现」是同一
    // 条分支，而且不依赖测试环境里未注册通道时 Future 到底完成不完成。
    mockPick((call) async => throw MissingPluginException('no host'));
    final result = await const WorkspacePicker().pick();
    expect(result.ok, isFalse);
    expect(result.cancelled, isFalse);
    expect(result.failureText, contains('只有 Android'));
  });

  test('pick()：通道回 null（没有结果）按取消处理', () async {
    mockPick((call) async => null);
    final result = await const WorkspacePicker().pick();
    expect(result.cancelled, isTrue);
    expect(result.failureText, isNull);
  });

  test('pick()：原生侧报的错（没有文件管理器）原样变成文案', () async {
    mockPick((call) async {
      throw PlatformException(code: 'no-documents-app', message: '这台设备没有文件管理器');
    });
    final result = await const WorkspacePicker().pick();
    expect(result.ok, isFalse);
    expect(result.reason, 'no-documents-app');
    expect(result.failureText, '这台设备没有文件管理器');
  });

  // ── 全盘文件访问权限（`allFilesAccess` / `requestAllFilesAccess`）───────

  group('所有文件访问权限', () {
    test('回包解析：API≥30 看 manager，API<30 看 runtime', () {
      final manager = AllFilesAccess.fromMap(<String, dynamic>{
        'granted': true,
        'mode': 'manager',
        'api': 33,
      });
      expect(manager.granted, isTrue);
      expect(manager.mode, 'manager');
      expect(manager.api, 33);

      final runtime = AllFilesAccess.fromMap(<String, dynamic>{
        'granted': false,
        'mode': 'runtime',
        'api': 29,
      });
      expect(runtime.granted, isFalse);
      expect(runtime.mode, 'runtime');
      expect(runtime.api, 29);
    });

    test('通道不在（null）当成已授予：桌面/测试不该被权限弹框挡住', () {
      expect(AllFilesAccess.fromMap(null).granted, isTrue);
      expect(AllFilesAccess.fromMap(null).mode, 'unknown');
    });

    test('isAccessBlocked：只有「路径读写不了」和「本机卷没有挂载点」才算', () {
      WorkspacePickResult make(String reason, String treeId) => WorkspacePickResult(
            ok: false,
            cancelled: false,
            path: null,
            treeId: treeId,
            reason: reason,
            message: '',
          );
      expect(make(WorkspacePickReason.unresolvable, 'primary:Documents/foo').isAccessBlocked, isTrue);
      // 本机卷（primary / home）解析不出挂载点 → scoped storage 的另一种表现。
      expect(make(WorkspacePickReason.unknownVolume, 'primary:foo').isAccessBlocked, isTrue);
      expect(make(WorkspacePickReason.unknownVolume, 'HOME:foo').isAccessBlocked, isTrue);
      // 网络盘 / 云盘 / 拔掉的卡：授了全盘权限也读不到，不算。
      expect(make(WorkspacePickReason.unknownVolume, 'drive:abc').isAccessBlocked, isFalse);
      expect(make(WorkspacePickReason.unknownVolume, '1A2B-3C4D:foo').isAccessBlocked, isFalse);
      expect(make(WorkspacePickReason.invalidPath, 'nocolon').isAccessBlocked, isFalse);
      // 成功 / 取消都不是「被权限挡住」。
      expect(WorkspacePickResult.cancelledResult.isAccessBlocked, isFalse);
      expect(
        WorkspacePickResult.fromMap(<String, dynamic>{
          'ok': true,
          'cancelled': false,
          'path': '/storage/emulated/0/foo',
          'treeId': 'primary:foo',
        }).isAccessBlocked,
        isFalse,
      );
    });

    test('allFilesAccess()：把回包翻成状态', () async {
      mockPick((call) async {
        expect(call.method, 'allFilesAccess');
        return <String, dynamic>{'granted': false, 'mode': 'manager', 'api': 34};
      });
      final access = await const WorkspacePicker().allFilesAccess();
      expect(access.granted, isFalse);
      expect(access.mode, 'manager');
    });

    test('allFilesAccess()：没有通道（桌面 / 测试）返回 granted=true', () async {
      mockPick((call) async => throw MissingPluginException('no host'));
      expect((await const WorkspacePicker().allFilesAccess()).granted, isTrue);
    });

    test('allFilesAccess()：原生侧报错时不卡住流程（当成已授予）', () async {
      mockPick((call) async => throw PlatformException(code: 'boom'));
      expect((await const WorkspacePicker().allFilesAccess()).granted, isTrue);
    });

    test('requestAllFilesAccess()：把回包翻成 bool', () async {
      mockPick((call) async {
        expect(call.method, 'requestAllFilesAccess');
        return true;
      });
      expect(await const WorkspacePicker().requestAllFilesAccess(), isTrue);

      mockPick((call) async => false);
      expect(await const WorkspacePicker().requestAllFilesAccess(), isFalse);
    });

    test('requestAllFilesAccess()：没有通道返回 false（不假装拉起了系统页）', () async {
      mockPick((call) async => throw MissingPluginException('no host'));
      expect(await const WorkspacePicker().requestAllFilesAccess(), isFalse);
    });
  });

  // ── 提示行 widget ─────────────────────────────────────────────────────

  testWidgets('失败提示行：显示可读原因，点「重新选择」回调一次', (tester) async {
    var retried = 0;
    const result = WorkspacePickResult(
      ok: false,
      cancelled: false,
      path: null,
      treeId: 'primary:Documents/foo',
      reason: WorkspacePickReason.unresolvable,
      message: '',
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WorkspacePickFailureNotice(result: result, onRetry: () => retried++),
        ),
      ),
    );
    expect(find.byKey(const Key('workspace-pick-failure')), findsOneWidget);
    expect(
      find.text('该位置无法被应用直接访问，请选择内部存储下的目录，或授予「所有文件访问权限」'),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const Key('workspace-pick-retry')));
    await tester.pump();
    expect(retried, 1);
  });

  testWidgets('失败提示行：成功与取消都不画东西', (tester) async {
    const ok = WorkspacePickResult(
      ok: true,
      cancelled: false,
      path: '/storage/emulated/0/Documents/foo',
      treeId: 'primary:Documents/foo',
      reason: '',
      message: '',
    );
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: WorkspacePickFailureNotice(result: ok))),
    );
    expect(find.byKey(const Key('workspace-pick-failure')), findsNothing);

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: WorkspacePickFailureNotice(result: WorkspacePickResult.cancelledResult)),
      ),
    );
    expect(find.byKey(const Key('workspace-pick-failure')), findsNothing);
  });
}
