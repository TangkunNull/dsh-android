// SPDX-License-Identifier: AGPL-3.0-only
/// DeepSeek 账号：RPC 封装 + 浏览器授权状态机。**零 WebView**。
///
/// 三条硬约束决定了这里的形状：
///
///   1. **密码不经过本 App**。`account/startSignIn` 只换回一个授权 URL，用户在
///      系统浏览器里输入账号密码；授权码由账号平台经本机回环
///      `127.0.0.1:7020/oauth/callback` 直接交回运行时。App 全程只发起与轮询。
///   2. **零 WebView**。URL 交给原生 `ai.dsh/host` 的 `openUrl`（`ACTION_VIEW`），
///      页面渲染在用户自己的浏览器里，本进程拿不到任何页面内容。
///   3. **凭证只存本机**。授权结果由运行时写进自己的 credentials 存储（`filesDir`），
///      本文件里没有任何 token 字段 —— Dart 侧能看见的只有 [AccountView]。
///
/// 走的是桥的通用直通（`{t:'rpc', ns, method, args}`，见 `bridge-server.mjs` 的
/// `case 'rpc'`），与设置页读 `settings/describe` 是同一条路，不新开通道。
///
/// 字段名与枚举值全部来自运行时的 typert schema
/// （`impl/node_modules/@deepseek-ai/dsh-api-account-controller/lib/typert.host.js`
/// 的 `account/getState`），不是猜的：
///
/// ```json
/// // getState / startSignIn / cancelSignIn / signOut 的返回值
/// {"status":"signed-out"|"credential-stored",
///  "links":{"usageUrl":"…","topUpUrl":"…"},
///  "attempt":null|{"id":"…",
///                  "phase":"initializing"|"waiting-browser"|"exchanging"|
///                          "committing"|"succeeded"|"cancelled"|"expired"|"failed",
///                  "authorizeUrl":"…",      // optional，waiting-browser 才有
///                  "expiresAt":1700000000000, // optional，epoch 毫秒
///                  "errorCode":"expired"|"no-response"|"network"|"protocol"|"storage"}}
/// ```
///
/// 注意 `status` 的字面值是 `credential-stored` 而不是 `signed-in`：平台把
/// 「本机存着凭证」这件事如实说出来，登录与否由 [AccountView.signedIn] 归一。
library account_client;

import 'dart:async';

import 'app_info.dart' as info;
import 'harness_client.dart';
import 'unix_bridge.dart' show HarnessCommandError;

/// 本机回环回调 origin。
///
/// `127.0.0.1:7020` 是 profile 里 `dsh-host-webserver` 的**固定**端口，
/// `/oauth/callback` 由账号平台注册。改这里等于让浏览器把授权码发到一个没人
/// 监听的端口上 —— 症状是「浏览器显示成功，App 永远等不到」。所以只在这一处
/// 定义，UI 与测试都引用它。
const String kAccountCallbackOrigin = 'http://127.0.0.1:7020';

/// 账号 RPC 命名空间（`AccountController` 构造时写的 `namespace: "account"`）。
const String kAccountNamespace = 'account';

/// 发起方标识：`web` 表示「浏览器里点完回原页面」，`desktop` 是桌面端自有回跳。
/// 移动端只有浏览器可用，固定取 `web`。
const String kAccountLoginSource = 'web';

/// 界面语言的主子标签。`AccountClientMetadata.locale` 只取主子标签决定平台
/// 回包语言，而本 App 的界面只有中文。
const String kAccountLocale = 'zh';

/// 拿不到授权 URL 时给用户的等待提示阈值：超过这个时长还没见到 `authorizeUrl`，
/// 状态行从「正在申请授权地址…」换成「仍在等待…可取消」，让用户知道不是卡死。
/// 3 分钟的硬上限由 [AccountFlowTimings.timeout] 兜底。
const Duration kAccountUrlHintAfter = Duration(seconds: 20);

/// 平台错误码 → 可读原因。**未知码不吞**：原样显示，用户能拿去搜。
const Map<String, String> kAccountErrorReasons = <String, String>{
  'expired': '授权已过期，请重试',
  'no-response': '账号平台没有响应，请重试',
  'network': '网络连不上账号平台，请检查网络后重试',
  'protocol': '账号平台返回了无法识别的响应',
  'storage': '本机保存登录凭证失败',
};

/// RPC 的调用方身份。三个字段都是 typert **必填**（`required` + strict 校验，
/// 缺一个就是 `arguments-invalid`），所以这里不给可空。
class AccountClientMetadata {
  /// App 版本，用于平台侧兼容判断。
  final String version;

  /// 界面语言主子标签。
  final String locale;

  /// 时区偏移秒数（东为正）。必须由设备真实时区算出来：平台按它决定
  /// 「今天」的边界，写死 +8 会让非中国时区的用户看到错日期的流水。
  final int timezoneOffsetSeconds;

  const AccountClientMetadata({
    required this.version,
    required this.timezoneOffsetSeconds,
    this.locale = kAccountLocale,
  });

  /// 设备当前值。每次发 RPC 现算，不缓存：用户改时区之后不该继续报旧偏移。
  factory AccountClientMetadata.device({String version = info.appVersion}) =>
      AccountClientMetadata(
        version: version,
        timezoneOffsetSeconds: DateTime.now().timeZoneOffset.inSeconds,
      );

  Map<String, dynamic> toJson() => <String, dynamic>{
        'version': version,
        'locale': locale,
        'timezoneOffsetSeconds': timezoneOffsetSeconds,
      };

  @override
  String toString() => 'AccountClientMetadata($version, $locale, $timezoneOffsetSeconds)';
}

/// 平台上的两个外链（`getState().links`）。值由运行时按 `origin` 拼好，
/// 这里只做透传 —— 自己拼 `/usage` 会在平台换路由时悄悄 404。
class AccountLinks {
  final String usageUrl;
  final String topUpUrl;

  const AccountLinks({this.usageUrl = '', this.topUpUrl = ''});

  static const AccountLinks empty = AccountLinks();

  factory AccountLinks.fromJson(Object? raw) {
    if (raw is! Map) return empty;
    final usage = raw['usageUrl'];
    final topUp = raw['topUpUrl'];
    return AccountLinks(
      usageUrl: usage is String ? usage : '',
      topUpUrl: topUp is String ? topUp : '',
    );
  }

  @override
  String toString() => 'AccountLinks(usage=$usageUrl, topUp=$topUpUrl)';
}

/// 一次登录尝试。
///
/// `phase` 是平台状态机：`initializing`（正在向平台申请授权地址）→
/// `waiting-browser`（等用户在浏览器里授权，此时 `authorizeUrl` 才有值）→
/// `exchanging` → `committing` → `succeeded`；失败侧是 `cancelled` / `expired`
/// / `failed`。
class SignInAttempt {
  final String id;
  final String phase;

  /// 授权 URL。**`waiting-browser` 之后才有**，见平台
  /// `dsh-deepseek-account-platform/lib/index.js:1042` 的 `update(attempt, {...})`。
  final String? authorizeUrl;

  /// 授权截止时间（epoch 毫秒）。平台可能比本地 3 分钟更早失效，取先到的那个。
  final int? expiresAt;

  /// 失败原因码，与 [kAccountErrorReasons] 的键一致。
  final String? errorCode;

  const SignInAttempt({
    required this.id,
    required this.phase,
    this.authorizeUrl,
    this.expiresAt,
    this.errorCode,
  });

  factory SignInAttempt.fromJson(Map<dynamic, dynamic> raw) {
    String? str(Object? v) => (v is String && v.isNotEmpty) ? v : null;
    final id = str(raw['id']) ?? '';
    final phase = str(raw['phase']) ?? 'initializing';
    final expires = raw['expiresAt'];
    return SignInAttempt(
      id: id,
      phase: phase,
      authorizeUrl: str(raw['authorizeUrl']),
      expiresAt: expires is num ? expires.toInt() : null,
      errorCode: str(raw['errorCode']),
    );
  }

  /// 已经有授权 URL、等用户在浏览器里点完。
  bool get waitingBrowser => phase == 'waiting-browser';

  /// 状态机已停在终态（成功/取消/过期/失败）。
  bool get terminal =>
      phase == 'succeeded' || phase == 'cancelled' || phase == 'expired' || phase == 'failed';

  @override
  String toString() => 'SignInAttempt($id, $phase, url=$authorizeUrl, err=$errorCode)';
}

/// `getState()` 的归一形态。
class AccountView {
  /// 平台原样状态：`signed-out` 或 `credential-stored`。
  final String status;

  /// 进行中的登录尝试；没有就是 null（成功后平台也会清成 null）。
  final SignInAttempt? attempt;

  final AccountLinks links;

  const AccountView({
    required this.status,
    this.attempt,
    this.links = AccountLinks.empty,
  });

  /// 未登录。常量而不是每次现造：调用方拿它当「没有账号」的默认值。
  static const AccountView signedOut =
      AccountView(status: 'signed-out', attempt: null, links: AccountLinks.empty);

  /// 除 `signed-out` 之外都算已登录。不写 `status == 'credential-stored'` 是因为
  /// 平台将来多一个状态（比如 `expired`）时，这里静默变回未登录比编译期没提示更糟；
  /// 反过来「任何非 signed-out 都当已登录」最差也只是多显示一个空余额。
  bool get signedIn => status != 'signed-out';

  factory AccountView.fromJson(Object? raw) {
    if (raw is! Map) return signedOut;
    final status = raw['status'];
    final attempt = raw['attempt'];
    return AccountView(
      status: status is String ? status : 'signed-out',
      attempt: attempt is Map ? SignInAttempt.fromJson(attempt) : null,
      links: AccountLinks.fromJson(raw['links']),
    );
  }

  @override
  String toString() => 'AccountView($status, attempt=$attempt)';
}

/// 展示用的账号资料（`getProfile`）。密码、token、手机号原文都不在这里 ——
/// 平台只回 `id` / `name` / `contact`（已脱敏） / `avatarUrl`。
class AccountProfile {
  final String? id;
  final String? name;
  final String? contact;
  final String? avatarUrl;

  const AccountProfile({this.id, this.name, this.contact, this.avatarUrl});

  /// 头像加载失败或没有 URL 时的占位字符。
  String get initial {
    final n = (name ?? '').trim();
    if (n.isEmpty) return 'D';
    return n.substring(0, 1).toUpperCase();
  }

  factory AccountProfile.fromJson(Object? raw) {
    if (raw is! Map) return const AccountProfile();
    String? str(Object? v) => (v is String && v.isNotEmpty) ? v : null;
    return AccountProfile(
      id: str(raw['id']),
      name: str(raw['name']),
      contact: str(raw['contact']),
      avatarUrl: str(raw['avatarUrl']),
    );
  }

  @override
  String toString() => 'AccountProfile($name, $contact)';
}

/// 一个币种的余额。
class WalletBalance {
  final String currency;
  final String balance;

  const WalletBalance({required this.currency, required this.balance});

  String get symbol => currency == 'USD' ? r'$' : '¥';

  String get label => '$symbol$balance';

  @override
  String toString() => '$currency $balance';
}

/// 钱包余额（`getBalance`）。
///
/// 平台给两组：`value`（充值余额）与 `bonusWallets`（赠金）。**两组分开显示**，
/// 合并成一个数字会让用户以为赠金能直接提现。
class AccountBalance {
  final List<WalletBalance> topUp;
  final List<WalletBalance> bonus;

  /// 读取失败（网络/平台异常）。UI 要显示「暂时读不到」而不是 `¥0.00`。
  final bool failed;

  const AccountBalance({
    this.topUp = const <WalletBalance>[],
    this.bonus = const <WalletBalance>[],
    this.failed = false,
  });

  static const AccountBalance unknown = AccountBalance(failed: true);

  List<WalletBalance> _parse(Object? raw) {
    if (raw is! List) return const <WalletBalance>[];
    final out = <WalletBalance>[];
    for (final item in raw) {
      if (item is! Map) continue;
      final currency = item['currency'];
      final balance = item['balance'];
      if (currency is! String || balance == null) continue;
      out.add(WalletBalance(currency: currency, balance: '$balance'));
    }
    return out;
  }

  factory AccountBalance.fromJson(Object? raw) {
    if (raw is! Map) return unknown;
    if (raw['status'] == 'failed') return unknown;
    final parsed = AccountBalance();
    return AccountBalance(
      topUp: parsed._parse(raw['value']),
      bonus: parsed._parse(raw['bonusWallets']),
    );
  }

  /// 赠金余额文案。空钱包列表 = 该币种余额为 0（平台只在有钱时回条目）。
  String get bonusText => failed ? '暂时读不到' : _text(bonus);

  String get topUpText => failed ? '暂时读不到' : _text(topUp);

  String _text(List<WalletBalance> wallets) {
    if (wallets.isEmpty) return '¥0.00';
    return wallets.map((w) => w.label).join(' / ');
  }
}

/// 账号 RPC 客户端。所有方法失败时抛 [HarnessCommandError]（带平台错误码）。
class AccountClient {
  /// 桥的通用直通。`settings/describe` 走的是同一条路（见 `plugin_api.dart`）。
  final HarnessBridge bridge;

  const AccountClient(this.bridge);

  /// 读本地凭证记录 + 一次 status 计算，实测量级是毫秒；给 15 秒是留给
  /// 桥在后端 boot 期间被挂住的情况（`whenGateway`）。
  static const Duration readTimeout = Duration(seconds: 15);

  /// 会出网的三个调用（auth_init / profile / balance），给足预算。
  static const Duration networkTimeout = Duration(seconds: 30);

  Future<Object?> _call(
    String method, [
    Map<String, dynamic> args = const <String, dynamic>{},
    Duration timeout = readTimeout,
  ]) async {
    final frame = await bridge.request(
      <String, dynamic>{
        't': 'rpc',
        'ns': kAccountNamespace,
        'method': method,
        'args': args,
      },
      timeout: timeout,
    );
    return frame['v'];
  }

  /// 当前账号状态。args 必须是空对象：`getState()` 无形参，多塞一个字段会被
  /// typert 判成 `arguments-invalid`。
  Future<AccountView> getState() async =>
      AccountView.fromJson(await _call('getState'));

  /// 发起登录。返回新尝试（或已经在跑的那个）。
  Future<AccountView> startSignIn({AccountClientMetadata? client}) async {
    final metadata = client ?? AccountClientMetadata.device();
    return AccountView.fromJson(await _call(
      'startSignIn',
      <String, dynamic>{
        'client': metadata.toJson(),
        'callbackOrigin': kAccountCallbackOrigin,
        'loginSource': kAccountLoginSource,
      },
      networkTimeout,
    ));
  }

  /// 取消一次登录尝试。`attemptId` 是 `attempt.id`（不是任意字符串）。
  Future<AccountView> cancelSignIn(String attemptId) async =>
      AccountView.fromJson(await _call(
        'cancelSignIn',
        <String, dynamic>{'attemptId': attemptId},
      ));

  /// 退出登录。运行时删本机凭证并在后台调平台撤销 —— **不删 API Key**。
  Future<AccountView> signOut({AccountClientMetadata? client}) async {
    final metadata = client ?? AccountClientMetadata.device();
    return AccountView.fromJson(await _call(
      'signOut',
      <String, dynamic>{'client': metadata.toJson()},
      networkTimeout,
    ));
  }

  /// 展示用资料。未登录或凭证刚变过时平台回 null。
  Future<AccountProfile?> getProfile({AccountClientMetadata? client}) async {
    final metadata = client ?? AccountClientMetadata.device();
    final raw = await _call(
      'getProfile',
      <String, dynamic>{'client': metadata.toJson()},
      networkTimeout,
    );
    if (raw is! Map) return null;
    if (raw['status'] == 'failed') return null;
    final value = raw['value'];
    return value is Map ? AccountProfile.fromJson(value) : null;
  }

  /// 钱包余额。未登录或凭证刚变过时平台回 null。
  Future<AccountBalance?> getBalance({AccountClientMetadata? client}) async {
    final metadata = client ?? AccountClientMetadata.device();
    final raw = await _call(
      'getBalance',
      <String, dynamic>{'client': metadata.toJson()},
      networkTimeout,
    );
    if (raw is! Map) return null;
    return AccountBalance.fromJson(raw);
  }
}

/// 登录流程的阶段。UI 只认这个（不认平台 phase）：`waitingUrl` 与
/// `waitingBrowser` 是两个不同的等待，用户需要知道「浏览器该弹出来了」。
enum AccountFlowPhase {
  /// 没有进行中的登录。
  idle,

  /// 刚发完 `startSignIn`，还没拿到第一个状态。
  starting,

  /// 平台在 `initializing`：授权地址还没生成出来。
  waitingUrl,

  /// 授权地址已拿到并在浏览器打开，等用户在浏览器里点完。
  waitingBrowser,

  /// 已登录。
  signedIn,

  /// 用户主动取消。
  cancelled,

  /// 等太久（本地上限或平台 `expiresAt`）。
  timeout,

  /// 失败（平台错误码 / 网络 / 桥拒绝）。
  failed,
}

/// 状态机对外的一帧快照。
class AccountFlowState {
  final AccountFlowPhase phase;

  /// 进度或失败原因，直接给用户看的中文。
  final String? message;

  /// 平台错误码（可读原因之外的原始码，用于排查）。
  final String? errorCode;

  /// 授权 URL（拿到之后才有值）。
  final String? authorizeUrl;

  const AccountFlowState({
    required this.phase,
    this.message,
    this.errorCode,
    this.authorizeUrl,
  });

  /// 全零态：没有登录在跑。
  static const AccountFlowState idle = AccountFlowState(phase: AccountFlowPhase.idle);

  /// 正在等（按钮该转圈）。
  bool get active =>
      phase == AccountFlowPhase.starting ||
      phase == AccountFlowPhase.waitingUrl ||
      phase == AccountFlowPhase.waitingBrowser;

  /// 结束于一个用户需要看见的原因（取消 / 超时 / 失败）。
  bool get settledBad =>
      phase == AccountFlowPhase.cancelled ||
      phase == AccountFlowPhase.timeout ||
      phase == AccountFlowPhase.failed;

  @override
  String toString() => 'AccountFlowState($phase, $message)';
}

/// 登录的节奏。生产值写在这里，测试注入短值 —— 3 分钟的超时不可能靠真的等。
class AccountFlowTimings {
  /// 轮询 `getState` 的间隔。
  final Duration pollInterval;

  /// 登录总时长上限。到点按 [AccountFlowPhase.timeout] 收尾。
  final Duration timeout;

  /// 超过这个时长还看不到 `authorizeUrl`，状态行换成「仍在等待…」。
  final Duration urlHintAfter;

  const AccountFlowTimings({
    this.pollInterval = const Duration(seconds: 1),
    this.timeout = const Duration(minutes: 3),
    this.urlHintAfter = kAccountUrlHintAfter,
  });

  /// 轮询次数上限。
  ///
  /// 用**间隔 × 次数**而不是挂钟时间：间隔是假的时钟（widget 测试）时挂钟不走，
  /// 靠 `DateTime.now()` 判超时在那条路径上永远不会触发，测试也就永远绿。
  int get maxPolls {
    final step = pollInterval.inMilliseconds;
    if (step <= 0) return 1;
    final total = timeout.inMilliseconds;
    final n = total ~/ step;
    return n < 1 ? 1 : n;
  }

  static const AccountFlowTimings production = AccountFlowTimings();
}

/// 浏览器打开失败。带上可读原因，UI 直接显示。
class AccountOpenUrlException implements Exception {
  final String message;

  const AccountOpenUrlException(this.message);

  @override
  String toString() => message;
}

/// 一次「尝试已到终态」的结论：可读原因 + 平台原始错误码。
///
/// 用具名类而不是记录/元组：本仓库的 Dart 下限是 2.17，记录类型要 3.0。
class _FailedAttempt {
  final String reason;
  final String? code;

  const _FailedAttempt(this.reason, [this.code]);
}

/// 浏览器授权状态机：`startSignIn` → 轮询 `getState` → 打开 `authorizeUrl` →
/// 等到 `credential-stored`。
///
/// 为什么轮询而不是 `account/watch`：桥的 `rpc` 直通只认一次性回复
/// （`bridge-server.mjs` 的 `case 'rpc'` 收到 `r.ok` 就 `send` 一帧收工），
/// 流式 RPC 没有对应的帧类型。要在 Dart 侧接流就得给桥加一种新帧 —— 那是
/// 协议改动，而 1 秒一次的本地 RPC 代价可以忽略（读的是本机凭证文件）。
///
/// 这个类不碰 Flutter：`onChanged` 回调驱动 UI，`openUrl` 由调用方注入
/// （生产是原生 `ACTION_VIEW`，测试是记录调用）。
class AccountSignInFlow {
  AccountSignInFlow({
    required this.client,
    required this.openUrl,
    required this.onChanged,
    this.timings = AccountFlowTimings.production,
    this.clientMetadata,
  });

  final AccountClient client;

  /// 用系统浏览器打开授权页。抛 [AccountOpenUrlException] 表示打不开。
  final Future<void> Function(String url) openUrl;

  /// 每次状态变化都会收到一帧（包括 `idle` 以外的终态）。
  final void Function(AccountFlowState state) onChanged;

  final AccountFlowTimings timings;

  /// 调用方身份。null = 用设备当前值（生产路径）。
  final AccountClientMetadata? clientMetadata;

  AccountFlowState _state = AccountFlowState.idle;

  AccountFlowState get state => _state;

  String? _attemptId;
  String? _openedUrl;
  bool _stopped = true;
  bool _disposed = false;
  Timer? _timer;
  void Function()? _wake;

  /// 是否有一轮登录在跑。
  bool get running => !_stopped;

  /// 发起登录。重复调用是**空操作**（一轮没结束不会再开一轮：平台侧本来就
  /// 只保留一个 attempt，开两轮只会让两边的轮询互相覆盖状态）。
  Future<void> start() async {
    if (_disposed || !_stopped) return;
    _stopped = false;
    _attemptId = null;
    _openedUrl = null;
    _emit(const AccountFlowState(
      phase: AccountFlowPhase.starting,
      message: '正在申请授权地址…',
    ));

    AccountView view;
    try {
      view = await client.startSignIn(client: clientMetadata);
    } catch (error) {
      _finish(AccountFlowPhase.failed, _reasonOf(error));
      return;
    }
    if (_disposed || _stopped) return;
    _attemptId = view.attempt?.id;
    if (view.signedIn) {
      _finish(AccountFlowPhase.signedIn, '已登录');
      return;
    }

    var polls = 0;
    var consecutiveErrors = 0;
    while (true) {
      if (_disposed || _stopped) return;

      final attempt = view.attempt;
      if (attempt != null && attempt.id.isNotEmpty) _attemptId = attempt.id;

      // 1) 平台自己给出的终态。
      final failure = _failureOf(attempt);
      if (failure != null) {
        await _cleanup(attempt?.id);
        _finish(AccountFlowPhase.failed, failure.reason, errorCode: failure.code);
        return;
      }
      if (attempt?.phase == 'expired') {
        await _cleanup(attempt?.id);
        _finish(AccountFlowPhase.timeout, '登录超时，请重试');
        return;
      }

      // 2) 拿到授权 URL 就交给系统浏览器（只开一次，同一条 URL 不重复弹）。
      await _syncUrl(attempt, polls);
      if (_disposed || _stopped) return;

      // 3) 本地/平台两侧的截止时间。
      polls++;
      final expiredByPlatform =
          attempt?.expiresAt != null && DateTime.now().millisecondsSinceEpoch >= attempt!.expiresAt!;
      if (expiredByPlatform || polls >= timings.maxPolls) {
        await _cleanup(attempt?.id);
        _finish(AccountFlowPhase.timeout, '登录超时，请重试');
        return;
      }

      await _sleep(timings.pollInterval);
      if (_disposed || _stopped) return;

      try {
        view = await client.getState();
        consecutiveErrors = 0;
      } catch (error) {
        // 单次读失败不结束登录：后端可能正在重启。连续失败三次才认。
        consecutiveErrors++;
        if (consecutiveErrors >= 3) {
          await _cleanup(attempt?.id);
          _finish(AccountFlowPhase.failed, _reasonOf(error));
          return;
        }
        continue;
      }
      if (_disposed || _stopped) return;
      if (view.signedIn) {
        _finish(AccountFlowPhase.signedIn, '已登录');
        return;
      }
    }
  }

  /// 用户点「取消」。先给 UI 一个确定结果，再去后端收尾 —— 反过来的话，
  /// 后端慢一步就会让按钮转圈到用户以为没点中。
  Future<void> cancel() async {
    final wasRunning = !_stopped;
    _stopped = true;
    _timer?.cancel();
    _wake?.call();
    if (!wasRunning) return;
    _finish(AccountFlowPhase.cancelled, '登录已取消');
    await _cleanup(_attemptId);
  }

  /// 停掉定时器并让等待中的循环立刻退出。widget 销毁时必须调，否则测试里会
  /// 报「Timer is still pending」。
  void dispose() {
    _disposed = true;
    _stopped = true;
    _timer?.cancel();
    _timer = null;
    _wake?.call();
    _wake = null;
  }

  // ── 内部 ────────────────────────────────────────────────────────────

  /// 平台终态 → 可读原因。返回 null 表示还没到终态。
  _FailedAttempt? _failureOf(SignInAttempt? attempt) {
    if (attempt == null) return null;
    if (attempt.phase == 'cancelled') return const _FailedAttempt('登录已取消');
    if (attempt.phase != 'failed') return null;
    final code = attempt.errorCode;
    if (code == null) return const _FailedAttempt('登录失败，请重试');
    return _FailedAttempt(kAccountErrorReasons[code] ?? '登录失败：$code', code);
  }

  /// 把授权 URL 交给浏览器，并把状态行切到「等你在浏览器里点完」。
  Future<void> _syncUrl(SignInAttempt? attempt, int polls) async {
    final url = attempt?.authorizeUrl;
    if (url == null || url.isEmpty) {
      // 平台在 `initializing`（外网受限时可能一直停在这里），此时用户看到的
      // 不能只是「转圈」：超时提示之后补一句「还在等」，让用户决定是继续等
      // 还是取消。
      final waited = Duration(milliseconds: timings.pollInterval.inMilliseconds * polls);
      _emit(AccountFlowState(
        phase: AccountFlowPhase.waitingUrl,
        message: waited >= timings.urlHintAfter
            ? '还在等待授权地址（网络慢时可以取消后重试）'
            : '正在申请授权地址…',
      ));
      return;
    }
    if (url == _openedUrl) {
      _emit(const AccountFlowState(
        phase: AccountFlowPhase.waitingBrowser,
        message: '已在浏览器中打开授权页，完成后回到这里',
      ));
      return;
    }
    // 先记下 URL 再打开：打开失败时不应该下一秒又弹一次同样的意图。
    _openedUrl = url;
    _emit(AccountFlowState(
      phase: AccountFlowPhase.waitingBrowser,
      message: '正在打开浏览器…',
      authorizeUrl: url,
    ));
    try {
      await openUrl(url);
      if (_disposed || _stopped) return;
      _emit(AccountFlowState(
        phase: AccountFlowPhase.waitingBrowser,
        message: '已在浏览器中打开授权页，完成后回到这里',
        authorizeUrl: url,
      ));
    } on AccountOpenUrlException catch (error) {
      // 打不开浏览器 = 这一轮登录不可能完成。继续轮询只会让用户对着转圈等满
      // 3 分钟，所以直接收尾：给原因、释放 attempt、按钮恢复可点。
      await _cleanup(attempt?.id);
      _finish(AccountFlowPhase.failed, '浏览器没打开：${error.message}');
    } catch (error) {
      await _cleanup(attempt?.id);
      _finish(AccountFlowPhase.failed, '浏览器没打开：$error');
    }
  }

  /// 收尾：让平台把 attempt 释放掉。失败**不改**已经给用户的结果 —— 用户
  /// 看到的是「已取消/超时」，后端收尾失败只写日志，不再弹第二个错误。
  Future<void> _cleanup(String? attemptId) async {
    if (attemptId == null || attemptId.isEmpty) return;
    try {
      await client.cancelSignIn(attemptId);
    } catch (_) {
      // 平台可能已经把 attempt 自己结束了（expired / 已 commit）。
    }
  }

  void _finish(AccountFlowPhase phase, String message, {String? errorCode, String? authorizeUrl}) {
    _stopped = true;
    _timer?.cancel();
    // 叫醒可能正在 sleep 的循环：否则 `start()` 的 future 永远不结束（虽然
    // 调用方是 unawaited，留一个挂着的 async 帧没有意义）。
    _wake?.call();
    _emit(AccountFlowState(
      phase: phase,
      message: message,
      errorCode: errorCode,
      authorizeUrl: authorizeUrl,
    ));
  }

  void _emit(AccountFlowState next) {
    _state = next;
    if (_disposed) return;
    onChanged(next);
  }

  String _reasonOf(Object error) {
    if (error is AccountOpenUrlException) return error.message;
    if (error is HarnessCommandError) {
      final known = kAccountErrorReasons[error.code];
      if (known != null) return known;
      return '登录失败：${error.code}';
    }
    if (error is TimeoutException) return '运行时没有响应，请稍后重试';
    return '登录失败：$error';
  }

  /// 可被 [cancel] / [dispose] 立刻叫醒的等待。
  Future<void> _sleep(Duration duration) {
    final completer = Completer<void>();
    void wake() {
      if (!completer.isCompleted) completer.complete();
    }

    _wake = wake;
    _timer = Timer(duration, wake);
    return completer.future;
  }
}
