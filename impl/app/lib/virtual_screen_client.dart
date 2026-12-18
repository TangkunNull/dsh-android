// SPDX-License-Identifier: AGPL-3.0-only
/// 虚拟屏（小窗）的通道客户端与数据模型。
///
/// 和 [PhoneControlClient] 同一个通道（`ai.dsh/host`），但**分开一个文件**：那一份
/// 是「模型能不能操作手机」的开关状态（`phone-settings.json`），这一份是「有没有
/// 一条 shell 通道 + 小窗开没开」。合在一起会让「关掉手机助手总开关」顺带弄坏
/// 小窗的状态解析，而这两件事在原生侧本来就是两套存储。
///
/// 所有方法都只做两件事：调通道 + 把 `Map` 收窄成模型。业务判断在页面里。
library virtual_screen_client;

import 'dart:async';

import 'package:flutter/services.dart';

/// shell 通道的种类。[kind] 是原生侧给的稳定字符串。
class ShellKind {
  static const String shizuku = 'shizuku';
  static const String adb = 'adb';
  static const String none = 'none';
}

/// `shellStatus` 的快照。
class ShellStatus {
  /// `shizuku` / `adb` / `none`。**只有这个字段**代表「现在能不能用」。
  final String kind;

  /// kind != none 的便捷判断。
  final bool available;

  /// 不可用时给用户看的配置指引（原生侧写好的中文）。
  final String hint;

  /// Shizuku 服务在不在跑（装没装、启动没启动）。
  final bool shizukuRunning;

  /// 本应用是否已获得 Shizuku 授权。
  final bool shizukuGranted;

  /// 用户拒绝过且系统会展示理由（此时只能引导用户去 Shizuku 应用里手动授权）。
  final bool shizukuRationale;

  /// 无线调试是否配对过（上一次操作的结果，不是实时握手）。
  final bool adbPaired;

  /// 无线调试当前是否连着（同上）。
  final bool adbConnected;

  /// 上次用的连接端口，便于用户核对（配对端口不保存）。
  final int adbConnectPort;

  const ShellStatus({
    required this.kind,
    required this.available,
    required this.hint,
    required this.shizukuRunning,
    required this.shizukuGranted,
    required this.shizukuRationale,
    required this.adbPaired,
    required this.adbConnected,
    required this.adbConnectPort,
  });

  /// 通道不可用（桌面/测试/或真的没配）。`kind=none` 但 `hint` 为空 ——
  /// 页面据此显示通用的两条引导。
  static const ShellStatus unavailable = ShellStatus(
    kind: ShellKind.none,
    available: false,
    hint: '',
    shizukuRunning: false,
    shizukuGranted: false,
    shizukuRationale: false,
    adbPaired: false,
    adbConnected: false,
    adbConnectPort: 0,
  );

  factory ShellStatus.fromMap(Map<String, dynamic> map) {
    final shizuku = _map(map['shizuku']);
    final adb = _map(map['adb']);
    return ShellStatus(
      kind: _oneOf(map['kind'], const [ShellKind.shizuku, ShellKind.adb], ShellKind.none),
      available: map['available'] == true,
      hint: map['hint'] is String ? map['hint'] as String : '',
      shizukuRunning: shizuku['running'] == true,
      shizukuGranted: shizuku['granted'] == true,
      shizukuRationale: shizuku['rationale'] == true,
      adbPaired: adb['paired'] == true,
      adbConnected: adb['connected'] == true,
      adbConnectPort: adb['connectPort'] is int ? adb['connectPort'] as int : 0,
    );
  }

  static Map<String, dynamic> _map(Object? value) =>
      value is Map ? value.map((k, v) => MapEntry(k.toString(), v)) : const <String, dynamic>{};

  static String _oneOf(Object? value, List<String> allowed, String fallback) {
    if (value is String && allowed.contains(value)) return value;
    return fallback;
  }
}

/// 当前小窗的信息。`open=false` 时其余字段无意义。
class VirtualScreenInfo {
  final bool open;
  final String package;
  final int displayId;
  final int width;
  final int height;
  final int dpi;

  /// `public` / `private`。私有屏可能只有黑帧，页面要提示。
  final String displayPath;

  /// 有没有拿到过第一帧。
  final bool hasFrame;

  const VirtualScreenInfo({
    required this.open,
    required this.package,
    required this.displayId,
    required this.width,
    required this.height,
    required this.dpi,
    required this.displayPath,
    required this.hasFrame,
  });

  static const VirtualScreenInfo closed = VirtualScreenInfo(
    open: false,
    package: '',
    displayId: 0,
    width: 0,
    height: 0,
    dpi: 0,
    displayPath: '',
    hasFrame: false,
  );

  factory VirtualScreenInfo.fromMap(Map<String, dynamic> map) {
    int intOf(Object? value) => value is int ? value : 0;
    return VirtualScreenInfo(
      open: map['open'] == true,
      package: map['package'] is String ? map['package'] as String : '',
      displayId: intOf(map['displayId']),
      width: intOf(map['width']),
      height: intOf(map['height']),
      dpi: intOf(map['dpi']),
      displayPath: map['displayPath'] is String ? map['displayPath'] as String : '',
      hasFrame: map['hasFrame'] == true,
    );
  }

  /// 私有屏的提示：能开但可能没画面。这句不是免责声明，是用户唯一能看到的解释。
  bool get mayBeBlank => open && displayPath == 'private';
}

/// 应用选择器的一项。
class PhoneAppEntry {
  final String name;
  final String package;

  const PhoneAppEntry({required this.name, required this.package});

  @override
  bool operator ==(Object other) => other is PhoneAppEntry && other.package == package;

  @override
  int get hashCode => package.hashCode;

  @override
  String toString() => name;
}

/// 截图保存结果。
class VirtualShot {
  final String path;
  final int bytes;
  final int width;
  final int height;

  const VirtualShot({required this.path, required this.bytes, required this.width, required this.height});

  factory VirtualShot.fromMap(Map<String, dynamic> map) {
    int intOf(Object? value) => value is int ? value : 0;
    return VirtualShot(
      path: map['path'] is String ? map['path'] as String : '',
      bytes: intOf(map['bytes']),
      width: intOf(map['width']),
      height: intOf(map['height']),
    );
  }
}

/// `ai.dsh/host` 上虚拟屏相关的方法。
///
/// 异常**不吞**：页面要把「配对失败」「启动失败」的原因显示出来。只有
/// `MissingPluginException`（桌面/测试环境没有原生实现）在 [shellStatus] 里被
/// 归一成 [ShellStatus.unavailable] —— 那种情况页面本来就要显示配置引导。
class VirtualScreenClient {
  const VirtualScreenClient({this.channel = const MethodChannel('ai.dsh/host')});

  final MethodChannel channel;

  /// 读通道状态。没有原生实现时返回 [ShellStatus.unavailable]（页面显示引导）。
  Future<ShellStatus> shellStatus() async {
    try {
      final map = await channel
          .invokeMapMethod<String, dynamic>('shellStatus')
          .timeout(const Duration(seconds: 5));
      if (map == null) return ShellStatus.unavailable;
      return ShellStatus.fromMap(map);
    } on MissingPluginException {
      return ShellStatus.unavailable;
    } on TimeoutException {
      return ShellStatus.unavailable;
    } on PlatformException {
      return ShellStatus.unavailable;
    }
  }

  /// 请求 Shizuku 授权并**等结果**（原生侧最多等 60 秒）。
  ///
  /// 返回的是等待之后的状态：用户点了同意这里就是 `available=true`，
  /// 所以页面不需要自己轮询，也不会出现「点了同意仍显示未授权」。
  Future<ShellStatus> requestShizuku() async {
    final map = await channel
        .invokeMapMethod<String, dynamic>('shizukuRequest')
        .timeout(const Duration(seconds: 70));
    if (map == null) return ShellStatus.unavailable;
    return ShellStatus.fromMap(map);
  }

  /// 无线调试配对 + 连接。两个端口分开传，因为它们是两个不同的端口。
  Future<ShellStatus> adbPair({
    required String code,
    required int pairPort,
    required int connectPort,
  }) async {
    final map = await channel.invokeMapMethod<String, dynamic>('adbPair', <String, dynamic>{
      'code': code,
      'pairPort': pairPort,
      'connectPort': connectPort,
    }).timeout(const Duration(seconds: 40));
    if (map == null) return ShellStatus.unavailable;
    return ShellStatus.fromMap(map);
  }

  /// 断开并清空配对状态。
  Future<ShellStatus> adbReset() async {
    final map = await channel
        .invokeMapMethod<String, dynamic>('adbReset')
        .timeout(const Duration(seconds: 10));
    if (map == null) return ShellStatus.unavailable;
    return ShellStatus.fromMap(map);
  }

  /// 可启动应用列表（受保护应用不在其中）。
  Future<List<PhoneAppEntry>> apps() async {
    final map = await channel
        .invokeMapMethod<String, dynamic>('phoneApps')
        .timeout(const Duration(seconds: 10));
    final raw = map?['apps'];
    if (raw is! List) return const <PhoneAppEntry>[];
    return raw
        .whereType<Map>()
        .map((entry) => PhoneAppEntry(
              name: entry['name'] is String ? entry['name'] as String : '${entry['package'] ?? ''}',
              package: entry['package'] is String ? entry['package'] as String : '',
            ))
        .where((entry) => entry.package.isNotEmpty)
        .toList(growable: false);
  }

  /// 打开小窗。[app] 可以是包名或应用名（原生侧按同一套规则解析）。
  Future<VirtualScreenInfo> open({
    required String app,
    int? width,
    int? height,
    int? dpi,
  }) async {
    final map = await channel.invokeMapMethod<String, dynamic>('virtualOpen', <String, dynamic>{
      'app': app,
      if (width != null) 'width': width,
      if (height != null) 'height': height,
      if (dpi != null) 'dpi': dpi,
    }).timeout(const Duration(seconds: 45));
    return map == null ? VirtualScreenInfo.closed : VirtualScreenInfo.fromMap(map);
  }

  /// 关闭小窗。
  Future<void> close() async {
    await channel.invokeMethod<bool>('virtualClose').timeout(const Duration(seconds: 10));
  }

  /// 当前小窗状态（页面回到前台时刷新用）。
  Future<VirtualScreenInfo> status() async {
    final map = await channel
        .invokeMapMethod<String, dynamic>('virtualStatus')
        .timeout(const Duration(seconds: 5));
    return map == null ? VirtualScreenInfo.closed : VirtualScreenInfo.fromMap(map);
  }

  Future<void> tap(double x, double y) async {
    await channel.invokeMethod<bool>('virtualTap', <String, dynamic>{'x': x, 'y': y})
        .timeout(const Duration(seconds: 15));
  }

  Future<void> swipe(double x1, double y1, double x2, double y2, {int durationMs = 300}) async {
    await channel
        .invokeMethod<bool>('virtualSwipe', <String, dynamic>{
          'x1': x1,
          'y1': y1,
          'x2': x2,
          'y2': y2,
          'durationMs': durationMs,
        })
        .timeout(const Duration(seconds: 15));
  }

  /// 往小窗里当前焦点的输入框写文本。
  ///
  /// ASCII 走 `input --display` 快路径；中文/emoji 由内置的「DSH 输入法」提交
  /// （原生侧会自动切换输入法再切回）。失败码 `ime-unavailable` 表示用户还没在
  /// 系统设置里启用 DSH 输入法，`ime-commit-timeout` 表示小窗没有拿到输入焦点。
  /// 启用入口在「设置 → 手机助手 → 高级 → 中文输入」。
  Future<void> text(String value) async {
    await channel.invokeMethod<bool>('virtualText', <String, dynamic>{'text': value})
        .timeout(const Duration(seconds: 15));
  }

  Future<void> key(String name) async {
    await channel.invokeMethod<bool>('virtualKey', <String, dynamic>{'key': name})
        .timeout(const Duration(seconds: 15));
  }

  /// 把当前帧存进相册，返回展示用路径。
  Future<VirtualShot> screenshot() async {
    final map = await channel
        .invokeMapMethod<String, dynamic>('virtualScreenshot')
        .timeout(const Duration(seconds: 20));
    if (map == null) throw PlatformException(code: 'virtual-screenshot', message: '原生侧没有返回保存结果');
    return VirtualShot.fromMap(map);
  }
}
