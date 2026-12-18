/// 「完整国际化数据」的读写入口，走 `ai.dsh/host` 的四个方法。
///
/// 这一层只做**通道调用 + 类型收窄**，业务判断（要不要显示、按钮该不该禁用）
/// 全在设置页。与 [PhoneControlClient] 同一分工：原生侧的 `IcuData` 才知道
/// filesDir、线程、校验，Dart 侧只需要一个能显示的快照。
///
/// 为什么状态要轮询而不是流：安装是一条「12.8 MB 下载 → 33 MB 解包 → 校验」
/// 的后台任务，原生侧用的是 `MethodChannel`（没有事件流），而 Flutter 侧要的
/// 只是「百分比 + 阶段」两个数字。轮询 500ms 的代价远小于为它开一条
/// `EventChannel` 并为此维护生命周期。
library icu_data_client;

import 'package:flutter/services.dart';

/// 字节数 → 人能读的大小（MB，一位小数）。
///
/// 用 1 MiB = 1048576：安装包与设置页里其它「体积」都用这个口径
/// （见 `settings_perf.dart` 的解包体积），两处不能一个用 1000 一个用 1024。
String formatIcuBytes(int bytes) {
  if (bytes <= 0) return '0 MB';
  const mib = 1024 * 1024;
  if (bytes < mib) return '${(bytes / 1024).toStringAsFixed(0)} KB';
  return '${(bytes / mib).toStringAsFixed(1)} MB';
}

/// 数据包的当前状态。字段名与原生 `IcuData.status()` 的回包一一对应。
class IcuStatus {
  /// 数据文件在不在（不保证有效）。
  final bool installed;

  /// 在 `filesDir/icu/icudt78l.dat` 且校验通过 —— **只有这时运行时才会用它**。
  final bool valid;

  final int sizeBytes;
  final String path;

  /// `idle` / `downloading` / `extracting` / `verifying` / `failed`。
  final String phase;

  /// 下载百分比 0..100（解包与校验阶段停在 100）。
  final int progress;

  /// 失败原因（中文，可直接显示）。空串 = 没有错误。
  final String error;

  /// 装了但校验不过的原因。空串 = 没有这个问题。
  final String reason;

  /// 校验通过时它服务的是哪一版 ICU（`78.3`）。
  final String version;

  const IcuStatus({
    required this.installed,
    required this.valid,
    required this.sizeBytes,
    required this.path,
    required this.phase,
    required this.progress,
    required this.error,
    required this.reason,
    required this.version,
  });

  /// 通道不存在（桌面 / `flutter test`）时的值。与 `installed:false` 的区别在
  /// 于 [available]：设置页据此显示「未接入」而不是「未安装」。
  static const IcuStatus unavailable = IcuStatus(
    installed: false,
    valid: false,
    sizeBytes: 0,
    path: '',
    phase: 'unavailable',
    progress: 0,
    error: '',
    reason: '',
    version: '',
  );

  bool get available => phase != 'unavailable';

  /// 后台任务在跑（三种阶段）。按钮要换成「取消」。
  bool get busy => phase == 'downloading' || phase == 'extracting' || phase == 'verifying';

  bool get failed => phase == 'failed';

  factory IcuStatus.fromMap(Map<String, dynamic> map) {
    int asInt(Object? v) => v is int ? v : (v is num ? v.toInt() : 0);
    String asString(Object? v) => v is String ? v : '';
    return IcuStatus(
      installed: map['installed'] == true,
      valid: map['valid'] == true,
      sizeBytes: asInt(map['sizeBytes']),
      path: asString(map['path']),
      phase: asString(map['phase']).isEmpty ? 'idle' : asString(map['phase']),
      progress: asInt(map['progress']).clamp(0, 100),
      error: asString(map['error']),
      reason: asString(map['reason']),
      version: asString(map['version']),
    );
  }

  /// 「已安装（31.6 MB）」/「未安装（约 31 MB）」。
  ///
  /// 未安装时的「约 31 MB」是**下载后的体积**（解出来的 dat 约 31.6 MiB），
  /// 不是下载流量（zip 12.8 MB）—— 用户关心的是装完占多少空间。
  String get sizeLabel =>
      installed ? formatIcuBytes(sizeBytes) : '约 31 MB';

  /// 下载/解包进行中的那行字。`null` = 没在跑。
  String? get phaseLabel {
    switch (phase) {
      case 'downloading':
        return progress > 0 ? '正在下载 $progress%' : '正在连接';
      case 'extracting':
        return '正在解包';
      case 'verifying':
        return '正在校验';
      default:
        return null;
    }
  }
}

/// `ai.dsh/host` 上 ICU 数据包的四条命令。
///
/// 通道异常（`MissingPluginException` / 平台错误）一律回 [IcuStatus.unavailable]，
/// 不抛给 UI：设置页在桌面与测试里也会被 pump，那里没有原生侧，「不适用」是
/// 正确答案，而不是一个红屏。
///
/// **这里刻意不加 `.timeout()`**：`MethodChannel` 在没有实现的环境里（`flutter_test`
/// 的默认 messenger 就是）返回一个**永不完成**的 Future，而 `.timeout` 会在
/// fake_async 的时钟里留下一个 pending Timer —— 每一个 pump 过设置页的测试都会在
/// teardown 报「A Timer is still pending」。真机上通道一定存在，所以这个代价
/// 换不来任何东西；卡住的风险由调用方（设置页只在 initState 读一次）承担。
class IcuDataClient {
  const IcuDataClient({this.channel = const MethodChannel('ai.dsh/host')});

  final MethodChannel channel;

  /// 读快照。
  Future<IcuStatus> read() => _call('icuStatus');

  Future<IcuStatus> install() => _call('icuInstall');

  /// 删除已安装的数据。
  ///
  /// 与其它三个方法**不同**：`PlatformException` 原样抛给调用方。删不掉的原因
  /// （文件被运行时占用、ROM 不给删）必须让用户看见 —— 静默回 `unavailable`
  /// 会让设置页显示「不适用」，而用户刚刚明明点了「删除」。
  Future<IcuStatus> remove() async {
    try {
      final map = await channel.invokeMapMethod<String, dynamic>('icuRemove');
      if (map == null) return IcuStatus.unavailable;
      return IcuStatus.fromMap(map);
    } on MissingPluginException {
      return IcuStatus.unavailable;
    }
  }

  /// 取消下载。返回**取消之后**的状态（被打断时 phase 会回到 `idle`）。
  Future<IcuStatus> cancel() async {
    try {
      final map = await channel.invokeMapMethod<String, dynamic>('icuCancel');
      final status = map?['status'];
      if (status is Map) return IcuStatus.fromMap(status.cast<String, dynamic>());
      return IcuStatus.unavailable;
    } on MissingPluginException {
      return IcuStatus.unavailable;
    } on PlatformException {
      return IcuStatus.unavailable;
    }
  }

  Future<IcuStatus> _call(String method) async {
    try {
      final map = await channel.invokeMapMethod<String, dynamic>(method);
      if (map == null) return IcuStatus.unavailable;
      return IcuStatus.fromMap(map);
    } on MissingPluginException {
      return IcuStatus.unavailable;
    } on PlatformException {
      return IcuStatus.unavailable;
    }
  }
}
