// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.phone

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log
import ai.dsh.harness.R
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * `mediaProjection` 类型的前台服务：Android 14 起，`getMediaProjection()` 必须在
 * 一个**已经**以该类型走到前台的服务里调用，否则直接抛
 * `SecurityException: Media projections require a foreground service of type ...`。
 *
 * ## 时序（这是本文件存在的全部理由）
 *
 * Android 14 的官方顺序是硬的，反过来任何一步都会失败：
 *
 * ```
 * 1. ScreenCaptureActivity 弹系统授权框，拿到 resultCode + data（用户点了允许）
 * 2. startForegroundService(ScreenCaptureService)，本服务 startForeground(type=mediaProjection)
 * 3. MediaProjectionManager.getMediaProjection(resultCode, data)
 * ```
 *
 * 第 2 步不能省、也不能排到第 3 步之后。所以 [startAndWait] 会**等到
 * `startForeground` 真的返回**才返回 true（[foregroundLatch]），调用方拿到 true
 * 之后才去取 projection。只是 `startService` 就往下走的话，`onStartCommand` 可能
 * 还在排队，getMediaProjection 就撞上"没有前台服务"的异常 —— 这个竞态在真机上
 * 偶发，在模拟器上几乎必现，因此不靠 sleep 猜。
 *
 * ## 什么时候会起不来
 *
 * 从 API 31 起，后台应用不能启动前台服务（`ForegroundServiceStartNotAllowed`）。
 * 这里的两个调用方都在允许范围内：录屏授权刚由一个可见的 Activity 完成，或者
 * 应用本身还有 `HarnessService`（specialUse）在前台。仍然 try/catch：失败要让
 * 调用方得到 `projection-failed` 而不是一次崩溃。
 *
 * ## 通知
 *
 * 前台服务必须有一条常驻通知。它的文案只说明「正在录屏」，不含任何画面内容 ——
 * 用户看到通知就知道屏幕还在被读，这是录屏类功能的基本预期。
 */
class ScreenCaptureService : Service() {

    companion object {
        private const val TAG = "DshPhone"
        private const val CHANNEL_ID = "dsh_screen_capture"
        private const val NOTIFICATION_ID = 0x5C02

        const val ACTION_START = "ai.dsh.screen.START"
        const val ACTION_STOP = "ai.dsh.screen.STOP"

        /**
         * 「已经走到前台」的信号。
         *
         * 每次 [startAndWait] 都换一个新的 latch：上一个会话的 latch 已经 count 到 0，
         * 复用它会让下一次等待瞬间返回，等于没等。
         */
        @Volatile
        private var foregroundLatch: CountDownLatch? = null

        @Volatile
        private var running = false

        fun isRunning(): Boolean = running

        /**
         * 启动并**等到前台就绪**。
         *
         * @return true 表示 `startForeground` 已经执行完，可以安全调用
         *     `getMediaProjection`；false 表示服务没起来（后台限制、ROM 拒绝），
         *     调用方应当报 `projection-failed` 并停掉它。
         */
        fun startAndWait(context: Context, timeoutMs: Long = 5_000): Boolean {
            val latch = CountDownLatch(1)
            foregroundLatch = latch
            val intent = Intent(context, ScreenCaptureService::class.java).setAction(ACTION_START)
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            } catch (e: Exception) {
                Log.w(TAG, "cannot start screen capture service", e)
                foregroundLatch = null
                return false
            }
            return try {
                latch.await(timeoutMs, TimeUnit.MILLISECONDS)
            } catch (e: InterruptedException) {
                Thread.currentThread().interrupt()
                false
            }
        }

        /** 幂等停止。`stopForeground` 在 `onStartCommand` 里做，这里只负责发意图。 */
        fun stop(context: Context) {
            val intent = Intent(context, ScreenCaptureService::class.java).setAction(ACTION_STOP)
            try {
                context.startService(intent)
            } catch (e: Exception) {
                // 服务本来就没在跑（或进程已经没了）：没有任何东西需要停。
                Log.w(TAG, "cannot stop screen capture service", e)
                running = false
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            goBackground()
            stopSelf()
            return START_NOT_STICKY
        }
        val ok = goForeground()
        running = ok
        foregroundLatch?.countDown()
        foregroundLatch = null
        if (!ok) {
            // 声明了类型却拿不到权限（正常不会发生：manifest 已声明
            // FOREGROUND_SERVICE_MEDIA_PROJECTION）。停掉自己，让调用方按失败处理，
            // 而不是留一个「看起来在跑、其实没有前台身份」的服务。
            stopSelf()
            return START_NOT_STICKY
        }
        return START_NOT_STICKY
    }

    /** @return 是否成功走到前台。 */
    private fun goForeground(): Boolean = try {
        ensureChannel()
        val notification = buildNotification()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION,
            )
        } else {
            // API 28 没有类型参数，manifest 里的 foregroundServiceType 会被忽略。
            startForeground(NOTIFICATION_ID, notification)
        }
        true
    } catch (e: Exception) {
        Log.w(TAG, "cannot go foreground for media projection", e)
        false
    }

    private fun goBackground() {
        running = false
        runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                stopForeground(STOP_FOREGROUND_REMOVE)
            } else {
                @Suppress("DEPRECATION")
                stopForeground(true)
            }
        }
    }

    override fun onDestroy() {
        running = false
        foregroundLatch?.countDown()
        foregroundLatch = null
        super.onDestroy()
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            getString(R.string.screen_capture_channel),
            // LOW：常驻但不响。录屏这件事本身已经在系统状态栏有一枚图标了，
            // 我们这条只是前台服务的合规要求，不该额外打扰用户。
            NotificationManager.IMPORTANCE_LOW,
        )
        channel.description = getString(R.string.screen_capture_channel_description)
        channel.setShowBadge(false)
        manager.createNotificationChannel(channel)
    }

    private fun buildNotification(): Notification {
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return builder
            .setContentTitle(getString(R.string.screen_capture_notification_title))
            .setContentText(getString(R.string.screen_capture_notification_text))
            // 系统资源做小图标：harness 是 library 模块，为一个通知新建一套
            // drawable 不值得，而 android.R.drawable 在任何设备上都在。
            .setSmallIcon(android.R.drawable.ic_menu_camera)
            .setOngoing(true)
            .build()
    }
}
