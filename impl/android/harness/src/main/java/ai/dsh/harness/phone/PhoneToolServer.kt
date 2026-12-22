// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.phone

import android.content.Context
import android.os.Build
import android.os.Process
import android.util.Log
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketException
import java.security.MessageDigest
import java.security.SecureRandom
import ai.dsh.harness.shell.ShellUnavailableException
import ai.dsh.harness.virtual.VirtualScreen
import ai.dsh.harness.virtual.VirtualScreenException
import ai.dsh.harness.virtual.VirtualScreenManager
import java.util.Base64
import java.util.Locale
import java.util.concurrent.Executors
import kotlinx.coroutines.runBlocking
import org.json.JSONObject

/**
 * 本地工具服务：Node 侧（`:harness` 进程里的 libnode）通过 HTTP 调到这里。
 *
 * ## 为什么是 TCP 而不是 Binder / 共享内存
 *
 * 调用方是跑在另一个进程里的 libnode，它只有 Node 的标准库；TCP + JSON 是唯一
 * 不需要 native 代码、不需要 AIDL、也不需要给 Node 侧加 addon 的通道。既有的
 * 运行时桥（`harness.sock`）用的是 Unix domain socket，Node 侧有 unix: 支持，
 * 但那条链路已经承载了完整会话协议 —— 往里塞第二套语义会让「谁在读这个 socket」
 * 变成两件事。独立端口、独立 token、独立文件，互不影响。
 *
 * ## 鉴权
 *
 * 绑 127.0.0.1 只能挡住别的设备，挡不住同机其他 App —— 任何应用都能连
 * `127.0.0.1:<port>`。所以每个进程启动时生成 32 字节随机 token，端点文件
 * `filesDir/phone.endpoint.json`（0600）只给本 App 读；请求必须带
 * `Authorization: Bearer <token>`。token 不写日志、不进错误消息。
 *
 * 鉴权失败一律 401 + `{"ok":false,"error":{"code":"unauthorized"}}`，不区分
 * 「没带」「带错」：给攻击者的信息越少越好。Node 侧把它映射成 `phone-unavailable`
 * 并提示「运行时可能重启过」—— 那是这个错误在实践中的唯一成因。
 *
 * ## 生命周期
 *
 * 跟着 [PhoneToolService] 起停（而后者由 `HarnessService` 起停）。`enabled=false`
 * 时**服务仍然在跑**：它要能回答 `phone-not-enabled`，否则模型看到的是「连不上」，
 * 会去猜端口/token，而不是去看设置页的开关。
 */
object PhoneToolServer {

    const val ENDPOINT_NAME = "phone.endpoint.json"

    private const val TAG = "DshPhone"
    private const val PROTO = 1
    private const val MAX_HEADER_BYTES = 16 * 1024
    private const val MAX_BODY_BYTES = 1 shl 20 // 1 MiB：setText 的极限远低于这个数
    private const val PATH = "/tools/call"

    /** 单请求单响应，连接不复用 —— Node 侧每次调用新建一条，20s 超时。 */
    private const val SOCKET_TIMEOUT_MS = 25_000

    /** 悬浮条在一次动作结束后继续停留的时间（用户要看得清刚才发生了什么）。 */
    private const val OVERLAY_HOLD_MS = 2_000L

    /** 用户按「停止」后的静默窗口，见 [stoppedAt]。 */
    private const val STOP_WINDOW_MS = 60_000L

    /** 只读工具：不加悬浮条、不受「停止」影响。与 src/phone/approval.mjs 对齐。 */
    private val READ_ONLY_TOOLS = setOf("screen", "apps", "foreground", "screenshot", "virtual_screen")

    /** 悬浮条上的动作名。短、动词开头 —— 它是在 40dp 高的胶囊里显示的。 */
    private val ACTION_LABELS = mapOf(
        "tap" to "点击",
        "swipe" to "滑动",
        "text" to "输入文本",
        "key" to "按键",
        "open_app" to "打开应用",
        "virtual_open" to "打开小窗",
        "virtual_close" to "关闭小窗",
        "virtual_tap" to "小窗点击",
        "virtual_swipe" to "小窗滑动",
        "virtual_text" to "小窗输入",
        "virtual_key" to "小窗按键",
    )

    /** `input text` 白名单判断（与 VirtualScreen 共用同一张表，避免两处漂移）。 */
    private fun hasOnlyShellSafeChars(text: String): Boolean = VirtualScreen.isShellSafe(text)

    private val io = Executors.newCachedThreadPool { r ->
        Thread(r, "dsh-phone-io").apply { isDaemon = true }
    }

    @Volatile
    private var serverSocket: ServerSocket? = null

    @Volatile
    private var acceptThread: Thread? = null

    @Volatile
    private var token: String = ""

    @Volatile
    private var port: Int = -1

    private var appContext: Context? = null

    fun isRunning(): Boolean = serverSocket?.isClosed == false

    fun endpointFile(context: Context): File = File(context.filesDir, ENDPOINT_NAME)

    /**
     * 启动。幂等：已经在跑就**重写一次端点文件**然后返回 true。
     *
     * 重写不是多余的：端点文件会被另一个进程删掉 —— `HarnessService
     * .cleanStaleArtifacts()` 在每次启动时清残留（含上一轮的 token），而工具服务
     * 可能早已由无障碍服务拉起来了。只做「已经在跑就直接返回」的话，这次清理
     * 之后没人把文件写回去，Node 侧读到的就是「未启用」。端口与 token 不变，
     * 重写只是让文件重新存在。
     */
    @Synchronized
    fun start(context: Context): Boolean {
        val app = context.applicationContext
        appContext = app
        // 「停止」按钮的回调。绑在 start() 而不是 dispatch 里：悬浮条可能由别的
        // 入口先创建（用户在上一次操作里看到过），那时没有回调就等于按了没反应。
        PhoneOverlays.of(app).onStop = { requestStop() }
        if (isRunning()) {
            writeEndpoint(app)
            return true
        }
        val socket = try {
            // port=0 让内核挑一个空闲端口：写死一个数会和「第二次启动/另一个实例」
            // 撞车，而端口本来就只有本进程知道（端点文件里写着）。
            ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        } catch (e: IOException) {
            Log.w(TAG, "cannot bind phone tool server", e)
            return false
        }
        val secret = randomHex(32)
        token = secret
        port = socket.localPort
        serverSocket = socket
        if (!writeEndpoint(app)) {
            Log.w(TAG, "cannot write ${ENDPOINT_NAME}; stopping the tool server")
            stop(app)
            return false
        }
        acceptThread = Thread({ acceptLoop(socket) }, "dsh-phone-accept").apply {
            isDaemon = true
            start()
        }
        Log.i(TAG, "phone tool server listening on 127.0.0.1:$port pid=${Process.myPid()}")
        return true
    }

    @Synchronized
    fun stop(context: Context? = null) {
        runCatching { serverSocket?.close() }
        serverSocket = null
        acceptThread = null
        token = ""
        port = -1
        stoppedAt = 0L
        val ctx = context?.applicationContext ?: appContext
        PhoneOverlays.hideIfAny()
        if (ctx != null) {
            runCatching { endpointFile(ctx).delete() }
        }
        Log.i(TAG, "phone tool server stopped")
    }

    // ── 端点文件 ─────────────────────────────────────────────────────────

    /**
     * `{port, token, pid}` 原子落盘 + 0600。
     *
     * 为什么不把 token 通过环境变量传给 Node：Node 进程是我们自己起的，环境变量
     * 也行得通，但那份环境会被插件/子进程继承（bash 工具一跑 `env` 就把 token
     * 打进了会话记录）。文件只有本 App 能读，且不进任何子进程的环境。
     */
    private fun writeEndpoint(context: Context): Boolean {
        return try {
            val json = JSONObject()
                .put("port", port)
                .put("token", token)
                .put("pid", Process.myPid())
                .put("proto", PROTO)
            val target = endpointFile(context)
            val tmp = File(target.parentFile, "$ENDPOINT_NAME.tmp")
            tmp.writeText(json.toString())
            PhoneSettings.privatePermissions(tmp)
            if (!tmp.renameTo(target)) {
                target.delete()
                if (!tmp.renameTo(target)) throw IOException("cannot replace ${target.absolutePath}")
            }
            PhoneSettings.privatePermissions(target)
            true
        } catch (e: Exception) {
            Log.w(TAG, "cannot write phone endpoint", e)
            false
        }
    }

    // ── 连接循环 ─────────────────────────────────────────────────────────

    private fun acceptLoop(socket: ServerSocket) {
        while (!socket.isClosed) {
            val client = try {
                socket.accept()
            } catch (e: SocketException) {
                break // stop() 关掉了监听套接字
            } catch (e: IOException) {
                Log.w(TAG, "accept failed", e)
                continue
            }
            io.execute { serve(client) }
        }
    }

    private fun serve(client: Socket) {
        try {
            client.soTimeout = SOCKET_TIMEOUT_MS
            val input = BufferedInputStream(client.getInputStream())
            val output = client.getOutputStream()
            val request = try {
                readRequest(input)
            } catch (e: IOException) {
                writeResponse(output, Response(400, errorBody("bad-request", "无法解析请求：${e.message}")))
                return
            }
            if (request == null) {
                writeResponse(output, Response(400, errorBody("bad-request", "空的 HTTP 请求")))
                return
            }
            val response = when {
                request.method != "POST" -> Response(405, errorBody("method-not-allowed", "只支持 POST $PATH"))
                request.path != PATH -> Response(404, errorBody("not-found", "未知路径 ${request.path}"))
                !authorized(request) -> Response(401, errorBody("unauthorized", "token 不匹配"))
                else -> dispatch(request)
            }
            writeResponse(output, response)
        } catch (e: Exception) {
            Log.w(TAG, "request failed", e)
        } finally {
            runCatching { client.close() }
        }
    }

    /** 常量时间比较，避免按前缀猜测 token。 */
    private fun authorized(request: Request): Boolean {
        val expected = token
        if (expected.isEmpty()) return false
        val header = request.headers["authorization"] ?: return false
        val prefix = "bearer "
        if (!header.lowercase(Locale.US).startsWith(prefix)) return false
        val presented = header.substring(prefix.length).trim()
        val a = presented.toByteArray(Charsets.UTF_8)
        val b = expected.toByteArray(Charsets.UTF_8)
        return a.size == b.size && MessageDigest.isEqual(a, b)
    }

    private class Request(
        val method: String,
        val path: String,
        val headers: Map<String, String>,
        val body: String,
    )

    private class Response(val status: Int, val json: JSONObject)

    /**
     * 手写 HTTP/1.1 解析：只读到 `\r\n\r\n` 为止，body 按 Content-Length 精确读。
     *
     * 不用 BufferedReader.readLine()：它会预读缓冲区，body 的前几十字节会被
     * 吞进 reader 里，后面按长度读就永远差一截 —— 这是手写 HTTP 服务最经典的坑。
     */
    private fun readRequest(input: InputStream): Request? {
        val headerBytes = ByteArrayOutputStream()
        var matched = 0
        while (true) {
            val b = input.read()
            if (b < 0) return null
            headerBytes.write(b)
            matched = when {
                matched == 0 && b == '\r'.code -> 1
                matched == 1 && b == '\n'.code -> 2
                matched == 2 && b == '\r'.code -> 3
                matched == 3 && b == '\n'.code -> 4
                b == '\r'.code -> 1
                else -> 0
            }
            if (matched == 4) break
            if (headerBytes.size() > MAX_HEADER_BYTES) {
                throw IOException("请求头超过 $MAX_HEADER_BYTES 字节")
            }
        }
        val headerText = headerBytes.toString("UTF-8")
        val lines = headerText.split("\r\n").filter { it.isNotEmpty() }
        if (lines.isEmpty()) return null
        val requestLine = lines[0].split(" ")
        if (requestLine.size < 3) throw IOException("请求行不合法：${lines[0]}")
        val headers = LinkedHashMap<String, String>()
        for (line in lines.drop(1)) {
            val colon = line.indexOf(':')
            if (colon <= 0) continue
            headers[line.substring(0, colon).trim().lowercase(Locale.US)] = line.substring(colon + 1).trim()
        }
        val length = headers["content-length"]?.toIntOrNull() ?: 0
        if (length < 0 || length > MAX_BODY_BYTES) throw IOException("body 长度不合法：$length")
        val body = ByteArray(length)
        var read = 0
        while (read < length) {
            val n = input.read(body, read, length - read)
            if (n < 0) throw IOException("body 未读满（$read/$length）")
            read += n
        }
        return Request(requestLine[0].uppercase(Locale.US), requestLine[1], headers, String(body, Charsets.UTF_8))
    }

    private fun writeResponse(output: OutputStream, response: Response) {
        val payload = response.json.toString().toByteArray(Charsets.UTF_8)
        val head = buildString {
            append("HTTP/1.1 ${response.status} ${statusText(response.status)}\r\n")
            append("Content-Type: application/json; charset=utf-8\r\n")
            append("Content-Length: ${payload.size}\r\n")
            append("Connection: close\r\n")
            append("\r\n")
        }.toByteArray(Charsets.US_ASCII)
        output.write(head)
        output.write(payload)
        output.flush()
    }

    private fun statusText(status: Int): String = when (status) {
        200 -> "OK"
        400 -> "Bad Request"
        401 -> "Unauthorized"
        404 -> "Not Found"
        405 -> "Method Not Allowed"
        else -> "Internal Server Error"
    }

    // ── 工具分发 ─────────────────────────────────────────────────────────

    private fun dispatch(request: Request): Response {
        val context = appContext ?: return Response(500, errorBody("phone-unavailable", "服务没有绑定 Context"))
        val body = try {
            JSONObject(request.body)
        } catch (e: Exception) {
            return Response(400, errorBody("bad-request", "body 不是 JSON 对象：${e.message}"))
        }
        val tool = body.optString("tool", "")
        val args = body.optJSONObject("args") ?: JSONObject()
        if (tool.isEmpty()) return Response(400, errorBody("bad-request", "缺少 tool 字段"))

        val settings = PhoneSettings.read(context)
        // 总开关对**所有**工具生效，包括 virtual_*。虚拟屏不需要无障碍（它走 shell），
        // 但它同样是「让模型操作这台手机」，所以不能绕开这个开关。
        if (!settings.enabled) {
            return fail(tool, "phone-not-enabled", "手机助手总开关未打开：请在「设置 → 手机助手」里打开后再试")
        }
        // 用户点了悬浮条上的「停止」：本轮到此为止。
        //
        // 只拦**状态变更类**动作：读屏 / 截图 / 列应用照旧。用户按停止的意图是
        // 「别再动我的手机」，不是「你失明吧」—— 把它当成全局禁用会逼用户去关总开关。
        if (isStateChanging(tool) && isStopRequested()) {
            return fail(
                tool,
                "phone-stopped",
                "用户刚刚按了悬浮条上的「停止」，本轮操作已经结束：不要重试同一个动作，"
                    + "把已经做到哪一步告诉用户，等新指令。"
                    + "（若用户明确要求继续，${STOP_WINDOW_MS / 1000} 秒后再发起调用即可）",
            )
        }
        // 悬浮条：动作前显示/刷新，动作结束后保持 2 秒再淡出（见 endOverlay）。
        val overlayError = beginOverlay(context, settings, tool, args)
        return try {
            val data = callTool(context, tool, args, settings)
            if (overlayError != null) data.put("overlay", overlayError)
            Response(200, JSONObject().put("ok", true).put("tool", tool).put("data", data))
        } catch (e: PhoneActionException) {
            fail(tool, e.code, e.message)
        } catch (e: VirtualScreenException) {
            // 虚拟屏的错误码（virtual-not-open / virtual-launch-failed / …）直接透传：
            // 它们都带着可执行的中文说明，归并成一个大类反而让模型无从下手。
            fail(tool, e.code, e.message ?: "虚拟屏操作失败")
        } catch (e: PhoneImeException) {
            // ime-unavailable / ime-switch-failed / ime-commit-timeout 都是可行动的：
            // 归并成 phone-unavailable 会让用户以为「运行时坏了」，实际只是没启用输入法。
            fail(tool, e.code, e.message ?: "输入法提交失败")
        } catch (e: ScreenCaptureException) {
            // projection-denied / projection-timeout / projection-failed … 原样透传：
            // 这些码决定模型下一步（停下来问用户 / 提示重试 / 换档位）。之前落到
            // 泛化 catch 里变成 phone-unavailable，用户看到的是一句无从下手的
            // 「执行 screenshot 时出错」。
            fail(tool, e.code, e.message)
        } catch (e: ShellUnavailableException) {
            fail(tool, e.code, e.message ?: "没有可用的 shell 通道")
        } catch (e: Exception) {
            Log.w(TAG, "tool $tool failed", e)
            fail(tool, "phone-unavailable", "执行 $tool 时出错：${e.javaClass.simpleName}: ${e.message}")
        } finally {
            endOverlay()
        }
    }

    private fun callTool(
        context: Context,
        tool: String,
        args: JSONObject,
        settings: PhoneSettings.Snapshot,
    ): JSONObject = when (tool) {
        "screen" -> {
            val data = requireService().screen()
            // 确认档位随读屏返回：模型据此决定「要不要先问」。本轮不做中断式审批，
            // 所以这里是**唯一**让它知道档位的地方（见 README 的 v1 边界）。
            data.put("confirm", settings.confirm)
            data.put("screenshotMode", settings.screenshotMode)
            data.put("projectionSession", ScreenCaptureManager.isSessionActive())
            data.put("a11y", true)
            data.put("protectedCount", settings.protectedApps.size)
            data
        }
        "tap" -> {
            val x = requireNumber(args, "x")
            val y = requireNumber(args, "y")
            requireService().tap(x, y)
            JSONObject().put("x", x).put("y", y)
        }
        "swipe" -> {
            // 两种形状都收：`{from:{x,y},to:{x,y}}`（工具 schema）与扁平 `x1..y2`
            // （直接 curl 调试时更省事）。schema 那一侧只发嵌套的。
            val from = args.optJSONObject("from")
            val to = args.optJSONObject("to")
            val x1 = if (from != null) requireNumber(from, "x") else requireNumber(args, "x1")
            val y1 = if (from != null) requireNumber(from, "y") else requireNumber(args, "y1")
            val x2 = if (to != null) requireNumber(to, "x") else requireNumber(args, "x2")
            val y2 = if (to != null) requireNumber(to, "y") else requireNumber(args, "y2")
            val duration = args.optInt("durationMs", 300)
            requireService().swipe(x1, y1, x2, y2, duration)
            JSONObject()
                .put("from", JSONObject().put("x", x1).put("y", y1))
                .put("to", JSONObject().put("x", x2).put("y", y2))
                .put("durationMs", duration.coerceIn(20, 10_000))
        }
        "text" -> {
            val text = args.optString("text", "")
            if (text.isEmpty()) throw PhoneActionException("phone-bad-args", "text 不能为空")
            // ASCII → 无障碍 ACTION_SET_TEXT：一步到位、不切输入法、没有闪烁。
            if (hasOnlyShellSafeChars(text)) {
                requireService().setText(text)
                JSONObject().put("length", text.length).put("via", "accessibility")
            } else {
                // 中文/emoji/引号类：ACTION_SET_TEXT 本身支持 Unicode，先试它
                // （大多数输入框接受）；被拒才切输入法。反过来「非 ASCII 一律切
                // 输入法」会让每个中文请求都闪一次键盘，且强依赖用户装了我们的 IME。
                val direct = runCatching { requireService().setText(text) }
                if (direct.isSuccess) {
                    JSONObject().put("length", text.length).put("via", "accessibility")
                } else {
                    // callTool 是同步的（HTTP 工作线程），输入法提交是 suspend 的。
                    val result = runBlocking { PhoneIme.commit(context, text) }
                    result.put("length", text.length)
                    // 两条路都失败时，模型需要知道「无障碍那条也不行」，否则它会以为
                    // 只要再点一次输入框就能成。
                    result.put("accessibilityError", direct.exceptionOrNull()?.message ?: "")
                }
            }
        }
        "key" -> requireService().key(args.optString("key", ""))
        "screenshot" -> when (ScreenshotPlanner.resolve(settings.screenshotMode, Build.VERSION.SDK_INT)) {
            // 无障碍截图：API 30+ 不需要任何弹窗，这也是默认档位。
            // ROM 裁掉 takeScreenshot 时（API≥30 也会发生）回退到会话投影。
            ScreenshotPlanner.Target.A11Y -> screenshotA11yOrFallback(context)

            // API<30 的 a11y 档位会落到这里：自动发起/复用 MediaProjection 会话。
            // 第一次弹一次系统录屏授权，允许后保持到用户停止。
            ScreenshotPlanner.Target.PROJECTION_SESSION ->
                if (settings.screenshotMode == PhoneSettings.SHOT_PROJECTION_SESSION) {
                    // 授权一次保持到用户停止。没授权过时给 projection-session-inactive，
                    // 消息里带「去哪里点授权」—— 模型据此提示用户，而不是反复重试。
                    captureFrameJson(
                        ScreenCaptureManager.captureSessionFrame(),
                        settings.screenshotMode,
                    )
                } else {
                    screenshotViaProjectionSession(context)
                }

            // 每次都要一次系统录屏授权：授权 → 前台服务 → projection → 抓一帧 → 释放。
            ScreenshotPlanner.Target.PROJECTION_EACH -> captureFrameJson(
                ScreenCaptureManager.captureOnce(context),
                settings.screenshotMode,
            )

            null -> throw PhoneActionException(
                "phone-screenshot-mode-unknown",
                "未知的截图方式（${settings.screenshotMode}）：到「设置 → 手机助手 → 截图方式」重选一次",
            )
        }
        // 轻量的一次状态查询：审批文案要带「当前前台包名」，而读整棵树太贵。
        // 无障碍没开时返回空串（审批仍然可以做，只是文案少一项）。
        "foreground" -> JSONObject().put(
            "package",
            if (PhoneAccessibilityService.isConnected()) requireService().foregroundPackage() else "",
        )
        "open_app" -> PhoneAppLauncher.open(context, args.optString("app", ""))
        "apps" -> PhoneAppLauncher.apps(context)

        // ── 虚拟屏 ─────────────────────────────────────────────────────────
        //
        // 这六个工具全部依赖 shell 通道（Shizuku 或无线调试）。没有通道时
        // ShellChannelRegistry.exec 会抛 phone-shell-unavailable，并在消息里带上
        // 「去设置里配置」的指引 —— 这是平台限制，不是本轮没做完，所以不假装能用。

        "virtual_open" -> {
            val identifier = args.optString("app", "").trim()
            if (identifier.isEmpty()) {
                throw PhoneActionException("phone-bad-args", "virtual_open 需要 app（包名或应用名）")
            }
            val pkg = PhoneAppLauncher.resolve(context, identifier)
                ?: throw PhoneActionException(
                    "phone-app-not-found",
                    "找不到可启动的应用「$identifier」：先用 phone_apps 看当前能启动哪些（受保护应用不在列表里）",
                )
            val width = args.optInt("width", VirtualScreenManager.DEFAULT_WIDTH)
            val height = args.optInt("height", VirtualScreenManager.DEFAULT_HEIGHT)
            val dpi = args.optInt("dpi", VirtualScreenManager.DEFAULT_DPI)
            runBlocking {
                val screen = VirtualScreenManager.open(context, pkg, width, height, dpi)
                JSONObject()
                    .put("package", screen.packageName)
                    .put("displayId", screen.displayId)
                    .put("width", screen.width)
                    .put("height", screen.height)
                    .put("dpi", screen.dpi)
                    .put("displayPath", if (screen.publicDisplay) "public" else "private")
                    .put("hasFrame", screen.hasFrame())
                    .put("diagnostics", JSONObject(VirtualScreenManager.diagnostics()))
                    .put(
                        "note",
                        "小窗已打开。坐标一律以本返回的 width/height 为基准（左上角原点）；"
                            + "动手前先调 virtual_screen 看一眼画面。displayPath=private 时可能只有黑帧。",
                    )
            }
        }

        "virtual_close" -> {
            val had = VirtualScreenManager.current() != null
            VirtualScreenManager.close()
            JSONObject().put("closed", true).put("wasOpen", had)
        }

        "virtual_screen" -> {
            val screen = VirtualScreenManager.current()
                ?: throw PhoneActionException(
                    "virtual-not-open",
                    "当前没有小窗：先调 virtual_open 打开一个应用，再读画面",
                )
            val png = screen.capturePng()
                ?: throw PhoneActionException(
                    "virtual-no-frame",
                    "小窗还没有画出第一帧：应用可能还在启动，或私有虚拟屏没有内容。等 1~2 秒再试；"
                        + "若一直如此，说明这台设备拒绝 PUBLIC 虚拟屏，需要改用 Shizuku 通道",
                )
            // 前台包名：模型据此判断刚才那一下点对了没有（应用可能自己跳了页面/跳到别的应用）。
            val foreground = runBlocking { VirtualScreenManager.foregroundPackage(context) }
            JSONObject()
                .put("package", screen.packageName)
                .put("displayId", screen.displayId)
                .put("width", screen.width)
                .put("height", screen.height)
                .put("displayPath", if (screen.publicDisplay) "public" else "private")
                .put("foreground", foreground)
                .put("dataBase64", Base64.getEncoder().encodeToString(png))
                .put("bytes", png.size)
                .put("mediaType", "image/png")
        }

        "virtual_tap" -> {
            val screen = requireVirtualScreen()
            val x = requireNumber(args, "x")
            val y = requireNumber(args, "y")
            runBlocking { screen.tap(x, y) }
            JSONObject().put("x", x.toInt()).put("y", y.toInt()).put("displayId", screen.displayId)
        }

        "virtual_swipe" -> {
            val screen = requireVirtualScreen()
            val from = args.optJSONObject("from")
            val to = args.optJSONObject("to")
            val x1 = if (from != null) requireNumber(from, "x") else requireNumber(args, "x1")
            val y1 = if (from != null) requireNumber(from, "y") else requireNumber(args, "y1")
            val x2 = if (to != null) requireNumber(to, "x") else requireNumber(args, "x2")
            val y2 = if (to != null) requireNumber(to, "y") else requireNumber(args, "y2")
            val duration = args.optInt("durationMs", 300)
            runBlocking { screen.swipe(x1, y1, x2, y2, duration) }
            JSONObject()
                .put("from", JSONObject().put("x", x1.toInt()).put("y", y1.toInt()))
                .put("to", JSONObject().put("x", x2.toInt()).put("y", y2.toInt()))
                .put("durationMs", duration.coerceIn(20, 10_000))
                .put("displayId", screen.displayId)
        }

        "virtual_text" -> {
            val screen = requireVirtualScreen()
            val text = args.optString("text", "")
            if (text.isEmpty()) throw PhoneActionException("phone-bad-args", "text 不能为空")
            if (VirtualScreen.isShellSafe(text)) {
                // 快路径：`input --display <id> text '...'`，无输入法切换、无闪烁。
                runBlocking { screen.text(text) }
                JSONObject()
                    .put("length", text.length)
                    .put("displayId", screen.displayId)
                    .put("via", "shell")
            } else {
                // 中文/emoji/引号类：`input text` 走 KeyCharacterMap，送不进去。
                // 改走 DSH 输入法（切过去 → 广播提交 → 切回）。
                val result = runBlocking { PhoneIme.commit(context, text) }
                result
                    .put("displayId", screen.displayId)
                    .put(
                        "note",
                        "文本由 DSH 输入法提交到**当前获得焦点**的输入框。小窗没有拿到输入焦点时，"
                            + "提交会落到主屏的同名焦点上 —— 返回 ime-commit-timeout 就先在小窗里点一下输入框。",
                    )
            }
        }

        "virtual_key" -> {
            val screen = requireVirtualScreen()
            val key = args.optString("key", "")
            runBlocking { screen.key(key) }
            JSONObject().put("key", key).put("displayId", screen.displayId)
        }
        else -> throw PhoneActionException(
            "phone-unknown-tool",
            "未知工具 $tool：支持 screen / tap / swipe / text / key / screenshot / open_app / apps / foreground，"
                + "以及虚拟屏的 virtual_open / virtual_close / virtual_screen / virtual_tap / virtual_swipe / virtual_text / virtual_key",
        )
    }

    /**
     * 无障碍截图；旧系统 / 没有 takeScreenshot 的 ROM 自动回退到会话投影。
     *
     * 只有 `phone-screenshot-unsupported` 才回退：拒绝 / 超时 / 解码失败说明
     * 无障碍是有能力的、只是这次没成，换成投影会把真正的原因藏起来。
     */
    private fun screenshotA11yOrFallback(context: Context): JSONObject {
        return try {
            requireService().screenshotPngBase64()
        } catch (e: PhoneActionException) {
            if (!ScreenshotPlanner.shouldFallbackToProjection(e.code)) throw e
            screenshotViaProjectionSession(context)
        }
    }

    /**
     * 自动走「保持录屏授权」的会话链路：没有活跃会话就先发起一次授权。
     *
     * 第一次调用会弹一次系统录屏授权（[ScreenCaptureManager.requestConsent] 用
     * Application 上下文 + `FLAG_ACTIVITY_NEW_TASK` 拉起透明的
     * `ScreenCaptureActivity`，所以从工具服务——不是 Activity——也能弹），用户允许后
     * 会话保持到「停止授权」或进程结束；之后的 screenshot 直接抓帧，不再弹窗。
     *
     * 用户拒绝 / 超时由 [ScreenCaptureManager] 抛结构化错误（projection-denied /
     * projection-timeout），这里不吞。
     */
    private fun screenshotViaProjectionSession(context: Context): JSONObject {
        if (!ScreenCaptureManager.isSessionActive()) {
            // 授权等待预算 12s：Node 侧 phone_screenshot 单次调用超时是 25s，原生还要
            // 留出前台服务启动（≤5s）与首帧预热（≤8s）的余量。给 60s 的话调用方早已
            // 超时断开，模型看到的是「调用手机助手超时」而不是结构化的 projection-timeout。
            ScreenCaptureManager.startSession(context, timeoutMs = 12_000L)
        }
        return captureFrameJson(
            ScreenCaptureManager.captureSessionFrame(),
            PhoneSettings.SHOT_PROJECTION_SESSION,
        ).put("fallbackFrom", PhoneSettings.SHOT_A11Y)
    }

    /**
     * 把一帧录屏结果投影成工具的 `data`。
     *
     * 字段与无障碍截图**完全一致**（mediaType/width/height/bytes/dataBase64），
     * 只多一个 `mode`：JS 侧的 `saveScreenshot` 两条路共用同一段落盘代码，
     * 模型也不需要因为换了截图方式而学一套新字段。`mode` 是给用户看的诊断信息
     * （这一帧到底是弹框拿的还是会话拿的）。
     */
    private fun captureFrameJson(frame: CapturedFrame, mode: String): JSONObject = JSONObject()
        .put("mediaType", "image/png")
        .put("width", frame.width)
        .put("height", frame.height)
        .put("bytes", frame.png.size)
        .put("dataBase64", Base64.getEncoder().encodeToString(frame.png))
        .put("mode", mode)

    // ── 悬浮条与「停止」 ─────────────────────────────────────────────────

    /**
     * 用户按「停止」的时刻。0 = 没有按过。
     *
     * 为什么是一个会**自动过期**的时间戳而不是一个布尔：模型拿到 `phone-stopped`
     * 之后必须能恢复（用户下一句「继续」就是同一次会话的延续），而我们没有任何
     * 「新一轮开始」的信号可以依赖 —— 工具服务看不到消息流。用一个 60 秒的窗口，
     * 既覆盖住「模型正在重试的死循环」，又不会把用户 10 秒后的新指令一起挡掉。
     */
    @Volatile
    private var stoppedAt: Long = 0L

    private fun requestStop() {
        stoppedAt = System.currentTimeMillis()
        PhoneOverlays.hideIfAny()
        Log.i(TAG, "stop requested by the user (overlay)")
    }

    private fun isStopRequested(): Boolean {
        val at = stoppedAt
        if (at <= 0L) return false
        if (System.currentTimeMillis() - at > STOP_WINDOW_MS) {
            stoppedAt = 0L
            return false
        }
        return true
    }

    /**
     * 动作前挂上悬浮条。
     *
     * @return null 表示显示成功；否则是错误码（`overlay-permission-required`）。
     *   **不抛异常**：悬浮条是提示，不是前置条件 —— 它失败绝不能把一个本来会成功
     *   的点击变成失败。错误码随 `data` 回给模型，用户能在设置页看到同一条状态。
     */
    private fun beginOverlay(
        context: Context,
        settings: PhoneSettings.Snapshot,
        tool: String,
        args: JSONObject,
    ): String? {
        if (!settings.overlay) return null
        if (!isStateChanging(tool)) return null
        val action = ACTION_LABELS[tool] ?: tool
        return PhoneOverlays.of(context).show(action, iconPackage(context, args))
    }

    /** 动作完成后保持 2 秒再淡出；期间来的新动作会续期（见 PhoneOverlay.keep）。 */
    private fun endOverlay() {
        PhoneOverlays.of(appContext ?: return).keep(OVERLAY_HOLD_MS)
    }

    /**
     * 悬浮条左边的图标用哪个包。
     *
     * 优先当前前台应用（用户看到的就是它），其次小窗里的应用，再其次本次要启动的
     * 那个（open_app / virtual_open —— 那一刻前台还没变）。都拿不到就不显示图标。
     */
    private fun iconPackage(context: Context, args: JSONObject): String {
        if (PhoneAccessibilityService.isConnected()) {
            val fg = runCatching { requireService().foregroundPackage() }.getOrDefault("")
            if (fg.isNotEmpty()) return fg
        }
        val virtual = VirtualScreenManager.current()
        if (virtual != null) return virtual.packageName
        val target = args.optString("app", "").trim()
        if (target.isNotEmpty()) {
            // 这里只为了图标好看：解析失败就当没有，不改变这次调用的成败。
            return runCatching { PhoneAppLauncher.resolve(context, target) ?: "" }.getOrDefault("")
        }
        return ""
    }

    /**
     * 这个动作会不会改变手机状态。
     *
     * 镜像 `src/phone/approval.mjs` 的 `READ_ONLY_TOOLS`：两边必须一致，否则会出现
     * 「审批问了但悬浮条没出现」这种用户看得见的不一致。只读类不加悬浮条，也是因为
     * 模型几乎每一步都要先读一次屏，那样悬浮条会永远亮着。
     */
    private fun isStateChanging(tool: String): Boolean = tool !in READ_ONLY_TOOLS

    private fun requireVirtualScreen(): VirtualScreen = VirtualScreenManager.current()
        ?: throw PhoneActionException(
            "virtual-not-open",
            "当前没有小窗：先调 virtual_open 打开一个应用",
        )

    private fun requireService(): PhoneAccessibilityService =
        PhoneAccessibilityService.requireConnected()

    private fun requireNumber(args: JSONObject, key: String): Float {
        if (!args.has(key)) throw PhoneActionException("phone-bad-args", "缺少参数 $key")
        val value = args.optDouble(key, Double.NaN)
        if (value.isNaN() || value.isInfinite()) {
            throw PhoneActionException("phone-bad-args", "参数 $key 不是有效数字")
        }
        return value.toFloat()
    }

    private fun fail(tool: String, code: String, message: String): Response = Response(
        200,
        JSONObject()
            .put("ok", false)
            .put("tool", tool)
            .put("error", JSONObject().put("code", code).put("message", message)),
    )

    private fun errorBody(code: String, message: String): JSONObject = JSONObject()
        .put("ok", false)
        .put("error", JSONObject().put("code", code).put("message", message))

    private fun randomHex(bytes: Int): String {
        val raw = ByteArray(bytes)
        SecureRandom().nextBytes(raw)
        val sb = StringBuilder(bytes * 2)
        for (b in raw) sb.append(String.format(Locale.US, "%02x", b.toInt() and 0xff))
        return sb.toString()
    }
}
