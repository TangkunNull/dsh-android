// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.shell

import android.content.Context
import android.os.Build
import android.util.Log
import io.github.muntashirakon.adb.AbsAdbConnectionManager
import io.github.muntashirakon.adb.AdbStream
import java.io.File
import java.security.PrivateKey
import java.security.cert.Certificate
import java.util.concurrent.atomic.AtomicReference
import org.json.JSONObject

/**
 * 自连无线调试（`adb pair` 那套协议）通道。
 *
 * ## 为什么无线调试是「另一条通道」而不是 Shizuku 的降级版
 *
 * 两者能力相同（都能以 shell 身份 `am start --display` / `input --display`），
 * 但可用条件完全不同：
 *
 * * Shizuku 需要用户另外装一个应用并每次开机重新启动它；
 * * 无线调试是系统自带功能，用户只需要在开发者选项里点开，代价是**每台设备
 *   配对一次**（配对码 6 位、配对端口与连接端口不同）。
 *
 * 对「只有一台设备、不想再装东西」的用户，无线调试是唯一能走通的路，所以两条
 * 都要支持，而不是二选一。
 *
 * ## 配对与连接是两个端口
 *
 * 配对端口出现在「使用配对码配对设备」弹窗里（形如 `192.168.1.5:37123`），
 * 连接端口出现在「无线调试」主页面（形如 `192.168.1.5:41234`）。两者**不同且都会
 * 随开关变化**，所以 UI 必须给两个输入框，不能想当然地「配对完用同一个端口连」。
 * 本机连接固定 `127.0.0.1`（连的是自己的 adbd），因此只需要端口。
 *
 * ## 为什么用 libadb-android 而不是 dadb
 *
 * `dev.mobile:dadb:1.2.9`（以及 2.0.0）**没有配对实现** —— 它的 API 只有
 * `Dadb.create(host, port, keyPair)` / `discover` / `shell`，没有任何 SPAKE2 相关
 * 代码（用 `unzip -l | grep -i pair` 只能看到 `AdbKeyPair`）。而无线调试的首次
 * 配对必须走 SPAKE2 + TLS。所以这里用 `com.github.MuntashirAkon:libadb-android`：
 * 它有 `AbsAdbConnectionManager.pair(host, port, code)`、`connect(host, port)` 和
 * `openStream("shell,v2,raw:cmd")`，三件事一个库全包。
 *
 * 版本是 **2.2.2，不是 3.x**：3.1.0 起这两个库的枚举类带一个无名参数的
 * `MethodParameters` 属性，AGP 7.4.2（Flutter 3.0 的上限）自带的 D8 读到它会
 * NPE，release 构建连 dex 都过不去。原因与取舍写在 `harness/build.gradle` 的
 * 依赖注释里，改版本前先看那段。
 */
class AdbChannel(context: Context) : ShellChannel {

    private val appContext: Context = context.applicationContext

    override val kind: ShellChannel.Kind = ShellChannel.Kind.ADB

    private val stateFile: File = File(appContext.filesDir, STATE_FILE)

    /** 当前正在跑的流。超时的时候要从外面关掉它，否则读线程永远等不到 EOF。 */
    private val inflight = AtomicReference<AdbStream?>(null)

    @Volatile
    private var manager: Manager? = null

    @Volatile
    private var connected: Boolean = false

    override fun isAvailable(): Boolean = state().paired && connected

    // ── 状态 ─────────────────────────────────────────────────────────────

    /** 落盘的连接状态。配对端口不存：它只用一次，存下来会让人以为下次不用重新配对。 */
    data class State(val paired: Boolean, val connectPort: Int, val connected: Boolean)

    fun state(): State {
        val json = runCatching { JSONObject(stateFile.readText()) }.getOrNull()
        return State(
            paired = json?.optBoolean("paired", false) ?: false,
            connectPort = json?.optInt("connectPort", 0) ?: 0,
            connected = connected,
        )
    }

    private fun persist(paired: Boolean, connectPort: Int) {
        runCatching {
            val body = JSONObject()
                .put("paired", paired)
                .put("connectPort", connectPort)
                .toString()
            val tmp = File(stateFile.parentFile, "${STATE_FILE}.tmp")
            tmp.writeText(body)
            if (!tmp.renameTo(stateFile)) {
                stateFile.delete()
                if (!tmp.renameTo(stateFile)) throw java.io.IOException("cannot replace ${stateFile.absolutePath}")
            }
        }.onFailure { Log.w(TAG, "cannot persist adb state: ${it.javaClass.simpleName}") }
    }

    // ── 配对 + 连接 ──────────────────────────────────────────────────────

    /**
     * 用 6 位配对码完成配对，然后立刻用**连接端口**连上去。
     *
     * 配对成功但连接失败是常见情况（用户在配对弹窗关掉后才连、端口填错），
     * 所以两步分开报错，错误信息里指明是哪一步。
     *
     * @param pairPort 配对弹窗里的端口。
     * @param connectPort 无线调试主页面的端口。
     * @param code 6 位配对码。
     */
    suspend fun pair(pairPort: Int, connectPort: Int, code: String): State {
        require(pairPort in 1..65535) { "配对端口不合法：$pairPort" }
        require(connectPort in 1..65535) { "连接端口不合法：$connectPort" }
        val trimmed = code.trim()
        require(trimmed.length in 6..8 && trimmed.all { it.isDigit() }) { "配对码应为 6 位数字" }

        val active = ensureManager()
        val paired = try {
            runBlockingWithTimeout(
                timeoutMs = PAIR_TIMEOUT_MS,
                tag = "adb-pair",
                onTimeout = { false },
            ) {
                active.pair(HOST, pairPort, trimmed)
            }
        } catch (e: Exception) {
            // libadb 配对失败一律抛（端口不通的 IOException、配对码错的 SSL 握手异常、
            // 对端拒绝的 SSLException 等）。这里换成可读原因，并把「常见成因」直接
            // 写进去 —— 端口填错是绝大多数情况。
            throw ShellUnavailableException(
                "phone-adb-pair-failed",
                "配对失败（127.0.0.1:$pairPort）：${e.message ?: e.javaClass.simpleName}。"
                    + "确认配对码是最新弹窗里的 6 位数字、端口用的是弹窗里的那个（不是连接端口）。",
            )
        } catch (e: LinkageError) {
            // SPAKE2 的椭圆曲线运算在 libspake2.so 里（2.2.x 的 spake2-android 带 JNI）。
            // 那个 .so 是 2021 年的预编译产物，只有 4 KB 段对齐：16 KB 页的设备上
            // dlopen 会直接拒绝，抛的是 Error 而不是 Exception，漏掉这一条就是一次
            // 崩溃而不是一句提示。功能不可用但 App 不该跟着倒下。
            throw ShellUnavailableException(
                "phone-adb-pair-failed",
                "配对失败（127.0.0.1:$pairPort）：配对所需的本地库无法加载"
                    + "（${e.javaClass.simpleName}），这台设备可能使用 16 KB 内存页。改用 Shizuku 通道。",
            )
        }
        if (!paired) {
            throw ShellUnavailableException(
                "phone-adb-pair-failed",
                "配对失败（127.0.0.1:$pairPort）：配对码可能过期，或配对端口填成了连接端口。"
                    + "重新打开「使用配对码配对设备」再把新端口和新码填进来。",
            )
        }
        val ok = connect(connectPort)
        if (!ok) {
            throw ShellUnavailableException(
                "phone-adb-connect-failed",
                "配对成功但没有连上 127.0.0.1:$connectPort：检查「无线调试」主页面上的端口（不是配对端口），"
                    + "并确认无线调试开关仍然开着。",
            )
        }
        return state()
    }

    /** 断开并清空状态。用户改端口 / 换设备时调用。 */
    @Synchronized
    fun reset() {
        runCatching { manager?.disconnect() }
        runCatching { manager?.close() }
        manager = null
        connected = false
        persist(paired = false, connectPort = 0)
    }

    @Synchronized
    fun connect(connectPort: Int): Boolean {
        if (connectPort !in 1..65535) return false
        val active = ensureManager()
        val ok = try {
            active.connect(HOST, connectPort)
        } catch (e: Exception) {
            Log.w(TAG, "adb connect failed: ${e.javaClass.simpleName}")
            false
        }
        connected = ok
        persist(paired = ok, connectPort = connectPort)
        return ok
    }

    // ── 执行 ─────────────────────────────────────────────────────────────

    override suspend fun exec(cmd: String, timeoutMs: Long): ShellResult {
        val active = manager ?: ensureManager()
        if (!ensureConnected(active)) {
            throw ShellUnavailableException(
                ShellUnavailableException.CODE,
                "无线调试连接已断开：在「设置 → 手机助手 → 虚拟屏」里重新配对或重连。",
            )
        }
        return runBlockingWithTimeout(
            timeoutMs = timeoutMs,
            tag = "adb-exec",
            onTimeout = {
                runCatching { inflight.get()?.close() }
                ShellResult.timeout(timeoutMs)
            },
        ) { runShell(active, cmd) }
    }

    private fun ensureConnected(active: Manager): Boolean {
        if (connected && runCatching { active.isConnected }.getOrDefault(false)) return true
        val port = state().connectPort
        if (port <= 0) return false
        val ok = try {
            active.connect(HOST, port)
        } catch (e: Exception) {
            Log.w(TAG, "adb reconnect failed: ${e.javaClass.simpleName}")
            false
        }
        connected = ok
        if (ok) persist(paired = true, connectPort = port)
        return ok
    }

    /**
     * 跑一条命令并解析 `shell,v2` 的数据包。
     *
     * 为什么不用 `exec:`：`exec:` 只回 stdout、**没有退出码**、stderr 与 stdout 混在
     * 一起。虚拟屏要靠退出码判断 `am start` 到底成没成（它成功时输出为空，失败时
     * 输出一行 `Error: ...`，只看输出会把「成功」和「什么都没做」混起来）。
     */
    private fun runShell(active: Manager, cmd: String): ShellResult {
        val stream = try {
            active.openStream("shell,v2,raw:$cmd")
        } catch (e: Exception) {
            connected = false
            throw ShellUnavailableException(
                ShellUnavailableException.CODE,
                "无法在设备上启动 shell：${e.message ?: e.javaClass.simpleName}",
            )
        }
        inflight.set(stream)
        val stdout = CappedBuffer()
        val stderr = CappedBuffer()
        var exitCode = -1
        try {
            val header = ByteArray(HEADER_SIZE)
            while (true) {
                if (!readFully(stream, header, HEADER_SIZE)) break
                val id = header[0].toInt() and 0xff
                val length = (header[1].toInt() and 0xff) or
                    ((header[2].toInt() and 0xff) shl 8) or
                    ((header[3].toInt() and 0xff) shl 16) or
                    ((header[4].toInt() and 0xff) shl 24)
                if (length < 0 || length > MAX_PACKET) {
                    val message = "协议错误：包长度 $length".toByteArray()
                    stderr.write(message, 0, message.size)
                    break
                }
                val payload = ByteArray(length)
                if (length > 0 && !readFully(stream, payload, length)) break
                when (id) {
                    ID_STDOUT -> stdout.write(payload, 0, length)
                    ID_STDERR -> stderr.write(payload, 0, length)
                    ID_EXIT -> exitCode = readLittleEndianInt(payload)
                }
            }
        } catch (e: Exception) {
            connected = false
            Log.w(TAG, "shell stream failed: ${e.javaClass.simpleName}")
        } finally {
            inflight.compareAndSet(stream, null)
            runCatching { stream.close() }
        }
        return ShellResult(
            exitCode = exitCode,
            stdout = stdout.toText(),
            stderr = stderr.toText(),
            timedOut = false,
            truncated = stdout.truncated || stderr.truncated,
        )
    }

    private fun readFully(stream: AdbStream, buffer: ByteArray, length: Int): Boolean {
        var read = 0
        while (read < length) {
            val n = stream.read(buffer, read, length - read)
            if (n <= 0) return false
            read += n
        }
        return true
    }

    private fun readLittleEndianInt(bytes: ByteArray): Int {
        if (bytes.size < 4) return -1
        return (bytes[0].toInt() and 0xff) or
            ((bytes[1].toInt() and 0xff) shl 8) or
            ((bytes[2].toInt() and 0xff) shl 16) or
            ((bytes[3].toInt() and 0xff) shl 24)
    }

    // ── 连接管理 ─────────────────────────────────────────────────────────

    @Synchronized
    private fun ensureManager(): Manager {
        manager?.let { return it }
        val material = AdbKeyStore.loadOrCreate(appContext.filesDir)
        val created = Manager(material)
        manager = created
        return created
    }

    /**
     * `AbsAdbConnectionManager` 的唯一子类：本库把「私钥 / 证书 / 设备名」留给应用，
     * 其余（TLS、认证、配对、流）都在库里。
     *
     * 连自己的 adbd 走 `127.0.0.1`，不需要 mDNS 发现；命名用 `dsh-android`，
     * 这样设备上「允许调试」的弹窗里能看到是谁在连。
     */
    private class Manager(private val material: AdbKeyMaterial) : AbsAdbConnectionManager() {
        init {
            setApi(Build.VERSION.SDK_INT)
            setTimeout(15, java.util.concurrent.TimeUnit.SECONDS)
        }

        override fun getPrivateKey(): PrivateKey = material.privateKey

        override fun getCertificate(): Certificate = material.certificate

        override fun getDeviceName(): String = "dsh-android"
    }

    companion object {
        private const val TAG = "DshShell"

        /** 状态文件名。与虚拟屏页面的「重置连接」共用。 */
        const val STATE_FILE = "adb-connect.json"

        /** 本机：连的是同一台设备上的 adbd。 */
        const val HOST = "127.0.0.1"

        /** SPAKE2 配对要跑几次椭圆曲线运算，10 秒是保守上限。 */
        private const val PAIR_TIMEOUT_MS = 20_000L

        private const val HEADER_SIZE = 5
        private const val ID_STDOUT = 1
        private const val ID_STDERR = 2
        private const val ID_EXIT = 3

        /** 单包上限：adbd 不会发超过 64 KB 的 shell 包，超过就是协议错乱。 */
        private const val MAX_PACKET = 64 * 1024
    }
}
