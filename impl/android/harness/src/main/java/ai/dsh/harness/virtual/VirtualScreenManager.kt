// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.virtual

import android.app.ActivityOptions
import android.content.Context
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.os.Build
import android.util.Log
import ai.dsh.harness.phone.PhoneProtectedApps
import ai.dsh.harness.phone.PhoneSettings
import ai.dsh.harness.shell.ShellChannel
import ai.dsh.harness.shell.ShellChannelRegistry
import ai.dsh.harness.shell.ShellResult
import ai.dsh.harness.shell.ShellUnavailableException
import java.util.Locale

/**
 * 进程级虚拟屏管理：一个进程只允许存在一个小窗。
 *
 * ## 为什么是单例 + 只允许一个
 *
 * 两个理由都是硬的：
 *
 * 1. 同时开两屏时，`input --display` 的 id 会变，而模型拿到的坐标基准只有一个。
 *    要让模型同时操作两个屏，工具协议得先有 handle 概念 —— 那是另一轮的事。
 * 2. 每屏一块 1080×1920 的 ImageReader + 双缓冲 ≈ 24 MB，中低端设备第三块就会 OOM。
 *
 * 覆盖式行为（open 时先关旧的）比报错好：用户点第二个应用时的意图一定是「换一个」。
 *
 * ## 创建路径（这是本轮最需要如实记录的一处）
 *
 * * 先试 `VIRTUAL_DISPLAY_FLAG_PUBLIC`。只有 PUBLIC 的 display 会被系统当作「可投放
 *   目标的屏幕」，`am start --display` 才能把第三方 Activity 放上去，而且显示状态
 *   是 ON（私有屏可能一直是 OFF，画面全黑）。
 * * 抛 `SecurityException` / `IllegalArgumentException`（部分 ROM 会拒绝 PUBLIC）就
 *   退回不带 flag 的私有屏，仍然用 shell 启动 —— 这时**可能**只拿到黑帧，
 *   所以路径必须记进日志和 `virtual_open` 的返回值，否则用户只会看到「打开了但没画面」
 *   而不知道为什么。
 *
 * 具体走通了哪条，只能在真机上验；本轮代码把两条都实现并记录结果。
 */
object VirtualScreenManager {

    private const val TAG = "DshVirtual"

    /** `am start` 的超时。冷启动一个重应用（微信级别）可能要 3~5 秒。 */
    private const val LAUNCH_TIMEOUT_MS = 12_000L

    /** 缺省分辨率：1080×1920 / 420dpi 覆盖大多数手机，且单帧 8 MB 在中端机上可承受。 */
    const val DEFAULT_WIDTH = 1080
    const val DEFAULT_HEIGHT = 1920
    const val DEFAULT_DPI = 420

    /** 分辨率下限/上限：太小看不清，太大直接 OOM。 */
    private const val MIN_SIDE = 240
    private const val MAX_PIXELS = 1080 * 2400

    @Volatile
    private var opened: VirtualScreen? = null

    /** 最近一次打开的诊断信息（display 路径、启动命令、启动输出），给工具和日志用。 */
    @Volatile
    private var lastDiagnostics: Map<String, Any> = emptyMap()

    fun current(): VirtualScreen? = opened

    fun diagnostics(): Map<String, Any> = lastDiagnostics

    /**
     * 打开一个小窗。
     *
     * @param packageName 目标应用包名（受保护名单里的会被拒绝）。
     * @throws VirtualScreenException 受保护 / 无通道 / 应用不可启动 / 启动失败。
     */
    suspend fun open(
        context: Context,
        packageName: String,
        width: Int = DEFAULT_WIDTH,
        height: Int = DEFAULT_HEIGHT,
        dpi: Int = DEFAULT_DPI,
    ): VirtualScreen {
        val pkg = packageName.trim()
        if (pkg.isEmpty() || !pkg.contains('.')) {
            throw VirtualScreenException("virtual-bad-args", "virtual_open 需要包名（形如 com.example.app）")
        }
        // 受保护名单在**这里**再查一次：模型可以直接调 virtual_open 绕过列表过滤。
        val protected = PhoneProtectedApps.load(context, PhoneSettings.read(context).protectedApps)
        if (pkg in protected) {
            throw VirtualScreenException(
                "phone-app-protected",
                "$pkg 在受保护名单里，不允许开进小窗（系统设置 / 安装器 / 支付与银行类）。",
            )
        }
        val size = clampSize(width, height)
        val resolvedDpi = dpi.coerceIn(120, 640)

        // 先确认有通道，再去分配 24 MB 的缓冲：没有 shell 时两个动作都做不到，
        // 先建屏只会让用户看到一次没必要的黑屏。
        val channel = ShellChannelRegistry.current(context)
        if (channel.kind == ShellChannel.Kind.NONE) {
            throw VirtualScreenException(
                ShellUnavailableException.CODE,
                "没有可用的 shell 通道：启动第三方应用到虚拟屏、以及向虚拟屏注入输入都必须走 shell。"
                    + ShellChannelRegistry.CONFIGURE_HINT,
            )
        }

        close()

        val component = resolveComponent(context, pkg)
        val reader = VirtualScreen.newReader(size.first, size.second)
        val manager = context.getSystemService(Context.DISPLAY_SERVICE) as DisplayManager
        val (display, publicDisplay) = createDisplay(manager, reader, pkg, size, resolvedDpi)
        val displayId = display.display.displayId
        Log.i(TAG, "virtual display created id=$displayId public=$publicDisplay ${size.first}x${size.second} dpi=$resolvedDpi")

        val launch = launch(context, channel, pkg, component, displayId)
        if (!launch.ok) {
            runCatching { display.release() }
            runCatching { reader.close() }
            throw VirtualScreenException("virtual-launch-failed", launch.message)
        }

        val screen = VirtualScreen(
            context = context.applicationContext,
            packageName = pkg,
            width = size.first,
            height = size.second,
            dpi = resolvedDpi,
            displayId = displayId,
            publicDisplay = publicDisplay,
            display = display,
            reader = reader,
        )
        opened = screen
        lastDiagnostics = linkedMapOf(
            "displayId" to displayId,
            "displayPath" to if (publicDisplay) "public" else "private",
            "component" to launch.component,
            "launchCommand" to launch.command,
            "launchFallback" to launch.fallback,
            "launchOutput" to launch.output.take(400),
        )
        Log.i(
            TAG,
            "virtual screen opened pkg=$pkg display=$displayId path=${if (publicDisplay) "public" else "private"} " +
                "cmd=${launch.command.take(160)} fallback=${launch.fallback}",
        )
        return screen
    }

    fun close() {
        val screen = opened ?: return
        opened = null
        screen.close()
    }

    // ── 创建 display ─────────────────────────────────────────────────────

    /**
     * @return display 与「PUBLIC 是否成功」。
     */
    private fun createDisplay(
        manager: DisplayManager,
        reader: android.media.ImageReader,
        pkg: String,
        size: Pair<Int, Int>,
        dpi: Int,
    ): Pair<VirtualDisplay, Boolean> {
        val name = "dsh-virtual-${pkg.takeLast(16)}"
        // 第一次：PUBLIC。这是唯一能让第三方 Activity 正常渲染并被 `am start` 接受的形态。
        try {
            val display = manager.createVirtualDisplay(
                name,
                size.first,
                size.second,
                dpi,
                reader.surface,
                DisplayManager.VIRTUAL_DISPLAY_FLAG_PUBLIC,
                null,
                null,
            )
            if (display != null) return display to true
            Log.w(TAG, "PUBLIC virtual display returned null, falling back to private")
        } catch (e: SecurityException) {
            Log.w(TAG, "PUBLIC virtual display denied (${e.javaClass.simpleName}); falling back to private")
        } catch (e: IllegalArgumentException) {
            Log.w(TAG, "PUBLIC virtual display rejected (${e.javaClass.simpleName}); falling back to private")
        } catch (e: UnsupportedOperationException) {
            Log.w(TAG, "PUBLIC virtual display unsupported (${e.javaClass.simpleName}); falling back to private")
        }
        // 第二次：私有屏（不带 flag）。画面可能一直是黑的，调用方据 displayPath 判断。
        val privateDisplay = manager.createVirtualDisplay(
            name,
            size.first,
            size.second,
            dpi,
            reader.surface,
            0,
            null,
            null,
        ) ?: throw VirtualScreenException(
            "virtual-display-unavailable",
            "系统拒绝创建虚拟屏（PUBLIC 与私有都不行）：这台设备可能禁用了虚拟显示，或系统版本过低",
        )
        return privateDisplay to false
    }

    // ── 启动应用 ─────────────────────────────────────────────────────────

    private class LaunchOutcome(
        val ok: Boolean,
        val message: String,
        val component: String,
        val command: String,
        val fallback: String,
        val output: String,
    )

    /**
     * 把应用启动到虚拟屏。
     *
     * 顺序：`am start --display` → （API ≤ 29 才可能）`ActivityOptions.setLaunchDisplayId`。
     * API 30+ 第二条路径被系统禁止（非系统应用只能启动自己的 Activity 到自己的屏），
     * 所以那时只报 shell 的失败原因，不做无效尝试。
     */
    private suspend fun launch(
        context: Context,
        channel: ShellChannel,
        pkg: String,
        component: String?,
        displayId: Int,
    ): LaunchOutcome {
        val commands = ArrayList<String>(2)
        if (component != null) {
            commands.add("am start --display $displayId -n $component")
        }
        // 兜底：不带组件名，让系统按 MAIN/LAUNCHER 解析。有些应用的 launcher
        // 是 alias（component 解析出来的名字和实际启动的不同），这条更稳。
        commands.add(
            "am start --display $displayId -a android.intent.action.MAIN " +
                "-c android.intent.category.LAUNCHER -p $pkg",
        )
        var last: ShellResult? = null
        var lastCommand = commands.first()
        for (cmd in commands) {
            val result = try {
                channel.exec(cmd, LAUNCH_TIMEOUT_MS)
            } catch (e: ShellUnavailableException) {
                throw VirtualScreenException(ShellUnavailableException.CODE, e.message ?: "shell 通道不可用")
            }
            last = result
            lastCommand = cmd
            if (result.ok && !result.timedOut) {
                return LaunchOutcome(
                    ok = true,
                    message = "",
                    component = component ?: "",
                    command = cmd,
                    fallback = "none",
                    output = result.allOutput,
                )
            }
            Log.w(TAG, "am start failed (exit=${result.exitCode} timedOut=${result.timedOut}): ${result.allOutput.take(200)}")
        }

        // API ≤ 29：还能用 ActivityOptions 自己启动第三方应用到指定 display。
        if (Build.VERSION.SDK_INT <= Build.VERSION_CODES.Q) {
            val started = launchWithActivityOptions(context, pkg, displayId)
            if (started) {
                return LaunchOutcome(
                    ok = true,
                    message = "",
                    component = component ?: "",
                    command = lastCommand,
                    fallback = "activity-options",
                    output = last?.allOutput ?: "",
                )
            }
        }

        val detail = last?.let { result ->
            when {
                result.timedOut -> "超时（${LAUNCH_TIMEOUT_MS}ms）"
                result.allOutput.isNotBlank() -> result.allOutput.trim()
                else -> "exit=${result.exitCode}，无输出"
            }
        } ?: "未知错误"
        throw VirtualScreenException(
            "virtual-launch-failed",
            "无法把 $pkg 启动到虚拟屏（display=$displayId）：$detail。"
                + if (Build.VERSION.SDK_INT > Build.VERSION_CODES.Q) {
                    "Android 11 起非系统应用不能用自己的 ActivityOptions 启动别人的应用到副屏，必须靠 shell。"
                } else {
                    ""
                },
        )
    }

    /** API ≤ 29 的备用路径。失败只记日志，由上层汇总错误。 */
    private fun launchWithActivityOptions(context: Context, pkg: String, displayId: Int): Boolean {
        val launch = context.packageManager.getLaunchIntentForPackage(pkg) ?: return false
        launch.addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
        return try {
            val options = ActivityOptions.makeBasic()
            options.setLaunchDisplayId(displayId)
            context.startActivity(launch, options.toBundle())
            Log.i(TAG, "launched $pkg via ActivityOptions display=$displayId")
            true
        } catch (e: Exception) {
            Log.w(TAG, "ActivityOptions launch failed: ${e.javaClass.simpleName}")
            false
        }
    }

    /**
     * 用 `cmd package resolve-activity --brief <pkg>` 拿启动组件。
     *
     * 拿不到时返回 null（调用方退到 `-p <pkg>` 的隐式启动），不在这里抛：
     * 有些包没有默认 launcher 但可以被隐式启动。
     */
    private suspend fun resolveComponent(context: Context, pkg: String): String? {
        val result = try {
            ShellChannelRegistry.exec(context, "cmd package resolve-activity --brief $pkg", 6_000)
        } catch (e: ShellUnavailableException) {
            return null
        }
        if (!result.ok) return null
        val line = result.stdout.lineSequence()
            .map { it.trim() }
            .filter { it.contains('/') && !it.contains(' ') && !it.startsWith("priority=") }
            .lastOrNull()
        if (line == null || !line.startsWith(pkg)) return null
        return line
    }

    // ── 前台应用 ─────────────────────────────────────────────────────────

    /**
     * 当前焦点窗口的包名。
     *
     * 用 `dumpsys window` 而不是我们自己记「打开了谁」：小窗里的应用可能自己跳到另一个
     * Activity，模型需要知道**现在**是什么在前面，才能判断刚才那一下点对了没有。
     */
    suspend fun foregroundPackage(context: Context): String {
        val result = try {
            ShellChannelRegistry.exec(
                context,
                "dumpsys window windows 2>/dev/null | grep -E 'mCurrentFocus|mFocusedApp' | head -3",
                5_000,
            )
        } catch (e: ShellUnavailableException) {
            return ""
        }
        if (!result.ok && result.stdout.isBlank()) return ""
        for (raw in result.stdout.lineSequence()) {
            val line = raw.trim()
            val match = FOCUS_PATTERN.find(line) ?: continue
            return match.groupValues[1]
        }
        return ""
    }

    private fun clampSize(width: Int, height: Int): Pair<Int, Int> {
        var w = width.coerceIn(MIN_SIDE, 4096)
        var h = height.coerceIn(MIN_SIDE, 4096)
        val pixels = w.toLong() * h.toLong()
        if (pixels > MAX_PIXELS) {
            val scale = Math.sqrt(MAX_PIXELS.toDouble() / pixels)
            w = (w * scale).toInt().coerceAtLeast(MIN_SIDE)
            h = (h * scale).toInt().coerceAtLeast(MIN_SIDE)
            Log.i(TAG, "requested size too large, scaled to ${w}x$h")
        }
        return w to h
    }

    /** `mCurrentFocus=Window{1234 u0 com.tencent.mm/com.tencent.mm.ui.LauncherUI}` */
    private val FOCUS_PATTERN = Regex("([A-Za-z][A-Za-z0-9_]*(?:\\.[A-Za-z0-9_]+)+)/[A-Za-z0-9_.$]+")

    /** 给工具/日志的一句话摘要。 */
    fun describe(screen: VirtualScreen): String = String.format(
        Locale.US,
        "%s @ display %d (%dx%d, %s)",
        screen.packageName,
        screen.displayId,
        screen.width,
        screen.height,
        if (screen.publicDisplay) "public" else "private",
    )
}
