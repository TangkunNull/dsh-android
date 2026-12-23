// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

package ai.dsh.harness.sandbox

import java.io.File
import java.nio.file.Files
import java.nio.file.Paths
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** SandboxConfig 的纯逻辑：默认值、非法回落、JSON/env 文本、apt 源切换、磁盘应用。 */
class SandboxConfigTest {

    @get:Rule
    val tmp = TemporaryFolder()

    @Test
    fun defaultsMatchSpec() {
        val cfg = SandboxConfig.Config()
        assertEquals(true, cfg.enabled)
        assertEquals("root", cfg.defaultCwd)
        assertEquals("aliyun", cfg.aptMirror)
        assertEquals("default", cfg.dns)
        assertEquals("Asia/Shanghai", cfg.timezone)

        // fromMap(null) / 空 map 都是默认值。
        assertEquals(cfg, SandboxConfig.Config.fromMap(null))
        assertEquals(cfg, SandboxConfig.Config.fromMap(emptyMap<String, Any>()))
    }

    @Test
    fun illegalValuesFallBackToDefaults() {
        val cfg = SandboxConfig.Config.fromMap(
            mapOf(
                "enabled" to "maybe",
                "defaultCwd" to "/tmp",
                "aptMirror" to "ustc",
                "dns" to "9.9.9.9",
                "timezone" to "Mars/Olympus",
            ),
        )
        assertEquals(SandboxConfig.Config(), cfg)

        // 合法值保留，缺省字段仍回落默认。
        // 0.1.59 起 `enabled` 不再可配：旧值 false 一律被强制纠正为启用。
        val partial = SandboxConfig.Config.fromMap(
            mapOf(
                "enabled" to false,
                "defaultCwd" to "workspace",
                "aptMirror" to "tuna",
            ),
        )
        assertTrue(partial.enabled)
        assertEquals("workspace", partial.defaultCwd)
        assertEquals("tuna", partial.aptMirror)
        assertEquals("default", partial.dns)
        assertEquals("Asia/Shanghai", partial.timezone)
    }

    @Test
    fun enabledIsAlwaysTrueRegardlessOfInput() {
        // 任何输入（false / "false" / 缺省 / 垃圾值）都得到启用状态。
        val inputs = listOf<Map<*, *>?>(
            null,
            emptyMap<String, Any>(),
            mapOf("enabled" to false),
            mapOf("enabled" to "false"),
            mapOf("enabled" to "FALSE"),
            mapOf("enabled" to "maybe"),
        )
        for (input in inputs) {
            val cfg = SandboxConfig.Config.fromMap(input)
            assertTrue("input=$input", cfg.enabled)
            assertEquals(true, cfg.toMap()["enabled"])
            assertTrue(SandboxConfig.toJson(cfg).contains("\"enabled\": true"))
            assertTrue(SandboxConfig.envText(cfg).startsWith("ENABLED=1\n"))
        }
        // 直接构造的 Config 也永远是启用（类型上没有禁用的位置）。
        assertTrue(SandboxConfig.Config().enabled)
    }

    @Test
    fun toMapHasExactFieldNames() {
        val map = SandboxConfig.Config().toMap()
        assertEquals(
            setOf("enabled", "defaultCwd", "aptMirror", "dns", "timezone"),
            map.keys,
        )
    }

    @Test
    fun jsonRoundTrips() {
        val cfg = SandboxConfig.Config(
            defaultCwd = "workspace",
            aptMirror = "official",
            dns = "google",
            timezone = "UTC",
        )
        val json = SandboxConfig.toJson(cfg)
        assertTrue(json.contains("\"enabled\": true"))
        assertEquals(cfg, SandboxConfig.parseJson(json))

        // 旧版遗留的 "enabled": false 仍能解析（其它字段照读），但 enabled 被纠正为 true。
        val partial = SandboxConfig.parseJson(
            """
            {
              "enabled": false,
              "defaultCwd": "workspace",
              "aptMirror": "bogus",
              "dns": "114"
            }
            """.trimIndent(),
        )
        assertTrue(partial.enabled)
        assertEquals("workspace", partial.defaultCwd)
        assertEquals("aliyun", partial.aptMirror)
        assertEquals("114", partial.dns)
        assertEquals("Asia/Shanghai", partial.timezone)
    }

    @Test
    fun envTextHasSimpleKeyValueLines() {
        assertEquals(
            "ENABLED=1\nDEFAULT_CWD=root\n",
            SandboxConfig.envText(SandboxConfig.Config()),
        )
        // 无论配置怎么来，env 永远写 ENABLED=1（垫片看到 ENABLED=0 会直接退出）。
        assertEquals(
            "ENABLED=1\nDEFAULT_CWD=workspace\n",
            SandboxConfig.envText(
                SandboxConfig.Config.fromMap(mapOf("enabled" to false, "defaultCwd" to "workspace")),
            ),
        )
        assertEquals(
            "ENABLED=1\nDEFAULT_CWD=workspace\n",
            SandboxConfig.envText(SandboxConfig.Config(defaultCwd = "workspace")),
        )
    }

    @Test
    fun resolvConfForEveryDnsChoice() {
        assertEquals(
            "nameserver 223.5.5.5\nnameserver 114.114.114.114\nnameserver 8.8.8.8\n",
            SandboxConfig.resolvConfText("default"),
        )
        assertEquals("nameserver 223.5.5.5\n", SandboxConfig.resolvConfText("alidns"))
        assertEquals("nameserver 114.114.114.114\n", SandboxConfig.resolvConfText("114"))
        assertEquals("nameserver 8.8.8.8\n", SandboxConfig.resolvConfText("google"))
        // 非法值回落 default 的三行。
        assertEquals(
            SandboxConfig.resolvConfText("default"),
            SandboxConfig.resolvConfText("bogus"),
        )
    }

    private val debianSources = """
        Types: deb
        URIs: http://deb.debian.org/debian
        Suites: bookworm bookworm-updates

        Types: deb
        URIs: http://deb.debian.org/debian-security
        Suites: bookworm-security
    """.trimIndent()

    @Test
    fun aptMirrorSwitchingNormalizesHostsWithoutStacking() {
        val aliyun = SandboxConfig.rewriteAptSources(debianSources, "aliyun")
        assertTrue(aliyun.contains("URIs: http://mirrors.aliyun.com/debian\n"))
        assertTrue(aliyun.contains("URIs: http://mirrors.aliyun.com/debian-security\n"))

        val tuna = SandboxConfig.rewriteAptSources(aliyun, "tuna")
        assertTrue(tuna.contains("URIs: http://mirrors.tuna.tsinghua.edu.cn/debian\n"))
        assertTrue(tuna.contains("URIs: http://mirrors.tuna.tsinghua.edu.cn/debian-security\n"))
        assertFalse(tuna.contains("aliyun"))
        assertFalse(tuna.contains("debian-security-security"))
        assertFalse(tuna.contains("tsinghua.edu.cn/debian-security-security"))

        val official = SandboxConfig.rewriteAptSources(tuna, "official")
        assertTrue(official.contains("URIs: http://deb.debian.org/debian\n"))
        assertTrue(official.contains("URIs: http://deb.debian.org/debian-security\n"))
        assertFalse(official.contains("tsinghua"))
        assertFalse(official.contains("aliyun"))

        // 回到 aliyun 仍然干净（反复切换不叠词）。
        val back = SandboxConfig.rewriteAptSources(official, "aliyun")
        assertEquals(aliyun, back)
    }

    @Test
    fun aptMirrorPreservesSchemeAndLeavesUnknownMirrorsAlone() {
        val https = "URIs: https://deb.debian.org/debian\n"
        assertEquals(
            "URIs: https://mirrors.aliyun.com/debian\n",
            SandboxConfig.rewriteAptSources(https, "aliyun"),
        )
        val unknown = "URIs: https://mirror.example/debian\n"
        assertEquals(unknown, SandboxConfig.rewriteAptSources(unknown, "tuna"))
    }

    @Test
    fun applyToRootfsWritesDnsAptAndTimezone() {
        val rootfs = tmp.newFolder("rootfs")
        val sources = File(rootfs, "etc/apt/sources.list.d/debian.sources")
        sources.parentFile!!.mkdirs()
        sources.writeText(debianSources)

        val zone = File(rootfs, "usr/share/zoneinfo/Asia/Shanghai")
        zone.parentFile!!.mkdirs()
        zone.writeText("zoneinfo")

        val cfg = SandboxConfig.Config(
            aptMirror = "tuna",
            dns = "alidns",
            timezone = "Asia/Shanghai",
        )
        val warnings = SandboxConfig.applyToRootfs(rootfs, cfg) { target, link ->
            Files.createSymbolicLink(Paths.get(link), Paths.get(target))
        }
        assertTrue(warnings.toString(), warnings.isEmpty())

        assertEquals(
            "nameserver 223.5.5.5\n",
            File(rootfs, "etc/resolv.conf").readText(),
        )
        val rewritten = sources.readText()
        assertTrue(rewritten.contains("http://mirrors.tuna.tsinghua.edu.cn/debian\n"))
        assertTrue(rewritten.contains("http://mirrors.tuna.tsinghua.edu.cn/debian-security\n"))

        assertEquals("Asia/Shanghai\n", File(rootfs, "etc/timezone").readText())
        val localtime = File(rootfs, "etc/localtime").toPath()
        assertTrue(Files.isSymbolicLink(localtime))
        assertEquals("/usr/share/zoneinfo/Asia/Shanghai", Files.readSymbolicLink(localtime).toString())
    }

    @Test
    fun applyToRootfsReplacesOldLocaltimeAndSkipsMissingZoneinfo() {
        val rootfs = tmp.newFolder("rootfs2")
        val etc = File(rootfs, "etc").apply { mkdirs() }
        File(etc, "localtime").writeText("stale")
        // rootfs 内没有 usr/share/zoneinfo/UTC：只写 /etc/timezone 文本，不建链接也不报错。
        val warnings = SandboxConfig.applyToRootfs(
            rootfs,
            SandboxConfig.Config(timezone = "UTC", dns = "google", aptMirror = "official"),
        ) { target, link ->
            Files.createSymbolicLink(Paths.get(link), Paths.get(target))
        }
        assertTrue(warnings.toString(), warnings.isEmpty())
        assertEquals("UTC\n", File(etc, "timezone").readText())
        assertFalse(Files.isSymbolicLink(File(etc, "localtime").toPath()))
        assertTrue(File(etc, "localtime").isFile)
        assertEquals("nameserver 8.8.8.8\n", File(etc, "resolv.conf").readText())

        // 再次写入同一配置：旧链接/文件被替换。
        val zone = File(rootfs, "usr/share/zoneinfo/UTC")
        zone.parentFile!!.mkdirs()
        zone.writeText("zoneinfo")
        val warnings2 = SandboxConfig.applyToRootfs(
            rootfs,
            SandboxConfig.Config(timezone = "UTC"),
        ) { target, link ->
            Files.createSymbolicLink(Paths.get(link), Paths.get(target))
        }
        assertTrue(warnings2.toString(), warnings2.isEmpty())
        assertTrue(Files.isSymbolicLink(File(etc, "localtime").toPath()))
        assertEquals("/usr/share/zoneinfo/UTC", Files.readSymbolicLink(File(etc, "localtime").toPath()).toString())
    }
}
