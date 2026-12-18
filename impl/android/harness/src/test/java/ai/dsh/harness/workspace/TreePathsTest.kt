// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

package ai.dsh.harness.workspace

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * treeId → 路径的映射表。
 *
 * 这张表就是 [TreePaths] 的规格：左边是 `DocumentsContract.getTreeDocumentId()`
 * 真会给的几种形状（含我们造过的错形状），右边是要么一条绝对路径、要么一个
 * 明确的失败原因码。真机只能验「系统弹框和手点的目录」，验不了这 17 行 ——
 * 所以它们在这里被固定下来。
 */
class TreePathsTest {

    private val primary = "/storage/emulated/0"

    /** 一张已挂载的 SD 卡。键是 `StorageVolume.getUuid()` 的值。 */
    private val volumes = mapOf("1A2B-3C4D" to "/storage/1A2B-3C4D")

    private data class Case(
        val treeId: String,
        val path: String?,
        val reason: String,
    )

    private fun run(cases: List<Case>, primaryRoot: String = primary) {
        for (case in cases) {
            val mapped = TreePaths.map(case.treeId, primaryRoot, volumes)
            assertEquals("treeId 「${case.treeId}」的路径", case.path, mapped.path)
            assertEquals("treeId 「${case.treeId}」的原因码", case.reason, mapped.reason)
            // 失败必须带上原始 treeId —— 界面要能说清「是哪个位置」解析不了。
            assertEquals(case.treeId, mapped.treeId)
            if (case.path == null) assertNull(mapped.path) else assertTrue(mapped.ok)
        }
    }

    @Test
    fun primaryVolumeMapsUnderInternalStorage() {
        run(
            listOf(
                Case("primary:Documents/foo", "$primary/Documents/foo", ""),
                Case("primary:", primary, ""),
                Case("primary:DCIM/Camera", "$primary/DCIM/Camera", ""),
                // 尾斜杠 / 首斜杠：系统一般不带，但带了我们也不能拼出 `//`。
                Case("primary:Documents/foo/", "$primary/Documents/foo", ""),
                Case("primary:/Documents", "$primary/Documents", ""),
                // 大小写：卷标识来自 provider，个别 ROM 会给大写。
                Case("PRIMARY:Documents", "$primary/Documents", ""),
                // 中文/空格/百分号：treeId 已由 DocumentsContract 解码，原样拼。
                Case("primary:我的 项目", "$primary/我的 项目", ""),
            ),
        )
    }

    @Test
    fun homeRootIsTreatedAsInternalStorage() {
        run(
            listOf(
                Case("home:", primary, ""),
                Case("home:Documents/foo", "$primary/Documents/foo", ""),
                Case("HOME:", primary, ""),
            ),
        )
    }

    @Test
    fun sdCardVolumeMatchesByUuid() {
        run(
            listOf(
                Case("1A2B-3C4D:bar", "/storage/1A2B-3C4D/bar", ""),
                Case("1A2B-3C4D:", "/storage/1A2B-3C4D", ""),
                // 小写 UUID：treeId 里偶尔是小写，卷表里是大写。
                Case("1a2b-3c4d:bar", "/storage/1A2B-3C4D/bar", ""),
            ),
        )
    }

    @Test
    fun emptyTreeIdIsInvalid() {
        run(
            listOf(
                Case("", null, TreePaths.REASON_INVALID_PATH),
                Case("   ", null, TreePaths.REASON_INVALID_PATH),
            ),
        )
    }

    @Test
    fun missingVolumeSeparatorIsInvalid() {
        run(
            listOf(
                Case("nocolon", null, TreePaths.REASON_INVALID_PATH),
                Case(":foo", null, TreePaths.REASON_INVALID_PATH),
            ),
        )
    }

    @Test
    fun pathTraversalIsRejected() {
        run(
            listOf(
                Case("primary:../../etc", null, TreePaths.REASON_INVALID_PATH),
                Case("primary:a/../b", null, TreePaths.REASON_INVALID_PATH),
                Case("primary:..", null, TreePaths.REASON_INVALID_PATH),
                // 空路径段（`a//b`）不是合法目录名，拼出来会和真实路径对不上。
                Case("primary:Documents//foo", null, TreePaths.REASON_INVALID_PATH),
            ),
        )
    }

    @Test
    fun unknownVolumesFailWithReason() {
        run(
            listOf(
                // 形状像 UUID 但没挂载（拔掉的卡 / 云盘）。
                Case("9Z9Z-0000:foo", null, TreePaths.REASON_UNKNOWN_VOLUME),
                // SAF 里的「下载」根：DownloadsProvider，不是 ExternalStorageProvider，
                // 换不出文件路径。
                Case("downloads:", null, TreePaths.REASON_UNKNOWN_VOLUME),
                // 网络盘（Drive / SMB 之类）。
                Case("drive:abc", null, TreePaths.REASON_UNKNOWN_VOLUME),
            ),
        )
    }

    @Test
    fun missingPrimaryVolumeFails() {
        // 没有内部存储（极端场景：存储损坏、被卸载）：primary 也不能凭空映射。
        val mapped = TreePaths.map("primary:Documents", "", volumes)
        assertNull(mapped.path)
        assertEquals(TreePaths.REASON_UNKNOWN_VOLUME, mapped.reason)
        assertTrue(mapped.detail.contains("内部存储"))
    }

    @Test
    fun detailExplainsHomeMapping() {
        // 这个分支是「可证伪的猜测」，所以 detail 必须说出来，日志里能看到。
        val mapped = TreePaths.map("home:", primary, volumes)
        assertTrue(mapped.detail.contains("home"))
    }

    @Test
    fun topSegmentOfRelativePath() {
        assertEquals("Documents", TreePaths.topSegment("Documents/foo"))
        assertEquals("DCIM", TreePaths.topSegment("DCIM"))
        assertEquals("", TreePaths.topSegment(""))
    }
}
