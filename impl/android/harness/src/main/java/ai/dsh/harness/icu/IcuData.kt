// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

package ai.dsh.harness.icu

import android.content.Context
import android.util.Log
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.zip.CRC32
import java.util.zip.ZipFile

/**
 * 可选下载的「完整 ICU 数据」（`icudt78l.dat`，约 31 MB）。
 *
 * ## 为什么是「可选下载」而不是打进 APK
 *
 * libnode 这份二进制是 **small-icu**：`Intl` 原生、`\p{...}` 可用，但 locale 数据
 * 只有 en+root（内嵌 `icusmdt78_dat`，3.7 MB）。补全数据要一张 31 MB 的
 * `icudt78l.dat`，APK 现在是 80 MB，翻到 111 MB 不是能接受的分发代价
 * （评估见 `docs/05-limits.md` 的「ICU 完整性评估」）。所以做成设置里的
 * 一键安装：用户显式同意、显式等那 31 MB。
 *
 * ## 数据从哪来（这里踩过一个坑，写下来省下一次）
 *
 * 原计划是「从 npmmirror 取 `full-icu` 包，包里就有 dat」—— **包里没有 dat**。
 * `full-icu` 的 tarball 只有 20 KB（26 个文件，全是脚本），dat 是它的
 * `postinstall` 按 `process.versions.icu` + 端序现拼一个 URL 去 ICU 官方 release
 * 下载的（`full-icu/install-gh-data.js`，ICU >= 78 的 URL 形状见该文件注释：
 * tag 与文件名都改回点号）。手机上没有 npm、也不该在设备上跑 postinstall，
 * 所以这里直接用那个**同一个**地址：
 *
 * ```
 * https://github.com/unicode-org/icu/releases/download/release-78.3/icu4c-78.3-data-bin-l.zip
 * ```
 *
 * 12.8 MB 的 zip 里是 33 107 232 B（31.6 MiB）的 `icudt78l.dat`。下载 zip 比下载裸
 * dat 省一半流量，而且 zip 条目自带 `size` + `crc32` —— 这是唯一能在设备上做
 * **真**校验的依据（裸下载只能自证「字节数对」）。
 *
 * ## 落盘的校验
 *
 * 1. zip 条目的 `size` 与 `crc32`：解出来的字节数、CRC 必须与中央目录一致；
 * 2. 文件头 + 前缀（[IcuDatHeader]）：魔数 `0xDA 0x27`、`CmnD`、小端、
 *    `sizeofUChar == 2`、前缀里有 `icudt78l/` 条目名（版本闸）；
 * 3. 运行时注入前再查一次（[verify]）：文件可能被清理软件截断或替换。
 *
 * 任何一道不过都**不注入** `NODE_ICU_DATA`，运行时继续用内嵌的 en+root。
 * 这不是「降级凑合」而是硬约束：数据版本不匹配时 node 会在 `u_init()` 失败后
 * 以 9 退出，那不是 Intl 退化，是整个运行时起不来。
 */
object IcuData {

    private const val TAG = "DshIcu"

    /** 数据目录名：`filesDir/icu`，与 `NODE_ICU_DATA` 指向同一个目录。 */
    const val DIR_NAME = "icu"

    /** ICU 只认这个名字（`<dir>/icudt78l.dat`），写错等于没装。 */
    const val DATA_FILE_NAME = IcuDatHeader.DATA_FILE_NAME

    /** 下载中的临时文件名（同目录，保证 rename 是同一文件系统内的原子操作）。 */
    private const val ZIP_PART_NAME = "icu-data.zip.part"

    /** 解包后的临时文件名：校验通过才 rename 成正式名字。 */
    private const val DATA_PART_NAME = "icudt78l.dat.part"

    /**
     * 下载源。**顺序即优先级**，现在只有一个 —— ICU 的 data-bin 只有官方 release
     * 一处，没有可用的镜像。留成数组是为了将来加镜像时不用改调用方。
     */
    val SOURCE_URLS: Array<String> = arrayOf(
        "https://github.com/unicode-org/icu/releases/download/release-78.3/icu4c-78.3-data-bin-l.zip",
    )

    /** 已知的 zip 大小（12 836 659 B）。`Content-Length` 缺失时用它算百分比。 */
    private const val KNOWN_ZIP_BYTES = 12_836_659L

    /** 阶段。字符串进通道（见 [status]），这样 Dart 侧不必维护一份枚举镜像。 */
    const val PHASE_IDLE = "idle"
    const val PHASE_DOWNLOADING = "downloading"
    const val PHASE_EXTRACTING = "extracting"
    const val PHASE_VERIFYING = "verifying"
    const val PHASE_FAILED = "failed"

    @Volatile
    private var phase: String = PHASE_IDLE

    /** 0..100；解包与校验阶段保持在下载结束时的值（百分比只描述下载）。 */
    @Volatile
    private var progress: Int = 0

    @Volatile
    private var receivedBytes: Long = 0

    @Volatile
    private var totalBytes: Long = 0

    /** 失败原因（中文，可直接显示）。成功或空闲时为 null。 */
    @Volatile
    private var error: String? = null

    @Volatile
    private var cancelRequested: Boolean = false

    /** 下载/解包线程。单线程：两个安装同时跑只会互相覆盖同一个 .part 文件。 */
    private val worker: ExecutorService = Executors.newSingleThreadExecutor { r ->
        Thread(r, "dsh-icu-download").apply { isDaemon = true }
    }

    /** 数据目录。`NODE_ICU_DATA` 指的就是这个路径。 */
    fun dir(context: Context): File = File(context.filesDir, DIR_NAME)

    /** 正式的数据文件。存在 **且** 校验通过才该被注入。 */
    fun file(context: Context): File = File(dir(context), DATA_FILE_NAME)

    /** 一次校验的结论。[reason] 是给人看的中文原因，[ok] 才是判据。 */
    data class Verdict(
        val ok: Boolean,
        val reason: String,
        val sizeBytes: Long,
        val parsed: IcuDatHeader.Parsed?,
    )

    /**
     * 校验一个 dat 文件。**只读前缀（256 KB）+ 看长度**，不读全文件 —— 33 MB 全量
     * 读一遍在冷启动路径上太贵，而「头对了 + 有 icudt78l 条目名 + 长度够」已经能
     * 挡住全部已知的坏情况（0 字节、半截下载、别的 ICU 版本、大端数据包、随便
     * 一个 zip、手改了文件名的 76 数据）。
     *
     * 五道闸（顺序即「从便宜到贵」，任一道不过就返回具体原因）：
     *
     * 1. 文件在不在、长度够不够；
     * 2. `DataHeader`：`headerSize` 合理、魔数 `0xDA 0x27`；
     * 3. `UDataInfo`：`CmnD`、小端、`sizeofUChar == 2`、`formatVersion[0] == 1`；
     * 4. 前缀里有 `icudt78l/` 条目名 —— **这一道才是版本闸**（见 [IcuDatHeader]）；
     * 5. 长度落在「完整数据包」的量级（≥ 16 MiB，真值 33 107 232）。
     */
    fun verify(file: File): Verdict {
        if (!file.isFile) {
            return Verdict(false, "文件不存在：${file.absolutePath}", 0, null)
        }
        val length = file.length()
        if (length < IcuDatHeader.MIN_DATA_BYTES) {
            return Verdict(
                false,
                "文件太小（${length} 字节，完整数据约 31 MB），可能是下载中断",
                length,
                null,
            )
        }
        val prefix = ByteArray(minOf(length, IcuDatHeader.PROBE_BYTES.toLong()).toInt())
        val read = try {
            file.inputStream().use { it.read(prefix) }
        } catch (e: IOException) {
            return Verdict(false, "读不出文件头：${e.message ?: e.javaClass.simpleName}", length, null)
        }
        if (read < IcuDatHeader.MIN_HEADER_BYTES) {
            return Verdict(false, "文件头不足 ${IcuDatHeader.MIN_HEADER_BYTES} 字节（只读到 $read）", length, null)
        }
        val parsed = IcuDatHeader.parse(prefix)
            ?: return Verdict(
                false,
                "不是 ICU 数据文件（魔数不是 DA 27，或头部长度字段不合理）",
                length,
                null,
            )

        if (parsed.format != IcuDatHeader.FORMAT_COMMON) {
            return Verdict(false, "数据格式是「${parsed.format}」，不是公共数据（CmnD）", length, parsed)
        }
        if (parsed.bigEndian) {
            return Verdict(false, "是大端数据包；这份 libnode 是小端（arm64）", length, parsed)
        }
        if (parsed.sizeofUChar != 2) {
            return Verdict(false, "UChar 宽度是 ${parsed.sizeofUChar}，ICU 4 之后固定为 2", length, parsed)
        }
        if (parsed.formatVersion.getOrElse(0) { -1 } != 1) {
            return Verdict(
                false,
                "数据格式版本是 ${parsed.formatVersionText}，ICU 只认主版本 1",
                length,
                parsed,
            )
        }
        // 版本闸：条目名 `icudtNNl/…` 里的 NN 就是构建这份数据的 ICU 主版本。
        if (!IcuDatHeader.hasVersionMarker(prefix)) {
            return Verdict(
                false,
                "数据包里没有「${IcuDatHeader.NAME_MARKER}」条目，不是为 ICU " +
                    "${IcuDatHeader.ICU_MAJOR} 构建的数据（版本不符会让运行时直接起不来）",
                length,
                parsed,
            )
        }
        return Verdict(true, "ok", length, parsed)
    }

    /** 通道 `icuStatus` 的回包。字段名就是 Dart 侧读的名字，改这里要同步改客户端。 */
    fun status(context: Context): Map<String, Any> {
        val file = file(context)
        val installed = file.isFile
        val verdict = if (installed) verify(file) else null
        val map = linkedMapOf<String, Any>(
            "installed" to installed,
            "sizeBytes" to (if (installed) file.length() else 0L),
            "path" to file.absolutePath,
            "dir" to dir(context).absolutePath,
            "phase" to phase,
            "progress" to progress,
            "receivedBytes" to receivedBytes,
            "totalBytes" to totalBytes,
            "error" to (error ?: ""),
            // 装了但校验不过 → 运行时**不会**用它。界面必须能显示这个真相，
            // 否则用户看到「已安装 31.2 MB」却在日志里读到回落。
            "valid" to (verdict?.ok ?: false),
            "reason" to (verdict?.reason?.takeIf { !it.equals("ok") } ?: ""),
            // 数据文件本身不记 ICU 版本（`dataVersion` 是常量 {3,0,0,0}，见
            // IcuDatHeader 的注释），所以这里报的是「按校验结论它服务的是哪一版」。
            "version" to (if (verdict?.ok == true) "${IcuDatHeader.ICU_MAJOR}.${IcuDatHeader.ICU_MINOR}" else ""),
            "expectedVersion" to "${IcuDatHeader.ICU_MAJOR}.${IcuDatHeader.ICU_MINOR}",
        )
        return map
    }

    /** 安装是否正在跑（三个非 idle 阶段都算）。供 UI 判断要不要显示进度。 */
    fun busy(): Boolean =
        phase == PHASE_DOWNLOADING || phase == PHASE_EXTRACTING || phase == PHASE_VERIFYING

    /**
     * 开始安装。**立刻返回**（下载在后台线程），进度靠轮询 [status]。
     *
     * 已经在跑时不做第二件事：重复下载只会让两个线程写同一个 `.part` 文件。
     */
    fun install(context: Context): Boolean {
        if (busy()) {
            Log.i(TAG, "install ignored: already running")
            return false
        }
        // 已装好且校验通过 → 直接把状态里那个 ok 交回去，不重复消耗 12.8 MB 流量。
        val existing = file(context)
        if (existing.isFile && verify(existing).ok) {
            Log.i(TAG, "install skipped: already installed and valid")
            return false
        }
        val app = context.applicationContext
        cancelRequested = false
        error = null
        progress = 0
        receivedBytes = 0
        totalBytes = KNOWN_ZIP_BYTES
        phase = PHASE_DOWNLOADING
        worker.execute { runInstall(app) }
        return true
    }

    /**
     * 取消。下载在读到下一块时就停（不会留下能用的半截文件：`.part` 会被删）。
     *
     * 返回「是否真的打断了一个在跑的任务」：已经结束时返回 false，UI 不用改状态。
     */
    fun cancel(): Boolean {
        if (!busy()) return false
        cancelRequested = true
        Log.i(TAG, "cancel requested")
        return true
    }

    /** 删除已安装的数据。运行时下次启动就不注入 `NODE_ICU_DATA`。 */
    fun remove(context: Context): Boolean {
        if (busy()) {
            // 一边下一边删会留下「删了但马上又出现」的错觉，先拒绝。
            return false
        }
        val dir = dir(context)
        for (name in listOf(DATA_FILE_NAME, DATA_PART_NAME, ZIP_PART_NAME)) {
            val f = File(dir, name)
            if (f.exists() && !f.delete()) {
                Log.w(TAG, "cannot delete ${f.absolutePath}")
            }
        }
        phase = PHASE_IDLE
        progress = 0
        receivedBytes = 0
        totalBytes = 0
        error = null
        // 回「文件是不是真的不在了」：删不掉时 UI 要能显示「删除失败」，
        // 而不是把状态改成「未安装」骗人。
        return !file(context).exists()
    }

    // ── 后台任务 ──────────────────────────────────────────────────────────

    private fun runInstall(context: Context) {
        val dir = dir(context)
        val zipPart = File(dir, ZIP_PART_NAME)
        val dataPart = File(dir, DATA_PART_NAME)
        val target = File(dir, DATA_FILE_NAME)
        try {
            if (!dir.isDirectory && !dir.mkdirs()) {
                throw IOException("建不了目录：${dir.absolutePath}")
            }
            // 上一轮被杀的残留：留着会让下面的校验读到旧的半截文件。
            runCatching { zipPart.delete() }
            runCatching { dataPart.delete() }

            download(zipPart)
            checkCancelled()

            phase = PHASE_EXTRACTING
            val crc = extract(zipPart, dataPart)
            checkCancelled()

            phase = PHASE_VERIFYING
            val verdict = verify(dataPart)
            if (!verdict.ok) {
                throw IOException("下载到的数据文件校验不过：${verdict.reason}")
            }

            // 原子落地：先把数据刷到盘，再 rename 覆盖正式名字。
            // rename 在同一文件系统内是原子的 —— 中途断电只会「没有新文件」，
            // 不会留下半个 `icudt78l.dat` 让下次启动注入一张坏表。
            if (!dataPart.renameTo(target)) {
                // 少数设备/文件系统上 rename 会因为已有目标而失败：先删再 rename。
                // 这段窗口里 `icudt78l.dat` 不存在 = 运行时用 en+root，是可接受的
                // 坏结果；「半个文件」才是不可接受的。
                runCatching { target.delete() }
                if (!dataPart.renameTo(target)) {
                    throw IOException("无法把数据文件放到 ${target.absolutePath}")
                }
            }
            runCatching { zipPart.delete() }

            phase = PHASE_IDLE
            progress = 100
            error = null
            Log.i(
                TAG,
                "installed ${target.absolutePath} bytes=${target.length()} crc=$crc " +
                    "icu=${IcuDatHeader.ICU_MAJOR}.${IcuDatHeader.ICU_MINOR}",
            )
        } catch (e: CancelledException) {
            Log.i(TAG, "install cancelled")
            runCatching { zipPart.delete() }
            runCatching { dataPart.delete() }
            phase = PHASE_IDLE
            progress = 0
            receivedBytes = 0
            error = null
        } catch (e: Throwable) {
            // Throwable：解压过程中 OOM 也要留一条可读原因，否则界面会永远停在
            // 「下载中 100%」——那是最难排查的一种。
            Log.w(TAG, "install failed", e)
            runCatching { zipPart.delete() }
            runCatching { dataPart.delete() }
            phase = PHASE_FAILED
            error = e.message ?: e.javaClass.simpleName
        }
    }

    private class CancelledException : IOException("已取消")

    private fun checkCancelled() {
        if (cancelRequested) throw CancelledException()
    }

    /**
     * 下载 zip 到 [dest]。
     *
     * 用 `HttpURLConnection` 而不是引 OkHttp：这个仓库不引新依赖，而这里要的
     * 只是「GET 一个静态文件 + 报进度 + 能中断」，JDK 自带的够用。
     *
     * 重定向手动跟（`instanceFollowRedirects=false`）：GitHub 的 release 资产
     * 会 302 到 `release-assets.githubusercontent.com`，自动跟只在同协议时生效，
     * 且跟丢时错误信息是「HTTP 403」看不出是被重定向到了一个不带签名参数的地址。
     */
    private fun download(dest: File) {
        var lastError: Exception? = null
        for (url in SOURCE_URLS) {
            try {
                downloadFrom(url, dest)
                return
            } catch (e: CancelledException) {
                throw e
            } catch (e: Exception) {
                // 一个源失败才试下一个；全部失败时把最后一个原因抛出去（信息最新）。
                Log.w(TAG, "download failed from $url", e)
                lastError = e
            }
        }
        throw lastError ?: IOException("没有可用的下载源")
    }

    private fun downloadFrom(url: String, dest: File) {
        val connection = open(url)
        try {
            val declared = connection.contentLengthLong
            totalBytes = if (declared > 0) declared else KNOWN_ZIP_BYTES
            FileOutputStream(dest).use { out ->
                connection.inputStream.use { input ->
                    copy(input, out) { got ->
                        receivedBytes = got
                        progress = if (totalBytes <= 0) {
                            0
                        } else {
                            ((got * 100) / totalBytes).toInt().coerceIn(0, 100)
                        }
                    }
                }
                out.flush()
                // 刷盘再 rename：断电时要么没有文件，要么是一份完整的 zip。
                out.fd.sync()
            }
        } finally {
            connection.disconnect()
        }
    }

    private fun open(url: String): HttpURLConnection {
        var current = url
        for (hop in 0 until 5) {
            val conn = (URL(current).openConnection() as HttpURLConnection).apply {
                connectTimeout = 20_000
                readTimeout = 30_000
                instanceFollowRedirects = false
                requestMethod = "GET"
                setRequestProperty("User-Agent", "dsh-android/icu-installer")
                setRequestProperty("Accept", "application/octet-stream")
            }
            val code = conn.responseCode
            if (code in 300..399) {
                val location = conn.getHeaderField("Location")
                conn.disconnect()
                if (location.isNullOrEmpty()) throw IOException("HTTP $code 但没有 Location")
                // 相对 Location（罕见，但 RFC 允许）。
                current = if (location.startsWith("http")) {
                    location
                } else {
                    URL(URL(current), location).toString()
                }
                continue
            }
            if (code != HttpURLConnection.HTTP_OK) {
                conn.disconnect()
                throw IOException("服务器返回 HTTP $code")
            }
            return conn
        }
        throw IOException("重定向次数过多")
    }

    /** 拷字节并报进度。[onProgress] 的入参是**累计**字节数。 */
    private fun copy(input: InputStream, out: FileOutputStream, onProgress: (Long) -> Unit) {
        val buffer = ByteArray(64 * 1024)
        var got = 0L
        while (true) {
            checkCancelled()
            val n = input.read(buffer)
            if (n <= 0) break
            out.write(buffer, 0, n)
            got += n
            onProgress(got)
        }
        if (got == 0L) throw IOException("下载到 0 字节")
    }

    /**
     * 从 zip 里取出 `icudt78l.dat` 写到 [dest]，同时核对条目自带的 `size` + `crc32`。
     *
     * 这两项是**唯一**能在设备上做的完整性凭据：ZIP 中央目录由服务端生成，
     * 篡改/截断都会让 CRC 对不上（而裸下载的 dat 只有「字节数」这一个弱凭据）。
     */
    private fun extract(zip: File, dest: File): Long {
        ZipFile(zip).use { zf ->
            val entry = zf.entries().asSequence().firstOrNull {
                !it.isDirectory && it.name.endsWith(DATA_FILE_NAME)
            } ?: throw IOException("压缩包里没有 $DATA_FILE_NAME（可能下错了包）")

            val crc = CRC32()
            var count = 0L
            zf.getInputStream(entry).use { input ->
                FileOutputStream(dest).use { out ->
                    val buffer = ByteArray(64 * 1024)
                    while (true) {
                        checkCancelled()
                        val n = input.read(buffer)
                        if (n <= 0) break
                        out.write(buffer, 0, n)
                        crc.update(buffer, 0, n)
                        count += n
                    }
                    out.flush()
                    out.fd.sync()
                }
            }
            if (entry.size >= 0 && count != entry.size) {
                throw IOException("解出的字节数 $count 与压缩包记录 ${entry.size} 不一致")
            }
            if (entry.crc >= 0 && crc.value != entry.crc) {
                throw IOException(
                    "CRC 不符（算出 ${crc.value.toString(16)}，压缩包记录 ${entry.crc.toString(16)}）",
                )
            }
            return crc.value
        }
    }
}
