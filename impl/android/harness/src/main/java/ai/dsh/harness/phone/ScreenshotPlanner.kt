// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.phone

/**
 * 「这次 screenshot 调用最终该走哪条路」的纯逻辑决策。
 *
 * 抽出来不是为了好看：这段规则原来藏在 [PhoneToolServer] 的 `when` 里，
 * 而它恰好是这次修复的核心（Android 10 及以下也能用默认的 `a11y` 档位截图）。
 * 纯 Kotlin、不碰 Android framework，于是可以在 JVM 单测里逐条固定
 * （`ScreenshotPlannerTest`）—— 真机没有 API 28/29 的时候也能验分支。
 *
 * 规则（对应 `PhoneSettings.screenshotMode` 的三个档位）：
 *
 * * `a11y` + API ≥ 30 → [Target.A11Y]（无障碍服务直接截，不弹窗）；
 * * `a11y` + API < 30 → [Target.PROJECTION_SESSION]。`takeScreenshot` 是 API 30
 *   才有的 API，旧系统上无障碍截图不可能成功；自动落到 MediaProjection 会话：
 *   第一次弹一次系统录屏授权，用户允许后保持，之后同一会话内直接截。用户不需要
 *   先去设置页把档位改成「保持录屏授权」。
 * * `projection-each` / `projection-session` → 原样保持，不因 API 版本改变语义。
 *
 * 另一个入口是 [shouldFallbackToProjection]：API ≥ 30 也可能遇到没有
 * `takeScreenshot` 的 ROM（自定义系统裁了/改了方法），那时 `screenshotPngBase64`
 * 抛 `phone-screenshot-unsupported`，同样应当回退到会话投影，而不是让模型看到
 * 一次「这台机器不能截图」。
 */
object ScreenshotPlanner {

    /** `AccessibilityService.takeScreenshot` 首次出现的最低 API（Android 11）。 */
    const val MIN_A11Y_SDK = 30

    /** 计划里实际要跑的截图实现。 */
    enum class Target {
        /** 无障碍 `takeScreenshot`。 */
        A11Y,

        /** 每次截图弹一次系统录屏授权（`PhoneSettings.SHOT_PROJECTION_EACH`）。 */
        PROJECTION_EACH,

        /** 复用已授权的录屏会话；未授权时由调用方自动发起一次授权（保持到停止）。 */
        PROJECTION_SESSION,
    }

    /**
     * 按设置档位与系统版本决定实现。
     *
     * @param mode `PhoneSettings.SHOT_*` 之一（文件里读出来的值）。
     * @param sdkInt `Build.VERSION.SDK_INT`（由调用方传入，本对象不依赖 Android）。
     * @return null 表示档位未知 —— 调用方应当抛 `phone-screenshot-mode-unknown`，
     *   不要静默选一个默认实现。
     */
    fun resolve(mode: String, sdkInt: Int): Target? = when (mode) {
        PhoneSettings.SHOT_A11Y -> if (sdkInt >= MIN_A11Y_SDK) Target.A11Y else Target.PROJECTION_SESSION
        PhoneSettings.SHOT_PROJECTION_EACH -> Target.PROJECTION_EACH
        PhoneSettings.SHOT_PROJECTION_SESSION -> Target.PROJECTION_SESSION
        else -> null
    }

    /**
     * 无障碍截图失败时是否该回退到会话投影。
     *
     * 只认 `phone-screenshot-unsupported`（「这个 ROM 没有 takeScreenshot 方法」）。
     * 其它失败（`phone-screenshot-rejected` / `timeout` / `failed`）说明无障碍是
     * 有能力的，只是这一次没成；拿投影顶替会把真正的故障（无障碍被解绑）藏起来。
     */
    fun shouldFallbackToProjection(errorCode: String): Boolean =
        errorCode == CODE_A11Y_UNSUPPORTED
}

/**
 * 无障碍截图「此 ROM 没有 takeScreenshot 方法」的稳定错误码（与
 * `PhoneAccessibilityService.invokeTakeScreenshot` 对齐）。放在顶层常量里：
 * 决策与抛出点共用一个值，不靠字符串两边各写一遍。
 */
const val CODE_A11Y_UNSUPPORTED = "phone-screenshot-unsupported"
