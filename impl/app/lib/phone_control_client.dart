// SPDX-License-Identifier: AGPL-3.0-only
/// 「手机助手」设置的状态与写入口，走 `ai.dsh/host` 通道。
///
/// 为什么状态不在 Dart 侧存：开关、截图模式、确认档位都是**原生侧的真值**
/// （`filesDir/phone-settings.json`，工具服务每次调用现读）。Dart 这边只要一份
/// 展示用的快照，写回后以原生返回的新快照为准 —— 两边各存一份，用户会看到
/// 「设置页显示已开启、工具仍回 phone-not-enabled」这种自相矛盾的状态。
///
/// 与 [SettingsStore] 的分工：那一个是壳层自己的偏好（外观、字号），存在
/// `settings.json`；这一份决定**模型能不能操作手机**，存在 `phone-settings.json`
/// 并由原生侧读取后才生效。两者不能合并：合一之后把外观写坏就会连带关掉手机助手。
library phone_control_client;

import 'dart:async';

import 'package:flutter/services.dart';

/// 设置页要显示的一份快照。
///
/// 字段与原生 `PhoneSettings.status()` 一一对应。多出来的 [supported] 是
/// 「这个构建有没有原生实现」—— 桌面/测试拿不到通道时为 false，页面据此显示
/// 「未接入」而不是四个假开关。
class PhoneControlStatus {
  /// 当前平台是否提供手机助手（Android 上恒为 true）。
  final bool supported;

  /// 总开关。false 时工具服务对每次调用都回 `phone-not-enabled`。
  final bool enabled;

  /// 无障碍服务是否已在系统里打开。
  final bool a11y;

  /// 通知权限（Android 13+ 需要；只影响通知栏提示是否可见）。
  final bool notification;

  /// 确认档位：`each` / `session` / `always`。真值在原生侧文件里，
  /// 运行时的审批闸门按它真的会拦（见 src/phone/approval.mjs）。
  final String confirm;

  /// 截图模式：`a11y` / `projection-each` / `projection-session`。
  final String screenshotMode;

  /// 「保持录屏授权」当前是否真的在授权状态。真值是原生进程内的
  /// ScreenCaptureManager 单例 —— MediaProjection 无法跨进程查询，只能原生说。
  final bool screenCaptureSession;

  /// 受保护名单的条目数。
  final int protectedCount;

  /// 操作时是否显示悬浮条（默认开）。原生侧每次动作前现读这个值。
  final bool overlay;

  /// 「显示在其他应用上层」是否已授权。**与 [overlay] 是两件事**：
  /// 开关打开但没授权时，悬浮条画不出来 —— 页面要能把这种状态说清楚。
  final bool overlayPermission;

  /// 安装包里有没有「DSH 输入法」组件（恒为 true，除非装了旧版本 APK）。
  final bool imeInstalled;

  /// 用户有没有在系统设置里启用「DSH 输入法」。
  final bool imeEnabled;

  /// 中文输入是否可用：装了 **且** 启用了。
  ///
  /// 不做成原生侧的一个字段：页面要区分「没装」（重装 APK）和「没启用」
  /// （去系统设置勾一下），合成一个布尔值就说不清该引导用户做什么。
  bool get imeReady => imeInstalled && imeEnabled;

  /// 受保护名单本体（包名 + 应用名 + 是否已安装）。
  ///
  /// 为什么整份带回来：设置页要逐条显示「包名 + 应用名」并支持移除，
  /// 只给数量的话页面每次都要再发明一条查询通道。
  final List<PhoneProtectedApp> protectedApps;

  const PhoneControlStatus({
    required this.supported,
    required this.enabled,
    required this.a11y,
    required this.notification,
    required this.confirm,
    required this.screenshotMode,
    this.screenCaptureSession = false,
    required this.protectedCount,
    this.protectedApps = const [],
    this.overlay = true,
    this.overlayPermission = false,
    this.imeInstalled = false,
    this.imeEnabled = false,
  });

  /// 通道不可用时的「未知」：不假装已开启，也不假装已关闭。
  static const PhoneControlStatus unavailable = PhoneControlStatus(
    supported: false,
    enabled: false,
    a11y: false,
    notification: false,
    confirm: 'each',
    screenshotMode: 'a11y',
    screenCaptureSession: false,
    protectedCount: 0,
    protectedApps: [],
    overlay: true,
    overlayPermission: false,
    imeInstalled: false,
    imeEnabled: false,
  );

  /// 原生侧回的是 `Map<String, dynamic>`；缺字段按默认值补，**不抛** ——
  /// 设置页因为一个字段缺失白屏，比显示一个稍旧的快照糟得多。
  factory PhoneControlStatus.fromMap(Map<String, dynamic> map) {
    final rawApps = map['protectedApps'];
    final apps = <PhoneProtectedApp>[];
    if (rawApps is List) {
      for (final entry in rawApps) {
        if (entry is Map) {
          apps.add(PhoneProtectedApp.fromMap(Map<String, dynamic>.from(entry)));
        }
      }
    }
    return PhoneControlStatus(
      supported: map['supported'] == true,
      enabled: map['enabled'] == true,
      a11y: map['a11y'] == true,
      notification: map['notification'] == true,
      confirm: _oneOf(map['confirm'], const ['each', 'session', 'always'], 'each'),
      screenshotMode: _oneOf(
        map['screenshotMode'],
        const ['a11y', 'projection-each', 'projection-session'],
        'a11y',
      ),
      screenCaptureSession: map['screenCaptureSession'] == true,
      protectedCount: map['protectedCount'] is int ? map['protectedCount'] as int : apps.length,
      protectedApps: apps,
      overlay: map['overlay'] != false,
      overlayPermission: map['overlayPermission'] == true,
      imeInstalled: map['imeInstalled'] == true,
      imeEnabled: map['imeEnabled'] == true,
    );
  }

  PhoneControlStatus copyWith({
    bool? supported,
    bool? enabled,
    bool? a11y,
    bool? notification,
    String? confirm,
    String? screenshotMode,
    bool? screenCaptureSession,
    int? protectedCount,
    List<PhoneProtectedApp>? protectedApps,
    bool? overlay,
    bool? overlayPermission,
    bool? imeInstalled,
    bool? imeEnabled,
  }) {
    return PhoneControlStatus(
      supported: supported ?? this.supported,
      enabled: enabled ?? this.enabled,
      a11y: a11y ?? this.a11y,
      notification: notification ?? this.notification,
      confirm: confirm ?? this.confirm,
      screenshotMode: screenshotMode ?? this.screenshotMode,
      screenCaptureSession: screenCaptureSession ?? this.screenCaptureSession,
      protectedCount: protectedCount ?? this.protectedCount,
      protectedApps: protectedApps ?? this.protectedApps,
      overlay: overlay ?? this.overlay,
      overlayPermission: overlayPermission ?? this.overlayPermission,
      imeInstalled: imeInstalled ?? this.imeInstalled,
      imeEnabled: imeEnabled ?? this.imeEnabled,
    );
  }

  static String _oneOf(Object? value, List<String> allowed, String fallback) {
    if (value is String && allowed.contains(value)) return value;
    return fallback;
  }
}

/// 受保护名单的一条。
///
/// [installed] 为 false 表示这个包只写在名单里、机器上没装（默认名单包含多家
/// 银行，用户未必装了）—— 页面对这种条目只显示包名，不显示应用图标式的名称。
class PhoneProtectedApp {
  final String packageName;
  final String name;
  final bool installed;

  const PhoneProtectedApp({
    required this.packageName,
    required this.name,
    required this.installed,
  });

  factory PhoneProtectedApp.fromMap(Map<String, dynamic> map) {
    final pkg = map['package'];
    return PhoneProtectedApp(
      packageName: pkg is String && pkg.isNotEmpty ? pkg : '',
      name: map['name'] is String && (map['name'] as String).isNotEmpty
          ? map['name'] as String
          : (pkg is String ? pkg : ''),
      installed: map['installed'] == true,
    );
  }
}

/// `ai.dsh/host` 上的三个方法：`phoneStatus` / `phoneSettings` / 两个跳转。
///
/// 与 [HarnessBridge] 同一风格：只做通道调用 + 类型收窄，业务判断全在
/// [PhoneControlStatus] 与页面里。通道异常（`MissingPluginException`、平台
/// `PlatformException`）原样抛给调用方 —— 设置页要把「保存失败」显示出来，
/// 而不是吞掉后继续显示旧值。
class PhoneControlClient {
  const PhoneControlClient({this.channel = const MethodChannel('ai.dsh/host')});

  /// 与 `host_boot.dart` / `settings_prefs.dart` 同一个通道。
  final MethodChannel channel;

  /// 读快照。通道不存在（桌面/测试）时返回 [PhoneControlStatus.unavailable]。
  ///
  /// 超时是**必须**的，不是防御性代码：通道没有实现时，`MethodChannel` 的 Future
  /// 在某些环境（flutter_test 的 TestDefaultBinaryMessenger、以及原生侧进程被冻结
  /// 的真机场景）**永远不会完成**。没有超时，设置页就停在一个转圈上，用户既看不
  /// 到状态也点不动任何东西 —— 这比显示「当前平台未接入」糟得多。
  Future<PhoneControlStatus> read() async {
    try {
      final map = await channel
          .invokeMapMethod<String, dynamic>('phoneStatus')
          .timeout(const Duration(seconds: 3));
      if (map == null) return PhoneControlStatus.unavailable;
      return PhoneControlStatus.fromMap(map);
    } on MissingPluginException {
      return PhoneControlStatus.unavailable;
    } on TimeoutException {
      return PhoneControlStatus.unavailable;
    } on PlatformException {
      return PhoneControlStatus.unavailable;
    }
  }

  /// 写设置，返回写完之后的新快照。
  ///
  /// 只传需要改的字段：原生侧按「null = 不变」处理，所以这里不能把整份快照
  /// 糊过去 —— 那样一个未读到的默认值会把用户已经设好的项覆盖掉。
  ///
  /// 非法值会以 [PlatformException] 抛出（原生侧校验），调用方必须展示出来。
  Future<PhoneControlStatus> write({
    bool? enabled,
    String? confirm,
    String? screenshotMode,
    bool? overlay,
  }) async {
    final args = <String, dynamic>{
      if (enabled != null) 'enabled': enabled,
      if (confirm != null) 'confirm': confirm,
      if (screenshotMode != null) 'screenshotMode': screenshotMode,
      if (overlay != null) 'overlay': overlay,
    };
    final map = await channel
        .invokeMapMethod<String, dynamic>('phoneSettings', args)
        .timeout(const Duration(seconds: 8));
    if (map == null) throw PlatformException(code: 'phone-settings', message: '原生侧没有返回新状态');
    return PhoneControlStatus.fromMap(map);
  }

  /// 打开系统的无障碍设置页（`Settings.ACTION_ACCESSIBILITY_SETTINGS`）。
  ///
  /// 这一步必须走原生：Dart 侧没有 Intent，也不能假设任何 url_launcher 类插件
  /// 存在（这个 App 刻意只有 Flutter 自身依赖）。
  Future<void> openAccessibilitySettings() async {
    await channel.invokeMethod<bool>('openAccessibilitySettings').timeout(const Duration(seconds: 5));
  }

  /// 打开本应用的通知设置页。用户拒绝过通知权限后，系统不会再弹窗，只能跳设置。
  Future<void> openNotificationSettings() async {
    await channel.invokeMethod<bool>('openNotificationSettings').timeout(const Duration(seconds: 5));
  }

  /// 打开系统输入法设置页（`Settings.ACTION_INPUT_METHOD_SETTINGS`）。
  ///
  /// 用户要做的动作在那里：勾上「DSH 输入法」。这一步只能由原生跳转 —— Dart 侧
  /// 没有 Intent，也没有任何 url_launcher 可以借。
  Future<void> openImeSettings() async {
    await channel.invokeMethod<bool>('openImeSettings').timeout(const Duration(seconds: 5));
  }

  /// 打开「显示在其他应用上层」权限页（`ACTION_MANAGE_OVERLAY_PERMISSION` + 包名）。
  ///
  /// 只是跳转：授权结果不会随返回值回来，页面在 `resumed` 时重新读一次状态。
  Future<void> openOverlaySettings() async {
    await channel.invokeMethod<bool>('openOverlaySettings').timeout(const Duration(seconds: 5));
  }

  /// 「保持录屏授权」的进程内状态（`ScreenCaptureManager.isSessionActive`）。
  ///
  /// 与 [read] 分开而不用 `phoneStatus` 顶替：授权状态会因用户点「允许」而变，
  /// 而一份快照里的其它字段（应用列表等）在那一刻并不需要重读 —— 单独一个
  /// 轻量方法，页面在授权动作完成后拿返回值刷新按钮，不自己猜。
  Future<PhoneScreenCaptureState> screenCaptureStatus() async {
    final map = await channel
        .invokeMapMethod<String, dynamic>('screenCaptureStatus')
        .timeout(const Duration(seconds: 3));
    if (map == null) {
      return const PhoneScreenCaptureState(supported: false, active: false);
    }
    return PhoneScreenCaptureState(
      supported: map['supported'] == true,
      active: map['active'] == true,
    );
  }

  /// 发起录屏授权并保持（前台服务 + projection 常驻）。返回的是**等待之后**的
  /// 状态：用户可能在别的应用里点「立即开始」，耗时几十秒，所以这里不回「已发出」。
  ///
  /// 失败以 [PlatformException] 抛出，`code` 是稳定失败码
  /// （`projection-denied` / `projection-timeout` / …），调用方要展示 `message`。
  Future<PhoneScreenCaptureState> screenCaptureStart() async {
    final map = await channel
        .invokeMapMethod<String, dynamic>('screenCaptureStart')
        .timeout(const Duration(seconds: 90));
    if (map == null) {
      throw PlatformException(code: 'projection-failed', message: '原生侧没有返回授权状态');
    }
    return PhoneScreenCaptureState(
      supported: map['supported'] == true,
      active: map['active'] == true,
    );
  }

  /// 停止保持中的录屏授权（释放 projection、停掉前台服务与常驻通知）。
  Future<PhoneScreenCaptureState> screenCaptureStop() async {
    final map = await channel
        .invokeMapMethod<String, dynamic>('screenCaptureStop')
        .timeout(const Duration(seconds: 5));
    if (map == null) {
      return const PhoneScreenCaptureState(supported: true, active: false);
    }
    return PhoneScreenCaptureState(
      supported: map['supported'] == true,
      active: map['active'] == true,
    );
  }

  /// 受保护名单整体写入（覆盖，不是追加）。
  ///
  /// 语义是「页面拿到一份可增删的列表，保存时发完整名单」：追加式接口会把
  /// 「移除」变成一次协议变更。空名单原生侧会拒绝并抛 [PlatformException]。
  Future<PhoneControlStatus> setProtectedApps(List<String> packages) async {
    final map = await channel
        .invokeMapMethod<String, dynamic>('phoneProtectedSet', <String, dynamic>{
      'packages': packages,
    }).timeout(const Duration(seconds: 8));
    if (map == null) throw PlatformException(code: 'phone-protected', message: '原生侧没有返回新状态');
    return PhoneControlStatus.fromMap(map);
  }
}

/// `screenCaptureStatus/Start/Stop` 的返回形状。
class PhoneScreenCaptureState {
  /// 这个系统版本是否有 MediaProjection（API 21+）。
  final bool supported;

  /// 保持授权是否处于激活状态。
  final bool active;

  const PhoneScreenCaptureState({required this.supported, required this.active});
}
