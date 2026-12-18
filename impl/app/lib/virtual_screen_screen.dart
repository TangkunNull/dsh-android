// SPDX-License-Identifier: AGPL-3.0-only
/// 「虚拟屏」页：在对话旁边开一个其他应用的小窗，让 AI 在里面操作。
///
/// ## 这个页面的第一职责是「如实说明前提」
///
/// 纯无障碍**做不到**这件事（平台限制，不是本轮没做完）：
///
/// * 把第三方应用启动到一块非默认屏 —— `ActivityOptions.setLaunchDisplayId`
///   从 API 30 起禁止非系统应用这么用；
/// * 向非默认屏注入输入 —— `AccessibilityService.dispatchGesture` 只作用于默认屏。
///
/// 两条都必须走 shell（`am start --display` / `input --display`），而 shell 只有两条
/// 来路：Shizuku，或系统自带的无线调试。所以没有通道时这一页显示的是**两条配置
/// 引导**，不是一个「打开小窗」按钮 —— 后者点了只会失败，属于假动作。
///
/// ## 画面为什么不过 Flutter
///
/// 预览是 `AndroidView`（PlatformView）里的一块原生 View，帧由虚拟屏自己的
/// ImageReader 直接喂给它（见 `VirtualScreenView`）。每帧编码 PNG 再 base64 过通道
/// 在 1080×1920 上要 30~80ms，10fps 就把主 isolate 打满。Flutter 在这条链路上
/// 只负责三件事：给 View 一个位置、把点击/滑动换算成虚拟屏坐标、叠按钮。
library virtual_screen_screen;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'dsh_tokens.dart';
import 'virtual_screen_client.dart';

/// 预览区的构造器。默认是 PlatformView；测试里注入一个假 widget 就能断言布局与
/// 手势换算，不需要真的把 Android 引擎拉起来。
typedef VirtualPreviewBuilder = Widget Function(BuildContext context, VirtualScreenInfo info);

/// 独立整页。入口在「设置 → 手机助手」与插件页的「手机助手」详情。
class VirtualScreenScreen extends StatelessWidget {
  /// 注入点：测试传假 client。
  final VirtualScreenClient? client;

  /// 注入点：测试传假预览。
  final VirtualPreviewBuilder? previewBuilder;

  const VirtualScreenScreen({super.key, this.client, this.previewBuilder});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Scaffold(
      backgroundColor: t.bgOverlay,
      appBar: AppBar(
        title: const Text('虚拟屏', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w500)),
        backgroundColor: t.bgLayer2,
        foregroundColor: t.labelPrimary,
        elevation: 0,
        scrolledUnderElevation: 0,
      ),
      body: SafeArea(
        child: VirtualScreenPanel(client: client, previewBuilder: previewBuilder),
      ),
    );
  }
}

/// 页面主体。整页与「嵌在别处」共用同一份实现（同 [PhoneControlPanel] 的理由：
/// 两套 UI 必然漂移）。
class VirtualScreenPanel extends StatefulWidget {
  final VirtualScreenClient? client;
  final VirtualPreviewBuilder? previewBuilder;

  const VirtualScreenPanel({super.key, this.client, this.previewBuilder});

  @override
  State<VirtualScreenPanel> createState() => _VirtualScreenPanelState();
}

class _VirtualScreenPanelState extends State<VirtualScreenPanel> {
  late final VirtualScreenClient _client = widget.client ?? const VirtualScreenClient();

  final TextEditingController _code = TextEditingController();
  final TextEditingController _pairPort = TextEditingController();
  final TextEditingController _connectPort = TextEditingController();

  ShellStatus _status = ShellStatus.unavailable;
  VirtualScreenInfo _screen = VirtualScreenInfo.closed;

  List<PhoneAppEntry> _apps = const <PhoneAppEntry>[];
  PhoneAppEntry? _selected;

  bool _loading = true;
  bool _loadingApps = false;

  /// 正在进行的操作名（`shizuku` / `pair` / `open` / `close` / `shot` / `apps`）。
  /// 非 null 时按钮全部禁用 —— 「点了没反应」比「按钮灰着」更难查。
  String? _busy;

  String? _error;
  String? _note;

  @override
  void initState() {
    super.initState();
    unawaited(_bootstrap());
  }

  @override
  void dispose() {
    _code.dispose();
    _pairPort.dispose();
    _connectPort.dispose();
    super.dispose();
  }

  /// 首屏：读通道状态 + 当前小窗状态；有通道才去拉应用列表。
  Future<void> _bootstrap() async {
    final status = await _client.shellStatus();
    VirtualScreenInfo screen = VirtualScreenInfo.closed;
    if (status.available) {
      // 状态读失败不影响页面可用：小窗信息只是展示，不能让整页变错误。
      try {
        screen = await _client.status();
      } on Object {
        screen = VirtualScreenInfo.closed;
      }
    }
    if (!mounted) return;
    setState(() {
      _status = status;
      _screen = screen;
      _loading = false;
    });
    if (status.available) unawaited(_loadApps());
  }

  Future<void> _loadApps() async {
    if (_loadingApps) return;
    setState(() => _loadingApps = true);
    try {
      final apps = await _client.apps();
      if (!mounted) return;
      setState(() {
        _apps = apps;
        _selected = _selected ?? (apps.isEmpty ? null : apps.first);
      });
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message ?? '读不到应用列表');
    } finally {
      if (mounted) setState(() => _loadingApps = false);
    }
  }

  /// 请求 Shizuku 授权。原生侧会等到用户点完（最多 60 秒）再返回。
  Future<void> _authorizeShizuku() async {
    if (_busy != null) return;
    setState(() {
      _busy = 'shizuku';
      _error = null;
      _note = '正在等待 Shizuku 的授权确认…';
    });
    try {
      final status = await _client.requestShizuku();
      if (!mounted) return;
      setState(() {
        _status = status;
        _note = status.available ? '已连接：${_kindLabel(status.kind)}' : null;
      });
      if (status.available) await _loadApps();
    } on MissingPluginException {
      if (!mounted) return;
      setState(() => _error = '当前平台没有虚拟屏实现（只有 Android 构建带 shell 通道）');
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message ?? '授权失败');
    } on TimeoutException {
      if (!mounted) return;
      setState(() => _error = '等待授权超时：请到 Shizuku 应用里确认本应用已被允许');
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '授权失败：$e');
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  /// 无线调试配对。两个端口的校验先在这里做一遍：
  /// 明显填错时不发通道调用，错误提示立刻显示（用户不用等 20 秒超时）。
  Future<void> _pairAdb() async {
    if (_busy != null) return;
    final code = _code.text.trim();
    final pairPort = int.tryParse(_pairPort.text.trim());
    final connectPort = int.tryParse(_connectPort.text.trim());
    if (!RegExp(r'^\d{6,8}$').hasMatch(code)) {
      setState(() => _error = '配对码应为 6 位数字（在「使用配对码配对设备」弹窗里）');
      return;
    }
    if (pairPort == null || pairPort < 1 || pairPort > 65535) {
      setState(() => _error = '配对端口不合法：应填弹窗里 192.168.x.x 后面的那个端口');
      return;
    }
    if (connectPort == null || connectPort < 1 || connectPort > 65535) {
      setState(() => _error = '连接端口不合法：应填「无线调试」主页面上的那个端口');
      return;
    }
    setState(() {
      _busy = 'pair';
      _error = null;
      _note = '正在配对并连接…';
    });
    try {
      final status = await _client.adbPair(code: code, pairPort: pairPort, connectPort: connectPort);
      if (!mounted) return;
      setState(() {
        _status = status;
        _note = status.available ? '无线调试已连接' : null;
        _error = status.available ? null : '配对流程结束但通道仍不可用，检查两端端口后重试';
      });
      if (status.available) await _loadApps();
    } on MissingPluginException {
      if (!mounted) return;
      setState(() => _error = '当前平台没有虚拟屏实现（只有 Android 构建带 shell 通道）');
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message ?? '配对失败');
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _open() async {
    final app = _selected;
    if (app == null) {
      setState(() => _error = '先选一个应用');
      return;
    }
    if (_busy != null) return;
    setState(() {
      _busy = 'open';
      _error = null;
      _note = '正在创建虚拟屏并启动 ${app.name}…';
    });
    try {
      final info = await _client.open(app: app.package);
      if (!mounted) return;
      setState(() {
        _screen = info;
        _note = info.mayBeBlank
            ? '已打开，但这台设备只允许私有虚拟屏（displayPath=private）：画面可能是黑的。'
                '改用 Shizuku 通道后通常能正常显示。'
            : '已打开：${app.name}（display ${info.displayId}）';
      });
    } on MissingPluginException {
      if (!mounted) return;
      setState(() => _error = '当前平台没有虚拟屏实现（只有 Android 构建带 shell 通道）');
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.message ?? '打开小窗失败';
        _note = null;
      });
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _close() async {
    if (_busy != null) return;
    setState(() {
      _busy = 'close';
      _error = null;
    });
    try {
      await _client.close();
      if (!mounted) return;
      setState(() {
        _screen = VirtualScreenInfo.closed;
        _note = '小窗已关闭';
      });
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message ?? '关闭失败');
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _screenshot() async {
    if (_busy != null) return;
    setState(() {
      _busy = 'shot';
      _error = null;
    });
    try {
      final shot = await _client.screenshot();
      if (!mounted) return;
      setState(() => _note = '已保存到 ${shot.path}（${shot.width}×${shot.height}，${shot.bytes} 字节）');
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message ?? '截图失败');
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  /// 点按转发：把 View 内的局部坐标换算成虚拟屏像素坐标。
  Future<void> _forwardTap(Offset local, Size box) async {
    final info = _screen;
    if (!info.open || box.width <= 0 || box.height <= 0) return;
    final x = local.dx / box.width * info.width;
    final y = local.dy / box.height * info.height;
    try {
      await _client.tap(x, y);
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message ?? '点击失败');
    }
  }

  Future<void> _forwardSwipe(Offset from, Offset to, Size box) async {
    final info = _screen;
    if (!info.open || box.width <= 0 || box.height <= 0) return;
    try {
      await _client.swipe(
        from.dx / box.width * info.width,
        from.dy / box.height * info.height,
        to.dx / box.width * info.width,
        to.dy / box.height * info.height,
      );
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message ?? '滑动失败');
    }
  }

  // 不用 switch 表达式：这个工程的 SDK 下限是 2.17（switch 表达式要 3.0）。
  String _kindLabel(String kind) {
    if (kind == ShellKind.shizuku) return 'Shizuku 通道';
    if (kind == ShellKind.adb) return '无线调试通道';
    return '未连接';
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    if (_loading) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 28),
        child: Center(
          child: SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 1.8, color: t.labelTertiary),
          ),
        ),
      );
    }
    return ListView(
      key: const Key('virtual-page'),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
      children: [
        _header(t),
        if (!_status.available) ..._guide(t) else ..._console(t),
        if (_note != null && _error == null)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(
              _note!,
              key: const Key('virtual-note'),
              style: TextStyle(fontSize: 11.5, height: 1.6, color: t.labelTertiary),
            ),
          ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(
              _error!,
              key: const Key('virtual-error'),
              style: TextStyle(fontSize: 12, height: 1.5, color: t.stateError),
            ),
          ),
      ],
    );
  }

  Widget _header(DshTokens t) {
    final color = _status.available ? t.stateSuccess : t.stateWarn;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '在对话里开一个应用的小窗',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: t.labelPrimary),
                ),
                const SizedBox(height: 2),
                Text(
                  '模型在这个小窗里点击、滑动、输入；手机主屏不受影响。',
                  style: TextStyle(fontSize: 12, height: 1.5, color: t.labelTertiary),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Text(
            _kindLabel(_status.kind),
            key: const Key('virtual-kind'),
            style: TextStyle(fontSize: 12.5, color: color),
          ),
        ],
      ),
    );
  }

  // ── 没有通道：两条引导 ─────────────────────────────────────────────────

  List<Widget> _guide(DshTokens t) {
    return [
      const SizedBox(height: 12),
      Container(
        key: const Key('virtual-guide'),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: t.bgLayer3,
          borderRadius: BorderRadius.circular(DshTokens.radiusMd),
          border: Border.all(color: t.borderL2, width: DshTokens.hairline),
        ),
        child: Text(
          '这条路需要一个「shell 通道」：把别的应用开进虚拟屏、向虚拟屏注入输入，'
          '在 Android 上只能由 shell 完成（系统不允许普通应用自己做，不是这个版本没做）。\n'
          '下面两种任选其一即可，配好后这一页会自动切到操作界面。',
          style: TextStyle(fontSize: 11.5, height: 1.7, color: t.labelSecondary),
        ),
      ),
      const SizedBox(height: 14),
      Text('方式一：Shizuku（授权一次，长期可用）',
          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: t.labelPrimary)),
      const SizedBox(height: 4),
      Text(
        _status.shizukuRunning
            ? (_status.shizukuGranted ? 'Shizuku 已运行且已授权。' : 'Shizuku 已运行，等待授权。')
            : '没有检测到 Shizuku：先安装 Shizuku 应用并用无线调试或 root 启动它。',
        style: TextStyle(fontSize: 11.5, height: 1.6, color: t.labelTertiary),
      ),
      const SizedBox(height: 8),
      Align(
        alignment: Alignment.centerLeft,
        child: ElevatedButton(
          key: const Key('virtual-shizuku-auth'),
          onPressed: _busy == null ? _authorizeShizuku : null,
          child: Text(_busy == 'shizuku' ? '等待授权…' : '授权 Shizuku'),
        ),
      ),
      const SizedBox(height: 18),
      Text('方式二：无线调试（系统自带，需要配对码）',
          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: t.labelPrimary)),
      const SizedBox(height: 4),
      Text(
        '开发者选项 → 无线调试。两个端口不一样：配对码在「使用配对码配对设备」弹窗里，'
        '连接端口在无线调试主页面。',
        style: TextStyle(fontSize: 11.5, height: 1.6, color: t.labelTertiary),
      ),
      const SizedBox(height: 10),
      _field(t, key: const Key('virtual-adb-code'), controller: _code, label: '配对码（6 位数字）',
          keyboard: TextInputType.number),
      _field(t, key: const Key('virtual-adb-pair-port'), controller: _pairPort, label: '配对端口',
          keyboard: TextInputType.number),
      _field(t, key: const Key('virtual-adb-connect-port'), controller: _connectPort,
          label: '连接端口', keyboard: TextInputType.number),
      const SizedBox(height: 6),
      Align(
        alignment: Alignment.centerLeft,
        child: ElevatedButton(
          key: const Key('virtual-adb-submit'),
          onPressed: _busy == null ? _pairAdb : null,
          child: Text(_busy == 'pair' ? '配对中…' : '配对并连接'),
        ),
      ),
      const SizedBox(height: 14),
      Text(
        '两种方式都不可用时，虚拟屏功能无法启用 —— 这是 Android 的平台限制，'
        '没有任何纯无障碍的替代方案。',
        style: TextStyle(fontSize: 11, height: 1.6, color: t.labelTertiary),
      ),
    ];
  }

  Widget _field(
    DshTokens t, {
    required Key key,
    required TextEditingController controller,
    required String label,
    TextInputType? keyboard,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: TextField(
        key: key,
        controller: controller,
        keyboardType: keyboard,
        style: TextStyle(fontSize: 13, color: t.labelPrimary),
        decoration: InputDecoration(
          labelText: label,
          isDense: true,
          labelStyle: TextStyle(fontSize: 12, color: t.labelTertiary),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(DshTokens.radiusMd),
            borderSide: BorderSide(color: t.borderL2, width: DshTokens.hairline),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(DshTokens.radiusMd),
            borderSide: BorderSide(color: t.borderL3, width: DshTokens.hairline),
          ),
        ),
      ),
    );
  }

  // ── 有通道：选应用 + 预览 ──────────────────────────────────────────────

  List<Widget> _console(DshTokens t) {
    return [
      const SizedBox(height: 12),
      Row(
        children: [
          Expanded(
            child: OutlinedButton(
              key: const Key('virtual-pick-app'),
              onPressed: _busy == null ? () => _pickApp(t) : null,
              child: Text(
                _selected == null ? '选择应用' : _selected!.name,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13),
              ),
            ),
          ),
          const SizedBox(width: 8),
          ElevatedButton(
            key: const Key('virtual-open'),
            onPressed: _busy == null ? _open : null,
            child: Text(_busy == 'open' ? '打开中…' : '打开小窗'),
          ),
        ],
      ),
      if (_loadingApps)
        Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Text('正在读取应用列表…',
              style: TextStyle(fontSize: 11.5, color: t.labelTertiary)),
        ),
      const SizedBox(height: 12),
      _preview(t),
      const SizedBox(height: 12),
      Row(
        children: [
          Expanded(
            child: OutlinedButton(
              key: const Key('virtual-close'),
              onPressed: _screen.open && _busy == null ? _close : null,
              child: const Text('关闭小窗', style: TextStyle(fontSize: 13)),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: OutlinedButton(
              key: const Key('virtual-screenshot'),
              onPressed: _screen.open && _busy == null ? _screenshot : null,
              child: Text(_busy == 'shot' ? '保存中…' : '截图', style: const TextStyle(fontSize: 13)),
            ),
          ),
        ],
      ),
      if (!_screen.open)
        Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Text(
            '小窗里没有内容时，「关闭」「截图」不可用 —— 先选应用点「打开小窗」。',
            style: TextStyle(fontSize: 11, height: 1.6, color: t.labelTertiary),
          ),
        ),
    ];
  }

  /// 预览区：按虚拟屏比例居中、黑边填充，点击/滑动按比例换算后转发。
  Widget _preview(DshTokens t) {
    final info = _screen;
    if (!info.open) {
      return Container(
        key: const Key('virtual-preview-empty'),
        height: 220,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: Colors.black,
          borderRadius: BorderRadius.circular(DshTokens.radiusMd),
          border: Border.all(color: t.borderL2, width: DshTokens.hairline),
        ),
        child: Text('还没有打开小窗',
            style: TextStyle(fontSize: 12, color: t.labelTertiary)),
      );
    }
    final builder = widget.previewBuilder ?? _defaultPreview;
    return Container(
      key: const Key('virtual-preview'),
      color: Colors.black,
      child: AspectRatio(
        aspectRatio: info.width > 0 && info.height > 0 ? info.width / info.height : 9 / 16,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final box = Size(constraints.maxWidth, constraints.maxHeight);
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapUp: (details) => unawaited(_forwardTap(details.localPosition, box)),
              onPanStart: (details) => _dragStart = details.localPosition,
              // DragEndDetails 不带坐标（不同 Flutter 版本的字段还不一样），
              // 所以终点用 onPanUpdate 的最后一个位置 —— 这也是手指抬起的地方。
              onPanUpdate: (details) => _dragEnd = details.localPosition,
              onPanEnd: (_) {
                final start = _dragStart;
                final end = _dragEnd;
                _dragStart = null;
                _dragEnd = null;
                if (start == null || end == null) return;
                unawaited(_forwardSwipe(start, end, box));
              },
              child: builder(context, info),
            );
          },
        ),
      ),
    );
  }

  Offset? _dragStart;
  Offset? _dragEnd;

  /// 默认预览：原生 View，帧不过 Flutter。
  Widget _defaultPreview(BuildContext context, VirtualScreenInfo info) {
    return AndroidView(
      viewType: 'ai.dsh/virtual_screen',
      creationParamsCodec: const StandardMessageCodec(),
    );
  }

  /// 应用选择：底部列表而不是 DropdownButton —— 列表可以显示包名，也更容易在
  /// 一两百个应用里找（DropdownButton 的菜单在窄屏上会占满整屏且不能搜索）。
  Future<void> _pickApp(DshTokens t) async {
    final picked = await showModalBottomSheet<PhoneAppEntry>(
      context: context,
      backgroundColor: t.bgLayer2,
      builder: (context) => SafeArea(
        child: ListView.builder(
          key: const Key('virtual-app-list'),
          itemCount: _apps.length,
          itemBuilder: (context, index) {
            final app = _apps[index];
            return ListTile(
              dense: true,
              title: Text(app.name, style: TextStyle(fontSize: 13, color: t.labelPrimary)),
              subtitle: Text(app.package,
                  style: TextStyle(fontSize: 11, color: t.labelTertiary)),
              onTap: () => Navigator.of(context).pop(app),
            );
          },
        ),
      ),
    );
    if (picked != null && mounted) {
      setState(() {
        _selected = picked;
        _error = null;
      });
    }
  }
}
