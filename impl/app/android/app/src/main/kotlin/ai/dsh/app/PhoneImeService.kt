// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

package ai.dsh.app

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.inputmethodservice.InputMethodService
import android.os.Build
import android.util.Base64
import android.util.Log
import ai.dsh.harness.phone.PhoneImeProtocol

/**
 * 「DSH 输入法」：一个**没有键盘**的输入法。
 *
 * ## 它存在的唯一理由
 *
 * 中文进不了输入框。两条现成的路都不通（详见 `PhoneImeProtocol` 的类注释）：
 * `input text` 走 KeyCharacterMap 只认 ASCII；无障碍 `ACTION_SET_TEXT` 只有主屏上的
 * 普通输入框接受它。剩下唯一能送 Unicode 的通路是 `InputConnection`，而拿到它的前提
 * 是**自己就是当前输入法**。
 *
 * 所以这里的做法是：模型要写中文时，工具服务（harness）把当前输入法临时切成这个
 * 服务，发一条带 nonce 的广播，这里 `commitText` 之后它再切回用户原来的输入法。
 * 整个过程 1 秒左右，用户看到的是一次没有键盘弹出的输入。
 *
 * ## 为什么没有键盘界面
 *
 * [onEvaluateInputViewShown] 恒 false：我们不提供任何按键。弹出一个空键盘会挡住
 * 用户正在看的界面，而这里要的只是「一根通往 InputConnection 的管子」。
 *
 * ## 安全：谁能让我们打字
 *
 * 发送方是 `am broadcast`（shell uid），所以**不能**用同 UID 或
 * `RECEIVER_NOT_EXPORTED` 挡人 —— 那样连 shell 的广播自己也收不到，整条路直接废掉。
 * 真正的门是一次性 nonce：工具服务把 32 位十六进制写进 `filesDir/phone-ime-token.txt`
 * （0600，只有本 App 能读），广播带上它，[onReceive] 常量时间比对后立刻删除。
 * 猜不中、读不到、复用不了。`sender` extra 只是廉价的一致性检查。
 *
 * 另外，`commitText` 只在 [currentInputConnection] 非空时有效 —— 也就是「我们的
 * 输入法正被系统绑定在一个有焦点的输入框上」。平时用户用别的输入法时，这个服务
 * 根本没有输入连接，任何伪造广播都写不进任何字符。
 */
class PhoneImeService : InputMethodService() {

    private var receiver: BroadcastReceiver? = null

    override fun onCreate() {
        super.onCreate()
        registerCommitReceiver()
    }

    override fun onDestroy() {
        unregisterCommitReceiver()
        super.onDestroy()
    }

    /**
     * 永不自带键盘视图。
     *
     * 返回值只影响系统要不要把我们的 input view 显示出来；`InputConnection` 与
     * `onStartInput` 不受影响，所以提交照样能工作。
     */
    override fun onEvaluateInputViewShown(): Boolean = false

    // ── 广播 ─────────────────────────────────────────────────────────────

    /**
     * 注册提交广播。
     *
     * API 33 起注册非系统广播必须显式声明 exported 标志（不写直接 SecurityException）。
     * 这里只能是 `RECEIVER_EXPORTED`：发送方是 shell（另一个 UID），`NOT_EXPORTED`
     * 会把它一起挡掉。安全性由 nonce 承担（见类注释）。
     */
    private fun registerCommitReceiver() {
        val filter = IntentFilter(PhoneImeProtocol.ACTION_COMMIT)
        val next = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                handleCommit(intent)
            }
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(next, filter, Context.RECEIVER_EXPORTED)
            } else {
                @Suppress("UnspecifiedRegisterReceiverFlag")
                registerReceiver(next, filter)
            }
            receiver = next
        } catch (e: Exception) {
            // 注册失败不该让输入法崩掉：它仍然能当「当前输入法」用，只是收不到提交。
            Log.w(TAG, "cannot register commit receiver", e)
        }
    }

    private fun unregisterCommitReceiver() {
        val current = receiver ?: return
        receiver = null
        runCatching { unregisterReceiver(current) }
    }

    /** 一条提交广播：[sender 校验] → [nonce 比对] → `commitText` → 写回执。 */
    private fun handleCommit(intent: Intent?) {
        if (intent == null) return
        if (intent.action != PhoneImeProtocol.ACTION_COMMIT) return

        // 廉价一致性检查：只认自己包里发出来的（真正的门是下面的 nonce）。
        val sender = intent.getStringExtra(PhoneImeProtocol.EXTRA_SENDER)
        if (sender != packageName) {
            Log.w(TAG, "commit broadcast from unexpected sender=$sender; ignored")
            return
        }
        val token = intent.getStringExtra(PhoneImeProtocol.EXTRA_TOKEN).orEmpty()
        if (!PhoneImeProtocol.consumeToken(this, token)) {
            Log.w(TAG, "commit broadcast without a valid token; ignored")
            return
        }

        val encoded = intent.getStringExtra(PhoneImeProtocol.EXTRA_B64).orEmpty()
        val text = try {
            String(Base64.decode(encoded, Base64.NO_WRAP), Charsets.UTF_8)
        } catch (e: Exception) {
            PhoneImeProtocol.writeReceipt(this, false, "bad-base64", 0)
            Log.w(TAG, "commit broadcast with undecodable payload", e)
            return
        }
        if (text.isEmpty()) {
            PhoneImeProtocol.writeReceipt(this, false, "empty-text", 0)
            return
        }

        val connection = currentInputConnection
        if (connection == null) {
            // 「切过去了但没有输入框」—— 这是最常见的一种失败，原因要写清楚给模型看。
            PhoneImeProtocol.writeReceipt(this, false, "no-input-connection", text.length)
            Log.w(TAG, "commitText skipped: no input connection")
            return
        }
        try {
            // newCursorPosition=1：光标落在提交内容之后（与键盘输入的行为一致）。
            connection.commitText(text, 1)
            lastCommitted = text
            PhoneImeProtocol.writeReceipt(this, true, "", text.length)
            Log.i(TAG, "committed ${text.length} chars via DSH IME")
        } catch (e: Exception) {
            PhoneImeProtocol.writeReceipt(this, false, "commit-failed: ${e.javaClass.simpleName}", text.length)
            Log.w(TAG, "commitText failed", e)
        }
    }

    companion object {
        private const val TAG = "DshPhoneIme"

        /**
         * 最近一次成功提交的文本。
         *
         * 只用于诊断（`adb shell dumpsys` 看不到它，但同进程的调试代码能读）。
         * **不落盘、不写日志**：这是用户输入的内容。
         */
        @Volatile
        var lastCommitted: String = ""
            // internal（= 本 Gradle 模块内可写）：服务实例自己写，其它模块只读。
            internal set
    }
}
