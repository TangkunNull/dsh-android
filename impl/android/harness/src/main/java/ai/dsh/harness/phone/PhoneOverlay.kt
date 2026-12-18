// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.phone

import android.content.Context
import android.graphics.PixelFormat
import android.graphics.drawable.GradientDrawable
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.text.TextUtils
import android.util.Log
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView

/**
 * 操作悬浮条：一根悬在别人应用上面的小胶囊。
 *
 * ```
 * ┌──────────────────────────────────────────────┐
 * │ [icon]  DSH 正在操作 · 点击          [ 停止 ] │
 * └──────────────────────────────────────────────┘
 * ```
 *
 * ## 为什么必须存在
 *
 * 模型可以隔着几十个应用点来点去，而屏幕上看不出「是谁在动」。用户唯一的控制手段
 * 是进设置关总开关 —— 那时伤害已经发生。悬浮条把三件事同时摆出来：**谁**在操作、
 * **正在做什么**、以及一个**立刻能按的停止**。
 *
 * ## 为什么是 TYPE_APPLICATION_OVERLAY 而不是 TYPE_SYSTEM_ALERT
 *
 * 后者从 API 26 起对非系统应用完全失效（SecurityException），而这条悬浮条要在
 * 任意应用之上显示。`SYSTEM_ALERT_WINDOW` 是普通权限声明，真正的授权是用户去系统
 * 设置里开「显示在其他应用上层」——[canDraw] 就是那个开关的真值。
 *
 * ## 拖动与吸边
 *
 * 位置用 `gravity = TOP|START` + `x/y` 偏移表达（而不是 CENTER_HORIZONTAL）：后者
 * 的 x 是「相对中线的偏移」，拖动时算出来的位移会随屏幕宽度翻倍，手感是错的。
 * 松手吸边：中线落在屏幕左半就贴左边，否则贴右边 —— 单手可达的两个位置，也避免
 * 胶囊长期悬在画面中间挡内容。
 *
 * ## 线程
 *
 * `WindowManager.addView` 只能在有 Looper 的线程（这里是主线程）；而调用方是
 * HTTP 工作线程。所以所有视图操作都 post 到主线程，[show] 只在**不需要视图**的
 * 判断（权限）上同步返回错误码。
 */
class PhoneOverlay private constructor(private val app: Context) {

    private val main = Handler(Looper.getMainLooper())

    private val windowManager: WindowManager? =
        app.getSystemService(Context.WINDOW_SERVICE) as? WindowManager

    private var root: LinearLayout? = null
    private var params: WindowManager.LayoutParams? = null
    private var labelView: TextView? = null
    private var iconView: ImageView? = null

    /** 当前图标对应的包名，避免每次 update 都重新取一次 Drawable。 */
    private var iconPackage: String = ""

    /** 3 分钟无操作自动隐藏（与上游一致）。 */
    private var idleTask: Runnable? = null

    /** 一次操作结束后的淡出（2 秒）。与 idleTask 是两个计时器，语义不同。 */
    private var fadeTask: Runnable? = null

    /** 「停止」被按下时的回调。由 [PhoneToolServer] 安装。 */
    @Volatile
    var onStop: (() -> Unit)? = null

    /** 悬浮条当前是否挂在窗口上（外部只做展示/诊断，不参与判断真假值）。 */
    @Volatile
    var attached: Boolean = false
        private set

    // ── 权限 ─────────────────────────────────────────────────────────────

    /** 「显示在其他应用上层」是否已授权。任何线程都可调用。 */
    fun canDraw(): Boolean = canDrawOverlay(app)

    // ── 生命周期 ─────────────────────────────────────────────────────────

    /**
     * 显示（或刷新）悬浮条。
     *
     * @return null 表示已显示 / 已刷新；否则是稳定错误码
     *   （目前只有 `overlay-permission-required`）。**从不抛异常** —— 悬浮条是
     *   附带能力，它出问题绝不能把一个本来能成功的点击变成失败。
     */
    fun show(action: String, packageForIcon: String = ""): String? {
        if (!canDraw()) return ERROR_PERMISSION
        main.post {
            val existing = root
            if (existing != null && attached) {
                labelView?.text = header(action)
                applyIcon(packageForIcon)
                existing.alpha = 1f
                scheduleIdle()
                return@post
            }
            attach(action, packageForIcon)
        }
        return null
    }

    /** 只更新文案。没有显示时等同于 [show]。 */
    fun update(action: String, packageForIcon: String = "") {
        main.post {
            val existing = root
            if (existing == null || !attached) {
                // 已经淡出（或从没显示过）：重新挂上去，而不是让这一条动作没有提示。
                if (canDraw()) attach(action, packageForIcon)
                return@post
            }
            existing.animate().cancel()
            existing.alpha = 1f
            labelView?.text = header(action)
            applyIcon(packageForIcon)
            scheduleIdle()
        }
    }

    /**
     * 动作完成后保持 [holdMs] 再淡出；期间来了新动作会被 [update]/[show] 取消。
     *
     * 这就是「动作完成后保持 2 秒」的实现：不是等一个动作做完就立刻收起来（用户
     * 根本来不及看清刚才发生了什么），也不是一直留着（那会挡住内容）。
     */
    fun keep(holdMs: Long) {
        main.post {
            if (!attached) return@post
            scheduleFade(holdMs)
        }
    }

    /** 立刻淡出并摘掉视图。 */
    fun hide() {
        main.post { detach(animate = true) }
    }

    /** 进程/服务收尾：不播动画，直接摘。 */
    fun destroy() {
        main.post {
            onStop = null
            detach(animate = false)
        }
    }

    // ── 视图 ─────────────────────────────────────────────────────────────

    private fun attach(action: String, packageForIcon: String) {
        val wm = windowManager ?: return
        cancelTimers()
        val row = buildRow(action)
        val layout = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT,
            dp(HEIGHT_DP),
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = 0
            y = dp(TOP_MARGIN_DP)
        }
        row.setOnTouchListener(DragListener(layout))
        try {
            wm.addView(row, layout)
        } catch (e: Exception) {
            // 权限被撤销 / 系统拒绝了这次 addView：不崩，只是没有悬浮条。
            Log.w(TAG, "cannot add overlay view", e)
            return
        }
        root = row
        params = layout
        attached = true
        iconPackage = ""
        applyIcon(packageForIcon)
        // 首次居中要等测量完成（WRAP_CONTENT 宽度此时还不知道）。
        row.post {
            val width = row.width
            if (width > 0) {
                layout.x = ((screenWidth() - width) / 2).coerceAtLeast(dp(EDGE_MARGIN_DP))
                runCatching { windowManager?.updateViewLayout(row, layout) }
            }
        }
        scheduleIdle()
    }

    private fun detach(animate: Boolean) {
        cancelTimers()
        val view = root ?: return
        root = null
        attached = false
        if (!animate) {
            view.animate().cancel()
            removeView(view)
            return
        }
        view.animate().cancel()
        view.animate().alpha(0f).setDuration(FADE_MS).withEndAction { removeView(view) }.start()
    }

    private fun removeView(view: View) {
        runCatching { windowManager?.removeView(view) }
        view.animate().cancel()
        // 只有「当前没有新视图」时才清空字段：hide() 的淡出动画还没跑完就来了新的
        // show()，endAction 里的这一句会把新视图的 labelView/iconView 一起抹掉 ——
        // 表现是「第二根胶囊的文案再也不会更新」，很难查。
        if (root == null) {
            labelView = null
            iconView = null
            params = null
        }
    }

    private fun buildRow(action: String): LinearLayout {
        val row = LinearLayout(app).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            minimumWidth = dp(MIN_WIDTH_DP)
            setPadding(dp(12), 0, dp(6), 0)
            background = GradientDrawable().apply {
                cornerRadius = dp(HEIGHT_DP / 2).toFloat()
                setColor(BACKGROUND)
                setStroke(dp(1).coerceAtLeast(1), STROKE)
            }
            alpha = 1f
        }

        val icon = ImageView(app).apply {
            visibility = View.GONE
            layoutParams = LinearLayout.LayoutParams(dp(20), dp(20)).apply {
                marginEnd = dp(8)
            }
        }
        row.addView(icon)
        iconView = icon

        val label = TextView(app).apply {
            text = header(action)
            setTextColor(TEXT)
            textSize = 12f
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        row.addView(label)
        labelView = label

        val stop = TextView(app).apply {
            text = STOP_LABEL
            setTextColor(STOP_TEXT)
            textSize = 12f
            gravity = Gravity.CENTER
            setPadding(dp(10), dp(5), dp(10), dp(5))
            isClickable = true
            isFocusable = false
            background = GradientDrawable().apply {
                cornerRadius = dp(14).toFloat()
                setColor(STOP_BACKGROUND)
            }
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { marginStart = dp(8) }
            setOnClickListener {
                Log.i(TAG, "stop tapped")
                onStop?.invoke()
            }
        }
        row.addView(stop)
        return row
    }

    /**
     * 应用图标：有就显示，没有就藏起来。
     *
     * 「有就显示」的代价只是一次 `loadIcon`，但收益很直接：用户一眼看到是哪个应用
     * 在被动，而不是只有一句「DSH 正在操作」。
     */
    private fun applyIcon(packageName: String) {
        val view = iconView ?: return
        if (packageName.isEmpty()) {
            view.visibility = View.GONE
            view.setImageDrawable(null)
            iconPackage = ""
            return
        }
        if (packageName == iconPackage && view.visibility == View.VISIBLE) return
        val drawable = runCatching { app.packageManager.getApplicationIcon(packageName) }.getOrNull()
        if (drawable == null) {
            view.visibility = View.GONE
            view.setImageDrawable(null)
            iconPackage = ""
            return
        }
        iconPackage = packageName
        view.setImageDrawable(drawable)
        view.visibility = View.VISIBLE
    }

    // ── 计时器 ───────────────────────────────────────────────────────────

    private fun scheduleIdle() {
        cancelTimers()
        val task = Runnable {
            Log.i(TAG, "overlay idle for ${IDLE_MS}ms, hiding")
            detach(animate = true)
        }
        idleTask = task
        main.postDelayed(task, IDLE_MS)
    }

    private fun scheduleFade(holdMs: Long) {
        fadeTask?.let { main.removeCallbacks(it) }
        val task = Runnable { detach(animate = true) }
        fadeTask = task
        main.postDelayed(task, holdMs.coerceAtLeast(0L))
    }

    private fun cancelTimers() {
        idleTask?.let { main.removeCallbacks(it) }
        fadeTask?.let { main.removeCallbacks(it) }
        idleTask = null
        fadeTask = null
    }

    // ── 拖动 ─────────────────────────────────────────────────────────────

    /**
     * 拖动 + 松手吸边。
     *
     * `downX/downY` 用 `rawX/rawY`（屏幕坐标），不用 `getX()`：后者是相对父容器
     * 的坐标，而父容器就是我们自己 —— 边拖边变，位移会累积错乱。
     */
    private inner class DragListener(
        private val layout: WindowManager.LayoutParams,
    ) : View.OnTouchListener {

        private var downRawX = 0f
        private var downRawY = 0f
        private var startX = 0
        private var startY = 0
        private var dragging = false

        override fun onTouch(view: View, event: MotionEvent): Boolean {
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downRawX = event.rawX
                    downRawY = event.rawY
                    startX = layout.x
                    startY = layout.y
                    dragging = false
                    return true
                }

                MotionEvent.ACTION_MOVE -> {
                    val dx = (event.rawX - downRawX).toInt()
                    val dy = (event.rawY - downRawY).toInt()
                    if (!dragging && (kotlin.math.abs(dx) > touchSlop || kotlin.math.abs(dy) > touchSlop)) {
                        dragging = true
                    }
                    if (dragging) {
                        layout.x = startX + dx
                        layout.y = startY + dy
                        runCatching { windowManager?.updateViewLayout(view, layout) }
                    }
                    return true
                }

                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    if (dragging) snapToEdge(view, layout)
                    dragging = false
                    return true
                }
            }
            return false
        }

        private val touchSlop: Int
            get() = android.view.ViewConfiguration.get(app).scaledTouchSlop
    }

    private fun snapToEdge(view: View, layout: WindowManager.LayoutParams) {
        val screenW = screenWidth()
        val screenH = screenHeight()
        val width = view.width
        val height = view.height
        val margin = dp(EDGE_MARGIN_DP)
        val center = layout.x + width / 2
        layout.x = if (center < screenW / 2) margin else screenW - width - margin
        layout.y = layout.y.coerceIn(margin, maxOf(margin, screenH - height - margin))
        runCatching { windowManager?.updateViewLayout(view, layout) }
    }

    // ── 小工具 ───────────────────────────────────────────────────────────

    private fun header(action: String): String = "DSH 正在操作 · $action"

    private fun dp(value: Int): Int =
        (value * app.resources.displayMetrics.density).toInt().coerceAtLeast(if (value > 0) 1 else 0)

    private fun screenWidth(): Int = app.resources.displayMetrics.widthPixels

    private fun screenHeight(): Int = app.resources.displayMetrics.heightPixels

    companion object {
        private const val TAG = "DshPhoneOverlay"

        /** `show` 在没有悬浮窗权限时返回的错误码。 */
        const val ERROR_PERMISSION = "overlay-permission-required"

        private const val HEIGHT_DP = 40
        private const val MIN_WIDTH_DP = 168
        private const val TOP_MARGIN_DP = 28
        private const val EDGE_MARGIN_DP = 8

        private const val BACKGROUND = 0xE6232529.toInt()
        private const val STROKE = 0x33FFFFFF
        private const val TEXT = 0xFFF1F2F4.toInt()
        private const val STOP_TEXT = 0xFFFF8A80.toInt()
        private const val STOP_BACKGROUND = 0x33FF5252
        private const val STOP_LABEL = "停止"

        private const val FADE_MS = 180L

        /** 3 分钟无操作自动隐藏（上游同一条规则，见 plugin.mjs 的系统提示第 5 条）。 */
        const val IDLE_MS = 180_000L

        fun canDrawOverlay(context: Context): Boolean =
            runCatching { Settings.canDrawOverlays(context) }.getOrDefault(false)

        internal fun create(appContext: Context): PhoneOverlay = PhoneOverlay(appContext)
    }
}

/**
 * 全局单例：悬浮条只能有一个，而调用方（HTTP 工具服务、停止按钮）分布在不同的
 * 线程与不同的类里。每次 `new` 一个会得到两根叠在一起的胶囊。
 */
object PhoneOverlays {

    @Volatile
    private var instance: PhoneOverlay? = null

    fun of(context: Context): PhoneOverlay {
        instance?.let { return it }
        synchronized(this) {
            instance?.let { return it }
            val created = PhoneOverlay.create(context.applicationContext)
            instance = created
            return created
        }
    }

    /** 已有实例就摘掉，没有就什么都不做（不创建）。 */
    fun hideIfAny() {
        instance?.hide()
    }

    fun destroyIfAny() {
        instance?.destroy()
        instance = null
    }
}
