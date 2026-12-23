// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

package ai.dsh.harness.sandbox

import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.NoSuchFileException
import java.nio.file.Path
import java.nio.file.attribute.BasicFileAttributes

/** 文件系统操作的可读失败原因（中文，直接进 `{ok:false,error}`）。 */
internal class FsFailure(message: String) : Exception(message)

/**
 * 沙箱文件浏览的路径安全解析（纯 JVM，可单测）。
 *
 * ## 两套解析规则
 *
 * * **真实根**（workspace / storage）：把虚拟路径拼到根上后取 canonical 路径，
 *   解析符号链接后必须仍在根内，否则「该路径超出允许范围」。
 * * **rootfs（虚拟 chroot）**：rootfs 里的 `bin -> usr/bin`、`etc/alternatives/awk
 *   -> /usr/bin/mawk` 在盘上是**绝对/相对链接，但语义相对 rootfs**。逐段解析：
 *   绝对目标重新从 rootfs 根解析，相对目标相对链接父目录解析，最多 40 次防环。
 *   全程永远映射在 rootfs 内，绝不触碰宿主真实 `/usr`、`/bin`。
 *
 * ## 虚拟路径
 *
 * 必须以 `/` 开头；拒绝 NUL、拒绝任何 `..` 段；`.` 与重复 `/` 归一化掉。
 */
internal object SandboxFsPaths {
    const val MAX_SYMLINK_HOPS = 40

    /** 归一化虚拟路径；非法输入抛 [FsFailure]。 */
    fun normalizeVirtual(path: String): String {
        if (path.indexOf('\u0000') >= 0) throw FsFailure("路径包含非法字符")
        if (!path.startsWith("/")) throw FsFailure("路径必须以 / 开头")
        val segments = ArrayList<String>()
        for (part in path.split('/')) {
            if (part.isEmpty() || part == ".") continue
            if (part == "..") throw FsFailure("路径不允许包含 ..")
            segments.add(part)
        }
        return if (segments.isEmpty()) "/" else "/" + segments.joinToString("/")
    }

    /** 拆出父虚拟路径与最后一段名字；根路径不允许（抛 [FsFailure]）。 */
    fun splitParent(normalized: String): Pair<String, String> {
        if (normalized == "/") throw FsFailure("不能操作根目录")
        val index = normalized.lastIndexOf('/')
        val parent = if (index <= 0) "/" else normalized.substring(0, index)
        val name = normalized.substring(index + 1)
        if (name.isEmpty()) throw FsFailure("路径无效")
        return parent to name
    }

    /** 拼接子虚拟路径（父已归一化，name 不含 `/`）。 */
    fun childPath(parentNormalized: String, name: String): String =
        if (parentNormalized == "/") "/$name" else "$parentNormalized/$name"

    /** 校验新建/改名的单段名字。 */
    fun validateName(name: String): String {
        if (name.isEmpty()) throw FsFailure("名称不能为空")
        if (name == "." || name == "..") throw FsFailure("名称不能是 . 或 ..")
        if (name.indexOf('/') >= 0 || name.indexOf('\u0000') >= 0) {
            throw FsFailure("名称不能包含 / 或非法字符")
        }
        if (name.length > 255) throw FsFailure("名称过长")
        return name
    }

    /** `candidate` 是否等于 `root` 或位于其下（按归一化绝对路径的路径段）。 */
    fun isInside(root: Path, candidate: Path): Boolean {
        val r = root.toAbsolutePath().normalize()
        val c = candidate.toAbsolutePath().normalize()
        return c == r || c.startsWith(r)
    }

    /**
     * 真实根解析：canonical 化后必须仍在根内。根不存在/解析异常抛 [FsFailure]。
     */
    fun resolveInRoot(rootDir: Path, normalized: String): Path {
        val root = rootDir.toFile()
        if (!root.isDirectory) throw FsFailure("根目录不存在：${root.absolutePath}")
        val rootCanonical = try {
            root.canonicalFile
        } catch (e: IOException) {
            throw FsFailure("无法解析根目录：${reason(e)}")
        }
        val relative = if (normalized == "/") "" else normalized.trimStart('/')
        val candidate = if (relative.isEmpty()) rootCanonical else File(rootCanonical, relative)
        val canonical = try {
            candidate.canonicalFile
        } catch (e: IOException) {
            throw FsFailure("路径解析失败（可能存在符号链接循环）：$normalized")
        }
        if (!isInside(rootCanonical.toPath(), canonical.toPath())) {
            throw FsFailure("该路径超出允许范围")
        }
        return canonical.toPath()
    }

    /** rootfs 虚拟解析结果：[hostPath] 永远位于 rootfs 内。 */
    data class RootfsResolution(
        val hostPath: Path,
        val exists: Boolean,
        val virtualPath: String,
    )

    /**
     * rootfs 虚拟 chroot 解析。全程只把 rootfs 当根：绝对符号链接目标从 rootfs
     * 根重新解析，相对目标相对链接父目录解析，最多 [MAX_SYMLINK_HOPS] 次。
     */
    fun resolveRootfs(rootDir: Path, normalized: String): RootfsResolution {
        val rootAbs = rootDir.toAbsolutePath().normalize()
        if (!Files.isDirectory(rootAbs)) throw FsFailure("沙箱 rootfs 不存在")

        val pending = ArrayDeque<String>()
        if (normalized != "/") {
            for (segment in normalized.split('/')) {
                if (segment.isNotEmpty()) pending.addLast(segment)
            }
        }
        val stack = ArrayList<String>()
        var hops = 0

        while (pending.isNotEmpty()) {
            val segment = pending.removeFirst()
            if (segment.isEmpty() || segment == ".") continue
            if (segment == "..") {
                if (stack.isNotEmpty()) stack.removeAt(stack.size - 1)
                continue
            }
            val parentHost = rootAbs.resolve(joinStack(stack))
            val candidate = parentHost.resolve(segment).normalize()
            if (!isInside(rootAbs, candidate)) throw FsFailure("该路径超出允许范围")

            val attrs: BasicFileAttributes? = try {
                Files.readAttributes(candidate, BasicFileAttributes::class.java, LinkOption.NOFOLLOW_LINKS)
            } catch (e: NoSuchFileException) {
                null
            } catch (e: IOException) {
                null
            }

            if (attrs != null && attrs.isSymbolicLink) {
                hops++
                if (hops > MAX_SYMLINK_HOPS) {
                    throw FsFailure("符号链接层级过深（可能存在循环）")
                }
                val target = try {
                    Files.readSymbolicLink(candidate).toString()
                } catch (e: IOException) {
                    throw FsFailure("无法读取符号链接：${reason(e)}")
                }
                val targetSegments = target.replace('\\', '/').split('/').filter { it.isNotEmpty() }
                if (target.startsWith("/")) stack.clear()
                for (i in targetSegments.indices.reversed()) {
                    pending.addFirst(targetSegments[i])
                }
                continue
            }

            if (attrs == null) {
                // 中间/末尾不存在：剩余段按纯字面量归一（仍处理 `..`），结果 exists=false。
                stack.add(segment)
                while (pending.isNotEmpty()) {
                    val rest = pending.removeFirst()
                    if (rest == "..") {
                        if (stack.isNotEmpty()) stack.removeAt(stack.size - 1)
                    } else if (rest.isNotEmpty() && rest != ".") {
                        stack.add(rest)
                    }
                }
                break
            }

            if (pending.isNotEmpty() && !attrs.isDirectory) {
                throw FsFailure("路径中的「$segment」不是目录")
            }
            stack.add(segment)
        }

        val host = rootAbs.resolve(joinStack(stack)).normalize()
        if (!isInside(rootAbs, host)) throw FsFailure("该路径超出允许范围")
        val virtual = if (stack.isEmpty()) "/" else "/" + stack.joinToString("/")
        val exists = if (stack.isEmpty()) Files.isDirectory(rootAbs) else Files.exists(host, LinkOption.NOFOLLOW_LINKS)
        return RootfsResolution(hostPath = host, exists = exists, virtualPath = virtual)
    }

    private fun joinStack(stack: List<String>): String = stack.joinToString("/")

    private fun reason(e: Throwable): String =
        e.message?.takeIf { it.isNotBlank() } ?: e.javaClass.simpleName
}
