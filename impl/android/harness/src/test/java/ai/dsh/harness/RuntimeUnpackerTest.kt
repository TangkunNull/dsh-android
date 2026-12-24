package ai.dsh.harness

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.FileOutputStream
import java.util.zip.ZipEntry
import java.util.zip.ZipFile
import java.util.zip.ZipOutputStream

/**
 * [RuntimeUnpacker] 的整树重解与用户数据迁移回归。
 *
 * 用本地 zip 替代 assets（[RuntimeUnpacker.ZipSource]），走的是 [RuntimeUnpacker.ensure]
 * 完全相同的 extract → assertLayout → migrateUserHome → delete/rename 链路，
 * 因此 buildId 变化会丢 `.credentials.yaml` 这类缺陷能在这里被真实复现。
 */
class RuntimeUnpackerTest {
    @Rule
    @JvmField
    val tmp = TemporaryFolder()

    private fun makeZip(name: String, buildId: String, extra: Map<String, String> = emptyMap()): File {
        val base = mapOf(
            "harness.js" to "// harness $buildId\n",
            "node_modules/@deepseek-ai/dsh/package.json" to "{\"version\":\"$buildId\"}",
            "node_modules/@deepseek-ai/dsh-client-connection/package.json" to "{}",
            "profile/cordis.yml" to "profile: $buildId\n",
            "profile/cordis.patch.yml" to "patch: $buildId\n",
            "profile/package.json" to "{\"name\":\"$buildId\"}",
        )
        val entries = LinkedHashMap<String, String>()
        entries.putAll(base)
        entries.putAll(extra)
        val files = entries.size + 1
        val zip = File(tmp.root, name)
        ZipOutputStream(FileOutputStream(zip)).use { out ->
            out.putNextEntry(ZipEntry(RuntimeUnpacker.MANIFEST_NAME))
            out.write("{\"schema\":1,\"buildId\":\"$buildId\",\"files\":$files}".toByteArray(Charsets.UTF_8))
            out.closeEntry()
            for ((path, content) in entries) {
                out.putNextEntry(ZipEntry(path))
                out.write(content.toByteArray(Charsets.UTF_8))
                out.closeEntry()
            }
        }
        return zip
    }

    private fun source(zip: File): RuntimeUnpacker.ZipSource = object : RuntimeUnpacker.ZipSource {
        override val cacheDir: File get() = tmp.root

        override fun readManifest(): String = ZipFile(zip).use { z ->
            z.getInputStream(z.getEntry(RuntimeUnpacker.MANIFEST_NAME))
                .use { it.readBytes().toString(Charsets.UTF_8) }
        }

        override fun copyTo(dest: File): Long {
            java.nio.file.Files.copy(
                zip.toPath(),
                dest.toPath(),
                java.nio.file.StandardCopyOption.REPLACE_EXISTING,
            )
            return zip.length()
        }
    }

    private fun write(file: File, text: String) {
        file.parentFile?.mkdirs()
        file.writeText(text)
    }

    @Test
    fun buildId变化重解后保留用户数据且三个profile配置文件不覆盖() {
        val dir = File(tmp.root, "runtime")
        val old = makeZip("old.zip", "old-build")
        val first = RuntimeUnpacker.ensureFromZip(source(old), dir, { _, _ -> })
        assertTrue(first.unpacked)
        assertEquals("old-build", first.buildId)

        // 上一版留下的真实用户数据：凭据 + 会话目录 + 缓存。
        val home = File(dir, "dsh-home")
        write(File(home, ".credentials.yaml"), "api_key: secret\n")
        write(File(home, "sessions/session-1/messages.json"), "[{\"role\":\"user\"}]")
        write(File(home, "cache/index.dat"), "cached")
        // 三个由 HarnessService 每次启动覆盖的配置文件留着旧内容。
        for (name in listOf("cordis.yml", "cordis.patch.yml", "package.json")) {
            write(File(home, "profiles/android/$name"), "STALE-$name")
        }

        val newProfiles = mapOf(
            "dsh-home/profiles/android/cordis.yml" to "NEW-cordis.yml",
            "dsh-home/profiles/android/cordis.patch.yml" to "NEW-cordis.patch.yml",
            "dsh-home/profiles/android/package.json" to "NEW-package.json",
        )
        val upgraded = makeZip("new.zip", "1e8afb6c4568ea37", newProfiles)
        val result = RuntimeUnpacker.ensureFromZip(source(upgraded), dir, { _, _ -> })

        assertTrue(result.unpacked)
        assertEquals("1e8afb6c4568ea37", result.buildId)
        assertTrue(File(dir, "runtime.json").readText().contains("1e8afb6c4568ea37"))
        assertFalse(File(dir.absolutePath + ".tmp").exists())

        val migrated = File(dir, "dsh-home")
        assertEquals("api_key: secret\n", File(migrated, ".credentials.yaml").readText())
        assertEquals("[{\"role\":\"user\"}]", File(migrated, "sessions/session-1/messages.json").readText())
        assertEquals("cached", File(migrated, "cache/index.dat").readText())
        // 旧配置文件没有迁移过来覆盖新内核的 profile 配置。
        for (name in listOf("cordis.yml", "cordis.patch.yml", "package.json")) {
            assertEquals("NEW-$name", File(migrated, "profiles/android/$name").readText())
        }
    }

    @Test
    fun 解压失败清理staging且不碰旧树与用户数据() {
        val dir = File(tmp.root, "runtime")
        RuntimeUnpacker.ensureFromZip(source(makeZip("ok.zip", "good-build")), dir, { _, _ -> })
        val cred = File(dir, "dsh-home/.credentials.yaml")
        write(cred, "api_key: keep\n")

        // 缺少必需包，assertLayout 必须拒绝，且旧树继续可用。
        val broken = File(tmp.root, "broken.zip")
        ZipOutputStream(FileOutputStream(broken)).use { out ->
            out.putNextEntry(ZipEntry(RuntimeUnpacker.MANIFEST_NAME))
            out.write("{\"schema\":1,\"buildId\":\"broken-build\",\"files\":1}".toByteArray(Charsets.UTF_8))
            out.closeEntry()
            out.putNextEntry(ZipEntry("harness.js"))
            out.write("// broken".toByteArray(Charsets.UTF_8))
            out.closeEntry()
        }
        assertThrows(Exception::class.java) {
            RuntimeUnpacker.ensureFromZip(source(broken), dir, { _, _ -> })
        }
        assertFalse(File(dir.absolutePath + ".tmp").exists())
        assertTrue(File(dir, "runtime.json").readText().contains("good-build"))
        assertEquals("api_key: keep\n", cred.readText())
    }

    @Test
    fun buildId一致走快路径() {
        val dir = File(tmp.root, "runtime")
        val zip = makeZip("same.zip", "same-build")
        RuntimeUnpacker.ensureFromZip(source(zip), dir, { _, _ -> })
        write(File(dir, "dsh-home/.credentials.yaml"), "api_key: same\n")
        val again = RuntimeUnpacker.ensureFromZip(source(zip), dir, { _, _ -> })
        assertFalse(again.unpacked)
        assertEquals("same-build", again.buildId)
        assertEquals("api_key: same\n", File(dir, "dsh-home/.credentials.yaml").readText())
    }
}
