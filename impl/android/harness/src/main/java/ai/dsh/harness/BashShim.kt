// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

package ai.dsh.harness

import android.system.ErrnoException
import android.system.Os
import android.util.Log
import java.io.File
import java.io.IOException
import java.nio.file.Files

/**
 * 给 `runtime/bin/bash` 造一个符号链接。
 *
 * ## 为什么垫的是启动器，不是真 bash
 *
 * 应用数据目录是 noexec 的：解压出来的脚本/二进制没有执行位也执行不了，能跑的只有
 * `nativeLibraryDir` 里的 `lib*.so` 和系统分区上的二进制。所以在 Android 上「装一个
 * bash」只能让 `bash` 这个名字落向一个可执行入口：**Linux 沙箱启动垫片**
 * （`libdsh-sandbox-shell.so`，APK 带着）→ 由它把命令交给 PRoot + Debian 的
 * `/bin/bash`（或明确报沙箱未就绪/已禁用，以 127 退出）。
 *
 * ## 没有垫片就是没有 bash
 *
 * 垫片缺失（旧包/裁剪错）时**不再回退** symlink 到 `/system/bin/sh`（mksh）：
 * 终端与 AI bash 只用 Linux 沙箱，悄悄落到安卓 shell 会让用户以为命令跑在
 * Debian 里。这里直接返回 null，日志写明缺 `libdsh-sandbox-shell.so`，工具侧
 * 报缺少解释器。
 *
 * ## 失败不抛
 *
 * 某些 ROM 禁止应用建符号链接（SELinux 策略收紧或 /data 挂载选项不同）。那种
 * 机型上 bash 工具不可用，其余功能不受影响 —— 抛出去只会让整个 harness 起不来，
 * 属于用一个边缘能力换掉全部能力。
 */
object BashShim {
    private const val TAG = "DshBash"

    /** 垫片文件名。工具侧按 `bash` 找，找不到就是「没有 bash」。 */
    const val LINK_NAME = "bash"

    /**
     * 保证 [binDir] 下有指向 Linux 沙箱垫片的 `bash`，返回它的路径；不可用返回 null。
     *
     * [wrapper] 是 Linux 沙箱的 shell 启动垫片（`libdsh-sandbox-shell.so`）。它存在
     * 时 `bash` 指向它；不存在时不再指向 `/system/bin/sh`，直接返回 null 并记日志。
     *
     * 已存在但不是指向期望 target 的符号链接（上次建成了普通文件、或指向别处）
     * 会先删再造：静默复用错的 target，等于让工具在别的 shell 里跑而不自知。
     */
    fun ensure(binDir: File, wrapper: File? = null): File? {
        val wrapperTarget = wrapper?.takeIf { it.isFile }?.absolutePath
        if (wrapperTarget == null) {
            // 旧版本可能留下过指向 /system/bin/sh 的 bash 链接：垫片没了也要把它
            // 清掉，否则 AI 的 bash 工具仍会落到安卓 shell。
            removeStaleLink(binDir)
            Log.w(
                TAG,
                "[bash] missing libdsh-sandbox-shell.so (${wrapper?.absolutePath ?: "null"}); " +
                    "Linux sandbox shell unavailable, bash tool disabled",
            )
            return null
        }
        val target = wrapperTarget

        if (!binDir.isDirectory && !binDir.mkdirs()) {
            Log.w(TAG, "[bash] cannot create ${binDir.absolutePath}; bash tool disabled")
            return null
        }

        val link = File(binDir, LINK_NAME)
        if (pointsTo(link, target)) return link

        if (Files.isSymbolicLink(link.toPath()) || link.exists()) {
            // 删不掉也没关系：下面 symlink 会以 EEXIST 失败并落到同一个降级分支。
            link.delete()
        }

        try {
            Os.symlink(target, link.absolutePath)
        } catch (e: ErrnoException) {
            Log.w(
                TAG,
                "[bash] symlink failed: errno=${e.errno} ${e.message} " +
                    "（该机型下 bash 工具不可用，其余功能不受影响）",
            )
            return null
        }

        return if (pointsTo(link, target)) link else null
    }

    /**
     * 删掉 [binDir] 下可能残留的 `bash`（符号链接或普通文件）。
     *
     * binDir 不存在、无权限或删不掉都安全忽略 —— 这只是清理旧版本遗留，失败不该
     * 影响调用方的「没有 bash」结论。
     */
    private fun removeStaleLink(binDir: File) {
        try {
            val link = File(binDir, LINK_NAME)
            val path = link.toPath()
            if (!Files.isSymbolicLink(path) && !link.exists()) return
            if (!link.delete()) {
                Log.w(TAG, "[bash] cannot remove stale ${link.absolutePath}")
            }
        } catch (e: IOException) {
            Log.w(TAG, "[bash] stale link cleanup failed: ${e.message}")
        } catch (e: SecurityException) {
            Log.w(TAG, "[bash] stale link cleanup denied: ${e.message}")
        }
    }

    /** 只认「符号链接 + target 恰为期望目标」；普通文件或别的 target 都不算。 */
    private fun pointsTo(link: File, target: String): Boolean = try {
        Files.isSymbolicLink(link.toPath()) &&
            Files.readSymbolicLink(link.toPath()).toString() == target
    } catch (e: IOException) {
        false
    }
}
