// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.phone

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.graphics.Bitmap
import android.graphics.Path
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.util.Base64
import android.util.Log
import android.view.Display
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import java.io.ByteArrayOutputStream
import java.util.ArrayDeque
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import org.json.JSONArray
import org.json.JSONObject

/**
 * 无障碍服务：读屏 + 手势 + 截图。这是「手机助手」在原生侧唯一的执行体。
 *
 * 它跑在 App 的默认进程（不是 `:harness`）：系统绑定无障碍服务的进程由 manifest
 * 里的组件声明决定，放在默认进程能让系统在 App 被回收后仍持有这条连接，而
 * `:harness` 是随运行时生灭的前台服务进程。工具服务因此也放在默认进程（见
 * [PhoneToolService]），两者之间不需要任何 IPC。
 *
 * ## 读屏的形状
 *
 * `rootInActiveWindow` 是一棵树；模型要的是**扁平的、可点的**列表。上限写在
 * [MAX_NODES] / [MAX_DEPTH]：真实页面（尤其 WebView、长列表）节点数可以是五位数，
 * 原样序列化会把一次工具调用变成几百 KB 的上下文，而且耗时在主线程。超限时截断
 * 并标 `truncated=true` —— 让模型知道「你看到的不是全部」，而不是以为列表就这么点。
 *
 * ## 打码
 *
 * 银行卡 / 身份证 / 手机号在**读屏文本**里打码（[redact]）。这不是可选项：读屏
 * 结果会进模型上下文，而用户没同意把卡号发给任何人。截图**不打码** —— 像素级
 * 打码要么漏（换行、旋转、表格），要么把整张图毁掉；本轮的做法是 `phone_screenshot`
 * 的工具描述里明确禁止在密码/支付/验证码页面使用，并由模型侧的交还规则兜底。
 *
 * ## 服务状态怎么暴露
 *
 * 没有 kotlinx-coroutines 依赖（harness 模块刻意只有 android + org.json），
 * 所以「StateFlow 或回调」这里给的是**回调 + 静态可见性判断**：
 *
 * * 同进程（工具服务）：[isConnected] + [addListener]/[removeListener]。
 * * 跨进程（`:harness`、Flutter 的 `phoneStatus`）：[PhoneSettings.isAccessibilityEnabled]
 *   问系统，不读静态字段（静态字段在另一个进程里永远是 null）。
 */
class PhoneAccessibilityService : AccessibilityService() {

    companion object {
        private const val TAG = "DshPhone"

        /** 节点上限。见类注释：超过这个数，上下文成本比信息增益高。 */
        const val MAX_NODES = 2000

        /** 深度上限。50 层已经覆盖所有真实布局（最深的 React Native 树约 30 层）。 */
        const val MAX_DEPTH = 50

        /** 单条文本上限：一行 UI 文本超过 400 字基本都是正文，不是控件。 */
        const val MAX_TEXT = 400

        private const val TAP_DURATION_MS = 60L
        private const val GESTURE_TIMEOUT_MS = 5_000L
        private const val SCREENSHOT_TIMEOUT_MS = 8_000L

        private val instance = AtomicReference<PhoneAccessibilityService?>(null)

        /** 同进程监听器（工具服务启动时关心「现在能不能执行动作」）。 */
        private val listeners = LinkedHashSet<(Boolean) -> Unit>()

        /** 当前进程里服务是否已连接。**不要跨进程读这个值**，见类注释。 */
        fun isConnected(): Boolean = instance.get() != null

        /**
         * 取当前实例；没连上就抛 `phone-a11y-off`。
         *
         * 这个错误码是给模型看的：它会去看设置页的无障碍行，而不是反复重试工具。
         */
        fun requireConnected(): PhoneAccessibilityService =
            instance.get() ?: throw PhoneActionException(
                "phone-a11y-off",
                "无障碍服务未开启：请在「设置 → 手机助手 → 无障碍」里打开「DSH 手机助手」，「去开启」会跳到系统设置",
            )

        fun addListener(listener: (Boolean) -> Unit) {
            synchronized(listeners) { listeners.add(listener) }
            listener(isConnected())
        }

        fun removeListener(listener: (Boolean) -> Unit) {
            synchronized(listeners) { listeners.remove(listener) }
        }

        private fun notifyConnection(connected: Boolean) {
            val snapshot = synchronized(listeners) { listeners.toList() }
            for (listener in snapshot) {
                runCatching { listener(connected) }
            }
        }

        /**
         * 敏感信息打码：保留前 4 后 4，中间一律 `*`。
         *
         * 三条规则的顺序是**故意的**：18 位身份证（末位可能是 X）先匹配，其次
         * 11 位手机号，最后才是 13–19 位银行卡。反过来的话，18 位身份证会被当
         * 银行卡吃掉，区间判断就乱了。
         *
         * 边界用 `(?<!\d)` / `(?!\d)` 而不是 `\b`：中文文本里数字紧贴汉字时
         * `\b` 不成立（汉字也算 word char），会整条漏掉，这正是要防的那种漏。
         */
        fun redact(text: String): String {
            if (text.isEmpty()) return text
            return REDACT_PATTERN.replace(text) { match ->
                val raw = match.value
                if (raw.length <= 8) raw else raw.substring(0, 4) + "*".repeat(raw.length - 8) + raw.substring(raw.length - 4)
            }
        }

        private val REDACT_PATTERN =
            Regex("(?<!\\d)(?:\\d{17}[\\dXx]|1\\d{10}|\\d{13,19})(?!\\d)")
    }

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance.set(this)
        notifyConnection(true)
        Log.i(TAG, "accessibility service connected")
        // 服务先连上、运行时后启动（或反过来）都要能工作：这里顺手把工具服务
        // 拉起来，端点文件就会出现；运行时起来后直接读得到。
        runCatching { PhoneToolService.start(this) }
            .onFailure { Log.w(TAG, "cannot start phone tool service", it) }
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        // v1 不推送事件：模型按需 `phone_screen` 拉一次快照，比订阅流更省上下文，
        // 也不会在没有请求时把用户界面内容读进进程。事件类型仍然要在 XML 里声明，
        // 否则系统连「窗口变了」都不会告诉服务，服务会被判成无活动而降权。
    }

    override fun onInterrupt() {
        // 系统要求实现。没有需要中断的长任务（截图走一次性回调）。
    }

    override fun onUnbind(intent: android.content.Intent?): Boolean {
        instance.set(null)
        notifyConnection(false)
        runCatching { PhoneToolService.stop(this) }
        Log.i(TAG, "accessibility service unbound")
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        instance.set(null)
        notifyConnection(false)
        super.onDestroy()
    }

    // ── 读屏 ─────────────────────────────────────────────────────────────

    /** 遍历栈元素：节点 + 它离根的深度。 */
    private class Frame(val node: AccessibilityNodeInfo, val depth: Int)

    /**
     * 当前窗口的扁平节点列表。
     *
     * 返回值是给工具层直接拼 JSON 的 [JSONObject]：
     * `package` / `screen` / `nodes` / `nodeCount` / `truncated`。
     *
     * 抛 [PhoneActionException]：服务没连上或拿不到根节点 —— 这两种都是「现在
     * 不能读」，不是「页面上没有东西」，必须让调用方区分开。
     */
    fun screen(): JSONObject {
        val root = rootInActiveWindow
            ?: throw PhoneActionException(
                "phone-a11y-no-window",
                "读不到当前窗口（rootInActiveWindow 为空）：可能正处于锁屏、输入法或无窗口状态",
            )
        val out = JSONObject()
        val metrics = resources.displayMetrics
        out.put(
            "screen",
            JSONObject()
                .put("width", metrics.widthPixels)
                .put("height", metrics.heightPixels)
                .put("density", metrics.density),
        )
        out.put("package", root.packageName?.toString() ?: "")
        val nodes = JSONArray()
        var count = 0
        var truncated = false

        // 显式栈而不是递归：深度 50 × 分支度 30 的递归在 Kotlin 里会把 UI 线程
        // 的栈吃穿，而读屏是在 Binder 线程上调进来的，崩一次就是系统级 ANR 记录。
        val stack = ArrayDeque<Frame>()
        stack.addLast(Frame(root, 0))
        while (stack.isNotEmpty()) {
            val frame = stack.removeLast()
            if (count >= MAX_NODES) {
                truncated = true
                break
            }
            val node = frame.node
            nodes.put(describe(node))
            count += 1
            if (frame.depth >= MAX_DEPTH) {
                if (node.childCount > 0) truncated = true
                continue
            }
            for (i in node.childCount - 1 downTo 0) {
                val child = runCatching { node.getChild(i) }.getOrNull() ?: continue
                stack.addLast(Frame(child, frame.depth + 1))
            }
        }
        out.put("nodes", nodes)
        out.put("nodeCount", count)
        out.put("truncated", truncated)
        return out
    }

    /** 一个节点的模型可见投影。空字段不写，省上下文。 */
    private fun describe(node: AccessibilityNodeInfo): JSONObject {
        val json = JSONObject()
        json.put("id", node.viewIdResourceName ?: "")
        val text = node.text?.toString() ?: ""
        if (text.isNotEmpty()) json.put("text", redact(text).take(MAX_TEXT))
        val desc = node.contentDescription?.toString() ?: ""
        if (desc.isNotEmpty()) json.put("desc", redact(desc).take(MAX_TEXT))
        val bounds = Rect()
        node.getBoundsInScreen(bounds)
        json.put(
            "bounds",
            JSONArray().put(bounds.left).put(bounds.top).put(bounds.right).put(bounds.bottom),
        )
        json.put("clickable", node.isClickable)
        json.put("editable", node.isEditable)
        json.put("scrollable", node.isScrollable)
        json.put("cls", node.className?.toString() ?: "")
        json.put("pkg", node.packageName?.toString() ?: "")
        return json
    }

    // ── 动作 ─────────────────────────────────────────────────────────────

    /** 点击坐标。走 `dispatchGesture`：节点动作在 WebView / 自绘控件上大面积失效。 */
    fun tap(x: Float, y: Float) {
        val path = Path().apply { moveTo(clampX(x), clampY(y)) }
        dispatch(GestureDescription.StrokeDescription(path, 0, TAP_DURATION_MS), "tap")
    }

    /** 滑动。时长缺省 300 ms；小于 20 ms 的手势在多数 ROM 上不被识别为滑动。 */
    fun swipe(x1: Float, y1: Float, x2: Float, y2: Float, durationMs: Int) {
        val duration = durationMs.coerceIn(20, 10_000)
        val path = Path().apply {
            moveTo(clampX(x1), clampY(y1))
            lineTo(clampX(x2), clampY(y2))
        }
        dispatch(GestureDescription.StrokeDescription(path, 0, duration.toLong()), "swipe")
    }

    private fun dispatch(stroke: GestureDescription.StrokeDescription, label: String) {
        val gesture = GestureDescription.Builder().addStroke(stroke).build()
        val latch = CountDownLatch(1)
        var completed = false
        val accepted = dispatchGesture(
            gesture,
            object : GestureResultCallback() {
                override fun onCompleted(description: GestureDescription?) {
                    completed = true
                    latch.countDown()
                }

                override fun onCancelled(description: GestureDescription?) {
                    completed = false
                    latch.countDown()
                }
            },
            null,
        )
        if (!accepted) {
            throw PhoneActionException(
                "phone-gesture-rejected",
                "系统拒绝了这次手势（dispatchGesture 返回 false）：检查无障碍服务是否仍被系统绑定",
            )
        }
        if (!latch.await(GESTURE_TIMEOUT_MS, TimeUnit.MILLISECONDS)) {
            throw PhoneActionException(
                "phone-gesture-timeout",
                "手势 $label 在 ${GESTURE_TIMEOUT_MS}ms 内没有回调，视为未完成",
            )
        }
        if (!completed) {
            throw PhoneActionException(
                "phone-gesture-cancelled",
                "手势 $label 被系统取消（通常是被另一个手势或窗口变化打断）",
            )
        }
    }

    /**
     * 往当前焦点输入框写文本。
     *
     * `ACTION_SET_TEXT` 是唯一不依赖输入法的写入路径。失败时**不**退回「点击 +
     * 模拟按键」：那条路要求注入输入法或逐字 dispatchKeyEvent，前者要额外权限，
     * 后者在中英文/候选词状态下会写出乱码。所以失败就如实报，让模型改用
     * `phone_screen` 重新定位。
     */
    fun setText(text: String) {
        val root = rootInActiveWindow
            ?: throw PhoneActionException("phone-a11y-no-window", "读不到当前窗口，无法定位输入框")
        val target = root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
            ?: root.findFocus(AccessibilityNodeInfo.FOCUS_ACCESSIBILITY)
            ?: throw PhoneActionException(
                "phone-no-input",
                "当前没有获得焦点的输入框：先用 phone_tap 点一下输入框再写文本",
            )
        if (!target.isEditable) {
            throw PhoneActionException(
                "phone-no-input",
                "焦点节点不是可编辑输入框（${target.className}）：先 tap 到输入框上",
            )
        }
        val args = Bundle().apply {
            putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text)
        }
        val ok = target.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
        if (!ok) {
            throw PhoneActionException(
                "phone-set-text-failed",
                "ACTION_SET_TEXT 被拒绝：部分自绘输入框不接受程序写入。本轮不回退到模拟按键（会串输入法候选词），请改用 tap 让用户自己输入",
            )
        }
    }

    /**
     * 按键。
     *
     * back / home / recents 是全局动作，任何界面都成立。
     * enter 走 `ACTION_IME_ENTER`（API 30+）：它要求焦点在输入框上。
     * delete **不支持** —— 没有全局「退格」，而逐个设置文本会丢掉光标位置。
     */
    fun key(name: String): JSONObject {
        val normalized = name.trim().lowercase()
        val result = JSONObject().put("key", normalized)
        when (normalized) {
            "back" -> requireAccepted(performGlobalAction(GLOBAL_ACTION_BACK), "back")
            "home" -> requireAccepted(performGlobalAction(GLOBAL_ACTION_HOME), "home")
            "recents" -> requireAccepted(performGlobalAction(GLOBAL_ACTION_RECENTS), "recents")
            "enter" -> keyEnter()
            "delete" -> throw PhoneActionException(
                "phone-key-unsupported",
                "delete 本轮不支持：没有全局退格动作，而逐字改文本会丢光标。要么 tap 输入框让用户自己删，要么用 phone_text 整段重写",
            )
            else -> throw PhoneActionException(
                "phone-key-unsupported",
                "未知按键 $name：支持 back / home / recents / enter（delete 明确不支持）",
            )
        }
        return result
    }

    private fun keyEnter() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            throw PhoneActionException(
                "phone-key-unsupported",
                "enter 需要 Android 11（API 30）及以上：更低版本没有 ACTION_IME_ENTER",
            )
        }
        // ACTION_IME_ENTER 是 AccessibilityAction 的实例（API 30），不是
        // AccessibilityNodeInfo 上的 int 常量；performAction 收的是 action id。
        val action = AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id
        val focused = rootInActiveWindow?.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
        if (focused == null || !focused.performAction(action)) {
            throw PhoneActionException(
                "phone-key-not-delivered",
                "enter 没有送达：当前焦点不是输入框（先 tap 到输入框上）",
            )
        }
    }

    private fun requireAccepted(ok: Boolean, name: String) {
        if (!ok) throw PhoneActionException("phone-key-rejected", "系统拒绝了全局动作 $name")
    }

    // ── 截图 ─────────────────────────────────────────────────────────────

    /**
     * 反射调用 `takeScreenshot`。
     *
     * @return API 30–33 的 `boolean`（系统是否接受这次请求），或 API 34+ 的
     *   `null`（该版本的返回类型是 void，失败只能从回调里知道）。
     * @throws PhoneActionException 方法不存在或调用被拒绝时（自定义 ROM 上可能出现）。
     */
    private fun invokeTakeScreenshot(callback: TakeScreenshotCallback): Boolean? {
        return try {
            val method = AccessibilityService::class.java.getMethod(
                "takeScreenshot",
                Int::class.javaPrimitiveType,
                java.util.concurrent.Executor::class.java,
                TakeScreenshotCallback::class.java,
            )
            method.invoke(this, Display.DEFAULT_DISPLAY, mainExecutor, callback) as? Boolean
        } catch (e: NoSuchMethodException) {
            throw PhoneActionException(
                "phone-screenshot-unsupported",
                "这个 ROM 的 AccessibilityService 没有 takeScreenshot 方法（API ${Build.VERSION.SDK_INT}）：只能走 MediaProjection",
            )
        } catch (e: ReflectiveOperationException) {
            throw PhoneActionException(
                "phone-screenshot-failed",
                "调用 takeScreenshot 失败：${e.javaClass.simpleName}: ${e.message}",
            )
        }
    }

    /**
     * 当前活动窗口的包名；读不到时返回空串。
     *
     * 与 [screen] 的区别是**不抛异常**：它只用于审批文案里的「当前前台包名」，
     * 拿不到就少写一项，不能因为锁屏/无窗口就让整个审批流程失败（审批失败会
     * 直接把动作拦掉，代价远大于少一句上下文）。
     */
    fun foregroundPackage(): String = rootInActiveWindow?.packageName?.toString() ?: ""

    /**
     * 无障碍截图（API 30+），返回 PNG 的 base64。
     *
     * 为什么不用 MediaProjection：它每次都要一个系统弹窗（或一条长期会话），而无障碍
     * 截图在服务被授权之后不需要再确认 —— 这正是 `screenshotMode=a11y` 的意义。
     * API 28/29 没有这个 API（`takeScreenshot` 30 才有），明确报错而不是返回一张
     * 空图：设备是鸿蒙 3 / Android 10 底座时，用户必须知道「这台机器只能走录屏」。
     */
    fun screenshotPngBase64(): JSONObject {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            throw PhoneActionException(
                "phone-screenshot-unsupported",
                "此系统版本不支持无障碍截图（需要 Android 11 / API 30 及以上；当前 API ${Build.VERSION.SDK_INT}）。"
                    + "把「设置 → 手机助手 → 截图方式」改成「每次录屏授权」或「保持录屏授权直到关闭」后重试",
            )
        }
        val latch = CountDownLatch(1)
        var bitmap: Bitmap? = null
        var failure = ""
        val callback = object : TakeScreenshotCallback {
            override fun onSuccess(screenshot: ScreenshotResult) {
                try {
                    val buffer = screenshot.hardwareBuffer
                    try {
                        val wrapped = Bitmap.wrapHardwareBuffer(buffer, screenshot.colorSpace)
                        // 必须在 close() 之前 copy：硬件位图离开 buffer 就失效。
                        bitmap = wrapped?.copy(Bitmap.Config.ARGB_8888, false)
                    } finally {
                        buffer.close()
                    }
                } catch (e: Exception) {
                    failure = "解码截图失败：${e.javaClass.simpleName}: ${e.message}"
                } finally {
                    latch.countDown()
                }
            }

            override fun onFailure(errorCode: Int) {
                failure = "takeScreenshot 失败 errorCode=$errorCode（1=拒绝，2=无窗口，3=超时，4=内部错误）"
                latch.countDown()
            }
        }
        // 反射调用是**必须**的，不是风格选择：
        //
        // `AccessibilityService.takeScreenshot` 在 API 34 把返回类型从 `boolean`
        // 改成了 `void`。JVM 的方法描述符包含返回类型，所以编译在 android.jar 35
        // 上的 `invoke-virtual (...)V` 在 Android 11–13 的 `(...)Z` 实现上会抛
        // NoSuchMethodError —— 而 minSdk 是 28、目标机器里就有 Android 12/13。
        // 用 `getMethod(名字, 参数类型...)` 找方法（它不匹配返回类型），再按返回值
        // 判断：Boolean 是 API 30–33 的「系统是否接受」，null 是 API 34+ 的 void。
        val accepted = invokeTakeScreenshot(callback)
        if (accepted == false) {
            throw PhoneActionException(
                "phone-screenshot-rejected",
                "系统拒绝了截图请求：检查无障碍服务是否仍被绑定",
            )
        }
        if (!latch.await(SCREENSHOT_TIMEOUT_MS, TimeUnit.MILLISECONDS)) {
            throw PhoneActionException(
                "phone-screenshot-timeout",
                "截图回调在 ${SCREENSHOT_TIMEOUT_MS}ms 内没有返回",
            )
        }
        if (failure.isNotEmpty()) throw PhoneActionException("phone-screenshot-failed", failure)
        val image = bitmap ?: throw PhoneActionException("phone-screenshot-failed", "截图成功但解码为空")
        val bytes = ByteArrayOutputStream().use { out ->
            image.compress(Bitmap.CompressFormat.PNG, 100, out)
            out.toByteArray()
        }
        return JSONObject()
            .put("mediaType", "image/png")
            .put("width", image.width)
            .put("height", image.height)
            .put("bytes", bytes.size)
            .put("dataBase64", Base64.encodeToString(bytes, Base64.NO_WRAP))
    }

    // ── 坐标钳制 ─────────────────────────────────────────────────────────

    private fun clampX(x: Float): Float {
        val width = resources.displayMetrics.widthPixels.toFloat()
        return x.coerceIn(0f, width)
    }

    private fun clampY(y: Float): Float {
        val height = resources.displayMetrics.heightPixels.toFloat()
        return y.coerceIn(0f, height)
    }
}

/**
 * 一次动作的失败原因。带 `code` 是给工具层用的：模型看到的是人话，程序看到的是
 * 稳定标识，两边都不该靠解析 message 判断类型。
 */
class PhoneActionException(val code: String, override val message: String) : RuntimeException(message)
