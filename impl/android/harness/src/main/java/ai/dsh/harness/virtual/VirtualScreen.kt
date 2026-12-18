// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.virtual

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.ColorMatrix
import android.graphics.ColorMatrixColorFilter
import android.graphics.Paint
import android.graphics.PixelFormat
import android.graphics.Rect
import android.hardware.display.VirtualDisplay
import android.media.Image
import android.media.ImageReader
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import ai.dsh.harness.shell.ShellChannelRegistry
import java.io.ByteArrayOutputStream
import kotlin.math.roundToInt

/** 虚拟屏操作失败。[code] 是给模型看的稳定错误码。 */
class VirtualScreenException(val code: String, message: String) : Exception(message)

/**
 * 一个正在运行的虚拟屏：属于我们的 Display + 属于我们的 ImageReader + 一个跑在
 * 那个屏幕上的第三方应用。
 *
 * ## 帧通路：ImageReader 是唯一的画面来源
 *
 * 虚拟屏的输出 Surface 就是 [ImageReader] 的 Surface，所以合成器画出来的每一帧
 * 都先到我们手里，再由 UI 绘制一次。这样只有一条通路：
 *
 * * `virtual_screen` 工具要 PNG 时，直接从最近一帧编码；
 * * 小窗界面要显示时，画同一帧。
 *
 * 反过来的设计（用 SurfaceView 当输出、截图再单独 `screencap`）会有两条不同步的
 * 通路，而且 `screencap -d <id>` 在部分 ROM 上对私有 display 返回黑图。
 *
 * ## 颜色通道：为什么画的时候要一个 ColorMatrix
 *
 * `ImageReader` 给的是 RGBA_8888 字节序，而 `Bitmap.copyPixelsFromBuffer` 按
 * **native int**（ARGB_8888 = 内存里 B,G,R,A）解释这四字节，于是红蓝互换。
 * 逐像素交换在 1080×1920 上是 200 万次运算、每帧几十毫秒，不可接受；
 * 用一个交换红蓝的 [ColorMatrix] 放在绘制 Paint 上，代价接近零。
 * 编码 PNG 时同样过一次 ColorMatrix（见 [capturePng]），所以导出的图颜色是对的。
 */
class VirtualScreen internal constructor(
    private val context: Context,
    val packageName: String,
    val width: Int,
    val height: Int,
    val dpi: Int,
    /** 系统分配的 display id，`input --display` / `am start --display` 用它。 */
    val displayId: Int,
    /** 创建时用的是不是 `VIRTUAL_DISPLAY_FLAG_PUBLIC`。日志与报告要用。 */
    val publicDisplay: Boolean,
    private val display: VirtualDisplay,
    private val reader: ImageReader,
) {

    private val tag = "DshVirtual"

    private val frameThread = HandlerThread("dsh-virtual-frames").apply { start() }
    private val frameHandler = Handler(frameThread.looper)

    /**
     * 双缓冲。单缓冲会在「ImageReader 线程写、UI 线程读」时撕裂（画面上半帧是旧
     * 内容），而每帧新建 Bitmap 是 8 MB/帧 的分配，GC 会直接把帧率打下来。
     */
    private val buffers = arrayOfNulls<Bitmap>(2)
    private var writeIndex = 0

    @Volatile
    private var frontIndex = -1

    /** 最近一帧的序号，UI 据此判断「有没有新内容」。 */
    @Volatile
    var frameSeq: Long = 0L
        private set

    @Volatile
    private var closed = false

    /** 帧率上限：虚拟屏不是视频播放器，20fps 足够看清界面变化，也留出解码余量。 */
    private var lastFrameAt = 0L

    private val frameLock = Any()

    init {
        reader.setOnImageAvailableListener({ onImageAvailable(it) }, frameHandler)
    }

    // ── 帧 ───────────────────────────────────────────────────────────────

    private fun onImageAvailable(source: ImageReader) {
        val image: Image = try {
            source.acquireLatestImage()
        } catch (e: Exception) {
            null
        } ?: return
        try {
            if (closed) return
            val now = System.currentTimeMillis()
            if (now - lastFrameAt < MIN_FRAME_INTERVAL_MS) return
            lastFrameAt = now
            val bitmap = synchronized(frameLock) {
                val plane = image.planes[0]
                val rowStride = plane.rowStride
                val pixelStride = plane.pixelStride
                val paddedWidth = if (pixelStride > 0) rowStride / pixelStride else width
                val target = buffers[writeIndex] ?: Bitmap.createBitmap(
                    maxOf(paddedWidth, width),
                    height,
                    Bitmap.Config.ARGB_8888,
                ).also { buffers[writeIndex] = it }
                // 缓冲区里可能带行尾填充，paddedWidth 比 width 大时多出来的列不用管：
                // 绘制/编码时都用 (0,0,width,height) 的源矩形裁掉。
                target.copyPixelsFromBuffer(plane.buffer)
                val written = writeIndex
                writeIndex = 1 - writeIndex
                frontIndex = written
                target
            }
            frameSeq += 1
            frameListener?.invoke(bitmap)
        } catch (e: Exception) {
            Log.w(tag, "frame conversion failed: ${e.javaClass.simpleName}")
        } finally {
            runCatching { image.close() }
        }
    }

    /** 新帧回调。**在帧线程上调用**，实现要自己 post 到 UI 线程。 */
    @Volatile
    var frameListener: ((Bitmap) -> Unit)? = null

    /**
     * 最近一帧（红蓝通道未交换，供 UI 用 [displayPaint] 绘制）。
     *
     * 不要修改返回的 Bitmap：它会被下一帧覆写。
     */
    fun latestFrame(): Bitmap? = synchronized(frameLock) {
        val index = frontIndex
        if (index < 0) null else buffers[index]
    }

    /** 一帧都没有时（应用还没画第一帧）返回 false，UI 可以显示「正在启动」。 */
    fun hasFrame(): Boolean = synchronized(frameLock) { frontIndex >= 0 }

    /** 把当前帧编码成 PNG（颜色已校正）。没有帧时返回 null。 */
    fun capturePng(): ByteArray? {
        val corrected = correctedFrame() ?: return null
        return try {
            val out = ByteArrayOutputStream()
            corrected.compress(Bitmap.CompressFormat.PNG, 100, out)
            out.toByteArray()
        } finally {
            // corrected 永远是新建的临时位图（[correctedFrame] 的契约），这里负责回收。
            corrected.recycle()
        }
    }

    /** 颜色校正后的一帧（新分配，调用方负责 recycle）。 */
    private fun correctedFrame(): Bitmap? {
        val source = latestFrame() ?: return null
        val out = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(out)
        canvas.drawBitmap(source, Rect(0, 0, width, height), Rect(0, 0, width, height), displayPaint())
        return out
    }

    // ── 输入 ─────────────────────────────────────────────────────────────

    suspend fun tap(x: Float, y: Float) {
        input("tap ${x.roundToInt()} ${y.roundToInt()}")
    }

    suspend fun swipe(x1: Float, y1: Float, x2: Float, y2: Float, durationMs: Int) {
        val duration = durationMs.coerceIn(20, 10_000)
        input("swipe ${x1.roundToInt()} ${y1.roundToInt()} ${x2.roundToInt()} ${y2.roundToInt()} $duration")
    }

    /**
     * 输入文本（shell 快路径，只接受 ASCII）。
     *
     * `input text` 只接受 ASCII（它把空格换成 `%s` 再走 KeyCharacterMap，中文直接
     * 丢弃或报 `Error: Invalid arguments`）。中文/emoji 不走这里 —— 调用方先用
     * [isShellSafe] 判断，不安全的文本转交 `PhoneIme`（切到 DSH 输入法提交再切回）。
     *
     * 安全：**白名单字符集**，不靠转义。命令会被拼进 `sh -c`，只要允许出现引号/
     * 反引号/反斜杠就有注入面；白名单把这几种字符直接排除，转义就变成多余的一层。
     */
    suspend fun text(value: String) {
        if (value.isEmpty()) throw VirtualScreenException("virtual-bad-args", "text 不能为空")
        if (!isShellSafe(value)) {
            // 走到这里说明调用方没先判断。不是「不支持」——中文该走输入法，
            // 这里只拦住「会把 shell 引号搞坏」的字符，并指明该走哪条路。
            val invalid = value.firstOrNull { it !in ALLOWED_TEXT }
            throw VirtualScreenException(
                "virtual-text-unsafe",
                "这段文本不能走后端 `input text`（含字符 '${invalid ?: '?'}'）：" +
                    "中文与引号/反斜杠类字符要走 DSH 输入法提交，不要直接拼 shell 命令",
            )
        }
        // 空格在 input text 里要用 %s，否则整个字符串会被当成多个参数。
        // 先算好再拼：模板里再套双引号会把 Kotlin 的字符串模板解析搞坏。
        val escaped = value.replace(" ", "%s")
        input("text '$escaped'")
    }

    suspend fun key(name: String) {
        val code = KEYCODES[name.lowercase()]
            ?: throw VirtualScreenException(
                "virtual-bad-args",
                "未知按键 $name：支持 " + KEYCODES.keys.joinToString(" / "),
            )
        input("keyevent $code")
    }

    /**
     * 所有输入都走 `input --display <id>`。
     *
     * `--display` 必须写在子命令**前面**（`input --display 3 tap 10 10`），写成
     * `input tap 10 10 --display 3` 会被当成三个多余参数并静默作用到默认屏上 ——
     * 那是「点了没反应」最典型的成因。
     */
    private suspend fun input(args: String) {
        if (closed) throw VirtualScreenException("virtual-not-open", "虚拟屏已经关闭")
        val cmd = "input --display $displayId $args"
        val result = ShellChannelRegistry.exec(context, cmd, INPUT_TIMEOUT_MS)
        if (result.timedOut) {
            throw VirtualScreenException("virtual-input-timeout", "输入超时：设备没有在 ${INPUT_TIMEOUT_MS}ms 内响应")
        }
        if (result.exitCode != 0) {
            throw VirtualScreenException(
                "virtual-input-failed",
                "输入失败（exit=${result.exitCode}）：${result.allOutput.trim().ifEmpty { "无输出" }}",
            )
        }
    }

    // ── 生命周期 ─────────────────────────────────────────────────────────

    fun close() {
        if (closed) return
        closed = true
        frameListener = null
        runCatching { reader.setOnImageAvailableListener(null, null) }
        runCatching { display.release() }
        runCatching { reader.close() }
        runCatching { frameThread.quitSafely() }
        synchronized(frameLock) {
            buffers.forEach { runCatching { it?.recycle() } }
            buffers[0] = null
            buffers[1] = null
            frontIndex = -1
        }
        Log.i(tag, "virtual screen closed (display=$displayId pkg=$packageName)")
    }

    companion object {
        private const val MIN_FRAME_INTERVAL_MS = 50L // ~20fps
        private const val INPUT_TIMEOUT_MS = 8_000L

        /** `input text` 白名单：可见 ASCII，去掉引号/反斜杠/反引号/`$`。 */
        private val ALLOWED_TEXT: Set<Char> =
            (32..126).map { it.toChar() }.filter { it !in "'\"`\\$" }.toSet()

        /**
         * 这段文本能不能安全地拼进 `sh -c`（也就是能不能走 `input text` 快路径）。
         *
         * 为 false 的两种情况：非 ASCII（中文/emoji/全角标点），以及虽然 ASCII 但
         * 会破坏引号的字符（`'` `"` `` ` `` `\` `$`）。两种都由调用方转交
         * `PhoneIme`：判断放在这里，是因为白名单本身也在这里 —— 两处各写一遍，
         * 早晚会出现「native 说能走、input() 却把命令拼坏」的分叉。
         */
        fun isShellSafe(value: String): Boolean = value.all { it in ALLOWED_TEXT }

        /** 按键表。只放虚拟屏里真的用得上的那几个。 */
        val KEYCODES: Map<String, Int> = linkedMapOf(
            "back" to 4,
            "home" to 3,
            "recents" to 187,
            "enter" to 66,
            "delete" to 67,
            "tab" to 61,
            "escape" to 111,
            "up" to 19,
            "down" to 20,
            "left" to 21,
            "right" to 22,
            "space" to 62,
        )

        /**
         * 绘制用的 Paint：交换红蓝。
         *
         * 单独一个函数而不是常量：ColorMatrix 是可变的，共享同一个实例被外部改掉
         * 不会报错，只会让画面慢慢变色（很难查）。
         */
        fun displayPaint(): Paint = Paint(Paint.FILTER_BITMAP_FLAG).apply {
            colorFilter = ColorMatrixColorFilter(
                ColorMatrix(
                    floatArrayOf(
                        0f, 0f, 1f, 0f, 0f,
                        0f, 1f, 0f, 0f, 0f,
                        1f, 0f, 0f, 0f, 0f,
                        0f, 0f, 0f, 1f, 0f,
                    ),
                ),
            )
        }

        /** 创建 ImageReader。RGBA_8888 因为要读像素；PRIVATE 格式读不出来。 */
        internal fun newReader(width: Int, height: Int): ImageReader =
            ImageReader.newInstance(width, height, PixelFormat.RGBA_8888, 2)
    }
}
