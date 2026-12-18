package ai.dsh.app

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Color
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.View
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.net.URI

/**
 * 「网页视图」插件的原生承载：一块系统 WebView，包在 Flutter 的 PlatformView 里。
 *
 * ## 为什么在这里，而不是在 harness 模块
 *
 * 同 [VirtualScreenPlatformView]：`io.flutter.plugin.platform.*` 来自 Flutter 的
 * embedding，只有 app 模块有。harness 是纯 Android library（探针也能单独编），
 * 不能反向依赖 Flutter。
 *
 * ## 零 WebView 仍然是默认
 *
 * 这个类**只有**在 Flutter 侧真的构建 `AndroidView(viewType: 'ai.dsh/webview')`
 * 时才会被实例化 —— 而那种构建只会发生在 IR 里出现 `t:'webview'` 节点的时候，
 * 也就是 `@dsh-android/webview` 插件被打开、并且某个插件的 `<iframe src>` 指向
 * 一个 http(s) 地址的时候（见 `src/ir.mjs` 的 iframe 分支）。核心界面、会话列表、
 * 设置页、聊天正文都不经过这里，一条 WebView 都不会创建。
 *
 * ## 安全边界（这一版只做「显示 + 用户交互」）
 *
 * | 项 | 值 | 为什么 |
 * |---|---|---|
 * | 允许的 scheme | 只 `http` / `https` | `file://` 能读应用私有目录（含凭据）、`content://` 能借系统 provider 读别人的数据、`javascript:` 直接执行脚本 |
 * | `javaScriptEnabled` | true | 现代网页没有 JS 就是一张白纸；关掉等于把「能显示网页」变成「能显示 1998 年的网页」 |
 * | `domStorageEnabled` | true | localStorage/sessionStorage 是登录态与主题偏好的常见载体 |
 * | `mixedContentMode` | NEVER_ALLOW | https 页面不许混入 http 子资源（否则等于把 https 降级成 http） |
 * | `allowFileAccess` / `allowContentAccess` | false | 同上两条越权通路，从根上关掉 |
 * | `setSafeBrowsingEnabled` | true（API 26+） | 命中已知恶意站点时由系统拦一层 |
 * | `addJavascriptInterface` | **不注册** | 不给网页任何触达 App 的通道：没有桥，就没有「网页调 App 的方法」这条路 |
 * | 页面内容回传 | **不做** | 不回读 DOM、不截图、不把网页内容喂给模型（浏览器自动化是下一轮的事） |
 *
 * scheme 校验在**三处**都做（`src/ir.mjs` 序列化、Dart 渲染器、这里），是刻意
 * 冗余：IR 可能来自别处（构建期快照、插件自己的产物），而 WebView 的配置只该
 * 信自己。
 *
 * ## 返回键
 *
 * 返回键先到 Activity（`MainActivity.onBackPressed`），由 [DshWebViewRegistry]
 * 找到"最近创建且自己还有历史"的那一块，再问它该怎么办（[requestPluginBack]）。
 *
 * 这一问的答案有三种：插件接住了（它自己退，随后 IR 驱动这块 WebView 走
 * [goBack] 那一格）、该退回原生 [goBack]、或者这块视图根本退不动（把按键交回
 * Flutter 关面板）。为什么不直接 `webView.goBack()`：历史在插件那一侧才是对的，
 * 原生替它退一步会把插件的 `entries` 写歪 —— 全链路说明见 [DshWebViewRegistry]。
 *
 * 本文档只保留结论：[canGoBack] 仍然是"这块 WebView 有没有历史"的唯一判据
 * （登记表靠它挑视图），而**退一步**通常由插件驱动。
 *
 * ## 导航回传（0.1.41）
 *
 * 页面里的跳转（点链接、`pushState`、表单提交）只发生在这块 WebView 里。
 * 插件（`sidebar-browser`）不知道、也读不到 —— 它的 iframe 是跨域的，读 `src`
 * 只知道"我请求的那个地址"。所以三条回调都要报上去：
 *
 * | 回调 | 时机 | phase |
 * |---|---|---|
 * | `onPageStarted` | 新文档开始加载 | `started` |
 * | `onPageFinished` | 文档加载完成（插件的 `load` 对应这一条） | `finished` |
 * | `doUpdateVisitedHistory` | 历史变了（含 SPA 的 pushState） | `history` |
 *
 * ## 为什么是一块 WebView 一条 MethodChannel
 *
 * 同一屏可以有几块网页视图（两个面板），事件必须能分清是哪一块。通道名带上
 * platform view id（`ai.dsh/webview/<viewId>`）就是最直接的分法，Dart 侧在
 * `onPlatformViewCreated` 里拿到同一个 id，两边天然对齐。
 *
 * 回程（Dart → 这里）只有一条：`navigate`。插件改地址（手输 / 后退 / 前进）时
 * 它重建 iframe 并给出新 `src`，Dart 侧比对后调这里 —— **不重建 WebView**
 * （重建 = 页面重载 + 登录态丢失）。
 *
 * ## 失败态
 *
 * 加载失败（DNS 不通、证书错、404 以上由服务器决定的不算）、主文档 `onReceivedError`、
 * 以及渲染进程被杀（`onRenderProcessGone`）都落到同一块错误页：可读原因 +
 * 「重试」。白屏是最糟的失败态 —— 用户分不清是「还在加载」还是「已经死了」。
 */
@SuppressLint("SetJavaScriptEnabled")   // 这一行是刻意的：见类注释里的表格
class DshWebViewPlatformView(
    context: Context,
    args: Map<*, *>?,
    messenger: BinaryMessenger? = null,
    platformViewId: Int = 0,
) : PlatformView {

    private val root: FrameLayout = FrameLayout(context)
    private val progress: ProgressBar
    private val errorBox: LinearLayout
    private val errorTitle: TextView
    private val errorDetail: TextView
    private val main = Handler(Looper.getMainLooper())

    /** 当前地址。错误页的「重试」用它，也用来判断 scheme（初始化时再校验一次）。 */
    private var url: String = ""

    /** WebView 实例。**只有**在 scheme 通过校验之后才创建（见下面的 init）。 */
    private var webView: WebView? = null

    /** 上一次 `onReceivedError` 的原因。错误页与诊断都用它。 */
    private var lastError: String? = null

    /** 回传通道。null = 没有 messenger（单测 / 非 Flutter 宿主），不影响加载。 */
    private var channel: MethodChannel? = null

    /** 上一次报给 Dart 的地址，用来去重（同一个地址不必连报三次）。 */
    private var reportedUrl: String? = null

    init {
        channel = messenger?.let { m ->
            MethodChannel(m, CHANNEL_PREFIX + platformViewId).also { ch ->
                ch.setMethodCallHandler { call, result ->
                    when (call.method) {
                        // 插件改了地址（手输 / 后退 / 前进）：Dart 只负责把"要去的
                        // 地址"送下来，怎么去由这里决定 —— 见 observeNavigate。
                        "navigate" -> {
                            val next = (call.argument<String>("url") ?: "").trim()
                            if (next.isEmpty()) {
                                result.error("webview-bad-url", "navigate 需要一个非空 url", null)
                            } else {
                                navigate(next)
                                result.success(true)
                            }
                        }
                        "goBack" -> result.success(goBack())
                        "goForward" -> result.success(goForward())
                        "reload" -> {
                            reload()
                            result.success(true)
                        }
                        else -> result.notImplemented()
                    }
                }
            }
        }
        progress = ProgressBar(context, null, android.R.attr.progressBarStyleHorizontal).apply {
            max = 100
            visibility = View.GONE
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                (3 * context.resources.displayMetrics.density).toInt(),
            )
        }
        errorTitle = TextView(context).apply {
            textSize = 14f
            setTextColor(Color.parseColor("#B4232A"))
        }
        errorDetail = TextView(context).apply {
            textSize = 12f
            setPadding(0, (6 * context.resources.displayMetrics.density).toInt(), 0, 0)
        }
        errorBox = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            visibility = View.GONE
            setPadding(24, 24, 24, 24)
            addView(errorTitle)
            addView(errorDetail)
        }
        root.addView(errorBox, FrameLayout.LayoutParams(
            FrameLayout.LayoutParams.MATCH_PARENT,
            FrameLayout.LayoutParams.MATCH_PARENT,
        ))
        root.addView(progress)

        url = (args?.get("url") as? String)?.trim().orEmpty()
        // `init {}` 里不许 `return`（Kotlin 的硬规则），所以地址校验单独一个方法：
        // 早退是这段逻辑最自然的写法，塞进 init 只能写成一串嵌套 if。
        bootstrap(context, (args?.get("title") as? String)?.trim().orEmpty())
    }

    /** 地址校验 → 通过才创建 WebView。任何一步不通过都落到可读错误页。 */
    private fun bootstrap(context: Context, title: String) {
        if (url.isEmpty()) {
            showError("没有网页地址", "这个网页视图节点没有带 url（插件没给，或序列化时丢了）")
            return
        }
        val scheme = schemeOf(url)
        if (scheme != "http" && scheme != "https") {
            // 不该发生（序列化与 Dart 渲染器都挡过），但仍然要有一个明确结论：
            // 静默加载失败的表现和"网页打不开"完全一样，查不出来。
            showError(
                "不支持的地址类型",
                "只允许 http/https，这个地址是 ${scheme ?: "无法解析"}://" +
                    if (title.isEmpty()) "" else "（$title）",
            )
            return
        }
        createWebView(context)
    }

    // ── WebView 的创建与配置 ────────────────────────────────────────────────

    private fun createWebView(context: Context) {
        val view = try {
            WebView(context)
        } catch (e: Throwable) {
            // 系统 WebView 被停用/卸载（企业策略、精简 ROM、用户手动 disable）时
            // 构造直接抛。这里必须给一句人话，而不是让 Flutter 那边抛成红屏。
            showError("系统 WebView 不可用", "这台设备上没有可用的系统 WebView（被停用或未安装）：${e.message ?: e.javaClass.simpleName}")
            return
        }
        view.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            // https 页面里混 http 子资源等于把 https 降级掉，直接禁。
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
                mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
            }
            // 私有目录与 ContentProvider 两条越权通路：从根上关掉。
            allowFileAccess = false
            allowContentAccess = false
            // file:// 的跨域读（API 16+）：即使 allowFileAccess=false，也显式关掉，
            // 免得将来某次系统升级改了默认值。
            allowFileAccessFromFileURLs = false
            allowUniversalAccessFromFileURLs = false
            // 点击链接不该把用户甩出应用：新的 target=_blank 交给同一个 WebView。
            setSupportMultipleWindows(false)
            // 已知恶意站点拦一层。API 26 起才有这个 API（minSdk 28，所以恒真，
            // 但保留版本判断是为了探针模块单独编译时也能过）。
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                safeBrowsingEnabled = true
            }
            // 不注册任何 addJavascriptInterface：没有桥 = 网页无法触达 App。
            // `WebView.setWebContentsDebuggingEnabled` 也不开（发布包默认关）。
        }
        view.setBackgroundColor(Color.TRANSPARENT)
        view.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(v: WebView, request: WebResourceRequest): Boolean {
                // 页面内的跳转同样要过 scheme 白名单：网页可以跳到 intent://、
                // tel://、market:// —— 那些会把用户甩进别的应用，甚至触发安装。
                val next = request.url?.toString().orEmpty()
                val scheme = schemeOf(next)
                if (scheme == "http" || scheme == "https") return false
                showError("这个链接被拦住了", "只允许 http/https 链接，目标地址是 ${scheme ?: next}://")
                return true
            }

            override fun onPageStarted(v: WebView, startedUrl: String?, favicon: android.graphics.Bitmap?) {
                super.onPageStarted(v, startedUrl, favicon)
                lastError = null
                hideError()
                progress.visibility = View.VISIBLE
                reportNav(v, startedUrl, "started")
            }

            override fun onPageFinished(v: WebView, finishedUrl: String?) {
                super.onPageFinished(v, finishedUrl)
                progress.visibility = View.GONE
                // 页面自己的标题优先于插件给的占位标题（`frameTitle`），但**只**
                // 用来做无障碍描述，不做别的。
                v.title?.trim()?.takeIf { it.isNotEmpty() }?.let { v.contentDescription = it }
                // 插件的 `load`（`IframePresentation` 的监听）对应这一条：
                // "文档就位"是 finished，不是 started。
                reportNav(v, finishedUrl, "finished")
            }

            override fun doUpdateVisitedHistory(v: WebView, url: String?, isReload: Boolean) {
                super.doUpdateVisitedHistory(v, url, isReload)
                // SPA 的 pushState 不走 onPageFinished —— 少了这一条，单页应用的
                // 页内跳转在地址栏里永远不会出现。
                if (isReload) return
                reportNav(v, url, "history")
            }

            override fun onReceivedError(
                v: WebView,
                request: WebResourceRequest,
                error: WebResourceError,
            ) {
                super.onReceivedError(v, request, error)
                // 只有主文档失败才算"这个网页打不开"：一张图挂了不该把整页换成错误页。
                if (!request.isForMainFrame) return
                val reason = error.description?.toString()?.trim().orEmpty()
                lastError = if (reason.isEmpty()) "错误码 ${error.errorCode}" else reason
                showError("网页打不开", "$lastError\n$url")
            }

            override fun onRenderProcessGone(v: WebView, detail: RenderProcessGoneDetail): Boolean {
                // 渲染进程被系统回收（内存压力、或页面崩了）。返回 true = 我们处理了，
                // 不再让整个进程跟着挂。把 WebView 拆掉、显示错误页、按钮可重试。
                Log.w(TAG, "render process gone, didCrash=${detail.didCrash()}")
                detachWebView()
                showError("网页渲染进程被回收", "页面内容占用的内存被系统回收了（常见于页面过大或后台过久）。点「重试」重新加载。")
                return true
            }
        }
        webView = view
        root.addView(view, 0, FrameLayout.LayoutParams(
            FrameLayout.LayoutParams.MATCH_PARENT,
            FrameLayout.LayoutParams.MATCH_PARENT,
        ))
        // 返回键要用到"这块 WebView 有没有历史"，所以活着的时候登记一次。
        DshWebViewRegistry.register(this)
        view.loadUrl(url)
    }

    // ── 导航回传 ───────────────────────────────────────────────────────────

    /**
     * 把一次导航观察报给 Dart。
     *
     * 载荷字段与 JS 侧 `syntheticEvent` 对齐：`{url, canGoBack, canGoForward,
     * title, phase}`。`canGoBack/canGoForward` 是**这块 WebView 自己的**历史
     * 状态 —— 插件不读它（读自己的 `BrowserNavigation`），宿主带上去是为了诊断
     * 与将来对齐，别把它当成"插件据此启停按钮"的依据。
     *
     * 同一个地址的重复上报（`started` 之后紧跟 `history`，两者 url 相同但 phase
     * 不同）**不合并**：phase 不同的事件在插件侧语义不同（finished 才是"就位"）。
     * 去重只挡完全相同的 (url, phase)。
     */
    private fun reportNav(view: WebView, url: String?, phase: String) {
        val ch = channel ?: return
        val target = url?.trim().orEmpty().ifEmpty { view.url.orEmpty() }
        if (target.isEmpty()) return
        val key = "$phase|$target"
        if (key == reportedUrl && phase != "finished") return
        reportedUrl = key
        val payload = linkedMapOf<String, Any>(
            "url" to target,
            "canGoBack" to view.canGoBack(),
            "canGoForward" to view.canGoForward(),
            "phase" to phase,
        )
        view.title?.trim()?.takeIf { it.isNotEmpty() }?.let { payload["title"] = it }
        try {
            ch.invokeMethod("nav", payload, null)
        } catch (e: Throwable) {
            // 引擎已拆（Dart 侧走了 / 正在 dispose）：上报失败不该影响页面本身。
            Log.w(TAG, "report nav failed: ${e.message}")
        }
    }

    /**
     * 让这块 WebView 去 `target`。
     *
     * 三种情况，顺序是硬的：
     *   1. 上一条历史正好是 `target` → `goBack()`（插件点"后退"走这条：
     *      **真的回退**，不是再加载一次，否则 WebView 的历史会越长越长，
     *      与插件自己的 `entries/index` 越走越远）；
     *   2. 下一条历史正好是 `target` → `goForward()`；
     *   3. 其余 → `loadUrl`（手输地址、首次加载）。
     *
     * 判据用 `copyBackForwardList()` 的相邻项而不是"猜"，因为插件给出的地址与
     * 它自己的历史一一对应，两边本来就应该重合。
     */
    private fun navigate(target: String) {
        val view = webView
        if (view == null) {
            // 还没有 WebView（构造失败 / 渲染进程刚挂）：记下地址，等 reload 重建。
            url = target
            reload()
            return
        }
        val scheme = schemeOf(target)
        if (scheme != "http" && scheme != "https") {
            showError("这个链接被拦住了", "只允许 http/https 链接，目标地址是 ${scheme ?: target}://")
            return
        }
        val list = view.copyBackForwardList()
        val index = list.currentIndex
        val prev = if (index > 0) list.getItemAtIndex(index - 1)?.url else null
        val next = if (index >= 0 && index < list.size - 1) list.getItemAtIndex(index + 1)?.url else null
        when (target) {
            prev -> {
                if (view.canGoBack()) view.goBack()
                return
            }
            next -> {
                if (view.canGoForward()) view.goForward()
                return
            }
        }
        if (target == view.url) {
            // 同一个地址 = 刷新语义（插件把"重载"也表达成一次 load）。
            view.reload()
            return
        }
        url = target
        view.loadUrl(target)
    }

    /** 前进。与 [goBack] 对称，`DshWebViewRegistry` 的返回键只用到后退。 */
    fun goForward(): Boolean {
        val view = webView ?: return false
        if (!view.canGoForward()) return false
        view.goForward()
        return true
    }

    // ── 错误态 / 进度 ───────────────────────────────────────────────────────

    private fun showError(title: String, detail: String) {
        errorTitle.text = title
        errorDetail.text = detail
        errorBox.visibility = View.VISIBLE
        progress.visibility = View.GONE
        // 错误页要能点「重试」：WebView 可能根本不存在（构造就失败）。
        errorBox.setOnClickListener { reload() }
    }

    private fun hideError() {
        errorBox.visibility = View.GONE
    }

    /** 重试：有 WebView 就重新加载，没有就重建（比如系统组件刚被启用）。 */
    fun reload() {
        val view = webView
        if (view != null) {
            hideError()
            view.loadUrl(url)
            return
        }
        main.post { createWebView(root.context) }
    }

    // ── 返回键 / 生命周期 ───────────────────────────────────────────────────

    /**
     * 有一次「交给插件后退」还没等到回包。
     *
     * 连按两下返回时用它吞掉第二发：第一发还在插件那里跑（改历史 → 重建 iframe
     * → IR → navigate），这时再发一发会在同一个旧 index 上算两次 `back()`。
     * 正确行为当然是"退两步"，但那需要一个队列；在排队做好之前，吞掉比乱退安全。
     */
    internal var backPending: Boolean = false
        private set

    /**
     * 连按判断用的序号：watchdog 只清自己那一发。
     *
     * 没有这个的话，第 N 发的定时器会把第 N+1 发的 `backPending` 清掉。
     */
    private var backSeq: Int = 0

    /**
     * 把这次返回交给插件（0.1.42）。
     *
     * 通过这块视图自己的通道发 `back` 给 Dart：`ai.dsh/webview/<platformViewId>`。
     * 回包不是布尔而是**分派**：`{handled, fallback: 'native'|'flutter', reason}`。
     * 那两档的区别是"谁该退一步"：
     *
     * | fallback | 什么时候 | 这里做什么 |
     * |---|---|---|
     * | `native` | 没有插件控制器（别家插件自己建的 iframe）、通道报错、Dart 还没接上桥 | [goBack]（本功能之前的行为） |
     * | `flutter` | 插件明确说"我在第一页" | 什么都不动，把按键交回 Flutter 关面板 |
     *
     * `handled = true` 时**什么都不做**：插件已经改了自己的历史，随后新 IR 会让
     * Flutter 下发 `navigate`，真正的后退在那条路上发生（见类注释）。
     *
     * @param onOutcome 结局回调，一定在主线程（MethodChannel 的回包线程）
     */
    internal fun requestPluginBack(onOutcome: (DshWebViewRegistry.BackRoute) -> Unit) {
        val ch = channel
        if (ch == null) {
            // 没有 messenger（单测 / 非 Flutter 宿主）：没有 Dart 可问，退回原生。
            fallbackToNative(onOutcome, "no-channel")
            return
        }
        backPending = true
        val seq = ++backSeq
        // 兜底：回包真的不到时（引擎正在拆、Dart 处理器被摘），[backPending] 不能
        // 永远为 true —— 那会让这块视图的返回键从此失效（每次都被"上一次还在等"
        // 吞掉）。只清标记、不补分派：按键已经被吞过了，再来一次比乱退安全。
        main.postDelayed({
            if (backSeq == seq && backPending) {
                backPending = false
                Log.w(TAG, "back intent timed out, flag cleared")
            }
        }, BACK_TIMEOUT_MS)
        try {
            ch.invokeMethod(CHANNEL_BACK, null, object : MethodChannel.Result {
                override fun success(result: Any?) {
                    backPending = false
                    val map = result as? Map<*, *>
                    if (map?.get("handled") == true) {
                        onOutcome(DshWebViewRegistry.BackRoute.CONSUMED)
                        return
                    }
                    if (map?.get("fallback") == "flutter") {
                        onOutcome(DshWebViewRegistry.BackRoute.PASS_THROUGH)
                        return
                    }
                    // 其余一律当"没有控制器"：包括 Dart 侧还在旧版本（回了 null）、
                    // 以及 `no-controller` / `no-view` / `request-failed`。
                    fallbackToNative(onOutcome, (map?.get("reason") as? String) ?: "unhandled")
                }

                override fun error(code: String, message: String?, details: Any?) {
                    backPending = false
                    Log.w(TAG, "back intent failed: $code ${message.orEmpty()}")
                    fallbackToNative(onOutcome, "channel-error")
                }

                override fun notImplemented() {
                    // Dart 侧没挂这个处理器（旧版本 Flutter 代码 + 新 Kotlin）。
                    backPending = false
                    fallbackToNative(onOutcome, "not-implemented")
                }
            })
        } catch (e: Throwable) {
            backPending = false
            Log.w(TAG, "back intent threw: ${e.message}")
            fallbackToNative(onOutcome, "invoke-threw")
        }
    }

    /**
     * 原生后退 —— 只在**没有插件控制器**时用。
     *
     * 这条路没有第二份历史，所以不会写歪谁的 entries；它也是本功能之前的唯一
     * 行为，留作兜底。退不动（历史刚好没了）就把按键交回 Flutter。
     */
    private fun fallbackToNative(onOutcome: (DshWebViewRegistry.BackRoute) -> Unit, reason: String) {
        Log.i(TAG, "webview back → native goBack ($reason)")
        onOutcome(
            if (goBack()) DshWebViewRegistry.BackRoute.NATIVE_BACK
            else DshWebViewRegistry.BackRoute.PASS_THROUGH,
        )
    }

    /** 网页历史里还能后退吗。false = 调用方决定要不要退页面。 */
    fun canGoBack(): Boolean = webView?.canGoBack() ?: false

    /** 后退一步。调用前请先问 [canGoBack]。 */
    fun goBack(): Boolean {
        val view = webView ?: return false
        if (!view.canGoBack()) return false
        view.goBack()
        return true
    }

    /** 当前地址（诊断 / 将来的自动化会用到；这一版不回读页面内容）。 */
    fun currentUrl(): String = webView?.url ?: url

    private fun detachWebView() {
        val view = webView ?: return
        webView = null
        root.removeView(view)
        try {
            view.stopLoading()
            view.destroy()
        } catch (e: Throwable) {
            Log.w(TAG, "destroy webview failed: ${e.message}")
        }
    }

    override fun getView(): View = root

    override fun dispose() {
        main.removeCallbacksAndMessages(null)
        DshWebViewRegistry.unregister(this)
        // 先摘通道处理器再拆 WebView：反过来的话，拆的过程中触发的那几条回调
        // （onPageFinished 之类）会往一个已经没人听的通道发帧。
        channel?.setMethodCallHandler(null)
        channel = null
        detachWebView()
    }

    private fun schemeOf(raw: String): String? = try {
        URI(raw).scheme?.lowercase()
    } catch (e: Throwable) {
        // `URI` 对畸形串会抛；退回到正则，至少能说出"它想用什么协议"。
        Regex("^([a-zA-Z][a-zA-Z0-9+.\\-]*):").find(raw)?.groupValues?.getOrNull(1)?.lowercase()
    }

    companion object {
        private const val TAG = "DshWebView"

        /**
         * 回传通道名的前缀，后面接 platform view id。
         *
         * 必须与 Dart 侧 `WebviewPlatformView.channelPrefix` 逐字一致 —— 写错一个
         * 字符的表现是"网页能开、导航不回传"，而且日志里什么都没有。
         */
        const val CHANNEL_PREFIX = "ai.dsh/webview/"

        /**
         * 返回键：原生 → Dart 的方法名（0.1.42）。
         *
         * Dart 侧在 `renderer.dart` 的 `_onPlatformViewCreated` 里接（同一个
         * `setMethodCallHandler`，认 `back` 与 `nav` 两个方法）。这里发的是**意图**
         * 而不是命令：能不能退、该谁退，由插件说了算。
         */
        const val CHANNEL_BACK = "back"

        /**
         * 等插件回包的上限。超了只清 `backPending`，不补分派。
         *
         * Dart 侧那条链路是"IPC → 桥请求（3s 超时）→ 回包"，正常情况下几十毫秒；
         * 4 秒足够覆盖一次慢 IPC，又不会让返回键在这块视图上失效太久。
         */
        private const val BACK_TIMEOUT_MS = 4000L
    }
}

/**
 * `viewType` 的注册工厂。
 *
 * 只有 Flutter 侧构建 `AndroidView(viewType: 'ai.dsh/webview')` 才会走到 [create] ——
 * 也就是说，插件关着（IR 里没有 `t:'webview'` 节点）时这里一次都不会被调用。
 *
 * [messenger] 是引擎的 `binaryMessenger`：每块网页视图用它开一条专属通道
 * （`ai.dsh/webview/<viewId>`），导航事件与 `navigate` 命令都走那条。
 * 为 null（理论上不该发生）时网页照常显示，只是不回传。
 */
class DshWebViewFactory(private val messenger: BinaryMessenger? = null) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context?, viewId: Int, args: Any?): PlatformView {
        val host = context ?: error("DshWebView 需要非空 Context（Flutter engine 传了 null）")
        @Suppress("UNCHECKED_CAST")
        return DshWebViewPlatformView(host, args as? Map<*, *>, messenger, viewId)
    }
}

/**
 * 活着的网页视图登记表 —— 只为了**返回键**。
 *
 * ## 为什么需要它
 *
 * 网页里的返回和应用的返回是两件事。用户在网页里点了几层链接，按返回键时想要的
 * 是"回到上一页"，而不是"关掉这个插件面板"。但返回键先交给 Activity，Activity
 * 只认识 Flutter 的路由栈 —— 它不知道屏幕里那块 WebView 有没有历史。
 *
 * 所以这里做一层中转：所有活着的 WebView 登记进来（弱引用，PlatformView 被
 * dispose 时必须摘掉），`MainActivity.onBackPressed` 先问一句
 * [handleBack]：**任何一个**还活着的 WebView 能后退，就后退并吞掉这次返回；
 * 否则原样交回给 Flutter。
 *
 * ## 后退是谁执行的（0.1.42 改）
 *
 * 不是 `webView.goBack()` —— 那是**最后**一步。原生 WebView 的历史是它自己的，
 * 插件的 `BrowserNavigation.entries/index` 是另一份；只动前者的话插件不知道页面
 * 回去过，收到导航回传时按"用户去了一个新地址"处理，往 entries 末尾又追加一项，
 * 历史越走越偏（`[A,B]` 按一次返回变成 `[A,B,A]`）。
 *
 * 所以顺序是：**插件先退，再由它驱动 WebView**。
 *
 *   1. 这里通过这块视图的通道发 `back` 给 Dart（`ai.dsh/webview/<id>`）；
 *   2. Dart 把它变成桥的 `{t:'webview', op:'back', viewId}`，由 Node 调插件自己的
 *      `goBack(tabId)`（`index−1` + 重建 iframe）；
 *   3. 新 IR 里的 url / navGen 变了 → Flutter 下发 `navigate` → 这里按"这一页正好
 *      是历史里的前一项"走 `goBack()`。真正的后退动作仍然由 IR 驱动。
 *
 * 只有**没有控制器**（别家插件自己建的 iframe）时才退回 [DshWebViewPlatformView.goBack]：
 * 那种视图没有第二份历史，也就没有能写歪的东西。
 *
 * ## 为什么是"最后一个"而不是"全部"
 *
 * 同一屏上并发多块网页视图是可能的（比如两个面板），但只有用户最后操作的那块该
 * 响应返回。取登记表末尾（最近创建/最近激活）是这里能做到的最诚实的近似；真机上
 * 出现"按哪一块都不对"的话，下一步是让 Dart 侧把焦点视图 id 传下来。
 */
object DshWebViewRegistry {
    /**
     * 一次返回键的结局。调用方（[MainActivity.onBackPressed]）只需认这三个值 ——
     * 插件语义（"第一页" vs "没有控制器"）在 Dart 侧就已经折成决定了。
     */
    enum class BackRoute {
        /** 已经处理完（插件接住了，或原生替它退了一步）。不要再往下传。 */
        CONSUMED,

        /** 原生 `webView.goBack()` 已经执行。同样不要再往下传。 */
        NATIVE_BACK,

        /** 这块视图退不动（插件在第一页 / 通道没了）：交回 Flutter 去关面板。 */
        PASS_THROUGH,
    }

    private val views = mutableListOf<java.lang.ref.WeakReference<DshWebViewPlatformView>>()

    /** PlatformView 创建时登记。 */
    fun register(view: DshWebViewPlatformView) {
        views.removeAll { it.get() == null }
        views.add(java.lang.ref.WeakReference(view))
    }

    /** PlatformView dispose 时摘掉（弱引用之外再显式清一次，避免拖着一堆空壳）。 */
    fun unregister(view: DshWebViewPlatformView) {
        views.removeAll { it.get() == null || it.get() === view }
    }

    /**
     * 返回键的第一站。true = 已经接住（调用方不要再往下传）。
     *
     * 从后往前找：第一块**自己还有历史**的视图就是这次返回该管的那一块。
     * 它可能同步给结论（没有通道 / 通道报错 → 退回原生 goBack），也可能异步
     * （插件要先改自己的历史，再由 IR 驱动 WebView）—— 后者同样算"接住"：
     * 这次返回键不该再被 Flutter 拿去 pop 路由。
     *
     * 没有任何视图有历史时返回 false，调用方照旧 `super.onBackPressed()` ——
     * 本文档顶部的 `/ai.dsh/webview` 零节点时登记表是空的，也就是**插件关着时
     * 返回键行为与从前完全一致**。
     *
     * @param onOutcome 结局回调。同步路径会在本函数返回前调用；异步路径（等插件
     *   回包）晚一点，且一定在主线程上（MethodChannel 的回包线程）。
     */
    fun handleBack(onOutcome: (BackRoute) -> Unit): Boolean {
        views.removeAll { it.get() == null }
        for (i in views.indices.reversed()) {
            val view = views[i].get() ?: continue
            // 没有历史的视图与这次返回无关（用户要退的是它后面那一层）。
            if (!view.canGoBack()) continue
            // 上一次还在等插件回包：把这次按键吞掉，不要叠第二发。
            // （连按两下时正确行为是退两步，但那需要排队；吞掉比乱退安全。）
            if (view.backPending) return true
            view.requestPluginBack(onOutcome)
            return true
        }
        return false
    }

    /** 测试与诊断：当前还活着几块。 */
    fun liveCount(): Int {
        views.removeAll { it.get() == null }
        return views.size
    }
}
