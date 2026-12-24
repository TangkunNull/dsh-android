// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

package ai.dsh.harness.sandbox

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 「Linux 沙箱安装」页的纯逻辑：`apt-cache madison` 解析、版本目录 JSON 读写、
 * 勾选校验、逐项进度的通道字段。
 *
 * 不碰 Context / 文件系统（JVM 单测里没有 Android framework）。
 */
class SandboxCatalogTest {

    private val madisonSample = """
             git | 1:2.39.5-0+deb12u1 | http://mirrors.aliyun.com/debian bookworm/main arm64 Packages
             git | 1:2.39.5-0+deb12u1 | http://mirrors.aliyun.com/debian bookworm/main arm64 Packages
             git | 1:2.39.5-0+deb12u1 | http://mirrors.aliyun.com/debian-security bookworm-security/main arm64 Packages
             git | 1:2.39.4-1 | http://mirrors.aliyun.com/debian bookworm/main arm64 Packages
         python3 | 3.11.2-1+b1 | http://mirrors.aliyun.com/debian bookworm/main arm64 Packages
         python3 | 3.11.2-1 | http://mirrors.aliyun.com/debian bookworm/main arm64 Packages
           curl | 7.88.1-10+deb12u5 | http://mirrors.aliyun.com/debian bookworm/main arm64 Packages
        openssl | 3.0.11-1~deb12u2 | http://mirrors.aliyun.com/debian-security bookworm-security/main arm64 Packages
ca-certificates | 20230311 | http://mirrors.aliyun.com/debian bookworm/main arm64 Packages
           nano | 7.2-1 | http://mirrors.aliyun.com/debian bookworm/main arm64 Packages
           vim | 9.0.1378-2 | http://mirrors.aliyun.com/debian bookworm/main arm64 Packages
    """.trimIndent()

    @Test
    fun parseMadisonDedupesAndKeepsFixedPackageOrder() {
        val pkgs = SandboxManager.parseMadison(madisonSample)
        // 固定六包顺序（与 PACKAGES 一致），不是输入顺序。
        assertEquals(
            listOf("python3", "git", "curl", "openssl", "ca-certificates", "nano"),
            pkgs.map { it.id },
        )
        assertEquals(
            listOf("Python 3", "Git", "curl", "OpenSSL", "CA 证书", "Nano 编辑器"),
            pkgs.map { it.title },
        )
        // 每个包内去重、保序（main 最新在前，security 的重复版本不重复出现）。
        assertEquals(listOf("1:2.39.5-0+deb12u1", "1:2.39.4-1"), pkg(pkgs, "git").versions)
        assertEquals(listOf("3.11.2-1+b1", "3.11.2-1"), pkg(pkgs, "python3").versions)
        assertEquals(listOf("7.88.1-10+deb12u5"), pkg(pkgs, "curl").versions)
        assertEquals(listOf("3.0.11-1~deb12u2"), pkg(pkgs, "openssl").versions)
        assertEquals(listOf("20230311"), pkg(pkgs, "ca-certificates").versions)
        assertEquals(listOf("7.2-1"), pkg(pkgs, "nano").versions)
        // 不认识的包（vim）不进目录。
        assertFalse(pkgs.any { it.id == "vim" })
    }

    @Test
    fun parseMadisonHandlesEmptyAndMalformedOutput() {
        for (input in listOf("", "   \n\n", "git | 1.0", "| |\n", "garbage line\n|||\n")) {
            val pkgs = SandboxManager.parseMadison(input)
            assertEquals("input=$input", 6, pkgs.size)
            assertTrue("input=$input", pkgs.all { it.versions.isEmpty() })
        }
        // 版本号含 shell 特殊字符的行被丢弃；缺失的包版本为空数组但不消失。
        val mixed = "   curl | 7.88.1;rm -rf / | repo\n      git | | repo\n   nano | 7.2-1 | repo"
        val pkgs = SandboxManager.parseMadison(mixed)
        assertEquals(6, pkgs.size)
        assertTrue(pkg(pkgs, "curl").versions.isEmpty())
        assertTrue(pkg(pkgs, "git").versions.isEmpty())
        assertEquals(listOf("7.2-1"), pkg(pkgs, "nano").versions)
    }

    @Test
    fun catalogJsonRoundTrips() {
        val original = SandboxManager.parseMadison(madisonSample)
        val json = SandboxManager.catalogToJson(original)
        assertTrue(json.contains("\"packages\""))
        assertTrue(json.contains("\"id\": \"python3\""))
        assertTrue(json.contains("\"title\": \"Python 3\""))
        assertTrue(json.contains("\"3.11.2-1+b1\""))

        val parsed = SandboxManager.parseCatalogJson(json)
        assertEquals(original.map { it.id }, parsed.map { it.id })
        assertEquals(original.map { it.title }, parsed.map { it.title })
        assertEquals(original.map { it.versions }, parsed.map { it.versions })
    }

    @Test
    fun parseCatalogJsonIsSafeOnGarbage() {
        for (input in listOf("", "  ", "null", "{}", "not json at all", "{\"packages\": [", "[]")) {
            assertTrue("input=$input", SandboxManager.parseCatalogJson(input).isEmpty())
        }
        // 缺 title 用组件表的标题兜底；版本里的非法字符被丢掉。
        val partial = """
            {"packages": [{"id": "git", "versions": ["1:2.39.5-0+deb12u1", "bad;ver", "1:2.39.5-0+deb12u1"]}]}
        """.trimIndent()
        val parsed = SandboxManager.parseCatalogJson(partial)
        assertEquals(1, parsed.size)
        assertEquals("Git", parsed[0].title)
        assertEquals(listOf("1:2.39.5-0+deb12u1"), parsed[0].versions)
    }

    @Test
    fun catalogPackageMapsToChannelFields() {
        val map = SandboxManager.CatalogPkg("git", "Git", listOf("1:2.39.5-0+deb12u1")).toMap()
        assertEquals(setOf("id", "title", "versions"), map.keys)
        assertEquals("git", map["id"])
        assertEquals(listOf("1:2.39.5-0+deb12u1"), map["versions"])
    }

    @Test
    fun pkgProgressMapsToChannelFields() {
        val map = SandboxManager.PkgProgress(
            "git",
            "Git",
            SandboxManager.PKG_INSTALLING,
            "Unpacking git",
        ).toMap()
        assertEquals(setOf("id", "name", "phase", "detail"), map.keys)
        assertEquals("Git", map["name"])
        assertEquals("installing", map["phase"])
        assertEquals("Unpacking git", map["detail"])
    }

    @Test
    fun validateSelectionsAcceptsEmptyVersionAsLatest() {
        val check = SandboxManager.validateSelections(
            linkedMapOf("python3" to ""),
            mapOf("python3" to listOf("3.11.2-1+b1")),
        )
        assertTrue(check.ok)
        assertEquals(mapOf("python3" to ""), check.selections)
        assertEquals("", check.error)
    }

    @Test
    fun validateSelectionsAcceptsVersionFromCatalogAndKeepsOrder() {
        val catalog = mapOf(
            "python3" to listOf("3.11.2-1+b1", "3.11.2-1"),
            "git" to listOf("1:2.39.5-0+deb12u1"),
        )
        val check = SandboxManager.validateSelections(
            linkedMapOf("git" to "1:2.39.5-0+deb12u1", "python3" to "3.11.2-1"),
            catalog,
        )
        assertTrue(check.ok)
        assertEquals(
            listOf("git" to "1:2.39.5-0+deb12u1", "python3" to "3.11.2-1"),
            check.selections.entries.map { it.key to it.value },
        )
    }

    @Test
    fun validateSelectionsRejectsEmptyRequests() {
        val catalog = mapOf("git" to listOf("1:2.39.5-0+deb12u1"))
        for (raw in listOf(null, emptyMap<String, String>())) {
            val check = SandboxManager.validateSelections(raw, catalog)
            assertFalse(check.ok)
            assertTrue(check.error.contains("至少选择"))
        }
    }

    @Test
    fun validateSelectionsRejectsUnknownIdAndDangerousCharacters() {
        val catalog = mapOf("git" to listOf("1:2.39.5-0+deb12u1"))
        val unknown = SandboxManager.validateSelections(mapOf("vim" to ""), catalog)
        assertFalse(unknown.ok)
        assertTrue(unknown.error.contains("未知的软件"))
        assertTrue(unknown.error.contains("vim"))

        val injected = SandboxManager.validateSelections(
            mapOf("git" to "1.0; rm -rf /news"),
            catalog,
        )
        assertFalse(injected.ok)
        assertTrue(injected.error.contains("非法字符"))

        for (bad in listOf("1.0 && rm -rf /", "\$(whoami)", "`id`", "1.0\ngit", "  ;  ")) {
            val check = SandboxManager.validateSelections(mapOf("git" to bad), catalog)
            assertFalse("bad=$bad", check.ok)
        }
    }

    @Test
    fun validateSelectionsRejectsVersionNotInCatalog() {
        val catalog = mapOf(
            "git" to listOf("1:2.39.5-0+deb12u1"),
            "nano" to emptyList(),
        )
        val missing = SandboxManager.validateSelections(mapOf("git" to "9.9.9"), catalog)
        assertFalse(missing.ok)
        assertTrue(missing.error.contains("没有版本 9.9.9"))

        val noVersions = SandboxManager.validateSelections(mapOf("nano" to "7.2-1"), catalog)
        assertFalse(noVersions.ok)
        assertTrue(noVersions.error.contains("没有可用版本"))
        // 没版本列表时「不指定版本」仍然合法（交给 apt 自己解析）。
        assertTrue(SandboxManager.validateSelections(mapOf("nano" to ""), catalog).ok)
    }

    @Test
    fun isValidTokenRejectsShellMetacharacters() {
        assertTrue(SandboxManager.isValidToken("3.11.2-1+b1"))
        assertTrue(SandboxManager.isValidToken("1:2.39.5-0+deb12u1"))
        assertTrue(SandboxManager.isValidToken("3.0.11-1~deb12u2"))
        assertTrue(SandboxManager.isValidToken("20230311"))
        for (bad in listOf("", "1.0;ls", "1.0 && ls", "\$(id)", "a b", "1.0|x", "\"1.0\"")) {
            assertFalse("bad=$bad", SandboxManager.isValidToken(bad))
        }
    }

    private fun pkg(pkgs: List<SandboxManager.CatalogPkg>, id: String): SandboxManager.CatalogPkg =
        pkgs.first { it.id == id }
}
