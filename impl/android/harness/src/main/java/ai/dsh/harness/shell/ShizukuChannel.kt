// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.shell

import android.content.ComponentName
import android.content.Context
import android.content.ServiceConnection
import android.content.pm.PackageManager
import android.os.IBinder
import android.os.RemoteException
import android.util.Log
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import rikka.shizuku.Shizuku

/**
 * Shizuku 通道。
 *
 * ## 走 UserService，而不是「在本地起进程」
 *
 * Shizuku 12.x 有 `Shizuku.newProcess(String[], String[], String)`，13.0 删掉了。
 * 现在唯一官方支持的「以 shell 身份跑命令」的方式是把执行器作为 **UserService**
 * 交给 Shizuku 托管：Shizuku 在自己的进程里用反射实例化 [ShellUserService]，
 * 那个进程的 uid 是 shell（或 root）。所以命令的权限来自「谁 new 了它」，
 * 而不是来自我们自己的 uid —— 这正是 `am start --display` 和 `input --display`
 * 需要的东西。
 *
 * 代价是每次冷启动要先 bind 一次（几十毫秒，之后常驻）。所以 [isAvailable] 与
 * [exec] 分开：状态页只问前者。
 *
 * ## 授权
 *
 * `Shizuku.checkSelfPermission()` 返回 `PERMISSION_GRANTED` 才可用。未授权时
 * 由 UI 调 [requestPermission] 弹 Shizuku 自己的确认框；**13.x 不再回调
 * `Activity.onRequestPermissionsResult`**，结果只从
 * [Shizuku.addRequestPermissionResultListener] 来 —— 这一点和网上大量 11.x/12.x
 * 的示例代码不一样，照抄会得到「点了同意但 UI 一直是未授权」。
 */
class ShizukuChannel(context: Context) : ShellChannel {

    private val appContext: Context = context.applicationContext

    override val kind: ShellChannel.Kind = ShellChannel.Kind.SHIZUKU

    @Volatile
    private var service: IShellUserService? = null

    @Volatile
    private var connection: ServiceConnection? = null

    @Volatile
    private var bound: Boolean = false

    private val bindLock = Any()

    override fun isAvailable(): Boolean {
        if (!binderAlive()) return false
        return try {
            Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED
        } catch (e: Throwable) {
            // binder 在两次调用之间死掉会抛，不是异常状态，只是「不可用」。
            Log.d(TAG, "checkSelfPermission failed: ${e.javaClass.simpleName}")
            false
        }
    }

    /** Shizuku 服务本身在不在跑。没装 Shizuku 时也是 false，两者不区分（用户看同一句提示）。 */
    fun binderAlive(): Boolean = try {
        Shizuku.pingBinder()
    } catch (e: Throwable) {
        false
    }

    /** 已经授权过一次、现在是否仍持有权限。未授权时 UI 该显示「授权」按钮。 */
    fun permissionGranted(): Boolean = try {
        binderAlive() && Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED
    } catch (e: Throwable) {
        false
    }

    /**
     * 弹 Shizuku 的授权框。
     *
     * @return 是否真的发出了请求（binder 不在时返回 false，UI 据此提示「先装 Shizuku」）。
     */
    fun requestPermission(requestCode: Int): Boolean {
        if (!binderAlive()) return false
        return try {
            if (permissionGranted()) return true
            Shizuku.requestPermission(requestCode)
            true
        } catch (e: Throwable) {
            Log.w(TAG, "requestPermission failed: ${e.javaClass.simpleName}")
            false
        }
    }

    /** 用户之前拒绝过、系统会展示「不要再问」的理由时，UI 该引导去 Shizuku 应用里手动授权。 */
    fun shouldShowRationale(): Boolean = try {
        binderAlive() && Shizuku.shouldShowRequestPermissionRationale()
    } catch (e: Throwable) {
        false
    }

    override suspend fun exec(cmd: String, timeoutMs: Long): ShellResult {
        val target = ensureService()
        return try {
            runBlockingWithTimeout(
                timeoutMs = timeoutMs + BIND_GUARD_MS,
                tag = "shizuku",
                onTimeout = { ShellResult.timeout(timeoutMs) },
            ) {
                val raw = target.exec(cmd, timeoutMs.toInt())
                ShellResult.fromJson(raw)
            }
        } catch (e: RemoteException) {
            invalidate()
            throw ShellUnavailableException(
                ShellUnavailableException.CODE,
                "Shizuku 连接中断（${e.javaClass.simpleName}）：请确认 Shizuku 仍在运行。${ShellUnavailableException.HINT}",
            )
        }
    }

    /** binder 换了 / 命令抛了之后调用：下一次 exec 重新 bind。 */
    fun invalidate() {
        val oldConnection = connection
        val args = runCatching { buildArgs() }.getOrNull()
        synchronized(bindLock) {
            val wasBound = bound
            bound = false
            service = null
            connection = null
            if (wasBound && oldConnection != null && args != null) {
                runCatching { Shizuku.unbindUserService(args, oldConnection, true) }
            }
        }
    }

    // ── 绑定 ─────────────────────────────────────────────────────────────

    private suspend fun ensureService(): IShellUserService {
        service?.let { if (it.asBinder().isBinderAlive) return it }
        synchronized(bindLock) {
            service?.let { if (it.asBinder().isBinderAlive) return it }
        }
        if (!permissionGranted()) {
            throw ShellUnavailableException(
                ShellUnavailableException.CODE,
                if (binderAlive()) {
                    "Shizuku 已运行但本应用还没有获得授权：在「设置 → 手机助手 → 虚拟屏」里点「授权 Shizuku」"
                } else {
                    "没有检测到 Shizuku 服务：先安装并启动 Shizuku（用无线调试或 root 启动它）。${ShellUnavailableException.HINT}"
                },
            )
        }
        val latch = CountDownLatch(1)
        val conn = object : ServiceConnection {
            override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
                val stub = if (binder == null) null else IShellUserService.Stub.asInterface(binder)
                synchronized(bindLock) {
                    service = stub
                    bound = stub != null
                }
                latch.countDown()
            }

            override fun onServiceDisconnected(name: ComponentName?) {
                Log.i(TAG, "shizuku user service disconnected")
                synchronized(bindLock) {
                    service = null
                    bound = false
                }
            }
        }
        synchronized(bindLock) {
            connection = conn
            bound = true
        }
        // bindUserService 内部要拿主线程的 Handler，必须在主线程调；等连接则不能在主线程等。
        withContext(Dispatchers.Main) {
            try {
                Shizuku.bindUserService(buildArgs(), conn)
            } catch (e: Throwable) {
                synchronized(bindLock) { bound = false; connection = null }
                throw ShellUnavailableException(
                    ShellUnavailableException.CODE,
                    "绑定 Shizuku UserService 失败：${e.message ?: e.javaClass.simpleName}",
                )
            }
        }
        val arrived = withContext(Dispatchers.IO) {
            latch.await(BIND_TIMEOUT_MS, TimeUnit.MILLISECONDS)
        }
        val resolved = synchronized(bindLock) { service }
        if (!arrived || resolved == null) {
            invalidate()
            throw ShellUnavailableException(
                ShellUnavailableException.CODE,
                "Shizuku 没有在 ${BIND_TIMEOUT_MS}ms 内返回 shell 服务：Shizuku 可能被系统冻结，打开 Shizuku 应用后再试",
            )
        }
        return resolved
    }

    /**
     * UserService 的参数。
     *
     * `daemon(false)`：跟随 binder 生死，Shizuku 重启后我们重新 bind 即可；daemon
     * 模式下 Shizuku 会保留进程，但版本号/类变更时会出现「旧类继续跑」的诡异状态。
     * `debuggable(false)`：release 也一致，避免调试版能连、正式版不能连。
     */
    private fun buildArgs(): Shizuku.UserServiceArgs = Shizuku.UserServiceArgs(
        ComponentName(appContext, ShellUserService::class.java),
    )
        .daemon(false)
        .processNameSuffix("shell")
        .debuggable(false)
        .version(SERVICE_VERSION)

    private companion object {
        const val TAG = "DshShell"

        /** UserService 的版本号：[ShellUserService] 的 ABI 变了就 +1，否则 Shizuku 会复用旧实例。 */
        const val SERVICE_VERSION = 1

        /** 首次 bind 的等待上限。冷启动的 Shizuku 进程 fork 需要几百毫秒。 */
        const val BIND_TIMEOUT_MS = 5_000L

        /** 在命令超时之外再给 binder 往返留的余量。 */
        const val BIND_GUARD_MS = 2_000L
    }
}
