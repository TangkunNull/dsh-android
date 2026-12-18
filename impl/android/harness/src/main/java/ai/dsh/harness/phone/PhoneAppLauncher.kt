// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.phone

import android.content.Context
import android.content.Intent
import android.content.pm.ResolveInfo
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject

/**
 * 应用列表与启动。
 *
 * 只有能通过 `getLaunchIntentForPackage` 起来的应用才进列表：系统里有大量没有
 * 启动入口的包（服务、共享库、overlay），把它们列给模型等于让它对着一个点了
 * 没反应的包名猜。受保护名单里的包**既不返回也不许启动**。
 *
 * Android 11 起有包可见性限制：列别人的启动图标需要 manifest 里声明
 * `<queries>`（harness 的 AndroidManifest 已加 MAIN/LAUNCHER）。没有那条声明时
 * 列表会是空的 —— 空列表不是「这台机器没装应用」，而是「系统不让我看」，所以
 * 这里在列表为空时把原因写进返回值。
 */
object PhoneAppLauncher {

    private const val TAG = "DshPhone"

    /** 列表上限：真实设备 100–250 个启动入口，超过这个数对模型没有增益。 */
    const val MAX_APPS = 250

    data class Entry(val packageName: String, val label: String)

    /**
     * 可启动应用列表（已剔除受保护名单）。
     *
     * @param limit 上限，超出部分截断并置 `truncated=true`。
     */
    fun apps(context: Context, limit: Int = MAX_APPS): JSONObject {
        val manager = context.packageManager
        val intent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        val resolved: List<ResolveInfo> = runCatching {
            manager.queryIntentActivities(intent, 0)
        }.getOrElse { error ->
            Log.w(TAG, "queryIntentActivities failed", error)
            emptyList()
        }
        val protectedApps = PhoneProtectedApps.load(context, PhoneSettings.read(context).protectedApps).toSet()
        val seen = LinkedHashSet<String>()
        val entries = ArrayList<Entry>()
        for (info in resolved) {
            val activity = info.activityInfo ?: continue
            val pkg = activity.packageName ?: continue
            if (pkg.isEmpty() || pkg == context.packageName) continue
            if (pkg in protectedApps) continue
            if (!seen.add(pkg)) continue
            val label = runCatching { info.loadLabel(manager)?.toString() ?: pkg }.getOrDefault(pkg)
            entries.add(Entry(pkg, label))
            if (entries.size >= limit) break
        }
        val arr = JSONArray()
        for (entry in entries) {
            arr.put(JSONObject().put("name", entry.label).put("package", entry.packageName))
        }
        val out = JSONObject()
            .put("apps", arr)
            .put("count", entries.size)
            .put("truncated", entries.size >= limit && resolved.size > entries.size)
            .put("protectedCount", protectedApps.size)
        if (entries.isEmpty()) {
            out.put(
                "note",
                "没有可启动的应用：若系统声明了包可见性限制（Android 11+），宿主需要在 manifest 里声明 MAIN/LAUNCHER 的 <queries>",
            )
        }
        return out
    }

    /**
     * 启动一个应用。
     *
     * [identifier] 可以是包名，也可以是应用显示名（先精确匹配，再忽略大小写）。
     *
     * 受保护校验在**这里再查一次**：用户可能在模型上一次读屏之后、这一次点击之前
     * 把某个包加进名单（本轮还没有设置 UI，但接口已经在，下一轮接审批时这条路径
     * 是热的）。只在列表阶段过滤，等于承认「名单更新之前拿到的包名永久有效」。
     */
    fun open(context: Context, identifier: String): JSONObject {
        val wanted = identifier.trim()
        if (wanted.isEmpty()) {
            throw PhoneActionException("phone-bad-args", "open_app 需要包名或应用名")
        }
        val manager = context.packageManager
        val resolvedPackage = resolvePackage(context, wanted)
            ?: throw PhoneActionException(
                "phone-app-not-found",
                "找不到可启动的应用「$wanted」：先用 phone_apps 看当前能启动哪些（受保护应用不会出现在列表里）",
            )
        if (PhoneProtectedApps.isProtected(context, resolvedPackage)) {
            throw PhoneActionException(
                "phone-app-protected",
                "$resolvedPackage 在受保护名单里，本轮不允许启动（系统设置 / 安装器 / 支付与银行类应用）",
            )
        }
        val launch = manager.getLaunchIntentForPackage(resolvedPackage)
            ?: throw PhoneActionException("phone-app-not-found", "$resolvedPackage 没有启动入口")
        launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        // 兜底：Intent 构造与 startActivity 之间还有一个窗口期，名单可以在这里被改。
        if (PhoneProtectedApps.isProtected(context, resolvedPackage)) {
            throw PhoneActionException("phone-app-protected", "$resolvedPackage 刚被加入受保护名单，已拦截")
        }
        context.startActivity(launch)
        val label = runCatching {
            manager.getApplicationInfo(resolvedPackage, 0).let { manager.getApplicationLabel(it).toString() }
        }.getOrDefault(resolvedPackage)
        return JSONObject().put("package", resolvedPackage).put("name", label)
    }

    /** 包名优先；不是包名（或包名不存在）时按应用名匹配。 */
    private fun resolvePackage(context: Context, wanted: String): String? {
        val manager = context.packageManager
        if (wanted.contains('.')) {
            val exists = runCatching {
                manager.getLaunchIntentForPackage(wanted) != null
            }.getOrDefault(false)
            if (exists) return wanted
        }
        val protectedApps = PhoneProtectedApps.load(context, PhoneSettings.read(context).protectedApps).toSet()
        val intent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        val resolved = runCatching { manager.queryIntentActivities(intent, 0) }.getOrElse { emptyList() }
        var caseInsensitive: String? = null
        for (info in resolved) {
            val activity = info.activityInfo ?: continue
            val pkg = activity.packageName ?: continue
            if (pkg.isEmpty() || pkg == context.packageName || pkg in protectedApps) continue
            val label = runCatching { info.loadLabel(manager)?.toString() ?: "" }.getOrDefault("")
            if (label == wanted) return pkg
            if (caseInsensitive == null && label.equals(wanted, ignoreCase = true)) caseInsensitive = pkg
        }
        if (caseInsensitive != null) return caseInsensitive
        // 最后一种可能：用户/模型给的就是包名，但当前不可见（包可见性）。
        return if (wanted.contains('.') && runCatching {
                manager.getPackageInfo(wanted, 0)
                true
            }.getOrDefault(false)
        ) {
            wanted
        } else {
            null
        }
    }

    /** 只给状态页/诊断用：当前生效的名单数量。 */
    fun protectedCount(context: Context): Int =
        PhoneProtectedApps.load(context, PhoneSettings.read(context).protectedApps).size

    /**
     * 一个包的应用名；**没装**（或读不到）时返回空串。
     *
     * 空串而不是回退成包名：受保护名单的默认值里有工行/建行这类不一定装了的包，
     * 设置页要能把「装在机器上的」和「只写在名单里的」分开显示 —— 回退成包名
     * 会让两者看起来一样。`getApplicationInfo` 对未安装的包抛
     * NameNotFoundException，这里必须吞掉：名单是用户数据，不因为某个包卸载了就报错。
     */
    fun labelOf(context: Context, packageName: String): String {
        if (packageName.isEmpty()) return ""
        val manager = context.packageManager
        return runCatching {
            manager.getApplicationLabel(manager.getApplicationInfo(packageName, 0)).toString()
        }.getOrDefault("")
    }

    /**
     * 把「包名或应用名」解析成包名。
     *
     * 公开出来是给 `virtual_open` 用的：小窗和目标应用启动共用同一套解析规则
     * （包名优先 → 应用名精确 → 忽略大小写）。两处各写一遍必然漂移，
     * 而漂移的表现是「同一个应用在 open_app 能开、在 virtual_open 找不到」。
     */
    fun resolve(context: Context, identifier: String): String? = resolvePackage(context, identifier.trim())
}
