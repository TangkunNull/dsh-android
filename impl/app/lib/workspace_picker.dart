/// 工作区目录选择：`ai.dsh/host` 的 `pickDirectory` + 把失败原因翻成人话。
///
/// ## 为什么需要一层 Dart 封装
///
/// 原生侧回的是**一个 map**（不是 `PlatformException`）：取消不是错误，失败也要
/// 带 `treeId` 才能说清「哪个位置解析不了」。把它翻成 [WorkspacePickResult] 之后，
/// 调用方（会话列表 / 对话页）只需要判断 [WorkspacePickResult.ok] 与
/// [WorkspacePickResult.failureText]，不必知道字段名。
///
/// ## SAF 的现实（写在这里，免得以后重新踩）
///
/// `ACTION_OPEN_DOCUMENT_TREE` 只给 `content://` URI，而 DSH 要真实路径：会话的
/// `cwd`、终端 `cd`、fs 工具、ripgrep 全按路径工作。原生侧把 treeId 换算成
/// `/storage/emulated/0/…` 之后**当场用 `canRead/canWrite` 验证**。Android 10 起
/// 应用沙箱（scoped storage）不允许用真实路径访问共享存储，所以「选了外部目录却
/// 回 `path-unresolvable`」是**常态**而不是 bug —— 但它**不是死路**：授予
/// 「所有文件访问权限」（API 30+ `MANAGE_EXTERNAL_STORAGE`，API 28/29
/// `WRITE_EXTERNAL_STORAGE` + `requestLegacyExternalStorage=true`）之后，同一个
/// 目录就能读写。所以失败文案要给「授予权限」这条路，而不只是「换个目录」；
/// 开启入口在原生侧 `ai.dsh/host` 的 `allFilesAccess` / `requestAllFilesAccess`
/// （封装见下方 [WorkspacePicker.allFilesAccess] /
/// [WorkspacePicker.requestAllFilesAccess]，流程在 `session_list.dart` 的
/// `_addWorkspace`）。
library workspace_picker;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// 失败原因码（与 `TreePaths` / `HostChannel` 的字符串逐字一致）。
class WorkspacePickReason {
  /// 卷没挂载：网络盘、云盘、拔掉的存储卡。
  static const String unknownVolume = 'unknown-volume';

  /// treeId 本身不成立（没有卷分隔符、含 `..`、空串）。
  static const String invalidPath = 'invalid-path';

  /// 映射出来了，但真实路径读不了 / 写不了。
  static const String unresolvable = 'path-unresolvable';
}

/// 一次选择的结果。
class WorkspacePickResult {
  /// 拿到了可读写的真实路径。
  final bool ok;

  /// 用户取消了（不是错误，界面不该报红）。
  final bool cancelled;

  /// 目录的真实路径（[ok] 时才有）。
  final String? path;

  /// 原始 treeId，失败时用来指认「是哪个位置」。
  final String treeId;

  /// 失败原因码，见 [WorkspacePickReason]。
  final String reason;

  /// 原生侧给的中文说明（可能为空）。
  final String message;

  const WorkspacePickResult({
    required this.ok,
    required this.cancelled,
    required this.path,
    required this.treeId,
    required this.reason,
    required this.message,
  });

  static const WorkspacePickResult cancelledResult = WorkspacePickResult(
    ok: false,
    cancelled: true,
    path: null,
    treeId: '',
    reason: '',
    message: '',
  );

  factory WorkspacePickResult.fromMap(Map<String, dynamic>? map) {
    if (map == null) return cancelledResult;
    final ok = map['ok'] == true;
    final path = map['path'];
    return WorkspacePickResult(
      ok: ok,
      cancelled: map['cancelled'] == true,
      path: ok && path is String && path.isNotEmpty ? path : null,
      treeId: map['treeId'] is String ? map['treeId'] as String : '',
      reason: map['reason'] is String ? map['reason'] as String : '',
      message: map['message'] is String ? map['message'] as String : '',
    );
  }

  /// 能不能把「所有文件访问权限」当成失败的解释。
  ///
  /// 两条：
  ///   * `path-unresolvable` —— 路径映射出来了，但真实路径读不了 / 写不了。
  ///     这就是 scoped storage 拦住的形态（`canRead/canWrite` 不过），授了全盘
  ///     权限就通了；
  ///   * `unknown-volume` 且卷是**本机卷**（`primary:` / `home:`，见原生
  ///     `TreePaths`）—— 内部存储卷在 `StorageManager` 里没挂载点。网络盘 / 云盘
  ///     / 拔掉的卡不算：那种情况授什么权限都读不到。
  bool get isAccessBlocked {
    if (ok || cancelled) return false;
    if (reason == WorkspacePickReason.unresolvable) return true;
    if (reason == WorkspacePickReason.unknownVolume) {
      final colon = treeId.indexOf(':');
      if (colon <= 0) return false;
      final volume = treeId.substring(0, colon).toLowerCase();
      return volume == 'primary' || volume == 'home';
    }
    return false;
  }

  /// 给用户看的一句话。**成功与取消都返回 null**（这两种情况不该有红线）。
  ///
  /// 三档文案的取舍：
  /// * `path-unresolvable` —— 说清「应用读不了」并给出两条出路：换到内部存储
  ///   的目录，或者授予「所有文件访问权限」（Android 10+ 的常态，所以它必须
  ///   是最不吓人的一句）；
  /// * `unknown-volume` —— 用户选到了网络盘/云盘/已拔出的卡，能自己换一个位置；
  /// * `invalid-path` —— 系统给了个解析不了的东西，重新选一次通常就好了，
  ///   把 treeId 一起说出来（用户截图时能带给我们）。
  String? get failureText {
    if (ok || cancelled) return null;
    switch (reason) {
      case WorkspacePickReason.unresolvable:
        return message.isNotEmpty
            ? message
            : '该位置无法被应用直接访问，请选择内部存储下的目录，或授予「所有文件访问权限」';
      case WorkspacePickReason.unknownVolume:
        return message.isNotEmpty
            ? message
            : '这个位置不在本机可访问的存储上（网络盘、云盘或已移除的存储卡都不行），请选择内部存储下的目录';
      case WorkspacePickReason.invalidPath:
        return message.isNotEmpty
            ? message
            : '系统返回的目录标识无法解析${treeId.isEmpty ? '' : '（$treeId）'}，请重新选择一次';
      default:
        if (message.isNotEmpty) return message;
        return '选择目录失败${treeId.isEmpty ? '' : '（$treeId）'}';
    }
  }
}

/// 「所有文件访问权限」的当前状态（`ai.dsh/host` 的 `allFilesAccess` 回包）。
///
/// 原生侧回 `{granted, mode, api}`：
///
///   * `mode: 'manager'` —— API ≥ 30，看 `Environment.isExternalStorageManager()`；
///   * `mode: 'runtime'` —— API < 30，看运行时存储权限是否已授予；
///   * `mode: 'unknown'` / `api == 0` —— 没有这条通道（桌面 / 测试 / 旧版原生壳）。
///
/// 没有通道时 [granted] 是 **true**：那条路本来就没有 scoped storage 这回事，
/// 桌面与 widget 测试也不该被一道权限弹框挡住。
class AllFilesAccess {
  final bool granted;

  /// `manager`（API ≥ 30）/ `runtime`（API < 30）/ `unknown`（通道不在）。
  final String mode;

  /// 设备 API 级别（0 = 不知道）。
  final int api;

  const AllFilesAccess({required this.granted, this.mode = 'unknown', this.api = 0});

  /// 通道不在时的默认值：当成已授权，不阻塞流程。
  static const AllFilesAccess notApplicable = AllFilesAccess(granted: true);

  factory AllFilesAccess.fromMap(Map<String, dynamic>? map) {
    if (map == null) return notApplicable;
    final mode = map['mode'];
    final api = map['api'];
    return AllFilesAccess(
      granted: map['granted'] == true,
      mode: mode is String && mode.isNotEmpty ? mode : 'unknown',
      api: api is num ? api.toInt() : 0,
    );
  }

  @override
  String toString() => 'AllFilesAccess(granted=$granted, mode=$mode, api=$api)';
}

/// `ai.dsh/host` 上的 `pickDirectory`。
///
/// 通道不存在（桌面 / `flutter test`）或原生侧报错都变成一条**可读原因的失败**，
/// 不抛异常：目录选择是用户点出来的一次交互，异常会让调用方要么红屏、要么写一层
/// 没人维护的 try/catch。
///
/// **不加 `.timeout()`**（两条理由）：① 用户可能在选择器里翻好几分钟，任何固定
/// 超时都会在他还在选的时候把这次操作判死；② 没有实现的通道会给出一个永不完成的
/// Future，`.timeout` 在 `flutter_test` 的 fake 时钟里会留下 pending Timer，
/// 让所有 pump 过调用方的测试在 teardown 报错。
class WorkspacePicker {
  const WorkspacePicker({this.channel = const MethodChannel('ai.dsh/host')});

  final MethodChannel channel;

  /// 弹出系统目录选择器。**必须在前台调用**（原生侧用 Activity 起 Intent）。
  Future<WorkspacePickResult> pick() async {
    try {
      final map = await channel.invokeMapMethod<String, dynamic>('pickDirectory');
      return WorkspacePickResult.fromMap(map);
    } on MissingPluginException {
      return const WorkspacePickResult(
        ok: false,
        cancelled: false,
        path: null,
        treeId: '',
        reason: '',
        message: '当前平台没有目录选择器（只有 Android 应用内可用）',
      );
    } on PlatformException catch (e) {
      return WorkspacePickResult(
        ok: false,
        cancelled: false,
        path: null,
        treeId: '',
        reason: e.code,
        message: e.message ?? '打不开目录选择器',
      );
    }
  }

  /// 查「所有文件访问权限」授没授。
  ///
  /// 通道不在（`MissingPluginException`）或回 null 都当**已授予**：桌面与测试
  /// 没有 scoped storage 这回事，不该被一道权限弹框挡住；旧版原生壳同样不该
  /// 因为不认识这个方法就卡死选目录流程。
  Future<AllFilesAccess> allFilesAccess() async {
    try {
      final map = await channel.invokeMapMethod<String, dynamic>('allFilesAccess');
      return AllFilesAccess.fromMap(map);
    } on MissingPluginException {
      return AllFilesAccess.notApplicable;
    } on PlatformException {
      // 原生侧读不到状态（极少见）时不要卡住用户：当成已授权，让他去选。
      return AllFilesAccess.notApplicable;
    }
  }

  /// 拉起「所有文件访问权限」的授予入口。
  ///
  /// 原生侧：API ≥ 30 打开 `ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION`，
  /// API < 30 弹运行时权限申请。返回值是**是否成功拉起**（API < 30 时是授权
  /// 结果本身）—— `true` 之后仍要等 App 回到前台再查一次 [allFilesAccess]，
  /// 因为系统页里的授权结果不会从这里回包。
  Future<bool> requestAllFilesAccess() async {
    try {
      final ok = await channel.invokeMethod<bool>('requestAllFilesAccess');
      return ok == true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
}

/// 目录选择失败时的一行提示（可重试）。
///
/// 单独做成 widget 而不是让每个调用点自己拼 `Text`：这句话在三处出现（会话列表
/// 的「添加工作区」、对话页的工作区入口、未来的首次引导），而「失败原因是
/// 什么、要不要给重试」的判断只该有一份。颜色用主题的三级/警示色，不写死。
class WorkspacePickFailureNotice extends StatelessWidget {
  final WorkspacePickResult result;
  final VoidCallback? onRetry;

  const WorkspacePickFailureNotice({super.key, required this.result, this.onRetry});

  @override
  Widget build(BuildContext context) {
    final text = result.failureText;
    if (text == null) return const SizedBox.shrink();
    final theme = Theme.of(context);
    return Container(
      key: const Key('workspace-pick-failure'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: theme.colorScheme.errorContainer.withOpacity(0.35),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.folder_off_outlined, size: 16, color: theme.colorScheme.error),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              key: const Key('workspace-pick-failure-text'),
              style: TextStyle(
                fontSize: 12,
                height: 1.5,
                color: theme.colorScheme.onErrorContainer,
              ),
            ),
          ),
          if (onRetry != null)
            TextButton(
              key: const Key('workspace-pick-retry'),
              onPressed: onRetry,
              child: const Text('重新选择'),
            ),
        ],
      ),
    );
  }
}
