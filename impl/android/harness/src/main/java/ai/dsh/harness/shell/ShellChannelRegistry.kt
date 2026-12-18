// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.shell

import android.content.Context
import android.content.pm.PackageManager
import android.util.Log
import rikka.shizuku.Shizuku

/**
 * 选一条能用的 shell 通道，并把「为什么不能用」讲清楚。
 *
 * ## 优先级：Shizuku → 无线调试 → none
 *
 * Shizuku 排在前面不是因为它更好，而是因为它**不需要用户记两个端口**：授权一次
 * 之后一直可用，而无线调试的端口每次开关无线调试都会变。两者都不可用时返回
 * [Kind.NONE]，此时所有虚拟屏工具回 `phone-shell-unavailable` 并给出配置指引 ——
 * 不假装能操作（纯无障碍做不到，这是平台限制，不是本轮没做）。
 *
 * ## 状态变化通知
 *
 * UI 在虚拟屏页面上停留时可能需要知道「用户刚在 Shizuku 里点了同意」。监听器只
 * 用于页面刷新，不做任何业务判断；真值永远现查（[status]），因为 Shizuku 的
 * binder 可能在任何时刻死掉，缓存一个布尔值只会得到过期结论。
 */
object ShellChannelRegistry {

    private const val TAG = "DshShell"

    /** 给模型/用户的统一说明。三条失败路径（无通道 / 无授权 / 已断开）都用它兜底。 */
    const val CONFIGURE_HINT =
        "在「设置 → 手机助手 → 虚拟屏」里配置：装 Shizuku 并授权，或用无线调试配对（需要配对码 + 两个端口）"

    private val listeners = LinkedHashSet<(Map<String, Any>) -> Unit>()

    @Volatile
    private var shizuku: ShizukuChannel? = null

    @Volatile
    private var adb: AdbChannel? = null

    @Volatile
    private var permissionListenerInstalled = false

    /** 幂等。第一次调用时挂 Shizuku 的授权结果监听。 */
    @Synchronized
    fun init(context: Context) {
        val app = context.applicationContext
        if (shizuku == null) shizuku = ShizukuChannel(app)
        if (adb == null) adb = AdbChannel(app)
        if (!permissionListenerInstalled) {
            permissionListenerInstalled = true
            runCatching {
                Shizuku.addRequestPermissionResultListener { requestCode, grantResult ->
                    Log.i(TAG, "shizuku permission result: code=$requestCode granted=${grantResult == PackageManager.PERMISSION_GRANTED}")
                    // 授权变了，用户服务可能还是旧的状态：强制重建一次。
                    if (grantResult != PackageManager.PERMISSION_GRANTED) shizuku?.invalidate()
                    notifyChanged(app)
                }
            }.onFailure { Log.w(TAG, "cannot watch shizuku permission: ${it.javaClass.simpleName}") }
        }
    }

    fun shizuku(context: Context): ShizukuChannel {
        init(context)
        return shizuku!!
    }

    fun adb(context: Context): AdbChannel {
        init(context)
        return adb!!
    }

    /** 当前选中的通道。调用方不应缓存它 —— Shizuku 可能被系统杀掉。 */
    fun current(context: Context): ShellChannel {
        init(context)
        val shizukuChannel = shizuku!!
        if (shizukuChannel.isAvailable()) return shizukuChannel
        val adbChannel = adb!!
        if (adbChannel.isAvailable()) return adbChannel
        return NoneChannel
    }

    /**
     * 跑一条命令。没有通道时抛 [ShellUnavailableException]，模型据此提示用户去配置。
     *
     * 通道在调用**过程中**失效（binder 死 / 连接断）时，代码里会再试另一条：
     * 用户同时配好了两条通道的情况下，不该因为 Shizuku 被冻结就整个功能不可用。
     */
    suspend fun exec(context: Context, cmd: String, timeoutMs: Long = ShellChannel.DEFAULT_TIMEOUT_MS): ShellResult {
        init(context)
        val shizukuChannel = shizuku!!
        val adbChannel = adb!!
        val candidates = ArrayList<ShellChannel>(2)
        if (shizukuChannel.isAvailable()) candidates.add(shizukuChannel)
        if (adbChannel.isAvailable()) candidates.add(adbChannel)
        if (candidates.isEmpty()) {
            throw ShellUnavailableException(
                ShellUnavailableException.CODE,
                "没有可用的 shell 通道：纯无障碍无法把第三方应用开进虚拟屏，也无法向指定屏幕注入输入。$CONFIGURE_HINT",
            )
        }
        var lastError: ShellUnavailableException? = null
        for (channel in candidates) {
            try {
                return channel.exec(cmd, timeoutMs)
            } catch (e: ShellUnavailableException) {
                Log.w(TAG, "${channel.kind.id} channel failed: ${e.message}")
                lastError = e
            }
        }
        throw lastError ?: ShellUnavailableException(ShellUnavailableException.CODE, "shell 通道不可用。$CONFIGURE_HINT")
    }

    /** 让 UI 主动刷新（比如配对成功后）。 */
    fun notifyChanged(context: Context) {
        val snapshot = status(context)
        val current = synchronized(listeners) { listeners.toList() }
        for (listener in current) {
            runCatching { listener(snapshot) }
        }
    }

    fun addListener(listener: (Map<String, Any>) -> Unit) {
        synchronized(listeners) { listeners.add(listener) }
    }

    fun removeListener(listener: (Map<String, Any>) -> Unit) {
        synchronized(listeners) { listeners.remove(listener) }
    }

    /**
     * 给 Dart 的状态快照。
     *
     * `connected` / `paired` 是**上一次操作的结果**，不是实时的握手状态：真去握一次手
     * 要几百毫秒，状态页每秒刷新一次会把电池和 CPU 白烧。`kind` 才是「现在能不能用」
     * 的权威结论（它走的是便宜的 [ShellChannel.isAvailable]）。
     */
    fun status(context: Context): Map<String, Any> {
        init(context)
        val shizukuChannel = shizuku!!
        val adbChannel = adb!!
        val adbState = adbChannel.state()
        val kind = when {
            shizukuChannel.isAvailable() -> ShellChannel.Kind.SHIZUKU
            adbChannel.isAvailable() -> ShellChannel.Kind.ADB
            else -> ShellChannel.Kind.NONE
        }
        val hint = when {
            kind != ShellChannel.Kind.NONE -> ""
            shizukuChannel.binderAlive() && !shizukuChannel.permissionGranted() ->
                "Shizuku 已运行，但本应用还没有获得授权：点「授权 Shizuku」"
            else -> CONFIGURE_HINT
        }
        return linkedMapOf(
            "kind" to kind.id,
            "available" to (kind != ShellChannel.Kind.NONE),
            "hint" to hint,
            "shizuku" to linkedMapOf(
                "running" to shizukuChannel.binderAlive(),
                "granted" to shizukuChannel.permissionGranted(),
                "rationale" to shizukuChannel.shouldShowRationale(),
            ),
            "adb" to linkedMapOf(
                "paired" to adbState.paired,
                "connected" to adbState.connected,
                "connectPort" to adbState.connectPort,
            ),
            "canTextNonAscii" to false,
        )
    }

    /**
     * 等用户点完 Shizuku 的授权框。
     *
     * 为什么用轮询而不是监听：授权结果只有 Shizuku 自己知道（13.x 不再回调
     * `Activity.onRequestPermissionsResult`），监听器已经装了一个用于刷新状态；
     * 再挂一个「一次性等待」的监听器要处理超时/取消/重复注册三种边界，而 250ms
     * 一次读一个权限位（binder 本地调用）足够便宜。等待本身发生在 UI 的一次
     * 调用里，用户看得见「等待授权」的提示。
     */
    suspend fun awaitShizukuPermission(context: Context, timeoutMs: Long): Boolean {
        init(context)
        val channel = shizuku!!
        if (channel.permissionGranted()) return true
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            kotlinx.coroutines.delay(250)
            if (channel.permissionGranted()) return true
            // binder 都没了，等下去也不会有结果（用户可能把 Shizuku 卸载了）。
            if (!channel.binderAlive()) return false
        }
        return channel.permissionGranted()
    }

    /** 兜底通道：永远不可用。用它而不是 `null`，调用点就不必到处判空。 */
    private object NoneChannel : ShellChannel {        override val kind: ShellChannel.Kind = ShellChannel.Kind.NONE

        override fun isAvailable(): Boolean = false

        override suspend fun exec(cmd: String, timeoutMs: Long): ShellResult = throw ShellUnavailableException(
            ShellUnavailableException.CODE,
            "没有可用的 shell 通道。$CONFIGURE_HINT",
        )
    }
}
