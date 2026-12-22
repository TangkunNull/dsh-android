// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.phone

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 截图实现的决策表。
 *
 * 三条产品要求（对应 Android 10 及以下也能用默认 a11y 档位的修复）：
 *  1. API < 30 + a11y → 走投影会话（首次弹一次授权，之后保持）；
 *  2. API ≥ 30 + a11y → 走无障碍截图；
 *  3. projection-each / projection-session 不因系统版本改变。
 *
 * 纯 JVM 断言：没有 Android framework、没有真机也能把分支固定住。
 */
class ScreenshotPlannerTest {

    @Test
    fun a11yFallsBackToProjectionSessionBelowApi30() {
        for (sdk in listOf(28, 29)) {
            assertEquals(
                "API $sdk + a11y 应回退到投影会话",
                ScreenshotPlanner.Target.PROJECTION_SESSION,
                ScreenshotPlanner.resolve(PhoneSettings.SHOT_A11Y, sdk),
            )
        }
    }

    @Test
    fun a11yStaysA11yFromApi30() {
        for (sdk in listOf(30, 31, 33, 34, 35)) {
            assertEquals(
                "API $sdk + a11y 应走无障碍截图",
                ScreenshotPlanner.Target.A11Y,
                ScreenshotPlanner.resolve(PhoneSettings.SHOT_A11Y, sdk),
            )
        }
    }

    @Test
    fun projectionModesAreUnchangedAcrossApiLevels() {
        for (sdk in listOf(28, 29, 30, 35)) {
            assertEquals(
                "API $sdk + projection-each 不应改变",
                ScreenshotPlanner.Target.PROJECTION_EACH,
                ScreenshotPlanner.resolve(PhoneSettings.SHOT_PROJECTION_EACH, sdk),
            )
            assertEquals(
                "API $sdk + projection-session 不应改变",
                ScreenshotPlanner.Target.PROJECTION_SESSION,
                ScreenshotPlanner.resolve(PhoneSettings.SHOT_PROJECTION_SESSION, sdk),
            )
        }
    }

    @Test
    fun unknownModeResolvesToNull() {
        assertNull(ScreenshotPlanner.resolve("no-such-mode", 35))
        assertNull(ScreenshotPlanner.resolve("", 35))
    }

    @Test
    fun onlyUnsupportedErrorFallsBackToProjection() {
        assertTrue(ScreenshotPlanner.shouldFallbackToProjection(CODE_A11Y_UNSUPPORTED))
        assertFalse(ScreenshotPlanner.shouldFallbackToProjection("phone-screenshot-rejected"))
        assertFalse(ScreenshotPlanner.shouldFallbackToProjection("phone-screenshot-timeout"))
        assertFalse(ScreenshotPlanner.shouldFallbackToProjection("phone-screenshot-failed"))
        assertFalse(ScreenshotPlanner.shouldFallbackToProjection(""))
    }
}
