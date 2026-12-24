package ai.dsh.harness.kernel

import ai.dsh.harness.RuntimeUnpacker
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.util.zip.ZipEntry
import java.util.zip.ZipFile
import java.util.zip.ZipOutputStream

/** 层管理、原子指针、用户数据迁移、commit 回滚、孤儿清理与状态解析的纯 JVM 单测。 */
class KernelLayerManagerTest {
    @Rule
    @JvmField
    val tmp = TemporaryFolder()

    private class FakeHost(
        var freeBytes: Long = 2_000L * 1024 * 1024,
        var bootCheckOk: Boolean = true,
        var startFailsOnce: Boolean = false,
    ) : KernelLayerManager.CommitHost {
        val events = mutableListOf<String>()
        var bootCheckedDir: File? = null
        var lastStarted: File? = null

        override fun availableBytes(): Long = freeBytes
        override fun stopHarness() { events.add("stop") }
        override fun startHarness(runtimeDir: File) {
            events.add("start:${runtimeDir.name}")
            lastStarted = runtimeDir
            if (startFailsOnce) {
                startFailsOnce = false
                throw IllegalStateException("injected start failure")
            }
        }
        override fun bootCheck(stagingLayer: File, timeoutMs: Long): Boolean {
            events.add("bootCheck:${stagingLayer.name}:$timeoutMs")
            bootCheckedDir = stagingLayer
            return bootCheckOk
        }
        override fun log(line: String) { events.add("log:$line") }
    }

    private fun write(file: File, text: String) {
        file.parentFile?.mkdirs()
        file.writeText(text)
    }

    /** 造一个满足 assertLayout 全部硬校验的最小层。 */
    private fun makeLayer(root: File, buildId: String, bytes: Long = 142_776_339L): File {
        write(File(root, "runtime.json"),
            "{\"schema\":1,\"buildId\":\"$buildId\",\"files\":8,\"bytes\":$bytes,\"dshVersion\":\"0.3.0-rc.4\"}\n")
        write(File(root, "harness.js"), "// harness $buildId\n")
        write(File(root, "node/host/bridge-server.mjs"), "// bridge\n")
        write(File(root, "node_modules/@deepseek-ai/dsh/package.json"), "{\"version\":\"$buildId\"}")
        write(File(root, "node_modules/@deepseek-ai/dsh-client-connection/package.json"), "{}")
        for (name in listOf("cordis.yml", "cordis.patch.yml", "package.json")) {
            write(File(root, "profile/$name"), "$name:$buildId\n")
        }
        return root
    }

    private fun makeZip(name: String, buildId: String): File {
        val base = File(tmp.root, "zip-src-$buildId")
        makeLayer(base, buildId)
        val zip = File(tmp.root, name)
        ZipOutputStream(FileOutputStream(zip)).use { out ->
            for (f in base.walkTopDown().filter { it.isFile }) {
                out.putNextEntry(ZipEntry(f.relativeTo(base).invariantSeparatorsPath))
                out.write(f.readBytes())
                out.closeEntry()
            }
        }
        return zip
    }

    private fun zipSource(zip: File): RuntimeUnpacker.ZipSource = object : RuntimeUnpacker.ZipSource {
        override val cacheDir: File get() = tmp.root
        override fun readManifest(): String = ZipFile(zip).use { z ->
            z.getInputStream(z.getEntry(RuntimeUnpacker.MANIFEST_NAME))
                .use { it.readBytes().toString(Charsets.UTF_8) }
        }
        override fun copyTo(dest: File): Long {
            java.nio.file.Files.copy(zip.toPath(), dest.toPath(),
                java.nio.file.StandardCopyOption.REPLACE_EXISTING)
            return zip.length()
        }
    }

    private fun setupActive(filesDir: File, buildId: String): Pair<KernelLayerManager, FakeHost> {
        val host = FakeHost()
        val mgr = KernelLayerManager(filesDir, host)
        val active = makeLayer(File(mgr.paths.layers, buildId), buildId)
        LayerInfo.atomicWrite(mgr.paths.current, LayerInfo(active = buildId, dshVersion = "0.2.2-rc.1"))
        write(File(active, "dsh-home/.credentials.yaml"), "api_key: secret\n")
        write(File(active, "dsh-home/sessions/s1/messages.json"), "[{\"role\":\"user\"}]")
        for (name in listOf("cordis.yml", "cordis.patch.yml", "package.json")) {
            write(File(active, "dsh-home/profiles/android/$name"), "OLD-$name")
        }
        return mgr to host
    }

    @Test
    fun assertLayout校验全部必需条目与schema() {
        val root = makeLayer(File(tmp.root, "good"), "abc123")
        assertEquals("abc123", KernelLayerManager.assertLayout(root))

        for (rel in listOf("runtime.json", "harness.js", "node/host/bridge-server.mjs",
                "node_modules/@deepseek-ai/dsh/", "profile/cordis.yml")) {
            val broken = makeLayer(File(tmp.root, "broken-${rel.hashCode()}"), "abc123")
            if (rel.endsWith("/")) File(broken, rel).deleteRecursively()
            else File(broken, rel).delete()
            assertThrows(IOException::class.java) { KernelLayerManager.assertLayout(broken) }
        }
        write(File(root, "runtime.json"), "{\"schema\":2,\"buildId\":\"abc123\"}")
        assertThrows(IOException::class.java) { KernelLayerManager.assertLayout(root) }
    }

    @Test
    fun currentJson原子读写与损坏容错() {
        val p = KernelLayerManager.Paths(File(tmp.root, "files"))
        assertNull(LayerInfo.read(p.current))
        val info = LayerInfo("build-1", "build-0", "0.3.0-rc.4", "online:npmmirror", 1730000000000L)
        LayerInfo.atomicWrite(p.current, info)
        assertEquals(info, LayerInfo.read(p.current))
        p.current.copyTo(p.currentBak, overwrite = true)

        LayerInfo.atomicWrite(p.current, LayerInfo("build-2", "build-1", "0.4.0-alpha.1"))
        assertEquals("build-2", LayerInfo.read(p.current)?.active)
        assertFalse(File(p.current.absolutePath + ".tmp").exists())
        assertEquals("build-1", LayerInfo.read(p.currentBak)?.active)

        write(p.current, "{broken json")
        assertNull(LayerInfo.read(p.current))
        write(p.current, "{\"active\":\"../escape\"}")
        assertNull(LayerInfo.read(p.current))
    }

    @Test
    fun prepareFromAsset保留旧凭据与会话且不覆盖三个profile配置() {
        val filesDir = File(tmp.root, "files")
        val legacy = makeLayer(File(filesDir, "runtime"), "1e8afb6c4568ea37")
        write(File(legacy, "dsh-home/.credentials.yaml"), "api_key: keep-me\n")
        write(File(legacy, "dsh-home/sessions/s1/messages.json"), "[{\"role\":\"user\"}]")
        for (name in listOf("cordis.yml", "cordis.patch.yml", "package.json")) {
            write(File(legacy, "dsh-home/profiles/android/$name"), "STALE-$name")
        }
        val zip = makeZip("asset.zip", "1e8afb6c4568ea37")
        val active = KernelLayerManager.prepareFromAsset(filesDir, zipSource(zip))

        assertEquals("1e8afb6c4568ea37", active.name)
        assertEquals(active, KernelLayerManager.activeRuntimeDir(filesDir))
        assertEquals("1e8afb6c4568ea37", LayerInfo.read(KernelLayerManager.Paths(filesDir).current)?.active)
        assertEquals("api_key: keep-me\n", File(active, "dsh-home/.credentials.yaml").readText())
        assertEquals("[{\"role\":\"user\"}]", File(active, "dsh-home/sessions/s1/messages.json").readText())
        assertFalse(legacy.exists())
        assertFalse(File(filesDir, "layers/staging/asset").exists())
        assertTrue(File(filesDir, "runtime.json").isFile)
        // 三个配置文件不迁移旧内容；由 HarnessService.stageProfile 从新层 profile/ 覆盖。
        val staged = File(active, "dsh-home/profiles/android")
        for (name in listOf("cordis.yml", "cordis.patch.yml", "package.json")) {
            assertFalse(File(staged, name).exists())
            assertEquals("$name:1e8afb6c4568ea37\n", File(active, "profile/$name").readText())
        }
    }

    @Test
    fun commit成功切换并迁移dshHome且清理构建中间产物() {
        val filesDir = File(tmp.root, "files")
        val (mgr, host) = setupActive(filesDir, "old-build")
        val staging = File(mgr.paths.staging, "u-1")
        val layer = makeLayer(File(staging, "layer"), "new-build")
        write(File(mgr.paths.staging, "u-1/tarballs/a.tgz"), "x")
        write(File(mgr.paths.staging, "u-1/modules/a.js"), "x")
        write(File(mgr.paths.staging, "u-1/layer.zip"), "x")

        val result = mgr.commit(layer, "0.3.0-rc.4", "online:npmmirror")
        assertTrue(result.ok)
        assertEquals("new-build", result.buildId)
        assertEquals("old-build", result.previousBuildId)
        assertEquals(KernelLayerManager.BOOT_CHECK_TIMEOUT_MS,
            host.events.first { it.startsWith("bootCheck:") }.split(':').last().toLong())
        assertEquals("new-build", LayerInfo.read(mgr.paths.current)?.active)
        assertEquals("old-build", LayerInfo.read(mgr.paths.current)?.previous)
        assertTrue(mgr.paths.previous.isDirectory)
        assertFalse(File(mgr.paths.layers, "old-build").exists())
        assertEquals("api_key: secret\n", File(File(mgr.paths.layers, "new-build"), "dsh-home/.credentials.yaml").readText())
        assertEquals("[{\"role\":\"user\"}]",
            File(File(mgr.paths.layers, "new-build"), "dsh-home/sessions/s1/messages.json").readText())
        assertFalse(File(staging, "tarballs").exists())
        assertFalse(File(staging, "modules").exists())
        assertFalse(File(staging, "layer.zip").exists())
        assertEquals(listOf("stop", "start:new-build"), host.events.filter { !it.startsWith("log:") && !it.startsWith("bootCheck:") })
    }

    @Test
    fun bootGate失败不触碰currentJson与旧层() {
        val filesDir = File(tmp.root, "files")
        val (mgr, host) = setupActive(filesDir, "old-build")
        host.bootCheckOk = false
        val layer = makeLayer(File(mgr.paths.staging, "u-1/layer"), "new-build")
        val result = mgr.commit(layer, "0.3.0-rc.4", "online:npmmirror")
        assertFalse(result.ok)
        assertFalse(result.rolledBack)
        assertEquals("old-build", LayerInfo.read(mgr.paths.current)?.active)
        assertTrue(File(mgr.paths.layers, "old-build").isDirectory)
        assertTrue(layer.isDirectory)
        assertFalse(host.events.any { it == "stop" })
    }

    @Test
    fun commit中途失败逆序回滚并重启旧层() {
        val filesDir = File(tmp.root, "files")
        val (mgr, host) = setupActive(filesDir, "old-build")
        // 正式 startHarness 第一次抛错，触发 step>=3 的逆序回滚。
        host.startFailsOnce = true
        val layer = makeLayer(File(mgr.paths.staging, "u-1/layer"), "new-build")
        val result = mgr.commit(layer, "0.3.0-rc.4", "online:npmmirror")
        assertFalse(result.ok)
        assertTrue(result.rolledBack)
        assertEquals("old-build", LayerInfo.read(mgr.paths.current)?.active)
        assertFalse(mgr.paths.previous.exists())
        assertFalse(File(mgr.paths.layers, "new-build").exists())
        assertTrue(File(mgr.paths.layers, "old-build").isDirectory)
        assertEquals("api_key: secret\n", File(mgr.paths.layers, "old-build/dsh-home/.credentials.yaml").readText())
        assertTrue(host.events.contains("start:old-build"))
    }

    @Test
    fun 空间不足时预检拒绝且不跑bootGate() {
        val filesDir = File(tmp.root, "files")
        val (mgr, host) = setupActive(filesDir, "old-build")
        host.freeBytes = 100L * 1024 * 1024
        val layer = makeLayer(File(mgr.paths.staging, "u-1/layer"), "new-build")
        val result = mgr.commit(layer, "0.3.0-rc.4", "online:npmmirror")
        assertFalse(result.ok)
        assertTrue(result.error!!.contains("可用空间不足"))
        assertFalse(host.events.any { it.startsWith("bootCheck:") })
    }

    @Test
    fun 孤儿清理与手动清理上一版本备份() {
        val filesDir = File(tmp.root, "files")
        val (mgr, _) = setupActive(filesDir, "active-build")
        val info = LayerInfo.read(mgr.paths.current)!!.copy(previous = "prev-build")
        LayerInfo.atomicWrite(mgr.paths.current, info)
        makeLayer(File(mgr.paths.layers, "prev-build"), "prev-build")
        makeLayer(File(mgr.paths.layers, "orphan-build"), "orphan-build")
        makeLayer(mgr.paths.previous, "prev-build")
        write(File(mgr.paths.staging, "u-dead/tarballs/a.tgz"), "junk")
        write(File(mgr.paths.previous.parentFile!!, "other.txt"), "junk")

        val freed = mgr.cleanupOrphans()
        assertTrue(freed > 0L)
        assertFalse(File(mgr.paths.layers, "orphan-build").exists())
        assertFalse(File(mgr.paths.staging, "u-dead").exists())
        assertTrue(File(mgr.paths.layers, "prev-build").isDirectory)
        assertTrue(mgr.paths.previous.isDirectory)

        val freedPrev = mgr.cleanupPrevious()
        assertTrue(freedPrev > 0L)
        assertFalse(mgr.paths.previous.exists())
        assertNull(LayerInfo.read(mgr.paths.current)?.previous)
    }

    @Test
    fun rollback交换previous与active并重启() {
        val filesDir = File(tmp.root, "files")
        val (mgr, host) = setupActive(filesDir, "new-build")
        val info = LayerInfo.read(mgr.paths.current)!!.copy(previous = "old-build")
        LayerInfo.atomicWrite(mgr.paths.current, info)
        makeLayer(mgr.paths.previous, "old-build")
        write(File(mgr.paths.previous, "dsh-home/.credentials.yaml"), "api_key: restored\n")

        assertTrue(mgr.rollback())
        assertEquals("old-build", LayerInfo.read(mgr.paths.current)?.active)
        assertNull(LayerInfo.read(mgr.paths.current)?.previous)
        assertEquals("api_key: restored\n", File(mgr.paths.layers, "old-build/dsh-home/.credentials.yaml").readText())
        assertEquals("old-build", host.lastStarted?.name)
    }

    @Test
    fun 状态文件解析与日志上限() {
        val statusFile = File(tmp.root, "kernel-update-status.json")
        val logFile = File(tmp.root, "kernel-update.log")
        val status = KernelUpdateStatus(
            jobId = "u-123", phase = KernelPhase.DOWNLOADING, progress = 42,
            message = "正在下载包 (180/408)", currentVersion = "0.3.0-rc.4",
            currentBuildId = "1e8afb6c4568ea37", targetVersion = "0.3.0-rc.5",
            logTail = (1..50).map { "line-$it" }, canRollback = true,
            activeBytes = 189_359_104L, previousBytes = 188_000_000L, freeBytes = 2_469_629_952L,
        )
        KernelUpdateStatus.atomicWrite(statusFile, status)
        val parsed = KernelUpdateStatus.read(statusFile)
        assertEquals(KernelPhase.DOWNLOADING, parsed.phase)
        assertEquals(42, parsed.progress)
        assertEquals("u-123", parsed.jobId)
        assertTrue(parsed.canRollback)
        assertEquals(189_359_104L, parsed.activeBytes)
        assertEquals(188_000_000L, parsed.previousBytes)
        assertEquals(2_469_629_952L, parsed.freeBytes)
        assertEquals(189_359_104L, parsed.toMap()["activeBytes"])
        assertEquals(188_000_000L, parsed.toMap()["previousBytes"])
        assertEquals(2_469_629_952L, parsed.toMap()["freeBytes"])
        assertEquals(0L, KernelUpdateStatus.parse("{\"phase\":\"idle\"}").activeBytes)
        assertEquals(0L, KernelUpdateStatus.parse("{\"phase\":\"idle\"}").previousBytes)
        assertEquals(0L, KernelUpdateStatus.parse("{\"phase\":\"idle\"}").freeBytes)
        assertEquals(status.toMap()["currentBuildId"], parsed.toMap()["currentBuildId"])
        assertFalse(File(statusFile.absolutePath + ".tmp").exists())
        // Node 侧写出的状态同样可解析（含 null 字段与 logTail）。
        write(statusFile, "{\"jobId\":\"u-node\",\"phase\":\"booting\",\"progress\":95," +
            "\"error\":null,\"logTail\":[\"a\",\"b\"]}")
        assertEquals(KernelPhase.BOOTING, KernelUpdateStatus.read(statusFile).phase)
        assertNull(KernelUpdateStatus.read(statusFile).error)
        assertEquals(2, KernelUpdateStatus.read(statusFile).logTail.size)

        for (i in 1..2000) KernelUpdateStatus.appendLog(logFile, "line-$i " + "x".repeat(200))
        assertTrue(logFile.length() <= KernelUpdateStatus.MAX_LOG_BYTES)
        assertEquals(KernelUpdateStatus.MAX_LOG_TAIL, KernelUpdateStatus.read(statusFile).let {
            KernelUpdateStatus.appendLog(logFile, "last").size
        })
        assertTrue(KernelUpdateStatus.appendLog(logFile, "last").last() == "last")
        assertNotNull(KernelUpdateStatus.parse("{}").phase)
    }

    @Test
    fun treeBytes统计层目录且缺失目录为零() {
        val active = File(tmp.root, "active")
        val previous = File(tmp.root, "previous")
        write(File(active, "runtime.json"), "{}".repeat(100))
        write(File(active, "dsh-home/.credentials.yaml"), "api_key: demo\n")
        write(File(previous, "runtime.json"), "{}".repeat(50))
        assertEquals(200L + "api_key: demo\n".length, KernelLayerManager.treeBytes(active))
        assertEquals(100L, KernelLayerManager.treeBytes(previous))
        assertEquals(0L, KernelLayerManager.treeBytes(File(tmp.root, "missing")))
    }
}
