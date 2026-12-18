package ai.dsh.app

import ai.dsh.harness.virtual.VirtualScreenView
import android.content.Context
import android.view.View
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory

/**
 * Flutter 侧的「虚拟屏预览」插槽（`AndroidView(viewType: 'ai.dsh/virtual_screen')`）。
 *
 * ## 为什么只是包一层 View
 *
 * 帧通路全部在原生侧：虚拟屏的 ImageReader 把帧交给 [VirtualScreenView]，
 * 由它自己 `postInvalidateOnAnimation()` 重绘。Flutter 这边只提供一个矩形位置，
 * 不参与每帧数据搬运（见 VirtualScreenView 的注释）。所以 PlatformView 除了
 * 创建/释放 View 之外没有逻辑。
 *
 * ## 为什么放在 app 模块而不是 harness
 *
 * `io.flutter.plugin.platform.*` 来自 Flutter 的 embedding，只有 app 模块有。
 * harness 是纯 Android library（探针也能单独编），不能反向依赖 Flutter。
 */
class VirtualScreenPlatformView(context: Context) : PlatformView {

    private val view = VirtualScreenView(context)

    override fun getView(): View = view

    override fun dispose() {
        // 退订帧回调；屏幕本身由 VirtualScreenManager 管，页面关掉小窗时显式 close。
        view.release()
    }
}

/** `viewType` 的注册工厂。 */
class VirtualScreenViewFactory : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    // 这个 Flutter 版本（3.0）的签名里 context 是可空的；原生 View 一定要有 Context，
    // 拿不到就抛 —— 那种情况只可能是引擎内部出错，静默返回一个空 PlatformView
    // 会让小窗区域永远空着。
    override fun create(context: Context?, viewId: Int, args: Any?): PlatformView {
        val host = context ?: error("VirtualScreenView 需要非空 Context（Flutter engine 传了 null）")
        return VirtualScreenPlatformView(host)
    }
}
