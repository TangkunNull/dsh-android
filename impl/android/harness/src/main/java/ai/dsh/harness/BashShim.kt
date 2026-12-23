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
 * bash」只能让 `bash` 这个名字落向一个可执行入口：
 *
 * * **有启动垫片**（`libdsh-sandbox-shell.so`，APK 带着）→ 指向它。沙箱已装时它把
 *   命令交给 PRoot + Debian 的 `/bin/bash`；沙箱未装时它自己 exec `/system/bin/sh`。
 *   于是「装/删 Linux 沙箱」不需要重启 harness，下一次起 shell 就是新行为。
 * * **没有垫片**（旧包/构建缺产物）→ 退回旧行为，直接指向 `/system/bin/sh`（mksh）。
 *
 * 代价写在明处：没装沙箱时 `[[ ]]` 大多能用，但**数组**、`${var,,}`、
 * `set -o pipefail` 会失败；装了沙箱后在 Debian 里是真 bash。
 *
 * ## 失败不抛
 *
 * 某些 ROM 禁止应用建符号链接（SELinux 策略收紧或 /data 挂载选项不同）。那种
 * 机型上 bash 工具不可用，其余功能不受影响 —— 抛出去只会让整个 harness 起不来，
 * 属于用一个边缘能力换掉全部能力。
 */
object BashShim {
    private const val TAG = "DshBash"

    /** 系统 sh 的固定位置。Android 上从 API 1 起就在这里。 */
    const val SYSTEM_SH = "/system/bin/sh"

    /** 垫片文件名。工具侧按 `bash` 找，找不到就是「没有 bash」。 */
    const val LINK_NAME = "bash"

    /**
     * 保证 [binDir] 下有可用的 `bash`，返回它的路径；建不出来返回 null。
     *
     * [wrapper] 是 Linux 沙箱的 shell 启动垫片（`libdsh-sandbox-shell.so`）。它存在
     * 时 `bash` 指向它（它在运行时自己决定进 Debian 还是退回 sh）；不存在时退回
     * 指向 [SYSTEM_SH] 的旧行为。
     *
     * 已存在但不是指向期望 target 的符号链接（上次建成了普通文件、或指向别处）
     * 会先删再造：静默复用错的 target，等于让工具在别的 shell 里跑而不自知。
     */
    fun ensure(binDir: File, wrapper: File? = null): File? {
        val wrapperTarget = wrapper?.takeIf { it.isFile }?.absolutePath
        val target = wrapperTarget ?: SYSTEM_SH
        if (wrapperTarget == null) {
            val systemSh = File(SYSTEM_SH)
            if (!systemSh.exists()) {
                Log.w(TAG, "[bash] $SYSTEM_SH does not exist on this device; bash tool disabled")
                return null
            }
        }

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

    /** 只认「符号链接 + target 恰为期望目标」；普通文件或别的 target 都不算。 */
    private fun pointsTo(link: File, target: String): Boolean = try {
        Files.isSymbolicLink(link.toPath()) &&
            Files.readSymbolicLink(link.toPath()).toString() == target
    } catch (e: IOException) {
        false
    }
}
