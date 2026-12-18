// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

package ai.dsh.harness.icu

import java.io.File
import java.io.RandomAccessFile
import java.util.UUID
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * `icudt78l.dat` 的头解析与校验。
 *
 * 为什么这些断言值得写：这道校验是**唯一**挡在「ICU 数据不对 → node exit 9 →
 * 整个运行时起不来」前面的东西。真机上装错一次，用户看到的是「启动失败」，
 * 而不是「Intl 不完整」，所以它必须先在 JVM 上被逐条钉住。
 *
 * 合成头而不是 33 MB 真文件：校验读的是前 256 KB + 文件长度，一个稀疏文件
 * （`setLength` 不占盘）就能覆盖全部分支，测试是毫秒级的。合成头的字节序列
 * 抄的是实测 dump（见 [IcuDatHeader] 的类注释），不是猜测的。
 */
class IcuDataHeaderTest {

    /** 实测 headerSize：144，后面跟许可注释文字。 */
    private val headerSize = 144

    /**
     * 造一个 `DataHeader` + 一条 `icudt78l/af.res` 条目名。
     *
     * @param magic1 覆盖魔数第一字节（造坏文件用）
     * @param bigEndian true 造大端包
     * @param format `dataFormat`，正常 "CmnD"
     * @param marker 条目名前缀，正常 `icudt78l/`（造 76 版数据时传 `icudt76l/`）
     */
    private fun header(
        magic1: Int = 0xDA,
        bigEndian: Boolean = false,
        format: String = "CmnD",
        marker: String = "icudt78l/af.res",
        formatVersion: IntArray = intArrayOf(1, 0, 0, 0),
        dataVersion: IntArray = intArrayOf(3, 0, 0, 0),
        sizeofUChar: Int = 2,
        length: Int = 4096,
    ): ByteArray {
        val bytes = ByteArray(length)
        bytes[0] = (headerSize and 0xFF).toByte()
        bytes[1] = ((headerSize shr 8) and 0xFF).toByte()
        bytes[2] = magic1.toByte()
        bytes[3] = IcuDatHeader.MAGIC_2
        // UDataInfo（从 4 起，20 字节）
        bytes[4] = 20.toByte()
        bytes[5] = 0.toByte()
        bytes[8] = (if (bigEndian) 1 else 0).toByte()
        bytes[9] = 0.toByte()   // charsetFamily
        bytes[10] = sizeofUChar.toByte()
        bytes[11] = 0.toByte()
        for (i in format.indices) bytes[12 + i] = format[i].code.toByte()
        for (i in 0 until 4) {
            bytes[16 + i] = formatVersion[i].toByte()
            bytes[20 + i] = dataVersion[i].toByte()
        }
        // 许可注释文字（真实文件里这段一直填到 headerSize）
        val note = "Copyright (C) 2016 and later: Unicode, Inc."
        for (i in note.indices) {
            if (24 + i < headerSize) bytes[24 + i] = note[i].code.toByte()
        }
        // 条目名索引：真实文件里从 34 588 起，这里放在 header 之后。
        val at = headerSize
        for (i in marker.indices) {
            if (at + i < bytes.size) bytes[at + i] = marker[i].code.toByte()
        }
        return bytes
    }

    private fun parse(head: ByteArray): IcuDatHeader.Parsed? = IcuDatHeader.parse(head)

    @Test
    fun readsRealHeaderLayout() {
        val parsed = parse(header())
        assertNotNull(parsed)
        assertEquals(144, parsed!!.headerSize)
        assertEquals(20, parsed.infoSize)
        assertEquals("CmnD", parsed.format)
        assertFalse(parsed.bigEndian)
        assertEquals(2, parsed.sizeofUChar)
        // 这两个版本号是**常量**，不是 ICU 版本 —— 断言它们能压住「谁把 dataVersion
        // 当成 ICU 版本用」这种回归。
        assertEquals("1.0.0.0", parsed.formatVersionText)
        assertEquals("3.0.0.0", parsed.dataVersionText)
    }

    @Test
    fun rejectsBadMagic() {
        assertNull(parse(header(magic1 = 0x00)))
        assertNull(parse(header(magic1 = 0x27, bigEndian = false).copyOf().also { it[3] = 0xDA.toByte() }))
    }

    @Test
    fun rejectsTooShortOrAbsurdHeaderSize() {
        assertNull(parse(ByteArray(IcuDatHeader.MIN_HEADER_BYTES - 1)))
        val huge = header()
        huge[0] = 0xFF.toByte()
        huge[1] = 0xFF.toByte()   // headerSize = 65535 > MAX_HEADER_SIZE
        assertNull(parse(huge))
        val tiny = header()
        tiny[0] = 4.toByte()
        tiny[1] = 0.toByte()      // headerSize = 4 < MIN_HEADER_BYTES
        assertNull(parse(tiny))
    }

    @Test
    fun versionMarkerIsTheIcuVersionGate() {
        assertTrue(IcuDatHeader.hasVersionMarker(header()))
        assertFalse(IcuDatHeader.hasVersionMarker(header(marker = "icudt76l/af.res")))
        assertFalse(IcuDatHeader.hasVersionMarker(ByteArray(1024)))
        // 只是「名字像」但不带斜杠的串不算（避免在注释文字里误命中）。
        assertFalse(IcuDatHeader.hasVersionMarker("icudt78l".toByteArray()))
    }

    // ── IcuData.verify：长度 + 头 + 版本三道闸 ────────────────────────────

    private fun sparseDat(bytes: Long, head: ByteArray = header()): File {
        val file = File(System.getProperty("java.io.tmpdir"), "icu-test-${UUID.randomUUID()}.dat")
        file.deleteOnExit()
        RandomAccessFile(file, "rw").use { raf ->
            raf.setLength(bytes)
            raf.seek(0)
            raf.write(head)
        }
        return file
    }

    @Test
    fun acceptsRealShapeData() {
        val file = sparseDat(33_107_232L)
        val verdict = IcuData.verify(file)
        assertTrue(verdict.reason, verdict.ok)
        assertEquals(33_107_232L, verdict.sizeBytes)
    }

    @Test
    fun rejectsDataBuiltForOtherIcuVersion() {
        // 这就是「先验证、不匹配就停下来」的那条分支。
        val file = sparseDat(33_107_232L, header(marker = "icudt76l/af.res"))
        val verdict = IcuData.verify(file)
        assertFalse(verdict.ok)
        assertTrue(verdict.reason.contains("icudt78l"))
    }

    @Test
    fun rejectsTruncatedFile() {
        val file = sparseDat(1024)
        val verdict = IcuData.verify(file)
        assertFalse(verdict.ok)
        assertTrue(verdict.reason.contains("太小"))
    }

    @Test
    fun rejectsGoodHeaderButTooShort() {
        // 头对但长度不够：半截下载。长度检查必须独立生效，不能只靠魔数。
        val file = sparseDat(IcuDatHeader.MIN_DATA_BYTES - 1)
        val verdict = IcuData.verify(file)
        assertFalse(verdict.ok)
        assertTrue(verdict.reason.contains("太小"))
    }

    @Test
    fun rejectsBigEndianData() {
        val file = sparseDat(33_107_232L, header(bigEndian = true))
        val verdict = IcuData.verify(file)
        assertFalse(verdict.ok)
        assertTrue(verdict.reason.contains("大端"))
    }

    @Test
    fun rejectsForeignDataFormat() {
        val file = sparseDat(33_107_232L, header(format = "ResB"))
        val verdict = IcuData.verify(file)
        assertFalse(verdict.ok)
        assertTrue(verdict.reason.contains("ResB"))
    }

    @Test
    fun rejectsWideUChar() {
        val file = sparseDat(33_107_232L, header(sizeofUChar = 1))
        val verdict = IcuData.verify(file)
        assertFalse(verdict.ok)
        assertTrue(verdict.reason.contains("UChar"))
    }

    @Test
    fun rejectsMissingFile() {
        val verdict = IcuData.verify(
            File(System.getProperty("java.io.tmpdir"), "icu-not-there-${UUID.randomUUID()}.dat"),
        )
        assertFalse(verdict.ok)
        assertTrue(verdict.reason.contains("不存在"))
    }
}
