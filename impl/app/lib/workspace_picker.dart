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
/// 回 `path-unresolvable`」是**预期结果**，不是 bug —— 界面该显示可读原因，而不是
/// 弹一个「未知错误」。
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

  /// 给用户看的一句话。**成功与取消都返回 null**（这两种情况不该有红线）。
  ///
  /// 三档文案的取舍：
  /// * `path-unresolvable` —— 说清「应用读不了」并指向唯一可行的落点。这是
  ///   Android 10+ 的常态（scoped storage），所以它必须是最不吓人的一句；
  /// * `unknown-volume` —— 用户选到了网络盘/云盘/已拔出的卡，能自己换一个位置；
  /// * `invalid-path` —— 系统给了个解析不了的东西，重新选一次通常就好了，
  ///   把 treeId 一起说出来（用户截图时能带给我们）。
  String? get failureText {
    if (ok || cancelled) return null;
    switch (reason) {
      case WorkspacePickReason.unresolvable:
        return message.isNotEmpty
            ? message
            : '该位置无法被应用直接访问，请选择内部存储下的目录';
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
