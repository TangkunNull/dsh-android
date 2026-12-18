// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.phone

import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.IBinder
import android.util.Log

/**
 * 工具服务的宿主：让 [PhoneToolServer] 活在有系统无障碍绑定的那个进程里。
 *
 * 为什么需要这个空壳 Service：无障碍服务跑在 App 的默认进程，而 `HarnessService`
 * 跑在 `:harness`。工具服务必须和无障碍服务同进程（否则每次点击都要一次跨进程
 * IPC），但它又要跟着运行时的起停走。`startService` 的组件声明没有
 * `android:process`，所以在 `:harness` 里 start 它，实例化的就是默认进程里的那一个
 * —— 这是 Android 的组件进程归属规则，不是巧合。
 *
 * 从 `:harness` 启动一个普通 Service 在 API 26+ 受后台启动限制；`HarnessService`
 * 是前台服务，App 因此处于前台态，这条路径成立。仍保留 try/catch：个别 ROM 会
 * 在「App 在后台 + 前台服务被降级」时抛 IllegalStateException，那时工具服务起不来，
 * Node 侧会得到 `phone-unavailable`，而不是一个崩溃的运行时。
 */
class PhoneToolService : Service() {

    companion object {
        private const val TAG = "DshPhone"
        const val ACTION_START = "ai.dsh.phone.START"
        const val ACTION_STOP = "ai.dsh.phone.STOP"

        /** 幂等启动。失败只记日志：这个服务不是运行时启动的前置条件。 */
        fun start(context: Context) {
            val intent = Intent(context, PhoneToolService::class.java).setAction(ACTION_START)
            try {
                context.startService(intent)
            } catch (e: Exception) {
                Log.w(TAG, "cannot start phone tool service", e)
            }
        }

        fun stop(context: Context) {
            val intent = Intent(context, PhoneToolService::class.java).setAction(ACTION_STOP)
            try {
                context.startService(intent)
            } catch (e: Exception) {
                // 起不来就说明它本来就没在跑；顺手把端点文件清掉，别留一个连不上的端口。
                Log.w(TAG, "cannot stop phone tool service", e)
                PhoneToolServer.stop(context)
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                PhoneToolServer.stop(this)
                stopSelf()
                return START_NOT_STICKY
            }
            else -> {
                PhoneToolServer.start(this)
                return START_NOT_STICKY
            }
        }
    }

    override fun onDestroy() {
        PhoneToolServer.stop(this)
        super.onDestroy()
    }
}
