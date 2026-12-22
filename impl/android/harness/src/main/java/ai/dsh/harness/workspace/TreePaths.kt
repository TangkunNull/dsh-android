// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

package ai.dsh.harness.workspace

/**
 * SAF 的 treeId → 真实文件路径。
 *
 * ## 为什么需要这一步
 *
 * `ACTION_OPEN_DOCUMENT_TREE` 交回来的是一个 `content://com.android.externalstorage.documents/tree/primary%3ADocuments%2Ffoo`
 * 这样的 URI，DSH 要的是 `/storage/emulated/0/Documents/foo` —— 会话的 `cwd`、
 * 终端的 `cd`、fs 工具、ripgrep 全都要真实路径。Android 没有「URI → path」的
 * 官方 API，能做的只有：把 treeId 里的卷标识换成挂载点，再用 `canRead/canWrite`
 * 证明这个猜测是对的。
 *
 * ## 权限前提（`MANAGE_EXTERNAL_STORAGE`）
 *
 * Android 10 起 scoped storage 下这个映射有前提：用户必须授予全盘文件访问权限
 * （API 30+ 是 `MANAGE_EXTERNAL_STORAGE`，API 28/29 是 WRITE_EXTERNAL_STORAGE
 * 运行时权限 + `requestLegacyExternalStorage=true`）。没有它，映射出来的路径
 * `canRead/canWrite` 不过，调用方会报 `path-unresolvable`。开启入口在宿主
 * （`ai.dsh/host` 的 `allFilesAccess` / `requestAllFilesAccess`）与工作区页面；
 * 本文件仍然是纯函数，只负责把 treeId 换算成路径。
 *
 * ## 这个文件是**纯函数**
 *
 * 没有 `Context`、没有 `DocumentsContract`、没有 `StorageManager`：卷信息由调用方
 * 先取成 `Map<卷标识, 挂载点>` 传进来（见 `MainActivity` 的 `storageVolumes()`）。
 * 于是映射规则可以在 JVM 单测里逐条断言（`TreePathsTest`），不必上真机 ——
 * 真机只能验「系统弹框长什么样」，验不了「`1A2B-3C4D:bar` 会不会映射错」。
 */
object TreePaths {

    /** 内部存储的卷标识。`primary:` 与 `home:` 都是它（见 [map] 的说明）。 */
    const val VOLUME_PRIMARY = "primary"

    /** AOSP 的「主目录」根。手机上没有真正的 home，ExternalStorageProvider 把它指向内部存储。 */
    const val VOLUME_HOME = "home"

    /** 卷没在 `StorageManager` 里出现：可能是网络盘、云盘、或已拔出的卡。 */
    const val REASON_UNKNOWN_VOLUME = "unknown-volume"

    /** treeId 本身不成立（没有卷分隔符、相对段里带 `..`、空串）。 */
    const val REASON_INVALID_PATH = "invalid-path"

    /** 映射出来了，但真实路径 `canRead/canWrite` 不过 —— 那是调用方的检查，不是映射的。 */
    const val REASON_UNRESOLVABLE = "path-unresolvable"

    /**
     * 一次映射的结果。
     *
     * [path] 为 null 表示失败（看 [reason] / [detail]）；不为 null 也**不**代表
     * 一定可用 —— 还要过调用方的 `canRead() && canWrite()`（那是文件系统的事实，
     * 不是字符串推导能得出的）。
     */
    data class Mapped(
        val path: String?,
        /** 原始 treeId，成功失败都带着：失败时界面/日志要能说清是哪个位置。 */
        val treeId: String,
        /** treeId 里的卷段（`primary` / `1A2B-3C4D` / …）。 */
        val volume: String,
        /** treeId 里的相对段（`Documents/foo`），卷根处为空串。 */
        val relative: String,
        /** 失败原因码；成功时为空串。 */
        val reason: String,
        /** 给人看的一句话。成功时也可以有内容（例如「home 按内部存储根处理」）。 */
        val detail: String,
    ) {
        val ok: Boolean get() = path != null
    }

    /**
     * 把 treeId 映射成绝对路径。
     *
     * @param treeId `DocumentsContract.getTreeDocumentId(uri)` 的结果，形如
     *   `primary:Documents/foo`、`primary:`、`1A2B-3C4D:bar`。
     * @param primaryRoot `Environment.getExternalStorageDirectory().absolutePath`，
     *   由调用方传入（这个对象不依赖 Android）。已拔卡/无内部存储时传空串。
     * @param volumes 卷标识 → 挂载点绝对路径。键大小写不敏感（见
     *   [matchVolume]）；`primary` / `home` 由 [primaryRoot] 兜底，不需要出现在这里。
     */
    fun map(treeId: String, primaryRoot: String, volumes: Map<String, String>): Mapped {
        val trimmed = treeId.trim()
        if (trimmed.isEmpty()) {
            return Mapped(null, treeId, "", "", REASON_INVALID_PATH, "系统没有返回目录标识")
        }
        val colon = trimmed.indexOf(':')
        if (colon <= 0) {
            // 卷标识为空（`:foo`）或根本没有分隔符：这不是一个 treeId。
            return Mapped(
                null, treeId, "", "", REASON_INVALID_PATH,
                "目录标识「$trimmed」不是「卷:相对路径」的形式",
            )
        }
        val volume = trimmed.substring(0, colon)
        val rawRelative = trimmed.substring(colon + 1)

        // 相对段：去掉首尾斜杠，逐段检查。`..` 必须挡 —— 拼出来的路径会跑出
        // 选中的目录（用户在系统选择器里点头上的目录，却让我们写到别处）。
        val relative = rawRelative.trim('/')
        if (relative.isNotEmpty()) {
            val segments = relative.split('/')
            if (segments.any { it == ".." }) {
                return Mapped(
                    null, treeId, volume, relative, REASON_INVALID_PATH,
                    "目录标识里含「..」，拒绝映射到选中目录之外",
                )
            }
            if (segments.any { it.isEmpty() }) {
                return Mapped(
                    null, treeId, volume, relative, REASON_INVALID_PATH,
                    "目录标识里含空路径段",
                )
            }
        }

        val root = when {
            volume.equals(VOLUME_PRIMARY, ignoreCase = true) -> {
                if (primaryRoot.isBlank()) {
                    return Mapped(
                        null, treeId, volume, relative, REASON_UNKNOWN_VOLUME,
                        "这台设备没有可用的内部存储",
                    )
                }
                primaryRoot
            }
            // `home` 是 AOSP ExternalStorageProvider 的「主目录」根。手机上没有
            // 真正的 home 目录，它指向内部存储；拼出来的路径仍然要过调用方的
            // canRead/canWrite，所以这里按内部存储根处理是**可证伪**的猜测，
            // 而不是一个必须正确的前提。
            volume.equals(VOLUME_HOME, ignoreCase = true) -> {
                if (primaryRoot.isBlank()) {
                    return Mapped(
                        null, treeId, volume, relative, REASON_UNKNOWN_VOLUME,
                        "这台设备没有可用的内部存储",
                    )
                }
                primaryRoot
            }
            else -> matchVolume(volumes, volume) ?: return Mapped(
                null, treeId, volume, relative, REASON_UNKNOWN_VOLUME,
                "找不到卷「$volume」的挂载点（网络盘 / 云盘 / 已移除的存储卡都不行）",
            )
        }

        val base = root.trimEnd('/')
        if (base.isEmpty()) {
            // 挂载点是 "/"（理论上只有 root 才有），拼出来会变成相对路径。
            return Mapped(null, treeId, volume, relative, REASON_INVALID_PATH, "挂载点无效：$root")
        }
        val path = if (relative.isEmpty()) base else "$base/$relative"
        val detail = when {
            volume.equals(VOLUME_HOME, ignoreCase = true) -> "home 根按内部存储根（$base）处理"
            else -> ""
        }
        return Mapped(path, treeId, volume, relative, "", detail)
    }

    /**
     * 卷标识 → 挂载点。**大小写不敏感**：`StorageManager` 给的 UUID 是大写
     * （`1A2B-3C4D`），而个别 ROM 在 treeId 里给小写（`1a2b-3c4d`）。
     *
     * 这里不做「`/storage/<uuid>` 一定存在」的兜底：那是文件系统的事实，
     * 由调用方在拼 `volumes` 时判断（`StorageVolume.getDirectory()` 在 API < 30
     * 是 null，那时只能在 Activity 侧按约定路径试一下），本对象保持纯函数。
     */
    private fun matchVolume(volumes: Map<String, String>, volume: String): String? {
        volumes[volume]?.let { if (it.isNotBlank()) return it }
        for ((key, value) in volumes) {
            if (key.equals(volume, ignoreCase = true) && value.isNotBlank()) return value
        }
        return null
    }

    /** 相对段的第一层目录名（界面/日志用）。卷根处返回空串。 */
    fun topSegment(relative: String): String = relative.split('/').firstOrNull { it.isNotEmpty() } ?: ""
}
