// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.phone

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.drawable.ColorDrawable
import android.media.projection.MediaProjectionManager
import android.os.Bundle
import android.util.Log

/**
 * 只做一件事的透明 Activity：弹系统的「开始录屏」授权框。
 *
 * ## 为什么必须是 Activity
 *
 * `MediaProjectionManager.createScreenCaptureIntent()` 返回的 Intent 只能
 * `startActivityForResult` 拿到结果 —— 系统把「用户点了允许」写在 `onActivityResult`
 * 的 `resultCode` / `data` 里，没有别的通道。用 Activity 而不是在 Flutter 的
 * MainActivity 里插一段：这段代码属于 harness 模块，它不该知道 Flutter 的存在，
 * 也不该让宿主 Activity 承担「可能被录屏授权打断」的生命周期。
 *
 * ## 为什么是透明 + 无动画 + 不进最近任务
 *
 * 用户点「立即授权」时看到的是系统弹窗，不是我们的一页空白界面。所以：
 *
 * * `Theme.Dsh.Transparent`（harness 模块 res/values/styles.xml）—— 全透明，
 *   不带标题栏；
 * * `overridePendingTransition(0, 0)` —— 不滑入滑出，避免「闪一下」；
 * * manifest 里 `excludeFromRecents=true` + `noHistory=true` —— 授权页不会出现
 *   在最近任务里，也不会在返回栈里留一层。
 *
 * ## 结果往哪去
 *
 * 只有一个消费者：[ScreenCaptureManager]。Activity 自己不持有 projection，
 * 也不做任何截图 —— 它 `finish()` 之后进程里唯一知道 `data` 的是 manager。
 * 这与 `SplashActivity` 的定位一致：一次性流程用完即走。
 *
 * 用户按返回键 / 系统拒绝 → `onActivityResult` 收到非 `RESULT_OK`；Activity 被
 * 系统回收（极端内存压力）→ `onDestroy` 里补一次失败，manager 才不会永远等在
 * 一个 `poll()` 上。两条路径都只交付一次，`delivered` 保证幂等。
 */
class ScreenCaptureActivity : Activity() {

    companion object {
        private const val TAG = "DshPhone"

        /** 与 MainActivity 的请求码分区（1001/1002）不冲突即可，这里只是内部对账用。 */
        private const val REQUEST_CAPTURE = 0x5C01
    }

    /** 结果只交付一次：`onActivityResult` 与 `onDestroy` 都可能走到交付点。 */
    private var delivered = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // 全透明：用户眼里只有系统弹窗。主题里已经声明过一次，这里再设一次是
        // 因为部分 ROM 会把 library 模块的 theme 覆盖掉，而黑底闪一下很显眼。
        window.setBackgroundDrawable(ColorDrawable(Color.TRANSPARENT))
        requestCaptureConsent()
    }

    private fun requestCaptureConsent() {
        val manager = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as? MediaProjectionManager
        if (manager == null) {
            deliverFailure("这台设备没有 MediaProjection 服务（系统裁掉了录屏能力）")
            return
        }
        val intent = try {
            manager.createScreenCaptureIntent()
        } catch (e: Exception) {
            Log.w(TAG, "createScreenCaptureIntent failed", e)
            deliverFailure("系统拒绝了录屏授权请求：${e.javaClass.simpleName}: ${e.message}")
            return
        }
        try {
            @Suppress("DEPRECATION")
            startActivityForResult(intent, REQUEST_CAPTURE)
            overridePendingTransition(0, 0)
        } catch (e: Exception) {
            Log.w(TAG, "cannot start screen capture consent", e)
            deliverFailure("打不开系统录屏授权框：${e.javaClass.simpleName}: ${e.message}")
        }
    }

    @Deprecated("MediaProjection 的授权结果只有 startActivityForResult 能给")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQUEST_CAPTURE) return
        if (resultCode == RESULT_OK && data != null) {
            deliverResult(resultCode, data)
        } else {
            // 不区分「按了取消」和「系统拒绝」：对调用方来说都是「这次没拿到授权」，
            // 但消息要能指导下一步（重试会重新弹框）。
            deliverFailure("用户拒绝了录屏授权（这次没有拿到 MediaProjection）")
        }
    }

    override fun onDestroy() {
        if (!delivered) {
            // 没走到结果就被销毁（系统回收 / 用户从最近任务清掉）：交一次失败，
            // 否则 manager 会一直等满超时才报 projection-timeout，用户看到的是
            // 一次毫无解释的 60 秒卡顿。
            deliverFailure("录屏授权页被系统关闭，没有拿到授权结果")
        }
        super.onDestroy()
    }

    private fun deliverResult(resultCode: Int, data: Intent) {
        if (delivered) return
        delivered = true
        ScreenCaptureManager.onConsentGranted(resultCode, data)
        finishQuietly()
    }

    private fun deliverFailure(message: String) {
        if (delivered) return
        delivered = true
        ScreenCaptureManager.onConsentFailure(message)
        finishQuietly()
    }

    private fun finishQuietly() {
        finish()
        overridePendingTransition(0, 0)
    }
}
