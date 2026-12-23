// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

package ai.dsh.harness.sandbox

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.nio.file.FileVisitResult
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.Paths
import java.nio.file.SimpleFileVisitor
import java.nio.file.StandardCopyOption
import java.nio.file.StandardOpenOption
import java.nio.file.attribute.BasicFileAttributes
import java.util.zip.GZIPOutputStream

/**
 * tar.gz 解包器的纯 JVM 契约测试。
 *
 * 不需要 Android framework：`Ops` 注入记录器，符号链接/硬链接不真的落盘（JVM 上
 * `android.system.Os` 是桩），但路径归一化、PAX/GNU 长名、可执行位、越界拒绝全部
 * 走与真机同一份解析代码。
 */
class SandboxTarTest {

    /** 记录解包动作的假 Ops。 */
    private class RecordingOps(private val root: File) : SandboxTar.Ops {
        val dirs = mutableListOf<String>()
        val files = mutableMapOf<String, String>()
        val executables = mutableSetOf<String>()
        val symlinks = mutableMapOf<String, String>()
        val hardlinks = mutableMapOf<String, String>()

        private fun rel(file: File): String = file.relativeTo(root).invariantSeparatorsPath

        override fun mkdirs(dir: File): Boolean {
            dirs.add(rel(dir))
            return true
        }

        override fun writeFile(file: File, input: InputStream): Long {
            val bytes = input.readBytes()
            files[rel(file)] = String(bytes, Charsets.UTF_8)
            return bytes.size.toLong()
        }

        override fun setExecutable(file: File) {
            executables.add(rel(file))
        }

        override fun symlink(link: File, target: String) {
            symlinks[rel(link)] = target
        }

        override fun hardlink(link: File, target: File) {
            hardlinks[rel(link)] = rel(target)
        }
    }

    /**
     * 真实落盘的 Ops（JDK NIO）：不依赖 `android.system.Os`，用来验证「符号链接真的
     * 建在磁盘上」时解包器的行为 —— 包括不会跟随链接写到 destRoot 之外。
     */
    private class NioOps(private val counter: Counters = Counters()) : SandboxTar.Ops {
        class Counters {
            var files: Int = 0
            var symlinks: Int = 0
            var hardlinks: Int = 0
        }

        override fun mkdirs(dir: File): Boolean = dir.isDirectory || dir.mkdirs()

        override fun writeFile(file: File, input: InputStream): Long {
            var total = 0L
            Files.newOutputStream(
                file.toPath(),
                StandardOpenOption.CREATE,
                StandardOpenOption.TRUNCATE_EXISTING,
                StandardOpenOption.WRITE,
            ).use { out ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    val n = input.read(buffer)
                    if (n < 0) break
                    out.write(buffer, 0, n)
                    total += n
                }
            }
            counter.files++
            return total
        }

        override fun setExecutable(file: File) {
            file.setExecutable(true, false)
        }

        override fun symlink(link: File, target: String) {
            Files.deleteIfExists(link.toPath())
            Files.createSymbolicLink(link.toPath(), Paths.get(target))
            counter.symlinks++
        }

        override fun hardlink(link: File, target: File) {
            link.parentFile?.let { mkdirs(it) }
            Files.deleteIfExists(link.toPath())
            try {
                Files.createLink(link.toPath(), target.toPath())
            } catch (e: Exception) {
                // 文件系统不支持硬链接时退化为复制（与 DefaultOps 一致）。
                Files.copy(target.toPath(), link.toPath(), StandardCopyOption.REPLACE_EXISTING)
                if (target.canExecute()) setExecutable(link)
            }
            counter.hardlinks++
        }
    }

    private fun deleteTree(root: File) {
        val path = root.toPath()
        if (!Files.exists(path, java.nio.file.LinkOption.NOFOLLOW_LINKS)) return
        Files.walkFileTree(
            path,
            object : SimpleFileVisitor<Path>() {
                override fun visitFile(file: Path, attrs: BasicFileAttributes): FileVisitResult {
                    Files.deleteIfExists(file)
                    return FileVisitResult.CONTINUE
                }

                override fun postVisitDirectory(dir: Path, exc: IOException?): FileVisitResult {
                    Files.deleteIfExists(dir)
                    return FileVisitResult.CONTINUE
                }
            },
        )
    }

    private fun tempRoot(): File {
        val dir = File.createTempFile("sandbox-tar-test-", "")
        dir.delete()
        assertTrue(dir.mkdirs())
        dir.deleteOnExit()
        return dir
    }

    private fun expectIOException(block: () -> Unit): IOException {
        try {
            block()
        } catch (e: IOException) {
            return e
        }
        fail("应当抛 IOException")
        throw AssertionError("unreachable")
    }

    @Test
    fun extractsFilesDirsSymlinksHardlinksAndExecutableBits() {
        val tar = TarBuilder()
        tar.addDir("usr")
        tar.addDir("usr/bin")
        tar.addFile("usr/bin/hello", "#!/bin/sh\necho hi\n", mode = 0b111_101_101)
        tar.addFile("usr/lib/data.txt", "plain", mode = 0b110_100_100)
        tar.addSymlink("usr/bin/sh", "/usr/bin/hello")
        tar.addHardlink("usr/bin/hi", "./usr/bin/hello")

        val root = File("/virtual/rootfs")
        val ops = RecordingOps(root)
        SandboxTar.extract(
            gzip = tar.toGzip().inputStream(),
            compressedBytes = tar.compressedSize(),
            destRoot = root,
            ops = ops,
        )

        assertEquals("#!/bin/sh\necho hi\n", ops.files["usr/bin/hello"])
        assertEquals("plain", ops.files["usr/lib/data.txt"])
        // 只有带任一 exec 位的条目才置可执行位。
        assertTrue(ops.executables.contains("usr/bin/hello"))
        assertFalse(ops.executables.contains("usr/lib/data.txt"))
        // 绝对符号链接必须原样保存（相对 rootfs 根，不是宿主的 /usr/bin/hello）。
        assertEquals("/usr/bin/hello", ops.symlinks["usr/bin/sh"])
        // 硬链接目标里的 `./` 被归一化去掉。
        assertEquals("usr/bin/hello", ops.hardlinks["usr/bin/hi"])
        assertTrue(ops.dirs.contains("usr/bin"))
    }

    @Test
    fun rejectsParentTraversalEntry() {
        val tar = TarBuilder()
        tar.addFile("../evil", "boom")
        val root = File("/virtual/rootfs")
        val ops = RecordingOps(root)
        val err = expectIOException {
            SandboxTar.extract(tar.toGzip().inputStream(), tar.compressedSize(), root, ops)
        }
        assertTrue(err.message!!.contains(".."))
        assertTrue(ops.files.isEmpty())
    }

    @Test
    fun rejectsAbsoluteEntry() {
        val tar = TarBuilder()
        tar.addFile("/etc/evil", "boom")
        val root = File("/virtual/rootfs")
        val ops = RecordingOps(root)
        val err = expectIOException {
            SandboxTar.extract(tar.toGzip().inputStream(), tar.compressedSize(), root, ops)
        }
        assertTrue(err.message!!.contains("绝对路径"))
        assertTrue(ops.files.isEmpty())
    }

    @Test
    fun rejectsEntryUnderSymlink() {
        val tar = TarBuilder()
        tar.addSymlink("escape", "/tmp")
        tar.addFile("escape/pwn", "boom")
        val root = File("/virtual/rootfs")
        val ops = RecordingOps(root)
        val err = expectIOException {
            SandboxTar.extract(tar.toGzip().inputStream(), tar.compressedSize(), root, ops)
        }
        assertTrue(err.message!!.contains("符号链接"))
        assertTrue(ops.files.isEmpty())
    }

    /**
     * ① 先建 symlink `a -> /tmp/outside`，后出现同名普通文件条目 `a`：
     * 必须拒绝，绝不能顺着链接写到 rootfs 外（`FileOutputStream` 会跟随链接）。
     */
    @Test
    fun rejectsFileEntryWithSameNameAsSymlink() {
        val tar = TarBuilder()
        tar.addSymlink("a", "/tmp/outside")
        tar.addFile("a", "pwned")

        val root = File("/virtual/rootfs")
        val ops = RecordingOps(root)
        val err = expectIOException {
            SandboxTar.extract(tar.toGzip().inputStream(), tar.compressedSize(), root, ops)
        }
        assertTrue(err.message!!.contains("符号链接"))
        assertFalse(ops.files.containsKey("a"))
        assertTrue(ops.files.isEmpty())
    }

    /**
     * ② 先建 symlink `d -> <outside>`，后出现 `d/f`：
     * 必须拒绝，且外部目录里真的没有 `f`（用真实落盘的 NioOps 验证）。
     */
    @Test
    fun rejectsEntryUnderRealSymlinkWithoutWritingOutside() {
        val root = tempRoot()
        val outside = Files.createTempDirectory("sandbox-outside-").toFile()
        try {
            val tar = TarBuilder()
            tar.addSymlink("d", outside.absolutePath)
            tar.addFile("d/f", "pwned")

            val err = expectIOException {
                SandboxTar.extract(
                    tar.toGzip().inputStream(),
                    tar.compressedSize(),
                    root,
                    NioOps(),
                )
            }
            assertTrue(err.message!!.contains("符号链接"))
            assertFalse(File(outside, "f").exists())
            // 合法的符号链接条目本身建出来了，只是后续条目不许穿过它。
            assertTrue(Files.isSymbolicLink(File(root, "d").toPath()))
        } finally {
            deleteTree(root)
            deleteTree(outside)
        }
    }

    /** 磁盘上已经存在同名符号链接（上次解包残留 / 外部预置）时，普通文件条目同样拒绝。 */
    @Test
    fun rejectsFileEntryOverwritingOnDiskSymlink() {
        val root = tempRoot()
        val outside = Files.createTempDirectory("sandbox-outside-").toFile()
        try {
            Files.createSymbolicLink(File(root, "a").toPath(), outside.toPath())
            val tar = TarBuilder()
            tar.addFile("a", "pwned")

            val err = expectIOException {
                SandboxTar.extract(
                    tar.toGzip().inputStream(),
                    tar.compressedSize(),
                    root,
                    NioOps(),
                )
            }
            assertTrue(err.message!!.contains("符号链接"))
            assertFalse(File(outside, "a").exists())
        } finally {
            deleteTree(root)
            deleteTree(outside)
        }
    }

    /** 目录级硬链接/目录条目覆盖已建符号链接也必须拒绝。 */
    @Test
    fun rejectsDirAndHardlinkEntriesOverSymlink() {
        val tarDir = TarBuilder()
        tarDir.addSymlink("a", "/tmp/outside")
        tarDir.addDir("a")
        val root = File("/virtual/rootfs")
        val dirErr = expectIOException {
            SandboxTar.extract(tarDir.toGzip().inputStream(), tarDir.compressedSize(), root, RecordingOps(root))
        }
        assertTrue(dirErr.message!!.contains("符号链接"))

        val tarHard = TarBuilder()
        tarHard.addFile("real", "data")
        tarHard.addSymlink("a", "/tmp/outside")
        tarHard.addHardlink("a", "./real")
        val hardErr = expectIOException {
            SandboxTar.extract(tarHard.toGzip().inputStream(), tarHard.compressedSize(), root, RecordingOps(root))
        }
        assertTrue(hardErr.message!!.contains("符号链接"))
    }

    /**
     * 合法的目录符号链接（`bin -> usr/bin`）必须允许创建，后续正常的 `usr/bin/...`
     * 条目不受影响（真实 rootfs 依赖这个）。
     */
    @Test
    fun allowsLegitimateDirectorySymlinkAndSiblingEntries() {
        val root = tempRoot()
        try {
            val tar = TarBuilder()
            tar.addSymlink("bin", "usr/bin")
            tar.addDir("usr")
            tar.addDir("usr/bin")
            tar.addFile("usr/bin/hello", "#!/bin/sh\n", mode = 0b111_101_101)

            SandboxTar.extract(tar.toGzip().inputStream(), tar.compressedSize(), root, NioOps())

            assertTrue(Files.isSymbolicLink(File(root, "bin").toPath()))
            assertEquals("usr/bin", Files.readSymbolicLink(File(root, "bin").toPath()).toString())
            assertEquals("#!/bin/sh\n", File(root, "usr/bin/hello").readText())
        } finally {
            deleteTree(root)
        }
    }

    /**
     * ③ 真实 Debian rootfs 冒烟：本地有 `/tmp/debian-bookworm-arm64.tar.gz` 时解到临时
     * 目录，校验 3265 普通文件 / 506 符号链接 / 2 硬链接，且 `bin` 仍是符号链接、
     * `usr/bin/bash` 正常落盘。夹具不在时跳过（不阻塞 CI）。
     */
    @Test
    fun extractsRealDebianRootfsFixture() {
        val fixture = File("/tmp/debian-bookworm-arm64.tar.gz")
        assumeTrue("缺少本地夹具 ${fixture.absolutePath}，跳过", fixture.isFile)
        val root = tempRoot()
        try {
            val counters = NioOps.Counters()
            SandboxTar.extractTarGz(fixture, root, NioOps(counters))
            assertEquals(3265, counters.files)
            assertEquals(506, counters.symlinks)
            assertEquals(2, counters.hardlinks)
            assertTrue(Files.isSymbolicLink(File(root, "bin").toPath()))
            assertTrue(File(root, "usr/bin/bash").isFile)
            assertTrue(File(root, "etc/os-release").isFile)
        } finally {
            deleteTree(root)
        }
    }

    @Test
    fun supportsGnuLongNameAndPaxPathAndLinkpath() {
        val longName = "usr/share/" + "a".repeat(120) + "/long.txt"
        val tar = TarBuilder()
        tar.addGnuLongName(longName)
        tar.addFileRawName("truncated", "long-ok")
        tar.addPax(mapOf("path" to "usr/bin/pax-name", "linkpath" to "/usr/bin/target"))
        tar.addSymlinkRawName("ignored", "ignored-target")

        val root = File("/virtual/rootfs")
        val ops = RecordingOps(root)
        SandboxTar.extract(tar.toGzip().inputStream(), tar.compressedSize(), root, ops)

        assertEquals("long-ok", ops.files[longName])
        assertEquals("/usr/bin/target", ops.symlinks["usr/bin/pax-name"])
    }

    @Test
    fun parsePaxReadsLengthPrefixedRecords() {
        fun record(keyValue: String): String {
            val body = " $keyValue\n"
            var len = body.length + 1
            while (true) {
                val candidate = "$len$body"
                if (candidate.length == len) return candidate
                len = candidate.length
            }
        }
        val parsed = SandboxTar.parsePax(record("path=abc/def") + record("linkpath=/x/y"))
        assertEquals("abc/def", parsed["path"])
        assertEquals("/x/y", parsed["linkpath"])
    }

    /** 构造小 tar：ustar 头 + 512 对齐数据，校验和用空格代入后求和。 */
    private class TarBuilder {
        private val out = ByteArrayOutputStream()

        fun addDir(name: String) {
            header(name, 0b111_101_101, 0, '5', "")
        }

        fun addFile(name: String, content: String, mode: Int = 0b110_100_100) {
            val data = content.toByteArray(Charsets.UTF_8)
            header(name, mode, data.size, '0', "")
            writeData(data)
        }

        fun addSymlink(name: String, target: String) {
            header(name, 0b111_111_111, 0, '2', target)
        }

        fun addHardlink(name: String, target: String) {
            header(name, 0b110_100_100, 0, '1', target)
        }

        fun addGnuLongName(name: String) {
            val data = (name + "\u0000").toByteArray(Charsets.UTF_8)
            header("././@LongLink", 0, data.size, 'L', "")
            writeData(data)
        }

        fun addPax(records: Map<String, String>) {
            val body = records.entries.joinToString("") { (k, v) ->
                val record = " $k=$v\n"
                // 长度字段包含自身的十进制长度：先粗算再迭代到稳定。
                var len = record.length + 1
                while (true) {
                    val candidate = "$len$record"
                    if (candidate.length == len) break
                    len = candidate.length
                }
                "${len}$record"
            }
            val data = body.toByteArray(Charsets.UTF_8)
            header("PaxHeaders/entry", 0b110_100_100, data.size, 'x', "")
            writeData(data)
        }

        fun addFileRawName(name: String, content: String) = addFile(name, content)
        fun addSymlinkRawName(name: String, target: String) = addSymlink(name, target)

        private fun writeData(data: ByteArray) {
            out.write(data)
            val pad = (512 - (data.size % 512)) % 512
            if (pad > 0) out.write(ByteArray(pad))
        }

        private fun putOctal(buffer: ByteArray, offset: Int, length: Int, value: Long) {
            val text = value.toString(8).padStart(length - 1, '0') + "\u0000"
            val bytes = text.toByteArray(Charsets.US_ASCII)
            System.arraycopy(bytes, 0, buffer, offset, minOf(bytes.size, length))
        }

        private fun header(name: String, mode: Int, size: Int, type: Char, link: String) {
            val buf = ByteArray(512)
            val nameBytes = name.toByteArray(Charsets.UTF_8)
            System.arraycopy(nameBytes, 0, buf, 0, minOf(nameBytes.size, 100))
            putOctal(buf, 100, 8, mode.toLong())
            putOctal(buf, 108, 8, 0)
            putOctal(buf, 116, 8, 0)
            putOctal(buf, 124, 12, size.toLong())
            putOctal(buf, 136, 12, 0)
            // 校验和计算时该字段按 8 个空格算。
            for (i in 0 until 8) buf[148 + i] = ' '.code.toByte()
            buf[156] = type.code.toByte()
            val linkBytes = link.toByteArray(Charsets.UTF_8)
            System.arraycopy(linkBytes, 0, buf, 157, minOf(linkBytes.size, 100))
            val magic = "ustar".toByteArray(Charsets.US_ASCII)
            System.arraycopy(magic, 0, buf, 257, magic.size)
            buf[262] = 0
            buf[263] = '0'.code.toByte()
            buf[264] = '0'.code.toByte()
            var sum = 0L
            for (b in buf) sum += (b.toInt() and 0xFF)
            val sumText = sum.toString(8).padStart(6, '0')
            val sumBytes = (sumText + "\u0000 ").toByteArray(Charsets.US_ASCII)
            System.arraycopy(sumBytes, 0, buf, 148, 8)
            out.write(buf)
        }

        private var gzSize = 0L

        fun toGzip(): ByteArray {
            out.write(ByteArray(1024))
            val raw = out.toByteArray()
            val compressed = ByteArrayOutputStream()
            GZIPOutputStream(compressed).use { it.write(raw) }
            val bytes = compressed.toByteArray()
            gzSize = bytes.size.toLong()
            return bytes
        }

        fun compressedSize(): Long = gzSize
    }
}
