// SPDX-License-Identifier: AGPL-3.0-only
/// 设置页里**真的能改**的那几个值，存在哪、怎么读。
///
/// 为什么自己写一层而不是 `shared_preferences`：这个壳层已经有一条通向原生侧的
/// 通道（`ai.dsh/host` 的 `paths` 给出 `filesDir`），而 `llm.json` 也落在同一个
/// 目录。多引一个插件依赖只为存 6 个字符串，不划算，而且那会把「偏好文件在哪」
/// 变成两套答案。
///
/// 退化路径是**明确**的：通道不存在（桌面 / `flutter test`）或文件读不出来时，
/// 值只活在内存里，[persistent] 返回 false —— 设置页据此显示「仅内存」，而不是
/// 假装已经存下来了。
library settings_prefs;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

/// 偏好键。写进 `settings.json` 的键名就是这些字符串，别随手改 ——
/// 改动等于把用户已经设好的值丢掉一次。
class SettingsKeys {
  const SettingsKeys._();

  /// 偏好文件名（落在 `filesDir` 下，与 `llm.json` 同级）。
  static const String fileName = 'settings.json';

  /// 外观：`light` / `dark` / `system`。
  static const String appearance = 'settings.appearance';

  /// 字号大小：`small` / `default` / `large`。
  static const String fontScale = 'settings.fontScale';

  /// 工作步骤展示：`collapsed` / `expanded`。
  static const String transcriptView = 'settings.transcriptView';

  /// 显示代码工作视图：`true` / `false`。
  static const String codeWorkView = 'settings.codeWorkView';

  /// 网页链接默认打开方式：`inapp` / `browser`。
  static const String linkOpening = 'settings.linkOpening';

  /// 繁忙时的发送行为：`queue` / `interrupt`。
  static const String composerEnter = 'settings.composerEnter';

  /// 当前选中的 Agent 预设（`standard` / `ptc` / `minimal` / `creative`）。
  static const String agentPreset = 'settings.agentPreset';

  /// 「设为新任务默认」记下的预设 id。
  static const String agentPresetDefault = 'settings.agentPresetDefault';

  /// 内置插件「网页视图」的开关：`true` / `false`（默认 false）。
  ///
  /// 键名**故意**不是 `settings.` 前缀，而是 `plugins.`：这不是"用户偏好"，
  /// 而是"某个内置插件装没装/开没开"，而且它有两个读者 ——
  ///   * Dart 侧（`webview_gate.dart` → 渲染器第二道闸）；
  ///   * Node 侧（`src/webview/policy.mjs` → `iframe` 序列化）。
  /// 两边读的是**同一个键、同一个文件**（`filesDir/settings.json`），这是"只有
  /// 一份真值"的实现方式；键名再改成 `settings.*` 会让人以为是纯界面偏好。
  static const String webviewEnabled = 'plugins.webview.enabled';

  /// 首启权限引导是否已经看过/跳过：`true` / `false`。
  ///
  /// 键名带 `onboarding.` 前缀而不是 `settings.`：它不是「用户偏好」，而是
  /// 「这台设备上这个一次性流程走过没有」。混进设置项之后，用户在「查看配置」
  /// 里会看到一条他从来没改过的值，还会以为是自己设的。
  static const String onboardingPermissionsDone = 'onboarding.permissionsDone';

  /// 首次启动界面（Page1 运行时清单 + Page2 Linux 沙箱安装）是否处理过：
  /// `true` / `false`。
  ///
  /// 与 [onboardingPermissionsDone] 同一个 `onboarding.` 前缀：它同样是「这台
  /// 设备上的一次性流程走过没有」，不是用户可改的设置项。
  ///
  /// 谁写它（都在 `boot_screen.dart`）：
  ///   * 首次启动 Page1 完成且无需/无法进入 Page2 时自动写；
  ///   * Page2 安装完成或用户点「稍后再说」时也会写（进入主界面，之后可在
  ///     设置 → 通用设置 → Linux 沙箱 里重试或删除）。
  ///
  /// 写过之后不再显示首次启动清单，也不再自动下载 —— 用户删掉沙箱就保持
  /// 删除；权限引导页（`onboarding_permissions.dart`）只负责通知 / 无障碍 /
  /// 电池优化，不再碰沙箱。
  static const String firstRunSetupDone = 'onboarding.firstRunSetupDone';

  /// 会话列表「手动排序」的顺序：存一个 **JSON 数组**（`["session-…", …]`）。
  ///
  /// 用 `sessions.` 前缀而不是 `settings.`：这是列表的视图状态，不是设置项
  /// （与 `onboarding.permissionsDone` 同一个理由）。值是数组而不是逗号拼接：
  /// 会话 id 里出现过 `-`、`.`，用分隔符拼会在某个 id 上悄悄裂开。
  static const String sessionsManualOrder = 'sessions.manualOrder';

  /// 会话列表「按工作区」里**折叠起来**的分组：存一个 **JSON 数组**，元素是
  /// 分组的键，也就是会话的工作目录路径（`cwd`，见 `session_list.dart` 的
  /// `workspaceGroupKey`）。
  ///
  /// 和 `sessions.manualOrder` 一样是视图状态而不是设置项，所以同 `sessions.`
  /// 前缀。存路径而不是分组下标：下标会随会话更新漂移（来一条新会话，收起来的
  /// 那一组就变成别的组了）；也不存标题，两个目录都叫 `bar` 是常事。
  static const String sessionsCollapsedGroups = 'sessions.collapsedGroups';

  /// 左侧栏「沙箱文件」入口是否收进「更多」菜单：`true` / `false`（默认 false，
  /// 即直接显示在侧栏面板列表里，在「自动化任务」与「更多」之间）。
  ///
  /// 为什么用 `sidebar.` 前缀而不是 `settings.`：它不是某一条 `settings.item`
  /// 的镜像（上游没有「沙箱文件」这个入口，这是本项目自己加的），而是侧栏布局
  /// 偏好 —— 与 `sessions.manualOrder` 同一类「视图状态」。读取方是
  /// `session_list.dart` 的 `_panelList` / `_showMoreMenu`，写入方是设置 →
  /// 沙箱设置 → 「侧栏入口」。存字符串 `'true'`/`'false'`，走 [SettingsStore.putBool]。
  static const String sidebarSandboxFilesInMore = 'sidebar.sandboxFilesInMore';
}

/// 键值 + JSON 文件的一层薄存储。
///
/// 读取是**一次性**的：[load] 只在打开设置页时跑一遍，之后全走内存
/// （[stringOf] / [boolOf] 都是同步的，build 里可以直接读）。
/// 写入是即时的：`put` 先改内存再异步落盘，调用方不需要 await。
class SettingsStore {
  /// [persist] 为 false 时连通道都不问，纯内存 —— 测试用。
  SettingsStore({this.persist = true});

  /// 是否允许落盘。false = 纯内存（测试 / 明确不要持久化的场景）。
  final bool persist;

  /// 与 `host_boot.dart` 同一个通道；这里只用 `paths`，不碰运行时。
  static const MethodChannel channel = MethodChannel('ai.dsh/host');

  final Map<String, String> _values = <String, String>{};

  String? _dir;

  bool _loaded = false;

  /// [load] 是否已经跑过（跑过之后不会再读文件）。
  bool get loaded => _loaded;

  /// 是否真的落盘了：false 表示通道不存在或目录取不到，值只在内存里。
  bool get persistent => _dir != null;

  /// 当前全部键值（只读快照，「查看配置」用它）。
  Map<String, String> get snapshot =>
      Map<String, String>.unmodifiable(Map<String, String>.from(_values));

  /// 读一次 `filesDir/settings.json`。文件不存在 / 内容坏了都当「没有偏好」，
  /// 设置页必须能打开，不能因为一个坏 JSON 白屏。
  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    if (!persist) return;
    try {
      final paths = await channel.invokeMapMethod<String, dynamic>('paths');
      final dir = paths == null ? null : paths['filesDir'];
      if (dir is! String || dir.isEmpty) return;
      _dir = dir;
      final file = File('$_dir/${SettingsKeys.fileName}');
      if (!file.existsSync()) return;
      final decoded = json.decode(await file.readAsString());
      if (decoded is Map) {
        decoded.forEach((key, value) {
          if (key is String && value != null) _values[key] = value.toString();
        });
      }
    } on MissingPluginException {
      // 桌面 / 测试没有这条通道：内存存储，不假装持久化。
    } catch (_) {
      // 读不出来（权限、半截文件、非法 JSON）就当没有偏好。
    }
  }

  /// 读一个值；没有就返回 null。
  String? value(String key) => _values[key];

  /// 读一个字符串值；空串与缺失都退回 [fallback]。
  String stringOf(String key, String fallback) {
    final v = _values[key];
    return v == null || v.isEmpty ? fallback : v;
  }

  /// 读一个布尔值；接受 `true` / `1`。
  bool boolOf(String key, {bool fallback = false}) {
    final v = _values[key];
    if (v == null) return fallback;
    return v == 'true' || v == '1';
  }

  /// 读一个字符串数组（存的是 JSON 数组）。坏 JSON / 不是数组都当空表 ——
  /// 一个坏偏好不该让会话列表打不开。
  List<String> stringListOf(String key) {
    final raw = _values[key];
    if (raw == null || raw.isEmpty) return const <String>[];
    try {
      final decoded = json.decode(raw);
      if (decoded is List) {
        return decoded.whereType<String>().where((e) => e.isNotEmpty).toList();
      }
    } catch (_) {
      // 落到下面的空表。
    }
    return const <String>[];
  }

  /// 写一个字符串数组（编码成 JSON 数组）。空表也照写 —— 「恢复默认排序」要
  /// 把这一项**清空**，跳过写入会让旧顺序在下次启动时复活。
  void putStringList(String key, List<String> value) {
    put(key, json.encode(value));
  }

  /// 写一个值（同步改内存，异步落盘）。值没变就不写文件。
  void put(String key, String value) {
    if (_values[key] == value) return;
    _values[key] = value;
    unawaited(_flush());
  }

  /// 写一个布尔值。
  void putBool(String key, bool value) => put(key, value ? 'true' : 'false');

  /// 立即落盘并等待写完成。
  ///
  /// [put] 触发的写是"尽力而为"的异步落盘（`unawaited`），对设置页够用：用户
  /// 改完外观继续用，下次启动读到的就是他改的值。但首启引导要的是更强的保证 ——
  /// 用户点「完成」之后可能立刻在最近任务里划掉应用，若写还在路上，下次启动会
  /// 再弹一遍引导。所以那条路径显式 `await flush()`。
  Future<void> flush() => _flush();

  /// 把整份键值写回文件。落盘失败不影响内存里的值（下次打开还是默认值，
  /// 但至少这一轮用户看到的是自己刚选的）。
  Future<void> _flush() async {
    final dir = _dir;
    if (dir == null) return;
    try {
      await File('$dir/${SettingsKeys.fileName}')
          .writeAsString(json.encode(_values), flush: true);
    } catch (_) {
      // 忽略：写不进去不该让点击变成异常。
    }
  }
}
