package ai.dsh.app

import ai.dsh.harness.HarnessService
import ai.dsh.harness.HarnessStatus
import ai.dsh.harness.LlmConfig
import ai.dsh.harness.RuntimeUnpacker
import ai.dsh.harness.kernel.KernelLayerManager
import ai.dsh.harness.kernel.KernelUpdateStatus
import ai.dsh.harness.kernel.KernelUpdaterService
import ai.dsh.harness.kernel.LayerInfo
import ai.dsh.harness.icu.IcuData
import ai.dsh.harness.phone.PhoneAppLauncher
import ai.dsh.harness.phone.PhoneSettings
import ai.dsh.harness.phone.ScreenCaptureException
import ai.dsh.harness.phone.ScreenCaptureManager
import ai.dsh.harness.sandbox.SandboxConfig
import ai.dsh.harness.sandbox.SandboxFs
import ai.dsh.harness.sandbox.SandboxManager
import ai.dsh.harness.shell.ShellChannelRegistry
import ai.dsh.harness.shell.ShellUnavailableException
import ai.dsh.harness.virtual.VirtualScreen
import ai.dsh.harness.virtual.VirtualScreenException
import ai.dsh.harness.virtual.VirtualScreenManager
import ai.dsh.harness.workspace.TreePaths
import android.Manifest
import android.app.Activity
import android.app.NotificationManager
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.Process
import android.os.storage.StorageManager
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.Settings
import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.lang.ref.WeakReference
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import org.json.JSONObject

/**
 * The only bridge between Dart and the Android side.
 *
 * Deliberately thin: it hands Dart two facts (where the socket is, what the
 * token is), and it starts/stops the runtime process. Everything protocol-shaped
 * stays on the Node side, so a change to the wire format never touches Kotlin.
 */
class MainActivity : FlutterActivity() {

    /**
     * 宿主通道的实例。
     *
     * 只有一件事需要「通道 ↔ Activity」双向引用：目录选择器的回包走
     * `onActivityResult`（Activity 方法），而发起方是通道里的一个方法。其余通道
     * 方法都是「调用 → 立刻/异步回包」，不需要这条回路。
     *
     * 不存 `WeakReference`：它由本 Activity 持有、生命周期同 Activity，且
     * [onDestroy] 里会置空 —— 强度等同于普通字段，没有泄漏路径。
     */
    private var hostChannel: HostChannel? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // 最近任务卡片的标题（FlutterActivity 自己不会设）。`super.onCreate` 会加载
        // 引擎，所以只能排在它之后；首帧之后 Flutter 的 `Title` widget 用同一个值
        // 再设一次，见 TaskLabel.kt 的注释。
        applyTaskLabel()
        requestNotificationPermission()
        instance = WeakReference(this)
    }

    override fun onDestroy() {
        // 不持有 Activity：通道只在用户点按钮的那一瞬间需要它，其余时间必须是可回收的。
        if (instance?.get() === this) instance = null
        hostChannel = null
        super.onDestroy()
    }

    /**
     * 目录选择器的回包。
     *
     * **只认自己那个请求码**，其余原样交给 `super`：`FlutterActivity` 的同名方法
     * 负责把结果转发给各个插件（`ActivityPluginBinding`），吞掉别的码会让插件
     * 侧（Shizuku、录屏…）拿不到自己的回调。
     *
     * 用 `onActivityResult` 而不是 `ActivityResultRegistry`：这个模块没有
     * androidx.activity 依赖（与 [requestNotificationPermission] 同一个理由），
     * 为一个目录选择引一个库不划算。
     */
    @Deprecated("FlutterActivity 仍然用 onActivityResult 与插件通信，见上面的说明")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == DIRECTORY_PICK_REQUEST) {
            hostChannel?.onDirectoryPicked(resultCode, data)
            return
        }
        if (requestCode == LAYER_PICK_REQUEST) {
            hostChannel?.onLayerPicked(resultCode, data)
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    /**
     * 运行时权限结果（目前只有 `requestAllFilesAccess` 在 API < 30 会用到）。
     *
     * 只拦自己那个请求码，其余原样交给 `super` —— FlutterActivity 要把它转发给
     * 插件（通知、位置等）。拦住不回的话插件会永远等不到结果。
     */
    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (requestCode == ALL_FILES_REQUEST) {
            hostChannel?.onAllFilesPermissionResult(grantResults)
            return
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    /**
     * 返回键的第一站。
     *
     * 网页里的"上一页"和应用里的"上一个页面"是两件事：用户在网页里点了几层链接
     * 再按返回，想要的是回到网页的上一页，而不是把整个插件面板关掉。所以先问
     * [DshWebViewRegistry]：**有活着的 WebView 且它能后退**就把这次返回交给它。
     *
     * 交给它的**不是**一次 `webView.goBack()`（0.1.42 改）。导航历史的真相在插件
     * 那一侧（`BrowserNavigation.entries/index`），原生替它退一步会让插件把回退
     * 记成一次新导航 —— `[A,B]` 按一次返回变成 `[A,B,A]`。现在的顺序是插件先退
     * （它改 index、重建 iframe），再由新 IR 驱动 WebView 真的退一步；只有**没有
     * 插件控制器**时才退回原生 goBack。整条链路的说明见 `DshWebViewRegistry`。
     *
     * 结论可能是异步的（要等插件回包），此时这次返回已经被吞掉；只有"这块视图
     * 退不动"（[DshWebViewRegistry.BackRoute.PASS_THROUGH]）才补一次
     * [dispatchDefaultBack] —— 那才是把按键交回 Flutter 的时机。
     *
     * 插件关着时登记表是空的（`t:'webview'` 节点根本不存在 → 一个 PlatformView
     * 都没创建过），这里恒等于 `super.onBackPressed()` —— 返回行为与从前一致。
     *
     * 覆盖 `onBackPressed` 而不是用 `OnBackPressedDispatcher`：这个模块没有
     * androidx.activity 依赖（与 requestNotificationPermission 同一个理由），
     * FlutterActivity 继承自 Activity，`dispatchKeyEvent` 最终会走到这里。
     */
    override fun onBackPressed() {
        val handled = DshWebViewRegistry.handleBack { route ->
            if (route == DshWebViewRegistry.BackRoute.PASS_THROUGH) dispatchDefaultBack()
        }
        if (!handled) dispatchDefaultBack()
    }

    /**
     * 把返回交回 Flutter 的路由栈。
     *
     * 单独一个方法而不是把 `super.onBackPressed()` 写在 lambda 里：lambda 里的
     * `super` 调用在 Kotlin 里是编译错误（"Super calls are not allowed"），而
     * `onBackPressed` 是 Activity 唯一能表达"再往上没有拦截"的入口。
     *
     * `isFinishing` / `isDestroyed` 两道闸：异步回包可能在用户已经离开这个 Activity
     * 之后才到（按返回、面板关了、Activity 正在销毁），那时再 pop 一次会炸在
     * 一个已经不存在的 FragmentManager 上。
     */
    private fun dispatchDefaultBack() {
        if (isFinishing || isDestroyed) return
        @Suppress("DEPRECATION")
        super.onBackPressed()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val channel = HostChannel(this)
        hostChannel = channel
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler(channel)
        // 虚拟屏预览：原生 View 自己按帧重绘，画面数据不过 MethodChannel。
        // 注册必须发生在 Dart 侧第一次构建 AndroidView 之前，所以放在这里
        // （configureFlutterEngine 在首帧之前执行）。
        flutterEngine.platformViewsController.registry
            .registerViewFactory(VIRTUAL_VIEW_TYPE, VirtualScreenViewFactory())
        // 网页视图（内置插件，默认关闭）。注册这个工厂**不**创建任何 WebView：
        // 只有 IR 里出现 `t:'webview'` 节点、Dart 侧真的构建 AndroidView 时，
        // DshWebViewFactory.create 才会被调用。插件关着 → 没有节点 → 一次都不建。
        flutterEngine.platformViewsController.registry
            .registerViewFactory(WEBVIEW_VIEW_TYPE, DshWebViewFactory(flutterEngine.dartExecutor.binaryMessenger))
    }

    /**
     * Android 13 起，前台服务的通知要用户授权才可见（POST_NOTIFICATIONS）。
     *
     * 没有这个权限时服务照样跑、harness 照样工作，但通知被系统丢掉 —— 而这条
     * 常驻通知是首次启动解压几分钟里用户唯一能看到的「它还在干活」的信号，
     * 丢了就等于回到「界面一片空白，以为程序死了」。
     *
     * 直接用 Activity.requestPermissions 而不是 ActivityResult API：这个模块
     * 没有 androidx.activity 依赖，为一次请求加一个库不划算。拒绝也不重试，
     * 系统设置里随时可以补上；启动流程不因为这个权限被阻塞。
     */
    private fun requestNotificationPermission() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            return
        }
        // 首启权限引导还没走过时**不**在这里弹：引导页有专门一行「通知」，带一句
        // 「为什么需要」，用户点「去授权」才弹。两处都弹的话，用户在还没看到任何
        // 解释的时候先被问一次，答完又在引导页里面对同一件事。
        if (pendingPermissionOnboarding()) return
        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), NOTIFICATION_REQUEST)
    }

    /**
     * `filesDir/settings.json` 里没有 `onboarding.permissionsDone=true` = 引导还没走。
     *
     * 读不出来（文件缺失 / 半截 JSON / 字段是别的类型）一律按**走过**处理：
     * 老用户升级上来不该因为一个读不出来的文件，失去这次（0.1.24 之前就有的）
     * 启动请求。文件根本不存在才算首装。
     */
    private fun pendingPermissionOnboarding(): Boolean {
        val file = File(filesDir, "settings.json")
        if (!file.exists()) return true
        return try {
            !JSONObject(file.readText()).optBoolean("onboarding.permissionsDone", false)
        } catch (e: Exception) {
            false
        }
    }

    companion object {
        const val CHANNEL = "ai.dsh/host"

        /** `requestPermissions` 的请求码。公开给 HostChannel 用（首启引导也会请求一次）。 */
        const val NOTIFICATION_REQUEST = 1001

        /**
         * Shizuku 授权请求码。
         *
         * 这个码**不会**回到 `onRequestPermissionsResult` —— Shizuku 13 起授权结果只
         * 从 `Shizuku.addRequestPermissionResultListener` 来（见 ShellChannelRegistry）。
         * 留着码只是为了在两处日志里能对上号。
         */
        const val SHIZUKU_REQUEST = 1002

        /**
         * 目录选择器（`pickDirectory`）的请求码。
         *
         * 与上面两个不冲突即可，但**不要**和插件自己用的码撞车：`onActivityResult`
         * 只拦这一个码，其余原样转发给插件。
         */
        const val DIRECTORY_PICK_REQUEST = 1003

        /** 离线层包选择器（`kernelPickLayerFile`）的请求码。 */
        const val LAYER_PICK_REQUEST = 1005

        /**
         * 「所有文件访问权限」的运行时请求码（API < 30 请求 WRITE_EXTERNAL_STORAGE）。
         *
         * 结果回到 `onRequestPermissionsResult`，由 HostChannel 交给挂起的
         * `requestAllFilesAccess` 调用。与上面两个码同样互不冲突。
         */
        const val ALL_FILES_REQUEST = 1004

        /** PlatformView 的 viewType，与 Dart 侧 `AndroidView(viewType: ...)` 必须一致。 */
        const val VIRTUAL_VIEW_TYPE = "ai.dsh/virtual_screen"

        /**
         * 网页视图的 viewType（`@dsh-android/webview` 插件打开时才会被构建）。
         *
         * 名字与 Dart 侧 `RendererKeys.webviewViewType` 逐字一致。注册恒在
         * （`configureFlutterEngine` 里一次），但**实例化**只在 IR 出现
         * `t:'webview'` 节点时发生 —— 注册一个工厂不等于创建 WebView。
         */
        const val WEBVIEW_VIEW_TYPE = "ai.dsh/webview"

        /**
         * 当前 Activity 的弱引用。
         *
         * 首启引导页要在用户点「去授权」时发 `requestPermissions` —— 那是 Activity
         * 的方法，而 `HostChannel` 只拿到 Context（可能是 Application）。用弱引用而
         * 不是强引用/静态字段：持有强引用会让 Activity 在旋转屏幕后泄漏。
         * 取不到（进程里没有前台 Activity）时通道回可读错误，不静默。
         */
        @Volatile
        private var instance: WeakReference<MainActivity>? = null

        fun current(): MainActivity? = instance?.get()
    }
}

/**
 * Paths are derived, never passed from Dart: the app sandbox path changes on
 * every reinstall, and a hardcoded one is the classic "works on my device" bug.
 */
class HostChannel(private val context: Context) : MethodChannel.MethodCallHandler {

    private val main = Handler(Looper.getMainLooper())
    private val io = Executors.newSingleThreadExecutor { r ->
        Thread(r, "host-channel").apply { isDaemon = true }
    }

    /**
     * 虚拟屏相关方法的协程作用域。
     *
     * 这些方法里有 shell 命令、SPAKE2 配对、display 创建 —— 都是几百毫秒到几秒的
     * 阻塞操作，放主线程会 ANR。用 `Dispatchers.Main.immediate` 作为默认上下文是为了
     * 让 `result.success()` 天然在主线程（MethodChannel 要求），阻塞部分由各个
     * suspend 函数自己切到 IO（见 ShellChannel.exec / VirtualScreenManager.open）。
     */
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    private val filesDir: File get() = context.filesDir
    private val socket get() = File(filesDir, "harness.sock")
    private val endpoint get() = File(filesDir, "harness.endpoint.json")
    private val statusFile get() = HarnessStatus.file(context)
    private val log get() = File(filesDir, "harness.log")

    companion object {
        /**
         * 「这条记录是本次写的吗」的容差。
         *
         * status 由 `:harness` 进程写、由本进程读，写入时刻与「本次等待开始」
         * 的判定之间一定有毫秒级抖动；2 秒足够盖住它（也盖住一台卡顿设备上
         * 两次 `System.currentTimeMillis()` 的偏差），又远小于一次冷启动
         * （十几秒），所以不会把「刚重启的运行时」误放行成「上次的残留」。
         */
        private const val STALE_TOLERANCE_MS = 2_000L

        /** `log` 的缺省窗口：状态页每秒读一次，16 KB 足够覆盖一次启动的尾巴。 */
        private const val DEFAULT_LOG_TAIL = 16_384

        /**
         * 「下载日志」的字符上限（2 MB）。
         *
         * 日志平时只有几十 KB（服务每次 start 都会清空重写），但插件往 stdout
         * 狂写、或者 App 连开几天没重启时，这个文件可以长到几十 MB。整份塞进
         * MethodChannel 会 OOM，所以封顶并**在文件开头说明截断**——用户拿到的
         * 是一份「知道自己被截过」的日志，而不是一份静默缺头的日志。
         */
        private const val MAX_LOG_CHARS = 2 * 1024 * 1024

        /** MediaStore 的 RELATIVE_PATH（必须是相对公共根、结尾带斜杠才是目录）。 */
        private val DOWNLOAD_SUBDIR = "${Environment.DIRECTORY_DOWNLOADS}/DSH Android"

        /** 给用户看的目录名。中文系统里 Download 显示成「下载」。 */
        private const val DOWNLOAD_DISPLAY = "下载/DSH Android"

        /** 虚拟屏截图的落点：相册里的「图片/DSH Android」。 */
        private val PICTURES_SUBDIR = "${Environment.DIRECTORY_PICTURES}/DSH Android"

        private const val PICTURES_DISPLAY = "图片/DSH Android"

        /**
         * 等用户点 Shizuku 授权框的上限。
         *
         * 60 秒：用户可能要去别的应用里点（Shizuku 的确认是系统弹窗，一般几秒），
         * 给足时间但不无限等 —— 无限等的结果是页面永远转圈，用户只能杀进程。
         */
        private const val SHIZUKU_WAIT_MS = 60_000L
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "paths" -> result.success(
                mapOf(
                    "filesDir" to filesDir.absolutePath,
                    "socketPath" to socket.absolutePath,
                    "endpointPath" to endpoint.absolutePath,
                    "logPath" to log.absolutePath,
                )
            )

            "startHarness" -> {
                HarnessService.start(context)
                result.success(true)
            }

            // 首次启动（或 APK 升级后）要展开 16 453 个文件，30-40 秒；平时启动
            // 一两秒就进主界面。UI 靠这个结论决定要不要摆完整加载清单 —— 放原生
            // 侧判断是因为它要读 zip 里的 runtime.json，Dart 侧没有这个能力，而
            // 从日志猜会被上一次启动的残留行骗到。
            "bootInfo" -> io.execute {
                val dir = KernelLayerManager.activeRuntimeDir(context)
                val needs = try {
                    RuntimeUnpacker.needsUnpack(context, dir)
                } catch (e: Exception) {
                    true
                }
                main.post {
                    result.success(
                        mapOf(
                            "needsUnpack" to needs,
                            "runtimeDir" to dir.absolutePath,
                        )
                    )
                }
            }

            // ── 内核层管理（设计 §6.1，T03）────────────────────────────────
            "kernelStatus" -> kernelCall(call, result) {
                val p = KernelLayerManager.Paths(filesDir)
                val info = LayerInfo.read(p.current)
                val activeDir = KernelLayerManager.activeRuntimeDir(context)
                KernelUpdateStatus.read(p.status).copy(
                    currentVersion = info?.dshVersion,
                    currentBuildId = info?.active,
                    canRollback = info?.previous != null,
                    activeBytes = KernelLayerManager.treeBytes(activeDir),
                    previousBytes = KernelLayerManager.treeBytes(p.previous),
                    freeBytes = runCatching { android.os.StatFs(filesDir.absolutePath).availableBytes }
                        .getOrDefault(0L),
                ).toMap()
            }

            "kernelProbe" -> kernelCall(call, result) { kernelProbe() }

            "kernelStartUpdate" -> kernelCall(call, result) { args ->
                val version = args["version"] as? String
                val mirror = args["mirror"] as? String
                val free = runCatching { android.os.StatFs(filesDir.absolutePath).availableBytes }
                    .getOrDefault(0L)
                if (free < KernelLayerManager.MIN_FREE_BYTES) {
                    linkedMapOf<String, Any?>(
                        "ok" to false,
                        "error" to "可用空间不足 1.5 GB，请先清理旧版本备份后再更新",
                    )
                } else {
                    val denied = experimentalBlocked(version, args["confirmDowngrade"] as? Boolean == true)
                    if (denied != null) linkedMapOf<String, Any?>("ok" to false, "error" to denied)
                    else {
                        val jobId = "u-${System.currentTimeMillis()}"
                        KernelUpdaterService.start(context, jobId, "online", version, mirror)
                        linkedMapOf<String, Any?>("accepted" to true, "jobId" to jobId)
                    }
                }
            }

            "kernelImportLayer" -> kernelCall(call, result) { args ->
                val uriText = args["uri"] as? String
                if (uriText.isNullOrEmpty()) {
                    linkedMapOf<String, Any?>("ok" to false, "error" to "未选择层包文件")
                } else {
                    try {
                        val uri = Uri.parse(uriText)
                        val name = queryDisplayName(uri) ?: uri.lastPathSegment ?: "import.zip"
                        if (name.endsWith(".zst", ignoreCase = true)) {
                            linkedMapOf<String, Any?>(
                                "ok" to false,
                                "error" to "暂不支持 .tar.zst 格式，请使用 .zip / .tar.gz / .tgz / .tar 层包",
                            )
                        } else {
                            val jobId = "u-${System.currentTimeMillis()}"
                            val staging = File(KernelLayerManager.Paths(filesDir).staging, jobId)
                            staging.mkdirs()
                            val dest = File(staging, "import")
                            context.contentResolver.openInputStream(uri).use { input ->
                                if (input == null) throw IOException("系统无法读取所选文件")
                                java.io.FileOutputStream(dest).use { out -> input.copyTo(out) }
                            }
                            KernelUpdaterService.start(
                                context, jobId, "offline", offlineFile = dest.absolutePath,
                            )
                            linkedMapOf<String, Any?>("accepted" to true, "jobId" to jobId)
                        }
                    } catch (e: Throwable) {
                        linkedMapOf<String, Any?>(
                            "ok" to false,
                            "error" to "导入层包失败：${e.message ?: e.javaClass.simpleName}",
                        )
                    }
                }
            }

            "kernelPickLayerFile" -> pickLayerFile(result)

            "kernelCancel" -> kernelCall(call, result) {
                KernelUpdaterService.cancel(context)
                val p = KernelLayerManager.Paths(filesDir)
                val jobId = KernelUpdateStatus.read(p.status).jobId
                if (jobId != null) {
                    KernelLayerManager.cleanupBuildArtifacts(File(p.staging, jobId))
                }
                KernelUpdateStatus.atomicWrite(
                    p.status,
                    KernelUpdateStatus.read(p.status).copy(
                        phase = ai.dsh.harness.kernel.KernelPhase.CANCELLED,
                        message = "已取消更新",
                        error = null,
                    ),
                )
                linkedMapOf<String, Any?>("cancelled" to true)
            }

            "kernelRollback" -> kernelCall(call, result) {
                val manager = KernelLayerManager(filesDir, RollbackHost())
                linkedMapOf<String, Any?>("accepted" to manager.rollback())
            }

            "kernelCleanup" -> kernelCall(call, result) {
                val manager = KernelLayerManager(filesDir, RollbackHost())
                val freed = manager.cleanupPrevious() + manager.cleanupOrphans()
                linkedMapOf<String, Any?>("freedBytes" to freed)
            }

            "kernelLog" -> kernelCall(call, result) {
                val logFile = KernelLayerManager.Paths(filesDir).log
                val text = if (!logFile.isFile) "" else try {
                    val bytes = logFile.readBytes()
                    val limit = KernelUpdateStatus.MAX_LOG_BYTES
                    val slice = if (bytes.size > limit) bytes.copyOfRange(bytes.size - limit, bytes.size) else bytes
                    String(slice, Charsets.UTF_8)
                } catch (e: Exception) {
                    ""
                }
                linkedMapOf<String, Any?>("log" to text)
            }

            "stopHarness" -> {
                HarnessService.stop(context)
                result.success(true)
            }

            // Blocking wait on a worker thread: Dart calls this once at boot and
            // does not want a timer loop of its own. The reply is the *endpoint*
            // file, not a path, because the token inside it is generated by the
            // Node side on every run.
            //
            // Default raised from 8 s to 180 s: a cold start unpacks 16 452 files
            // before node even exists, and 8 s guaranteed a timeout on every
            // first launch. Callers that want progress should use "awaitReady".
            "waitEndpoint" -> {
                val timeoutMs = (call.argument<Int>("timeoutMs") ?: 180_000).toLong()
                io.execute {
                    val found = pollEndpoint(timeoutMs)
                    main.post { result.success(found) }
                }
            }

            // 一次性等待「可以用了」：running 且 endpoint 可读，或 failed，或超时。
            // Dart 侧只发一次调用，轮询留在这里（与 waitEndpoint 同一个道理）。
            "awaitReady" -> {
                val timeoutMs = (call.argument<Int>("timeoutMs") ?: 240_000).toLong()
                io.execute {
                    val outcome = awaitReady(timeoutMs)
                    main.post { result.success(outcome) }
                }
            }

            // 同步读一个小文件：调用方在首帧之后的 UI 刷新里用，不能在主线程上
            // 阻塞等待 —— 这里读的是几十字节，代价可忽略。
            "status" -> result.success(readStatus())

            // 设备时区。`java.util.TimeZone.getDefault().id` 在 Android 上就是
            // `Asia/Shanghai` 这种 IANA Area/Location —— Dart 侧的
            // `DateTime.timeZoneName` 只给缩写（`CST`），而 `schedule/create` 的
            // `time_zone` 只认 IANA 名或 `UTC`，拿缩写去猜会静默错投。
            //
            // `offsetSeconds` 是**此刻**的偏移（含夏令时），只用于展示；参数侧
            // 只认 `id`。两个值都从同一个 TimeZone 实例取，不各查一次 ——
            // 跨零点前后各查一次会拿到不同时刻的偏移。
            "timezone" -> {
                val zone = TimeZone.getDefault()
                result.success(
                    mapOf(
                        "id" to zone.id,
                        "offsetSeconds" to zone.getOffset(System.currentTimeMillis()) / 1000,
                    )
                )
            }

            // ── 剪贴板（插件 `ctx.clipboard` 的落点）─────────────────────────
            // 只做纯文本。图片/HTML 的 ClipData 需要额外的权限与用户手势，而
            // 插件侧 99% 的复制是"复制这一段文本"。上限（64 KB）在 Node 侧，
            // Dart 侧为了一帧不超 4 MB 还会再截到 512 KB —— 这里不再重复截，
            // 免得三处阈值互相打架。
            //
            // 为什么必须在主线程：ClipboardManager 是系统服务，跨线程调用不会抛，
            // 但可能读到上一份 ClipData（真机上出现过，表现为"粘贴到的是老内容"）。
            "clipboardGet" -> {
                val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                if (cm == null) {
                    result.error("no-clipboard", "ClipboardManager unavailable", null)
                    return
                }
                // Android 10+ 只在应用有焦点时可读；读不到就是空串（真·空剪贴板
                // 也是这个值），而不是错误 —— 插件把空串当"没有内容"是正确语义。
                val clip = try { cm.primaryClip } catch (e: Exception) { null }
                val text = if (clip == null || clip.itemCount == 0) {
                    ""
                } else {
                    clip.getItemAt(0)?.coerceToText(context)?.toString() ?: ""
                }
                result.success(text)
            }

            "clipboardSet" -> {
                val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                if (cm == null) {
                    result.error("no-clipboard", "ClipboardManager unavailable", null)
                    return
                }
                val text = call.argument<String>("text") ?: ""
                try {
                    cm.setPrimaryClip(ClipData.newPlainText("DSH", text))
                    result.success(true)
                } catch (e: Exception) {
                    result.error("clipboard-set", e.message ?: "setPrimaryClip failed", null)
                }
            }

            // 轻量、**不阻塞**的一次性读取：握手被拒之后 Dart 会再问一次，看
            // 运行时有没有重新发布 token（每个 node 进程的 token 都是新生成的）。
            // 刻意不复用 "awaitReady"：那个会一直等到就绪或超时，用在这里等于
            // 把一次「重试一次握手」变成「再卡两分钟」。
            "endpoint" -> result.success(readEndpoint())

            // harness.log。`maxChars`：>0 只回尾部（缺省 16 KB），<=0 回全文。
            //
            // 为什么不是一个固定值：状态页每秒读一次（boot_screen 的 _tick），
            // 把几百 KB 的字符串每秒搬过一次 platform channel 是白烧 CPU；而
            // 「下载日志」要的是能拿去分析的那一份，所以那条路显式传 0。
            // 两种口径都在这里实现，是因为**只有这里**知道文件在哪。
            "log" -> {
                val maxChars = call.argument<Int>("maxChars") ?: DEFAULT_LOG_TAIL
                result.success(readLogText(maxChars))
            }

            // 把一段文本写进用户**看得见**的目录，返回展示用路径（Dart 原样显示）。
            //
            // 为什么写文件这步必须在原生侧：Android 10 起公共「下载」目录只能
            // 经 MediaStore 写入，Dart 侧没有 ContentResolver。放到 io 线程是因为
            // 它要落盘（可能是几 MB），主线程上做会让点击「下载日志」的瞬间掉帧。
            "saveLog" -> {
                val text = call.argument<String>("text") ?: ""
                val name = call.argument<String>("name") ?: ""
                io.execute {
                    try {
                        val saved = saveLogFile(text, name)
                        main.post { result.success(saved) }
                    } catch (e: Exception) {
                        // 可读原因回给 UI：保存失败必须让用户看见（磁盘满、ROM
                        // 不给写公共目录…），静默失败等于又把「点了没反应」演一遍。
                        main.post {
                            result.error("save-log", e.message ?: e.javaClass.simpleName, null)
                        }
                    }
                }
            }

            // 设置页回显。绝不把 key 回传给 Dart —— 只回答「有没有」，
            // 因为 UI 里任何可读文本都可能被截图或录屏带走。
            "llmConfig" -> {
                val snap = LlmConfig.snapshot(context)
                result.success(
                    mapOf(
                        "baseURL" to snap.baseURL,
                        "model" to snap.model,
                        "protocol" to snap.protocol,
                        "hasKey" to snap.hasKey,
                        "configured" to (LlmConfig.read(context) != null),
                    )
                )
            }

            // 保存配置。校验失败回可读错误而不是静默成功：设置页要能直接展示。
            // apiKey 传空串表示「清除」，LlmConfig 会删掉凭据里的那个 ref。
            "setLlmConfig" -> {
                try {
                    LlmConfig.save(
                        context,
                        baseURL = call.argument<String>("baseURL") ?: "",
                        model = call.argument<String>("model") ?: "",
                        protocol = call.argument<String>("protocol") ?: LlmConfig.DEFAULT_PROTOCOL,
                        apiKey = call.argument<String>("apiKey") ?: "",
                    )
                    result.success(true)
                } catch (e: IllegalArgumentException) {
                    result.error("llm-config", e.message ?: "配置无效", null)
                } catch (e: Exception) {
                    result.error("llm-config", "写入配置失败：${e.message}", null)
                }
            }

            // ── 手机操控 ───────────────────────────────────────────────────
            //
            // 三个方法都只是「转发 + 类型收窄」：真值在 filesDir/phone-settings.json，
            // 由原生侧的 PhoneSettings 读；Dart 侧只负责显示与写回。跨进程读系统
            // 状态（无障碍是否开启）也只能在原生侧做 —— Dart 没有 AccessibilityManager。
            "phoneStatus" -> result.success(PhoneSettings.status(context))

            // 局部更新：只改传进来的字段（Dart 侧不传 = 不变）。
            //
            // 校验放在 PhoneSettings.update 里，非法枚举值抛 IllegalArgumentException
            // —— 设置页据此显示「保存失败」，而不是默默落回默认值让用户以为生效了。
            "phoneSettings" -> {
                try {
                    val enabled = call.argument<Boolean>("enabled")
                    val confirm = call.argument<String>("confirm")
                    val screenshotMode = call.argument<String>("screenshotMode")
                    val overlay = call.argument<Boolean>("overlay")
                    val protectedApps = call.argument<List<*>>("protectedApps")
                        ?.filterIsInstance<String>()
                    PhoneSettings.update(
                        context,
                        enabled = enabled,
                        confirm = confirm,
                        screenshotMode = screenshotMode,
                        overlay = overlay,
                        protectedApps = protectedApps,
                    )
                    result.success(PhoneSettings.status(context))
                } catch (e: IllegalArgumentException) {
                    result.error("phone-settings", e.message ?: "设置值无效", null)
                } catch (e: Exception) {
                    result.error("phone-settings", "写入手机操控设置失败：${e.message}", null)
                }
            }

            // 「去开启」：系统无障碍设置页。必须由原生跳转 —— Flutter 侧没有 Intent。
            //
            // 回退顺序是 **无障碍页 → 应用详情页 → 报错**。少数 ROM（定制过的
            // HarmonyOS / 部分国产 ROM）没有 `ACTION_ACCESSIBILITY_SETTINGS` 的
            // Activity，直接抛 ActivityNotFoundException；应用详情页几乎都存在，
            // 用户在那一页还能自己找到「无障碍」。两条都没有才回可读错误 ——
            // 「点了没反应」是这一页最不能接受的结果。
            "openAccessibilitySettings" -> {
                val sent = startFirstAvailable(
                    Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS),
                    appDetailsIntent(),
                )
                if (sent) {
                    result.success(true)
                } else {
                    result.error(
                        "phone-settings",
                        "这台设备既没有系统无障碍设置页，也打不开应用详情页；请到「系统设置 → 无障碍」里手动为 DSH 打开「手机助手」",
                        null,
                    )
                }
            }

            // 「中文输入」那一行的跳转：系统输入法设置页。
            //
            // 用户要做的动作是「启用 DSH 输入法」—— 那一页是唯一能勾选它的地方。
            // 回退顺序与无障碍那一条一致：目标页 → 应用详情页 → 可读错误。少数 ROM
            // （定制 HarmonyOS）没有这个 Activity，那时至少给出应用详情页。
            "openImeSettings" -> {
                val sent = startFirstAvailable(
                    Intent(Settings.ACTION_INPUT_METHOD_SETTINGS),
                    appDetailsIntent(),
                )
                if (sent) {
                    result.success(true)
                } else {
                    result.error(
                        "phone-ime",
                        "打不开系统输入法设置页，也打不开应用详情页；请到「系统设置 → 系统 → 语言和输入法」里手动启用「DSH 输入法」",
                        null,
                    )
                }
            }

            // 「授予悬浮窗权限」：系统设置里的「显示在其他应用上层」。
            //
            // 必须带 package: URI —— 不带的话用户会被丢到一长串应用列表里自己找。
            // 注意这个 Intent 只是**跳转**：真正的结果是用户操作后 `canDrawOverlays`
            // 变了，页面在 `resumed` 时重新读一次状态（不是在这里假装成功）。
            "openOverlaySettings" -> {
                val sent = startFirstAvailable(
                    Intent(
                        Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                        Uri.parse("package:${context.packageName}"),
                    ),
                    Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION),
                    appDetailsIntent(),
                )
                if (sent) {
                    result.success(true)
                } else {
                    result.error(
                        "phone-overlay",
                        "打不开悬浮窗权限设置页；请到「系统设置 → 应用 → DSH Android → 显示在其他应用上层」手动打开",
                        null,
                    )
                }
            }

            // 通知被拒绝过一次之后系统不再弹窗，只能跳到本应用的通知设置。
            "openNotificationSettings" -> {
                val sent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    startFirstAvailable(
                        Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                            .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName),
                        appDetailsIntent(),
                    )
                } else {
                    startFirstAvailable(appDetailsIntent())
                }
                if (sent) {
                    result.success(true)
                } else {
                    result.error("phone-settings", "打不开通知设置，也打不开应用详情页", null)
                }
            }

            // 用**系统浏览器**打开一条外链。DeepSeek 账号登录唯一的网页出口。
            //
            // 为什么不是 WebView：账号密码必须由用户的浏览器自己收，本进程一旦
            // 能把页面渲染出来，也就等于能读到用户输入 —— 「密码不经过 App」这句
            // 话就不成立了。`ACTION_VIEW` 把这件事交给浏览器，App 只拿到回调。
            //
            // 白名单只有 http/https：`file:` / `javascript:` / `intent:` 这类
            // scheme 会让一个远端可控的字符串变成任意本地动作（读文件、拉起别的
            // Activity），而这里的 URL 全部来自账号平台。
            "openUrl" -> {
                val raw = call.argument<String>("url")?.trim().orEmpty()
                val uri = try {
                    if (raw.isEmpty()) null else Uri.parse(raw)
                } catch (e: Exception) {
                    Log.w("HostChannel", "openUrl: cannot parse url", e)
                    null
                }
                val scheme = uri?.scheme?.lowercase(Locale.ROOT)
                if (uri == null || (scheme != "http" && scheme != "https") || uri.host.isNullOrBlank()) {
                    result.error("open-url", "只能打开 http/https 链接", null)
                    return
                }
                try {
                    // 与 startFirstAvailable 一样带 NEW_TASK：context 现在是
                    // Activity，但通道被复用到非 Activity 场景时这条 flag 是必需的。
                    context.startActivity(Intent(Intent.ACTION_VIEW, uri).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                    result.success(true)
                } catch (e: android.content.ActivityNotFoundException) {
                    // 极少数精简 ROM 没有浏览器。回可读原因，UI 会显示出来。
                    result.error("open-url", "这台设备没有能打开网页的浏览器", null)
                } catch (e: Exception) {
                    result.error("open-url", "打开链接失败：${e.message ?: e.javaClass.simpleName}", null)
                }
            }

            // 受保护名单整体写入。语义是**覆盖**而不是追加：页面拿到的是一份
            // 可增删的列表，每次保存都把完整名单发回来 —— 追加式接口会让「移除」
            // 变成一次协议变更，而这只是一个设置项。
            //
            // 空名单直接拒绝：名单是安全边界，清空它的唯一效果是让所有应用都可被
            // 操作，而用户点「移除」时想删的是某一个包，不是「一个都不保护」。
            "phoneProtectedSet" -> {
                val packages = call.argument<List<*>>("packages")?.filterIsInstance<String>() ?: emptyList()
                if (packages.none { it.contains('.') }) {
                    result.error(
                        "phone-protected-empty",
                        "受保护名单不能为空：至少保留一个应用（系统设置、安装器与支付类默认在内）",
                        null,
                    )
                } else {
                    try {
                        PhoneSettings.update(context, protectedApps = packages)
                        result.success(PhoneSettings.status(context))
                    } catch (e: IllegalArgumentException) {
                        result.error("phone-protected", e.message ?: "名单无效", null)
                    } catch (e: Exception) {
                        result.error("phone-protected", "写入受保护名单失败：${e.message}", null)
                    }
                }
            }

            // ── 录屏授权（截图方式 projection-*）──────────────────────────
            //
            // 三个方法都只碰「保持授权」这条会话链路；`projection-each` 不需要
            // 页面上有按钮 —— 它每次截图自己弹框。状态里 `active` 是进程内真值，
            // 页面据此显示「已授权 / 未授权」并切换按钮，而不是自己记一个猜的值。
            "screenCaptureStatus" -> result.success(screenCaptureStatus())

            // 点「立即授权」：起透明 Activity 弹系统框 → 前台服务 → projection，
            // 全程可能几十秒（用户在别的应用里点同意），所以放在 io 线程，
            // 结果回主线程。主线程等会 ANR。
            "screenCaptureStart" -> io.execute {
                try {
                    ScreenCaptureManager.startSession(context)
                    main.post { result.success(screenCaptureStatus()) }
                } catch (e: ScreenCaptureException) {
                    main.post { result.error(e.code, e.message, null) }
                } catch (e: Exception) {
                    main.post {
                        result.error(
                            "projection-failed",
                            "开启录屏授权失败：${e.javaClass.simpleName}: ${e.message}",
                            null,
                        )
                    }
                }
            }

            "screenCaptureStop" -> {
                ScreenCaptureManager.stopSession()
                result.success(screenCaptureStatus())
            }

            // ── 虚拟屏（需要 shell 通道） ────────────────────────────────────
            //
            // 这一组方法的存在前提是「纯无障碍做不到」—— 那是平台限制，不是本轮偷懒：
            // 把第三方应用启动到副屏、向副屏注入输入都只能走 shell（见 ShellChannel）。
            // 所以第一个方法是 shellStatus：没有通道时页面显示两条配置引导，而不是
            // 一排点了没反应的按钮。

            "shellStatus" -> result.success(ShellChannelRegistry.status(context))

            // 授权：先发请求，再等结果（最多 60s）。返回的是**等待之后**的状态，
            // UI 不需要自己轮询，也不会出现「点了同意但仍显示未授权」。
            "shizukuRequest" -> scope.launch {
                val channel = ShellChannelRegistry.shizuku(context)
                if (!channel.requestPermission(MainActivity.SHIZUKU_REQUEST)) {
                    val snapshot = ShellChannelRegistry.status(context).toMutableMap()
                    snapshot["error"] = "没有检测到 Shizuku 服务：先安装并启动 Shizuku（可用无线调试启动它）"
                    result.success(snapshot)
                    return@launch
                }
                ShellChannelRegistry.awaitShizukuPermission(context, SHIZUKU_WAIT_MS)
                ShellChannelRegistry.notifyChanged(context)
                result.success(ShellChannelRegistry.status(context))
            }

            // 无线调试配对。两步（配对 → 连接）都在原生侧做完才回，中间失败会带
            // 上「是哪一步失败」—— 配对端口与连接端口不同，用户最容易填错的就是它。
            "adbPair" -> {
                val code = call.argument<String>("code") ?: ""
                val pairPort = call.argument<Int>("pairPort") ?: 0
                val connectPort = call.argument<Int>("connectPort") ?: 0
                scope.launch {
                    try {
                        ShellChannelRegistry.adb(context).pair(pairPort, connectPort, code)
                        ShellChannelRegistry.notifyChanged(context)
                        result.success(ShellChannelRegistry.status(context))
                    } catch (e: VirtualScreenException) {
                        result.error(e.code, e.message, null)
                    } catch (e: ShellUnavailableException) {
                        result.error(e.code, e.message, null)
                    } catch (e: IllegalArgumentException) {
                        result.error("adb-pair", e.message ?: "配对参数不合法", null)
                    } catch (e: Exception) {
                        result.error("adb-pair", e.message ?: e.javaClass.simpleName, null)
                    }
                }
            }

            // 断开并清空配对状态。换端口 / 关掉无线调试后重来用的。
            "adbReset" -> scope.launch {
                ShellChannelRegistry.adb(context).reset()
                ShellChannelRegistry.notifyChanged(context)
                result.success(ShellChannelRegistry.status(context))
            }

            // 应用选择器的数据源。与 phone_apps 工具同一个来源，受保护应用不会出现。
            "phoneApps" -> result.success(appsForPicker())

            // 打开小窗。返回真实的 display 信息（含走通的路径），页面据此显示
            // 「public / private」—— 私有屏可能只有黑帧，用户得知道这一点。
            "virtualOpen" -> {
                val identifier = call.argument<String>("app") ?: ""
                val width = call.argument<Int>("width") ?: VirtualScreenManager.DEFAULT_WIDTH
                val height = call.argument<Int>("height") ?: VirtualScreenManager.DEFAULT_HEIGHT
                val dpi = call.argument<Int>("dpi") ?: VirtualScreenManager.DEFAULT_DPI
                scope.launch {
                    try {
                        val pkg = PhoneAppLauncher.resolve(context, identifier)
                            ?: throw VirtualScreenException(
                                "phone-app-not-found",
                                "找不到可启动的应用「$identifier」：先在列表里选一个（受保护应用不会出现在列表里）",
                            )
                        VirtualScreenManager.open(context, pkg, width, height, dpi)
                        result.success(screenInfo())
                    } catch (e: VirtualScreenException) {
                        result.error(e.code, e.message, null)
                    } catch (e: Exception) {
                        result.error("virtual-open", e.message ?: e.javaClass.simpleName, null)
                    }
                }
            }

            "virtualClose" -> {
                VirtualScreenManager.close()
                result.success(true)
            }

            // 当前小窗状态。`hasFrame=false` 是重要信息：应用起来了但还没画第一帧，
            // 或者私有屏根本没有内容 —— 用户据此判断「等一等」还是「换 Shizuku」。
            "virtualStatus" -> result.success(
                VirtualScreenManager.current()?.let { screenInfo() }
                    ?: mapOf("open" to false),
            )

            "virtualTap" -> scope.launch {
                try {
                    val x = requireFloat(call, "x")
                    val y = requireFloat(call, "y")
                    requireScreen().tap(x, y)
                    result.success(mapOf("x" to x.toInt(), "y" to y.toInt()))
                } catch (e: VirtualScreenException) {
                    result.error(e.code, e.message, null)
                }
            }

            "virtualSwipe" -> scope.launch {
                try {
                    val screen = requireScreen()
                    val x1 = requireFloat(call, "x1")
                    val y1 = requireFloat(call, "y1")
                    val x2 = requireFloat(call, "x2")
                    val y2 = requireFloat(call, "y2")
                    val duration = call.argument<Int>("durationMs") ?: 300
                    screen.swipe(x1, y1, x2, y2, duration)
                    result.success(mapOf("durationMs" to duration))
                } catch (e: VirtualScreenException) {
                    result.error(e.code, e.message, null)
                }
            }

            // 小窗里由**用户自己**输入文本。与工具侧走同一套判断：
            // ASCII 走 `input --display`；中文/引号类交给内置的 DSH 输入法提交
            // （`input text` 的 KeyCharacterMap 送不进中文）。
            // 这一条以前是「中文一律拒绝」，现在与 phone_text / virtual_text 对齐。
            "virtualText" -> scope.launch {
                val text = call.argument<String>("text") ?: ""
                try {
                    if (text.isEmpty()) {
                        result.error("virtual-bad-args", "text 不能为空", null)
                        return@launch
                    }
                    if (VirtualScreen.isShellSafe(text)) {
                        requireScreen().text(text)
                    } else {
                        ai.dsh.harness.phone.PhoneIme.commit(context, text)
                    }
                    result.success(true)
                } catch (e: VirtualScreenException) {
                    result.error(e.code, e.message, null)
                } catch (e: ai.dsh.harness.phone.PhoneImeException) {
                    // ime-unavailable / ime-commit-timeout 原样回给 UI：小窗页面要把
                    // 「去启用 DSH 输入法」或「先点一下输入框」显示出来。
                    result.error(e.code, e.message, null)
                } catch (e: ai.dsh.harness.shell.ShellUnavailableException) {
                    result.error(e.code, e.message, null)
                }
            }

            "virtualKey" -> scope.launch {
                try {
                    requireScreen().key(call.argument<String>("key") ?: "")
                    result.success(true)
                } catch (e: VirtualScreenException) {
                    result.error(e.code, e.message, null)
                }
            }

            // 截图：把最近一帧（颜色已校正）写进「图片」。这是**小窗自己的**画面，
            // 不是整块屏幕 —— 与 phone_screenshot 的区别要在这里说清楚。
            "virtualScreenshot" -> scope.launch {
                val screen = VirtualScreenManager.current()
                if (screen == null) {
                    result.error("virtual-not-open", "还没有打开小窗，没有可截取的画面", null)
                    return@launch
                }
                val png = screen.capturePng()
                if (png == null) {
                    result.error("virtual-no-frame", "小窗还没有画出第一帧，等一会儿再截", null)
                    return@launch
                }
                try {
                    val name = "dsh-virtual-${SimpleDateFormat("yyyyMMdd-HHmmss", Locale.US).format(Date())}.png"
                    val saved = savePngFile(png, name)
                    result.success(
                        mapOf(
                            "path" to saved,
                            "bytes" to png.size,
                            "width" to screen.width,
                            "height" to screen.height,
                        ),
                    )
                } catch (e: Exception) {
                    result.error("virtual-screenshot", e.message ?: e.javaClass.simpleName, null)
                }
            }

            // ── 首启权限引导 ───────────────────────────────────────────────
            //
            // 一次读完三项。三项都必须**现查**：无障碍是系统服务的状态、通知是用户
            // 可能刚在别的页面改过的开关、电池优化是每个应用一条的白名单。缓存任何
            // 一项，用户从系统页回来看到的都是旧值。
            "permissionStatus" -> result.success(
                mapOf(
                    "supported" to true,
                    // 只用于分支（33+ 请求运行时权限 / 28-32 跳设置页），不显示。
                    "sdkInt" to Build.VERSION.SDK_INT,
                    "notification" to notificationsEnabled(),
                    "a11y" to PhoneSettings.isAccessibilityEnabled(context),
                    "batteryUnrestricted" to batteryUnrestricted(),
                )
            )

            // API 33+ 的运行时权限请求。只能由 Activity 发（`requestPermissions`
            // 是 Activity 的方法），所以这里要拿 [MainActivity.current]。
            //
            // 结果是**不等**的：系统授权框是异步的，用户在框里点完，Activity 会
            // resume，Dart 侧靠 `didChangeAppLifecycleState` 重查状态。这里回
            // 「请求已经发出去了」，不回「用户授没授权」—— 后者这个时刻还不存在。
            "requestNotificationPermission" -> {
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
                    // 28-32 没有这个运行时权限，调用方应该走 openNotificationSettings。
                    result.success(false)
                } else {
                    val activity = MainActivity.current()
                    if (activity == null) {
                        result.error("permission", "应用不在前台，无法弹系统授权框；请回到应用后重试", null)
                    } else if (activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
                        PackageManager.PERMISSION_GRANTED
                    ) {
                        result.success(true)
                    } else {
                        activity.requestPermissions(
                            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                            MainActivity.NOTIFICATION_REQUEST,
                        )
                        result.success(true)
                    }
                }
            }

            // 电池优化白名单。`ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` 会直接
            // 弹一个系统确认框（需要清单里的 REQUEST_IGNORE_BATTERY_OPTIMIZATIONS）；
            // 少数 ROM 只提供列表页，再退就退到应用详情页。
            "openBatteryOptimizationSettings" -> {
                val sent = startFirstAvailable(
                    Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS)
                        .setData(Uri.parse("package:${context.packageName}")),
                    Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS),
                    appDetailsIntent(),
                )
                if (sent) {
                    result.success(true)
                } else {
                    result.error(
                        "permission",
                        "这台设备没有电池优化设置页，也打不开应用详情页；请到「系统设置 → 电池 → 应用耗电管理」里手动允许后台活动",
                        null,
                    )
                }
            }

            // ── 完整 ICU 数据（可选下载，不进 APK）────────────────────────
            //
            // 四个方法：读状态 / 开始 / 删除 / 取消。安装是后台任务（12.8 MB 下载 +
            // 33 MB 解包，几十秒到几分钟），所以这里**立刻回**当前状态，进度由 Dart
            // 侧轮询 icuStatus —— 与 screenCaptureStart 那种「阻塞到有结论」不同：
            // 这条链路要能在下载中显示百分比并允许取消，阻塞式回包做不到。
            //
            // 真实落地在 `:harness` 模块的 `ai.dsh.harness.icu.IcuData`：它自己管
            // 线程、临时文件与校验，这里只做转发（与 LlmConfig / PhoneSettings 同一分工）。
            "icuStatus" -> result.success(IcuData.status(context))

            "icuInstall" -> {
                // false = 已经在跑，或已装好且校验通过。两种都不是错误：用户连点两次
                // 不该看到红字，UI 按 status 里的 phase 显示现状即可。
                IcuData.install(context)
                result.success(IcuData.status(context))
            }

            // 删除要落盘（删 33 MB），放 io 线程；删不掉必须回可读原因 —— 静默失败
            // 会让用户以为删了，转头发现运行时还在用全量数据。
            "icuRemove" -> io.execute {
                val removed = IcuData.remove(context)
                val snapshot = IcuData.status(context)
                main.post {
                    if (removed) {
                        result.success(snapshot)
                    } else {
                        result.error(
                            "icu-remove",
                            "删除失败：文件可能正被运行时占用，先停止运行时再试",
                            null,
                        )
                    }
                }
            }

            "icuCancel" -> result.success(
                linkedMapOf(
                    "cancelled" to IcuData.cancel(),
                    "status" to IcuData.status(context),
                ),
            )

            // ── 轻量版 Linux 沙箱（可选下载的 Debian rootfs + PRoot）──────────
            //
            // 四个方法，风格与 ICU 相同：状态/安装立刻回当前快照，进度由 Dart 侧
            // 轮询 sandboxStatus；取消与删除落盘（删 27 MB + 解压树）放 io 线程。
            // 真实实现在 `:harness` 的 `ai.dsh.harness.sandbox.SandboxManager`。
            "sandboxStatus" -> result.success(SandboxManager.status(context))

            "sandboxInstall" -> {
                // false = 已经在跑或已就绪，不是错误；UI 按 status 的 phase 显示。
                SandboxManager.install(context)
                result.success(SandboxManager.status(context))
            }

            // 「Linux 沙箱安装」页：准备基础环境 → 读版本目录 → 按勾选逐个装。
            // 三个方法都立刻回快照（真正的下载/解压/apt 在 :harness 的后台线程），
            // 进度继续由 Dart 侧轮询 sandboxStatus。校验失败不抛异常：原因写在
            // status 的 error 字段里，UI 直接显示。
            "sandboxPrepare" -> {
                SandboxManager.prepare(context)
                result.success(SandboxManager.status(context))
            }

            "sandboxCatalog" -> result.success(
                linkedMapOf(
                    "ok" to true,
                    "packages" to SandboxManager.catalog(context),
                ),
            )

            "sandboxStartInstall" -> {
                val args = call.arguments as? Map<*, *> ?: emptyMap<Any?, Any?>()
                val selections = sandboxSelections(args["packages"])
                SandboxManager.startInstall(context, selections)
                result.success(SandboxManager.status(context))
            }

            "sandboxRemove" -> io.execute {
                try {
                    val removed = SandboxManager.remove(context)
                    val snapshot = SandboxManager.status(context)
                    main.post {
                        if (removed) {
                            result.success(linkedMapOf("removed" to true, "status" to snapshot))
                        } else {
                            result.error(
                                "sandbox-remove",
                                "删除失败：沙箱目录仍存在（可能正被占用，先停止终端与运行时再试）",
                                null,
                            )
                        }
                    }
                } catch (e: Throwable) {
                    val message = e.message ?: e.javaClass.simpleName
                    main.post {
                        result.error("sandbox-remove", "删除失败：$message", null)
                    }
                }
            }

            "sandboxCancel" -> result.success(
                linkedMapOf(
                    "cancelled" to SandboxManager.cancel(),
                    "status" to SandboxManager.status(context),
                ),
            )

            // ── 沙箱配置（沙箱设置页的后端）────────────────────────────────
            //
            // get 直接回五个配置字段（含默认合并）；set 校验/保存 JSON，并立即
            // 写 env 文件（给 C 垫片）与应用到已安装的 rootfs。磁盘应用失败不抛
            // 通道异常，作为 applyWarning 字段带回（配置本身保存成功）。
            "sandboxGetConfig" -> result.success(SandboxConfig.get(context))

            "sandboxSetConfig" -> {
                val args = call.arguments as? Map<*, *> ?: emptyMap<Any?, Any?>()
                try {
                    result.success(SandboxConfig.set(context, args))
                } catch (e: Throwable) {
                    result.success(
                        linkedMapOf(
                            "ok" to false,
                            "error" to "保存沙箱配置失败：${e.message ?: e.javaClass.simpleName}",
                        ),
                    )
                }
            }

            // ── 沙箱文件浏览（工作区 / 沙箱 rootfs / 手机存储）──────────────
            //
            // 六个方法都回普通 Map（{ok:true,...} / {ok:false,error:"中文原因"}），
            // 不抛 PlatformException。目录遍历/读文件/递归删除可能很慢，全部落 io
            // 线程；回包在主线程，且每条调用只回一次。
            "sandboxFsList" -> sandboxFs(call, result) { args ->
                SandboxFs.list(context, argString(args, "root"), argString(args, "path"))
            }

            "sandboxFsRead" -> sandboxFs(call, result) { args ->
                SandboxFs.read(context, argString(args, "root"), argString(args, "path"))
            }

            "sandboxFsStat" -> sandboxFs(call, result) { args ->
                SandboxFs.stat(context, argString(args, "root"), argString(args, "path"))
            }

            "sandboxFsMkdir" -> sandboxFs(call, result) { args ->
                SandboxFs.mkdir(
                    context,
                    argString(args, "root"),
                    argString(args, "parentPath"),
                    argString(args, "name"),
                )
            }

            "sandboxFsRename" -> sandboxFs(call, result) { args ->
                SandboxFs.rename(
                    context,
                    argString(args, "root"),
                    argString(args, "path"),
                    argString(args, "newName"),
                )
            }

            "sandboxFsDelete" -> sandboxFs(call, result) { args ->
                SandboxFs.delete(context, argString(args, "root"), argString(args, "path"))
            }

            // ── 所有文件访问权限（工作区真实路径访问的前提）───────────────
            //
            // 两条实现，按系统版本分：
            //   API 30+：MANAGE_EXTERNAL_STORAGE（系统设置页手动授权）
            //   API < 30：WRITE_EXTERNAL_STORAGE 运行时权限 + manifest 的
            //             requestLegacyExternalStorage（Android 10 走 legacy 存储）
            // 结果形状固定为 {granted, mode, api}；Dart 侧只按 granted 判断，
            // mode 用于文案（去系统设置页 vs 弹权限框）。
            "allFilesAccess" -> result.success(allFilesAccessStatus())

            // 发起授权。API 30+ 拉起系统设置页并立刻回 true（是否成功拉起），
            // 授权结果由 Dart 在 resumed 后再查 allFilesAccess；API < 30 弹运行时
            // 权限框，结果在 onRequestPermissionsResult 里回给这里挂起的 result
            // （返回值 = 是否真的授予）。
            "requestAllFilesAccess" -> requestAllFilesAccess(result)

            // ── 工作区目录选择（SAF → 真实路径）─────────────────────────────
            //
            // 回包是一张 map 而不是 error：**取消不是错误**，失败也要把 treeId 带
            // 回去（界面要说清「哪个位置解析不了」）。形状见 [pickDirectory]。
            "pickDirectory" -> pickDirectory(result)

            else -> result.notImplemented()
        }
    }

    // ── 沙箱文件通道辅助 ─────────────────────────────────────────────────

    private fun argString(args: Map<*, *>, key: String): String = args[key] as? String ?: ""

    /**
     * 把 `sandboxStartInstall` 的 `packages` 参数收窄成 `Map<String,String>`。
     *
     * Dart 侧一定传 `Map<String,String>`，但通道参数是不可信输入（null、列表、
     * 嵌套 Map、非字符串值都可能出现）：只保留「键是字符串」的项，值一律转成
     * 字符串（`null` → `""` = 最新版）。校验在 `SandboxManager.startInstall` 里做，
     * 这里只负责类型收窄、**不猜、不抛**。
     */
    private fun sandboxSelections(raw: Any?): Map<String, String> {
        val map = raw as? Map<*, *> ?: return emptyMap()
        val out = LinkedHashMap<String, String>()
        for ((key, value) in map) {
            val id = (key as? String)?.trim() ?: continue
            if (id.isEmpty()) continue
            val version = when (value) {
                null -> ""
                is String -> value.trim()
                // 非字符串版本值（列表/嵌套 Map/数字）忽略该项：不猜版本，也不抛。
                else -> continue
            }
            out[id] = version
        }
        return out
    }

    /**
     * 沙箱文件通道统一执行器：参数转 Map、落 io 线程执行、主线程只回一次。
     * 工作函数本身返回普通 Map；万一抛异常也包成 `{ok:false,error}`，不让通道
     * 异常冒到 Dart 侧。
     */
    private fun sandboxFs(
        call: MethodCall,
        result: MethodChannel.Result,
        work: (Map<*, *>) -> Map<String, Any>,
    ) {
        val args = call.arguments as? Map<*, *> ?: emptyMap<Any?, Any?>()
        io.execute {
            val reply = try {
                work(args)
            } catch (e: Throwable) {
                linkedMapOf(
                    "ok" to false,
                    "error" to "操作失败：${e.message ?: e.javaClass.simpleName}",
                )
            }
            main.post { result.success(reply) }
        }
    }

    // ── 内核层管理 ───────────────────────────────────────────────────────

    /** 所有 kernel* 方法统一在 io 线程执行并回中文错误，绝不把 Java 栈抛给 Dart。 */
    private fun kernelCall(
        call: MethodCall,
        result: MethodChannel.Result,
        work: (Map<*, *>) -> Map<String, Any?>,
    ) {
        val args = call.arguments as? Map<*, *> ?: emptyMap<Any?, Any?>()
        io.execute {
            val reply = try {
                work(args)
            } catch (e: Throwable) {
                linkedMapOf<String, Any?>(
                    "ok" to false,
                    "error" to "内核操作失败：${e.message ?: e.javaClass.simpleName}",
                )
            }
            main.post { result.success(reply) }
        }
    }

    @Volatile
    private var probeCache: Pair<Long, Map<String, Any?>>? = null

    private fun kernelProbe(): Map<String, Any?> {
        val now = System.currentTimeMillis()
        probeCache?.let { (at, cached) ->
            if (now - at < 5 * 60 * 1000L) return cached
        }
        val p = KernelLayerManager.Paths(filesDir)
        val info = LayerInfo.read(p.current)
        return try {
            val jobId = "probe-$now"
            KernelUpdaterService.start(context, jobId, "probe")
            val raw = KernelUpdaterService.awaitResult(File(File(p.staging, jobId), "result.json"), 15_000)
                ?: throw IOException("镜像探测超时（15 秒）")
            val root = org.json.JSONObject(raw)
            val mirrors = root.optJSONArray("mirrors")
            val list = mutableListOf<Map<String, Any?>>()
            val versionUnion = linkedSetOf<String>()
            val fastestTags = mutableMapOf<String, String>()
            if (mirrors != null) {
                for (i in 0 until mirrors.length()) {
                    val m = mirrors.getJSONObject(i)
                    val ok = m.optBoolean("ok")
                    val versions = mutableListOf<String>()
                    val arr = m.optJSONArray("versions")
                    if (arr != null) {
                        for (j in 0 until arr.length()) {
                            val v = arr.optString(j)
                            if (v.isNotEmpty() && !versions.contains(v)) versions.add(v)
                        }
                    }
                    val tags = mutableMapOf<String, String>()
                    val tagObj = m.optJSONObject("distTags")
                    tagObj?.keys()?.forEach { key ->
                        val value = tagObj.optString(key)
                        if (value.isNotEmpty()) tags[key] = value
                    }
                    if (ok) {
                        versionUnion.addAll(versions)
                        if (fastestTags.isEmpty() && tags.isNotEmpty()) fastestTags.putAll(tags)
                    }
                    list.add(linkedMapOf<String, Any?>(
                        "id" to m.optString("id"),
                        "name" to m.optString("name"),
                        "url" to m.optString("url"),
                        "latencyMs" to m.optInt("latencyMs"),
                        "ok" to ok,
                        "error" to (if (m.isNull("error")) null else m.optString("error")),
                        "versions" to versions,
                        "distTags" to tags,
                    ))
                }
            }
            // updater.js 已写好 versions / distTags / cachedAt；缺字段时由 mirrors 兜底推导。
            val versions = root.optJSONArray("versions")?.let { arr ->
                (0 until arr.length()).mapNotNull { arr.optString(it).takeIf { s -> s.isNotEmpty() } }
            }?.takeIf { it.isNotEmpty() } ?: versionUnion.sortedDescending()
            val distTags = root.optJSONObject("distTags")?.let { obj ->
                obj.keys().asSequence().associateWith { obj.optString(it) }
            }?.takeIf { it.isNotEmpty() } ?: fastestTags.toMap()
            linkedMapOf<String, Any?>(
                "ok" to list.any { it["ok"] == true },
                "mirrors" to list,
                "versions" to versions,
                "distTags" to distTags,
                "currentVersion" to info?.dshVersion,
                "currentBuildId" to info?.active,
                "cachedAt" to root.optLong("cachedAt", now),
            ).also { probeCache = now to it }
        } catch (e: Throwable) {
            linkedMapOf<String, Any?>(
                "ok" to false,
                "error" to "镜像探测失败：${e.message ?: e.javaClass.simpleName}",
            )
        }
    }

    /** experimental 版本或降级必须二次确认，避免误把不可启动的层切上来。 */
    private fun experimentalBlocked(version: String?, confirmed: Boolean): String? {
        if (version == null || confirmed) return null
        val catalog = KernelLayerManager.Paths(filesDir).updater
            .let { File(it, "compat.json") }
        if (!catalog.isFile) return null
        return try {
            val versions = org.json.JSONObject(catalog.readText()).optJSONObject("versions")
            val entry = versions?.optJSONObject(version) ?: return null
            if (entry.optString("status") == "experimental") {
                "$version 尚未做真机适配，仅实验性尝试，请确认后再继续"
            } else null
        } catch (e: Exception) {
            null
        }
    }

    private fun queryDisplayName(uri: Uri): String? = try {
        context.contentResolver.query(uri, null, null, null, null)?.use { c ->
            val idx = c.getColumnIndex(android.provider.OpenableColumns.DISPLAY_NAME)
            if (idx >= 0 && c.moveToFirst()) c.getString(idx) else null
        }
    } catch (e: Exception) {
        null
    }

    /** ACTION_OPEN_DOCUMENT 选离线层包；复用目录选择器的 ActivityResult 模式。 */
    private fun pickLayerFile(result: MethodChannel.Result) {
        val activity = MainActivity.current()
        if (activity == null) {
            result.error("no-activity", "应用不在前台，无法弹出文件选择器；请回到应用后重试", null)
            return
        }
        if (pendingLayerPick != null) {
            result.error("pick-busy", "上一次层包选择还没结束", null)
            return
        }
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT)
            .setType("*/*")
            .addCategory(Intent.CATEGORY_OPENABLE)
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        pendingLayerPick = result
        try {
            @Suppress("DEPRECATION")
            activity.startActivityForResult(intent, MainActivity.LAYER_PICK_REQUEST)
        } catch (e: android.content.ActivityNotFoundException) {
            pendingLayerPick = null
            result.error("no-picker", "系统没有可用的文件选择器", null)
        }
    }

    private var pendingLayerPick: MethodChannel.Result? = null

    fun onLayerPicked(resultCode: Int, data: Intent?) {
        val result = pendingLayerPick ?: return
        pendingLayerPick = null
        val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
        result.success(uri?.toString())
    }

    /** 回滚/清理用的宿主实现：不需要 bootCheck。 */
    private inner class RollbackHost : KernelLayerManager.CommitHost {
        override fun availableBytes(): Long =
            runCatching { android.os.StatFs(filesDir.absolutePath).availableBytes }.getOrDefault(0L)
        override fun stopHarness() = HarnessService.stop(context)
        override fun startHarness(runtimeDir: File) = HarnessService.start(context)
        override fun bootCheck(stagingLayer: File, timeoutMs: Long): Boolean = true
        override fun log(line: String) {
            KernelUpdateStatus.appendLog(KernelLayerManager.Paths(filesDir).log, line)
        }
    }

    // ── 目录选择器 ───────────────────────────────────────────────────────

    /** 进行中的选择（同一时刻只允许一个：系统选择器本身也是单实例）。 */
    private var pendingPick: MethodChannel.Result? = null

    // ── 所有文件访问权限 ─────────────────────────────────────────────────

    /** API < 30 的运行时权限请求挂起在这里，等 onRequestPermissionsResult 回包。 */
    private var pendingAllFiles: MethodChannel.Result? = null

    /**
     * 当前的全盘文件访问状态。
     *
     * * API ≥ 30：真值是 `Environment.isExternalStorageManager()`（系统设置页的
     *   「所有文件访问权限」开关）；mode=`manager`。
     * * API < 30：真值是 WRITE_EXTERNAL_STORAGE 是否已授予（API 23+ 运行时权限）；
     *   mode=`runtime`。配合 manifest 的 `requestLegacyExternalStorage=true`，
     *   Android 10 上这就是 legacy 存储模型的开关。
     */
    private fun allFilesAccessStatus(): Map<String, Any> {
        val api = Build.VERSION.SDK_INT
        if (api >= Build.VERSION_CODES.R) {
            return linkedMapOf(
                "granted" to Environment.isExternalStorageManager(),
                "mode" to "manager",
                "api" to api,
            )
        }
        val granted = context.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) ==
            PackageManager.PERMISSION_GRANTED
        return linkedMapOf(
            "granted" to granted,
            "mode" to "runtime",
            "api" to api,
        )
    }

    /**
     * 发起授权。
     *
     * API ≥ 30 先拉应用的「所有文件访问权限」设置页
     * （`ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION` + `package:`），少数 ROM
     * 没有这一页时回退到全局列表页。返回 true 只表示「设置页拉起来了」，用户点没点
     * 允许要等它回来后再查 [allFilesAccessStatus]（Dart 侧在 resumed 后查）。
     *
     * API < 30 走 `requestPermissions`，结果异步回到
     * [onAllFilesPermissionResult]，由它 `result.success(是否授予)`。
     */
    private fun requestAllFilesAccess(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val appIntent = Intent(
                Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                Uri.parse("package:${context.packageName}"),
            )
            val sent = startSettingsPage(appIntent) ||
                startSettingsPage(Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION))
            result.success(sent)
            return
        }
        val activity = MainActivity.current()
        if (activity == null) {
            // requestPermissions 是 Activity 的方法；进程里没有 Activity 就发不出去。
            result.success(false)
            return
        }
        if (activity.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            result.success(true)
            return
        }
        if (pendingAllFiles != null) {
            result.error("permission-busy", "上一次「所有文件访问权限」请求还没有结束", null)
            return
        }
        pendingAllFiles = result
        try {
            activity.requestPermissions(
                arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE),
                MainActivity.ALL_FILES_REQUEST,
            )
        } catch (e: Exception) {
            pendingAllFiles = null
            Log.w("HostChannel", "requestPermissions(WRITE_EXTERNAL_STORAGE) failed", e)
            result.success(false)
        }
    }

    /** 打开一个系统设置页；拉不起来（ActivityNotFoundException 等）返回 false。 */
    private fun startSettingsPage(intent: Intent): Boolean {
        val activity = MainActivity.current()
        return try {
            if (activity != null) {
                activity.startActivity(intent)
            } else {
                context.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            }
            true
        } catch (e: Exception) {
            Log.w("HostChannel", "cannot open ${intent.action}", e)
            false
        }
    }

    /** `onRequestPermissionsResult` 的转发点（MainActivity 只转 ALL_FILES_REQUEST）。 */
    fun onAllFilesPermissionResult(grantResults: IntArray) {
        val pending = pendingAllFiles ?: return
        pendingAllFiles = null
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        main.post { pending.success(granted) }
    }

    /**
     * 打开系统的目录选择器（`ACTION_OPEN_DOCUMENT_TREE`）。
     *
     * 为什么不直接用 SAF 的 `content://`：DSH 侧要的是**真实路径**（会话 `cwd`、
     * 终端 `cd`、fs 工具、ripgrep 全按路径工作），Android 的 SAF 只给 URI。
     * 所以选完还得把 treeId 换算成挂载点下的路径 —— 那一步在
     * [TreePaths]（纯函数，有单测），这里只负责拿到 treeId 并验一遍可读写。
     *
     * 三条 flag 都要：
     * * `GRANT_READ/WRITE_URI_PERMISSION`：让本次会话能读能写（选择器默认只给读）；
     * * `GRANT_PERSISTABLE`：重启后仍有效（我们其实用路径，但保留它能避免
     *   「选完过了几秒系统收回授权」这类时序问题）；
     * * `GRANT_PREFIX`：整个子树，不只是根那一个 URI。
     *
     * 回包形状：
     * ```
     * {ok:true,  path:"/storage/emulated/0/Documents/foo", treeId:"primary:Documents/foo",
     *            volume:"primary", relative:"Documents/foo", persisted:true}
     * {ok:false, cancelled:true}                                   // 用户按了返回
     * {ok:false, cancelled:false, treeId:"…", reason:"path-unresolvable", message:"…"}
     * ```
     */
    private fun pickDirectory(result: MethodChannel.Result) {
        val activity = MainActivity.current()
        if (activity == null) {
            result.error("no-activity", "应用不在前台，无法弹出目录选择器；请回到应用后重试", null)
            return
        }
        if (pendingPick != null) {
            result.error("pick-busy", "上一次目录选择还没结束", null)
            return
        }
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).addFlags(
            Intent.FLAG_GRANT_READ_URI_PERMISSION or
                Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                Intent.FLAG_GRANT_PREFIX_URI_PERMISSION,
        )
        pendingPick = result
        try {
            @Suppress("DEPRECATION")
            activity.startActivityForResult(intent, MainActivity.DIRECTORY_PICK_REQUEST)
        } catch (e: android.content.ActivityNotFoundException) {
            pendingPick = null
            result.error(
                "no-documents-app",
                "这台设备没有文件管理器（缺少系统的「文件」应用），无法选择目录",
                null,
            )
        }
    }

    /**
     * 选择器的回包（由 [MainActivity.onActivityResult] 转进来）。
     *
     * 只有一条硬规则：**必须恰好回一次**。所以先把 `pendingPick` 取走再干活，
     * 任何中途失败都走 `result.success(failureMap)`，绝不留一个永远不完成的
     * Future（那会让 Dart 侧停在转圈上，又没有可显示的原因）。
     */
    fun onDirectoryPicked(resultCode: Int, data: Intent?) {
        val result = pendingPick ?: return
        pendingPick = null
        if (resultCode != Activity.RESULT_OK) {
            result.success(linkedMapOf<String, Any>("ok" to false, "cancelled" to true))
            return
        }
        val uri = data?.data
        if (uri == null) {
            result.success(failure("", TreePaths.REASON_INVALID_PATH, "系统没有返回目录", null))
            return
        }
        // 持久化授权是 best-effort：有的 ROM 的 DocumentsProvider 不支持，抛
        // SecurityException。不持久化不影响「用真实路径访问」，所以不因此失败。
        val persisted = try {
            context.contentResolver.takePersistableUriPermission(
                uri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
            )
            true
        } catch (e: Exception) {
            Log.i("HostChannel", "takePersistableUriPermission failed: ${e.javaClass.simpleName}")
            false
        }

        val treeId = try {
            DocumentsContract.getTreeDocumentId(uri)
        } catch (e: Exception) {
            Log.w("HostChannel", "getTreeDocumentId failed", e)
            ""
        }
        @Suppress("DEPRECATION")
        val primaryRoot = Environment.getExternalStorageDirectory()?.absolutePath ?: ""
        val mapped = TreePaths.map(treeId, primaryRoot, storageVolumes())
        val path = mapped.path
        if (path == null) {
            result.success(failure(treeId, mapped.reason, mapped.detail, persisted))
            return
        }

        // 映射只是字符串推导；能不能真的读写是文件系统的事实，必须当场问它。
        val dir = File(path)
        val readable = dir.canRead()
        val writable = dir.canWrite()
        val isDir = dir.isDirectory
        if (!readable || !writable || !isDir) {
            val why = when {
                !isDir -> "这个位置不是一个目录"
                !readable -> "应用读不了这个目录"
                else -> "应用没有这个目录的写权限"
            }
            result.success(
                failure(
                    treeId,
                    TreePaths.REASON_UNRESOLVABLE,
                    // 用户看到的那句话：说清「为什么」+「怎么做」。Android 10 起应用
                    // 沙箱（scoped storage）不允许用真实路径访问共享存储，选哪儿都
                    // 一样 —— 所以这里直接指向可用的落点，而不是让用户再试一次。
                    "该位置无法被应用直接访问（$why），请选择内部存储下的目录",
                    persisted,
                    extra = mapOf("path" to path, "readable" to readable, "writable" to writable),
                ),
            )
            return
        }

        result.success(
            linkedMapOf<String, Any>(
                "ok" to true,
                "cancelled" to false,
                "path" to path,
                "treeId" to mapped.treeId,
                "volume" to mapped.volume,
                "relative" to mapped.relative,
                "persisted" to persisted,
                "message" to mapped.detail,
            ),
        )
    }

    /** 失败回包。字段与成功回包同构，`ok=false` + `reason` 区分。 */
    private fun failure(
        treeId: String,
        reason: String,
        message: String,
        persisted: Boolean?,
        extra: Map<String, Any> = emptyMap(),
    ): Map<String, Any> {
        val map = linkedMapOf<String, Any>(
            "ok" to false,
            "cancelled" to false,
            "treeId" to treeId,
            "reason" to reason,
            "message" to message,
        )
        if (persisted != null) map["persisted"] = persisted
        map.putAll(extra)
        return map
    }

    /**
     * 已挂载的卷：`StorageVolume.getUuid()` → 挂载点。
     *
     * `getDirectory()` 在 API 30 才有，30 以下只能按 `/storage/<uuid>` 的约定试
     * 一下（存在才收）。取 UUID 需要存储权限的时代已经过去，但仍可能抛
     * SecurityException（个别 ROM），所以整段包在 runCatching 里 —— 少一个卷的
     * 后果是「那个位置报 unknown-volume」，比崩在这里好。
     */
    private fun storageVolumes(): Map<String, String> {
        val out = LinkedHashMap<String, String>()
        val manager = context.getSystemService(Context.STORAGE_SERVICE) as? StorageManager
            ?: return out
        val volumes = try {
            manager.storageVolumes
        } catch (e: Exception) {
            Log.w("HostChannel", "cannot list storage volumes", e)
            return out
        }
        for (volume in volumes) {
            val uuid = try {
                volume.uuid
            } catch (e: Exception) {
                null
            }
            if (uuid.isNullOrEmpty()) continue
            val fromApi = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                try {
                    volume.directory?.absolutePath
                } catch (e: Exception) {
                    null
                }
            } else {
                null
            }
            val conventional = File("/storage/$uuid").takeIf { it.isDirectory }?.absolutePath
            val path = fromApi ?: conventional ?: continue
            out[uuid] = path
        }
        return out
    }

    // ── 虚拟屏辅助 ───────────────────────────────────────────────────────

    /**
     * 应用选择器的数据。
     *
     * 走 [PhoneAppLauncher.apps]（同一个来源、同一份受保护名过滤），只把 JSON 转成
     * Dart 能直接用的 `List<Map>`。空列表**不是**「没装应用」而是「系统不让我看」，
     * 所以把原生的 note 也带回去，页面能显示真实原因。
     */
    private fun appsForPicker(): Map<String, Any> {
        val json = PhoneAppLauncher.apps(context)
        val array = json.optJSONArray("apps")
        val out = ArrayList<Map<String, String>>(array?.length() ?: 0)
        if (array != null) {
            for (i in 0 until array.length()) {
                val entry = array.optJSONObject(i) ?: continue
                val pkg = entry.optString("package", "")
                if (pkg.isEmpty()) continue
                out.add(linkedMapOf("name" to entry.optString("name", pkg), "package" to pkg))
            }
        }
        return linkedMapOf(
            "apps" to out,
            "count" to out.size,
            "truncated" to json.optBoolean("truncated", false),
            "note" to json.optString("note", ""),
        )
    }

    /**
     * 「保持录屏授权」的状态。
     *
     * `active` 只有进程内真值一个来源（`ScreenCaptureManager`）：MediaProjection
     * 是进程内对象，无法从别处查询，也不该在 Dart 侧另存一份 —— 那会出现
     * 「页面显示已授权、截图报 projection-session-inactive」的矛盾。
     */
    private fun screenCaptureStatus(): Map<String, Any> = linkedMapOf(
        "supported" to (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP),
        "active" to ScreenCaptureManager.isSessionActive(),
        "sdkInt" to Build.VERSION.SDK_INT,
    )

    /** 当前小窗的公开信息。没有小窗时只有 `open=false`。 */
    private fun screenInfo(): Map<String, Any> {
        val screen = VirtualScreenManager.current() ?: return linkedMapOf("open" to false)
        return linkedMapOf(
            "open" to true,
            "package" to screen.packageName,
            "displayId" to screen.displayId,
            "width" to screen.width,
            "height" to screen.height,
            "dpi" to screen.dpi,
            "displayPath" to if (screen.publicDisplay) "public" else "private",
            "hasFrame" to screen.hasFrame(),
            "diagnostics" to VirtualScreenManager.diagnostics(),
        )
    }

    private fun requireScreen(): VirtualScreen =
        VirtualScreenManager.current()
            ?: throw VirtualScreenException("virtual-not-open", "还没有打开小窗：先选一个应用点「打开小窗」")

    private fun requireFloat(call: MethodCall, key: String): Float {
        val value = call.argument<Double>(key)
            ?: throw VirtualScreenException("virtual-bad-args", "缺少坐标参数 $key")
        if (value.isNaN() || value.isInfinite()) {
            throw VirtualScreenException("virtual-bad-args", "坐标参数 $key 不是有效数字")
        }
        return value.toFloat()
    }

    /**
     * 把 PNG 写进「图片」，返回展示用路径。
     *
     * 与 [saveLogFile] 同一个思路（API 29+ 走 MediaStore，28 落应用外部目录），
     * 只是落到 `Pictures` 而不是 `Downloads`：截图是图片，用户在相册里找它，
     * 而不是在下载目录里找。
     */
    private fun savePngFile(bytes: ByteArray, name: String): String {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val resolver = context.contentResolver
            val pending = ContentValues().apply {
                put(MediaStore.Images.Media.DISPLAY_NAME, name)
                put(MediaStore.Images.Media.MIME_TYPE, "image/png")
                put(MediaStore.Images.Media.RELATIVE_PATH, "$PICTURES_SUBDIR/")
                put(MediaStore.Images.Media.IS_PENDING, 1)
            }
            val uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, pending)
                ?: throw IOException("系统没有为「图片」返回可写位置")
            try {
                resolver.openOutputStream(uri)?.use {
                    it.write(bytes)
                    it.flush()
                } ?: throw IOException("打不开刚创建的图片文件")
                resolver.update(
                    uri,
                    ContentValues().apply { put(MediaStore.Images.Media.IS_PENDING, 0) },
                    null,
                    null,
                )
            } catch (e: Exception) {
                runCatching { resolver.delete(uri, null, null) }
                throw e
            }
            return "$PICTURES_DISPLAY/$name"
        }
        val base = context.getExternalFilesDir(Environment.DIRECTORY_PICTURES)
            ?: throw IOException("这台设备没有可用的外部存储")
        val dir = File(base, "DSH Android")
        if (!dir.isDirectory && !dir.mkdirs()) throw IOException("建不了目录：${dir.absolutePath}")
        val file = File(dir, name)
        file.writeBytes(bytes)
        return file.absolutePath
    }

    /** 通知是否**会显示**。
     *
     * 用 `areNotificationsEnabled`（API 24+）而不是只看 `POST_NOTIFICATIONS`：
     * 它同时覆盖运行时权限（33+）、用户在设置里关掉的本应用通知、以及全局关闭。
     * 只有它才是「用户到底会不会看到那条常驻通知」的答案。
     */
    private fun notificationsEnabled(): Boolean {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            ?: return false
        return manager.areNotificationsEnabled()
    }

    /** 是否已排除电池优化。查不到（ROM 裁掉 PowerManager 的能力）按「未允许」处理。 */
    private fun batteryUnrestricted(): Boolean {
        val power = context.getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return false
        return try {
            power.isIgnoringBatteryOptimizations(context.packageName)
        } catch (e: Exception) {
            Log.w("HostChannel", "cannot query battery optimization state", e)
            false
        }
    }

    /** 应用详情页：几乎所有 ROM 都有，是每一条系统跳转的最后一层兜底。 */
    private fun appDetailsIntent(): Intent =
        Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
            .setData(Uri.parse("package:${context.packageName}"))

    /**
     * 依次尝试几个 Intent，返回是否有一个真的启动了。
     *
     * 不在这里 `catch` 后立刻放弃：不同 ROM 缺的是不同的页面（有的没有无障碍页、
     * 有的没有电池优化页），所以调用方按「最具体 → 最通用」排好顺序，这里只负责
     * 逐个试。全部失败返回 false，由调用方给可读错误 —— 静默吞掉等于「点了没反应」。
     */
    private fun startFirstAvailable(vararg intents: Intent): Boolean {
        for (intent in intents) {
            try {
                context.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                return true
            } catch (e: Exception) {
                Log.w("HostChannel", "cannot start ${intent.action}", e)
            }
        }
        return false
    }

    private fun pollEndpoint(timeoutMs: Long): Map<String, Any>? {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            val ep = readEndpoint()
            if (ep != null) return ep
            // 80 ms: fast enough that a warm start feels instant, slow enough
            // that a 30 s timeout costs 375 stats instead of 30 000.
            Thread.sleep(80)
        }
        return null
    }

    /**
     * 等到「真的能用」，而不是等到「文件出现」，也不是等到「文件里有 running」。
     *
     * 就绪条件必须同时满足三条：
     *   1. state = running；
     *   2. endpoint 可读；
     *   3. **这一对记录是本次等待开始之后写的**（status 的 updatedAt、endpoint
     *      的 mtime 都不早于 `waitStartedAt - 容差`）。
     *
     * 第三条是 0.1.18 真机事故的根因修复。覆盖安装、或服务进程被系统重启之后
     * `filesDir` 不会清空：上一轮的 `status.json`（state=running）和上一轮的
     * `harness.endpoint.json`（**旧 token**）都还在。新 node 进程要十几秒才写
     * 自己的 endpoint，而第 0 次循环就同时读到了这两份残留 —— 于是把「旧
     * running + 旧 token」当成就绪返回，Flutter 拿旧 token 连**新** socket，
     * 被 `bridge-server.mjs` 的 `tokenMatches` 拒掉。
     *
     * 失败则立刻返回，不让用户对着进度条干等超时；但同样只认本次写的失败。
     *
     * 返回 `{status: <状态文件内容|null>, endpoint: <endpoint|null>}`：两端都
     * 原样带回，Dart 侧不猜原因，只把 status 显示给用户。
     */
    private fun awaitReady(timeoutMs: Long): Map<String, Any?> {
        val waitStartedAt = System.currentTimeMillis()
        val deadline = waitStartedAt + timeoutMs
        val freshAfter = waitStartedAt - STALE_TOLERANCE_MS
        while (true) {
            val status = readStatus()
            val endpoint = readEndpoint()
            val state = status?.get("state") as? String
            // 「上次运行」留下的记录不能当成本次结果：用户点过停止、上一次崩了
            // 之后重启 App、或者服务进程被系统重启过，都会留下旧文件。只认本次
            // 等待开始之后写的那一份（文件里没有时间戳时按旧记录处理）。
            val updatedAt = (status?.get("updatedAt") as? Long) ?: 0L
            val statusFresh = updatedAt >= freshAfter
            if (state == HarnessStatus.STATE_RUNNING &&
                endpoint != null &&
                statusFresh &&
                endpointIsFresh(updatedAt, freshAfter)
            ) {
                return mapOf("status" to status, "endpoint" to endpoint)
            }
            if (state == HarnessStatus.STATE_FAILED && statusFresh) {
                return mapOf("status" to status, "endpoint" to endpoint)
            }
            if (System.currentTimeMillis() >= deadline) {
                return mapOf("status" to status, "endpoint" to endpoint)
            }
            // 120 ms 与 waitEndpoint 的 80 ms 同量级：首帧之后 UI 只关心秒级变化。
            Thread.sleep(120)
        }
    }

    /**
     * endpoint 有没有 updatedAt，用文件 mtime 与 status 的 updatedAt 对齐。
     *
     * 时间顺序是确定的：service 写 `running` 在 node 进程起来之后、`listen`
     * 之前；Node 在 listen 成功后写 endpoint —— 正常启动里 endpoint 只会比
     * status 新，所以「不早于 status 的 updatedAt（减去容差）」就是「同一个
     * 运行时写的」。
     *
     * 幂等启动（服务已经在跑，`startHarness` 不重写 node）是唯一会让 endpoint
     * 比 status 旧的情形；配套的 `HarnessService.refreshRunningStatus` 会把两个文件的
     * 时间戳一起拉到 now，所以这个不变量在那条路上也成立。两处必须一起看。
     */
    private fun endpointIsFresh(statusUpdatedAt: Long, freshAfter: Long): Boolean {
        if (!endpoint.exists()) return false
        val mtime = endpoint.lastModified()
        if (mtime <= 0L) return false
        if (mtime < freshAfter - STALE_TOLERANCE_MS) return false
        return mtime >= statusUpdatedAt - STALE_TOLERANCE_MS
    }

    /**
     * 读状态文件；不存在或读坏了都返回 null。
     *
     * 写侧是 rename 原子替换，理论上看不到半截内容；但读侧仍然选择宽容 ——
     * 一个诊断文件不应该让 host 通道报错，调用方拿到 null 就是「还不知道」。
     */
    private fun readStatus(): Map<String, Any>? {
        if (!statusFile.exists()) return null
        return try {
            val json = JSONObject(statusFile.readText())
            val state = json.optString("state", "")
            if (state.isEmpty()) return null
            mapOf(
                "state" to state,
                "done" to json.optInt("done", -1),
                "total" to json.optInt("total", -1),
                "message" to json.optString("message", ""),
                "updatedAt" to json.optLong("updatedAt", 0L),
            )
        } catch (e: Exception) {
            null
        }
    }

    /**
     * The file is written atomically by the Node side, but a reader can still
     * land between `rename` and the first byte being visible on some filesystems,
     * so a malformed read is treated as "not ready yet" rather than an error.
     */
    private fun readEndpoint(): Map<String, Any>? {
        if (!endpoint.exists()) return null
        return try {
            val json = JSONObject(endpoint.readText())
            val socketPath = json.optString("socket", "")
            val token = json.optString("token", "")
            if (socketPath.isEmpty() || token.isEmpty()) return null
            mapOf(
                "socket" to socketPath,
                "token" to token,
                "pid" to json.optInt("pid", -1),
                "proto" to json.optInt("proto", 1),
            )
        } catch (e: Exception) {
            null
        }
    }

    // ── harness.log 的读与「下载」 ─────────────────────────────────────────
    /**
     * 读 [log]（`filesDir/harness.log`，由 `:harness` 进程写）。
     *
     * [maxChars] > 0：只回尾部这么多字符（UI 每秒读一次，不能整份搬）。
     * [maxChars] <= 0：回全文，但封顶 [MAX_LOG_CHARS]，截断时首行显式说明。
     *
     * 读不到（文件不存在 / IO 错）一律回**空串**：Dart 侧据此走「诊断文本」
     * 兜底 —— 把 "cannot read log: ..." 当成日志内容存下去，用户拿到的是一份
     * 看不出任何状态的文件，比空串更糟。
     */
    private fun readLogText(maxChars: Int): String {
        return try {
            if (!log.exists()) return ""
            val text = log.readText()
            when {
                maxChars == 0 && text.length > MAX_LOG_CHARS -> {
                    val head = "…（日志过长，只保留最后 $MAX_LOG_CHARS 字符 / 全文 ${text.length} 字符）\n"
                    head + text.takeLast(MAX_LOG_CHARS)
                }
                maxChars <= 0 -> text
                text.length > maxChars -> text.takeLast(maxChars)
                else -> text
            }
        } catch (e: Exception) {
            Log.w("HostChannel", "cannot read harness.log", e)
            ""
        }
    }

    /**
     * 把文本写进「下载」，返回**展示用**路径（Dart 原样显示，不自己拼）。
     *
     * API 29+ 走 `MediaStore.Downloads`：落到 `/storage/emulated/0/Download/DSH
     * Android/<name>`，用户在「文件」App 的「下载」里直接看得到，**不需要任何
     * 运行时权限**（Android 10 起 WRITE_EXTERNAL_STORAGE 对公共 Downloads 已无效，
     * 走 MediaStore 才是官方路径）。
     *
     * API 28（minSdk）没有 `MediaStore.Downloads`，退回应用自己的外部下载目录
     * （`getExternalFilesDir(DIRECTORY_DOWNLOADS)`）：同样零权限，路径可读可分享，
     * 代价是卸载 App 会一起删。这种情况下返回**完整绝对路径** —— 那个目录不会
     * 出现在「下载」里，给一个好看的名字只会让人找不到文件。
     *
     * 重名不覆盖：加 ` (1)`、` (2)` 序号（见 [uniqueLogName]）。
     */
    private fun saveLogFile(text: String, requestedName: String): String {
        val name = uniqueLogName(sanitizeLogName(requestedName))
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            writeToPublicDownloads(text, name)
        } else {
            writeToAppDownloads(text, name)
        }
    }

    /** 文件名清洗：去掉路径分隔符与控制字符，限长；没扩展名就退回时间戳名。 */
    private fun sanitizeLogName(requested: String): String {
        val cleaned = requested.trim()
            .replace(Regex("[\\\\/:*?\"<>|\u0000-\u001f]"), "_")
            .take(96)
        return if (cleaned.isEmpty() || !cleaned.contains('.')) defaultLogName() else cleaned
    }

    /**
     * `dsh-log-yyyyMMdd-HHmmss.txt`，**设备本地时区**。
     *
     * 不用 `Instant`/UTC：用户对着「文件」App 里的时间和这份名字对不上，就没法
     * 说清「哪份是刚才那次的」。
     */
    private fun defaultLogName(): String {
        val stamp = SimpleDateFormat("yyyyMMdd-HHmmss", Locale.US).format(Date())
        return "dsh-log-$stamp.txt"
    }

    /** 同目录下已有同名文件就加 ` (n)`；`(1)` 也占用了就继续往后找。 */
    private fun uniqueLogName(base: String): String {
        val dot = base.lastIndexOf('.')
        val stem = if (dot > 0) base.substring(0, dot) else base
        val ext = if (dot > 0) base.substring(dot) else ""
        var candidate = base
        var i = 1
        while (downloadNameTaken(candidate)) {
            candidate = "$stem ($i)$ext"
            i += 1
        }
        return candidate
    }

    private fun downloadNameTaken(name: String): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            return try {
                appDownloadsDir()?.let { File(it, name).exists() } ?: false
            } catch (e: Exception) {
                false
            }
        }
        return try {
            val selection = "${MediaStore.Downloads.DISPLAY_NAME}=? AND ${MediaStore.Downloads.RELATIVE_PATH}=?"
            context.contentResolver.query(
                MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                arrayOf(MediaStore.Downloads._ID),
                selection,
                arrayOf(name, "$DOWNLOAD_SUBDIR/"),
                null,
            )?.use { it.count > 0 } ?: false
        } catch (e: Exception) {
            // 少数 ROM 不支持按 RELATIVE_PATH 过滤。宁可让系统去处理重名，
            // 也不要因为一次查询失败就不让保存。
            Log.w("HostChannel", "MediaStore query for $name failed", e)
            false
        }
    }

    private fun writeToPublicDownloads(text: String, name: String): String {
        val resolver = context.contentResolver
        val pending = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, name)
            put(MediaStore.Downloads.MIME_TYPE, "text/plain")
            put(MediaStore.Downloads.RELATIVE_PATH, "$DOWNLOAD_SUBDIR/")
            put(MediaStore.Downloads.IS_PENDING, 1)
        }
        val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, pending)
            ?: throw IOException("系统没有为「下载」返回可写位置")
        try {
            val out = resolver.openOutputStream(uri) ?: throw IOException("打不开刚创建的下载文件")
            out.use {
                it.write(text.toByteArray(Charsets.UTF_8))
                it.flush()
            }
            // IS_PENDING 清零之前，别的 App（含「文件」App）看不到这个文件。
            resolver.update(uri, ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }, null, null)
        } catch (e: Exception) {
            // 半截文件比没有文件更糟：删掉再抛。
            runCatching { resolver.delete(uri, null, null) }
            throw e
        }
        return "$DOWNLOAD_DISPLAY/$name"
    }

    /** API 28 的落点：`Android/data/ai.dsh.app/files/Download/DSH Android/`。 */
    private fun appDownloadsDir(): File? {
        val base = context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS) ?: return null
        return File(base, "DSH Android")
    }

    private fun writeToAppDownloads(text: String, name: String): String {
        val dir = appDownloadsDir() ?: throw IOException("这台设备没有可用的外部存储")
        if (!dir.isDirectory && !dir.mkdirs()) throw IOException("建不了目录：${dir.absolutePath}")
        val file = File(dir, name)
        file.writeText(text, Charsets.UTF_8)
        return file.absolutePath
    }

    /** Kept for tests: the channel is not the place to decide what "running" means. */
    fun isSocketPresent(): Boolean = socket.exists()
    private fun awaitMillis(ms: Long) = TimeUnit.MILLISECONDS.toMillis(ms)
}
