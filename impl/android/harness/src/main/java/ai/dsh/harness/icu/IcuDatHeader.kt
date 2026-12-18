// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

package ai.dsh.harness.icu

/**
 * `icudtNNl.dat` 的文件头解析 —— **纯字节操作，不碰 Android**。
 *
 * 为什么要解析而不是只看文件名：ICU 的数据文件与 libnode 是**逐字绑定**的。
 * libnode 里 `InitializeICUDirectory()` 走 `u_setDataDirectory(dir)` + `u_init()`，
 * 数据不对时 `u_init()` 报错、node 以 **9** 退出 —— 我们是 JNI 调 `node::Start`，
 * 等于整个运行时起不来（不是「Intl 退化成 en」，是进程直接死）。
 *
 * ## 真实布局（**和文档里写的不一样，这里按实测钉死**）
 *
 * 拿 `icu4c-78.3-data-bin-l.zip` 里的 `icudt78l.dat`（33 107 232 B）dump 前 40 字节：
 *
 * ```
 * 0000000: 90 00 da 27 14 00 00 00  00 00 02 00 43 6d 6e 44
 * 0000016: 01 00 00 00 03 00 00 00  20 43 6f 70 79 72 69 67
 *          └─┘   └──┘  │  │  │  └──┘  │        "Copyright (C) 2016 …"
 *          hdrSz  magic U  c  u8      dataFormat "CmnD"
 *           144   0xDA27 8  h  ==2
 * ```
 *
 * 也就是 `DataHeader`（ICU `common/udata.cpp`）：
 *
 * | 偏移 | 宽度 | 内容 |
 * |---|---|---|
 * | 0 | u16 LE | `headerSize`（这份是 144；后面是许可注释文字） |
 * | 2 | u8 | `magic1` = `0xDA` |
 * | 3 | u8 | `magic2` = `0x27` |
 * | 4 | 20 字节 | `UDataInfo`：size(2) reserved(2) isBigEndian(1) charset(1) sizeofUChar(1) reserved(1) dataFormat(4) formatVersion(4) dataVersion(4) |
 *
 * **关键更正**：`dataVersion` 在这份文件里是常量 `{3,0,0,0}`（ICU 的
 * `commonDataInfo` 把它写死成「数据格式第 3 版」），**不是** ICU 版本号。
 * `docs/05-limits.md` 里「读 UDataInfo 的 version 必须 78.3」那条设想因此不成立 ——
 * 靠它判断版本会永远失败（`{3,0,0,0}` 不等于 `{78,3,0,0}`）。
 *
 * 版本到底在哪：**在条目名里**。公共数据包是一个索引，条目名形如
 * `icudt78l/af.res`、`icudt78l/agq.res`（实测偏移 34 588 起，连续几百条）。
 * 前缀就是编译期常量 `U_ICUDATA_NAME`，它由「ICU 主版本 + 端序」构成，所以
 * 「文件里出现 `icudt78l/`」等价于「这份数据是为 ICU 78 小端构建的」。
 * 这是设备上唯一能自证的版本凭据，见 [IcuData.verify]。
 */
object IcuDatHeader {

    /** libnode 这份二进制编进去的 ICU 主版本。换 libnode 时**必须**同步改这里。 */
    const val ICU_MAJOR = 78

    /** 完整数据包的次版本：ICU 78.3（只用于展示与日志，数据文件本身不记它）。 */
    const val ICU_MINOR = 3

    /** `.dat` 文件名（ICU 只认这个名字；写错等于没装）。 */
    const val DATA_FILE_NAME = "icudt78l.dat"

    /** `U_ICUDATA_NAME` 在数据包条目里的前缀，形如 `icudt78l/af.res`。 */
    const val NAME_MARKER = "icudt78l/"

    /** `DataHeader` 的两个魔数字节。 */
    val MAGIC_1: Byte = 0xDA.toByte()
    val MAGIC_2: Byte = 0x27.toByte()

    /** common data 的 `dataFormat`。 */
    const val FORMAT_COMMON = "CmnD"

    /** `DataHeader` 固定部分：2（headerSize）+ 2（magic）+ 20（UDataInfo）。 */
    const val MIN_HEADER_BYTES = 24

    /** `headerSize` 的合理上限：正常是 144（含许可注释），给足余量挡垃圾数据。 */
    const val MAX_HEADER_SIZE = 4096

    /** 文件长度的下限（字节）。真值 33 107 232，留一半余量挡住半截文件。 */
    const val MIN_DATA_BYTES = 16L * 1024 * 1024

    /** 校验时要读进内存的前缀字节数（够覆盖条目名索引）。 */
    const val PROBE_BYTES = 256 * 1024

    data class Parsed(
        /** `DataHeader.headerSize`。 */
        val headerSize: Int,
        /** `UDataInfo.size`，这份是 20。 */
        val infoSize: Int,
        val bigEndian: Boolean,
        val charsetFamily: Int,
        val sizeofUChar: Int,
        /** `dataFormat`，正常是 "CmnD"。 */
        val format: String,
        /** `formatVersion`，公共数据固定 `{1,0,0,0}`。 */
        val formatVersion: IntArray,
        /** `dataVersion`，公共数据固定 `{3,0,0,0}` —— **不是** ICU 版本，见类注释。 */
        val dataVersion: IntArray,
    ) {
        val formatVersionText: String get() = versionText(formatVersion)
        val dataVersionText: String get() = versionText(dataVersion)

        private fun versionText(v: IntArray): String =
            "${v.getOrElse(0) { 0 }}.${v.getOrElse(1) { 0 }}." +
                "${v.getOrElse(2) { 0 }}.${v.getOrElse(3) { 0 }}"
    }

    /**
     * 解析 [DataHeader]。**只如实报告读到了什么**（读不出来返回 null），
     * 通过/不通过由 [IcuData.verify] 判断 —— 分开是为了让单测能断言「读对了」，
     * 而不是「恰好没通过」。
     *
     * [head] 可以是文件前缀（≥ [MIN_HEADER_BYTES] 字节即可），不需要整份文件。
     */
    fun parse(head: ByteArray): Parsed? {
        if (head.size < MIN_HEADER_BYTES) return null
        fun u8(at: Int): Int = head[at].toInt() and 0xFF

        if (head[2] != MAGIC_1 || head[3] != MAGIC_2) return null
        val headerSize = u8(0) or (u8(1) shl 8)
        if (headerSize < MIN_HEADER_BYTES || headerSize > MAX_HEADER_SIZE) return null
        // headerSize 声明的头比我们读到的还长时，UDataInfo 仍然在前 24 字节里
        // （它紧跟在 magic 后面），所以不影响解析 —— 只是说明这份文件头带注释。

        val infoSize = u8(4) or (u8(5) shl 8)
        if (infoSize < 20) return null

        val format = String(head, 12, 4, Charsets.US_ASCII)
        return Parsed(
            headerSize = headerSize,
            infoSize = infoSize,
            bigEndian = u8(8) != 0,
            charsetFamily = u8(9),
            sizeofUChar = u8(10),
            format = format,
            formatVersion = intArrayOf(u8(16), u8(17), u8(18), u8(19)),
            dataVersion = intArrayOf(u8(20), u8(21), u8(22), u8(23)),
        )
    }

    /** 前缀里有没有 `icudt78l/…` 条目 —— 即「这份数据是为 ICU 78 小端构建的吗」。 */
    fun hasVersionMarker(prefix: ByteArray): Boolean = indexOf(prefix, NAME_MARKER) >= 0

    fun indexOf(haystack: ByteArray, needle: String): Int {
        val target = needle.toByteArray(Charsets.US_ASCII)
        if (target.isEmpty() || haystack.size < target.size) return -1
        outer@ for (i in 0..(haystack.size - target.size)) {
            for (j in target.indices) {
                if (haystack[i + j] != target[j]) continue@outer
            }
            return i
        }
        return -1
    }
}
