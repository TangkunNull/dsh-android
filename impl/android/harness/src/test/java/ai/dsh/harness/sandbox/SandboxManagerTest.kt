// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

package ai.dsh.harness.sandbox

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * SandboxManager 的纯逻辑：apt 源改写、状态阶段映射、配置文本、apt 命令文本。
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
        // 运行中的阶段原样保留（正在下载/解压/准备/安装就是那个阶段）。
        for (phase in listOf(
            SandboxManager.PHASE_DOWNLOADING,
            SandboxManager.PHASE_EXTRACTING,
            SandboxManager.PHASE_PREPARING,
            SandboxManager.PHASE_INSTALLING,
        )) {
            assertEquals(
                phase,
                SandboxManager.phaseForStatus(readyMarker = false, currentPhase = phase),
            )
            // 已 ready 的沙箱上再装额外软件（installing）或刷版本目录（preparing）时
            // 阶段要如实显示成主动阶段 —— 否则安装页看不到逐项进度。
            assertEquals(
                phase,
                SandboxManager.phaseForStatus(readyMarker = true, currentPhase = phase),
            )
        }
        // ready_base 不是 ready：没有 .dsh-ready 就报 ready_base。
        assertEquals(
            SandboxManager.PHASE_READY_BASE,
            SandboxManager.phaseForStatus(
                readyMarker = false,
                currentPhase = SandboxManager.PHASE_READY_BASE,
            ),
        )
        // 但 marker 在时 ready 是唯一判据（旧版 ready_base 残留不能压过 marker）。
        assertEquals(
            SandboxManager.PHASE_READY,
            SandboxManager.phaseForStatus(
                readyMarker = true,
                currentPhase = SandboxManager.PHASE_READY_BASE,
            ),
        )
        assertEquals(
            SandboxManager.PHASE_FAILED,
            SandboxManager.phaseForStatus(readyMarker = false, currentPhase = SandboxManager.PHASE_FAILED),
        )
    }

    @Test
    fun isActivePhaseCoversPrepareAndInstallOnly() {
        assertTrue(SandboxManager.isActivePhase(SandboxManager.PHASE_DOWNLOADING))
        assertTrue(SandboxManager.isActivePhase(SandboxManager.PHASE_EXTRACTING))
        assertTrue(SandboxManager.isActivePhase(SandboxManager.PHASE_PREPARING))
        assertTrue(SandboxManager.isActivePhase(SandboxManager.PHASE_INSTALLING))
        assertFalse(SandboxManager.isActivePhase(SandboxManager.PHASE_IDLE))
        assertFalse(SandboxManager.isActivePhase(SandboxManager.PHASE_READY_BASE))
        assertFalse(SandboxManager.isActivePhase(SandboxManager.PHASE_READY))
        assertFalse(SandboxManager.isActivePhase(SandboxManager.PHASE_FAILED))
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
    fun packageTableIsTheSixFixedPackagesInOrder() {
        assertEquals(
            listOf("python3", "git", "curl", "openssl", "ca-certificates", "nano"),
            SandboxManager.PACKAGES.map { it.id },
        )
        assertEquals("Python 3", SandboxManager.packageTitle("python3"))
        assertEquals("Git", SandboxManager.packageTitle("git"))
        assertEquals("curl", SandboxManager.packageTitle("curl"))
        assertEquals("OpenSSL", SandboxManager.packageTitle("openssl"))
        assertEquals("CA 证书", SandboxManager.packageTitle("ca-certificates"))
        assertEquals("Nano 编辑器", SandboxManager.packageTitle("nano"))
        // 未知 id 原样返回，不抛。
        assertEquals("vim", SandboxManager.packageTitle("vim"))
    }

    @Test
    fun defaultSelectionsAreTheSixPackagesAtLatest() {
        val defaults = SandboxManager.defaultSelections()
        assertEquals(
            listOf("python3", "git", "curl", "openssl", "ca-certificates", "nano"),
            defaults.keys.toList(),
        )
        assertTrue(defaults.values.all { it.isEmpty() })
    }

    @Test
    fun aptPreflightRepairsInterruptedDpkgBeforeInstall() {
        val preflight = SandboxManager.APT_PREFLIGHT_COMMAND
        assertTrue(preflight.contains("dpkg --configure -a"))
        assertTrue(preflight.contains("apt-get -f install"))
        assertTrue(preflight.contains("DEBIAN_FRONTEND=noninteractive"))
        assertFalse("不要用 set -e 破坏 || true 的修复步骤", preflight.contains("set -e"))
        assertTrue(preflight.contains("|| true"))
    }

    @Test
    fun aptUpdateKeepsListsForCatalogAndHasTimeoutOptions() {
        val update = SandboxManager.APT_UPDATE_COMMAND
        assertTrue(update.contains("apt-get update"))
        assertTrue(update.contains("Acquire::http::Timeout=20"))
        assertTrue(update.contains("Acquire::https::Timeout=20"))
        assertTrue(update.contains("Acquire::Retries=2"))
        assertFalse("apt 列表要留给 apt-cache madison 与逐项 install", update.contains("rm -rf"))
        assertFalse(update.contains("set -e"))
    }

    @Test
    fun aptInstallCommandCarriesOptionsAndExactSpec() {
        val latest = SandboxManager.aptInstallCommand("git")
        assertTrue(
            latest.contains(
                "apt-get install -y --no-install-recommends --allow-downgrades",
            ),
        )
        assertTrue(latest.contains("Acquire::http::Timeout=20"))
        assertTrue(latest.contains("Acquire::https::Timeout=20"))
        assertTrue(latest.contains("Acquire::Retries=2"))
        assertTrue(latest.endsWith(" git"))

        val pinned = SandboxManager.aptInstallCommand("git=1:2.39.5-0+deb12u1")
        assertTrue(pinned.endsWith(" git=1:2.39.5-0+deb12u1"))
        assertFalse(pinned.contains("set -e"))
    }

    @Test
    fun aptCatalogCommandAsksAllSixPackages() {
        val cmd = SandboxManager.aptCatalogCommand()
        assertTrue(cmd.contains("apt-cache madison"))
        assertFalse(cmd.contains("apt-get install"))
        for (pkg in SandboxManager.PACKAGES) {
            assertTrue("缺 ${pkg.id}", cmd.contains(pkg.id))
        }
    }

    @Test
    fun tailOfTrimsAndTruncatesDetail() {
        assertEquals("Reading package lists...", SandboxManager.tailOf("  Reading package lists...  "))
        assertEquals("", SandboxManager.tailOf("   "))
        val long = "x".repeat(500)
        assertEquals(200, SandboxManager.tailOf(long).length)
    }
}
