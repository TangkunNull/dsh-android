// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

package ai.dsh.harness.sandbox

import java.io.File
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.Path
import java.nio.file.Paths
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/**
 * SandboxFs 的纯逻辑：虚拟路径校验、真实根越界、rootfs 虚拟 chroot 解析、
 * 列表/预览/stat/mkdir/rename/delete（含「删符号链接不跟随目标」）。
 */
class SandboxFsTest {

    @get:Rule
    val tmp = TemporaryFolder()

    private fun link(link: Path, target: String) {
        Files.createSymbolicLink(link, Paths.get(target))
    }

    private fun makeRootfs(): Path {
        val rootfs = tmp.newFolder("rootfs").toPath()
        Files.createDirectories(rootfs.resolve("usr/bin"))
        Files.write(rootfs.resolve("usr/bin/mawk"), "mawk".toByteArray())
        Files.write(rootfs.resolve("usr/bin/bash"), "bash".toByteArray())
        Files.createDirectories(rootfs.resolve("etc/alternatives"))
        Files.write(rootfs.resolve("etc/passwd"), "root:x:0:0:root:/root:/bin/sh\n".toByteArray())
        // Debian rootfs 的真实形态：bin -> usr/bin（相对）、alternatives 目标绝对但语义相对 rootfs。
        link(rootfs.resolve("bin"), "usr/bin")
        link(rootfs.resolve("etc/alternatives/awk"), "/usr/bin/mawk")
        // 绝对链接也不能落到宿主 /etc/passwd：语义上等于 rootfs/etc/passwd。
        link(rootfs.resolve("abs-passwd"), "/etc/passwd")
        return rootfs
    }

    // ── 虚拟路径校验 ──────────────────────────────────────────────────────

    @Test
    fun normalizesVirtualPathsAndRejectsUnsafeInput() {
        assertEquals("/", SandboxFsPaths.normalizeVirtual("/"))
        assertEquals("/etc/apt", SandboxFsPaths.normalizeVirtual("/etc/apt/"))
        assertEquals("/etc/apt", SandboxFsPaths.normalizeVirtual("//etc/./apt"))
        for (bad in listOf("etc", "", "/a/../b", "/..", "/a\u0000b")) {
            val failed = try {
                SandboxFsPaths.normalizeVirtual(bad); false
            } catch (e: FsFailure) {
                true
            }
            assertTrue("应拒绝非法路径：$bad", failed)
        }
    }

    @Test
    fun validateNameRejectsBadSegments() {
        for (bad in listOf("", ".", "..", "a/b", "a\u0000b")) {
            val failed = try {
                SandboxFsPaths.validateName(bad); false
            } catch (e: FsFailure) {
                true
            }
            assertTrue("应拒绝名字：$bad", failed)
        }
        assertEquals("ok.txt", SandboxFsPaths.validateName("ok.txt"))
    }

    // ── rootfs 虚拟 chroot 解析 ───────────────────────────────────────────

    @Test
    fun rootfsResolvesRelativeAndAbsoluteSymlinksInsideRootfs() {
        val rootfs = makeRootfs()
        val bin = SandboxFsPaths.resolveRootfs(rootfs, "/bin")
        assertTrue(bin.exists)
        assertEquals(rootfs.resolve("usr/bin").normalize(), bin.hostPath.normalize())

        val awk = SandboxFsPaths.resolveRootfs(rootfs, "/etc/alternatives/awk")
        assertTrue(awk.exists)
        assertEquals(rootfs.resolve("usr/bin/mawk").normalize(), awk.hostPath.normalize())

        // 绝对目标 /etc/passwd 必须解析到 rootfs 内，绝不落到宿主真实 /etc/passwd。
        val passwd = SandboxFsPaths.resolveRootfs(rootfs, "/abs-passwd")
        assertTrue(passwd.exists)
        assertEquals(rootfs.resolve("etc/passwd").normalize(), passwd.hostPath.normalize())
        assertTrue(SandboxFsPaths.isInside(rootfs, passwd.hostPath))

        // 通过符号链接目录继续下一段。
        val mawkViaBin = SandboxFsPaths.resolveRootfs(rootfs, "/bin/mawk")
        assertTrue(mawkViaBin.exists)
        assertEquals(rootfs.resolve("usr/bin/mawk").normalize(), mawkViaBin.hostPath.normalize())
    }

    @Test
    fun rootfsDetectsSymlinkLoopAndMissingTarget() {
        val rootfs = makeRootfs()
        link(rootfs.resolve("loop-a"), "loop-b")
        link(rootfs.resolve("loop-b"), "loop-a")
        val loopFailed = try {
            SandboxFsPaths.resolveRootfs(rootfs, "/loop-a"); false
        } catch (e: FsFailure) {
            e.message?.contains("循环") == true
        }
        assertTrue("应检测符号链接循环", loopFailed)

        link(rootfs.resolve("dangling"), "no/such/file")
        val dangling = SandboxFsPaths.resolveRootfs(rootfs, "/dangling")
        assertFalse(dangling.exists)
    }

    // ── 真实根越界 ────────────────────────────────────────────────────────

    @Test
    fun realRootRejectsSymlinkEscape() {
        val ws = tmp.newFolder("workspace").toPath()
        val outside = tmp.newFolder("outside").toPath()
        Files.write(outside.resolve("secret.txt"), "secret".toByteArray())
        Files.write(ws.resolve("ok.txt"), "ok".toByteArray())
        link(ws.resolve("escape"), "../outside")
        link(ws.resolve("abs-escape"), outside.resolve("secret.txt").toString())

        val inRoot = SandboxFsPaths.resolveInRoot(ws, "/ok.txt")
        assertEquals(ws.resolve("ok.txt").toFile().canonicalFile.toPath(), inRoot)

        for (bad in listOf("/escape/secret.txt", "/abs-escape")) {
            val failed = try {
                SandboxFsPaths.resolveInRoot(ws, bad); false
            } catch (e: FsFailure) {
                e.message == "该路径超出允许范围"
            }
            assertTrue("应拒绝越界路径：$bad", failed)
        }

        val readEscape = SandboxFs.readIn(
            SandboxFs.RootKind.WORKSPACE,
            ws,
            "/escape/secret.txt",
        )
        assertEquals(false, readEscape["ok"])
        assertEquals("该路径超出允许范围", readEscape["error"])
    }

    // ── list ──────────────────────────────────────────────────────────────

    @Test
    fun rootfsListReturnsVirtualPathsAndSymlinkTypes() {
        val rootfs = makeRootfs()
        @Suppress("UNCHECKED_CAST")
        val rootListing = SandboxFs.listIn(SandboxFs.RootKind.SANDBOX, rootfs, "/")
        assertEquals(true, rootListing["ok"])
        assertEquals("/", rootListing["path"])
        val entries = rootListing["entries"] as List<Map<String, Any>>
        val byName = entries.associateBy { it["name"] as String }
        val bin = byName.getValue("bin")
        assertEquals("dir", bin["type"])
        assertEquals(true, bin["symlink"])
        assertEquals("/bin", bin["path"])
        // 目录在前、同类按名称不区分大小写。
        val names = entries.map { it["name"] as String }
        assertTrue(names.indexOf("etc") < names.indexOf("abs-passwd"))

        @Suppress("UNCHECKED_CAST")
        val binListing = SandboxFs.listIn(SandboxFs.RootKind.SANDBOX, rootfs, "/bin")
        assertEquals(true, binListing["ok"])
        val binEntries = binListing["entries"] as List<Map<String, Any>>
        val mawk = binEntries.first { it["name"] == "mawk" }
        assertEquals("/bin/mawk", mawk["path"])

        val statBin = SandboxFs.statIn(SandboxFs.RootKind.SANDBOX, rootfs, "/bin")
        assertEquals(true, statBin["ok"])
        assertEquals("dir", statBin["type"])
        assertEquals(true, statBin["symlink"])
        assertEquals("usr/bin", statBin["linkTarget"])
    }

    @Test
    fun normalRootListSortsDirsFirstAndDoesNotFollowEscapeLink() {
        val ws = tmp.newFolder("ws2").toPath()
        val outside = tmp.newFolder("outside2").toPath()
        Files.createDirectories(ws.resolve("zdir"))
        Files.createDirectories(ws.resolve("adir"))
        Files.write(ws.resolve("b.txt"), "b".toByteArray())
        Files.write(ws.resolve("A.txt"), "A".toByteArray())
        link(ws.resolve("escape"), outside.toString())

        @Suppress("UNCHECKED_CAST")
        val listing = SandboxFs.listIn(SandboxFs.RootKind.WORKSPACE, ws, "/") as Map<String, Any>
        assertEquals(true, listing["ok"])
        assertEquals(false, listing["truncated"])
        val entries = listing["entries"] as List<Map<String, Any>>
        assertEquals(
            listOf("adir", "zdir", "A.txt", "b.txt", "escape"),
            entries.map { it["name"] },
        )
        val escape = entries.first { it["name"] == "escape" }
        assertEquals("symlink", escape["type"])
        assertEquals(true, escape["symlink"])
        assertEquals("/escape", escape["path"])
    }

    @Test
    fun listReportsMissingPathAndNotDirectoryInChinese() {
        val ws = tmp.newFolder("ws3").toPath()
        Files.write(ws.resolve("file.txt"), "x".toByteArray())

        val missing = SandboxFs.listIn(SandboxFs.RootKind.WORKSPACE, ws, "/nope")
        assertEquals(false, missing["ok"])
        assertTrue((missing["error"] as String).contains("不存在"))

        val notDir = SandboxFs.listIn(SandboxFs.RootKind.WORKSPACE, ws, "/file.txt")
        assertEquals(false, notDir["ok"])
        assertTrue((notDir["error"] as String).contains("不是"))
    }

    @Test
    fun listTruncatesAt2000Entries() {
        val ws = tmp.newFolder("ws-big").toPath()
        for (i in 0 until 2005) {
            Files.write(ws.resolve("f%04d".format(i)), ByteArray(0))
        }
        @Suppress("UNCHECKED_CAST")
        val listing = SandboxFs.listIn(SandboxFs.RootKind.WORKSPACE, ws, "/") as Map<String, Any>
        assertEquals(true, listing["ok"])
        assertEquals(true, listing["truncated"])
        assertEquals(2000, (listing["entries"] as List<*>).size)
    }

    // ── read ──────────────────────────────────────────────────────────────

    @Test
    fun readTextImageUnsupportedAndDirectory() {
        val ws = tmp.newFolder("ws4").toPath()
        Files.write(ws.resolve("hello.txt"), "你好，沙箱".toByteArray(Charsets.UTF_8))
        Files.write(ws.resolve("pic.png"), byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47))
        Files.write(ws.resolve("bin.dat"), byteArrayOf(0x00, 0x01, 0x02))
        Files.createDirectories(ws.resolve("dir"))

        val text = SandboxFs.readIn(SandboxFs.RootKind.WORKSPACE, ws, "/hello.txt")
        assertEquals(true, text["ok"])
        assertEquals("text", text["kind"])
        assertEquals("你好，沙箱", text["text"])
        assertEquals("hello.txt", text["name"])
        assertEquals(false, text["truncated"])

        val image = SandboxFs.readIn(SandboxFs.RootKind.WORKSPACE, ws, "/pic.png")
        assertEquals("image", image["kind"])
        assertEquals("image/png", image["mime"])
        assertTrue((image["base64"] as String).isNotEmpty())

        val binary = SandboxFs.readIn(SandboxFs.RootKind.WORKSPACE, ws, "/bin.dat")
        assertEquals(true, binary["ok"])
        assertEquals("unsupported", binary["kind"])
        assertEquals("没有可以打开此文件的查看器。", binary["reason"])

        val dir = SandboxFs.readIn(SandboxFs.RootKind.WORKSPACE, ws, "/dir")
        assertEquals(false, dir["ok"])
        assertEquals("这是一个目录，不是文件", dir["error"])

        val missing = SandboxFs.readIn(SandboxFs.RootKind.WORKSPACE, ws, "/nope.txt")
        assertEquals(false, missing["ok"])
        assertTrue((missing["error"] as String).contains("不存在"))
    }

    @Test
    fun readThroughRootfsSymlinks() {
        val rootfs = makeRootfs()
        val text = SandboxFs.readIn(SandboxFs.RootKind.SANDBOX, rootfs, "/etc/alternatives/awk")
        assertEquals(true, text["ok"])
        assertEquals("text", text["kind"])
        assertEquals("mawk", text["text"])
    }

    // ── 写操作 ────────────────────────────────────────────────────────────

    @Test
    fun mkdirRenameDeleteOnRootfsSymlinkedDir() {
        val rootfs = makeRootfs()
        val made = SandboxFs.mkdirIn(SandboxFs.RootKind.SANDBOX, rootfs, "/bin", "newtool")
        assertEquals(true, made["ok"])
        assertEquals("/bin/newtool", made["path"])
        assertTrue(Files.isDirectory(rootfs.resolve("usr/bin/newtool")))
        assertTrue(Files.isSymbolicLink(rootfs.resolve("bin")))

        val dup = SandboxFs.mkdirIn(SandboxFs.RootKind.SANDBOX, rootfs, "/bin", "newtool")
        assertEquals(false, dup["ok"])
        assertTrue((dup["error"] as String).contains("已存在"))

        val renamed = SandboxFs.renameIn(SandboxFs.RootKind.SANDBOX, rootfs, "/bin/newtool", "renamed")
        assertEquals(true, renamed["ok"])
        assertEquals("/bin/renamed", renamed["path"])
        assertTrue(Files.isDirectory(rootfs.resolve("usr/bin/renamed")))
        assertFalse(Files.exists(rootfs.resolve("usr/bin/newtool")))

        val conflict = SandboxFs.renameIn(SandboxFs.RootKind.SANDBOX, rootfs, "/bin/renamed", "bash")
        assertEquals(false, conflict["ok"])
        assertTrue((conflict["error"] as String).contains("已存在"))

        val deleted = SandboxFs.deleteIn(SandboxFs.RootKind.SANDBOX, rootfs, "/bin/renamed")
        assertEquals(true, deleted["ok"])
        assertFalse(Files.exists(rootfs.resolve("usr/bin/renamed")))
    }

    @Test
    fun deleteSymlinkOnlyRemovesLinkNotTarget() {
        val rootfs = makeRootfs()
        // 删除 /bin 只能删 rootfs/bin 这个链接，绝不能删到 rootfs/usr/bin。
        val deleted = SandboxFs.deleteIn(SandboxFs.RootKind.SANDBOX, rootfs, "/bin")
        assertEquals(true, deleted["ok"])
        assertFalse(Files.exists(rootfs.resolve("bin"), LinkOption.NOFOLLOW_LINKS))
        assertTrue(Files.isDirectory(rootfs.resolve("usr/bin")))
        assertTrue(Files.isRegularFile(rootfs.resolve("usr/bin/mawk")))

        // 递归删除目录里的符号链接也不跟随目标。
        val ws = tmp.newFolder("ws-del").toPath()
        val outside = tmp.newFolder("outside-del").toPath()
        Files.write(outside.resolve("keep.txt"), "keep".toByteArray())
        Files.createDirectories(ws.resolve("dir"))
        link(ws.resolve("dir/link"), outside.toString())
        val ok = SandboxFs.deleteIn(SandboxFs.RootKind.WORKSPACE, ws, "/dir")
        assertEquals(true, ok["ok"])
        assertTrue(Files.isRegularFile(outside.resolve("keep.txt")))
    }

    @Test
    fun deleteAndRenameRejectRootAndWorkspaceWritesWork() {
        val ws = tmp.newFolder("ws5").toPath()
        val rootDelete = SandboxFs.deleteIn(SandboxFs.RootKind.WORKSPACE, ws, "/")
        assertEquals(false, rootDelete["ok"])
        assertTrue((rootDelete["error"] as String).contains("根目录"))

        val rootRename = SandboxFs.renameIn(SandboxFs.RootKind.WORKSPACE, ws, "/", "x")
        assertEquals(false, rootRename["ok"])

        val made = SandboxFs.mkdirIn(SandboxFs.RootKind.WORKSPACE, ws, "/", "sub")
        assertEquals(true, made["ok"])
        assertEquals("/sub", made["path"])
        assertTrue(Files.isDirectory(ws.resolve("sub")))

        val renamed = SandboxFs.renameIn(SandboxFs.RootKind.WORKSPACE, ws, "/sub", "sub2")
        assertEquals(true, renamed["ok"])
        assertEquals("/sub2", renamed["path"])

        val deleted = SandboxFs.deleteIn(SandboxFs.RootKind.WORKSPACE, ws, "/sub2")
        assertEquals(true, deleted["ok"])
        assertFalse(Files.exists(ws.resolve("sub2")))
    }

    @Test
    fun statReturnsSymlinkMetadataAndLinkTarget() {
        val rootfs = makeRootfs()
        val awk = SandboxFs.statIn(SandboxFs.RootKind.SANDBOX, rootfs, "/etc/alternatives/awk")
        assertEquals(true, awk["ok"])
        assertEquals("awk", awk["name"])
        assertEquals("file", awk["type"])
        assertEquals(true, awk["symlink"])
        assertEquals("/usr/bin/mawk", awk["linkTarget"])
        assertNotNull(awk["mtimeMs"])

        val ws = tmp.newFolder("ws-stat").toPath()
        Files.write(ws.resolve("f.txt"), "abc".toByteArray())
        val stat = SandboxFs.statIn(SandboxFs.RootKind.WORKSPACE, ws, "/f.txt")
        assertEquals(true, stat["ok"])
        assertEquals("f.txt", stat["name"])
        assertEquals("file", stat["type"])
        assertEquals(3L, (stat["size"] as Number).toLong())
        assertEquals(false, stat["symlink"])
        assertFalse(stat.containsKey("linkTarget"))
    }
}
