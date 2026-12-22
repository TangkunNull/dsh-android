// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

/// 侧栏左下角的账号启动器（上游 `settings.launcher` 位置的 `AccountMenu`）。
///
/// 形状逐条对齐
/// `impl/node_modules/@deepseek-ai/dsh-client-ui-settings-account/lib/client.js`
/// 的 `AccountMenu`（1795 行起）与它那段 CSS（同文件 1764 行）：
///
/// | 原版 | 这里 |
/// | --- | --- |
/// | 已登录：24×24 圆形头像（`avatar.url`，失败回落 `IconUserOutlineMedium`） | 同（`Image.network` + `errorBuilder` 回落到 user glyph） |
/// | 已登录：`height:44px; padding:6px; gap:8px; font-size:14px` + 名字 | 同 |
/// | 未登录：`IconEllipsisOutlineMedium size:14` + 「更多」，`height:32px` | 同 |
/// | 收起（rail）：`36×36` 居中、无名字 | 同（[expanded] = false） |
/// | 菜单：设置 / 登录 DeepSeek 账号 或 退出登录 | 同 |
///
/// **只做这三项**：原版还有「联系我们」（`contactUs`）—— 手机端没有对接的支持渠道，
/// 放一个点了没反应的菜单项比不放更糟。
library account_menu;

import 'dart:async';

import 'package:flutter/material.dart';

import 'account_store.dart';
import 'dsh_icons.dart';
import 'dsh_tokens.dart';

/// 账号头像 / 未登录时的省略号。
///
/// 头像失败（`errorBuilder`）与没有 URL 都回落到 `IconUserOutlineMedium`
/// （size 16）—— 上游 `AccountAvatar` 就是这两条分支（client.js:1525）。
class AccountMarker extends StatelessWidget {
  final bool signedIn;
  final String? avatarUrl;
  final Color color;

  const AccountMarker({
    super.key,
    required this.signedIn,
    required this.color,
    this.avatarUrl,
  });

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    if (!signedIn) {
      // 未登录：上游只画一颗 14 的省略号，没有底圈。
      return DshIcon(
        DshGlyphs.ellipsis,
        size: 14,
        stroke: kDshStrokeMedium,
        color: color,
      );
    }
    final fallback = DshIcon(
      DshGlyphs.user,
      size: 16,
      stroke: kDshStrokeMedium,
      color: t.labelTertiary,
    );
    final url = avatarUrl;
    return Container(
      key: const Key('account-avatar'),
      width: 24,
      height: 24,
      clipBehavior: Clip.antiAlias,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: t.raw('--dsw-alias-bg-skeleton'),
        shape: BoxShape.circle,
      ),
      child: url == null
          ? fallback
          : Image.network(
              url,
              width: 24,
              height: 24,
              fit: BoxFit.cover,
              // 头像加载失败不该冒红：回落到用户轮廓（原版 `onError` → 同一颗图标）。
              errorBuilder: (_, __, ___) => fallback,
            ),
    );
  }
}

/// 侧栏底部 / 收起态图标轨上的账号入口。
class AccountLauncher extends StatefulWidget {
  /// 账号状态。null = 这个形态没有账号数据源（桌面 / 测试）：按未登录显示
  /// 省略号 + 「更多」。
  final AccountStore? account;

  /// true = 展开的宽栏（头像/省略号 + 名字，44 / 32 高）；
  /// false = 56px 图标轨（36×36 只图标）。
  final bool expanded;

  /// 菜单里的「设置」。
  final VoidCallback? onOpenSettings;

  /// 菜单里的「登录 DeepSeek 账号」（落到设置页的账号分区）。null = 置灰。
  final VoidCallback? onOpenAccount;

  /// 触发器自己的 key（会话列表底部那颗是 `account-launcher`）。
  final Key? triggerKey;

  const AccountLauncher({
    super.key,
    this.account,
    this.expanded = true,
    this.onOpenSettings,
    this.onOpenAccount,
    this.triggerKey,
  });

  @override
  State<AccountLauncher> createState() => _AccountLauncherState();
}

class _AccountLauncherState extends State<AccountLauncher> {
  final GlobalKey _anchor = GlobalKey();
  bool _hover = false;

  bool get _signedIn => widget.account?.signedIn ?? false;

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final signedIn = _signedIn;
    final label = signedIn ? (widget.account?.displayName ?? '已登录') : '更多';

    final marker = AccountMarker(
      signedIn: signedIn,
      avatarUrl: widget.account?.avatarUrl,
      color: t.labelPrimary,
    );

    final trigger = Material(
      color: _hover ? t.interactiveHover : Colors.transparent,
      borderRadius: BorderRadius.circular(DshTokens.radiusMd),
      child: InkWell(
        key: widget.triggerKey,
        borderRadius: BorderRadius.circular(DshTokens.radiusMd),
        hoverColor: t.interactiveHover,
        onTap: () => unawaited(_openMenu()),
        child: widget.expanded
            ? Container(
                // 上游：已登录 44 高、未登录 32 高（`[data-signed-out=true]:not(
                // [data-collapsed=true]){height:32px}`）。
                height: signedIn ? 44 : 32,
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Row(
                  children: [
                    marker,
                    const SizedBox(width: 8), // `gap:8px`
                    Expanded(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          height: 22 / 14,
                          color: t.labelPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
              )
            : SizedBox(
                // 收起态：36×36、居中、没有名字（`.trigger[data-collapsed=true]`）。
                width: 36,
                height: 36,
                child: Center(child: marker),
              ),
      ),
    );

    final sized = widget.expanded
        ? SizedBox(width: double.infinity, child: trigger)
        : trigger;

    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      // 收起态没有文字，悬浮要给一句「这是什么」；展开态名字就在旁边，不加
      // tooltip（空 message 的 Tooltip 会弹一个空框）。
      child: KeyedSubtree(
        key: _anchor,
        child: widget.expanded ? sized : Tooltip(message: label, child: sized),
      ),
    );
  }

  Future<void> _openMenu() async {
    final anchorContext = _anchor.currentContext;
    final box = anchorContext?.findRenderObject() as RenderBox?;
    final overlay = Overlay.of(context)?.context.findRenderObject() as RenderBox?;
    if (box == null || overlay == null) return;
    final t = DshTokens.of(context);
    final topLeft = box.localToGlobal(Offset.zero, ancestor: overlay);
    final bottomRight = box.localToGlobal(box.size.bottomRight(Offset.zero), ancestor: overlay);
    final signedIn = _signedIn;
    final picked = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        Rect.fromPoints(topLeft, bottomRight),
        Offset.zero & overlay.size,
      ),
      items: <PopupMenuEntry<String>>[
        PopupMenuItem<String>(
          key: const Key('account-menu-settings'),
          value: 'settings',
          enabled: widget.onOpenSettings != null,
          child: _MenuRow(
            icon: DshIcon(DshGlyphs.settings, size: 16, stroke: kDshStrokeMedium, color: t.labelSecondary),
            label: '设置',
          ),
        ),
        if (signedIn)
          PopupMenuItem<String>(
            key: const Key('account-menu-signout'),
            value: 'signout',
            enabled: widget.account != null,
            child: _MenuRow(
              icon: DshIcon(DshGlyphs.logout, size: 16, color: t.labelSecondary),
              label: '退出登录',
            ),
          )
        else
          PopupMenuItem<String>(
            key: const Key('account-menu-signin'),
            value: 'signin',
            enabled: widget.onOpenAccount != null,
            child: _MenuRow(
              icon: DshIcon(DshGlyphs.user, size: 16, stroke: kDshStrokeMedium, color: t.labelSecondary),
              label: '登录 DeepSeek 账号',
            ),
          ),
      ],
    );
    if (!mounted || picked == null) return;
    if (picked == 'settings') {
      widget.onOpenSettings?.call();
    } else if (picked == 'signin') {
      widget.onOpenAccount?.call();
    } else if (picked == 'signout') {
      await _confirmSignOut();
    }
  }

  /// 退出登录：二次确认 → `account/signOut` → 状态已在 [AccountStore] 里刷新。
  Future<void> _confirmSignOut() async {
    final account = widget.account;
    if (account == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('退出登录'),
        content: const Text('退出后需要重新登录才能使用 DeepSeek 账号相关功能。'),
        actions: [
          TextButton(
            key: const Key('signout-cancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            key: const Key('signout-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('退出登录'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    final result = await account.signOut();
    if (!mounted || result.ok) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text('退出登录失败：${result.error ?? '未知原因'}', style: const TextStyle(fontSize: 13))),
    );
  }
}

class _MenuRow extends StatelessWidget {
  final Widget icon;
  final String label;

  const _MenuRow({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return SizedBox(
      width: 168, // 上游 `.signedOutMenu{min-width:124px}`；中文「登录 DeepSeek 账号」要更宽
      child: Row(
        children: [
          icon,
          const SizedBox(width: 8), // `gap:8px`
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 14, color: t.labelPrimary),
            ),
          ),
        ],
      ),
    );
  }
}
