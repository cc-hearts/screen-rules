import Foundation
import ApplicationServices

/// 一个窗口在 AX / CG 侧读到的、判定所需的事实集合。
/// 只放纯数据，不含任何 AppKit/AX 依赖——这样判定逻辑可以在测试里直接驱动。
struct WindowFacts {
    var subrole: String?          // AXSubrole，如 AXStandardWindow / AXDialog
    var isMain: Bool?             // AXMain；读不到为 nil
    var parentIsApp: Bool         // 父元素角色是否为 AXApplication
    var isResizable: Bool         // 有没有可用缩放按钮 / 缩放区，且 AXSize 可写
    var cgLayer: Int              // CGWindowLayer
    var isMinimized: Bool         // AXMinimized
    var isModal: Bool = false     // AXModal：模态弹窗（即使自报 AXStandardWindow 也不碰）
    var isFullScreen: Bool = false // AXFullScreen：原生全屏窗口不调整
    var isMinimizable: Bool = true // 有无可用最小化按钮：弹窗/设置页常禁用最小化，主窗口通常可最小化
    var alpha: Double = 1.0       // CGWindowAlpha：全透明隐藏/预热窗不碰

    /// 从 AX / CG 侧读到的原始属性构造。
    ///
    /// 可调尺寸的判据是窗口有没有**可用的缩放按钮**（AXZoomButton 且 AXEnabled != false）
    /// 或**缩放区**（AXGrowArea），且 `AXSize` 本身可写（`isSizeSettable != false`）。
    ///
    /// 注意：macOS 上固定尺寸的弹窗/对话框往往也会挂着一颗灰掉的 `AXZoomButton`
    /// （`AXUIElementRef` 存在，但 `AXEnabled == false`），所以不能只判元素存在，
    /// 还要排除明确被禁用的缩放按钮和不可写的 `AXSize`。
    static func make(subrole: CFTypeRef?,
                     isMain: CFTypeRef?,
                     parentIsApp: Bool,
                     zoomButton: CFTypeRef?,
                     growArea: CFTypeRef?,
                     cgLayer: Int,
                     isMinimized: CFTypeRef?,
                     isModal: CFTypeRef? = nil,
                     isFullScreen: CFTypeRef? = nil,
                     zoomButtonEnabled: CFTypeRef? = nil,
                     isSizeSettable: Bool? = nil,
                     minimizeButton: CFTypeRef? = nil,
                     minimizeButtonEnabled: CFTypeRef? = nil,
                     checkMinimizable: Bool = false,
                     alpha: Double = 1.0) -> WindowFacts {
        let hasUsableZoom = isElement(zoomButton) && ((zoomButtonEnabled as? Bool) != false)
        let hasGrowArea = isElement(growArea)
        let resizable = (isSizeSettable != false) && (hasUsableZoom || hasGrowArea)

        let minimizable: Bool
        if checkMinimizable {
            // 有标准标题栏缩放按钮却没有可用的最小化按钮，通常是弹窗/设置框/工具窗口
            minimizable = isElement(minimizeButton) && ((minimizeButtonEnabled as? Bool) != false)
        } else {
            minimizable = true
        }

        return WindowFacts(
            subrole: subrole as? String,
            isMain: isMain as? Bool,
            parentIsApp: parentIsApp,
            isResizable: resizable,
            cgLayer: cgLayer,
            isMinimized: isMinimized as? Bool ?? false,
            isModal: isModal as? Bool ?? false,
            isFullScreen: isFullScreen as? Bool ?? false,
            isMinimizable: minimizable,
            alpha: alpha
        )
    }

    /// 这个 CFTypeRef 是不是一个 AX 元素（而不是字符串/布尔/其它）。
    /// 元素属性必须是元素，读成别的类型一律当作「读不到」。
    private static func isElement(_ ref: CFTypeRef?) -> Bool {
        guard let ref else { return false }
        return CFGetTypeID(ref) == AXUIElementGetTypeID()
    }
}

enum WindowClass: Equatable {
    case manage
    case skip(SkipReason)
}

enum SkipReason: Equatable {
    case notStandardWindow
    case notMainWindow
    case attachedToWindow
    case modal
    case notResizable
    case notMinimizable
    case fullScreen
    case floating
    case invisible
    case minimized
    case secondaryWindow
    case sizeConstrained

    /// 日志里可读的原因，如 "skipped(not-main-window)"
    var logName: String {
        switch self {
        case .notStandardWindow: return "not-standard-window"
        case .notMainWindow:     return "not-main-window"
        case .attachedToWindow:  return "attached-to-window"
        case .modal:             return "modal"
        case .notResizable:      return "not-resizable"
        case .notMinimizable:    return "not-minimizable"
        case .fullScreen:        return "full-screen"
        case .floating:          return "floating"
        case .invisible:         return "invisible"
        case .minimized:         return "minimized"
        case .secondaryWindow:   return "secondary-window"
        case .sizeConstrained:   return "size-constrained"
        }
    }
}

extension SkipReason: CustomStringConvertible {
    var description: String { logName }
}

/// 判定「这个窗口该不该被 ScreenRules 归位」。
///
/// 语义：只管 App 的**主窗口**（会话主窗口、多开窗口、文档窗口）；
/// 看图窗口、对话框、sheet、浮动面板、HUD、候选框一律不碰——
/// 那些由系统或宿主 App 自己定位，我们插手只会添乱。
enum WindowClassifier {
    static func classify(_ facts: WindowFacts,
                         scope: WindowScope = .all,
                         hasOtherManagedWindow: Bool = false) -> WindowClass {
        // 1. 只认标准主窗口。系统自报 AXDialog / AXSheet / AXDrawer 的面板由系统自己定位
        guard facts.subrole == "AXStandardWindow" else { return .skip(.notStandardWindow) }
        // 2. 模态弹窗（即使自报 AXStandardWindow 且 parent 是 App）一律不碰
        guard !facts.isModal else { return .skip(.modal) }
        // 3. 窗口自己声明「我不是主窗口」时跳过——看图窗口、临时弹窗走这条。
        //    读不到 AXMain（nil）时不拦：有些 App 建窗时还没把 main 立起来，硬卡会漏掉真主窗口
        if facts.isMain == false { return .skip(.notMainWindow) }
        // 4. 挂在别的窗口下的（sheet、attach 对话框）不碰
        guard facts.parentIsApp else { return .skip(.attachedToWindow) }
        // 5. 原生全屏窗口不碰
        guard !facts.isFullScreen else { return .skip(.fullScreen) }
        // 6. 固定尺寸的面板/弹窗/HUD 不碰（含缩放按钮被灰掉的情况）
        guard facts.isResizable else { return .skip(.notResizable) }
        // 7. 禁用了最小化按钮的弹窗/设置框/临时窗口不碰
        guard facts.isMinimizable else { return .skip(.notMinimizable) }
        // 8. 浮动层（通知、候选框、浮动面板）不碰
        guard facts.cgLayer == 0 else { return .skip(.floating) }
        // 9. 完全透明的预热/隐藏窗口不碰
        guard facts.alpha > 0.01 else { return .skip(.invisible) }
        // 10. 已收回 Dock 的不碰——别把用户主动收起的窗口强行拉出来
        guard !facts.isMinimized else { return .skip(.minimized) }
        // 11. 仅主窗口模式：当该 App 已有存活主窗口时，后续新弹窗一律跳过
        if scope == .mainOnly && hasOtherManagedWindow {
            return .skip(.secondaryWindow)
        }
        return .manage
    }

    /// 写入 AXSize 后回读实际尺寸，判断这个窗口是不是被 App 限制了尺寸（固定/maxSize 弹窗）。
    /// 返回 true 时应立刻停手并不再重试，防止「拉大 -> 弹回 -> 再拉大」的来回闪烁。
    static func isSizeConstrained(before: CGSize, requested: CGSize, after: CGSize) -> Bool {
        let reqDeltaW = abs(requested.width - before.width)
        let reqDeltaH = abs(requested.height - before.height)
        // 本来就几乎不需要改变尺寸
        if reqDeltaW < 24 && reqDeltaH < 24 { return false }

        let actualDeltaW = abs(after.width - before.width)
        let actualDeltaH = abs(after.height - before.height)
        // 请求明显改变尺寸，但窗口纹丝不动（固定尺寸弹窗）
        if actualDeltaW < 8 && actualDeltaH < 8 { return true }

        // 请求放大时，宽和高都被明显夹取到远小于目标尺寸（典型 maxSize 弹窗）
        let wantedLargerW = requested.width > before.width + 24
        let wantedLargerH = requested.height > before.height + 24
        if wantedLargerW && wantedLargerH,
           after.width < requested.width * 0.75,
           after.height < requested.height * 0.75 {
            return true
        }
        return false
    }
}
