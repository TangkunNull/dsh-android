// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.phone

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.PixelFormat
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.Image
import android.media.ImageReader
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import java.io.ByteArrayOutputStream
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * 一次截图的产物。宽高是**画面像素**，与 `phone_screen` 返回的 screen.width/height
 * 同量级（同一块物理屏），所以模型可以拿同一套坐标基准判断位置。
 */
data class CapturedFrame(val png: ByteArray, val width: Int, val height: Int)

/**
 * 录屏链路的失败。`code` 是稳定标识，message 是给模型看的中文。
 *
 * 五个码，每个都对应一种**用户能采取行动**的状态，不要合并：
 *
 * * `projection-denied` —— 用户点了「取消」。再试一次会重新弹框。
 * * `projection-timeout` —— 授权框或首帧等超时。可能是用户没看到弹窗（切到别的
 *   应用去了），也可能是后台限制让 Activity 没起来。
 * * `projection-unsupported` —— 这台设备/系统没有 MediaProjection。
 * * `projection-failed` —— 其它一切（VirtualDisplay 建不起来、前台服务起不来…）。
 * * `projection-session-inactive` —— 选的是「保持授权」但还没点「立即授权」。
 */
class ScreenCaptureException(val code: String, override val message: String) : RuntimeException(message)

/**
 * MediaProjection 的唯一持有者（进程内单例）。
 *
 * ## 两种模式
 *
 * * [captureOnce] —— 起授权 Activity → 建 projection + VirtualDisplay + ImageReader
 *   → 抓一帧 PNG → **立刻释放**。对应 `screenshotMode=projection-each`：每次截图
 *   都会弹一次系统授权框，用户每张图都要点头。
 * * [startSession] / [stopSession] / [captureSessionFrame] —— 授权一次，projection
 *   与 VirtualDisplay 一直留着，直到用户点「停止授权」。对应
 *   `screenshotMode=projection-session`。会话期间前台服务常驻（Android 14 的硬要求）。
 *
 * ## 为什么失败要分级而不是统一抛 runtime
 *
 * 模型拿到的错误码决定它下一步做什么：`projection-denied` 应该停下来问用户，
 * `projection-session-inactive` 应该提示去设置页点「立即授权」，而
 * `projection-failed` 才是值得重试一次的东西。合成一个码，模型只会反复重试。
 *
 * ## 线程
 *
 * 调用方是 `PhoneToolServer` 的 io 线程或 `HostChannel` 的 worker —— 都不允许
 * 阻塞主线程；授权 Activity 又必须在主线程 start。所以：`startActivity` 走
 * [main]，等待走调用线程的 `ArrayBlockingQueue`，帧回调走独立的 HandlerThread。
 * 没有任何一步靠 sleep 猜时序。
 */
object ScreenCaptureManager {

    const val CODE_DENIED = "projection-denied"
    const val CODE_TIMEOUT = "projection-timeout"
    const val CODE_UNSUPPORTED = "projection-unsupported"
    const val CODE_FAILED = "projection-failed"
    const val CODE_SESSION_INACTIVE = "projection-session-inactive"

    private const val TAG = "DshPhone"

    /** 首帧等待：VirtualDisplay 建好到第一帧通常 100–500ms，8s 覆盖卡顿设备。 */
    private const val FIRST_FRAME_TIMEOUT_MS = 8_000L

    /** 会话模式下一次抓帧的等待上限（画面静止时也可能没有新帧，靠上一帧兜底）。 */
    private const val SESSION_FRAME_TIMEOUT_MS = 5_000L

    private val main = Handler(Looper.getMainLooper())

    /** 授权结果的信箱。同一时刻只允许一次授权（并发弹两个系统框会互相打断）。 */
    private val consentLock = Object()
    private var consentQueue: ArrayBlockingQueue<Any>? = null

    /** 当前会话。`null` = 没有保持中的授权。 */
    @Volatile
    private var session: CaptureSession? = null

    // ── 对外的五个方法 ───────────────────────────────────────────────────

    fun isSessionActive(): Boolean = session?.isAlive() == true

    /**
     * 抓一帧就释放。
     *
     * 已经有一个保持中的会话时**复用它**，不再弹框：Android 14 起同一个应用
     * 同时只能有一个 MediaProjection，新开一个会把用户正在用的那个掐掉 ——
     * 为了「每次弹框」的语义去破坏用户已经授权的会话，是更糟的行为。
     */
    fun captureOnce(context: Context, timeoutMs: Long = 60_000): CapturedFrame {
        val active = session
        if (active != null && active.isAlive()) return active.grab(SESSION_FRAME_TIMEOUT_MS)
        val consent = requestConsent(context, timeoutMs)
        if (!ScreenCaptureService.startAndWait(context)) {
            throw ScreenCaptureException(
                CODE_FAILED,
                "录屏前台服务没有起来：系统不允许此时启动 mediaProjection 前台服务（应用可能刚被切到后台）",
            )
        }
        try {
            val created = openSession(context, consent)
            try {
                return created.grab(FIRST_FRAME_TIMEOUT_MS)
            } finally {
                created.close()
            }
        } finally {
            // 每次截图都释放：这是「每次都要授权」的物理含义。服务随之停掉，
            // 通知栏里那条常驻通知也一起消失。
            ScreenCaptureService.stop(context)
        }
    }

    /**
     * 建立并保持一个会话。
     *
     * 顺序（Android 14 要求）：授权 → 前台服务 → getMediaProjection。
     * 失败时把服务一起停掉，不留一条「在录屏」的通知骗用户。
     */
    fun startSession(context: Context, timeoutMs: Long = 60_000): Boolean {
        if (isSessionActive()) return true
        stopSession()
        val consent = requestConsent(context, timeoutMs)
        if (!ScreenCaptureService.startAndWait(context)) {
            throw ScreenCaptureException(
                CODE_FAILED,
                "录屏前台服务没有起来：系统不允许此时启动 mediaProjection 前台服务",
            )
        }
        val created = try {
            openSession(context, consent)
        } catch (e: Exception) {
            ScreenCaptureService.stop(context)
            throw wrap(e)
        }
        session = created
        // 预热：等第一帧，让「已授权」这个状态是**真的能截**，而不是「授权的
        // 对象建好了但 VirtualDisplay 还没出画面」。失败不致命：有些 ROM 首帧要
        // 一两秒，而用户点完授权就想看到状态变化。
        //
        // 用 warmUp 而不是 grab：grab 会把这一帧取走并回收，紧接着的
        // captureSessionFrame（Android 10 及以下 a11y 档位自动回退时，
        // startSession 成功之后立刻就要抓帧）如果画面是静止的，ImageReader 不会
        // 再产出新帧，就会白白等满 SESSION_FRAME_TIMEOUT_MS 然后报 projection-timeout。
        // warmUp 等到有帧就返回、把帧留在 latest 里给下一次 grab。
        runCatching { created.warmUp(FIRST_FRAME_TIMEOUT_MS) }
        return true
    }

    fun stopSession() {
        val current = session ?: return
        session = null
        current.close()
    }

    fun captureSessionFrame(timeoutMs: Long = SESSION_FRAME_TIMEOUT_MS): CapturedFrame {
        val current = session
            ?: throw ScreenCaptureException(
                CODE_SESSION_INACTIVE,
                "还没有录屏授权：先去「设置 → 手机助手 → 截图方式」点「立即授权」，或改用「每次录屏授权」",
            )
        return current.grab(timeoutMs)
    }

    // ── 授权 Activity 的回调（ScreenCaptureActivity 唯一会调的地方）──────

    internal fun onConsentGranted(resultCode: Int, data: Intent) {
        deliver(Consent(resultCode, data))
    }

    internal fun onConsentFailure(message: String) {
        deliver(message)
    }

    private fun deliver(value: Any) {
        val queue = synchronized(consentLock) { consentQueue } ?: return
        queue.offer(value)
    }

    // ── 授权 ─────────────────────────────────────────────────────────────

    private class Consent(val resultCode: Int, val data: Intent)

    /**
     * 起授权 Activity 并等结果。
     *
     * 注意 `consentQueue` 在**等待结束后**才清空：Activity 可能比调用方更晚
     * 交付结果（极端情况下 onDestroy 也在 poll 超时之后），清早了会把结果丢进
     * 一个没人读的队列 —— 表现是「用户明明点了允许，还是报超时」。
     */
    private fun requestConsent(context: Context, timeoutMs: Long): Consent {
        ensureSupported(context)
        val queue = ArrayBlockingQueue<Any>(1)
        synchronized(consentLock) {
            if (consentQueue != null) {
                throw ScreenCaptureException(CODE_FAILED, "上一次录屏授权还没有结束：等系统弹窗消失后再试")
            }
            consentQueue = queue
        }
        val app = context.applicationContext
        main.post {
            try {
                app.startActivity(
                    Intent(app, ScreenCaptureActivity::class.java)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS),
                )
            } catch (e: Exception) {
                Log.w(TAG, "cannot launch ScreenCaptureActivity", e)
                onConsentFailure("打不开录屏授权页：${e.javaClass.simpleName}: ${e.message}")
            }
        }
        val outcome = try {
            queue.poll(timeoutMs, TimeUnit.MILLISECONDS)
        } catch (e: InterruptedException) {
            Thread.currentThread().interrupt()
            null
        } finally {
            synchronized(consentLock) {
                if (consentQueue === queue) consentQueue = null
            }
        }
        return when {
            outcome == null -> throw ScreenCaptureException(
                CODE_TIMEOUT,
                "等待录屏授权超时（${timeoutMs / 1000} 秒）：请确认刚才点开了系统录屏弹窗并选择「立即开始」；"
                    + "应用在后台时系统可能不显示授权页，回到应用内再试",
            )
            outcome is Consent -> {
                if (outcome.resultCode != Activity.RESULT_OK) {
                    throw ScreenCaptureException(CODE_DENIED, "用户拒绝了录屏授权")
                }
                outcome
            }
            else -> throw ScreenCaptureException(CODE_DENIED, outcome.toString())
        }
    }

    private fun ensureSupported(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.LOLLIPOP) {
            throw ScreenCaptureException(
                CODE_UNSUPPORTED,
                "此系统版本没有 MediaProjection（需要 Android 5.0 / API 21 及以上）",
            )
        }
        val manager = context.getSystemService(Context.MEDIA_PROJECTION_SERVICE) as? MediaProjectionManager
        if (manager == null) {
            throw ScreenCaptureException(
                CODE_UNSUPPORTED,
                "这台设备没有 MediaProjection 服务：系统裁掉了录屏能力，只能用无障碍截图",
            )
        }
    }

    private fun openSession(context: Context, consent: Consent): CaptureSession {
        val manager = context.getSystemService(Context.MEDIA_PROJECTION_SERVICE) as? MediaProjectionManager
            ?: throw ScreenCaptureException(CODE_UNSUPPORTED, "这台设备没有 MediaProjection 服务")
        val projection = try {
            manager.getMediaProjection(consent.resultCode, consent.data)
        } catch (e: Exception) {
            // Android 14 在这种情况抛 SecurityException（前台服务没起来 / 类型不对）。
            // 原文要留下来：这是排障时唯一能区分的线索。
            throw ScreenCaptureException(
                CODE_FAILED,
                "拿不到 MediaProjection：${e.javaClass.simpleName}: ${e.message}",
            )
        } ?: throw ScreenCaptureException(CODE_FAILED, "系统没有返回 MediaProjection（授权可能已失效）")
        return try {
            CaptureSession.create(context, projection)
        } catch (e: Exception) {
            runCatching { projection.stop() }
            throw wrap(e)
        }
    }

    private fun wrap(e: Exception): ScreenCaptureException {
        if (e is ScreenCaptureException) return e
        return ScreenCaptureException(CODE_FAILED, "录屏截图失败：${e.javaClass.simpleName}: ${e.message}")
    }

    // ── 一次投屏会话 ─────────────────────────────────────────────────────

    /**
     * projection + VirtualDisplay + ImageReader 的组合，外加一个尽量新的帧缓存。
     *
     * 帧缓存的取舍：`ImageReader` 的帧是**异步**到的，而 `phone_screenshot` 是
     * 同步调用。没有缓存时，画面静止（比如停在桌面）可能等不到「新」帧；有缓存
     * 且不区分新旧，又会把上一秒的画面当成现在。折中：回调里始终覆盖最新一帧，
     * [grab] 拿走之后立刻清空 —— 同一帧不会被交付两次，但没新帧时会等到超时
     * 而不是返回一张过期很久的图。
     */
    private class CaptureSession private constructor(
        private val projection: MediaProjection,
        private val reader: ImageReader,
        private val display: VirtualDisplay,
        private val thread: HandlerThread,
        private val callback: MediaProjection.Callback,
        val width: Int,
        val height: Int,
    ) {

        companion object {
            fun create(context: Context, projection: MediaProjection): CaptureSession {
                val metrics = context.resources.displayMetrics
                val width = metrics.widthPixels
                val height = metrics.heightPixels
                if (width <= 0 || height <= 0) {
                    throw ScreenCaptureException(CODE_FAILED, "读不到屏幕尺寸（$width x $height）")
                }
                val densityDpi = if (metrics.densityDpi > 0) metrics.densityDpi else 320
                val thread = HandlerThread("dsh-screen-capture").apply { start() }
                val handler = Handler(thread.looper)
                val reader = ImageReader.newInstance(width, height, PixelFormat.RGBA_8888, 3)
                var callback: MediaProjection.Callback? = null
                try {
                    // Android 14 起，createVirtualDisplay 之前必须注册 callback，
                    // 否则抛 IllegalStateException。回调本身也有用：用户从系统
                    // 状态栏停止投屏时，我们据此把自己标记成已结束。
                    val cb = object : MediaProjection.Callback() {
                        override fun onStop() {
                            Log.i(TAG, "media projection stopped by the system or the user")
                        }
                    }
                    callback = cb
                    projection.registerCallback(cb, handler)
                    val display = projection.createVirtualDisplay(
                        "dsh-screen-capture",
                        width,
                        height,
                        densityDpi,
                        DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
                        reader.surface,
                        null,
                        handler,
                    ) ?: throw ScreenCaptureException(CODE_FAILED, "createVirtualDisplay 返回 null")
                    val created = CaptureSession(projection, reader, display, thread, cb, width, height)
                    reader.setOnImageAvailableListener({ r -> created.onImageAvailable(r) }, handler)
                    return created
                } catch (e: Exception) {
                    runCatching { reader.close() }
                    runCatching { callback?.let { projection.unregisterCallback(it) } }
                    runCatching { projection.stop() }
                    runCatching { thread.quitSafely() }
                    throw e
                }
            }
        }

        private val lock = Object()
        private var latest: Bitmap? = null
        private var signal = CountDownLatch(1)

        /** [grab] 与帧回调之间的交接单元：一次只交出一帧，且带回当时的等待信号。 */
        private class FrameSlot(val frame: Bitmap?, val latch: CountDownLatch)

        @Volatile
        private var closed = false

        fun isAlive(): Boolean = !closed

        /**
         * 等到「至少有一帧可用」就返回，**不**取走那一帧（帧留在 `latest` 里）。
         *
         * 只用于 [startSession] 的预热：紧接着第一次 [grab] 能立刻拿到这一帧。
         * 超时 / 已关闭都不抛 —— 预热是 best-effort。
         */
        fun warmUp(timeoutMs: Long) {
            val deadline = SystemClock.uptimeMillis() + timeoutMs
            while (true) {
                val latch: CountDownLatch
                synchronized(lock) {
                    if (closed || latest != null) return
                    latch = signal
                }
                val remain = deadline - SystemClock.uptimeMillis()
                if (remain <= 0) return
                latch.await(minOf(remain, 250L), TimeUnit.MILLISECONDS)
            }
        }

        fun grab(timeoutMs: Long): CapturedFrame {
            val deadline = SystemClock.uptimeMillis() + timeoutMs
            while (true) {
                if (closed) {
                    throw ScreenCaptureException(
                        CODE_FAILED,
                        "录屏会话已结束（用户停止了投屏，或系统收回了授权）：重新授权后再试",
                    )
                }
                val slot = synchronized(lock) {
                    val current = FrameSlot(latest, signal)
                    latest = null
                    current
                }
                val frame = slot.frame
                val latch = slot.latch
                if (frame != null) {
                    try {
                        return encode(frame)
                    } finally {
                        frame.recycle()
                    }
                }
                val remain = deadline - SystemClock.uptimeMillis()
                if (remain <= 0) {
                    throw ScreenCaptureException(
                        CODE_TIMEOUT,
                        "录屏已经在授权状态，但 ${timeoutMs}ms 内没有拿到画面帧：屏幕可能在锁屏或投屏刚被中断",
                    )
                }
                // 单次最多等 250ms：既不空转烧 CPU，也能在帧到了之后立刻返回。
                latch.await(minOf(remain, 250L), TimeUnit.MILLISECONDS)
            }
        }

        private fun onImageAvailable(reader: ImageReader) {
            val image: Image = try {
                reader.acquireLatestImage()
            } catch (e: Exception) {
                Log.w(TAG, "acquireLatestImage failed", e)
                return
            } ?: return
            try {
                val bitmap = toBitmap(image) ?: return
                synchronized(lock) {
                    latest?.recycle()
                    latest = bitmap
                    val pending = signal
                    signal = CountDownLatch(1)
                    pending.countDown()
                }
            } catch (e: Exception) {
                Log.w(TAG, "cannot decode screen frame", e)
            } finally {
                runCatching { image.close() }
            }
        }

        /**
         * `Image` → `Bitmap`。
         *
         * 必须按 `rowStride` 处理：GPU 产出的行有 padding，直接按 width 读会得到
         * 一张斜掉的图（每行错开 padding 个像素）。先建带 padding 的宽位图再裁。
         */
        private fun toBitmap(image: Image): Bitmap? {
            val plane = image.planes.firstOrNull() ?: return null
            val pixelStride = plane.pixelStride
            val rowStride = plane.rowStride
            if (pixelStride <= 0 || rowStride <= 0) return null
            val rowPadding = rowStride - pixelStride * width
            val padded = Bitmap.createBitmap(
                width + rowPadding / pixelStride,
                height,
                Bitmap.Config.ARGB_8888,
            )
            padded.copyPixelsFromBuffer(plane.buffer)
            if (padded.width == width) return padded
            val cropped = Bitmap.createBitmap(padded, 0, 0, width, height)
            padded.recycle()
            return cropped
        }

        private fun encode(bitmap: Bitmap): CapturedFrame {
            val bytes = ByteArrayOutputStream().use { out ->
                if (!bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)) {
                    throw ScreenCaptureException(CODE_FAILED, "PNG 编码失败")
                }
                out.toByteArray()
            }
            return CapturedFrame(bytes, bitmap.width, bitmap.height)
        }

        fun close() {
            synchronized(lock) {
                if (closed) return
                closed = true
                latest?.recycle()
                latest = null
                signal.countDown()
            }
            runCatching { reader.setOnImageAvailableListener(null, null) }
            runCatching { display.release() }
            runCatching { reader.close() }
            runCatching { projection.unregisterCallback(callback) }
            runCatching { projection.stop() }
            runCatching { thread.quitSafely() }
        }
    }
}
