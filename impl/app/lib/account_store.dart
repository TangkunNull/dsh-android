// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

/// 账号状态的数据源（侧栏左下角的头像 / 菜单读它）。
///
/// 壳层里需要账号信息的地方有两处：设置页的「账号与余额」分区（它自己有一份
/// 完整的读 + 登录流程）与侧栏左下角的启动器（上游 `settings.launcher` 位置的
/// `AccountMenu`，见
/// `impl/node_modules/@deepseek-ai/dsh-client-ui-settings-account/lib/client.js:1795`
/// 起的 `AccountMenu` 函数）。这一层只做后者需要的那点事：读一次
/// `account/getState` +（已登录时）`account/getProfile`，并提供 `signOut`。
///
/// 与 `archive_store.dart` 的 `ArchiveStore` 同一个模式：继承 [ChangeNotifier]，
/// 谁拥有谁传下来，写操作成功后把状态整体替换再通知 —— 不做局部合并（合并过的
/// 状态没人说得清是哪一版）。
library account_store;

import 'package:flutter/foundation.dart';

import 'account_client.dart';
import 'harness_client.dart';
import 'unix_bridge.dart' show HarnessCommandError;

/// 把桥/后端的错误翻成一句可读原因（与 `archive_store.dart` 的口径一致）。
String describeAccountError(Object error) {
  if (error is HarnessCommandError) {
    final message = error.message.trim();
    return message.isEmpty ? error.code : '${error.code}: $message';
  }
  return '$error';
}

/// 一次账号写操作（退出登录）的结果。
class AccountOpResult {
  final bool ok;
  final String? error;

  const AccountOpResult._(this.ok, this.error);

  const AccountOpResult.success() : this._(true, null);

  const AccountOpResult.failure(String message) : this._(false, message);
}

/// 侧栏账号状态的持有者。
class AccountStore extends ChangeNotifier {
  AccountStore(this._bridge);

  /// null 表示这个形态没有内嵌运行时（桌面预览 / 某些测试）：账号按「未登录」
  /// 处理，菜单里只剩「设置」，登录 / 退出都不可点。
  final HarnessBridge? _bridge;

  AccountView _view = AccountView.signedOut;
  AccountProfile? _profile;
  bool _loaded = false;
  bool _disposed = false;
  String? _loadError;
  bool _busy = false;

  AccountView get view => _view;

  /// 展示用资料（`getProfile` 的结果）。未登录、没读到或平台回 null 时为 null。
  AccountProfile? get profile => _profile;

  /// 这个形态有没有账号数据源。
  bool get supported => _bridge != null;

  /// 是否已经尝试读过一次（成功或失败都算）。
  bool get loaded => _loaded;

  /// 正在读 / 正在退出登录（挡住重复点击）。
  bool get busy => _busy;

  /// 读状态失败的原因（成功或还没读时为 null）。
  String? get loadError => _loadError;

  /// 是否已登录。口径同 [AccountView.signedIn]（除 `signed-out` 之外都算）。
  bool get signedIn => _view.signedIn;

  /// 头像地址。没有就是 null —— 界面回落到用户图标。
  String? get avatarUrl {
    final url = _profile?.avatarUrl;
    return (url == null || url.isEmpty) ? null : url;
  }

  /// 宽栏上显示的名字：`profile.name ?? profile.contact ?? '已登录'`。
  ///
  /// 上游 `AccountMenu` 里就是这一条（`profile.value.name ?? profile.value.contact
  /// ?? t("signedIn")`，client.js:1832）：资料还没读到 / 平台回 null 时也不能显示
  /// 空白，否则头像右边会是一条空行。
  String get displayName {
    final p = _profile;
    final name = p?.name?.trim() ?? '';
    if (name.isNotEmpty) return name;
    final contact = p?.contact?.trim() ?? '';
    if (contact.isNotEmpty) return contact;
    return '已登录';
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// 读一次状态与资料。
  ///
  /// 失败**不抛**：原因记进 [loadError]，状态回到「未登录」—— 侧栏照常显示
  /// 省略号 + 「更多」，不因为一次账号读取失败就让整个侧栏错乱。
  Future<void> load() async {
    final bridge = _bridge;
    if (bridge == null) {
      _view = AccountView.signedOut;
      _profile = null;
      _loaded = true;
      _loadError = null;
      _notify();
      return;
    }
    final client = AccountClient(bridge);
    try {
      final view = await client.getState();
      AccountProfile? profile;
      if (view.signedIn) {
        // 资料是**附加**信息：它失败不该把「已登录」翻成「未登录」，所以单独
        // 一层 try —— 名字会退回「已登录」，头像退回用户图标。
        try {
          profile = await client.getProfile();
        } catch (_) {
          profile = null;
        }
      }
      _view = view;
      _profile = profile;
      _loaded = true;
      _loadError = null;
    } catch (error) {
      _view = AccountView.signedOut;
      _profile = null;
      _loaded = true;
      _loadError = describeAccountError(error);
    }
    _notify();
  }

  /// 退出登录。成功时本地状态立刻回到未登录（不等下一次 [load]）。
  Future<AccountOpResult> signOut() async {
    final bridge = _bridge;
    if (bridge == null) {
      return const AccountOpResult.failure('没有连接运行时，无法退出登录');
    }
    if (_busy) return const AccountOpResult.failure('正在处理，请稍候');
    _busy = true;
    _notify();
    try {
      final view = await AccountClient(bridge).signOut();
      _view = view;
      _profile = null;
      _loaded = true;
      _loadError = null;
      _busy = false;
      _notify();
      return const AccountOpResult.success();
    } catch (error) {
      _busy = false;
      _notify();
      return AccountOpResult.failure(describeAccountError(error));
    }
  }
}
