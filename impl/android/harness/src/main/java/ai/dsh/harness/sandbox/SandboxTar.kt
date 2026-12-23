// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

package ai.dsh.harness.sandbox

import android.system.ErrnoException
import android.system.Os
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.nio.file.Files
import java.util.zip.GZIPInputStream

/**
 * Debian rootfs 的 tar.gz 解包器。
 *
 * 不用 `TarArchiveInputStream` 之类的库的原因：这个仓库不引第三方 Java 依赖，而
 * 我们要的只有「流式读 ustar + 恢复符号链接/硬链接/可执行位 + 拒绝路径穿越」。
 *
 * ## 为什么符号链接要原样存
 *
 * Debian rootfs 里的链接分两种：
 *
 * * `/etc/alternatives/awk -> /usr/bin/mawk` —— **相对 rootfs 根的绝对链接**。
 *   在设备上把它写成宿主的 `/usr/bin/mawk` 是错的（那指向 Android 系统）；
 *   `Os.symlink("/usr/bin/mawk", ...)` 存原文，PRoot 会在 rootfs 内解析它。
 * * `bin -> usr/bin` —— 普通相对链接。
 *
 * 所以这里从不 resolve 链接目标，只拒绝条目路径本身逃出目标目录（绝对路径 /
 * `..`），并记录已创建的符号链接，禁止后续条目**穿过或覆盖**它落盘（磁盘上已有
 * 的符号链接组件同样拒绝）。
 *
 * ## 可注入的 Ops
 *
 * 解包动作（建目录、写文件、置可执行位、建链接）全走 [Ops]：Android 上用
 * [DefaultOps]（`Os.symlink` / `Os.link` / `Os.chmod`），JVM 单测里注入记录器，
 * 这样测试不需要 Android framework，也不需要 root。
 */
object SandboxTar {

    private const val BLOCK = 512

    /** 单个元数据条目（PAX / GNU longname）的大小上限，防止伪造包头撑爆内存。 */
    private const val MAX_META_BYTES = 4L * 1024 * 1024

    interface Ops {
        fun mkdirs(dir: File): Boolean
        fun writeFile(file: File, input: InputStream): Long
        fun setExecutable(file: File)
        fun symlink(link: File, target: String)
        fun hardlink(link: File, target: File)
    }

    /**
     * 解包时「路径组件是否为符号链接」的判定：先查本次归档已建的链接集合，再查
     * 磁盘上的真实类型（`lstat`，不跟随）。
     *
     * 用 `Files.isSymbolicLink` 而不是 `File.exists()/canonicalPath`：前者不跟随链接，
     * 路径不存在时返回 false，JVM 单测与 Android 上行为一致；`canonicalPath` 会去
     * 解析链接（可能落到 /tmp 之类），而且需要磁盘上真实存在。
     */
    private fun isSymlinkComponent(rel: String, root: File, symlinks: Set<String>): Boolean {
        if (symlinks.contains(rel)) return true
        return isSymlinkOnDisk(File(root, rel))
    }

    /** `lstat` 语义：只看路径本身是不是符号链接，不跟随、不要求存在。 */
    private fun isSymlinkOnDisk(file: File): Boolean = try {
        Files.isSymbolicLink(file.toPath())
    } catch (e: Exception) {
        // 判断不了就按符号链接处理（安全失败）：宁可拒绝这一条，也不能写到 rootfs 外。
        true
    }

    /** 真机实现：bionic 的 `Os.symlink` 不经过 Java 的路径检查，且能建绝对链接。 */
    class DefaultOps : Ops {
        override fun mkdirs(dir: File): Boolean = dir.isDirectory || dir.mkdirs()

        override fun writeFile(file: File, input: InputStream): Long {
            // 双保险：extract 已经在条目级拒绝「覆盖符号链接」，这里落盘前再确认一次，
            // 防止调用方绕过或条目之间出现竞态时把内容写到链接指向的 rootfs 外。
            if (isSymlinkOnDisk(file)) {
                throw IOException("拒绝写入符号链接：${file.absolutePath}")
            }
            var total = 0L
            FileOutputStream(file).use { out ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    val n = input.read(buffer)
                    if (n < 0) break
                    out.write(buffer, 0, n)
                    total += n
                }
            }
            return total
        }

        override fun setExecutable(file: File) {
            if (file.setExecutable(true, false)) return
            try {
                // 0755：setExecutable 在少数文件系统上会静默失败，兜底走 chmod。
                Os.chmod(file.absolutePath, 493)
            } catch (e: ErrnoException) {
                throw IOException("无法设置可执行位：${file.absolutePath}（errno=${e.errno}）", e)
            }
        }

        override fun symlink(link: File, target: String) {
            try {
                if (link.exists() || java.nio.file.Files.isSymbolicLink(link.toPath())) {
                    link.delete()
                }
                Os.symlink(target, link.absolutePath)
            } catch (e: ErrnoException) {
                throw IOException("无法创建符号链接 ${link.absolutePath} -> $target（errno=${e.errno}）", e)
            }
        }

        override fun hardlink(link: File, target: File) {
            link.parentFile?.let { mkdirs(it) }
            try {
                if (link.exists()) link.delete()
                Os.link(target.absolutePath, link.absolutePath)
                return
            } catch (e: ErrnoException) {
                // 某些文件系统不支持硬链接（或目标被删）→ 退化为复制内容。
            } catch (e: Exception) {
                // 同上：任何创建失败都走复制兜底。
            }
            if (!target.isFile) {
                throw IOException("硬链接目标不存在：${target.absolutePath}")
            }
            if (isSymlinkOnDisk(link)) {
                throw IOException("拒绝写入符号链接：${link.absolutePath}")
            }
            try {
                target.inputStream().use { input ->
                    FileOutputStream(link).use { out -> input.copyTo(out, 64 * 1024) }
                }
                if (target.canExecute()) setExecutable(link)
            } catch (e: IOException) {
                throw IOException("无法创建硬链接 ${link.absolutePath} -> ${target.absolutePath}：${e.message}", e)
            }
        }
    }

    /** 把 [file] 的 tar.gz 解到 [destRoot]。 */
    fun extractTarGz(
        file: File,
        destRoot: File,
        ops: Ops = DefaultOps(),
        onProgress: (Long) -> Unit = {},
        isCancelled: () -> Boolean = { false },
    ) {
        file.inputStream().use { input ->
            extract(input, file.length(), destRoot, ops, onProgress, isCancelled)
        }
    }

    /**
     * 从 [gzip]（gzip 压缩的 tar 流）解到 [destRoot]。
     *
     * [compressedBytes] 只用于进度回调；[onProgress] 收到的是已读取的**压缩**字节数
     * （GZIPInputStream 会预读，所以是粗粒度进度，不会停在 0）。
     */
    fun extract(
        gzip: InputStream,
        compressedBytes: Long,
        destRoot: File,
        ops: Ops = DefaultOps(),
        onProgress: (Long) -> Unit = {},
        isCancelled: () -> Boolean = { false },
    ) {
        val counted = CountingInputStream(gzip)
        val input = GZIPInputStream(CancelCheckingInputStream(counted, isCancelled), 64 * 1024)
        val symlinks = HashSet<String>()

        fun report() {
            onProgress(counted.count)
        }

        try {
            if (!ops.mkdirs(destRoot)) {
                throw IOException("无法创建解包目录：${destRoot.absolutePath}")
            }
            val header = ByteArray(BLOCK)
            val root = destRoot
            var pendingLongName: String? = null
            var pendingLongLink: String? = null
            var pendingPax: Map<String, String> = emptyMap()
            var globalPax: Map<String, String> = emptyMap()

            while (true) {
                checkCancelled(isCancelled)
                val got = readHeader(input, header)
                if (got == 0) break
                if (got < BLOCK) throw IOException("tar 头不完整（只读到 $got 字节）")
                if (header.all { it.toInt() == 0 }) {
                    // 两个全零块表示归档结束（第二个可能不存在，读一次看 EOF 也无妨）。
                    report()
                    break
                }
                verifyChecksum(header)

                val type = header[156].toInt().toChar()
                val rawName = readCString(header, 0, 100)
                val prefix = readCString(header, 345, 155)
                val fullName = if (prefix.isNotEmpty() && type != 'L' && type != 'K') {
                    "$prefix/$rawName"
                } else {
                    rawName
                }
                val mode = parseNumber(header, 100, 8)
                val size = parseNumber(header, 124, 12)
                val linkName = readCString(header, 157, 100)
                if (size < 0) throw IOException("tar 条目大小非法：$size")

                when (type) {
                    'L' -> {
                        val data = readMeta(input, size, "GNU longname")
                        skipPadding(input, size)
                        pendingLongName = String(data, Charsets.UTF_8).substringBefore('\u0000')
                        report()
                        continue
                    }
                    'K' -> {
                        val data = readMeta(input, size, "GNU longlink")
                        skipPadding(input, size)
                        pendingLongLink = String(data, Charsets.UTF_8).substringBefore('\u0000')
                        report()
                        continue
                    }
                    'x' -> {
                        val data = readMeta(input, size, "PAX header")
                        skipPadding(input, size)
                        pendingPax = parsePax(String(data, Charsets.UTF_8))
                        report()
                        continue
                    }
                    'g' -> {
                        val data = readMeta(input, size, "PAX global header")
                        skipPadding(input, size)
                        globalPax = globalPax + parsePax(String(data, Charsets.UTF_8))
                        report()
                        continue
                    }
                }

                val nameSource = when {
                    pendingPax.containsKey("path") -> pendingPax["path"]
                    pendingLongName != null -> pendingLongName
                    globalPax.containsKey("path") -> globalPax["path"]
                    else -> fullName
                } ?: fullName
                val linkSource = when {
                    pendingPax.containsKey("linkpath") -> pendingPax["linkpath"]
                    pendingLongLink != null -> pendingLongLink
                    globalPax.containsKey("linkpath") -> globalPax["linkpath"]
                    else -> linkName
                } ?: linkName
                pendingLongName = null
                pendingLongLink = null
                pendingPax = emptyMap()

                // GNU tar 的 typeflag 也常用 '\u0000' 表示普通文件。
                val effectiveType = if (type == '\u0000') '0' else type

                if (effectiveType == '5') {
                    val rel = normalizeEntryPath(nameSource)
                    if (rel != null) {
                        ensureNoSymlinkComponents(rel, root, symlinks, includeSelf = true)
                        val dir = File(root, rel)
                        if (!ops.mkdirs(dir)) {
                            throw IOException("无法创建目录：${dir.absolutePath}")
                        }
                    }
                    skipEntryData(input, size)
                } else if (effectiveType == '0' || effectiveType == '7') {
                    val rel = normalizeEntryPath(nameSource)
                        ?: throw IOException("普通文件条目没有文件名")
                    ensureNoSymlinkComponents(rel, root, symlinks, includeSelf = true)
                    val file = File(root, rel)
                    val parent = file.parentFile
                    if (parent != null && parent != root && !ops.mkdirs(parent)) {
                        throw IOException("无法创建目录：${parent.absolutePath}")
                    }
                    val bounded = BoundedInputStream(input, size)
                    ops.writeFile(file, bounded)
                    bounded.drain()
                    if (mode and 0b001_001_001L != 0L) {
                        ops.setExecutable(file)
                    }
                    skipPadding(input, size)
                } else if (effectiveType == '2') {
                    val rel = normalizeEntryPath(nameSource)
                        ?: throw IOException("符号链接条目没有名字")
                    ensureNoSymlinkComponents(rel, root, symlinks, includeSelf = false)
                    if (linkSource.isEmpty()) throw IOException("符号链接没有目标：$rel")
                    if (linkSource.indexOf('\u0000') >= 0) throw IOException("符号链接目标含 NUL：$rel")
                    val link = File(root, rel)
                    val parent = link.parentFile
                    if (parent != null && parent != root && !ops.mkdirs(parent)) {
                        throw IOException("无法创建目录：${parent.absolutePath}")
                    }
                    ops.symlink(link, linkSource)
                    symlinks.add(rel)
                    skipEntryData(input, size)
                } else if (effectiveType == '1') {
                    val rel = normalizeEntryPath(nameSource)
                        ?: throw IOException("硬链接条目没有名字")
                    ensureNoSymlinkComponents(rel, root, symlinks, includeSelf = true)
                    val targetRel = normalizeEntryPath(linkSource)
                        ?: throw IOException("硬链接条目没有目标：$rel")
                    ensureNoSymlinkComponents(targetRel, root, symlinks, includeSelf = true)
                    val link = File(root, rel)
                    val parent = link.parentFile
                    if (parent != null && parent != root && !ops.mkdirs(parent)) {
                        throw IOException("无法创建目录：${parent.absolutePath}")
                    }
                    ops.hardlink(link, File(root, targetRel))
                    skipEntryData(input, size)
                } else {
                    // 设备节点 / FIFO 等：rootfs 用不到，跳过数据即可。
                    skipEntryData(input, size)
                }
                report()
            }
            if (compressedBytes > 0) {
                // 读到 tar 结束不一定读完 gzip trailer；只回调到不超过总量。
                onProgress(minOf(counted.count, compressedBytes))
            }
        } finally {
            runCatching { input.close() }
        }
    }

    /**
     * 归档内路径 → 相对目标根的路径；越界（绝对路径 / `..` / 空）抛 [IOException]，
     * 根目录本身（`.` / `./`）返回 null。
     */
    internal fun normalizeEntryPath(raw: String): String? {
        if (raw.indexOf('\u0000') >= 0) throw IOException("路径含 NUL：$raw")
        if (raw.startsWith("/")) throw IOException("拒绝绝对路径：$raw")
        val parts = ArrayList<String>()
        for (segment in raw.split('/')) {
            if (segment.isEmpty() || segment == ".") continue
            if (segment == "..") throw IOException("拒绝 .. 越界路径：$raw")
            parts.add(segment)
        }
        if (parts.isEmpty()) return null
        return parts.joinToString("/")
    }

    /**
     * 拒绝路径上任何已存在的符号链接组件。
     *
     * * 每一级**父路径**都不能是符号链接：否则条目会被写进链接指向的目录（rootfs 外）。
     * * [includeSelf] 为 true 时**最后一级**也不能是符号链接：`symlink a -> /tmp/outside`
     *   之后再出现同名普通文件 / 硬链接 / 目录条目，`FileOutputStream(root/a)` 或
     *   `Os.link` 失败后的复制兜底会跟随链接写到 rootfs 之外。
     * * 建符号链接条目自身时 [includeSelf] 为 false：`bin -> usr/bin` 这种合法链接
     *   必须允许创建；后续 `usr/bin/...` 条目与它无关，不会被这条规则影响。
     *
     * 安全失败：查不清就抛 [IOException]，不静默跳过。
     */
    private fun ensureNoSymlinkComponents(
        rel: String,
        root: File,
        symlinks: Set<String>,
        includeSelf: Boolean,
    ) {
        var at = rel.indexOf('/')
        while (at >= 0) {
            val prefix = rel.substring(0, at)
            if (isSymlinkComponent(prefix, root, symlinks)) {
                throw IOException("拒绝穿过符号链接的条目：$rel（经过 $prefix）")
            }
            at = rel.indexOf('/', at + 1)
        }
        if (!includeSelf) return
        if (isSymlinkComponent(rel, root, symlinks)) {
            throw IOException("拒绝覆盖符号链接的条目：$rel")
        }
    }

    private fun checkCancelled(isCancelled: () -> Boolean) {
        if (isCancelled()) throw java.io.InterruptedIOException("已取消")
    }

    /** 读一块头；EOF 返回 0，半截返回实际字节数。 */
    private fun readHeader(input: InputStream, buffer: ByteArray): Int {
        var offset = 0
        while (offset < buffer.size) {
            val n = input.read(buffer, offset, buffer.size - offset)
            if (n < 0) break
            offset += n
        }
        return offset
    }

    private fun readCString(buffer: ByteArray, offset: Int, length: Int): String {
        var end = offset
        val limit = offset + length
        while (end < limit && buffer[end].toInt() != 0) end++
        return String(buffer, offset, end - offset, Charsets.UTF_8)
    }

    private fun parseNumber(buffer: ByteArray, offset: Int, length: Int): Long {
        val first = buffer[offset].toInt() and 0xFF
        if (first and 0x80 != 0) {
            // GNU base-256（大文件 size 用）：最高位是标志，其余是补码大端。
            var value = 0L
            for (i in 1 until length) {
                value = (value shl 8) or (buffer[offset + i].toLong() and 0xFF)
            }
            return value
        }
        var i = offset
        val end = offset + length
        while (i < end) {
            val b = buffer[i].toInt() and 0xFF
            if (b == 0 || b == ' '.code) {
                i++
                continue
            }
            break
        }
        var value = 0L
        var digits = 0
        while (i < end) {
            val b = buffer[i].toInt() and 0xFF
            if (b < '0'.code || b > '7'.code) break
            value = value * 8 + (b - '0'.code)
            digits++
            i++
        }
        return if (digits == 0) 0L else value
    }

    private fun verifyChecksum(header: ByteArray) {
        val expected = parseNumber(header, 148, 8)
        var unsigned = 0L
        var signed = 0L
        for (i in header.indices) {
            val b = if (i in 148 until 156) ' '.code.toByte() else header[i]
            unsigned += (b.toInt() and 0xFF).toLong()
            signed += b.toLong()
        }
        if (expected != unsigned && expected != signed) {
            throw IOException("tar 头校验和不符（记录 $expected，算出 $unsigned）")
        }
    }

    private fun readMeta(input: InputStream, size: Long, what: String): ByteArray {
        if (size > MAX_META_BYTES) throw IOException("$what 过大：$size 字节")
        val data = ByteArray(size.toInt())
        readExact(input, data)
        return data
    }

    private fun readExact(input: InputStream, data: ByteArray) {
        var offset = 0
        while (offset < data.size) {
            val n = input.read(data, offset, data.size - offset)
            if (n < 0) throw IOException("tar 数据被截断（期望 ${data.size} 字节，读到 $offset）")
            offset += n
        }
    }

    private fun skipExact(input: InputStream, count: Long) {
        var remaining = count
        val scratch = ByteArray(8 * 1024)
        while (remaining > 0) {
            val want = minOf(remaining, scratch.size.toLong()).toInt()
            val n = input.read(scratch, 0, want)
            if (n < 0) throw IOException("tar 数据被截断（还差 $remaining 字节）")
            remaining -= n
        }
    }

    private fun paddingFor(size: Long): Long {
        val rem = (size % BLOCK).toInt()
        return if (rem == 0) 0L else (BLOCK - rem).toLong()
    }

    private fun skipEntryData(input: InputStream, size: Long) {
        skipExact(input, size + paddingFor(size))
    }

    private fun skipPadding(input: InputStream, size: Long) {
        skipExact(input, paddingFor(size))
    }

    /** PAX 记录：`<长度> <key>=<value>\n`，长度包含记录自身。 */
    internal fun parsePax(text: String): Map<String, String> {
        val out = LinkedHashMap<String, String>()
        var at = 0
        val len = text.length
        while (at < len) {
            val space = text.indexOf(' ', at)
            if (space <= at) break
            val recordLen = text.substring(at, space).trim().toIntOrNull() ?: break
            if (recordLen <= 0) break
            val end = (at + recordLen).coerceAtMost(len)
            val body = text.substring(space + 1, end).trimEnd('\n')
            val eq = body.indexOf('=')
            if (eq > 0) {
                out[body.substring(0, eq)] = body.substring(eq + 1)
            }
            at = at + recordLen
        }
        return out
    }

    private class CountingInputStream(private val delegate: InputStream) : InputStream() {
        var count: Long = 0L
            private set

        override fun read(): Int {
            val b = delegate.read()
            if (b >= 0) count++
            return b
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            val n = delegate.read(b, off, len)
            if (n > 0) count += n
            return n
        }

        override fun close() = delegate.close()
    }

    private class CancelCheckingInputStream(
        private val delegate: InputStream,
        private val isCancelled: () -> Boolean,
    ) : InputStream() {
        override fun read(): Int {
            if (isCancelled()) throw java.io.InterruptedIOException("已取消")
            return delegate.read()
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (isCancelled()) throw java.io.InterruptedIOException("已取消")
            return delegate.read(b, off, len)
        }

        override fun close() = delegate.close()
    }

    private class BoundedInputStream(
        private val delegate: InputStream,
        private var remaining: Long,
    ) : InputStream() {
        override fun read(): Int {
            if (remaining <= 0) return -1
            val b = delegate.read()
            if (b >= 0) remaining--
            return b
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (remaining <= 0) return -1
            val want = minOf(remaining, len.toLong()).toInt()
            val n = delegate.read(b, off, want)
            if (n > 0) remaining -= n
            return n
        }

        fun drain() {
            val scratch = ByteArray(8 * 1024)
            while (remaining > 0) {
                val n = delegate.read(scratch, 0, minOf(remaining, scratch.size.toLong()).toInt())
                if (n < 0) break
                remaining -= n
            }
        }
    }
}
