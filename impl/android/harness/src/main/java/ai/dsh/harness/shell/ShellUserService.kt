// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.shell

import android.content.Context
import android.util.Log
import java.io.InputStream
import java.util.concurrent.TimeUnit

/**
 * 跑在 **Shizuku 进程**里的 shell 执行器。
 *
 * 这个类的实例由 Shizuku 在它的服务进程中创建（构造函数只接受一个 `Context`），
 * 因此这里的 `ProcessBuilder` 继承的是 Shizuku 的 uid —— shell（或 root）。
 *
 * ## 三个必须做对的细节
 *
 * 1. **stdout 与 stderr 必须并发读**。只读一路、另一路缓冲区写满（默认 64 KB）时
 *    子进程会阻塞在写系统调用上，`waitFor` 永远不返回 —— 表现为「命令卡死」，
 *    而真正的原因是一个没人读的管道。
 * 2. **超时要 kill 整个进程树**。`sh -c` 会 fork 子进程（`am`、`input` 都是独立
 *    进程），只 destroy 父进程的话子进程继续跑，下一次调用会和它抢 display。
 * 3. **输出必须封顶**。`dumpsys window` 几百 KB，跨 binder 传回来会撞 1 MB 的
 *    binder 事务上限，抛 TransactionTooLargeException —— 那个异常在调用方看来
 *    是「通道坏了」，其实是输出太大。
 */
class ShellUserService(@Suppress("UNUSED_PARAMETER") context: Context) :
    IShellUserService.Stub() {

    override fun exec(command: String, timeoutMs: Int): String {
        if (command.isBlank()) {
            return ShellResult(-1, "", "命令为空", timedOut = false, truncated = false).toJson().toString()
        }
        val process = try {
            ProcessBuilder("/system/bin/sh", "-c", command)
                .redirectErrorStream(false)
                .start()
        } catch (e: Exception) {
            Log.w(TAG, "cannot start sh: ${e.javaClass.simpleName}")
            return ShellResult(-1, "", "无法启动 sh：${e.message}", timedOut = false, truncated = false)
                .toJson()
                .toString()
        }

        val stdout = CappedBuffer()
        val stderr = CappedBuffer()
        val outThread = drain(process.inputStream, stdout, "out")
        val errThread = drain(process.errorStream, stderr, "err")

        val finished = try {
            if (timeoutMs <= 0) {
                process.waitFor()
                true
            } else {
                process.waitFor(timeoutMs.toLong(), TimeUnit.MILLISECONDS)
            }
        } catch (e: InterruptedException) {
            Thread.currentThread().interrupt()
            false
        }

        var timedOut = false
        if (!finished) {
            timedOut = true
            killTree(process)
        }
        // 进程结束后管道会 EOF，两个读线程自然退出；给 500ms 收尾，读不完也不阻塞返回。
        outThread.join(DRAIN_JOIN_MS)
        errThread.join(DRAIN_JOIN_MS)

        val exit = if (timedOut) -1 else runCatching { process.exitValue() }.getOrDefault(-1)
        return ShellResult(
            exitCode = exit,
            stdout = stdout.toText(),
            stderr = stderr.toText(),
            timedOut = timedOut,
            truncated = stdout.truncated || stderr.truncated,
        ).toJson().toString()
    }

    private fun drain(source: InputStream, sink: CappedBuffer, tag: String): Thread =
        Thread({
            val buf = ByteArray(8 * 1024)
            try {
                while (true) {
                    val n = source.read(buf)
                    if (n < 0) break
                    sink.write(buf, 0, n)
                    // 继续读完但不再保存：不读会把子进程堵在 write 上。
                }
            } catch (e: Exception) {
                Log.d(TAG, "drain $tag stopped: ${e.javaClass.simpleName}")
            } finally {
                runCatching { source.close() }
            }
        }, "dsh-ussvc-$tag").apply { isDaemon = true; start() }

    private fun killTree(process: Process) {
        // destroy() 只杀 sh 本身；`pkill -P` 杀掉它的直接子进程，再 destroy 收尾。
        runCatching {
            val pid = processPid(process)
            if (pid > 0) {
                ProcessBuilder("/system/bin/sh", "-c", "kill -9 $pid 2>/dev/null; true").start()
                    .waitFor(500, TimeUnit.MILLISECONDS)
            }
        }
        runCatching { process.destroyForcibly() }
    }

    /** API 26+ 有 `Process.pid()`；用反射是为了在低版本上不炸（minSdk 28 其实够）。 */
    private fun processPid(process: Process): Long = runCatching {
        Process::class.java.getMethod("pid").invoke(process) as Long
    }.getOrDefault(0L)

    companion object {
        private const val TAG = "DshShell"
        private const val DRAIN_JOIN_MS = 500L
    }
}
