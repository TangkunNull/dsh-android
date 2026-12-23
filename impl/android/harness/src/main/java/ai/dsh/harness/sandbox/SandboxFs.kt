// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

package ai.dsh.harness.sandbox

import android.content.Context
import java.io.File
import java.io.IOException
import java.nio.file.AccessDeniedException
import java.nio.file.DirectoryIteratorException
import java.nio.file.FileVisitResult
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.NoSuchFileException
import java.nio.file.NotDirectoryException
import java.nio.file.Path
import java.nio.file.SimpleFileVisitor
import java.nio.file.attribute.BasicFileAttributes
import java.util.Base64
import java.util.Locale

/**
 * 沙箱文件系统服务：三个根的只读浏览 + 预览 + 基础修改。
 *
 * 给「沙箱文件」管理器和聊天工作台「文件」页共用。所有对外方法都返回普通 Map
 * （`{ok:true,...}` / `{ok:false,error:"中文可读原因"}`），**从不**抛
 * `PlatformException`。
 *
 * ## 三个根
 *
 * * `workspace` → `filesDir/workspace`
 * * `sandbox`   → `filesDir/sandbox/rootfs`（虚拟 chroot 解析，见 [SandboxFsPaths]）
 * * `storage`   → `/storage/emulated/0`
 *
 * ## 写操作的安全约束
 *
 * 全部走同一套解析：父目录解析后必须仍在根内；删除/改名时**最后一段不跟随
 * 符号链接**（rootfs 的 `/bin` 只删链接本身，绝不删到 `/usr/bin`；递归删除也不
 * 跟随目录内的符号链接）。
 */
object SandboxFs {
    const val ROOT_WORKSPACE = "workspace"
    const val ROOT_SANDBOX = "sandbox"
    const val ROOT_STORAGE = "storage"

    const val STORAGE_ROOT_PATH = "/storage/emulated/0"

    const val MAX_ENTRIES = 2000
    const val MAX_TEXT_BYTES = 1L * 1024 * 1024
    const val MAX_IMAGE_BYTES = 8L * 1024 * 1024
    private const val TEXT_SNIFF_BYTES = 8192

    private const val UNSUPPORTED_REASON = "没有可以打开此文件的查看器。"

    private val IMAGE_MIME = mapOf(
        "png" to "image/png",
        "jpg" to "image/jpeg",
        "jpeg" to "image/jpeg",
        "gif" to "image/gif",
        "webp" to "image/webp",
        "bmp" to "image/bmp",
    )

    internal enum class RootKind(val id: String) {
        WORKSPACE(ROOT_WORKSPACE),
        SANDBOX(ROOT_SANDBOX),
        STORAGE(ROOT_STORAGE),
    }

    // ── 对外入口（MainActivity 调）────────────────────────────────────────

    fun list(context: Context, rootId: String, path: String): Map<String, Any> =
        dispatch(context, rootId) { kind, root -> listIn(kind, root.toPath(), path) }

    fun read(context: Context, rootId: String, path: String): Map<String, Any> =
        dispatch(context, rootId) { kind, root -> readIn(kind, root.toPath(), path) }

    fun stat(context: Context, rootId: String, path: String): Map<String, Any> =
        dispatch(context, rootId) { kind, root -> statIn(kind, root.toPath(), path) }

    fun mkdir(context: Context, rootId: String, parentPath: String, name: String): Map<String, Any> =
        dispatch(context, rootId) { kind, root -> mkdirIn(kind, root.toPath(), parentPath, name) }

    fun rename(context: Context, rootId: String, path: String, newName: String): Map<String, Any> =
        dispatch(context, rootId) { kind, root -> renameIn(kind, root.toPath(), path, newName) }

    fun delete(context: Context, rootId: String, path: String): Map<String, Any> =
        dispatch(context, rootId) { kind, root -> deleteIn(kind, root.toPath(), path) }

    // ── 根解析 ────────────────────────────────────────────────────────────

    internal fun rootKind(rootId: String): RootKind? = when (rootId) {
        ROOT_WORKSPACE -> RootKind.WORKSPACE
        ROOT_SANDBOX -> RootKind.SANDBOX
        ROOT_STORAGE -> RootKind.STORAGE
        else -> null
    }

    private fun rootDir(context: Context, kind: RootKind): File = when (kind) {
        RootKind.WORKSPACE -> File(context.filesDir, "workspace")
        RootKind.SANDBOX -> File(File(context.filesDir, "sandbox"), "rootfs")
        RootKind.STORAGE -> File(STORAGE_ROOT_PATH)
    }

    private fun missingRootMessage(kind: RootKind): String = when (kind) {
        RootKind.WORKSPACE -> "工作区目录不存在（运行时可能尚未启动）"
        RootKind.SANDBOX -> "沙箱尚未安装（缺少 rootfs 目录）"
        RootKind.STORAGE -> "手机存储不可用（未授予文件访问权限或存储未挂载）"
    }

    private inline fun dispatch(
        context: Context,
        rootId: String,
        block: (RootKind, File) -> Map<String, Any>,
    ): Map<String, Any> {
        val kind = rootKind(rootId)
            ?: return fail("未知的根目录：$rootId")
        val app = context.applicationContext ?: context
        val root = rootDir(app, kind)
        if (!root.isDirectory) return fail(missingRootMessage(kind))
        return try {
            block(kind, root)
        } catch (e: Throwable) {
            failure(kind, e)
        }
    }

    private fun fail(message: String): Map<String, Any> =
        linkedMapOf("ok" to false, "error" to message)

    private fun failure(kind: RootKind, e: Throwable): Map<String, Any> {
        val message = when (e) {
            is FsFailure -> e.message ?: "操作失败"
            is AccessDeniedException -> if (kind == RootKind.STORAGE) {
                "没有权限访问手机存储（请在系统设置中授予所有文件访问权限）"
            } else {
                "没有权限访问该路径"
            }
            is NoSuchFileException -> "路径不存在"
            is NotDirectoryException -> "这不是一个目录"
            is DirectoryIteratorException -> "读取目录失败：${reason(e.cause ?: e)}"
            is IOException -> "操作失败：${reason(e)}"
            is SecurityException -> if (kind == RootKind.STORAGE) {
                "没有权限访问手机存储（请在系统设置中授予所有文件访问权限）"
            } else {
                "没有权限访问该路径"
            }
            else -> "操作失败：${reason(e)}"
        }
        return fail(message)
    }

    private fun reason(e: Throwable): String =
        e.message?.takeIf { it.isNotBlank() } ?: e.javaClass.simpleName

    private fun nameOf(normalized: String): String =
        if (normalized == "/") "/" else normalized.substringAfterLast('/')

    // ── list ──────────────────────────────────────────────────────────────

    internal fun listIn(kind: RootKind, rootDir: Path, rawPath: String): Map<String, Any> {
        return try {
            val norm = SandboxFsPaths.normalizeVirtual(rawPath)
            val resolvedDir: Path
            val rootAbs = rootDir.toAbsolutePath().normalize()
            if (kind == RootKind.SANDBOX) {
                val resolution = SandboxFsPaths.resolveRootfs(rootAbs, norm)
                if (!resolution.exists) throw FsFailure("路径不存在：$norm")
                if (!Files.isDirectory(resolution.hostPath)) throw FsFailure("这不是一个目录：$norm")
                resolvedDir = resolution.hostPath
            } else {
                val resolved = SandboxFsPaths.resolveInRoot(rootAbs, norm)
                if (!Files.exists(resolved)) throw FsFailure("路径不存在：$norm")
                if (!Files.isDirectory(resolved)) throw FsFailure("这不是一个目录：$norm")
                resolvedDir = resolved
            }

            val rootCanonical = if (kind == RootKind.SANDBOX) rootAbs else rootAbs.toFile().canonicalFile.toPath()
            val collected = ArrayList<Map<String, Any>>()
            var total = 0
            try {
                Files.newDirectoryStream(resolvedDir).use { stream ->
                    for (child in stream) {
                        total++
                        val name = child.fileName.toString()
                        val childVirtual = SandboxFsPaths.childPath(norm, name)
                        collected.add(describeEntry(kind, rootAbs, rootCanonical, child, name, childVirtual))
                    }
                }
            } catch (e: AccessDeniedException) {
                throw e
            } catch (e: DirectoryIteratorException) {
                throw FsFailure("读取目录失败：${reason(e.cause ?: e)}")
            } catch (e: IOException) {
                throw FsFailure("无法读取目录：$norm（${reason(e)}）")
            }

            collected.sortWith(ENTRY_COMPARATOR)
            val truncated = collected.size > MAX_ENTRIES
            val entries = if (truncated) ArrayList(collected.subList(0, MAX_ENTRIES)) else collected
            linkedMapOf(
                "ok" to true,
                "path" to norm,
                "entries" to entries,
                "truncated" to truncated,
            )
        } catch (e: Throwable) {
            failure(kind, e)
        }
    }

    private val ENTRY_COMPARATOR = Comparator<Map<String, Any>> { a, b ->
        val aDir = a["type"] == "dir"
        val bDir = b["type"] == "dir"
        if (aDir != bDir) return@Comparator if (aDir) -1 else 1
        val aName = (a["name"] as? String) ?: ""
        val bName = (b["name"] as? String) ?: ""
        val ci = aName.lowercase(Locale.ROOT).compareTo(bName.lowercase(Locale.ROOT))
        if (ci != 0) ci else aName.compareTo(bName)
    }

    private fun describeEntry(
        kind: RootKind,
        rootAbs: Path,
        rootCanonical: Path,
        child: Path,
        name: String,
        childVirtual: String,
    ): Map<String, Any> {
        val attrs = Files.readAttributes(child, BasicFileAttributes::class.java, LinkOption.NOFOLLOW_LINKS)
        val isSymlink = attrs.isSymbolicLink
        var type = when {
            isSymlink -> "symlink"
            attrs.isDirectory -> "dir"
            attrs.isRegularFile -> "file"
            else -> "other"
        }
        if (isSymlink) {
            type = resolveSymlinkEntryType(kind, rootAbs, rootCanonical, child, childVirtual)
        }
        val entry = linkedMapOf<String, Any>(
            "name" to name,
            "path" to childVirtual,
            "type" to type,
            "size" to attrs.size(),
            "mtimeMs" to attrs.lastModifiedTime().toMillis(),
        )
        if (isSymlink) entry["symlink"] = true
        return entry
    }

    /**
     * 符号链接条目的展示类型：能解析到根内且目标存在 → 目标类型（dir/file/other）
     * 并标 symlink；悬空、循环或逃出根 → 保持 `symlink`。**只读链接，不递归**。
     */
    private fun resolveSymlinkEntryType(
        kind: RootKind,
        rootAbs: Path,
        rootCanonical: Path,
        child: Path,
        childVirtual: String,
    ): String {
        return if (kind == RootKind.SANDBOX) {
            try {
                val resolution = SandboxFsPaths.resolveRootfs(rootAbs, childVirtual)
                if (!resolution.exists) {
                    "symlink"
                } else {
                    when {
                        Files.isDirectory(resolution.hostPath) -> "dir"
                        Files.isRegularFile(resolution.hostPath) -> "file"
                        else -> "other"
                    }
                }
            } catch (e: Throwable) {
                "symlink"
            }
        } else {
            try {
                val target = child.toFile().canonicalFile.toPath()
                if (SandboxFsPaths.isInside(rootCanonical, target) && Files.exists(target)) {
                    when {
                        Files.isDirectory(target) -> "dir"
                        Files.isRegularFile(target) -> "file"
                        else -> "other"
                    }
                } else {
                    "symlink"
                }
            } catch (e: Throwable) {
                "symlink"
            }
        }
    }

    // ── read ──────────────────────────────────────────────────────────────

    internal fun readIn(kind: RootKind, rootDir: Path, rawPath: String): Map<String, Any> {
        return try {
            val norm = SandboxFsPaths.normalizeVirtual(rawPath)
            val host = resolveExisting(kind, rootDir, norm)
            if (Files.isDirectory(host)) throw FsFailure("这是一个目录，不是文件")
            val name = nameOf(norm)
            val attrs = Files.readAttributes(host, BasicFileAttributes::class.java)
            val size = attrs.size()
            val mtime = attrs.lastModifiedTime().toMillis()

            if (!attrs.isRegularFile) {
                return unsupported(name, size)
            }

            val ext = name.substringAfterLast('.', "").lowercase(Locale.ROOT)
            val mime = IMAGE_MIME[ext]
            if (mime != null) {
                if (size > MAX_IMAGE_BYTES) return unsupported(name, size)
                val data = Files.readAllBytes(host)
                return linkedMapOf(
                    "ok" to true,
                    "kind" to "image",
                    "base64" to Base64.getEncoder().encodeToString(data),
                    "mime" to mime,
                    "bytes" to data.size.toLong(),
                    "name" to name,
                )
            }

            val limit = minOf(size, MAX_TEXT_BYTES).toInt()
            val buffer = ByteArray(limit)
            var read = 0
            Files.newInputStream(host).use { input ->
                while (read < limit) {
                    val n = input.read(buffer, read, limit - read)
                    if (n < 0) break
                    read += n
                }
            }
            val data = if (read == limit) buffer else buffer.copyOf(read)
            val sniff = minOf(data.size, TEXT_SNIFF_BYTES)
            for (i in 0 until sniff) {
                if (data[i].toInt() == 0) return unsupported(name, size)
            }
            val text = String(data, Charsets.UTF_8)
            linkedMapOf(
                "ok" to true,
                "kind" to "text",
                "text" to text,
                "bytes" to size,
                "truncated" to (size > MAX_TEXT_BYTES),
                "name" to name,
                "mtimeMs" to mtime,
                "size" to size,
            )
        } catch (e: Throwable) {
            failure(kind, e)
        }
    }

    private fun unsupported(name: String, size: Long): Map<String, Any> = linkedMapOf(
        "ok" to true,
        "kind" to "unsupported",
        "bytes" to size,
        "name" to name,
        "reason" to UNSUPPORTED_REASON,
    )

    /** 解析一个已存在路径（rootfs 虚拟解析 / 真实根安全解析），不存在抛 [FsFailure]。 */
    private fun resolveExisting(kind: RootKind, rootDir: Path, normalized: String): Path {
        val rootAbs = rootDir.toAbsolutePath().normalize()
        if (kind == RootKind.SANDBOX) {
            val resolution = SandboxFsPaths.resolveRootfs(rootAbs, normalized)
            if (!resolution.exists) throw FsFailure("文件不存在：$normalized")
            return resolution.hostPath
        }
        val resolved = SandboxFsPaths.resolveInRoot(rootAbs, normalized)
        if (!Files.exists(resolved)) throw FsFailure("文件不存在：$normalized")
        return resolved
    }

    // ── stat ──────────────────────────────────────────────────────────────

    internal fun statIn(kind: RootKind, rootDir: Path, rawPath: String): Map<String, Any> {
        return try {
            val norm = SandboxFsPaths.normalizeVirtual(rawPath)
            val rootAbs = rootDir.toAbsolutePath().normalize()
            if (norm == "/") {
                val attrs = Files.readAttributes(rootAbs, BasicFileAttributes::class.java)
                return linkedMapOf(
                    "ok" to true,
                    "name" to "/",
                    "path" to "/",
                    "type" to "dir",
                    "size" to attrs.size(),
                    "mtimeMs" to attrs.lastModifiedTime().toMillis(),
                    "symlink" to false,
                )
            }

            val (parentNorm, name) = SandboxFsPaths.splitParent(norm)
            val parentDir = resolveDir(
                kind,
                rootAbs,
                parentNorm,
                missingMessage = "路径不存在：$norm",
                notDirMessage = "路径不存在：$norm",
            )
            val hostEntry = parentDir.resolve(name).normalize()
            if (!SandboxFsPaths.isInside(rootAbs, hostEntry)) throw FsFailure("该路径超出允许范围")
            if (!Files.exists(hostEntry, LinkOption.NOFOLLOW_LINKS)) {
                throw FsFailure("路径不存在：$norm")
            }

            val isSymlink = Files.isSymbolicLink(hostEntry)
            val linkTarget = if (isSymlink) readLinkOrNull(hostEntry) else null
            val resolvedHost: Path? = if (kind == RootKind.SANDBOX) {
                try {
                    val resolution = SandboxFsPaths.resolveRootfs(rootAbs, norm)
                    if (resolution.exists) resolution.hostPath else null
                } catch (e: FsFailure) {
                    null
                }
            } else {
                // 符号链接逃出根时 resolveInRoot 直接抛「该路径超出允许范围」。
                val resolved = SandboxFsPaths.resolveInRoot(rootAbs, norm)
                if (Files.exists(resolved)) resolved else null
            }

            val target = resolvedHost
            val attrs = if (target != null) {
                Files.readAttributes(target, BasicFileAttributes::class.java)
            } else {
                Files.readAttributes(hostEntry, BasicFileAttributes::class.java, LinkOption.NOFOLLOW_LINKS)
            }
            val type = when {
                target == null -> "symlink"
                attrs.isDirectory -> "dir"
                attrs.isRegularFile -> "file"
                else -> "other"
            }
            val result = linkedMapOf<String, Any>(
                "ok" to true,
                "name" to name,
                "path" to norm,
                "type" to type,
                "size" to attrs.size(),
                "mtimeMs" to attrs.lastModifiedTime().toMillis(),
                "symlink" to isSymlink,
            )
            if (linkTarget != null) result["linkTarget"] = linkTarget
            result
        } catch (e: Throwable) {
            failure(kind, e)
        }
    }

    private fun readLinkOrNull(path: Path): String? = try {
        Files.readSymbolicLink(path).toString()
    } catch (e: Throwable) {
        null
    }

    // ── mkdir ─────────────────────────────────────────────────────────────

    internal fun mkdirIn(
        kind: RootKind,
        rootDir: Path,
        parentPath: String,
        rawName: String,
    ): Map<String, Any> {
        return try {
            val parentNorm = SandboxFsPaths.normalizeVirtual(parentPath)
            val name = SandboxFsPaths.validateName(rawName)
            val rootAbs = rootDir.toAbsolutePath().normalize()
            val parentDir = resolveDir(
                kind,
                rootAbs,
                parentNorm,
                missingMessage = "父目录不存在：$parentNorm",
                notDirMessage = "父路径不是目录：$parentNorm",
            )
            val childHost = parentDir.resolve(name).normalize()
            if (!SandboxFsPaths.isInside(rootAbs, childHost)) throw FsFailure("该路径超出允许范围")
            if (Files.exists(childHost, LinkOption.NOFOLLOW_LINKS)) {
                throw FsFailure("同名文件或目录已存在：$name")
            }
            Files.createDirectory(childHost)
            val childVirtual = SandboxFsPaths.childPath(parentNorm, name)
            linkedMapOf(
                "ok" to true,
                "path" to childVirtual,
                "name" to name,
            )
        } catch (e: Throwable) {
            failure(kind, e)
        }
    }

    // ── rename ────────────────────────────────────────────────────────────

    internal fun renameIn(
        kind: RootKind,
        rootDir: Path,
        rawPath: String,
        rawNewName: String,
    ): Map<String, Any> {
        return try {
            val norm = SandboxFsPaths.normalizeVirtual(rawPath)
            if (norm == "/") throw FsFailure("不能重命名根目录")
            val newName = SandboxFsPaths.validateName(rawNewName)
            val (parentNorm, oldName) = SandboxFsPaths.splitParent(norm)
            if (newName == oldName) {
                return linkedMapOf("ok" to true, "path" to norm, "oldPath" to norm)
            }
            val rootAbs = rootDir.toAbsolutePath().normalize()
            val parentDir = resolveDir(
                kind,
                rootAbs,
                parentNorm,
                missingMessage = "目录不存在：$parentNorm",
                notDirMessage = "路径不存在：$norm",
            )
            val source = parentDir.resolve(oldName).normalize()
            if (!SandboxFsPaths.isInside(rootAbs, source)) throw FsFailure("该路径超出允许范围")
            if (!Files.exists(source, LinkOption.NOFOLLOW_LINKS)) {
                throw FsFailure("路径不存在：$norm")
            }
            val dest = parentDir.resolve(newName).normalize()
            if (!SandboxFsPaths.isInside(rootAbs, dest)) throw FsFailure("该路径超出允许范围")
            if (Files.exists(dest, LinkOption.NOFOLLOW_LINKS)) {
                throw FsFailure("目标名称已存在：$newName")
            }
            Files.move(source, dest)
            val newVirtual = SandboxFsPaths.childPath(parentNorm, newName)
            linkedMapOf(
                "ok" to true,
                "path" to newVirtual,
                "oldPath" to norm,
            )
        } catch (e: Throwable) {
            failure(kind, e)
        }
    }

    // ── delete ────────────────────────────────────────────────────────────

    internal fun deleteIn(kind: RootKind, rootDir: Path, rawPath: String): Map<String, Any> {
        return try {
            val norm = SandboxFsPaths.normalizeVirtual(rawPath)
            if (norm == "/") throw FsFailure("不能删除根目录")
            val (parentNorm, name) = SandboxFsPaths.splitParent(norm)
            val rootAbs = rootDir.toAbsolutePath().normalize()
            val parentDir = resolveDir(
                kind,
                rootAbs,
                parentNorm,
                missingMessage = "路径不存在：$norm",
                notDirMessage = "路径不存在：$norm",
            )
            val target = parentDir.resolve(name).normalize()
            if (!SandboxFsPaths.isInside(rootAbs, target)) throw FsFailure("该路径超出允许范围")
            // 最后一段用 lstat：符号链接只删链接本身，绝不跟随到目标。
            if (!Files.exists(target, LinkOption.NOFOLLOW_LINKS)) {
                throw FsFailure("路径不存在：$norm")
            }
            deleteTreeNoFollow(target)
            linkedMapOf("ok" to true, "path" to norm)
        } catch (e: Throwable) {
            failure(kind, e)
        }
    }

    /** 递归删除，绝不跟随符号链接（最后一段与目录内链接都只删链接本身）。 */
    private fun deleteTreeNoFollow(target: Path) {
        if (Files.isSymbolicLink(target) || !Files.isDirectory(target, LinkOption.NOFOLLOW_LINKS)) {
            Files.deleteIfExists(target)
            return
        }
        Files.walkFileTree(
            target,
            object : SimpleFileVisitor<Path>() {
                override fun visitFile(file: Path, attrs: BasicFileAttributes): FileVisitResult {
                    Files.deleteIfExists(file)
                    return FileVisitResult.CONTINUE
                }

                override fun postVisitDirectory(dir: Path, exc: IOException?): FileVisitResult {
                    if (exc != null) throw exc
                    Files.deleteIfExists(dir)
                    return FileVisitResult.CONTINUE
                }

                override fun visitFileFailed(file: Path, exc: IOException): FileVisitResult {
                    throw exc
                }
            },
        )
    }

    // ── 公共：父目录解析 ──────────────────────────────────────────────────

    private fun resolveDir(
        kind: RootKind,
        rootAbs: Path,
        normalized: String,
        missingMessage: String,
        notDirMessage: String,
    ): Path {
        return if (kind == RootKind.SANDBOX) {
            val resolution = SandboxFsPaths.resolveRootfs(rootAbs, normalized)
            if (!resolution.exists) throw FsFailure(missingMessage)
            if (!Files.isDirectory(resolution.hostPath)) throw FsFailure(notDirMessage)
            resolution.hostPath
        } else {
            val resolved = SandboxFsPaths.resolveInRoot(rootAbs, normalized)
            if (!Files.exists(resolved)) throw FsFailure(missingMessage)
            if (!Files.isDirectory(resolved)) throw FsFailure(notDirMessage)
            resolved
        }
    }
}
