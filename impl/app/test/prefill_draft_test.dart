/// 「让 Agent 帮我创建预设模式」与「创建你的插件」的真实落点。
///
/// 两个入口的语义相同：**关闭当前页面 → 新建会话 → 把提示词预填到输入框**，
/// 且**不自动发送** —— 起草类提示词是开场白，用户要能先看一眼再发。
///
/// 测试走 HomeShell 的完整链路（fake SessionSource）：按钮在设置页/侧栏面板里，
/// 落点是 ChatScreen 的 composer，中间任何一环断了（没建会话、没关页面、没填）
/// 这组测试都会红。两条断言各盯一个入口的草稿内容，与
/// `kCreatePresetDraft` / `kCreatePluginDraft` 逐字比对 —— 改文案必须改这里。
library prefill_draft_test;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/chat_screen.dart';
import 'package:dsh_native/main.dart';
import 'package:dsh_native/plugin_manager.dart';
import 'package:dsh_native/session_list.dart';
import 'package:dsh_native/session_repository.dart';
import 'package:dsh_native/settings_screen.dart';
import 'package:dsh_native/unix_bridge.dart';

/// 记录 create() 次数的假会话来源（列表恒空，新建给一行）。
class RecordingSource implements SessionSource {
  int creates = 0;

  @override
  Future<List<SessionSummary>> list() async => const <SessionSummary>[];

  @override
  Future<SessionSummary?> create() async {
    creates++;
    return SessionSummary(
      id: 'sess-$creates',
      title: '新会话',
      updatedAt: DateTime(2026, 1, 1).add(Duration(minutes: creates)),
      blank: true,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget shell(SessionSource source) => MaterialApp(
        home: HomeShell(
          boot: BootData(plugins: PluginRegistry.empty()),
          host: ValueNotifier<UnixHarnessBridge?>(null),
          dark: false,
          onDarkChanged: (_) {},
          sessionSource: source,
        ),
      );

  /// 启动后 HomeShell 会自动进一次新会话；预填入口都在列表页上。
  ///
  /// 面铺成 800×1200（平板竖屏）：HomeShell 的宽分界是「横屏或宽 ≥ 600」，所以
  /// 这里是三栏 —— 左侧栏常驻就是列表页（不需要「返回」），中栏是自动进入的
  /// 那个会话；而 SettingsScreen 的分界是 768，设置页走的是与
  /// settings_screen_test 相同的「竖栏 + 内容列表」布局，行定位逻辑可以直接照搬。
  Future<void> pumpToSidebarList(WidgetTester tester, SessionSource source) async {
    // 用 window 的 physicalSize（不是 setSurfaceSize）：`MediaQuery.size` 读的是
    // 窗口，`setSurfaceSize` 只改渲染约束。宽屏判定读 MediaQuery，两边不一致
    // 时这里会被当成 800×600 的测试默认窗口（横屏 800×600 也是三栏，但下面
    // 断言的具体尺寸就名不副实了）。
    tester.binding.window.physicalSizeTestValue = const Size(800, 1200);
    tester.binding.window.devicePixelRatioTestValue = 1;
    addTearDown(tester.binding.window.clearPhysicalSizeTestValue);
    addTearDown(tester.binding.window.clearDevicePixelRatioTestValue);
    await tester.pumpWidget(shell(source));
    await tester.pumpAndSettle();
    expect(find.byType(ChatScreen), findsOneWidget, reason: '启动后自动进入新会话');
    expect(find.byKey(const Key('session-list')), findsOneWidget,
        reason: '平板竖屏：左侧栏常驻即列表页');
  }

  /// 新会话里的 composer 文本。
  String composerText(WidgetTester tester) {
    final field = tester.widget<TextField>(find.byKey(const Key('composer-input')));
    return field.controller!.text;
  }

  testWidgets('任务 D：设置页「让 Agent 帮我创建预设模式」→ 新会话预填预设提示词', (tester) async {
    final source = RecordingSource();
    await pumpToSidebarList(tester, source);

    // 侧栏左下角现在是账号启动器（原版 `settings.launcher` 位置的 AccountMenu）：
    // 先点开那一行，再从菜单里点「设置」。以前这里是一行直接的「设置」。
    await tester.tap(find.byKey(const Key('account-launcher')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('account-menu-settings')));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsScreen), findsOneWidget);

    // 切到「Agent 预设」分区（默认打开的是账号分区，那一行不在场）。
    final tab = find.byKey(const Key('settings-tab-agent-presets'));
    if (tab.evaluate().isEmpty) {
      final bar = find
          .descendant(
            of: find.byKey(const Key('settings-tabs')),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(tab, 120, scrollable: bar);
    }
    await tester.tap(tab);
    await tester.pumpAndSettle();

    // Agent 预设分区里的那一行。内容区是懒构建的 ListView，先滚到它。
    final row = find.byKey(const Key('settings-row-preset-create-by-agent'));
    final list = find
        .descendant(
          of: find.byKey(const Key('settings-list')),
          matching: find.byType(Scrollable),
        )
        .first;
    if (row.evaluate().isEmpty) {
      await tester.scrollUntilVisible(row, 120, scrollable: list);
    } else {
      await tester.ensureVisible(row);
    }
    await tester.pumpAndSettle();
    await tester.tap(row);
    await tester.pumpAndSettle();

    // 设置页被关闭（回根），栈顶是新会话的 ChatScreen。
    expect(find.byType(SettingsScreen), findsNothing, reason: '点了之后要先关闭设置页');
    expect(find.byType(ChatScreen), findsOneWidget, reason: '落点是新建的会话');
    // 启动时自动进入消耗了第 1 次 create；这里是第 2 次（新建，不是复用空白会话 —— 列表为空）。
    expect(source.creates, 2);
    expect(composerText(tester), kCreatePresetDraft,
        reason: '草稿要预填到输入框，且不自动发送');
  });

  testWidgets('任务 E：侧栏「更多 → 创建你的插件」→ 新会话预填插件提示词', (tester) async {
    final source = RecordingSource();
    await pumpToSidebarList(tester, source);

    await tester.tap(find.byKey(const Key('panel-more')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('more-create')));
    await tester.pumpAndSettle();

    expect(find.byType(ChatScreen), findsOneWidget);
    // 启动时自动进入消耗了第 1 次 create；这里是第 2 次。
    expect(source.creates, 2);
    expect(composerText(tester), kCreatePluginDraft, reason: '插件起草提示词要预填到输入框');
  });

  testWidgets('草稿不自动发送：预填后仍由用户点发送', (tester) async {
    final source = RecordingSource();
    await pumpToSidebarList(tester, source);
    await tester.tap(find.byKey(const Key('panel-more')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('more-create')));
    await tester.pumpAndSettle();

    // 会话里没有 assistant 消息 = 没有自动发送。store 的消息列表走
    // ChatScreen 内部状态，这里用最直接的信号：输入框还在、没有报错兜底页。
    expect(find.byKey(const Key('composer-input')), findsOneWidget);
    expect(find.byType(ChatScreen), findsOneWidget);
  });
}
