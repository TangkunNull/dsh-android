// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.phone

import android.accessibilityservice.AccessibilityServiceInfo
import android.content.Context
import android.view.accessibility.AccessibilityManager
import java.io.File
import java.io.IOException
import org.json.JSONArray
import org.json.JSONObject

/**
 * `filesDir/phone-settings.json` 的读写，以及「手机助手」的全部可配置项。
 *
 * 为什么是文件而不是 SharedPreferences：宿主进程（`:harness`）、UI 进程（Flutter）
 * 和无障碍服务要读同一份值。SharedPreferences 有 per-process 缓存，跨进程读到的
 * 是启动时的那一份快照 —— 「用户在设置页关了开关，工具还在动屏幕」正是这种 bug
 * 的典型形态。JSON 文件每次现读，代价是几百字节。
 *
 * 取值语义（本轮起全部生效）：
 *
 * * `enabled=false` —— 工具服务直接回 `phone-not-enabled`，不碰无障碍。
 * * `confirm` —— **真的会拦**。`always` 直接执行；`session` 每个会话问一次；
 *   `each` 每次状态变更类调用都问。审批走运行时的 `ctx.approval`（Flutter 已有
 *   审批卡片），只读类工具（读屏 / 应用列表 / 截图 / 看小窗）从不询问。
 * * `screenshotMode` —— `a11y` 走无障碍截图；`projection-each` 每次弹系统录屏
 *   授权；`projection-session` 授权一次保持到用户停止（见 ScreenCaptureManager）。
 */
object PhoneSettings {

    const val FILE_NAME = "phone-settings.json"

    /** 受保护名单单独一个文件：它是安全边界，不该和「确认档位」一起被覆盖写掉。 */
    const val PROTECTED_FILE_NAME = "phone-protected.json"

    const val CONFIRM_EACH = "each"
    const val CONFIRM_SESSION = "session"
    const val CONFIRM_ALWAYS = "always"

    const val SHOT_A11Y = "a11y"
    const val SHOT_PROJECTION_EACH = "projection-each"
    const val SHOT_PROJECTION_SESSION = "projection-session"

    private val CONFIRM_VALUES = linkedSetOf(CONFIRM_EACH, CONFIRM_SESSION, CONFIRM_ALWAYS)
    private val SHOT_VALUES = linkedSetOf(SHOT_A11Y, SHOT_PROJECTION_EACH, SHOT_PROJECTION_SESSION)

    /** 一份完整快照。[protectedApps] 是本次快照里**生效**的名单（已与文件合并）。 */
    data class Snapshot(
        val enabled: Boolean,
        val confirm: String,
        val screenshotMode: String,
        /** 操作时是否显示悬浮条（默认开）。真值在这里，原生侧每次动作前现读。 */
        val overlay: Boolean,
        val protectedApps: List<String>,
    )

    fun file(context: Context): File = File(context.filesDir, FILE_NAME)

    fun protectedFile(context: Context): File = File(context.filesDir, PROTECTED_FILE_NAME)

    /**
     * 读一次。文件不存在 / 半截 / 字段非法都退回默认值 —— 设置文件坏了不能让
     * 整个手机助手功能（连同工具服务）起不来。
     */
    fun read(context: Context): Snapshot {
        val json = runCatching { JSONObject(file(context).readText()) }.getOrNull()
        val confirm = json?.optString("confirm", CONFIRM_EACH) ?: CONFIRM_EACH
        val shot = json?.optString("screenshotMode", SHOT_A11Y) ?: SHOT_A11Y
        val fromSettings = json?.optJSONArray("protectedApps").toStringList()
        return Snapshot(
            enabled = json?.optBoolean("enabled", false) ?: false,
            confirm = if (confirm in CONFIRM_VALUES) confirm else CONFIRM_EACH,
            screenshotMode = if (shot in SHOT_VALUES) shot else SHOT_A11Y,
            // 默认 **true**：悬浮条是「用户能随时按停止」的唯一入口，缺省关掉等于
            // 让第一次使用的人先去设置里找一遍。
            overlay = json?.optBoolean("overlay", true) ?: true,
            protectedApps = PhoneProtectedApps.load(context, fromSettings),
        )
    }

    /**
     * 局部更新：null 表示「这一项不变」。
     *
     * 非法枚举值抛 [IllegalArgumentException] 而不是静默落回默认 —— 设置页传错
     * 一个字，用户点完看到的是「每次都询问」，而他点的是「始终免确认」。
     */
    @Synchronized
    fun update(
        context: Context,
        enabled: Boolean? = null,
        confirm: String? = null,
        screenshotMode: String? = null,
        overlay: Boolean? = null,
        protectedApps: List<String>? = null,
    ): Snapshot {
        if (confirm != null && confirm !in CONFIRM_VALUES) {
            throw IllegalArgumentException("confirm 只能是 each / session / always，收到 $confirm")
        }
        if (screenshotMode != null && screenshotMode !in SHOT_VALUES) {
            throw IllegalArgumentException(
                "screenshotMode 只能是 a11y / projection-each / projection-session，收到 $screenshotMode",
            )
        }
        val current = read(context)
        val next = Snapshot(
            enabled = enabled ?: current.enabled,
            confirm = confirm ?: current.confirm,
            screenshotMode = screenshotMode ?: current.screenshotMode,
            overlay = overlay ?: current.overlay,
            protectedApps = protectedApps?.let { PhoneProtectedApps.sanitize(it) } ?: current.protectedApps,
        )
        write(context, next)
        if (protectedApps != null) PhoneProtectedApps.save(context, next.protectedApps)
        return next
    }

    /** 原子写：先写 `.tmp` 再 rename，读者要么看到旧的完整内容要么看到新的完整内容。 */
    private fun write(context: Context, snapshot: Snapshot) {
        val json = JSONObject()
            .put("enabled", snapshot.enabled)
            .put("confirm", snapshot.confirm)
            .put("screenshotMode", snapshot.screenshotMode)
            .put("overlay", snapshot.overlay)
            .put("protectedApps", JSONArray(snapshot.protectedApps))
        val body = json.toString()
        val target = file(context)
        val tmp = File(target.parentFile, "$FILE_NAME.tmp")
        try {
            tmp.writeText(body)
            // 名单里有包名，不含密钥，但仍按私有权限落盘：这棵树在别的 App 眼里
            // 不该存在，而 filesDir 的 0700 只有一道。
            privatePermissions(tmp)
            if (!tmp.renameTo(target)) {
                target.delete()
                if (!tmp.renameTo(target)) throw IOException("cannot replace ${target.absolutePath}")
            }
            privatePermissions(target)
        } catch (e: Exception) {
            runCatching { tmp.delete() }
            throw e
        }
    }

    /**
     * 给 UI 通道的状态快照（`ai.dsh/host` 的 `phoneStatus`）。
     *
     * `supported` 恒为 true：这个模块只在 Android 上编译。留这个字段是为了让
     * Dart 侧不用靠平台判断，桌面/测试拿不到通道时走的是「未接入」，不是 false。
     */
    fun status(context: Context): Map<String, Any> {
        val snap = read(context)
        // 名单本体：设置页要列出「包名 + 应用名」并支持移除，只给数量不够。
        // `installed=false` 表示这个包只写在名单里、机器上没装（默认名单包含
        // 多家银行，用户可能一个都没装）。
        val protectedApps = ArrayList<Map<String, Any>>(snap.protectedApps.size)
        for (pkg in snap.protectedApps) {
            val label = PhoneAppLauncher.labelOf(context, pkg)
            protectedApps.add(
                linkedMapOf(
                    "package" to pkg,
                    "name" to label.ifEmpty { pkg },
                    "installed" to label.isNotEmpty(),
                ),
            )
        }
        return linkedMapOf(
            "supported" to true,
            "enabled" to snap.enabled,
            "a11y" to isAccessibilityEnabled(context),
            "notification" to isNotificationGranted(context),
            "confirm" to snap.confirm,
            "screenshotMode" to snap.screenshotMode,
            // 悬浮条：开关是用户偏好（文件里），权限是系统状态（现查）。
            // 两者分开回给 UI —— 合一个布尔值的话，页面就无法表达「开关开着但没授权」，
            // 而那正是用户要去点「授予悬浮窗权限」的那一刻。
            "overlay" to snap.overlay,
            "overlayPermission" to PhoneOverlay.canDrawOverlay(context),
            // 中文输入那一行的真值：装没装（组件在不在）、系统里启用没启用。
            "imeInstalled" to PhoneImeProtocol.isInstalled(context),
            "imeEnabled" to PhoneImeProtocol.isEnabled(context),
            "imeId" to PhoneImeProtocol.selfImeId(context),
            "protectedCount" to snap.protectedApps.size,
            "protectedApps" to protectedApps,
            // 「保持录屏授权」当前是不是真的在授权状态。真值在 ScreenCaptureManager
            // 的进程内单例（MediaProjection 无法跨进程传递）。
            "screenCaptureSession" to ScreenCaptureManager.isSessionActive(),
        )
    }

    /**
     * 无障碍服务是否在系统里被打开。
     *
     * 用 AccessibilityManager 而不是读 `ENABLED_ACCESSIBILITY_SERVICES` 字符串：
     * 后者在不同 ROM 上的分隔符/大小写不一致，而且宿主进程与 UI 进程要读到同一个
     * 结论 —— 系统服务两边都能问，静态字段不行。
     */
    fun isAccessibilityEnabled(context: Context): Boolean {
        val manager = context.getSystemService(Context.ACCESSIBILITY_SERVICE) as? AccessibilityManager
            ?: return false
        val expected = PhoneAccessibilityService::class.java.name
        val enabled = manager.getEnabledAccessibilityServiceList(AccessibilityServiceInfo.FEEDBACK_ALL_MASK)
        for (info in enabled) {
            val component = info.resolveInfo?.serviceInfo ?: continue
            if (component.packageName == context.packageName && component.name == expected) return true
        }
        return false
    }

    /**
     * 通知权限。API 33 起是运行时权限，之前装了就有 —— 这里的答案只影响
     * 设置页那一行显示什么，不影响工具工作。
     */
    fun isNotificationGranted(context: Context): Boolean =
        if (android.os.Build.VERSION.SDK_INT < 33) {
            true
        } else {
            context.checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) ==
                android.content.pm.PackageManager.PERMISSION_GRANTED
        }

    /** 0600：属主可读写，组/其他一律拒绝。 */
    fun privatePermissions(file: File) {
        runCatching {
            file.setReadable(false, false)
            file.setWritable(false, false)
            file.setReadable(true, true)
            file.setWritable(true, true)
        }
    }

    private fun JSONArray?.toStringList(): List<String>? {
        if (this == null) return null
        val out = ArrayList<String>(length())
        for (i in 0 until length()) {
            val v = optString(i, "")
            if (v.isNotEmpty()) out.add(v)
        }
        return out
    }
}

/**
 * 受保护应用名单。
 *
 * 语义（与 DSH Go 一致）：名单内的应用**不能启动、不能读屏、不能操作**。审批
 * 等待期间用户把某个包加进来，也要在派发动作前再拦一次 —— 所以 [isProtected]
 * 每次现读文件，不做进程内缓存。
 *
 * 微信（`com.tencent.mm`）**故意不在默认名单里**：它的聊天界面与「付款」界面是同
 * 一个包，拦了整个包等于让「给同事发条消息」也做不了；只拦付款需要读屏后判定，
 * 那是下一轮的事。这条注释是给下一个改名单的人看的，别当成遗漏。
 */
object PhoneProtectedApps {

    val DEFAULTS: List<String> = listOf(
        // 系统设置：改无障碍/权限/开发者选项会把用户锁在外面。
        "com.android.settings",
        // 安装器：装包是不可逆操作。
        "com.android.packageinstaller",
        "com.google.android.packageinstaller",
        // 支付与银行。
        "com.eg.android.AlipayGphone",      // 支付宝
        "com.unionpay",                      // 云闪付
        "com.icbc",                          // 工行
        "com.chinamworld.main",              // 建行
        "com.chinamworld.bocmbci",           // 中行
        "com.bankcomm.Bankcomm",             // 交行
        "com.cmbchina.ccd.pluto.cmbActivity", // 招行
        "com.cgbchina.xpt",                  // 广发
        "com.spdb.mobilebank.per",           // 浦发
    )

    /** 名单去重、去空白、丢掉明显不是包名的项。 */
    fun sanitize(values: List<String>): List<String> {
        val out = LinkedHashSet<String>()
        for (raw in values) {
            val v = raw.trim()
            if (v.isEmpty() || !v.contains('.')) continue
            out.add(v)
        }
        return out.toList()
    }

    /**
     * 生效名单：`phone-protected.json` 优先，其次 `phone-settings.json` 里的副本，
     * 都没有才用默认值。三个来源是同一份数据的三个视角，不是三个开关。
     */
    fun load(context: Context, fromSettings: List<String>?): List<String> {
        val fromFile = runCatching {
            val json = JSONObject(PhoneSettings.protectedFile(context).readText())
            val arr = json.optJSONArray("apps") ?: JSONArray()
            val out = ArrayList<String>(arr.length())
            for (i in 0 until arr.length()) {
                val v = arr.optString(i, "")
                if (v.isNotEmpty()) out.add(v)
            }
            out
        }.getOrNull()
        val effective = fromFile?.takeIf { it.isNotEmpty() } ?: fromSettings?.takeIf { it.isNotEmpty() }
        return sanitize(effective ?: DEFAULTS)
    }

    /** 整体覆盖式写入（设置页「受保护应用」就是这么写的：每次都发完整名单）。 */
    @Synchronized
    fun save(context: Context, apps: List<String>) {
        val cleaned = sanitize(apps)
        val json = JSONObject().put("apps", JSONArray(cleaned))
        val target = PhoneSettings.protectedFile(context)
        val tmp = File(target.parentFile, "${PhoneSettings.PROTECTED_FILE_NAME}.tmp")
        try {
            tmp.writeText(json.toString())
            PhoneSettings.privatePermissions(tmp)
            if (!tmp.renameTo(target)) {
                target.delete()
                if (!tmp.renameTo(target)) throw IOException("cannot replace ${target.absolutePath}")
            }
            PhoneSettings.privatePermissions(target)
        } catch (e: Exception) {
            runCatching { tmp.delete() }
            throw e
        }
    }

    fun isProtected(context: Context, packageName: String): Boolean {
        if (packageName.isEmpty()) return false
        return load(context, PhoneSettings.read(context).protectedApps).contains(packageName)
    }
}
