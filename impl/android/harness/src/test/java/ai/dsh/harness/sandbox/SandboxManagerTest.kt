// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

package ai.dsh.harness.sandbox

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * SandboxManager 的纯逻辑：apt 源改写、状态阶段映射、配置文本。
 *
 * 不碰 Context / 文件系统：真机路径与线程在真机验证，这里固定的是「同一份输入
 * 必须得到同一份结果」的那些字符串与状态规则。
 */
class SandboxManagerTest {

    @Test
    fun rewriteAptSourcesReplacesSecurityBeforeMain() {
        val input = """
            Types: deb
            URIs: http://deb.debian.org/debian
            Suites: bookworm bookworm-updates

            Types: deb
            URIs: http://deb.debian.org/debian-security
            Suites: bookworm-security
        """.trimIndent()

        val out = SandboxManager.rewriteAptSources(input)
        assertTrue(out.contains("URIs: http://mirrors.aliyun.com/debian\n"))
        assertTrue(out.contains("URIs: http://mirrors.aliyun.com/debian-security\n"))
        // 不能出现 `.../debian-security` 里 deiban 失效或安全源被重复改写的样子
        assertFalse(out.contains("deb.debian.org"))
        assertFalse(out.contains("debian-security-security"))
        assertFalse(out.contains("aliyun.com/debian-security-security"))
    }

    @Test
    fun rewriteAptSourcesLeavesUnknownMirrorsAlone() {
        val input = "URIs: https://mirror.example/debian\n"
        assertEquals(input, SandboxManager.rewriteAptSources(input))
    }

    @Test
    fun phaseForStatusRequiresReadyMarkerForColdStart() {
        // 冷启动 phase 初值 idle，但 marker 在 → ready。
        assertEquals(
            SandboxManager.PHASE_READY,
            SandboxManager.phaseForStatus(readyMarker = true, currentPhase = SandboxManager.PHASE_IDLE),
        )
        // marker 不在 → 绝不是 ready（哪怕内存里残留 ready）。
        assertEquals(
            SandboxManager.PHASE_IDLE,
            SandboxManager.phaseForStatus(readyMarker = false, currentPhase = SandboxManager.PHASE_READY),
        )
        // 运行中的阶段原样保留（正在下载/解压/安装就是那个阶段）。
        for (phase in listOf(
            SandboxManager.PHASE_DOWNLOADING,
            SandboxManager.PHASE_EXTRACTING,
            SandboxManager.PHASE_INSTALLING,
        )) {
            assertEquals(
                phase,
                SandboxManager.phaseForStatus(readyMarker = false, currentPhase = phase),
            )
        }
        assertEquals(
            SandboxManager.PHASE_FAILED,
            SandboxManager.phaseForStatus(readyMarker = false, currentPhase = SandboxManager.PHASE_FAILED),
        )
    }

    @Test
    fun configTextsUseExpectedValues() {
        val resolv = SandboxManager.resolvConfText()
        assertTrue(resolv.contains("nameserver 223.5.5.5"))
        assertTrue(resolv.contains("nameserver 114.114.114.114"))
        assertTrue(resolv.contains("nameserver 8.8.8.8"))

        val aptConf = SandboxManager.aptConfText()
        assertTrue(aptConf.contains("APT::Sandbox::User \"root\";"))
        assertTrue(aptConf.contains("Acquire::Languages \"none\";"))
    }

    @Test
    fun aptCommandRepairsInterruptedDpkgBeforeInstall() {
        val cmd = SandboxManager.APT_COMMAND
        assertTrue(cmd.contains("dpkg --configure -a"))
        assertTrue(cmd.contains("apt-get -f install"))
        assertTrue(cmd.contains("apt-get update"))
        assertTrue(
            cmd.contains("apt-get install -y --no-install-recommends git python3 ca-certificates curl"),
        )
        assertFalse("不要用 set -e 破坏 || true 的修复步骤", cmd.contains("set -e"))
        assertTrue(
            "dpkg 修复必须在 apt-get install 之前",
            cmd.indexOf("dpkg --configure -a") < cmd.indexOf("apt-get install"),
        )
        assertTrue(
            "apt-get -f install 必须在 apt-get install 之前",
            cmd.indexOf("apt-get -f install") < cmd.indexOf("apt-get install"),
        )
    }
}
