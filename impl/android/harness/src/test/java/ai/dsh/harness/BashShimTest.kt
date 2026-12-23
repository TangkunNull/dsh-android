// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

package ai.dsh.harness

import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files

/**
 * BashShim：没有 Linux 沙箱启动垫片时不再回退 `/system/bin/sh`。
 */
class BashShimTest {

    @Test
    fun missingWrapperReturnsNullWithoutCreatingSystemShLink() {
        val root = Files.createTempDirectory("bash-shim-").toFile()
        try {
            val bin = File(root, "bin")
            assertNull(BashShim.ensure(bin, null))
            assertFalse("wrapper 缺失时不应创建 bin 目录", bin.exists())
            assertFalse(File(bin, BashShim.LINK_NAME).exists())
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun missingWrapperDeletesStaleSystemShLink() {
        val root = Files.createTempDirectory("bash-shim-").toFile()
        try {
            val bin = File(root, "bin")
            assertTrue(bin.mkdirs())
            val link = File(bin, BashShim.LINK_NAME)
            Files.createSymbolicLink(link.toPath(), File("/system/bin/sh").toPath())
            assertTrue(Files.isSymbolicLink(link.toPath()))

            assertNull(BashShim.ensure(bin, null))
            assertFalse(
                "wrapper 缺失时旧版本留下的 bash 链接应被删除",
                Files.exists(link.toPath(), java.nio.file.LinkOption.NOFOLLOW_LINKS),
            )
            assertFalse(Files.isSymbolicLink(link.toPath()))
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun missingWrapperDeletesStaleRegularFile() {
        val root = Files.createTempDirectory("bash-shim-").toFile()
        try {
            val bin = File(root, "bin")
            assertTrue(bin.mkdirs())
            val file = File(bin, BashShim.LINK_NAME)
            file.writeText("#!/system/bin/sh\n")
            assertTrue(file.exists())

            assertNull(BashShim.ensure(bin, null))
            assertFalse("wrapper 缺失时旧 bash 普通文件也应被删除", file.exists())
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun missingWrapperFileReturnsNullWithoutFallingBack() {
        val root = Files.createTempDirectory("bash-shim-").toFile()
        try {
            val bin = File(root, "bin")
            val wrapper = File(root, "libdsh-sandbox-shell.so")
            assertNull(BashShim.ensure(bin, wrapper))
            assertFalse(File(bin, BashShim.LINK_NAME).exists())
            assertFalse(Files.isSymbolicLink(File(bin, BashShim.LINK_NAME).toPath()))
        } finally {
            root.deleteRecursively()
        }
    }
}
