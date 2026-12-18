// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.phone

import android.content.Context
import android.util.Log
import android.view.inputmethod.InputMethodInfo
import android.view.inputmethod.InputMethodManager
import ai.dsh.harness.shell.ShellChannelRegistry
import ai.dsh.harness.shell.ShellResult
import java.io.File
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import java.util.Locale
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONObject

/** 输入法提交失败。[code] 直接回给模型，所以是稳定字符串。 */
class PhoneImeException(val code: String, message: String) : Exception(message)

/**
 * 「DSH 输入法」这条私有通道的**协议常量与两端共享的小工具**。
 *
 * ## 为什么需要一个我们自己的输入法
 *
 * 往输入框里送中文有两条现成的路，都不通：
 *
 * 1. `input text` —— 走 KeyCharacterMap，只认 ASCII。中文在字符映射表里没有键值，
 *    整串会被丢掉或 `Error: Invalid arguments`；
 * 2. 无障碍 `ACTION_SET_TEXT` —— 支持 Unicode，但**只有**主屏上的普通输入框接受它。
 *    虚拟屏里的应用、以及相当一部分自绘输入框（Compose/Flutter/游戏引擎）直接
 *    返回 false。
 *
 * 剩下的唯一通路是 InputConnection：只有**当前输入法**能拿到它。所以这里内置一个
 * 极简 IME：切过去 → 用广播把文本交给它 → `commitText` → 切回用户原来的输入法。
 *
 * ## 为什么广播要带 nonce
 *
 * 发送方是 `am broadcast`（shell uid），不是我们的进程，所以接收端**无法**用
 * 「同 UID」或 `RECEIVER_NOT_EXPORTED` 来挡人：这样的接收器根本收不到 shell 的
 * 广播。真正的门是 [TOKEN_FILE_NAME] 里的一次性 nonce —— 文件在私有 filesDir
 * 里（0600），别的应用读不到，32 个十六进制字符也猜不中。`sender` extra 只是
 * 廉价的一致性检查，不承担安全职责。
 *
 * ## 为什么 `ime set` 之后要「等」
 *
 * `ime set` 只是改了一条 secure setting，系统随后才去解绑旧 IME、绑定新的。立刻发
 * 广播的话，我们的服务还没 `onCreate`，广播没人接 —— 表现是「提交超时」，很像是
 * 代码坏了。300ms 是实测冷绑定（含 dex 已在内存）的上界；receipt 轮询再兜一层。
 */
object PhoneImeProtocol {

    /** 提交文本的显式广播。名字带包名，便于在 logcat 里筛出来。 */
    const val ACTION_COMMIT = "ai.dsh.app.PHONE_IME_COMMIT"

    /** 文本负载：UTF-8 → Base64。**不拼原文**：中文进 shell 命令会被拆词/转义坑掉。 */
    const val EXTRA_B64 = "b64"

    /** 发送方包名（一致性检查，见类注释的安全说明）。 */
    const val EXTRA_SENDER = "sender"

    /** 一次性 nonce（真正的门）。 */
    const val EXTRA_TOKEN = "token"

    /** IME 服务类名（不带包）：两端都按这个后缀认自己的输入法，避免硬编码 `ai.dsh.app`。 */
    const val SERVICE_SIMPLE_NAME = "PhoneImeService"

    const val TOKEN_FILE_NAME = "phone-ime-token.txt"
    const val RECEIPT_FILE_NAME = "phone-ime-receipt.json"

    private const val TAG = "DshPhoneIme"

    fun tokenFile(context: Context): File = File(context.filesDir, TOKEN_FILE_NAME)

    fun receiptFile(context: Context): File = File(context.filesDir, RECEIPT_FILE_NAME)

    /**
     * 本包里那个 IME 的 [InputMethodInfo]。
     *
     * 不在 harness 里直接引用 `ai.dsh.app.PhoneImeService`：harness 是库模块，依赖
     * 方向是 app → harness，反向引用会编译不过。按「本包 + 类名后缀」查系统表，
     * 探针包（ai.dsh.probe）也能得到正确答案（它没有这个服务 → 返回 null）。
     */
    fun selfIme(context: Context): InputMethodInfo? {
        val imm = context.getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
            ?: return null
        return runCatching {
            imm.inputMethodList.firstOrNull { info ->
                info.packageName == context.packageName && info.serviceName.endsWith(SERVICE_SIMPLE_NAME)
            }
        }.onFailure { Log.w(TAG, "cannot list input methods", it) }.getOrNull()
    }

    /** 当前构建里有没有这个 IME（安装 = 组件在系统输入法表里）。 */
    fun isInstalled(context: Context): Boolean = selfIme(context) != null

    /** `ai.dsh.app/.PhoneImeService` 这种形式的 id；没有则空串。 */
    fun selfImeId(context: Context): String = selfIme(context)?.id ?: ""

    /**
     * 用户有没有在系统设置里**启用**它。
     *
     * 必须单独判：`ime set` 对未启用的 IME 直接失败，而失败形态是「切换失败」——
     * 那个错误会让人去查 shell 通道，而真正要做的只是去勾一个复选框。
     */
    fun isEnabled(context: Context): Boolean {
        val info = selfIme(context) ?: return false
        val imm = context.getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
            ?: return false
        return runCatching {
            imm.enabledInputMethodList.any { normalize(it.id) == normalize(info.id) }
        }.getOrDefault(false)
    }

    /**
     * 一次性 nonce：写文件 → 随广播发出 → 接收方比对后删除。
     *
     * **不**放在 Intent 里当密钥用（Intent 会被系统记进 logcat 与 dumpsys），也
     * 不放 SharedPreferences（跨进程缓存不可靠）。文件只有本 App 能读。
     */
    fun issueToken(context: Context): String {
        val raw = ByteArray(16)
        SecureRandom().nextBytes(raw)
        val sb = StringBuilder(raw.size * 2)
        for (b in raw) sb.append(String.format(Locale.US, "%02x", b.toInt() and 0xff))
        val token = sb.toString()
        val file = tokenFile(context)
        file.writeText(token)
        PhoneSettings.privatePermissions(file)
        return token
    }

    /** 常量时间比对，成功后立刻作废（一次提交一个 nonce）。 */
    fun consumeToken(context: Context, presented: String): Boolean {
        if (presented.isEmpty()) return false
        val expected = runCatching { tokenFile(context).readText().trim() }.getOrNull() ?: return false
        if (expected.isEmpty()) return false
        val a = presented.toByteArray(Charsets.UTF_8)
        val b = expected.toByteArray(Charsets.UTF_8)
        val ok = a.size == b.size && MessageDigest.isEqual(a, b)
        if (ok) runCatching { tokenFile(context).delete() }
        return ok
    }

    /**
     * 提交回执。IME 服务写、工具服务读 —— 这是**跨进程**也能用的确认方式
     * （静态字段只在同进程成立，而 IME 服务将来若被挪进独立进程就会静默失效）。
     */
    fun writeReceipt(context: Context, ok: Boolean, reason: String, length: Int) {
        runCatching {
            val json = JSONObject()
                .put("at", System.currentTimeMillis())
                .put("ok", ok)
                .put("reason", reason)
                .put("length", length)
            val file = receiptFile(context)
            file.writeText(json.toString())
            PhoneSettings.privatePermissions(file)
        }.onFailure { Log.w(TAG, "cannot write receipt", it) }
    }

    fun readReceipt(context: Context): JSONObject? = runCatching {
        JSONObject(receiptFile(context).readText())
    }.getOrNull()

    /** 回执时间戳（毫秒）。没有回执返回 0，调用方据此判断「有没有新回执」。 */
    fun receiptAt(context: Context): Long = readReceipt(context)?.optLong("at", 0L) ?: 0L

    /**
     * 把 IME id 归一成 `包名/全限定类名`。
     *
     * 同一个 IME 在不同 ROM 上的写法不一致（`pkg/.Service` 与
     * `pkg/pk.Service` 都合法），直接比字符串会在部分机型上判成「不是同一个」，
     * 于是「已经是我们了」被误认成「需要切换」，多出一次无意义的往返。
     */
    fun normalize(id: String): String {
        val slash = id.indexOf('/')
        if (slash < 0) return id.trim()
        val pkg = id.substring(0, slash).trim()
        var cls = id.substring(slash + 1).trim()
        if (cls.startsWith(".")) cls = pkg + cls
        return "$pkg/$cls"
    }
}

/**
 * 「切到 DSH 输入法 → 提交 → 切回去」这一整套。
 *
 * ## 每一步的失败码
 *
 * | code | 含义 | 用户能做什么 |
 * |---|---|---|
 * | `ime-unavailable` | 没装 / 没在系统设置里启用 / 读不到当前输入法 | 去「系统设置 → 输入法」启用 DSH 输入法 |
 * | `ime-switch-failed` | `ime set` 失败（shell 通道在但在改设置时被拒） | 检查 Shizuku/无线调试是否还有效 |
 * | `ime-commit-failed` | 广播发不出去，或服务收到了但 `commitText` 抛错 | 看一眼是不是输入框已经失焦 |
 * | `ime-commit-timeout` | 广播发了但 900ms 内没有回执（没有输入焦点 = 我们的 IME 根本没被绑定） | 先点一下输入框再试 |
 * | `ime-empty-text` / `ime-text-too-long` | 参数问题 | 改参数 |
 *
 * ## 「把用户输入法留在我们这」的三道防护
 *
 * 1. 恢复写在 `finally` 里，且包在 `withContext(NonCancellable)`：协程被取消
 *    （HTTP 客户端超时断开）也照样执行；
 * 2. 只有在**真的切过去了**（`switched=true`）之后才恢复 —— 否则会把
 *    `ime set` 失败时的原值当成「需要恢复」再写一遍；
 * 3. 恢复失败不吞掉：回执里带 `imeRestored=false` + 原始值，异常消息里也写明
 *    「请手动切回 X」。静默失败会让用户下次打字时发现键盘变成我们的，而那时
 *    已经无从查起。
 */
object PhoneIme {

    private const val TAG = "DshPhoneIme"

    /** `ime set` 之后等系统绑定的时间。冷绑定实测 < 250ms，300 是上界。 */
    private const val IME_BIND_DELAY_MS = 300L

    /** 广播发出后的固定等待（iOS 式的「等半秒」），之后还有 receipt 轮询兜底。 */
    private const val COMMIT_WAIT_MS = 500L

    /** receipt 轮询上限（在 [COMMIT_WAIT_MS] 之外额外等这么久）。 */
    private const val COMMIT_POLL_MS = 900L

    private const val POLL_INTERVAL_MS = 50L

    private const val EXEC_TIMEOUT_MS = 8_000L

    /** 单次提交的字符上限。Base64 后约 5.5 KB，远低于 `am` 的命令行上限。 */
    private const val MAX_TEXT_CHARS = 4_096

    /**
     * 串行化。两次中文输入并发时共用同一个 IME 与同一个 token 文件，交叉执行会
     * 让后一次拿到「token 已被消费」或「恢复成了前一次的原值」。
     */
    private val mutex = Mutex()

    /** 最近一次成功提交的文本（诊断用，不落盘、不进日志）。 */
    @Volatile
    var lastCommitted: String = ""
        private set

    /**
     * 用 IME 提交一段文本。
     *
     * @return `{via:"ime", imeId, originalIme, imeRestored, length, elapsedMs}`
     * @throws PhoneImeException 见类注释的失败码表
     */
    suspend fun commit(context: Context, text: String): JSONObject = mutex.withLock {
        commitLocked(context, text)
    }

    private suspend fun commitLocked(context: Context, text: String): JSONObject {
        if (text.isEmpty()) {
            throw PhoneImeException("ime-empty-text", "要提交的文本是空的")
        }
        if (text.length > MAX_TEXT_CHARS) {
            throw PhoneImeException(
                "ime-text-too-long",
                "一次最多提交 $MAX_TEXT_CHARS 个字符（收到 ${text.length}）：分几段输入，或让用户自己粘贴",
            )
        }
        val info = PhoneImeProtocol.selfIme(context)
            ?: throw PhoneImeException(
                "ime-unavailable",
                "这台设备上没有 DSH 输入法：当前安装包没有包含输入法组件（旧版本 APK？），"
                    + "重新安装最新版后再试",
            )
        if (!PhoneImeProtocol.isEnabled(context)) {
            throw PhoneImeException(
                "ime-unavailable",
                "DSH 输入法还没在系统里启用：到「系统设置 → 输入法 → 虚拟键盘 → 管理键盘」里"
                    + "打开「DSH 输入法」，或在「设置 → 手机助手 → 高级」里点那一行跳过去",
            )
        }
        val selfId = info.id
        val original = currentIme(context)
        if (original.isEmpty() || original == "null") {
            throw PhoneImeException(
                "ime-unavailable",
                "读不到当前输入法（default_input_method 为空）：先在任意输入框里点一下让系统选一个输入法，再重试",
            )
        }

        val startedAt = System.currentTimeMillis()
        val result = JSONObject()
            .put("via", "ime")
            .put("imeId", selfId)
            .put("originalIme", original)
            .put("length", text.length)

        // 已经是我们的 IME（上一轮没恢复成功 / 用户自己选的）：不需要切换，直接提交。
        var switched = false
        var restoreError: String? = null
        val failure: PhoneImeException? = try {
            try {
                if (PhoneImeProtocol.normalize(original) != PhoneImeProtocol.normalize(selfId)) {
                    val setSelf = exec(context, "ime set $selfId")
                    if (!setSelf.ok) {
                        throw PhoneImeException(
                            "ime-switch-failed",
                            "切不到 DSH 输入法（ime set $selfId 退出码 ${setSelf.exitCode}）："
                                + "${describe(setSelf)}。shell 通道可能已经失效，去「设置 → 手机助手 → 虚拟屏」重新授权",
                        )
                    }
                    switched = true
                    delay(IME_BIND_DELAY_MS)
                }

                val token = PhoneImeProtocol.issueToken(context)
                val before = PhoneImeProtocol.receiptAt(context)
                val packageName = context.packageName
                val payload = Base64.getEncoder()
                    .encodeToString(text.toByteArray(Charsets.UTF_8))
                // 全程只出现 Base64 与十六进制，没有引号/空格/反斜杠 —— 这条命令没有
                // 转义面（原文绝不进命令行，见 PhoneImeProtocol.EXTRA_B64 的说明）。
                val broadcast = buildString {
                    append("am broadcast -a ${PhoneImeProtocol.ACTION_COMMIT}")
                    append(" -p $packageName")
                    append(" --es ${PhoneImeProtocol.EXTRA_B64} '$payload'")
                    append(" --es ${PhoneImeProtocol.EXTRA_SENDER} '$packageName'")
                    append(" --es ${PhoneImeProtocol.EXTRA_TOKEN} '$token'")
                }
                val sent = exec(context, broadcast)
                if (!sent.ok) {
                    throw PhoneImeException(
                        "ime-commit-failed",
                        "把文本交给输入法时广播失败（退出码 ${sent.exitCode}）：${describe(sent)}",
                    )
                }
                delay(COMMIT_WAIT_MS)
                val receipt = awaitReceipt(context, before, COMMIT_POLL_MS)
                    ?: throw PhoneImeException(
                        "ime-commit-timeout",
                        "DSH 输入法 900ms 内没有收到文本：通常意味着当前没有获得焦点的输入框"
                            + "（我们的输入法根本没被系统绑定）。先用点击工具点中输入框再试",
                    )
                if (!receipt.optBoolean("ok", false)) {
                    val reason = receipt.optString("reason", "").ifEmpty { "未知原因" }
                    throw PhoneImeException(
                        "ime-commit-failed",
                        "DSH 输入法收到文本但没能写进输入框（$reason）：输入框可能在提交前失焦了",
                    )
                }
                lastCommitted = text
                result.put("elapsedMs", System.currentTimeMillis() - startedAt)
                null
            } finally {
                if (switched) {
                    // NonCancellable：HTTP 侧超时把协程取消掉时，这一句仍然要跑完。
                    restoreError = withContext(NonCancellable) {
                        restoreIme(context, original)
                    }
                }
            }
        } catch (e: PhoneImeException) {
            e
        }

        val restored = restoreError == null
        result.put("imeRestored", restored)
        if (restoreError != null) {
            result.put("imeRestoreError", restoreError)
            Log.w(TAG, "cannot restore input method to $original: $restoreError")
        }
        if (failure != null) {
            val suffix = if (restored) {
                "（输入法已切回 $original）"
            } else {
                "（**没能**把输入法切回 $original：${restoreError ?: ""}。" +
                    "请手动到系统输入法设置里改回来）"
            }
            throw PhoneImeException(failure.code, "${failure.message}$suffix")
        }
        return result
    }

    /**
     * 当前默认输入法 id。先问 shell（`settings get secure default_input_method`），
     * 失败再退回进程内 `Settings.Secure` 直读 —— 后者在少数 ROM 上会因为
     * 「读写不同用户」的限制返回 null，而 shell 侧永远是对的。
     */
    private suspend fun currentIme(context: Context): String {
        val fromShell = runCatching {
            val res = exec(context, "settings get secure default_input_method")
            if (res.ok) res.stdout.trim() else ""
        }.getOrDefault("")
        if (fromShell.isNotEmpty()) return fromShell
        val direct = runCatching {
            android.provider.Settings.Secure.getString(
                context.contentResolver,
                android.provider.Settings.Secure.DEFAULT_INPUT_METHOD,
            )
        }.getOrNull()
        return direct?.trim().orEmpty()
    }

    /**
     * 切回用户原来的输入法。
     *
     * @return null 表示恢复成功（或者本来就是我们、不需要恢复）；否则是可读原因。
     */
    private suspend fun restoreIme(context: Context, original: String): String? {
        var lastError = ""
        for (attempt in 0 until RESTORE_ATTEMPTS) {
            val res = try {
                exec(context, "ime set $original")
            } catch (e: Exception) {
                // shell 通道在这一刻断掉（用户撤了授权 / Shizuku 被杀）也会走到这里。
                lastError = "${e.javaClass.simpleName}: ${e.message}"
                if (attempt < RESTORE_ATTEMPTS - 1) delay(150L)
                continue
            }
            if (res.ok) return null
            lastError = "退出码 ${res.exitCode}：${describe(res)}"
            if (attempt < RESTORE_ATTEMPTS - 1) delay(150L)
        }
        return lastError.ifEmpty { "原因未知" }
    }

    /** 轮询回执，直到出现比 [before] 更新的那一条。超时返回 null。 */
    private suspend fun awaitReceipt(context: Context, before: Long, timeoutMs: Long): JSONObject? {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            val receipt = PhoneImeProtocol.readReceipt(context)
            if (receipt != null && receipt.optLong("at", 0L) > before) return receipt
            delay(POLL_INTERVAL_MS)
        }
        return null
    }

    private suspend fun exec(
        context: Context,
        cmd: String,
    ): ShellResult =
        ShellChannelRegistry.exec(context, cmd, EXEC_TIMEOUT_MS)

    /** 命令输出压成一行、截断，避免把一大段 dumpsys 塞进错误消息。 */
    private fun describe(result: ShellResult): String {
        if (result.timedOut) return "命令超时"
        val text = result.allOutput.trim().replace('\n', ' ')
        return if (text.isEmpty()) "无输出" else text.take(200)
    }

    private const val RESTORE_ATTEMPTS = 2
}
