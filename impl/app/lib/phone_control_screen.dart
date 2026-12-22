// SPDX-License-Identifier: AGPL-3.0-only
/// 设置 → 手机助手。原生控件，不走 IR：这是壳层自己的界面。
///
/// 页面内容按「用户要做的决定」排序，而不是按实现顺序：
///
///   1. 总开关 —— 关着的时候下面的一切都没有意义；
///   2. 无障碍 + 通知 —— 两个系统授权，缺哪个工具就不能干活；
///   3. 截图方式 —— 三选一，全部生效：选「保持录屏授权」时下方出现
///      「录屏授权」行（未授权/已授权 + 立即授权/停止授权）；
///   4. 确认方式 —— 三选一，运行时按它真的会拦（审批卡片，见
///      src/phone/approval.mjs）：always 不问；session 每个会话问一次；
///      each 每次状态变更类调用都问。只读类工具从不问。
///   5. 受保护应用 —— 名单内的应用不会被启动、读取或操作；
///   6. 高级（默认折叠）—— 中文输入（内置 DSH 输入法是否启用）与操作悬浮条
///      （开关 + 悬浮窗权限）。这两项不是「每台机器都必须动」的开关，所以折起来，
///      但它们坏掉时用户会直接感觉到的（中文写不进去 / 看不到谁在操作）；
///   7. 安全说明 —— 最后一句必须是「密码、验证码、支付、系统设置交还用户」。
///
/// 打开总开关时会**自动跳一次**系统无障碍设置页（见 [_PhoneControlPanelState
/// ._maybeAutoJump]）：开关打开而没有无障碍，等于模型能看见工具却一个都调不动，
/// 用户还得自己回来找那一行。跳转失败（少数 ROM 没有这个页面）回退到应用详情页，
/// 再失败就在页面上明说 —— 不静默。
///
/// 「录屏授权」按钮的语义与截图方式是配套的：`projection-each` 不需要按钮
/// （每次截图自己弹系统框），只有 `projection-session` 才需要一个用户主动
/// 授权/停止的地方 —— Android 14 要求这种常驻授权必须由用户显式发起，
/// 不能由工具调用在后台悄悄拿。
library phone_control_screen;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'dsh_tokens.dart';
import 'phone_control_client.dart';
import 'virtual_screen_screen.dart';

/// 截图方式的可选项。三项都已接入：a11y 直接截；
/// projection-each 每次截图弹一次系统授权框；projection-session 授权一次保持。
class _ShotOption {
  final String value;
  final String label;
  final String description;

  const _ShotOption(this.value, this.label, this.description);
}

const List<_ShotOption> _shotOptions = <_ShotOption>[
  _ShotOption(
    'a11y',
    '无障碍截图（无需每次授权）',
    'Android 11 及以上直接截，不再弹窗；Android 10 及以下首次会自动请求一次录屏授权并保持，之后不再弹窗（要撤销授权，切到「保持录屏授权直到关闭」后点下方的停止按钮）。',
  ),
  _ShotOption(
    'projection-each',
    '每次录屏授权',
    '每次截图都弹一次系统录屏授权框，你逐次点头确认；点完才截这一张。',
  ),
  _ShotOption(
    'projection-session',
    '保持录屏授权直到关闭',
    '授权一次（弹一次系统框），之后保持到你在下方点「停止授权」；会话期间通知栏有一条常驻提示。',
  ),
];

/// 确认方式的可选项。
class _ConfirmOption {
  final String value;
  final String label;
  final String description;

  const _ConfirmOption(this.value, this.label, this.description);
}

const List<_ConfirmOption> _confirmOptions = <_ConfirmOption>[
  _ConfirmOption('each', '每次都询问', '每一步操作前都先问你一次（默认，最安全）。'),
  _ConfirmOption('session', '本任务免确认', '这一轮任务里允许过之后不再重复问。'),
  _ConfirmOption('always', '始终免确认', '从此不再询问，模型可以直接操作。'),
];
/// 独立整页（插件页点进来时用）。
class PhoneControlScreen extends StatelessWidget {
  /// 注入点：测试里传一个假 client 就能断言「点了以后写了什么」。
  final PhoneControlClient? client;

  const PhoneControlScreen({super.key, this.client});

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return Scaffold(
      backgroundColor: t.bgOverlay,
      appBar: AppBar(
        title: const Text('手机助手', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w500)),
        backgroundColor: t.bgLayer2,
        foregroundColor: t.labelPrimary,
        elevation: 0,
        scrolledUnderElevation: 0,
      ),
      body: SafeArea(
        child: ListView(
          key: const Key('phone-control-page'),
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
          children: [
            PhoneControlPanel(client: client),
          ],
        ),
      ),
    );
  }
}

/// 设置页「手机助手」分区的内容，也是整页的主体。
///
/// 两个入口共用同一个 widget：设置页的分区就是一个 ListView 的 child，整页也是。
/// 分成两套 UI 必然漂移（一处加了开关另一处忘了），这在这个仓库里已经踩过。
class PhoneControlPanel extends StatefulWidget {
  final PhoneControlClient? client;

  const PhoneControlPanel({super.key, this.client});

  @override
  State<PhoneControlPanel> createState() => _PhoneControlPanelState();
}

class _PhoneControlPanelState extends State<PhoneControlPanel> with WidgetsBindingObserver {
  late final PhoneControlClient _client = widget.client ?? const PhoneControlClient();

  PhoneControlStatus _status = PhoneControlStatus.unavailable;
  bool _loading = true;
  bool _busy = false;
  String? _error;

  /// 「保持录屏授权」当前是否激活（`projection-session` 模式的授权状态）。
  ///
  /// 不塞进 [PhoneControlStatus]：授权动作完成后原生会直接回新状态，单独一个
  /// 字段让按钮刷新不必等一份完整快照。null = 还没查过（进页面时查一次）。
  bool? _captureActive;

  /// 「高级」是否展开。默认折叠：里面的两项（中文输入、悬浮条）对多数用户是
  /// 「设一次就不管」的，摊开在主页面上会把总开关和无障碍挤下去。
  bool _advancedOpen = false;

  /// 本次页面生命周期里是否已经自动跳过无障碍设置。
  ///
  /// **只跳一次**，不是每次刷新都跳：从系统设置返回时 `resumed` 会刷新状态，
  /// 如果那时用户点的是返回（而不是开启开关），再跳一次就变成「返回不了」——
  /// 一个自己把自己锁住的页面。
  bool _autoJumped = false;

  @override
  void initState() {
    super.initState();
    // 从系统设置页回来要重新读三项授权。以前这里用「跳转后等 2 秒再读」凑，
    // 那是猜；`resumed` 是系统给的确定信号，也顺带覆盖了「用户按 Home 再回来」。
    WidgetsBinding.instance.addObserver(this);
    _refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_refresh());
  }

  Future<void> _refresh() async {
    final status = await _client.read();
    if (!mounted) return;
    setState(() {
      _status = status;
      _loading = false;
    });
    await _refreshCapture();
    await _maybeAutoJump();
  }

  /// 查一次「保持录屏授权」的进程内状态。
  ///
  /// 失败按「未知」处理而不是报错：这一行只服务于 projection-session 模式，
  /// 老平台/测试环境没有这个方法，报错会把整个设置页弄成错误态。
  ///
  /// 手机助手整体不可用时直接跳过：通道都没有实现的话，这个查询只会留下一个
  /// 永远等不到响应的超时 Timer（widget 测试里就是「Timer is still pending」）。
  Future<void> _refreshCapture() async {
    if (!_status.supported) return;
    try {
      final state = await _client.screenCaptureStatus();
      if (!mounted) return;
      setState(() => _captureActive = state.active);
    } on MissingPluginException {
      if (mounted) setState(() => _captureActive = null);
    } on TimeoutException {
      if (mounted) setState(() => _captureActive = null);
    } on PlatformException {
      if (mounted) setState(() => _captureActive = null);
    } catch (_) {
      if (mounted) setState(() => _captureActive = null);
    }
  }

  /// 点「立即授权」。走原生授权 Activity → 前台服务 → projection，可能几十秒。
  Future<void> _startCapture() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final state = await _client.screenCaptureStart();
      if (!mounted) return;
      setState(() => _captureActive = state.active);
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message ?? '录屏授权没有完成');
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '录屏授权失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 点「停止授权」。
  Future<void> _stopCapture() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final state = await _client.screenCaptureStop();
      if (!mounted) return;
      setState(() => _captureActive = state.active);
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message ?? '停止录屏授权失败');
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '停止录屏授权失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 从名单里移除一个包。整体写入：把当前名单滤掉这一项后发回去。
  Future<void> _removeProtectedApp(String packageName) async {
    await _writeProtectedApps(
      _status.protectedApps.map((a) => a.packageName).toList()..remove(packageName),
    );
  }

  /// 弹出已安装应用选择器，把勾选的包并入名单后整体写入。
  Future<void> _addProtectedApps() async {
    final picked = await showModalBottomSheet<List<String>>(
      context: context,
      builder: (_) => _ProtectedAppPicker(client: _client, current: _status.protectedApps),
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    final merged = <String>{
      ..._status.protectedApps.map((a) => a.packageName),
      ...picked,
    }.toList();
    await _writeProtectedApps(merged);
  }

  /// 整体写一次名单并采用返回的新快照。失败显示原因，不做乐观更新。
  Future<void> _writeProtectedApps(List<String> packages) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final next = await _client.setProtectedApps(packages);
      if (!mounted) return;
      setState(() => _status = next);
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message ?? '保存受保护名单失败');
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '保存受保护名单失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 总开关开着、无障碍却没开 → 自动跳一次系统设置页。
  ///
  /// 两条触发路径：进入页面时（[_refresh] 之后）和用户刚打开总开关时
  /// （[_write] 之后）。两条都走这里，因为「页面已经开着、用户自己把开关推上去」
  /// 是最常见的一条，只在 initState 里判断会漏掉它。
  Future<void> _maybeAutoJump() async {
    if (_autoJumped) return;
    if (!mounted) return;
    if (_loading || !_status.supported) return;
    if (!_status.enabled || _status.a11y) return;
    _autoJumped = true;
    await _openAccessibility();
  }

  /// 写一次设置并采用原生返回的新快照。
  ///
  /// 不做乐观更新：这个开关决定模型能不能动屏幕，界面显示「已开启」而原生仍是
  /// 关闭是最坏的一种不一致。写失败就把原因显示在页面上（不是 SnackBar ——
  /// 分区可能滚出屏幕，SnackBar 一闪而过，用户回头看不到为什么没生效）。
  Future<void> _write({bool? enabled, String? confirm, String? screenshotMode, bool? overlay}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final next = await _client.write(
        enabled: enabled,
        confirm: confirm,
        screenshotMode: screenshotMode,
        overlay: overlay,
      );
      if (!mounted) return;
      setState(() {
        _status = next;
        _error = null;
      });
      // 先写设置、再跳系统页：顺序反过来的话，用户在设置页开了无障碍回来，
      // 总开关还是关的，工具服务仍然回 phone-not-enabled。
      if (enabled == true) await _maybeAutoJump();
    } on MissingPluginException {
      if (!mounted) return;
      setState(() => _error = '当前平台没有手机助手实现，设置没有保存');
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message ?? '保存失败');
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '保存失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 跳系统无障碍设置页。
  ///
  /// 原生侧先试 `ACTION_ACCESSIBILITY_SETTINGS`，失败退到「应用详情页」，两者
  /// 都不行才回错误 —— 具体文案由原生给（它知道是哪个 Intent 失败了），这里
  /// 只负责把它显示出来，并在前面补一句「我们试过了什么」。
  Future<void> _openAccessibility() async {
    try {
      await _client.openAccessibilitySettings();
    } on MissingPluginException {
      if (!mounted) return;
      setState(() => _error = '当前平台没有手机助手实现，打不开系统无障碍设置');
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message ?? '打不开系统无障碍设置，也不到应用详情页');
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '打不开系统设置：$e');
    }
    // 不在这里定时刷新：系统设置页一定伴随 pause/resume，`didChangeAppLifecycleState`
    // 会拿到那个信号。定时器只会让测试多一个挂着的 Timer，真机上还可能读到中间态。
  }

  /// 「中文输入」行 → 系统输入法设置页。
  ///
  /// 用户在那里勾「DSH 输入法」。我们不做「自动帮他开」：启用输入法的写权限
  /// （WRITE_SECURE_SETTINGS）不是普通应用能拿到的，硬来只会失败。
  Future<void> _openImeSettings() async {
    try {
      await _client.openImeSettings();
    } on MissingPluginException {
      if (!mounted) return;
      setState(() => _error = '当前平台没有手机助手实现，打不开系统输入法设置');
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message ?? '打不开系统输入法设置');
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '打不开系统输入法设置：$e');
    }
  }

  /// 「悬浮窗权限」行 → 系统「显示在其他应用上层」页。
  Future<void> _openOverlaySettings() async {
    try {
      await _client.openOverlaySettings();
    } on MissingPluginException {
      if (!mounted) return;
      setState(() => _error = '当前平台没有手机助手实现，打不开悬浮窗权限页');
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message ?? '打不开悬浮窗权限页');
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '打不开悬浮窗权限页：$e');
    }
  }

  Future<void> _openNotifications() async {
    try {
      await _client.openNotificationSettings();
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message ?? '打不开通知设置');
    } catch (_) {
      if (!mounted) return;
      setState(() => _error = '打不开通知设置');
    }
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
    if (!_status.supported) {
      return _notice(
        t,
        key: const Key('phone-unsupported'),
        text: '当前平台没有手机助手实现（只有 Android 构建带无障碍与工具服务）。',
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _switchRow(t),
        if (!_status.enabled)
          Padding(
            padding: const EdgeInsets.only(top: 6, bottom: 4),
            child: Text(
              '关闭时模型仍然能看到这些工具，但每次调用都会返回「未启用」—— 这样排错时不会去猜端口或 token。',
              style: TextStyle(fontSize: 11, height: 1.6, color: t.labelTertiary),
            ),
          ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              _error!,
              key: const Key('phone-error'),
              style: TextStyle(fontSize: 12, height: 1.5, color: t.stateError),
            ),
          ),
        _divider(t),
        _a11yRow(t),
        _notificationRow(t),
        _divider(t),
        _virtualRow(t),
        _divider(t),
        _choiceGroup<_ShotOption>(
          t,
          title: '截图方式',
          subtitle: '决定 phone_screenshot 怎么拿到画面',
          options: _shotOptions,
          selected: _status.screenshotMode,
          keyOf: (o) => Key('phone-shot-${o.value}'),
          labelOf: (o) => o.label,
          valueOf: (o) => o.value,
          descriptionOf: (o) => o.description,
          onSelected: (o) => _write(screenshotMode: o.value),
        ),
        if (_status.screenshotMode == 'projection-session') ...[
          _captureRow(t),
        ],
        _divider(t),
        _choiceGroup<_ConfirmOption>(
          t,
          title: '确认方式',
          subtitle: '决定模型每次动手前要不要先问你（读屏、列应用、截图、看小窗这些只读操作不问）',
          options: _confirmOptions,
          selected: _status.confirm,
          keyOf: (o) => Key('phone-confirm-${o.value}'),
          labelOf: (o) => o.label,
          valueOf: (o) => o.value,
          descriptionOf: (o) => o.description,
          onSelected: (o) => _write(confirm: o.value),
        ),
        _divider(t),
        _protectedSection(t),
        _divider(t),
        _advancedSection(t),
        _divider(t),
        _safetyNote(t),
      ],
    );
  }

  Widget _switchRow(DshTokens t) {
    return Padding(
      padding: const EdgeInsets.only(top: 14, bottom: 4),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '启用手机助手',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: t.labelPrimary),
                ),
                const SizedBox(height: 2),
                Text(
                  '允许模型读屏、点击、滑动、输入与启动应用（开启后会跳到无障碍设置）',
                  style: TextStyle(fontSize: 12, height: 1.5, color: t.labelTertiary),
                ),
              ],
            ),
          ),
          Switch(
            key: const Key('phone-enabled-switch'),
            value: _status.enabled,
            onChanged: _busy ? null : (v) => _write(enabled: v),
          ),
        ],
      ),
    );
  }

  Widget _a11yRow(DshTokens t) {
    return _statusRow(
      t,
      key: const Key('phone-a11y-row'),
      label: '无障碍服务',
      value: _status.a11y ? '已开启' : '未开启',
      valueColor: _status.a11y ? t.stateSuccess : t.stateWarn,
      action: _status.a11y ? null : '去开启',
      actionKey: const Key('phone-a11y-open'),
      onAction: _openAccessibility,
    );
  }

  Widget _notificationRow(DshTokens t) {
    return _statusRow(
      t,
      key: const Key('phone-notification-row'),
      label: '通知权限',
      value: _status.notification ? '已授权' : '未授权',
      valueColor: _status.notification ? t.stateSuccess : t.stateWarn,
      action: _status.notification ? null : '去授权',
      actionKey: const Key('phone-notification-open'),
      onAction: _openNotifications,
    );
  }

  /// 虚拟屏入口。
  ///
  /// 前置条件与无障碍**无关**（它要的是 shell 通道），所以单独一行、单独一页：
  /// 把小窗的配置塞进这一页会让「总开关关着但小窗能用」这种状态无法表达。
  Widget _virtualRow(DshTokens t) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: const Key('phone-virtual-open'),
        borderRadius: BorderRadius.circular(DshTokens.radiusMd),
        hoverColor: t.interactiveHover,
        onTap: () => Navigator.of(context).push<void>(
          MaterialPageRoute<bool>(builder: (_) => const VirtualScreenScreen()),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('虚拟屏',
                        style: TextStyle(fontSize: 13.5, color: t.labelPrimary)),
                    const SizedBox(height: 2),
                    Text(
                      '在对话旁边开一个其他应用的小窗（需要 Shizuku 或无线调试）',
                      style: TextStyle(fontSize: 11.5, height: 1.5, color: t.labelTertiary),
                    ),
                  ],
                ),
              ),
              Icon(Icons.chevron_right, size: 18, color: t.labelTertiary),
            ],
          ),
        ),
      ),
    );
  }

  Widget _statusRow(
    DshTokens t, {
    required Key key,
    required String label,
    required String value,
    required Color valueColor,
    String? action,
    Key? actionKey,
    VoidCallback? onAction,
  }) {
    return Padding(
      key: key,
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Row(
        children: [
          Expanded(
            child: Text(label, style: TextStyle(fontSize: 13.5, color: t.labelPrimary)),
          ),
          Text(value, style: TextStyle(fontSize: 12.5, color: valueColor)),
          if (action != null) ...[
            const SizedBox(width: 8),
            InkWell(
              key: actionKey,
              borderRadius: BorderRadius.circular(DshTokens.radiusSm),
              onTap: onAction,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                child: Text(
                  action,
                  style: TextStyle(fontSize: 12.5, color: t.link, fontWeight: FontWeight.w500),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 「录屏授权」行：只在截图方式为 projection-session 时出现。
  ///
  /// 状态是真值（原生 `ScreenCaptureManager` 的进程内单例），不是页面记的 ——
  /// 页面记一份会出现「按钮写着已授权、截图却报 projection-session-inactive」。
  Widget _captureRow(DshTokens t) {
    final active = _captureActive ?? false;
    return _statusRow(
      t,
      key: const Key('phone-capture-row'),
      label: '录屏授权',
      value: active ? '已授权' : '未授权',
      valueColor: active ? t.stateSuccess : t.stateWarn,
      action: active ? '停止授权' : '立即授权',
      actionKey: Key(active ? 'phone-capture-stop' : 'phone-capture-start'),
      onAction: active ? _stopCapture : _startCapture,
    );
  }

  /// 「受保护应用」分区：名单逐条列出（可移除）+「添加」入口。
  ///
  /// 名单语义写明在副标题里：名单内的应用不会被启动、读取或操作。空态也要
  /// 出现「添加」入口 —— 用户第一件事往往就是把某个银行应用以外的东西加进来。
  Widget _protectedSection(DshTokens t) {
    final apps = _status.protectedApps;
    return Padding(
      padding: const EdgeInsets.only(top: 14, bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '受保护应用',
                      style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: t.labelPrimary),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '名单内的应用不会被启动、读取或操作；移除后模型可以对它执行操作。',
                      style: TextStyle(fontSize: 11.5, height: 1.5, color: t.labelTertiary),
                    ),
                  ],
                ),
              ),
              InkWell(
                key: const Key('phone-protected-add'),
                borderRadius: BorderRadius.circular(DshTokens.radiusSm),
                onTap: _busy ? null : _addProtectedApps,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.add, size: 14, color: t.link),
                      const SizedBox(width: 3),
                      Text('添加', style: TextStyle(fontSize: 12.5, color: t.link, fontWeight: FontWeight.w500)),
                    ],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          if (apps.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(
                '名单是空的（默认名单已被全部移除）：所有已安装应用都可能被模型启动或操作。',
                key: const Key('phone-protected-empty'),
                style: TextStyle(fontSize: 11.5, height: 1.5, color: t.stateWarn),
              ),
            )
          else
            for (final app in apps)
              _protectedRow(t, app),
        ],
      ),
    );
  }

  /// 名单里的一条：应用名 + 包名 + 移除。
  Widget _protectedRow(DshTokens t, PhoneProtectedApp app) {
    return Padding(
      key: Key('phone-protected-${app.packageName}'),
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  app.installed ? app.name : '${app.packageName}（未安装）',
                  style: TextStyle(fontSize: 12.5, color: t.labelPrimary),
                ),
                Text(
                  app.packageName,
                  style: TextStyle(fontSize: 10.5, color: t.labelTertiary),
                ),
              ],
            ),
          ),
          InkWell(
            key: Key('phone-protected-remove-${app.packageName}'),
            borderRadius: BorderRadius.circular(DshTokens.radiusSm),
            onTap: _busy ? null : () => _removeProtectedApp(app.packageName),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Text('移除', style: TextStyle(fontSize: 12, color: t.stateError)),
            ),
          ),
        ],
      ),
    );
  }

  /// 单选组。用自绘行而不是 RadioListTile：后者在窄屏里左边距会把标题挤成两行，
  /// 而这个页面在设置分区里可用宽度可能只有 300 多。
  Widget _choiceGroup<T>(
    DshTokens t, {
    required String title,
    required String subtitle,
    required List<T> options,
    required String selected,
    required Key Function(T) keyOf,
    required String Function(T) labelOf,
    required String Function(T) valueOf,
    required String Function(T) descriptionOf,
    required void Function(T) onSelected,
  }) {
    return Padding(
      padding: const EdgeInsets.only(top: 14, bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: t.labelPrimary)),
          const SizedBox(height: 2),
          Text(subtitle, style: TextStyle(fontSize: 11.5, height: 1.5, color: t.labelTertiary)),
          const SizedBox(height: 8),
          for (final option in options)
            _choiceRow(
              t,
              key: keyOf(option),
              label: labelOf(option),
              description: descriptionOf(option),
              selected: valueOf(option) == selected,
              onTap: _busy ? null : () => onSelected(option),
            ),
        ],
      ),
    );
  }

  Widget _choiceRow(
    DshTokens t, {
    required Key key,
    required String label,
    required String description,
    required bool selected,
    VoidCallback? onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: selected ? t.navActive : Colors.transparent,
        borderRadius: BorderRadius.circular(DshTokens.radiusMd),
        child: InkWell(
          key: key,
          borderRadius: BorderRadius.circular(DshTokens.radiusMd),
          hoverColor: t.interactiveHover,
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.fromLTRB(10, 9, 10, 9),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(DshTokens.radiusMd),
              border: Border.all(
                color: selected ? t.borderL3 : t.borderL2,
                width: DshTokens.hairline,
              ),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
                  size: 16,
                  color: selected ? t.brandPrimary : t.labelTertiary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        label,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: selected ? FontWeight.w500 : FontWeight.w400,
                          color: t.labelPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        description,
                        style: TextStyle(fontSize: 11.5, height: 1.5, color: t.labelTertiary),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 「高级」：默认折叠的两项。
  ///
  /// 折叠而不是藏进另一个页面：它们的状态需要被看见（「中文输入：需要开启 DSH 输入法」
  /// 是一句用户必须读到的提示），而展开的代价只有一次点击。
  Widget _advancedSection(DshTokens t) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Material(
          color: Colors.transparent,
          child: InkWell(
            key: const Key('phone-advanced-toggle'),
            borderRadius: BorderRadius.circular(DshTokens.radiusMd),
            hoverColor: t.interactiveHover,
            onTap: () => setState(() => _advancedOpen = !_advancedOpen),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '高级',
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w500,
                        color: t.labelPrimary,
                      ),
                    ),
                  ),
                  Icon(
                    _advancedOpen ? Icons.expand_less : Icons.expand_more,
                    size: 18,
                    color: t.labelTertiary,
                  ),
                ],
              ),
            ),
          ),
        ),
        if (_advancedOpen) ...[
          _imeRow(t),
          _overlaySwitchRow(t),
          _overlayPermissionRow(t),
        ],
      ],
    );
  }

  /// 「中文输入」：中文/emoji 能不能由模型写进输入框。
  ///
  /// 三种状态分开说，因为用户要做的事完全不同：没装（重装 APK）、没启用
  /// （去系统设置勾一下）、已就绪（什么都不用做）。
  Widget _imeRow(DshTokens t) {
    final String value;
    final Color color;
    if (_status.imeReady) {
      value = '已就绪';
      color = t.stateSuccess;
    } else if (!_status.imeInstalled) {
      value = '当前安装包不含输入法';
      color = t.stateWarn;
    } else {
      value = '需要开启 DSH 输入法';
      color = t.stateWarn;
    }
    return _statusRow(
      t,
      key: const Key('phone-ime-row'),
      label: '中文输入',
      value: value,
      valueColor: color,
      // 没装的时候给「去开启」也没用（那一页里根本没有这一项），所以只给已装未启用。
      action: _status.imeInstalled && !_status.imeEnabled ? '去开启' : null,
      actionKey: const Key('phone-ime-open'),
      onAction: _openImeSettings,
    );
  }

  /// 「操作时显示悬浮条」开关。
  Widget _overlaySwitchRow(DshTokens t) {
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 6),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '操作时显示悬浮条',
                  style: TextStyle(fontSize: 13.5, color: t.labelPrimary),
                ),
                const SizedBox(height: 2),
                Text(
                  '屏幕顶部一条「DSH 正在操作 · 动作」，带一个「停止」按钮（需要悬浮窗权限）',
                  style: TextStyle(fontSize: 11.5, height: 1.5, color: t.labelTertiary),
                ),
              ],
            ),
          ),
          Switch(
            key: const Key('phone-overlay-switch'),
            value: _status.overlay,
            onChanged: _busy ? null : (v) => _write(overlay: v),
          ),
        ],
      ),
    );
  }

  /// 「悬浮窗权限」：开关开着但没有这个权限时，悬浮条画不出来。
  Widget _overlayPermissionRow(DshTokens t) {
    return _statusRow(
      t,
      key: const Key('phone-overlay-permission-row'),
      label: '悬浮窗权限',
      value: _status.overlayPermission ? '已授权' : '未授权',
      valueColor: _status.overlayPermission ? t.stateSuccess : t.stateWarn,
      action: _status.overlayPermission ? null : '去授权',
      actionKey: const Key('phone-overlay-permission-open'),
      onAction: _openOverlaySettings,
    );
  }

  Widget _safetyNote(DshTokens t) {
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: Container(
        key: const Key('phone-safety-note'),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: t.bgLayer3,
          borderRadius: BorderRadius.circular(DshTokens.radiusMd),
          border: Border.all(color: t.borderL2, width: DshTokens.hairline),
        ),
        child: Text(
          '密码、验证码、支付和系统设置始终交还给你自己处理：模型不会代填、代按，'
          '也不会在这些界面截图。银行卡号、身份证号、手机号在读屏结果里会自动打码。\n'
          '受保护应用（系统设置、安装器、支付与银行类）既不会被列进可启动列表，也不会被操作，'
          '当前共 ${_status.protectedCount} 个。',
          style: TextStyle(fontSize: 11.5, height: 1.7, color: t.labelSecondary),
        ),
      ),
    );
  }

  Widget _notice(DshTokens t, {required Key key, required String text}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 18),
      child: Text(text, key: key, style: TextStyle(fontSize: 12.5, height: 1.6, color: t.labelTertiary)),
    );
  }

  Widget _divider(DshTokens t) => Divider(
        height: DshTokens.hairline,
        thickness: DshTokens.hairline,
        color: t.borderL2,
      );
}

/// 「受保护应用 → 添加」的选择器：列出**当前已安装且还不在名单里**的应用，
/// 勾选后点「加入名单」把包名带回给页面。
///
/// 数据走 `phoneApps`（与工具的 phone_apps 同一来源，已经在名单里的应用不会
/// 出现 —— 原生 `PhoneAppLauncher.apps` 会滤掉受保护包，所以这里不用自己去重）。
class _ProtectedAppPicker extends StatefulWidget {
  final PhoneControlClient client;
  final List<PhoneProtectedApp> current;

  const _ProtectedAppPicker({required this.client, required this.current});

  @override
  State<_ProtectedAppPicker> createState() => _ProtectedAppPickerState();
}

class _ProtectedAppPickerState extends State<_ProtectedAppPicker> {
  final Set<String> _picked = <String>{};
  List<Map<String, String>> _apps = const <Map<String, String>>[];
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final map = await widget.client.channel
          .invokeMapMethod<String, dynamic>('phoneApps')
          .timeout(const Duration(seconds: 8));
      if (!mounted) return;
      final raw = map?['apps'];
      final apps = <Map<String, String>>[];
      if (raw is List) {
        for (final entry in raw) {
          if (entry is Map) {
            final pkg = entry['package'];
            final name = entry['name'];
            if (pkg is String && pkg.isNotEmpty) {
              apps.add(<String, String>{
                'package': pkg,
                'name': name is String && name.isNotEmpty ? name : pkg,
              });
            }
          }
        }
      }
      setState(() {
        _apps = apps;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '读不到已安装应用列表：$e';
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = DshTokens.of(context);
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '从已安装应用里添加',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: t.labelPrimary),
            ),
            const SizedBox(height: 4),
            Text(
              '加入后这个应用不会被启动、读取或操作。',
              style: TextStyle(fontSize: 11.5, color: t.labelTertiary),
            ),
            const SizedBox(height: 10),
            if (_loading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Center(child: CircularProgressIndicator(strokeWidth: 1.8)),
              )
            else if (_error != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(_error!, style: TextStyle(fontSize: 12, height: 1.5, color: t.stateError)),
              )
            else if (_apps.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(
                  '没有可添加的应用（已安装应用都在名单里，或系统没有给出应用列表）',
                  style: TextStyle(fontSize: 12, height: 1.5, color: t.labelTertiary),
                ),
              )
            else
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: _apps.length,
                  itemBuilder: (context, i) {
                    final app = _apps[i];
                    final checked = _picked.contains(app['package']);
                    return CheckboxListTile(
                      key: Key('protected-pick-${app['package']}'),
                      value: checked,
                      dense: true,
                      controlAffinity: ListTileControlAffinity.leading,
                      title: Text(app['name'] ?? '', style: TextStyle(fontSize: 13, color: t.labelPrimary)),
                      subtitle: Text(
                        app['package'] ?? '',
                        style: TextStyle(fontSize: 10.5, color: t.labelTertiary),
                      ),
                      onChanged: (v) => setState(() {
                        if (v == true) {
                          _picked.add(app['package'] ?? '');
                        } else {
                          _picked.remove(app['package']);
                        }
                      }),
                    );
                  },
                ),
              ),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('取消'),
                ),
                const SizedBox(width: 8),
                ElevatedButton(
                  key: const Key('protected-pick-confirm'),
                  style: ElevatedButton.styleFrom(elevation: 0),
                  onPressed: _picked.isEmpty
                      ? null
                      : () => Navigator.of(context).pop(_picked.toList(growable: false)),
                  child: Text('加入名单（${_picked.length}）'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
