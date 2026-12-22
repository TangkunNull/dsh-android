// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

/// 上游产品图标集（`dsh-client-ui-primitives` 的 `ICON_ARTWORK`）的逐字复刻。
///
/// ## 为什么不是 Material 图标
///
/// 侧栏/工作区/账号这几处的图标，原版用的是自己的一套 16×16 网格轮廓字形
/// （`ICON_ARTWORK`，102 个 glyph，见
/// `impl/node_modules/@deepseek-ai/dsh-client-ui-primitives/lib/index.js:101`）。
/// Material 里"最接近的那一个"永远差一点：`Icons.widgets_outlined` 是四个方块，
/// 插件页原版是风车（`plugin-pinwheel-outline`）；`Icons.tune` 是三条滑杆，
/// 原版是两根（`sliders-two-outline`）。用户一眼就能看出"图标不一样"。
///
/// 所以这里把用到的 glyph 的 `<path d>`、`viewBox`、`size` 以及根 svg 上的
/// `stroke-linecap` / `stroke-linejoin` 原样抄下来（下面的生成区块是脚本从
/// `ICON_ARTWORK` 里抠的，脚本本身不入库），再用 `brand_mark.dart` 的
/// [parseSvgPath] 解析成 [Path]，用 [CustomPainter] 按原版的 stroke / fill 画。
///
/// ## 线宽
///
/// 上游两档：`ICON_REGULAR_STROKE = 1`（`IconXxxRegular`）与
/// `ICON_MEDIUM_STROKE = 1.3`（`IconXxxMedium`，见同文件 97 / 99 行）。
/// `stroke-width` 是 **viewBox 单位**（16×16 网格里的 1 个单位），渲染时随
/// `size / viewBox` 一起缩放 —— 16px 的 regular 图标就是 1px 线，跟原版一致。
/// 这里因此把 `strokeWidth` 作用在已缩放的 canvas 上，而不是换成 px 常量。
///
/// ## 不做的事
///
/// * 不引第三方 SVG 包（理由同 `brand_mark.dart`：渲染器行为差异比收益大）；
/// * 不做渐变 / 多色（上游这套图标全是 `currentColor`）；
/// * 不认识的 path 命令直接抛 [FormatException]（见 [parseSvgPath]）——
///   图形是从上游快照里抄的，上游换了命令集应该当场报错，而不是悄悄画歪。
library dsh_icons;

import 'package:flutter/widgets.dart';

import 'brand_mark.dart' show parseSvgPath;

/// 一个字形里的一段图形。
///
/// [fill] 为 true 时按 `fill="currentColor"` 实心绘制（`ellipsis-outline` 的
/// 三个点、`project-add-outline` 的文件夹主体、`logout` 的两段），否则按
/// `stroke="currentColor"` 描边（绝大多数轮廓字形）。
class DshPart {
  /// SVG `<path d>`，逐字抄自上游 `ICON_ARTWORK`。
  final String d;

  /// 实心还是描边。
  final bool fill;

  const DshPart(this.d, {this.fill = false});
}

/// 一个 glyph 的完整画法：几何 + 线端/拐角风格。
class DshGlyphArtwork {
  /// 上游 `size`（默认渲染边长，调用方可以覆盖）。chevron 那两个是 14。
  final double size;

  /// viewBox 边长（这套图标全是正方形，`0 0 16 16` 或 `0 0 14 14`）。
  final double viewBox;

  /// 根 svg 上的 `stroke-linecap`，默认 `butt`（上游没写就是 SVG 默认值）。
  final StrokeCap cap;

  /// 根 svg 上的 `stroke-linejoin`，默认 `miter`。
  final StrokeJoin join;

  final List<DshPart> parts;

  const DshGlyphArtwork({
    required this.size,
    required this.parts,
    this.viewBox = 16,
    this.cap = StrokeCap.butt,
    this.join = StrokeJoin.miter,
  });
}

/// 一个 glyph 的引用（按名字查 [DshIcon.artwork]）。
///
/// 之所以用一个带头常量的小类而不是裸字符串：调用点写
/// `DshGlyphs.settings` 能被分析器查出来，写 `'settings-outline'` 拼错了要等
/// 运行时才发现。名字与上游 `ICON_ARTWORK` 的 key 逐字一致。
class DshGlyph {
  final String name;
  const DshGlyph(this.name);
}

/// 用到的那批 glyph（名字 = 上游 `ICON_ARTWORK` 的 key）。
class DshGlyphs {
  /// 插件（`IconPluginPinwheelOutlineRegular`，上游面板行）。
  static const pluginPinwheel = DshGlyph('plugin-pinwheel-outline');

  /// 自动化任务（`IconClockOutlineRegular`）。
  static const clock = DshGlyph('clock-outline');

  /// 更多（`IconAppsAddOutlineRegular`）。
  static const appsAdd = DshGlyph('apps-add-outline');

  /// 工作区（已选/默认）打开文件夹（`IconFolderOpenOutlineRegular`）。
  ///
  /// 上游 `HeroShell` 的 `WorkspaceChip`：有工作区名用 `IconFolderOpenRegular`，
  /// 没有工作区名（`label === undefined`）用 `IconFolderCloseRegular`
  /// （dsh-client-ui-conversation/lib/client.js:20470）。
  static const folderOpen = DshGlyph('folder-open-outline');

  /// 折叠文件夹（`IconFolderCloseRegular`，`ICON_ARTWORK` 里的键是
  /// `folder-close` —— 不是 `folder-close-outline`，上游没有那个键）。
  static const folderClose = DshGlyph('folder-close');

  /// 发送箭头（`InputBar` 主按钮的 16×16 实心 path，见 client.js:22200）。
  static const arrowUp = DshGlyph('arrow-up');

  /// 工作区头 / 搜索框里的放大镜（`IconSearchOutlineRegular`）。
  static const search = DshGlyph('search-outline');

  /// 视图选项（`IconSlidersTwoOutlineRegular`）。
  static const slidersTwo = DshGlyph('sliders-two-outline');

  /// 添加工作区（`IconProjectAddOutlineRegular`）。
  static const projectAdd = DshGlyph('project-add-outline');

  /// 设置（`IconSettingsOutlineMedium` / `Regular`）。
  static const settings = DshGlyph('settings-outline');

  /// 新建会话（`IconNewChatOutlineMedium` / `Regular`）。
  static const newChat = DshGlyph('new-chat-outline');

  /// 侧栏收起 / 展开（`IconPanelLeftOutlineRegular`；展开键是它的镜像）。
  static const panelLeft = DshGlyph('panel-left-outline');

  /// 三点菜单（`IconEllipsisOutlineRegular` / `Medium`）。
  static const ellipsis = DshGlyph('ellipsis-outline');

  /// 头像回落（`IconUserOutlineMedium`）。
  static const user = DshGlyph('user-outline');

  /// 关闭 / 清空（`IconCloseOutlineRegular`）。
  static const close = DshGlyph('close-outline');

  /// 加号（`IconPlusOutlineRegular`，「创建你的插件」菜单行）。
  static const plus = DshGlyph('plus-outline');

  /// 队列（`IconQueueOutlineRegular`，会话列表空态）。
  static const queue = DshGlyph('queue-outline');

  /// 展开箭头（`IconChevronDownOutlineRegular`）。
  static const chevronDown = DshGlyph('chevron-down-outline');

  /// 折叠箭头（`IconChevronRightOutlineRegular`）。
  static const chevronRight = DshGlyph('chevron-right-outline');

  /// 退出登录（`dsh-client-ui-settings-account` 的 `LogoutIcon`，不在
  /// `ICON_ARTWORK` 里，是那个插件自己内联的 14×14 图形）。
  static const logout = DshGlyph('logout');
}

/// 上游 regular 线宽（`ICON_REGULAR_STROKE`）。
const double kDshStrokeRegular = 1.0;

/// 上游 medium 线宽（`ICON_MEDIUM_STROKE`）。
const double kDshStrokeMedium = 1.3;

/// 侧栏 / 工作区 / 账号用到的图标。
///
/// 用法与原版一致：
///
/// ```dart
/// DshIcon(DshGlyphs.pluginPinwheel, size: 16, color: t.labelPrimary)
/// DshIcon(DshGlyphs.ellipsis, size: 14, stroke: kDshStrokeMedium, color: ...)
/// ```
///
/// [mirrored] 把图形水平翻转 —— 上游给「展开侧边栏」那颗键就是
/// `IconPanelLeftOutlineRegular` 加 `scaleX(-1)`
/// （`dsh-client-ui-sidebar-right/lib/client.js:1530`）。
class DshIcon extends StatelessWidget {
  final DshGlyph glyph;

  /// 边长（px）。null = 用上游 `size`（16，chevron 是 14）。
  final double? size;

  final Color color;

  /// 线宽（viewBox 单位）。默认 [kDshStrokeRegular]，强调态用
  /// [kDshStrokeMedium]。
  final double stroke;

  final bool mirrored;

  const DshIcon(
    this.glyph, {
    super.key,
    this.size,
    required this.color,
    this.stroke = kDshStrokeRegular,
    this.mirrored = false,
  });

  DshGlyphArtwork get artwork => dshArtworkOf(glyph);

  @override
  Widget build(BuildContext context) {
    final edge = size ?? artwork.size;
    return SizedBox(
      width: edge,
      height: edge,
      child: CustomPaint(
        painter: _DshIconPainter(
          artwork: artwork,
          color: color,
          stroke: stroke,
          mirrored: mirrored,
        ),
      ),
    );
  }
}

/// 取一个 glyph 的图形数据。名字不在表里说明调用点写错了 —— 当场抛错比画一个
/// 空白方块好排查。
DshGlyphArtwork dshArtworkOf(DshGlyph glyph) {
  final artwork = _dshArtwork[glyph.name];
  if (artwork == null) {
    throw ArgumentError.value(glyph.name, 'glyph', '不是上游 ICON_ARTWORK 里的字形');
  }
  return artwork;
}

/// 解析过的 path 缓存：同一 glyph 在一帧里可能被画十几遍（列表/侧栏），
/// 一次解析、进程内复用。键是 artwork 本身（表里的值都是 const，同一 glyph
/// 永远是同一个实例）。
final Map<DshGlyphArtwork, List<Path>> _pathCache = <DshGlyphArtwork, List<Path>>{};

List<Path> _pathsOf(DshGlyphArtwork artwork) {
  return _pathCache.putIfAbsent(
    artwork,
    () => artwork.parts.map((p) => parseSvgPath(p.d)).toList(growable: false),
  );
}

class _DshIconPainter extends CustomPainter {
  final DshGlyphArtwork artwork;
  final Color color;
  final double stroke;
  final bool mirrored;

  const _DshIconPainter({
    required this.artwork,
    required this.color,
    required this.stroke,
    required this.mirrored,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.width / artwork.viewBox;
    final paths = _pathsOf(artwork);
    canvas.save();
    if (mirrored) {
      // 水平翻转：先挪到右缘，再按 -xk 缩放（不是给 path 做变换，path 是共享
      // 缓存，改一次就会污染其它调用点）。
      canvas.translate(size.width, 0);
      canvas.scale(-scale, scale);
    } else {
      canvas.scale(scale, scale);
    }
    final fillPaint = Paint()
      ..style = PaintingStyle.fill
      ..isAntiAlias = true
      ..color = color;
    final strokePaint = Paint()
      ..style = PaintingStyle.stroke
      ..isAntiAlias = true
      ..strokeWidth = stroke
      ..strokeCap = artwork.cap
      ..strokeJoin = artwork.join
      ..color = color;
    for (var i = 0; i < paths.length; i++) {
      canvas.drawPath(paths[i], artwork.parts[i].fill ? fillPaint : strokePaint);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_DshIconPainter old) =>
      old.artwork != artwork ||
      old.color != color ||
      old.stroke != stroke ||
      old.mirrored != mirrored;
}

// ── 图形数据（脚本从上游 ICON_ARTWORK 抠出来的，别手改）─────────────────────
//
// 来源：impl/node_modules/@deepseek-ai/dsh-client-ui-primitives/lib/index.js:101
//       （`ICON_ARTWORK`，`svg: (strokeWidth) => '<svg viewBox="…">…'`）。
// `logout` 来自
//       impl/node_modules/@deepseek-ai/dsh-client-ui-settings-account/lib/client.js:1476
//       （`LogoutIcon`，viewBox 0 0 14 14）。

// GENERATED-ARTWORK-START
const Map<String, DshGlyphArtwork> _dshArtwork = <String, DshGlyphArtwork>{
  'plugin-pinwheel-outline': const DshGlyphArtwork(
    size: 16,
    parts: <DshPart>[
      DshPart('M7.84457 5.06199C11.6605 4.93876 14.7962 6.14848 14.8484 7.76397C14.8875 8.97461 13.1838 10.0696 10.7215 10.5942'),
      DshPart('M5.12742 8.07731C5.00419 4.26138 6.21391 1.12568 7.8294 1.07351C9.04004 1.03441 10.135 2.73808 10.6596 5.20037'),
      DshPart('M8.02457 10.6802C4.20865 10.8034 1.07294 9.5937 1.02077 7.97821C0.981678 6.76758 2.68535 5.67262 5.14763 5.14798'),
      DshPart('M10.7476 7.89535C10.8708 11.7113 9.66109 14.847 8.0456 14.8991C6.83496 14.9382 5.74 13.2346 5.21536 10.7723'),
    ],
  ),
  'clock-outline': const DshGlyphArtwork(
    size: 16,
    parts: <DshPart>[
      DshPart('M8 14C11.3137 14 14 11.3137 14 8C14 4.68629 11.3137 2 8 2C4.68629 2 2 4.68629 2 8C2 11.3137 4.68629 14 8 14Z'),
      DshPart('M8 4.31V8.46L11 10.08'),
    ],
  ),
  'apps-add-outline': const DshGlyphArtwork(
    size: 16,
    parts: <DshPart>[
      DshPart('M3.25 2.25H5.25C5.802285 2.25 6.25 2.697715 6.25 3.25V5.25C6.25 5.802285 5.802285 6.25 5.25 6.25H3.25C2.697715 6.25 2.25 5.802285 2.25 5.25V3.25C2.25 2.697715 2.697715 2.25 3.25 2.25Z'),
      DshPart('M3.25 9.75H5.25C5.802285 9.75 6.25 10.197715 6.25 10.75V12.75C6.25 13.302285 5.802285 13.75 5.25 13.75H3.25C2.697715 13.75 2.25 13.302285 2.25 12.75V10.75C2.25 10.197715 2.697715 9.75 3.25 9.75Z'),
      DshPart('M10.75 9.75H12.75C13.302285 9.75 13.75 10.197715 13.75 10.75V12.75C13.75 13.302285 13.302285 13.75 12.75 13.75H10.75C10.197715 13.75 9.75 13.302285 9.75 12.75V10.75C9.75 10.197715 10.197715 9.75 10.75 9.75Z'),
      DshPart('M11.75 1.75v5M9.25 4.25h5'),
    ],
  ),
  'search-outline': const DshGlyphArtwork(
    size: 16,
    parts: <DshPart>[
      DshPart('M6.58727 11.8586C9.55061 11.8586 11.9529 9.45637 11.9529 6.49304C11.9529 3.5297 9.55061 1.12744 6.58727 1.12744C3.62394 1.12744 1.22168 3.5297 1.22168 6.49304C1.22168 9.45637 3.62394 11.8586 6.58727 11.8586Z'),
      DshPart('M10.2991 10.3933L14.7783 14.8725'),
    ],
  ),
  'sliders-two-outline': const DshGlyphArtwork(
    size: 16,
    cap: StrokeCap.round,
    parts: <DshPart>[
      DshPart('M2.3 5h5.85M12.05 5h1.65'),
      DshPart('M11.4 5C11.4 5.800813 10.750813 6.45 9.95 6.45C9.149187 6.45 8.5 5.800813 8.5 5C8.5 4.199187 9.149187 3.55 9.95 3.55C10.750813 3.55 11.4 4.199187 11.4 5Z'),
      DshPart('M2.3 11h1.65M7.85 11h5.85'),
      DshPart('M7.2 11C7.2 11.800813 6.550813 12.45 5.75 12.45C4.949187 12.45 4.3 11.800813 4.3 11C4.3 10.199187 4.949187 9.55 5.75 9.55C6.550813 9.55 7.2 10.199187 7.2 11Z'),
    ],
  ),
  'folder-open-outline': const DshGlyphArtwork(
    size: 16,
    parts: <DshPart>[
      DshPart('M12.3994 13.5986H2.04956C1.49728 13.5986 1.04956 13.1509 1.04956 12.5986V3.40137C1.04956 2.84908 1.49728 2.40137 2.04956 2.40137H4.76632C5.01016 2.40137 5.24561 2.49046 5.42836 2.6519L6.94088 3.98799C7.12364 4.14943 7.35908 4.23852 7.60293 4.23852H12.3994C12.9517 4.23852 13.3994 4.68624 13.3994 5.23852V7.16991'),
      DshPart('M2.55911 7.93683C2.67584 7.49906 3.07229 7.19446 3.52536 7.19446H13.6491C14.3061 7.19446 14.7846 7.81725 14.6153 8.45209L13.4411 12.856C13.3244 13.2938 12.9279 13.5984 12.4748 13.5984H2.35113C1.69411 13.5984 1.21562 12.9756 1.38489 12.3407L2.55911 7.93683Z'),
    ],
  ),
  'folder-close': const DshGlyphArtwork(
    size: 16,
    parts: <DshPart>[
      DshPart('M1.50439 3.11059C1.50439 2.55831 1.95211 2.1106 2.50439 2.1106H5.43389C5.67773 2.1106 5.91318 2.19969 6.09593 2.36113L7.71649 3.79265C7.89924 3.95409 8.1347 4.04319 8.3785 4.04319H13.4958C14.0481 4.04319 14.4958 4.4909 14.4958 5.04319V12.8894C14.4958 13.4417 14.0481 13.8894 13.4958 13.8894H2.50439C1.95211 13.8894 1.50439 13.4417 1.50439 12.8894V4.04319V3.11059Z'),
      DshPart('M3.63501 7.66614H12.3647'),
    ],
  ),
  'arrow-up': const DshGlyphArtwork(
    size: 16,
    parts: <DshPart>[
      DshPart('M8.3125 0.980183C8.66767 1.0531 8.97902 1.20418 9.2627 1.43233C9.48724 1.61297 9.73029 1.85793 9.97949 2.10714L14.707 6.83468L13.293 8.24874L9 3.95577V15.0417H7V3.95577L2.70703 8.24874L1.29297 6.83468L6.02051 2.10714C6.26971 1.85793 6.51277 1.61297 6.7373 1.43233C6.97662 1.23986 7.28445 1.04402 7.6875 0.980183C7.8973 0.947006 8.1031 0.95516 8.3125 0.980183Z', fill: true),
    ],
  ),
  'project-add-outline': const DshGlyphArtwork(
    size: 16,
    parts: <DshPart>[
      DshPart('M5.54492 2.06738C5.91034 2.06754 6.26318 2.20149 6.53711 2.44336L7.94043 3.68164V4.7998C7.71462 4.74105 7.50367 4.63139 7.32617 4.47461L5.87598 3.19238C5.78477 3.11185 5.66658 3.06754 5.54492 3.06738H2.94922C2.67322 3.06738 2.44946 3.29145 2.44922 3.56738V12.4326C2.44927 12.7087 2.67311 12.9326 2.94922 12.9326H12.9326C13.2086 12.9325 13.4326 12.7086 13.4326 12.4326V8.53613H14.4326V12.4326C14.4326 13.2609 13.7609 13.9325 12.9326 13.9326H2.94922C2.12083 13.9326 1.44927 13.261 1.44922 12.4326V3.56738C1.44946 2.73916 2.12094 2.06738 2.94922 2.06738H5.54492Z', fill: true),
      DshPart('M9.75977 4.50208H14.5509'),
      DshPart('M12.1492 6.89758L12.1492 2.10642'),
    ],
  ),
  'settings-outline': const DshGlyphArtwork(
    size: 16,
    parts: <DshPart>[
      DshPart('M8 9.75012C8.9665 9.75012 9.75 8.96662 9.75 8.00012C9.75 7.03362 8.9665 6.25012 8 6.25012C7.0335 6.25012 6.25 7.03362 6.25 8.00012C6.25 8.96662 7.0335 9.75012 8 9.75012Z'),
      DshPart('M13.0107 7.79377C12.9505 7.89401 12.9205 7.94413 12.9205 7.99951C12.9205 8.0549 12.9505 8.10502 13.0106 8.20528L13.9849 9.83006C14.045 9.93029 14.0751 9.9804 14.0751 10.0358C14.0751 10.0911 14.045 10.1413 13.9849 10.2415L13.0037 11.8777C12.9468 11.9726 12.9184 12.0201 12.8725 12.0461C12.8267 12.072 12.7713 12.072 12.6607 12.072H10.6704C10.5598 12.072 10.5045 12.072 10.4586 12.098C10.4128 12.1239 10.3843 12.1714 10.3274 12.2662L9.33825 13.9142C9.28133 14.009 9.25287 14.0564 9.20703 14.0823C9.16118 14.1083 9.10588 14.1083 8.99529 14.1083H7.00486C6.89426 14.1083 6.83896 14.1083 6.79312 14.0823C6.74727 14.0564 6.71881 14.009 6.6619 13.9142L5.67273 12.2662C5.61581 12.1714 5.58735 12.1239 5.54151 12.098C5.49566 12.072 5.44036 12.072 5.32977 12.072H3.33945C3.2288 12.072 3.17347 12.072 3.12761 12.0461C3.08176 12.0201 3.0533 11.9726 2.9964 11.8777L2.0152 10.2415C1.9551 10.1413 1.92505 10.0911 1.92505 10.0358C1.92505 9.9804 1.9551 9.93029 2.0152 9.83006L2.98951 8.20528C3.04963 8.10502 3.07969 8.0549 3.07969 7.99951C3.07968 7.94413 3.04961 7.89401 2.98946 7.79377L2.01529 6.17011C1.95514 6.06987 1.92507 6.01975 1.92507 5.96437C1.92506 5.90899 1.95512 5.85886 2.01524 5.7586L2.9964 4.1224C3.0533 4.0275 3.08176 3.98005 3.12761 3.95408C3.17347 3.92811 3.2288 3.92811 3.33945 3.92811H5.32977C5.44036 3.92811 5.49566 3.92811 5.54151 3.90216C5.58735 3.87621 5.61581 3.82879 5.67273 3.73397L6.6619 2.08599C6.71881 1.99116 6.74727 1.94375 6.79312 1.9178C6.83896 1.89185 6.89426 1.89185 7.00486 1.89185H8.99529C9.10588 1.89185 9.16118 1.89185 9.20703 1.9178C9.25287 1.94375 9.28133 1.99116 9.33825 2.08599L10.3274 3.73397C10.3843 3.82879 10.4128 3.87621 10.4586 3.90216C10.5045 3.92811 10.5598 3.92811 10.6704 3.92811H12.6607C12.7713 3.92811 12.8267 3.92811 12.8725 3.95408C12.9184 3.98005 12.9468 4.0275 13.0037 4.1224L13.9849 5.7586C14.045 5.85886 14.0751 5.90899 14.0751 5.96437C14.0751 6.01975 14.045 6.06987 13.9849 6.17011L13.0107 7.79377Z'),
    ],
  ),
  'new-chat-outline': const DshGlyphArtwork(
    size: 16,
    parts: <DshPart>[
      DshPart('M2.37091 11.2501C1.58745 9.89288 1.32067 8.29835 1.61969 6.76006C1.91872 5.22177 2.76342 3.8433 3.99826 2.87846C5.2331 1.91362 6.77494 1.42737 8.33988 1.50925C9.90482 1.59113 11.3875 2.23562 12.5149 3.32406C13.6425 4.41269 14.3387 5.87206 14.4754 7.4334C14.612 8.99474 14.18 10.5529 13.2587 11.8209C12.3375 13.0888 10.9891 13.9813 9.46194 14.3337C8.18691 14.628 6.85895 14.5294 5.64989 14.0605C5.1712 13.8748 4.76962 13.4932 4.26534 13.3967C3.67413 13.2835 2.95257 13.5598 2.03794 14.3337'),
      DshPart('M8 5V11'),
      DshPart('M5 8H11'),
    ],
  ),
  'panel-left-outline': const DshGlyphArtwork(
    size: 16,
    parts: <DshPart>[
      DshPart('M13.5 1.5H2.5C1.94772 1.5 1.5 1.94772 1.5 2.5V13.5C1.5 14.0523 1.94772 14.5 2.5 14.5H13.5C14.0523 14.5 14.5 14.0523 14.5 13.5V2.5C14.5 1.94772 14.0523 1.5 13.5 1.5Z'),
      DshPart('M5.5 1.5V14.5'),
    ],
  ),
  'ellipsis-outline': const DshGlyphArtwork(
    size: 16,
    parts: <DshPart>[
      DshPart('M3 9C3.55228 9 4 8.55228 4 8C4 7.44772 3.55228 7 3 7C2.44772 7 2 7.44772 2 8C2 8.55228 2.44772 9 3 9Z', fill: true),
      DshPart('M8 9C8.55228 9 9 8.55228 9 8C9 7.44772 8.55228 7 8 7C7.44772 7 7 7.44772 7 8C7 8.55228 7.44772 9 8 9Z', fill: true),
      DshPart('M13 9C13.5523 9 14 8.55228 14 8C14 7.44772 13.5523 7 13 7C12.4477 7 12 7.44772 12 8C12 8.55228 12.4477 9 13 9Z', fill: true),
    ],
  ),
  'user-outline': const DshGlyphArtwork(
    size: 16,
    parts: <DshPart>[
      DshPart('M8 8.25C9.51878 8.25 10.75 7.01878 10.75 5.5C10.75 3.98122 9.51878 2.75 8 2.75C6.48122 2.75 5.25 3.98122 5.25 5.5C5.25 7.01878 6.48122 8.25 8 8.25Z'),
      DshPart('M2.5 14.5C2.5 11.5 5.25 10.25 8 10.25C10.75 10.25 13.5 11.5 13.5 14.5'),
    ],
  ),
  'close-outline': const DshGlyphArtwork(
    size: 16,
    parts: <DshPart>[
      DshPart('M2.5 2.5L13.5 13.5'),
      DshPart('M13.5 2.5L2.5 13.5'),
    ],
  ),
  'plus-outline': const DshGlyphArtwork(
    size: 16,
    parts: <DshPart>[
      DshPart('M8 2V14'),
      DshPart('M2 8H14'),
    ],
  ),
  'queue-outline': const DshGlyphArtwork(
    size: 14,
    parts: <DshPart>[
      DshPart('M5 6.75H11'),
      DshPart('M5 9H8'),
      DshPart('M2.37067 11.2497C1.5872 9.89252 1.32042 8.29798 1.61945 6.7597C1.91847 5.22141 2.76317 3.84293 3.99801 2.87809C5.23285 1.91325 6.7747 1.427 8.33964 1.50888C9.90458 1.59076 11.3873 2.23526 12.5147 3.32369C13.6422 4.41232 14.3384 5.8717 14.4751 7.43304C14.6118 8.99438 14.1797 10.5525 13.2585 11.8205C12.3372 13.0885 10.9889 13.9809 9.4617 14.3334C8.18666 14.6277 6.8587 14.529 5.64964 14.0601C5.17095 13.8745 4.76937 13.4929 4.26509 13.3963C3.67389 13.2832 2.95232 13.5595 2.0377 14.3334'),
    ],
  ),
  'chevron-down-outline': const DshGlyphArtwork(
    size: 14,
    parts: <DshPart>[
      DshPart('M4 6L7.29289 9.29289C7.68342 9.68342 8.31658 9.68342 8.70711 9.29289L12 6'),
    ],
  ),
  'chevron-right-outline': const DshGlyphArtwork(
    size: 14,
    parts: <DshPart>[
      DshPart('M6 12L9.29289 8.70711C9.68342 8.31658 9.68342 7.68342 9.29289 7.29289L6 4'),
    ],
  ),
  'logout': const DshGlyphArtwork(
    size: 16,
    viewBox: 14,
    parts: <DshPart>[
      DshPart('M3.9961 1.40039C3.37842 1.40039 2.96028 1.40039 2.63867 1.42871C2.32631 1.45627 2.17171 1.50666 2.06641 1.56543C1.85606 1.68288 1.68189 1.85605 1.56446 2.06641C1.50569 2.17173 1.45625 2.32627 1.42871 2.63867C1.40036 2.9603 1.39942 3.37827 1.39942 3.9961L1.39942 9.5752C1.39942 10.193 1.40036 10.611 1.42871 10.9326C1.45625 11.245 1.50569 11.3996 1.56445 11.5049C1.68188 11.7153 1.85605 11.8884 2.06641 12.0059C2.17171 12.0646 2.32631 12.115 2.63867 12.1426C2.96028 12.1709 3.37842 12.1709 3.9961 12.1709V13.5713C3.4033 13.5713 2.91297 13.5721 2.51563 13.5371C2.10906 13.5013 1.73277 13.4233 1.38379 13.2285C0.946838 12.9845 0.585697 12.6235 0.341799 12.1865C0.14725 11.8377 0.0700118 11.4621 0.0341815 11.0557C-0.000847399 10.6583 1.58129e-06 10.1681 1.85029e-06 9.5752L2.09416e-06 3.9961C1.83027e-06 3.40325 -0.000846367 2.91297 0.0341818 2.51563C0.0700164 2.10924 0.147239 1.73362 0.341799 1.38477C0.585703 0.947758 0.946825 0.586744 1.38379 0.342775C1.73277 0.148001 2.10906 0.0700381 2.51563 0.0341813C2.91297 -0.000823893 3.40331 1.37805e-06 3.9961 1.71712e-06L3.9961 1.40039Z', fill: true),
      DshPart('M13.6426 6.51953C13.6705 6.6957 13.6705 6.8756 13.6426 7.05176C13.5902 7.38188 13.4302 7.64112 13.2539 7.86035C13.0857 8.06937 12.8546 8.29971 12.6006 8.55371L9.3086 11.8447L8.31836 10.8545L11.6104 7.56348C11.637 7.53681 11.6628 7.51104 11.6875 7.48633H3.74317V6.08594H11.6885C11.6635 6.06088 11.6374 6.03487 11.6104 6.00781L8.31836 2.7168L9.3086 1.72656L12.6006 5.01758C12.8547 5.27169 13.0857 5.50185 13.2539 5.71094C13.4303 5.93018 13.5902 6.18939 13.6426 6.51953Z', fill: true),
    ],
  ),
};
// GENERATED-ARTWORK-END
