/// 设置页「Linux 沙箱」那一行：状态文案、按钮、错误与不可用回退。
///
/// 断言的是用户能看到的真相：
///
///   * 未装（idle）→「未启用」+「下载安装（27 MB）」；点它发 `sandboxInstall`；
///   * 装好（ready）→「已启用 · 占用 xx MB」+「删除」；点删除有二次确认，确认后
///     才发 `sandboxRemove`；
///   * 后台阶段 → 下载百分比 / 解压 / 安装文案 +「取消」；
///   * 失败 → 错误原因（红色、最多 3 行）+「重试」+「删除」；
///   * 没有通道（桌面 / 测试）→「当前平台不适用」，没有按钮。
library sandbox_settings_test;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/plugin_manager.dart';
import 'package:dsh_native/sandbox_client.dart';
import 'package:dsh_native/sandbox_files_screen.dart';
import 'package:dsh_native/sandbox_fs_client.dart';
import 'package:dsh_native/sandbox_install_screen.dart';
import 'package:dsh_native/settings_prefs.dart';
import 'package:dsh_native/settings_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger = TestDefaultBinaryMessengerBinding.instance!.defaultBinaryMessenger;
  const channel = MethodChannel('ai.dsh/host');

  /// 真机 rootfs 解压后的量级（约 270 MB 占用）。
  const int realRootfsBytes = 283000000;

  PluginRegistry registry() => PluginRegistry.fromJsonString('[]');

  Map<String, dynamic> statusMap({
    bool available = true,
    bool ready = false,
    String phase = 'idle',
    int progress = 0,
    String error = '',
    int sizeBytes = 0,
    int receivedBytes = 0,
    int totalBytes = 28311376,
    bool baseReady = false,
    bool catalogReady = false,
    String detail = '',
  }) =>
      <String, dynamic>{
        'available': available,
        'ready': ready,
        'phase': phase,
        'progress': progress,
        'receivedBytes': receivedBytes,
        'totalBytes': totalBytes,
        'error': error,
        'rootfsPath': '/data/user/0/com.dshandroid.ai/files/sandbox/rootfs',
        'sizeBytes': sizeBytes,
        'version': 'bookworm',
        'baseReady': baseReady,
        'catalogReady': catalogReady,
        'detail': detail,
      };

  late List<MethodCall> calls;
  late Map<String, dynamic> current;

  void mockHost() {
    calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'sandboxStatus':
          return current;
        case 'sandboxInstall':
          return current;
        case 'sandboxPrepare':
          return current;
        case 'sandboxCatalog':
          return <String, dynamic>{
            'ok': true,
            'packages': <dynamic>[
              <String, dynamic>{
                'id': 'python3',
                'title': 'Python 3',
                'versions': <dynamic>['3.11.2-1+b1', '3.11.2-1'],
              },
            ],
          };
        case 'sandboxCancel':
          current = statusMap();
          return <String, dynamic>{'cancelled': true, 'status': current};
        case 'sandboxRemove':
          current = statusMap();
          return <String, dynamic>{'removed': true, 'status': current};
        default:
          return null;
      }
    });
  }

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<void> pumpSettings(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: SettingsScreen(registry: registry())));
    await tester.pump();
  }

  Future<void> revealSandboxRow(WidgetTester tester) async {
    final row = find.byKey(const Key('settings-row-linux-sandbox'));
    final list = find
        .descendant(
          of: find.byKey(const Key('settings-list')),
          matching: find.byType(Scrollable),
        )
        .first;
    await tester.drag(list, const Offset(0, 2600));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(row, 140, scrollable: list);
    await tester.pumpAndSettle();
  }

  String statusText(WidgetTester tester) =>
      tester.widget<Text>(find.byKey(const Key('settings-sandbox-status'))).data ?? '';

  testWidgets('idle：显示下载按钮并触发 sandboxInstall', (tester) async {
    current = statusMap();
    mockHost();
    await pumpSettings(tester);
    await revealSandboxRow(tester);

    expect(find.text('Linux 沙箱'), findsOneWidget);
    expect(statusText(tester), '未启用');
    expect(find.byKey(const Key('settings-sandbox-install')), findsOneWidget);
    expect(find.text('下载安装（27 MB）'), findsOneWidget);
    expect(find.byKey(const Key('settings-sandbox-remove')), findsNothing);
    // 说明必须写清范围（终端与 AI 命令）与得到什么（apt/git/Python）。
    expect(find.textContaining('迷你 Debian'), findsOneWidget);
    expect(find.textContaining('apt / git / Python'), findsOneWidget);

    // 安装回包进入下载阶段，进度由轮询读到。
    current = statusMap(phase: 'downloading', progress: 42);
    await tester.tap(find.byKey(const Key('settings-sandbox-install')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));

    expect(calls.map((c) => c.method), contains('sandboxInstall'));
    expect(statusText(tester), '正在下载 42%');
    expect(find.byKey(const Key('settings-sandbox-cancel')), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);

    // 让轮询走到 ready 自己停下，否则测试结束会留下 pending Timer。
    current = statusMap(ready: true, phase: 'ready', sizeBytes: realRootfsBytes);
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump();
    expect(statusText(tester), '已启用 · 占用 269.9 MB');
  });

  testWidgets('ready：显示占用与删除，二次确认后才发 sandboxRemove', (tester) async {
    current = statusMap(ready: true, phase: 'ready', sizeBytes: realRootfsBytes);
    mockHost();
    await pumpSettings(tester);
    await revealSandboxRow(tester);

    expect(statusText(tester), '已启用 · 占用 269.9 MB');
    expect(find.byKey(const Key('settings-sandbox-remove')), findsOneWidget);
    expect(find.byKey(const Key('settings-sandbox-install')), findsNothing);

    await tester.tap(find.byKey(const Key('settings-sandbox-remove')));
    await tester.pumpAndSettle();
    // 还没确认：不能已经发删除。
    expect(calls.map((c) => c.method), isNot(contains('sandboxRemove')));
    expect(find.byKey(const Key('settings-sandbox-remove-confirm')), findsOneWidget);
    // 删除后不再回系统 shell：终端与 AI 命令直接不可用，直到重新安装。
    expect(find.textContaining('终端与 AI 命令将不可用'), findsOneWidget);
    expect(find.textContaining('系统 shell'), findsNothing);

    await tester.tap(find.byKey(const Key('settings-sandbox-remove-confirm')));
    await tester.pumpAndSettle();

    expect(calls.map((c) => c.method), contains('sandboxRemove'));
    expect(statusText(tester), '未启用');
    expect(find.byKey(const Key('settings-sandbox-install')), findsOneWidget);
  });

  testWidgets('preparing：显示正在更新软件源与取消按钮', (tester) async {
    current = statusMap(phase: 'preparing', progress: 100);
    mockHost();
    await pumpSettings(tester);
    await revealSandboxRow(tester);

    expect(statusText(tester), '正在更新软件源…');
    expect(find.byKey(const Key('settings-sandbox-cancel')), findsOneWidget);
    expect(find.byKey(const Key('settings-sandbox-install')), findsNothing);

    await tester.tap(find.byKey(const Key('settings-sandbox-cancel')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(calls.map((c) => c.method), contains('sandboxCancel'));
    expect(statusText(tester), '未启用');
  });

  testWidgets('ready_base：显示基础环境已就绪与安装按钮，点开沙箱安装页', (tester) async {
    current = statusMap(phase: 'ready_base', progress: 100, baseReady: true, catalogReady: true);
    mockHost();
    await pumpSettings(tester);
    await revealSandboxRow(tester);

    expect(statusText(tester), '基础环境已就绪');
    expect(find.byKey(const Key('settings-sandbox-install')), findsOneWidget);
    expect(find.text('安装'), findsOneWidget);
    expect(find.byKey(const Key('settings-sandbox-remove')), findsOneWidget);

    await tester.tap(find.byKey(const Key('settings-sandbox-install')));
    await tester.pumpAndSettle();

    expect(find.byType(SandboxInstallScreen), findsOneWidget);
    expect(find.text('Linux 沙箱安装'), findsOneWidget);
    expect(find.byKey(const Key('sandbox-install-pkg-python3')), findsOneWidget);

    // 稍后再说返回设置页并刷新状态。
    await tester.tap(find.byKey(const Key('sandbox-install-skip')));
    await tester.pumpAndSettle();
    expect(find.byType(SandboxInstallScreen), findsNothing);
    expect(find.byKey(const Key('settings-sandbox-status')), findsOneWidget);
  });

  testWidgets('失败：错误以红字显示（最多 3 行）并有重试', (tester) async {
    current = statusMap(
      phase: 'failed',
      error: '安装 git / Python 失败：E: Unable to locate package python3（检查网络后重试）',
    );
    mockHost();
    await pumpSettings(tester);
    await revealSandboxRow(tester);

    final text = tester.widget<Text>(find.byKey(const Key('settings-sandbox-status')));
    expect(text.data, contains('Unable to locate package'));
    expect(text.maxLines, 3);
    expect(text.style?.color, isNotNull);
    expect(find.byKey(const Key('settings-sandbox-install')), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(find.byKey(const Key('settings-sandbox-remove')), findsOneWidget);
  });

  testWidgets('failed + prepared/readyBase 同时为真：错误与重试优先于「基础环境已就绪」', (tester) async {
    for (final map in <Map<String, dynamic>>[
      statusMap(
        phase: 'failed',
        baseReady: true,
        catalogReady: true,
        error: '安装「Git」失败：E: Unable to locate package git',
      ),
      statusMap(
        phase: 'ready_base',
        baseReady: true,
        catalogReady: true,
        error: '所选版本在当前软件源中不存在',
      ),
    ]) {
      current = map;
      mockHost();
      await pumpSettings(tester);
      await revealSandboxRow(tester);

      final text = tester.widget<Text>(find.byKey(const Key('settings-sandbox-status')));
      expect(text.data, contains(map['error'] as String));
      expect(text.maxLines, 3);
      expect(find.text('基础环境已就绪'), findsNothing);
      final retry = tester.widget<TextButton>(
          find.byKey(const Key('settings-sandbox-install')));
      expect(retry.onPressed, isNotNull);
      expect(find.text('重试'), findsOneWidget);

      await tester.tap(find.byKey(const Key('settings-sandbox-install')));
      await tester.pump();
      expect(calls.map((c) => c.method), contains('sandboxInstall'));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });

  testWidgets('没有宿主通道（桌面 / 测试）：显示「此平台不支持」且没有按钮', (tester) async {
    // 没有宿主通道：所有方法都抛 MissingPluginException（真实桌面 / 测试
    // 环境里通道缺失就是这样，而不是一个永不回包的 future）。
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw MissingPluginException();
    });
    await pumpSettings(tester);
    await revealSandboxRow(tester);

    expect(find.byKey(const Key('settings-disabled-linux-sandbox')), findsOneWidget);
    expect(find.text('此平台不支持'), findsOneWidget);
    expect(find.byKey(const Key('settings-sandbox-install')), findsNothing);
    expect(find.byKey(const Key('settings-sandbox-remove')), findsNothing);
  });

  // ── 纯数据层 ──────────────────────────────────────────────────────────

  test('SandboxStatus.fromMap：阶段、busy/failed/ready 与体积口径', () {
    final idle = SandboxStatus.fromMap(statusMap());
    expect(idle.available, isTrue);
    expect(idle.ready, isFalse);
    expect(idle.phase, 'idle');
    expect(idle.idle, isTrue);
    expect(idle.busy, isFalse);
    expect(idle.sizeLabel, '0 MB');

    final downloading = SandboxStatus.fromMap(statusMap(phase: 'downloading', progress: 30));
    expect(downloading.busy, isTrue);
    expect(downloading.idle, isFalse);
    expect(downloading.progress, 30);

    final installing = SandboxStatus.fromMap(statusMap(phase: 'installing'));
    expect(installing.busy, isTrue);

    final failed = SandboxStatus.fromMap(statusMap(phase: 'failed', error: 'boom'));
    expect(failed.failed, isTrue);
    expect(failed.error, 'boom');

    final ready = SandboxStatus.fromMap(statusMap(
      ready: true,
      phase: 'ready',
      sizeBytes: realRootfsBytes,
    ));
    expect(ready.ready, isTrue);
    expect(ready.sizeLabel, '269.9 MB');

    // 缺字段不会变成 ready；unavailable 不显示按钮。
    expect(SandboxStatus.fromMap(<String, dynamic>{}).ready, isFalse);
    expect(SandboxStatus.unavailable.available, isFalse);
    expect(SandboxStatus.unavailable.phase, 'unavailable');
  });

  test('SandboxClient：通道缺失回 unavailable，remove 的 PlatformException 原样抛', () async {
    // 没有 mock handler 的默认 messenger 在 flutter_test 里是永久 pending，所以这里
    // 显式用 MissingPluginException 模拟「通道不存在」。
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'sandboxRemove') {
        throw PlatformException(code: 'sandbox-remove', message: '删除失败：被占用');
      }
      throw MissingPluginException();
    });
    const client = SandboxClient();
    final read = await client.status();
    expect(read.available, isFalse);
    final cancelled = await client.cancel();
    expect(cancelled.available, isFalse);
    await expectLater(
      client.remove(),
      throwsA(isA<PlatformException>().having((e) => e.message, 'message', '删除失败：被占用')),
    );
  });

  // ── 设置 → 沙箱设置分区 ────────────────────────────────────────────────
  //
  // 与「通用设置 → Linux 沙箱」共用同一组状态（`_sandbox` / `_sandboxPoll`），
  // 这里断言的是分区里的控件 key（`sandbox-config-*` / `sandbox-settings-*`）、
  // 配置读写（`sandboxGetConfig` / `sandboxSetConfig`）与侧栏偏好落盘。

  group('设置 → 沙箱设置分区', () {
    Map<String, dynamic> defaultConfig() => <String, dynamic>{
          'enabled': true,
          'defaultCwd': 'root',
          'aptMirror': 'aliyun',
          'dns': 'default',
          'timezone': 'Asia/Shanghai',
        };

    late Map<String, dynamic> configMap;
    late bool setConfigOk;

    void mockSectionHost() {
      calls = <MethodCall>[];
      configMap = defaultConfig();
      setConfigOk = true;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        switch (call.method) {
          case 'sandboxStatus':
            return statusMap(ready: true, phase: 'ready', sizeBytes: realRootfsBytes);
          case 'sandboxGetConfig':
            return configMap;
          case 'sandboxSetConfig':
            final args = (call.arguments as Map).cast<String, dynamic>();
            if (!setConfigOk) {
              return <String, dynamic>{...args, 'ok': false, 'error': '写入失败'};
            }
            configMap = <String, dynamic>{...args, 'ok': true};
            return configMap;
          default:
            return null;
        }
      });
    }

    Future<void> pumpSection(
      WidgetTester tester, {
      SettingsStore? store,
      SandboxFsClient? fs,
    }) async {
      await tester.binding.setSurfaceSize(const Size(800, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(
        home: SettingsScreen(
          registry: registry(),
          initialSection: 'sandbox',
          store: store ?? SettingsStore(persist: false),
          sandboxFs: fs ?? const SandboxFsClient(),
        ),
      ));
      await tester.pumpAndSettle();
    }

    List<MethodCall> setConfigCalls() =>
        calls.where((c) => c.method == 'sandboxSetConfig').toList();

    testWidgets('进入分区：状态卡 + 配置项 + 侧栏入口 + 打开沙箱文件都在，没有启用开关', (tester) async {
      mockSectionHost();
      await pumpSection(tester);

      expect(find.text('沙箱设置'), findsWidgets);
      expect(find.byKey(const Key('sandbox-settings-status')), findsOneWidget);
      expect(find.text('已启用 · 占用 269.9 MB'), findsOneWidget);
      expect(calls.map((c) => c.method), contains('sandboxGetConfig'));

      // 只用沙箱、不回退系统 shell：「启用 Linux 沙箱」开关已经移除。
      expect(find.byKey(const Key('sandbox-config-enabled')), findsNothing);
      expect(find.text('启用 Linux 沙箱'), findsNothing);
      expect(find.textContaining('系统 shell'), findsNothing);
      expect(
        find.text('在手机里装一个迷你 Debian；终端与 AI 命令只在 Linux 沙箱中运行（apt / git / Python）。'
            '首次启动会自动安装，也可在这里重试或删除'),
        findsOneWidget,
      );
      for (final key in [
        'sandbox-config-cwd',
        'sandbox-config-mirror',
        'sandbox-config-dns',
        'sandbox-config-timezone',
        'sandbox-config-sidebar',
        'settings-open-sandbox-files',
      ]) {
        expect(find.byKey(Key(key)), findsOneWidget, reason: key);
      }
      expect(find.text('下次 apt 更新时生效'), findsOneWidget);
      expect(find.text('「沙箱文件」在左侧栏的位置'), findsOneWidget);
    });

    testWidgets('不再有启用开关：进入分区不会自动发 sandboxSetConfig', (tester) async {
      mockSectionHost();
      await pumpSection(tester);

      expect(find.byKey(const Key('sandbox-config-enabled')), findsNothing);
      expect(setConfigCalls(), isEmpty);
    });

    testWidgets('改「终端默认目录」→ sandboxSetConfig 收到 defaultCwd:workspace', (tester) async {
      mockSectionHost();
      await pumpSection(tester);

      await tester.tap(find.byKey(const Key('sandbox-config-cwd')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('工作区').last);
      await tester.pumpAndSettle();

      final sent = setConfigCalls();
      expect(sent, isNotEmpty);
      expect((sent.last.arguments as Map)['defaultCwd'], 'workspace');
    });

    testWidgets('保存失败：回滚到旧值并提示「保存失败，请重试」', (tester) async {
      mockSectionHost();
      setConfigOk = false;
      await pumpSection(tester);

      await tester.tap(find.byKey(const Key('sandbox-config-cwd')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('工作区').last);
      await tester.pumpAndSettle();

      final sent = setConfigCalls();
      expect(sent, hasLength(1));
      expect((sent.first.arguments as Map)['defaultCwd'], 'workspace');
      expect(find.text('保存失败，请重试'), findsOneWidget);
      // 写失败要回滚，不能让界面显示一个没存下来的值。
      final control = find.byKey(const Key('sandbox-config-cwd'));
      expect(
        find.descendant(of: control, matching: find.text('根目录（/root）')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: control, matching: find.text('工作区')),
        findsNothing,
      );
    });

    testWidgets('侧栏入口：切到「收进更多菜单」只写本地偏好，不调原生', (tester) async {
      mockSectionHost();
      final store = SettingsStore(persist: false);
      await pumpSection(tester, store: store);

      await tester.tap(find.byKey(const Key('sandbox-config-sidebar')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('收进「更多」菜单').last);
      await tester.pumpAndSettle();

      expect(store.boolOf(SettingsKeys.sidebarSandboxFilesInMore), isTrue);
      expect(setConfigCalls(), isEmpty, reason: '侧栏入口是本地偏好，不是原生沙箱配置');
    });

    testWidgets('「打开沙箱文件」压栈打开沙箱文件页', (tester) async {
      mockSectionHost();
      await pumpSection(tester, fs: _EmptySectionFs());

      await tester.tap(find.byKey(const Key('settings-open-sandbox-files')));
      await tester.pumpAndSettle();

      expect(find.byType(SandboxFilesScreen), findsOneWidget);
    });

    testWidgets('没有宿主通道：只显示「此平台不支持」，不渲染开关也不抛异常', (tester) async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        throw MissingPluginException();
      });
      await pumpSection(tester);

      expect(tester.takeException(), isNull);
      expect(find.text('此平台不支持'), findsOneWidget);
      expect(find.byKey(const Key('sandbox-config-enabled')), findsNothing);
      expect(find.byKey(const Key('sandbox-config-sidebar')), findsNothing);
    });

    testWidgets('状态还没读回时显示读取态，不闪「此平台不支持」', (tester) async {
      final statusReply = Completer<Map<String, dynamic>>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'sandboxStatus':
            return statusReply.future;
          case 'sandboxGetConfig':
            return defaultConfig();
          default:
            return null;
        }
      });
      await tester.binding.setSurfaceSize(const Size(800, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(
        home: SettingsScreen(
          registry: registry(),
          initialSection: 'sandbox',
          store: SettingsStore(persist: false),
        ),
      ));
      await tester.pump();

      expect(find.byKey(const Key('sandbox-settings-loading')), findsOneWidget);
      expect(find.text('正在读取…'), findsOneWidget);
      expect(find.byKey(const Key('sandbox-settings-unavailable')), findsNothing);
      expect(find.text('此平台不支持'), findsNothing);

      statusReply.complete(statusMap(
        ready: true,
        phase: 'ready',
        sizeBytes: realRootfsBytes,
      ));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('sandbox-settings-loading')), findsNothing);
      expect(find.byKey(const Key('sandbox-settings-unavailable')), findsNothing);
      expect(find.text('已启用 · 占用 269.9 MB'), findsOneWidget);
    });

    testWidgets('连续切两次：第一次延迟失败不回滚，最终原生与 UI 都是第二次的值', (tester) async {
      mockSectionHost();
      final firstSetReply = Completer<Map<String, dynamic>>();
      final sentArgs = <Map<String, dynamic>>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        switch (call.method) {
          case 'sandboxStatus':
            return statusMap(ready: true, phase: 'ready', sizeBytes: realRootfsBytes);
          case 'sandboxGetConfig':
            return configMap;
          case 'sandboxSetConfig':
            final args = (call.arguments as Map).cast<String, dynamic>();
            sentArgs.add(args);
            if (sentArgs.length == 1) return firstSetReply.future;
            configMap = <String, dynamic>{...args, 'ok': true};
            return configMap;
          default:
            return null;
        }
      });
      await pumpSection(tester);

      // 第一次：切到「工作区」，原生回包先挂住。
      await tester.tap(find.byKey(const Key('sandbox-config-cwd')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('工作区').last);
      await tester.pumpAndSettle();
      final control = find.byKey(const Key('sandbox-config-cwd'));
      expect(
        find.descendant(of: control, matching: find.text('工作区')),
        findsOneWidget,
      );
      expect(sentArgs, hasLength(1));

      // 第二次：立刻又切回「根目录」（第一次还在路上，排进串行队列）。
      await tester.tap(control);
      await tester.pumpAndSettle();
      await tester.tap(find.text('根目录（/root）').last);
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: control, matching: find.text('根目录（/root）')),
        findsOneWidget,
      );
      expect(sentArgs, hasLength(1), reason: '同一时刻只有一个在途 setConfig');

      // 第一次迟到且失败：不能回滚掉第二次选择，也不该弹失败提示。
      firstSetReply.complete(<String, dynamic>{'defaultCwd': 'workspace', 'ok': false});
      await tester.pumpAndSettle();

      expect(sentArgs, hasLength(2));
      expect(sentArgs.last['defaultCwd'], 'root');
      expect(configMap['defaultCwd'], 'root');
      expect(
        find.descendant(of: control, matching: find.text('根目录（/root）')),
        findsOneWidget,
      );
      expect(find.text('保存失败，请重试'), findsNothing);
    });

    testWidgets('ready_base：沙箱设置分区显示基础环境已就绪与安装按钮', (tester) async {
      calls = <MethodCall>[];
      configMap = defaultConfig();
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        switch (call.method) {
          case 'sandboxStatus':
            return statusMap(phase: 'ready_base', progress: 100, baseReady: true, catalogReady: true);
          case 'sandboxGetConfig':
            return configMap;
          default:
            return null;
        }
      });
      await pumpSection(tester);

      expect(find.text('基础环境已就绪'), findsOneWidget);
      expect(find.byKey(const Key('sandbox-settings-install')), findsOneWidget);
      expect(find.byKey(const Key('sandbox-config-enabled')), findsNothing);
    });

    testWidgets('failed + prepared/readyBase：状态卡显示错误与重试，不误显基础环境已就绪', (tester) async {
      for (final map in <Map<String, dynamic>>[
        statusMap(
          phase: 'failed',
          baseReady: true,
          catalogReady: true,
          error: '安装「Git」失败：E: Unable to locate package git',
        ),
        statusMap(
          phase: 'ready_base',
          baseReady: true,
          catalogReady: true,
          error: '所选版本在当前软件源中不存在',
        ),
      ]) {
        calls = <MethodCall>[];
        configMap = defaultConfig();
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          switch (call.method) {
            case 'sandboxStatus':
              return map;
            case 'sandboxGetConfig':
              return configMap;
            default:
              return null;
          }
        });
        await pumpSection(tester);

        final status = tester.widget<Text>(find.byKey(const Key('sandbox-settings-status')));
        expect(status.data, contains(map['error'] as String));
        expect(status.maxLines, 3);
        expect(find.text('基础环境已就绪'), findsNothing);
        expect(find.byKey(const Key('sandbox-settings-remove')), findsOneWidget);
        final retry = tester.widget<TextButton>(
            find.byKey(const Key('sandbox-settings-retry')));
        expect(retry.onPressed, isNotNull);
        expect(find.text('重试'), findsOneWidget);

        await tester.tap(find.byKey(const Key('sandbox-settings-retry')));
        await tester.pump();
        expect(calls.map((c) => c.method), contains('sandboxInstall'));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }
    });

    testWidgets('360×640 窄屏：配置项（含长选项文案）铺开不溢出', (tester) async {
      mockSectionHost();
      await tester.binding.setSurfaceSize(const Size(360, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(
        home: SettingsScreen(
          registry: registry(),
          initialSection: 'sandbox',
          store: SettingsStore(persist: false),
        ),
      ));
      await tester.pumpAndSettle();

      // 逐个滚到视口里，每滚一次都不允许有 RenderFlex overflow。
      final list = find.byKey(const Key('settings-list'));
      for (var i = 0; i < 4; i++) {
        expect(tester.takeException(), isNull);
        await tester.drag(list, const Offset(0, -300));
        await tester.pumpAndSettle();
      }
      expect(tester.takeException(), isNull);
    });
  });
}

/// 空文件系统：只为「打开沙箱文件」那一步能打开页面。
class _EmptySectionFs extends SandboxFsClient {
  @override
  Future<SandboxListing> list(SandboxRoot root, String path) async {
    return SandboxListing(path: path, entries: const <SandboxFsEntry>[]);
  }
}
