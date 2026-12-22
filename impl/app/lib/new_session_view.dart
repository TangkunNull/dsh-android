// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

/// 新会话（空会话）界面与输入卡 —— 逐项对齐桌面端的 HeroShell + InputBar。
///
/// 真值来源都在 `/tmp/dshcli/node_modules/@deepseek-ai/`（上游包，不是凭感觉画）：
///   * `dsh-client-ui-conversation/lib/client.js:20314` 起：
///     `HeroShell.module.css`（根/栈/标题/鱼/预览徽标/工作区行）；
///   * 同文件约 `20406`：`HeroFish` / `HeroShell` 组件；
///   * 同文件约 `20510–20620`：新会话 hero 组合（`HeroShell` + `heroWorkspaceRow`
///     + `conversation.composer.bar`）；
///   * 同文件 `21701` 起：`InputBar.module.css`（输入卡 / 输入区 / 底部行 / 圆钮）；
///   * 同文件约 `21999–22210`：输入栏组件（占位符选择、发送按钮箭头 path）。
///
/// 为什么把 hero 和输入卡抽到这里：`ChatScreen`（空会话）与宽屏无选中会话的
/// `_BlankConversation` 都要同一套界面。复制两份迟早会一边改、一边忘 —— 这正是
/// 这次改造要消灭的问题。
library new_session_view;

import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'brand_mark.dart';
import 'dsh_icons.dart';
import 'dsh_tokens.dart';

/// 上游中文文案（`dsh-client-ui-conversation/lib/client.js` 的中文表）：
/// `hero.headline` = "探索未至之境"，`hero.preview` = "预览版"，
/// `placeholder.hero` / `placeholder.default` 见 `InputBar.js` 的 placeholderText。
const String kHeroHeadline = '探索未至之境';
const String kHeroPreview = '预览版';
const String kDefaultWorkspaceLabel = '默认工作区';
const String kHeroPlaceholder = '描述你想要构建的内容, / 调用指令, @ 文件或对话';
const String kDefaultPlaceholder = '发消息或创建任务, / 调用指令, @ 文件或对话';

/// 输入卡的内容列上限：上游 `--dsh-composer-card-max-width` =
/// `--dsh-chat-content-width + 32`（`ConversationRoot.module.css` 的
/// `.wSkVaW_body`）。现有 `DshTokens.contentWidth = 748`，于是上限 780。
const double kComposerMaxWidth = DshTokens.contentWidth + 32;

/// `cwd` → 工作区 chip 的显示名。
///
/// 上游 `workspaceDisplayTitle` / `workspaceLabel`（同文件约 20260 / 20380）取
/// 路径 basename；根目录（`/`）拿不到有意义的 basename，回落默认工作区。
/// `cwd == null` 时上游显示「选择工作区」，但本项目新会话的 `cwd` 常为 null 且
/// 必须能直接输入 —— 用「默认工作区」既保持可输入，又不误导用户去点一个没有
/// 选项的菜单。
String workspaceChipLabel(String? cwd) {
  if (cwd == null) return kDefaultWorkspaceLabel;
  final trimmed = cwd.trim();
  if (trimmed.isEmpty) return kDefaultWorkspaceLabel;
  final parts = trimmed.split('/').where((p) => p.isNotEmpty).toList();
  if (parts.isEmpty) return kDefaultWorkspaceLabel;
  return parts.last;
}

/// 完整的新会话页：垂直居中的 hero（鲸鱼 + 标题 + 预览徽标 + 工作区行）+ 输入卡。
///
/// 结构照 `ConversationRoot` 的 `scrollBody`（`justify-content:center`）与
/// `composerHero`：一列 stack，max-width = 内容列宽 + 32（手机是可用宽 - 32），
/// 纵向 gap 12；整个 stack 下方留 32（由 [DshComposer] 的 hero 模式承担）。
class NewSessionView extends StatelessWidget {
  final TextEditingController controller;
  final FocusNode focus;
  final String? cwd;
  final bool busy;
  final VoidCallback onSend;
  final Widget? leading;
  final List<String> models;
  final String? model;
  final ValueChanged<String?>? onModelChange;

  const NewSessionView({
    super.key,
    required this.controller,
    required this.focus,
    required this.cwd,
    required this.busy,
    required this.onSend,
    this.leading,
    this.models = const <String>[],
    this.model,
    this.onModelChange,
  });

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      final pad = math.max(16.0, (constraints.maxWidth - kComposerMaxWidth) / 2);
      return SingleChildScrollView(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            minHeight: constraints.hasBoundedHeight ? constraints.maxHeight : 0,
          ),
          child: Align(
            alignment: Alignment.center,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: pad),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const _HeroHeadline(),
                  const SizedBox(height: 12),
                  _HeroWorkspaceRow(
                    label: workspaceChipLabel(cwd),
                    onTap: focus.requestFocus,
                  ),
                  const SizedBox(height: 12),
                  DshComposer(
                    controller: controller,
                    focus: focus,
                    busy: busy,
                    hero: true,
                    onSend: onSend,
                    leading: leading,
                    models: models,
                    model: model,
                    onModelChange: onModelChange,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    });
  }
}

/// hero 标题行：鱼 + 「探索未至之境」 + 「预览版」徽标。
///
/// 几何照 `HeroShell.module.css` 的 `.pXSMma_headline` / `.pXSMma_titleGroup`
/// / `.pXSMma_previewBadge` 与 `HeroFish`（client.js:20410）：
///   * 标题行居中、可换行，横向 gap 10、纵向 12；
///   * 鱼宽 34，高按 34 × 17.04 / 23.16（`FishLogo` 自己算）；
///   * 标题 26/500/32，组内 gap 7（行）/ 4（列）；
///   * 徽标 12/500/18，圆角 999，padding 左右 7、上 1，顶边距 2。
class _HeroHeadline extends StatelessWidget {
  const _HeroHeadline();

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Wrap(
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 10,
      runSpacing: 12,
      children: [
        FishLogo(size: 34, color: t.labelPrimary),
        Wrap(
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 7,
          runSpacing: 4,
          children: [
            Text(
              kHeroHeadline,
              style: TextStyle(
                fontSize: 26,
                fontWeight: FontWeight.w500,
                height: 32 / 26,
                color: t.labelPrimary,
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Container(
                padding: const EdgeInsets.fromLTRB(7, 1, 7, 0),
                decoration: BoxDecoration(
                  color: t.stateBusinessTertiary,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: t.interactiveHover, width: DshTokens.hairline),
                ),
                child: Text(
                  kHeroPreview,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    height: 18 / 12,
                    // 上游 `.pXSMma_previewBadge` 用 `--ds-font-family-code`。
                    fontFamily: 'monospace',
                    color: t.labelPrimaryBluish,
                  ),
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// hero 下方的工作区行（`ConversationRoot.module.css` 的 `.wSkVaW_heroWorkspaceRow`
/// 与 `HeroShell.module.css` 的 `.pXSMma_workspace`）。
///
/// margin-top 4、左 padding 20（行本身）；chip 内再 padding 0 8，min-height 28，
/// max-width 360，图标 16 + 文字 13/500/20 + chevron 12，gap 4，圆角 8。
/// 点击只把焦点送回输入框 —— 上游这里打开工作区选择器，但手机端本项目没有
/// 第二套工作区可选，放一个没选项的菜单只会让人困惑。
class _HeroWorkspaceRow extends StatelessWidget {
  final String label;
  final VoidCallback onTap;

  const _HeroWorkspaceRow({required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 4, left: 20, right: 16),
      child: Align(
        alignment: Alignment.centerLeft,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(DshTokens.radiusSm),
              onTap: onTap,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 28),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      DshIcon(DshGlyphs.folderOpen, size: 16, color: t.labelPrimary),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                            height: 20 / 13,
                            color: t.labelPrimary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      DshIcon(DshGlyphs.chevronDown, size: 12, color: t.labelCaption),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 输入卡（新会话与正常对话共用，唯一差别是 [hero] 与占位符）。
///
/// 外形照 `InputBar.module.css` 的 `.uV2eYG_card`：
///   * 圆角 `--dsw-radius-panel` = 28，底 `--dsw-specific-input-major`；
///   * `--dsw-elevation-soft`：0.5px `border-l2` 描边 + 两层 3.1% 阴影；
///   * 顶部 padding 8、卡内纵向 gap 12；
///   * 文本区 min-height 52（hero）/ 36（普通），padding 4 8 0 14，
///     字号 16（`@media (pointer:coarse)` 的 `max(16px,14px)`）、行高 24；
///   * 底部工具行 padding 2 8 6，左右两端对齐，gap 8–12。
class DshComposer extends StatelessWidget {
  final TextEditingController controller;
  final FocusNode focus;
  final bool busy;
  final bool hero;
  final VoidCallback onSend;
  final Widget? leading;
  final List<String> models;
  final String? model;
  final ValueChanged<String?>? onModelChange;

  const DshComposer({
    super.key,
    required this.controller,
    required this.focus,
    required this.busy,
    required this.hero,
    required this.onSend,
    this.leading,
    this.models = const <String>[],
    this.model,
    this.onModelChange,
  });

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final card = Container(
      decoration: BoxDecoration(
        color: t.inputFill,
        borderRadius: BorderRadius.circular(DshTokens.radiusPanel),
        border: Border.all(color: t.borderL2, width: DshTokens.hairline),
        boxShadow: [
          // 上游 elevation-soft：`0 4px 16px rgba(0,0,0,.031)` +
          // `0 0 24px rgba(0,0,0,.031)`（描边那层用上面的 Border 表达）。
          BoxShadow(
            color: const Color.fromRGBO(0, 0, 0, 0.031),
            offset: const Offset(0, 4),
            blurRadius: 16,
          ),
          const BoxShadow(
            color: Color.fromRGBO(0, 0, 0, 0.031),
            blurRadius: 24,
          ),
        ],
      ),
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(minHeight: hero ? 52 : 36),
            child: TextField(
              key: const Key('composer-input'),
              controller: controller,
              focusNode: focus,
              minLines: 1,
              maxLines: 8,
              textInputAction: TextInputAction.newline,
              style: TextStyle(
                fontSize: 16,
                height: 24 / 16,
                color: t.labelPrimary,
              ),
              cursorColor: t.stateBusinessPrimary,
              decoration: InputDecoration(
                hintText: hero ? kHeroPlaceholder : kDefaultPlaceholder,
                hintStyle: TextStyle(
                  fontSize: 16,
                  height: 24 / 16,
                  color: t.labelCaption,
                ),
                isDense: true,
                filled: false,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                contentPadding: const EdgeInsets.fromLTRB(14, 4, 8, 0),
              ),
              onSubmitted: (_) => onSend(),
            ),
          ),
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 2, 8, 6),
            child: Row(
              children: [
                _AddButton(controller: controller, focus: focus),
                if (leading != null) ...[const SizedBox(width: 8), leading!],
                const Spacer(),
                if (models.length > 1) ...[
                  _ModelPicker(
                    models: models,
                    model: model,
                    onChanged: onModelChange,
                  ),
                  const SizedBox(width: 8),
                ],
                _SendButton(
                  controller: controller,
                  busy: busy,
                  onSend: onSend,
                ),
              ],
            ),
          ),
        ],
      ),
    );
    return SafeArea(
      top: false,
      child: Padding(
        // hero 下方留 32（`.wSkVaW_composerHero` 的 padding-bottom），普通 8。
        padding: EdgeInsets.only(top: hero ? 0 : 6, bottom: hero ? 32 : 8),
        child: card,
      ),
    );
  }
}

/// 左下角「+」圆钮（`.uV2eYG_add`）：28×28，底 `--dsw-specific-selector`，
/// 图标 14px labelPrimary。点击聚焦输入框；空内容时插入 "/"（调用指令的前缀），
/// 和桌面端点一下再打命令名的体验一致。
class _AddButton extends StatelessWidget {
  final TextEditingController controller;
  final FocusNode focus;

  const _AddButton({required this.controller, required this.focus});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return SizedBox(
      width: 28,
      height: 28,
      child: Material(
        color: t.selectorFill,
        shape: const CircleBorder(),
        child: InkWell(
          key: const Key('composer-add'),
          customBorder: const CircleBorder(),
          onTap: () {
            focus.requestFocus();
            if (controller.text.isEmpty) {
              controller.value = const TextEditingValue(
                text: '/',
                selection: TextSelection.collapsed(offset: 1),
              );
            }
          },
          child: Center(
            child: DshIcon(
              DshGlyphs.plus,
              size: 14,
              stroke: kDshStrokeMedium,
              color: t.labelPrimary,
            ),
          ),
        ),
      ),
    );
  }
}

/// 模型选择器：当前模型名 13/500 labelSecondary + chevronDown 12。
///
/// 上游模型在输入栏里（`conversation.input.model`，`InputBar.js` 的
/// `standardControls`），不在 AppBar。这里保留 `Key('model-picker')`，测试仍按
/// 原方式点开并选 `dsh-reasoner`。
class _ModelPicker extends StatelessWidget {
  final List<String> models;
  final String? model;
  final ValueChanged<String?>? onChanged;

  const _ModelPicker({required this.models, required this.model, this.onChanged});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    final style = TextStyle(
      fontSize: 13,
      fontWeight: FontWeight.w500,
      height: 20 / 13,
      color: t.labelSecondary,
    );
    return SizedBox(
      height: 28,
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          key: const Key('model-picker'),
          value: model,
          hint: Text('模型', style: style),
          isDense: true,
          icon: Padding(
            padding: const EdgeInsets.only(left: 2),
            child: DshIcon(DshGlyphs.chevronDown, size: 12, color: t.labelCaption),
          ),
          style: style,
          items: models
              .map((m) => DropdownMenuItem<String>(
                    value: m,
                    child: Text(m, style: style),
                  ))
              .toList(),
          onChanged: onChanged,
        ),
      ),
    );
  }
}

/// 右下角发送圆钮（`.uV2eYG_primary`）：34×34，底 `--dsw-alias-button-info-fill`，
/// 白色 16px 箭头（上游 viewBox 0 0 16 16 的实心 path）；输入为空且非 busy 时
/// opacity 0.4；busy 时保留转圈。
class _SendButton extends StatelessWidget {
  final TextEditingController controller;
  final bool busy;
  final VoidCallback onSend;

  const _SendButton({
    required this.controller,
    required this.busy,
    required this.onSend,
  });

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: controller,
      builder: (context, value, _) {
        final empty = value.text.trim().isEmpty;
        // 空输入时视觉上是禁用态（opacity 0.4），但 onTap 仍保留、由回调自己
        // 校验空串：Flutter 测试里 enterText 与 tap 可以在同一帧里发生，若把
        // onTap 置 null 会点到旧树上的禁用按钮（真机下一帧就会重建，不受影响）。
        final button = SizedBox(
          width: 34,
          height: 34,
          child: Material(
            color: t.buttonInfoFill,
            shape: const CircleBorder(),
            child: InkWell(
              key: const Key('send-button'),
              customBorder: const CircleBorder(),
              onTap: busy ? null : onSend,
              child: Center(
                child: busy
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.8,
                          color: Color(0xFFFFFFFF),
                        ),
                      )
                    : DshIcon(
                        DshGlyphs.arrowUp,
                        size: 16,
                        color: const Color(0xFFFFFFFF),
                      ),
              ),
            ),
          ),
        );
        return Opacity(opacity: (!busy && empty) ? 0.4 : 1.0, child: button);
      },
    );
  }
}
