/// 设置页：壳层自己的界面 + 插件往 `settings.section` 注册的座位。
///
/// 布局照上游 `SettingsRoot.module.css`：宽屏（可用宽度 ≥ 768）是「800 面板 /
/// 左侧 188px 竖栏 / 右侧内容」，窄屏翻成「标题行 / 横条 / 内容」。测试因此
/// 要先点分区再断言内容 —— 内容不再全部挂在一页里；宽窄两条分支各有几何断言。
///
/// 这一组里最重要的是两类：
///
///   * **结构**：五个分区的 id / 标题 / 顺序、`通用设置` 的 10 个条目，
///     直接对着 [kSettingsSections] / [kGeneralEntries] 断言，改表就会红；
///   * **真假**：外观切换要真的换主题、字号要真的变、能改的值要真的进偏好、
///     改不了的必须是禁用行 + 原因（不是假开关）。
library settings_screen_test;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/app_info.dart';
import 'package:dsh_native/harness_client.dart';
import 'package:dsh_native/ir.dart';
import 'package:dsh_native/model_providers.dart';
import 'package:dsh_native/plugin_manager.dart';
import 'package:dsh_native/settings_prefs.dart';
import 'package:dsh_native/settings_screen.dart';
import 'package:dsh_native/unix_bridge.dart' show HarnessCommandError;

void main() {
  // 模型分区那几个用例要假通道（`ai.dsh/host`），拿 messenger 之前必须先把
  // binding 建起来。
  TestWidgetsFlutterBinding.ensureInitialized();

  PluginRegistry registry() => PluginRegistry.fromJsonString('''[
    {"id":"a","version":"1.0.0","state":"enabled","slots":1},
    {"id":"b","version":"0.1.0","state":"failed","error":"boom","slots":1}
  ]''');

  Widget wrap(Widget child) => MaterialApp(home: child);

  /// 默认按平板横屏（宽 800，落在 800 面板 + 竖栏分支）铺开。
  Future<void> pumpSettings(
    WidgetTester tester,
    Widget child, {
    Size size = const Size(800, 1200),
  }) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(wrap(child));
    await tester.pump();
  }

  /// 点分区条上的某一项。两个方向都是 ListView（宽屏竖排、窄屏横排），
  /// 靠后的分区在视口外：先让懒列表把它建出来，再让 Scrollable 把它滚进来。
  /// 只 scrollUntilVisible 不够 —— 它只保证「在树上」，横条里那格可能还在屏幕外。
  Future<void> openTab(WidgetTester tester, String id) async {
    final cell = find.byKey(Key('settings-tab-$id'));
    final bar = find
        .descendant(
          of: find.byKey(const Key('settings-tabs')),
          matching: find.byType(Scrollable),
        )
        .first;
    if (cell.evaluate().isEmpty) {
      await tester.scrollUntilVisible(cell, 120, scrollable: bar);
    }
    await tester.ensureVisible(cell);
    await tester.pumpAndSettle();
    await tester.tap(cell);
    await tester.pumpAndSettle();
  }

  /// 把「通用设置」里的某一行滚进视口（内容区是懒构建的 ListView）。
  ///
  /// 先回到顶部再往下找：内容区滚到底之后，上面的行会被回收，接着只朝下滚
  /// 就永远找不到第一行了。
  Future<void> revealRow(WidgetTester tester, String id) async {
    final row = find.byKey(Key('settings-row-$id'));
    final list = find
        .descendant(
          of: find.byKey(const Key('settings-list')),
          matching: find.byType(Scrollable),
        )
        .first;
    await tester.drag(list, const Offset(0, 2400));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(row, 140, scrollable: list);
    await tester.pumpAndSettle();
  }

  /// 打开某个可选项菜单并选中 [label]。
  Future<void> pickOption(WidgetTester tester, Key menu, String label) async {
    await tester.tap(find.byKey(menu));
    await tester.pumpAndSettle();
    // 菜单在 overlay 里，是树上最后一个同名文本。
    await tester.tap(find.text(label).last);
    await tester.pumpAndSettle();
  }

  // ── 结构：分区与条目 ──────────────────────────────────────────────────

  testWidgets('八个分区：id / 标题 / 顺序与上游 settings.section 一致（phone / sandbox / kernel 是本项目自有分区）', (tester) async {
    expect(kSettingsSections.map((s) => s.id).toList(), <String>[
      'account',
      'general',
      'models',
      'phone',
      'sandbox',
      'kernel',
      'plugins',
      'agent-presets',
    ]);
    expect(kSettingsSections.map((s) => s.label).toList(), <String>[
      '账号与余额',
      '通用设置',
      '模型',
      '手机助手',
      '沙箱设置',
      'DSH 内核版本',
      '内置插件',
      'Agent 预设',
    ]);
    // order 单调递增（渲染顺序 = 表顺序 = order）。
    for (var i = 1; i < kSettingsSections.length; i++) {
      expect(
        kSettingsSections[i].order,
        greaterThan(kSettingsSections[i - 1].order),
        reason: '${kSettingsSections[i].id} 的 order 必须大于前一项',
      );
    }

    await pumpSettings(tester, SettingsScreen(registry: registry()));
    for (final spec in kSettingsSections) {
      expect(find.byKey(Key('settings-tab-${spec.id}')), findsOneWidget, reason: spec.label);
      expect(find.text(spec.label), findsWidgets, reason: spec.label);
    }
    // 竖栏里自上而下的位置顺序与表一致。
    var previousTop = double.negativeInfinity;
    for (final spec in kSettingsSections) {
      final rect = tester.getRect(find.byKey(Key('settings-tab-${spec.id}')));
      expect(rect.top, greaterThan(previousTop), reason: '${spec.label} 应该在上一项下面');
      previousTop = rect.top;
    }
  });

  testWidgets('默认打开「通用设置」', (tester) async {
    await pumpSettings(tester, SettingsScreen(registry: registry()));
    expect(find.byKey(const Key('settings-row-appearance')), findsOneWidget);
    expect(find.byKey(const Key('account-avatar')), findsNothing);
  });

  testWidgets('通用设置的 12 个条目齐全，顺序就是上游 order', (tester) async {
    expect(kGeneralEntries.length, 12);
    expect(kGeneralEntries.map((e) => e.id).toList(), <String>[
      'permission',
      'appearance',
      'font-size',
      'transcript-view',
      'developer-tools',
      'link-opening',
      'composer-enter',
      'performance-usage',
      // 我们自己的条目（上游没有）：完整 ICU 数据、轻量版 Linux 沙箱、内核版本。
      'icu-data',
      'linux-sandbox',
      'kernel-version',
      'current-version',
    ]);
    for (var i = 1; i < kGeneralEntries.length; i++) {
      expect(kGeneralEntries[i].order, greaterThan(kGeneralEntries[i - 1].order));
    }

    await pumpSettings(tester, SettingsScreen(registry: registry()));
    // 每一行都真的在（内容区是懒列表，逐个滚进来）。
    for (final entry in kGeneralEntries) {
      await revealRow(tester, entry.id);
      expect(find.byKey(Key('settings-row-${entry.id}')), findsOneWidget, reason: entry.id);
    }
    // 标题也在（当前版本那行带版本号，用前缀断言）。
    for (final entry in kGeneralEntries) {
      await revealRow(tester, entry.id);
      expect(find.textContaining(entry.title), findsWidgets, reason: entry.title);
    }
  });

  testWidgets('通用设置里没有插件分区的旧条目偷跑进来', (tester) async {
    await pumpSettings(tester, SettingsScreen(registry: registry()));
    // 旧的假开关（流式渲染 / 自动检查更新）已经删掉，不要再冒出来。
    expect(find.text('流式渲染'), findsNothing);
    expect(find.text('自动检查更新'), findsNothing);
  });

  // ── 真假：权限三档（真读真写）─────────────────────────────────────────

  testWidgets('权限：没有运行时就说读不到，不做假下拉；点这一行仍进系统授权页', (tester) async {
    var opened = 0;
    await pumpSettings(
      tester,
      SettingsScreen(
        registry: registry(),
        onOpenPermissionGuide: (_) => opened += 1,
      ),
    );

    await revealRow(tester, 'permission');
    // 没有 bridge（桌面 / 测试）时这一行不能选，原因写在标签里。
    expect(find.byKey(const Key('settings-disabled-permission')), findsOneWidget);
    expect(find.text('运行时未连接'), findsOneWidget);
    // 不能有下拉 —— 一个点了没反应的下拉比一句原因坏得多。
    expect(find.byKey(const Key('settings-select-permission')), findsNothing);

    await tester.tap(find.byKey(const Key('settings-row-permission')));
    await tester.pumpAndSettle();
    expect(opened, 1, reason: '这一行的第二件事是移动端的系统授权，入口不能丢');
  });

  testWidgets('权限：三档按上游中文词典渲染（仅可查看 / 工作区内修改 / 完全权限）', (tester) async {
    final bridge = _PermissionBridge();
    await pumpSettings(
      tester,
      SettingsScreen(registry: registry(), bridge: bridge),
    );

    await revealRow(tester, 'permission');
    // 下拉显示的是当前默认档，不是第一项。
    expect(find.byKey(const Key('settings-select-permission')), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const Key('settings-row-permission')),
        matching: find.text('工作区内修改'),
      ),
      findsOneWidget,
    );

    // 打开菜单：三档都在，`auto` 不在。读的是 `permissionPresets/catalog`。
    await tester.tap(find.byKey(const Key('settings-select-permission')));
    await tester.pumpAndSettle();
    expect(find.text('仅可查看'), findsOneWidget);
    expect(find.text('完全权限'), findsOneWidget);
    expect(find.text('Auto review'), findsNothing, reason: '实验性 auto 不进手机端列表');
    expect(bridge.count('permissionPresets.catalog'), 1);
  });

  testWidgets('权限：选中一档 → settings/mutate 带上 expectedRevision，并提示新会话生效', (tester) async {
    final bridge = _PermissionBridge();
    await pumpSettings(
      tester,
      SettingsScreen(registry: registry(), bridge: bridge),
    );

    await revealRow(tester, 'permission');
    await tester.tap(find.byKey(const Key('settings-select-permission')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('仅可查看').last);
    await tester.pumpAndSettle();

    final payload = bridge.last('settings.mutate');
    expect(payload, isNotNull, reason: '点选要真的写，不是只改本地状态');
    expect(payload!['args'], <String, dynamic>{
      'ns': 'permission',
      'ops': [
        {
          'op': 'set',
          'path': ['defaultPreset'],
          'value': 'read-only',
        }
      ],
      // 参数名是 expectedRevision（typert 描述符的第三项），不是 revision。
      'expectedRevision': 7,
    });
    // 写入成功后重读目录：当前值跟着后端走。
    expect(bridge.count('permissionPresets.catalog'), 2);
    expect(find.textContaining('新会话默认权限'), findsWidgets);
  });

  testWidgets('权限：revision 冲突重读一次后重试，第二次成功', (tester) async {
    final bridge = _PermissionBridge(conflictOnce: true);
    await pumpSettings(
      tester,
      SettingsScreen(registry: registry(), bridge: bridge),
    );

    await revealRow(tester, 'permission');
    await tester.tap(find.byKey(const Key('settings-select-permission')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('完全权限').last);
    await tester.pumpAndSettle();

    // 两次 describe（第一次 7 冲突 → 第二次读到 8）、两次 mutate。
    expect(bridge.count('settings.describe'), 2);
    expect(bridge.count('settings.mutate'), 2);
    expect(bridge.last('settings.mutate')!['args']['expectedRevision'], 8);
    expect(bridge.catalogDefault, 'danger-full-access');
  });

  testWidgets('快捷键 / 会话日志上传两行已删除', (tester) async {
    await pumpSettings(tester, SettingsScreen(registry: registry()));
    expect(find.text('快捷键'), findsNothing);
    expect(find.text('会话日志上传'), findsNothing);
    expect(find.byKey(const Key('settings-row-shortcuts')), findsNothing);
    expect(find.byKey(const Key('settings-row-session-log-upload')), findsNothing);
  });

  // ── 真假：外观与字号 ──────────────────────────────────────────────────

  testWidgets('外观选深色：主题真的变深，并往外报告', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    var dark = false;
    late StateSetter setOuter;
    await tester.pumpWidget(StatefulBuilder(
      builder: (context, setState) {
        setOuter = setState;
        return MaterialApp(
          theme: ThemeData.light(),
          darkTheme: ThemeData.dark(),
          themeMode: dark ? ThemeMode.dark : ThemeMode.light,
          home: SettingsScreen(
            registry: registry(),
            darkMode: dark,
            store: SettingsStore(persist: false),
            onDarkModeChanged: (value) => setOuter(() => dark = value),
          ),
        );
      },
    ));
    await tester.pump();

    Brightness brightnessNow() =>
        Theme.of(tester.element(find.byKey(const Key('settings-panel')))).brightness;

    expect(brightnessNow(), Brightness.light);

    await pickOption(tester, const Key('settings-select-appearance'), '深色');

    expect(dark, isTrue, reason: '要往外报告深色，主题的真值在 main.dart');
    expect(brightnessNow(), Brightness.dark, reason: '主题必须真的换掉，不只是改个文字');
  });

  testWidgets('外观能回到浅色与跟随系统', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    var dark = true;
    final store = SettingsStore(persist: false);
    late StateSetter setOuter;
    await tester.pumpWidget(StatefulBuilder(
      builder: (context, setState) {
        setOuter = setState;
        return MaterialApp(
          theme: ThemeData.light(),
          darkTheme: ThemeData.dark(),
          themeMode: dark ? ThemeMode.dark : ThemeMode.light,
          home: SettingsScreen(
            registry: registry(),
            darkMode: dark,
            store: store,
            onDarkModeChanged: (value) => setOuter(() => dark = value),
          ),
        );
      },
    ));
    await tester.pump();

    await pickOption(tester, const Key('settings-select-appearance'), '浅色');
    expect(dark, isFalse);
    expect(store.value(SettingsKeys.appearance), 'light');

    // 跟随系统：测试环境平台亮度是 light，所以应该回到浅色。
    await pickOption(tester, const Key('settings-select-appearance'), '跟随系统');
    expect(dark, isFalse);
    expect(store.value(SettingsKeys.appearance), 'system');
  });

  testWidgets('字号三档：真的改字，并且落到本地偏好', (tester) async {
    final store = SettingsStore(persist: false);
    await pumpSettings(tester, SettingsScreen(registry: registry(), store: store));

    double scaleNow() =>
        MediaQuery.of(tester.element(find.byKey(const Key('settings-panel')))).textScaleFactor;

    expect(scaleNow(), 1.0, reason: '默认档');

    await revealRow(tester, 'font-size');
    await pickOption(tester, const Key('settings-select-font-size'), '大');
    expect(scaleNow(), closeTo(1.15, 0.001), reason: '大档必须真的放大');
    expect(store.value(SettingsKeys.fontScale), 'large');

    await pickOption(tester, const Key('settings-select-font-size'), '小');
    expect(scaleNow(), closeTo(0.875, 0.001));
    expect(store.value(SettingsKeys.fontScale), 'small');
  });

  testWidgets('工作步骤 / 代码视图 / 链接方式 / 发送行为：选中值进本地偏好', (tester) async {
    final store = SettingsStore(persist: false);
    await pumpSettings(tester, SettingsScreen(registry: registry(), store: store));

    await revealRow(tester, 'transcript-view');
    await pickOption(tester, const Key('settings-select-transcript'), '展开');
    expect(store.value(SettingsKeys.transcriptView), 'expanded');

    await revealRow(tester, 'developer-tools');
    await tester.tap(find.byKey(const Key('settings-switch-code-view')));
    await tester.pumpAndSettle();
    expect(store.value(SettingsKeys.codeWorkView), 'true');

    await revealRow(tester, 'link-opening');
    await pickOption(tester, const Key('settings-select-link-opening'), '应用内打开');
    expect(store.value(SettingsKeys.linkOpening), 'inapp');

    await revealRow(tester, 'composer-enter');
    await pickOption(tester, const Key('settings-select-composer-enter'), '打断');
    expect(store.value(SettingsKeys.composerEnter), 'interrupt');
  });

  // ── 只读：性能与版本 ──────────────────────────────────────────────────

  testWidgets('性能与用量跟着运行时状态走，没有就明说未接入', (tester) async {
    final status = ValueNotifier<String>('Loading plugins...');
    addTearDown(status.dispose);
    await pumpSettings(tester, SettingsScreen(registry: registry(), runtimeStatus: status));
    await revealRow(tester, 'performance-usage');
    expect(find.byKey(const Key('settings-runtime-status')), findsOneWidget);
    expect(find.text('Loading plugins...'), findsOneWidget);

    status.value = '已就绪';
    await tester.pump();
    expect(find.text('已就绪'), findsOneWidget);

    await pumpSettings(tester, SettingsScreen(registry: registry()));
    await revealRow(tester, 'performance-usage');
    expect(find.text('未接入'), findsOneWidget);
  });

  testWidgets('性能与用量写明解包记录还没拿到时不编数字', (tester) async {
    await pumpSettings(tester, SettingsScreen(registry: registry()));
    await revealRow(tester, 'performance-usage');
    expect(find.textContaining('尚未取得'), findsOneWidget);

    // 点开详情是只读面板，五个字段都在。
    await tester.tap(find.byKey(const Key('settings-row-performance-usage')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('perf-dialog')), findsOneWidget);
    expect(find.text('buildId'), findsOneWidget);
    expect(find.text('解包耗时'), findsOneWidget);
    await tester.tap(find.byKey(const Key('perf-close')));
    await tester.pumpAndSettle();
  });

  testWidgets('当前版本行里有版本号与许可证入口，点开是 AGPL 三条边界', (tester) async {
    await pumpSettings(tester, SettingsScreen(registry: registry()));
    await revealRow(tester, 'current-version');

    expect(find.text('当前版本：$appVersion'), findsOneWidget);
    expect(find.textContaining('AGPL-3.0 · 商用须开源'), findsOneWidget);

    await tester.tap(find.text('AGPL-3.0'));
    await tester.pumpAndSettle();

    expect(find.text('GNU Affero 通用公共许可证 v3'), findsOneWidget);
    expect(find.textContaining('免费，随便用'), findsOneWidget);
    expect(find.textContaining('必须公开完整源码'), findsOneWidget);
    expect(find.textContaining('须先取得书面授权'), findsOneWidget);
    expect(find.text('关闭'), findsOneWidget);
  });

  // ── 账号与余额（未登录态） ────────────────────────────────────────────
  //
  // 登录链路（startSignIn → 轮询 → 浏览器 → signed-in / 取消 / 超时 / 退出）
  // 在 `account_login_test.dart` 里逐条测；这里只钉住「没有桥时这一分区画成
  // 什么样」——头像占位、未登录、两个入口都在，四个钱入口是禁用行。

  testWidgets('账号分区是未登录态：头像占位 + 未登录 + 登录/API Key 两个入口 + 钱入口禁用', (tester) async {
    await pumpSettings(tester, SettingsScreen(registry: registry()));
    await openTab(tester, 'account');

    expect(find.byKey(const Key('account-avatar')), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const Key('account-name'))).data,
      '未登录',
      reason: '未登录态必须直说，不要显示一个假用户名',
    );
    expect(find.byKey(const Key('settings-row-add-api-key')), findsOneWidget);
    // 两个入口都在：主操作是账号登录，旁边保留 API Key。
    expect(find.byKey(const Key('account-sign-in')), findsOneWidget);
    expect(find.byKey(const Key('account-api-key')), findsOneWidget);

    // 四个钱 / 账号入口 + 退出登录：都不可用，并且都有原因。
    for (final id in <String>['balance-grant', 'balance-topup', 'topup', 'more-account', 'logout']) {
      expect(find.byKey(Key('settings-disabled-$id')), findsOneWidget, reason: id);
    }
    expect(find.text('登录后可见'), findsNWidgets(4));
    // 这一页不再有「下一轮接入」这种半成品措辞。
    expect(find.textContaining('下一轮接入'), findsNothing);
  });

  testWidgets('添加 API Key：弹输入框，写明只存本机，取消不留痕', (tester) async {
    await pumpSettings(tester, SettingsScreen(registry: registry(), store: SettingsStore(persist: false)));
    await openTab(tester, 'account');
    await tester.tap(find.byKey(const Key('add-api-key-button')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('api-key-dialog')), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const Key('api-key-dialog')),
        matching: find.textContaining('仅保存在本机'),
      ),
      findsOneWidget,
      reason: '弹窗里必须说清楚 key 存在哪',
    );
    expect(find.byKey(const Key('api-key-input')), findsOneWidget);

    await tester.tap(find.byKey(const Key('api-key-cancel')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('api-key-dialog')), findsNothing);
  });

  // ── 模型 ──────────────────────────────────────────────────────────────

  testWidgets('模型分区：DeepSeek 账号未登录禁用，接入点表单还在', (tester) async {
    await pumpSettings(tester, SettingsScreen(registry: registry()));
    await openTab(tester, 'models');

    expect(find.text('DeepSeek 账号'), findsOneWidget);
    expect(find.byKey(const Key('settings-disabled-deepseek-account')), findsOneWidget);
    expect(find.text('默认模型'), findsOneWidget);
    expect(find.byKey(const Key('llm-save')), findsOneWidget);
    // OAuth 是下一轮，但副标题不能说「下一轮接入」——那会让人以为整块坏了。
    expect(find.text('未登录 · 可使用下方 API Key'), findsOneWidget);
    expect(find.textContaining('下一轮接入'), findsNothing);
    // 通用设置的条目不在这一页。
    expect(find.byKey(const Key('settings-row-appearance')), findsNothing);
  });

  // ── 模型：两个「添加模型提供商」入口都是真的 ────────────────────────────
  //
  // 这一组用假通道（`ai.dsh/host`）。保存路径的唯一可观察行为就是「调一次
  // setLlmConfig，参数是那四个字段」，把它记下来断言比事后读文件可靠 ——
  // 而且能证明「校验不过时**一次都没发**」，这用文件读不出来。

  group('添加模型提供商', () {
    final messenger = TestDefaultBinaryMessengerBinding.instance!.defaultBinaryMessenger;
    const channel = MethodChannel('ai.dsh/host');
    late List<MethodCall> calls;

    void mockHost() {
      calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        switch (call.method) {
          case 'llmConfig':
            // 空配置：表单打开时是三格空 + 默认协议。
            return <String, dynamic>{};
          case 'setLlmConfig':
            return true;
          default:
            return null;
        }
      });
    }

    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    /// 打开「模型」→ 展开「添加模型提供商」。
    Future<void> expandProviders(WidgetTester tester) async {
      await openTab(tester, 'models');
      await tester.tap(find.byKey(const Key('settings-row-model-providers')));
      await tester.pumpAndSettle();
    }

    TextField fieldAt(WidgetTester tester, Key key) =>
        tester.widget<TextField>(find.byKey(key));

    testWidgets('自定义模型 API：滚到表单、协议预选，没有占位弹窗', (tester) async {
      mockHost();
      await pumpSettings(tester, SettingsScreen(registry: registry()));
      await expandProviders(tester);

      await tester.tap(find.byKey(const Key('settings-row-provider-custom-api')));
      await tester.pumpAndSettle();

      final baseUrl = find.byKey(const Key('llm-base-url'));
      expect(baseUrl, findsOneWidget);
      // 「可见」是真滚动过：表单在 1200 高的视口里，不在屏幕外。
      final rect = tester.getRect(baseUrl);
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(rect.bottom, lessThanOrEqualTo(1200));
      expect(fieldAt(tester, const Key('llm-base-url')).controller!.text, isEmpty);
      expect(fieldAt(tester, const Key('llm-model')).controller!.text, isEmpty);
      expect(fieldAt(tester, const Key('llm-api-key')).controller!.text, isEmpty);
      expect(
        tester.widget<DropdownButton<String>>(find.byKey(const Key('llm-protocol'))).value,
        kDefaultLlmProtocol,
        reason: '自定义入口把协议回到默认值',
      );
      // 占位弹窗与那句「下一轮接入」都不在了。
      expect(find.byKey(const Key('next-round-dialog')), findsNothing);
      expect(find.textContaining('下一轮接入'), findsNothing);
    });

    testWidgets('第三方模型提供商：真实列表，含 DeepSeek / OpenAI / Anthropic / 自定义', (tester) async {
      mockHost();
      await pumpSettings(tester, SettingsScreen(registry: registry()));
      await expandProviders(tester);

      await tester.tap(find.byKey(const Key('settings-row-provider-third-party')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('provider-picker')), findsOneWidget);
      expect(find.byKey(const Key('provider-option-deepseek')), findsOneWidget);
      expect(find.byKey(const Key('provider-option-openai')), findsOneWidget);
      expect(find.byKey(const Key('provider-option-anthropic')), findsOneWidget);
      expect(find.byKey(const Key('provider-option-$kCustomProviderId')), findsOneWidget);
      expect(find.text('DeepSeek 官方 API'), findsOneWidget);
      expect(find.text('OpenAI'), findsOneWidget);
      expect(find.text('Anthropic'), findsOneWidget);
      expect(find.text('自定义'), findsOneWidget);
      expect(find.textContaining('下一轮接入'), findsNothing);
      // 列表里每家都得说自己用哪个协议 —— 选完才发现协议不对就晚了。
      for (final spec in kThirdPartyProviders) {
        expect(kLlmProtocols.contains(spec.protocol), isTrue, reason: spec.id);
      }
    });

    testWidgets('选 DeepSeek：BASE URL 与模型按仓库常量预填', (tester) async {
      mockHost();
      await pumpSettings(tester, SettingsScreen(registry: registry()));
      await expandProviders(tester);
      await tester.tap(find.byKey(const Key('settings-row-provider-third-party')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('provider-option-deepseek')));
      await tester.pumpAndSettle();

      final spec = providerById('deepseek')!;
      // 值本身也钉住：常量表被改错时这条会先红。
      expect(spec.baseURL, 'https://api.deepseek.com/v1');
      expect(spec.model, 'deepseek-chat');
      expect(fieldAt(tester, const Key('llm-base-url')).controller!.text, spec.baseURL);
      expect(fieldAt(tester, const Key('llm-model')).controller!.text, spec.model);
      expect(
        tester.widget<DropdownButton<String>>(find.byKey(const Key('llm-protocol'))).value,
        'openai-completions',
      );
      // 列表关掉了，也没替用户把 key 写进去，更没落盘。
      expect(find.byKey(const Key('provider-picker')), findsNothing);
      expect(fieldAt(tester, const Key('llm-api-key')).controller!.text, isEmpty);
      expect(calls.where((c) => c.method == 'setLlmConfig'), isEmpty, reason: '预填不写盘');
    });

    testWidgets('自定义 → 选「自定义」回到同一个清空流程', (tester) async {
      mockHost();
      await pumpSettings(tester, SettingsScreen(registry: registry()));
      await expandProviders(tester);
      // 先把手填的值放进去，再走「自定义」，确认它真的清空。
      await tester.enterText(find.byKey(const Key('llm-base-url')), 'https://old.example/v1');
      await tester.enterText(find.byKey(const Key('llm-model')), 'old-model');
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('settings-row-provider-third-party')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('provider-option-$kCustomProviderId')));
      await tester.pumpAndSettle();

      expect(fieldAt(tester, const Key('llm-base-url')).controller!.text, isEmpty);
      expect(fieldAt(tester, const Key('llm-model')).controller!.text, isEmpty);
      expect(find.byKey(const Key('provider-picker')), findsNothing);
    });

    testWidgets('保存：不合格就一行都不发，错误落在对应的输入框上', (tester) async {
      mockHost();
      await pumpSettings(tester, SettingsScreen(registry: registry()));
      await openTab(tester, 'models');

      // 1) 三格全空
      await tester.ensureVisible(find.byKey(const Key('llm-save')));
      await tester.tap(find.byKey(const Key('llm-save')));
      await tester.pumpAndSettle();
      expect(calls.where((c) => c.method == 'setLlmConfig'), isEmpty);
      expect(find.text('请填写 BASE URL'), findsOneWidget);
      expect(find.text('请填写模型名'), findsOneWidget);
      expect(find.text('请填写 API Key'), findsOneWidget);

      // 2) BASE URL 不是 http(s)
      await tester.enterText(find.byKey(const Key('llm-base-url')), 'api.deepseek.com/v1');
      await tester.enterText(find.byKey(const Key('llm-model')), 'deepseek-chat');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('llm-save')));
      await tester.pumpAndSettle();
      expect(calls.where((c) => c.method == 'setLlmConfig'), isEmpty);
      expect(find.text('BASE URL 必须以 http:// 或 https:// 开头'), findsOneWidget);
      expect(find.text('请填写 API Key'), findsOneWidget, reason: 'key 空仍然拦着');

      // 3) 只差 key：仍然不发
      await tester.enterText(find.byKey(const Key('llm-base-url')), 'https://api.deepseek.com/v1');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('llm-save')));
      await tester.pumpAndSettle();
      expect(calls.where((c) => c.method == 'setLlmConfig'), isEmpty);
      expect(find.byKey(const Key('llm-hint')), findsNothing, reason: '没保存就别报成功');
    });

    testWidgets('保存：填齐后发 setLlmConfig，payload 正确，提示重启运行时', (tester) async {
      mockHost();
      await pumpSettings(tester, SettingsScreen(registry: registry()));
      await expandProviders(tester);
      // 走一遍真实路径：选 DeepSeek 预填 → 只补 key → 保存。
      await tester.tap(find.byKey(const Key('settings-row-provider-third-party')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('provider-option-deepseek')));
      await tester.pumpAndSettle();

      await tester.enterText(find.byKey(const Key('llm-api-key')), 'sk-test-123');
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('llm-save')));
      await tester.tap(find.byKey(const Key('llm-save')));
      await tester.pumpAndSettle();

      final sent = calls.where((c) => c.method == 'setLlmConfig').toList();
      expect(sent, hasLength(1));
      expect(sent.single.arguments, <String, dynamic>{
        'baseURL': 'https://api.deepseek.com/v1',
        'model': 'deepseek-chat',
        'protocol': 'openai-completions',
        'apiKey': 'sk-test-123',
      });
      expect(find.text('已保存，重启运行时后生效'), findsOneWidget);
    });

    testWidgets('360 宽的手机上列表不溢出（模型 id + 协议名很长）', (tester) async {
      mockHost();
      await pumpSettings(
        tester,
        SettingsScreen(registry: registry()),
        size: const Size(360, 640),
      );
      await openTab(tester, 'models');
      await revealRow(tester, 'model-providers');
      await tester.tap(find.byKey(const Key('settings-row-model-providers')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('settings-row-provider-third-party')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('provider-picker')), findsOneWidget);
      expect(find.byKey(const Key('provider-option-anthropic')), findsOneWidget);
      // 溢出会以 FlutterError 的形式冒出来，这里显式收掉并断言为 null。
      expect(tester.takeException(), isNull);
    });

    testWidgets('API Key 默认遮挡，点「显示」才明文', (tester) async {
      mockHost();
      await pumpSettings(tester, SettingsScreen(registry: registry()));
      await openTab(tester, 'models');

      const key = Key('llm-api-key');
      expect(tester.widget<TextField>(find.byKey(key)).obscureText, isTrue);
      expect(find.text('显示'), findsOneWidget);
      await tester.tap(find.byKey(const Key('llm-api-key-toggle')));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(find.byKey(key)).obscureText, isFalse);
      expect(find.text('隐藏'), findsOneWidget);
    });
  });

  // ── 内置插件 ──────────────────────────────────────────────────────────

  testWidgets('内置插件分区照上游库存页：标题 + 说明 + 库存组件，旧入口与诊断都不在', (tester) async {
    await pumpSettings(tester, SettingsScreen(registry: registry()));
    await openTab(tester, 'plugins');
    expect(find.byKey(const Key('plugins-settings-section')), findsOneWidget);
    expect(find.text('查看内置部署的插件列表'), findsOneWidget);
    expect(find.byKey(const Key('plugin-inventory')), findsOneWidget);
    // 旧设置页那一版（打开插件页 / 只读 PluginConsole / 构建期快照）不能复活。
    expect(find.byKey(const Key('plugin-console')), findsNothing);
    expect(find.byKey(const Key('settings-row-open-plugin-center')), findsNothing);
    expect(find.byKey(const Key('open-plugins')), findsNothing);
    expect(find.text('兼容性（构建期快照）'), findsNothing);
  });

  testWidgets('没有运行时：库存页给上游错误态与重试，不显示假列表', (tester) async {
    await pumpSettings(tester, SettingsScreen(registry: registry()));
    await openTab(tester, 'plugins');
    expect(find.text('暂时无法读取插件。'), findsOneWidget);
    expect(find.byKey(const Key('plugin-inventory-retry')), findsOneWidget);
    expect(find.text('还没有安装任何插件。'), findsNothing);
    expect(find.textContaining('运行时未连接'), findsNothing);
  });

  testWidgets('假 bridge 返回库存快照：渲染会话插件 / 全局插件与默认预设', (tester) async {
    final bridge = _InventoryBridge();
    await pumpSettings(tester, SettingsScreen(registry: registry(), bridge: bridge));
    await openTab(tester, 'plugins');
    expect(bridge.requested, contains('pluginInventory.list'));
    expect(find.text('会话插件'), findsOneWidget);
    expect(find.text('全局插件'), findsOneWidget);
    expect(find.text('由 Agent 预设按会话组成'), findsOneWidget);
    expect(find.text('标准模式（默认）'), findsOneWidget);
    expect(find.text('子智能体'), findsWidgets);
  });

  testWidgets('插件注入的 section 各自成一个分区', (tester) async {
    final sections = <IrNode>[
      IrNode.fromJson({'id': 'sec-1', 't': 'text', 'text': '来自插件'}),
      IrNode.fromJson({
        'id': 'sec-2',
        't': 'box',
        'layout': {'display': 'flex', 'flexDirection': 'row', 'gap': 8},
        'children': [
          {'id': 'c1', 't': 'text', 'text': '开关 A'},
        ],
      }),
    ];
    await pumpSettings(tester, SettingsScreen(registry: registry(), pluginSections: sections));

    // 每个节点一个分区入口，标题取子树里第一段短文本。
    expect(find.byKey(const Key('settings-tab-plugin-sec-1')), findsOneWidget);
    expect(find.byKey(const Key('settings-tab-plugin-sec-2')), findsOneWidget);
    expect(find.text('来自插件'), findsOneWidget);

    await openTab(tester, 'plugin-sec-2');
    expect(find.byKey(const Key('plugin-section-sec-2')), findsOneWidget);
    // 分区标题也是这段文本（子树里第一段短文本），所以是 2 个而不是 1 个。
    expect(find.text('开关 A'), findsWidgets);
  });

  testWidgets('没有插件 section 就没有多余分区', (tester) async {
    await pumpSettings(tester, SettingsScreen(registry: registry()));
    expect(find.textContaining('plugin-'), findsNothing);
    expect(find.byKey(const Key('settings-tabs')), findsOneWidget);
    // 八个内置分区（含本项目自有的「手机助手」「沙箱设置」「DSH 内核版本」），不多不少。
    final cells = find.descendant(
      of: find.byKey(const Key('settings-tabs')),
      matching: find.byType(InkWell),
    );
    expect(tester.widgetList(cells).length, 8);
  });

  // ── Agent 预设 ────────────────────────────────────────────────────────

  testWidgets('Agent 预设：四个预设、默认选中标准', (tester) async {
    await pumpSettings(tester, SettingsScreen(registry: registry(), store: SettingsStore(persist: false)));
    await openTab(tester, 'agent-presets');

    for (final preset in kAgentPresets) {
      expect(find.byKey(Key('settings-row-preset-${preset.id}')), findsOneWidget);
      expect(find.text(preset.label), findsWidgets, reason: preset.label);
    }
    expect(find.byKey(const Key('preset-check-standard')), findsOneWidget, reason: '默认选中标准');
    expect(find.byKey(const Key('preset-check-ptc')), findsNothing);
  });

  testWidgets('选中别的预设：选中态跟着走，并落到本地偏好', (tester) async {
    final store = SettingsStore(persist: false);
    await pumpSettings(tester, SettingsScreen(registry: registry(), store: store));
    await openTab(tester, 'agent-presets');

    await tester.tap(find.byKey(const Key('settings-row-preset-ptc')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('preset-check-ptc')), findsOneWidget);
    expect(store.value(SettingsKeys.agentPreset), 'ptc');
  });

  testWidgets('设为新任务默认：只写本地偏好 + 一句确认', (tester) async {
    final store = SettingsStore(persist: false);
    await pumpSettings(tester, SettingsScreen(registry: registry(), store: store));
    await openTab(tester, 'agent-presets');

    await tester.tap(find.byKey(const Key('settings-row-preset-ptc')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-row-preset-set-default')));
    await tester.pumpAndSettle();

    expect(store.value(SettingsKeys.agentPresetDefault), 'ptc');
    expect(find.text('已设为新任务默认：PTC'), findsOneWidget);
  });

  testWidgets('查看配置：只读详情里是当前真实值', (tester) async {
    await pumpSettings(tester, SettingsScreen(registry: registry(), store: SettingsStore(persist: false)));
    await openTab(tester, 'agent-presets');
    await tester.tap(find.byKey(const Key('settings-row-preset-view-config')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('preset-config-dialog')), findsOneWidget);
    expect(find.text('当前预设'), findsOneWidget);
    expect(find.text('应用版本'), findsOneWidget);
    expect(find.text(appVersion), findsOneWidget);
    // 没有本地存储通道时明说「仅内存」，不假装已经存下来了。
    expect(find.textContaining('仅内存'), findsOneWidget);

    await tester.tap(find.byKey(const Key('preset-config-close')));
    await tester.pumpAndSettle();
  });

  testWidgets('让 Agent 帮我创建预设模式：把起草提示词交给回调预填，不再弹「下一轮接入」', (tester) async {
    String? draft;
    await pumpSettings(
      tester,
      SettingsScreen(registry: registry(), onCreateSessionWithDraft: (d) async => draft = d),
    );
    await openTab(tester, 'agent-presets');
    await tester.tap(find.byKey(const Key('settings-row-preset-create-by-agent')));
    await tester.pumpAndSettle();
    expect(draft, kCreatePresetDraft, reason: '提示词要预填到新建的会话输入框（实现方负责建会话）');
    expect(find.textContaining('下一轮接入'), findsNothing);
  });

  // ── 宽窄两条分支的几何 ────────────────────────────────────────────────
  //
  // 「左侧选项、右侧内容」是个位置断言，不是颜色/尺寸偏好：nav 必须在内容的
  // 左边、并且与内容顶对齐；窄屏则相反（nav 在内容上方）。用 getTopLeft /
  // getSize 直接量，避免「看起来像」的误判。
  group('宽屏（可用宽度 ≥ 768）：800 面板 + 左侧竖栏 + 右侧内容', () {
    testWidgets('面板 800×min(800, 100vh-2gap)，nav 188 在内容左边', (tester) async {
      await pumpSettings(tester, SettingsScreen(registry: registry()), size: const Size(1000, 900));

      final panel = tester.getRect(find.byKey(const Key('settings-panel')));
      final nav = tester.getRect(find.byKey(const Key('settings-nav')));
      final contentColumn = tester.getRect(find.byKey(const Key('settings-content')));
      final content = tester.getRect(find.byKey(const Key('settings-list')));

      expect(panel.width, SettingsScreen.panelWidth, reason: '上游 .root{width:800px}');
      expect(panel.height, SettingsScreen.panelHeight, reason: 'min(800, 900-2*24) = 800');
      expect(panel.center.dx, closeTo(500, 0.5), reason: '面板居中');
      expect(nav.width, SettingsScreen.navWidth, reason: '上游 .nav{width:188px}');
      expect(nav.left, closeTo(panel.left, 0.5), reason: '竖栏贴面板左缘');
      expect(nav.left, lessThan(contentColumn.left), reason: '选项在左，内容在右');
      expect(nav.top, closeTo(contentColumn.top, 0.5), reason: '两列同顶（同一行 grid）');
      expect(nav.bottom, closeTo(contentColumn.bottom, 0.5), reason: '两列同高');
      expect(nav.right, lessThanOrEqualTo(content.left), reason: '不能重叠');
      expect(content.right, closeTo(panel.right, 0.5), reason: '内容一致铺到面板右缘');
      expect(content.width, greaterThan(nav.width), reason: '内容区必须更宽');
    });

    testWidgets('窗口比 800 小时面板按边距收窄，不溢出', (tester) async {
      await pumpSettings(tester, SettingsScreen(registry: registry()), size: const Size(800, 600));
      final panel = tester.getRect(find.byKey(const Key('settings-panel')));
      expect(panel.width, 800 - 2 * SettingsScreen.panelGap);
      expect(panel.height, 600 - 2 * SettingsScreen.panelGap);
      expect(panel.left, closeTo(SettingsScreen.panelGap, 0.5));
    });

    testWidgets('竖栏 cell 高 40、彼此间距 4（.navCell / .navList gap）', (tester) async {
      await pumpSettings(tester, SettingsScreen(registry: registry()));

      final account = tester.getRect(find.byKey(const Key('settings-tab-account')));
      final general = tester.getRect(find.byKey(const Key('settings-tab-general')));
      final models = tester.getRect(find.byKey(const Key('settings-tab-models')));

      expect(general.height, 40, reason: '上游 .navCell{height:40px}');
      expect(models.top, greaterThan(general.top), reason: '竖排：后一项在下方');
      expect(models.top - general.bottom, 4, reason: '上游 .navList{gap:4px}');
      expect(account.top, lessThan(general.top), reason: '账号与余额 order=-10，排最上面');
      expect(general.left, greaterThanOrEqualTo(12), reason: '竖栏左右各 12 的内边距');
    });

    testWidgets('点竖栏里的分区，右侧内容跟着换', (tester) async {
      await pumpSettings(tester, SettingsScreen(registry: registry()));
      expect(find.byKey(const Key('settings-row-appearance')), findsOneWidget);

      await openTab(tester, 'models');
      expect(find.text('默认模型'), findsOneWidget);
      expect(find.byKey(const Key('settings-row-appearance')), findsNothing);
    });
  });

  group('窄屏（可用宽度 < 768）：标题 / 横条 / 内容', () {
    testWidgets('nav 翻成内容上方的一行横条', (tester) async {
      await pumpSettings(tester, SettingsScreen(registry: registry()), size: const Size(420, 900));

      final nav = tester.getRect(find.byKey(const Key('settings-nav')));
      final content = tester.getRect(find.byKey(const Key('settings-list')));

      expect(nav.top, lessThan(content.top), reason: '窄屏 nav 在上、内容在下');
      expect(nav.width, 420, reason: '横条铺满整宽');
      expect(nav.height, 66);
      expect(content.top, greaterThanOrEqualTo(nav.bottom));
    });

    testWidgets('横排里点分区照样换内容（五个分区可横向滚动）', (tester) async {
      await pumpSettings(tester, SettingsScreen(registry: registry()), size: const Size(420, 900));
      await openTab(tester, 'agent-presets');
      expect(find.text('标准'), findsWidgets);
      expect(find.byKey(const Key('settings-row-appearance')), findsNothing);
    });
  });

  testWidgets('断点就在 768：767 走横排，768 走竖栏', (tester) async {
    await pumpSettings(tester, SettingsScreen(registry: registry()), size: const Size(767, 900));
    final narrowNav = tester.getRect(find.byKey(const Key('settings-nav')));
    final narrowContent = tester.getRect(find.byKey(const Key('settings-list')));
    expect(narrowNav.width, 767, reason: '767 仍是横条');
    expect(narrowNav.top, lessThan(narrowContent.top));

    await pumpSettings(tester, SettingsScreen(registry: registry()), size: const Size(768, 900));
    final wideNav = tester.getRect(find.byKey(const Key('settings-nav')));
    final wideContent = tester.getRect(find.byKey(const Key('settings-content')));
    expect(wideNav.width, SettingsScreen.navWidth, reason: '768 起是 188 的竖栏');
    expect(wideNav.left, lessThan(wideContent.left));
    expect(wideNav.top, closeTo(wideContent.top, 0.5));
  });

  // ── 两个尺寸都不溢出 ──────────────────────────────────────────────────
  //
  // 溢出在 Flutter 里是渲染期异常，`takeException` 拿得到。五个分区逐个打开，
  // 内容区从头滚到尾，确认没有 RenderFlex overflow。

  Future<void> sweepSections(WidgetTester tester) async {
    for (final spec in kSettingsSections) {
      await openTab(tester, spec.id);
      await tester.drag(find.byKey(const Key('settings-list')), const Offset(0, -400));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '${spec.label} 在这一尺寸下不能溢出');
    }
  }

  testWidgets('360×640：五个分区逐页铺开都不溢出', (tester) async {
    await pumpSettings(tester, SettingsScreen(registry: registry()), size: const Size(360, 640));
    await sweepSections(tester);
  });

  testWidgets('800×600：五个分区逐页铺开都不溢出', (tester) async {
    await pumpSettings(tester, SettingsScreen(registry: registry()), size: const Size(800, 600));
    await sweepSections(tester);
  });
}

/// 「内置插件」库存页的假后端：只回答 `pluginInventory/list`。
class _InventoryBridge implements HarnessBridge {
  final List<String> requested = <String>[];

  @override
  Stream<Map<String, dynamic>> get events => const Stream<Map<String, dynamic>>.empty();

  @override
  void send(Map<String, dynamic> command) {}

  @override
  void dispose() {}

  static String keyOf(Map<String, dynamic> c) => '${c['ns']}.${c['method']}';

  @override
  Future<Map<String, dynamic>> request(
    Map<String, dynamic> command, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final key = keyOf(command);
    requested.add(key);
    if (key == 'pluginInventory.list') {
      return <String, dynamic>{
        't': 'rpc',
        'ns': 'pluginInventory',
        'method': 'list',
        'v': <String, dynamic>{
          'managementAvailable': true,
          'entries': <Map<String, dynamic>>[
            <String, dynamic>{
              'entryId': 'include:subagent',
              'moduleName': 'dsh-host-subagent',
              'meta': <String, dynamic>{
                'title': <String, String>{'zh': '子智能体'},
                'description': <String, String>{'zh': '设置递归层级与模型'},
              },
              'enabled': true,
              'fiberPhase': 'active',
            },
          ],
          'agentPresets': <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 'standard',
              'isDefault': true,
              'rows': <Map<String, dynamic>>[
                <String, dynamic>{
                  'entryId': 'include:subagent',
                  'moduleName': 'dsh-host-subagent',
                  'meta': <String, dynamic>{
                    'title': <String, String>{'zh': '子智能体'},
                  },
                  'enabled': true,
                  'fiberPhase': 'active',
                },
              ],
            },
          ],
        },
      };
    }
    throw HarnessCommandError('not-a-fixture', key);
  }
}

/// 权限预设的假后端。
///
/// 只回答设置页真正会发的三个端点，参数形状照 typert 描述符：
/// `permissionPresets/catalog`（无参）、`settings/describe`（无参）、
/// `settings/mutate`（`ns` / `ops` / `expectedRevision`）。
class _PermissionBridge implements HarnessBridge {
  _PermissionBridge({this.conflictOnce = false});

  /// 第一次 `settings.mutate` 回一次 revision 冲突（模拟别人刚改过）。
  final bool conflictOnce;

  final List<Map<String, dynamic>> commands = <Map<String, dynamic>>[];

  /// 当前默认档，写入会改它 —— 「写成功后重读目录」因此能读到新值。
  String catalogDefault = 'workspace-write';

  int _revision = 7;
  int _mutates = 0;

  @override
  Stream<Map<String, dynamic>> get events => const Stream<Map<String, dynamic>>.empty();

  @override
  void send(Map<String, dynamic> command) {}

  @override
  void dispose() {}

  static String keyOf(Map<String, dynamic> c) => '${c['ns']}.${c['method']}';

  int count(String key) => commands.where((c) => keyOf(c) == key).length;

  Map<String, dynamic>? last(String key) {
    for (final c in commands.reversed) {
      if (keyOf(c) == key) return c;
    }
    return null;
  }

  static Map<String, dynamic> _option(String id, [String? name]) =>
      <String, dynamic>{'value': id, if (name != null) 'name': name};

  @override
  Future<Map<String, dynamic>> request(
    Map<String, dynamic> command, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    commands.add(command);
    switch (keyOf(command)) {
      case 'permissionPresets.catalog':
        final tiers = <Map<String, dynamic>>[
          _option('read-only', 'read-only'),
          _option('workspace-write', 'workspace-write'),
          _option('danger-full-access', 'danger-full-access'),
        ];
        return <String, dynamic>{
          't': 'rpc',
          'v': <String, dynamic>{
            // `options` 比 `defaultOptions` 多一个 auto：手机端必须滤掉它。
            'options': <Map<String, dynamic>>[...tiers, _option('auto', 'Auto review')],
            'defaultOptions': tiers,
            'defaultPreset': catalogDefault,
          },
        };
      case 'settings.describe':
        return <String, dynamic>{
          't': 'rpc',
          'v': <String, dynamic>{
            'writable': true,
            'namespaces': <Map<String, dynamic>>[
              <String, dynamic>{'ns': 'permission', 'revision': _revision},
            ],
          },
        };
      case 'settings.mutate':
        _mutates += 1;
        if (conflictOnce && _mutates == 1) {
          // 别人先写了一版：revision 前进一格，这一发被拒。
          _revision += 1;
          throw const HarnessCommandError('settings/conflict', 'expected 7, actual 8');
        }
        final args = Map<String, dynamic>.from(command['args'] as Map);
        final ops = (args['ops'] as List).whereType<Map>().toList();
        for (final op in ops) {
          if (op['op'] == 'set' && '${(op['path'] as List).first}' == 'defaultPreset') {
            catalogDefault = '${op['value']}';
          }
        }
        _revision += 1;
        return <String, dynamic>{
          't': 'rpc',
          'v': <String, dynamic>{'ns': 'permission', 'revision': _revision},
        };
    }
    // 账号那几个读（initState 里会发）：这里不关心，回一条错误让它安静降级。
    throw HarnessCommandError('not-a-fixture', keyOf(command));
  }
}
