// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.virtual

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.util.AttributeSet
import android.view.View

/**
 * 把虚拟屏的最近一帧画出来的原生 View（由 Flutter 的 PlatformView 包着）。
 *
 * ## 为什么是原生 View 而不是每帧过 MethodChannel
 *
 * 一帧 1080×1920 的 PNG 编码要 30~80 ms，再 base64 过通道又要几 MB 拷贝 ——
 * 10fps 就把主 isolate 打满了。这里画面完全不过 Flutter 层：帧到了直接
 * `postInvalidateOnAnimation()`，Flutter 只负责在小窗上叠按钮。
 *
 * View 自己**不持有** VirtualScreen：屏幕是进程级单例，换应用时旧屏被关、新屏被建，
 * View 每次绘制都现取。少一层订阅/退订就少一处泄漏。
 */
class VirtualScreenView @JvmOverloads constructor(
    context: Context,
    attrs: AttributeSet? = null,
) : View(context, attrs) {

    private val paint: Paint = VirtualScreen.displayPaint()

    /** 当前订阅过帧回调的屏幕，用于在屏幕被替换时退订旧的。 */
    private var bound: VirtualScreen? = null

    private val onFrame: (android.graphics.Bitmap) -> Unit = {
        // 帧线程回调 → 主线程重绘。`postInvalidateOnAnimation` 保证不会一帧多画。
        postInvalidateOnAnimation()
    }

    private val placeholderPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.parseColor("#1A1A1C")
        style = Paint.Style.FILL
    }

    private val hintPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.parseColor("#8A8A8E")
        textSize = 28f
        textAlign = Paint.Align.CENTER
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        bind(VirtualScreenManager.current())
    }

    override fun onDetachedFromWindow() {
        bind(null)
        super.onDetachedFromWindow()
    }

    private fun bind(screen: VirtualScreen?) {
        if (bound === screen) return
        bound?.let { current -> if (current.frameListener === onFrame) current.frameListener = null }
        bound = screen
        screen?.frameListener = onFrame
    }

    /** PlatformView 被释放时调用：退订帧回调，避免 View 被屏幕的监听器吊住。 */
    fun release() {
        bind(null)
    }

    override fun onDraw(canvas: Canvas) {
        val screen = VirtualScreenManager.current()
        // 屏幕可能是在 View 已经挂上之后才被打开的（用户点「打开小窗」），
        // 也可能刚被换掉 —— 两种情况都在这里重新订阅。
        bind(screen)
        val frame = screen?.latestFrame()
        if (screen == null || frame == null) {
            canvas.drawRect(0f, 0f, width.toFloat(), height.toFloat(), placeholderPaint)
            canvas.drawText(
                if (screen == null) "还没有打开小窗" else "正在等待第一帧…",
                width / 2f,
                height / 2f,
                hintPaint,
            )
            // 第一帧还没来时以 10fps 轮询：这不是最优雅的做法，但比「永远不刷新」
            // 好，而且只在启动那几百毫秒里跑。
            postInvalidateDelayed(100)
            return
        }
        canvas.drawBitmap(
            frame,
            Rect(0, 0, screen.width, screen.height),
            Rect(0, 0, width, height),
            paint,
        )
    }
}
