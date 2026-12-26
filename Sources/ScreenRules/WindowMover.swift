import Cocoa
import ApplicationServices

/// 私有但存在多年的 API：从 AXUIElement 拿 CGWindowID，用来识别“同一个窗口”
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ wid: UnsafeMutablePointer<CGWindowID>) -> AXError

/// 监听有规则的 App 的窗口动向，把窗口搬到目标屏 / 调整到设定尺寸。
///
/// 语义：**每个窗口只归位一次**。新窗口出现时（AX 事件，或激活时盘点到没见过的窗口）
/// 执行规则；之后用户手动移动/调整不再干预。唯一会重复执行的是用户显式触发：
/// 菜单里改规则、点「立即按规则整理所有窗口」，或屏幕插拔变化时。
final class WindowMover {
    static let shared = WindowMover()
    private var observers: [pid_t: AXObserver] = [:]
    /// 已处理过的窗口（按所属 pid 分组），避免重复归位
    private var enforcedWindows: [pid_t: Set<CGWindowID>] = [:]
    /// 已认定为“主窗口”的窗口（按所属 pid 分组），用于 .mainOnly 模式下识别后续弹出层
    private var managedWindows: [pid_t: Set<CGWindowID>] = [:]
    private var screenChangeWorkItem: DispatchWorkItem?
    private var started = false

    /// 是否暂停自动规则（手动「仅本次调整」与「立即整理」不受影响）
    var isPaused = false

    func start() {
        guard !started else { return }
        started = true
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(appLaunched(_:)), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(appTerminated(_:)), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(appActivated(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        for app in apps { attach(pid: app.processIdentifier, name: app.localizedName) }
        SRLog.log("watcher started, attached \(observers.count)/\(apps.count) apps")
    }

    @objc private func appLaunched(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        attach(pid: app.processIdentifier, name: app.localizedName)
    }

    @objc private func appTerminated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        observers.removeValue(forKey: app.processIdentifier)
        enforcedWindows.removeValue(forKey: app.processIdentifier)
        managedWindows.removeValue(forKey: app.processIdentifier)
    }

    @objc private func screensChanged(_ note: Notification) {
        guard !isPaused else { return }
        screenChangeWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isPaused else { return }
            let count = DisplayManager.all().count
            SRLog.log("screens changed (\(count) displays), re-applying window rules")
            self.applyToAllExistingWindows()
        }
        screenChangeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    @objc private func appActivated(_ note: Notification) {
        guard !isPaused else { return }
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleID = app.bundleIdentifier,
              bundleID != Bundle.main.bundleIdentifier,
              let rule = windowRule(for: bundleID) else { return }
        let pid = app.processIdentifier
        let name = app.localizedName ?? bundleID
        // 激活时只盘点「没处理过」的窗口：ScreenRules 启动前已存在的、或 AX 事件漏掉的
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, !self.isPaused else { return }
            self.enforceUnseenWindows(pid: pid, name: name, rule: rule)
        }
    }

    private func windowRule(for bundleID: String) -> Rule? {
        guard let rule = RuleStore.shared.rule(for: bundleID),
              rule.target != nil || rule.scale != nil else { return nil }
        return rule
    }

    private func pruneDeadWindows(pid: pid_t, liveIDs: Set<CGWindowID>) {
        if let enforced = enforcedWindows[pid] {
            enforcedWindows[pid] = enforced.intersection(liveIDs)
        }
        if let managed = managedWindows[pid] {
            managedWindows[pid] = managed.intersection(liveIDs)
        }
    }

    private func enforceUnseenWindows(pid: pid_t, name: String, rule: Rule) {
        let windows = axWindows(pid: pid)
        let liveIDs = Set(windows.compactMap(windowID(of:)))
        pruneDeadWindows(pid: pid, liveIDs: liveIDs)

        let unseen = windows.filter { w in
            guard let wid = windowID(of: w) else { return false }
            return !enforcedWindows[pid, default: []].contains(wid)
        }
        guard !unseen.isEmpty else { return }

        // 按面积降序处理：如果首次发现时主窗和弹窗同时打开，先认定面积最大的主窗口，后续弹窗自然跳过
        let ordered = unseen.sorted { windowArea(of: $0) > windowArea(of: $1) }
        for w in ordered {
            guard let wid = windowID(of: w) else { continue }
            enforcedWindows[pid, default: []].insert(wid)
            let result = apply(rule: rule, to: w, pid: pid, wid: wid, allWindows: windows)
            if result.shouldLog {
                SRLog.log("activation(new window): \(name) \(windowTag(w, wid: wid)) -> \(result)")
            }
        }
    }

    private func attach(pid: pid_t, name: String?, isRetry: Bool = false) {
        guard observers[pid] == nil else { return }
        var observer: AXObserver?
        let createErr = AXObserverCreate(pid, windowCreatedCallback, &observer)
        guard createErr == .success, let observer else {
            SRLog.log("attach FAILED(create \(createErr.rawValue)): \(name ?? "?") pid=\(pid)")
            return
        }
        let appElement = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let err = AXObserverAddNotification(observer, appElement, kAXWindowCreatedNotification as CFString, refcon)
        guard err == .success else {
            if !isRetry {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                    self?.attach(pid: pid, name: name, isRetry: true)
                }
            } else {
                SRLog.log("attach FAILED(add \(err.rawValue)): \(name ?? "?") pid=\(pid)")
            }
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        observers[pid] = observer
        SRLog.log("attached: \(name ?? "?") pid=\(pid)")
    }

    fileprivate func handleWindowCreated(pid: pid_t, window: AXUIElement) {
        guard !isPaused else { return }
        guard let app = NSRunningApplication(processIdentifier: pid),
              let bundleID = app.bundleIdentifier,
              bundleID != Bundle.main.bundleIdentifier,
              windowRule(for: bundleID) != nil else { return }

        let wid = windowID(of: window)
        if let wid {
            guard !enforcedWindows[pid, default: []].contains(wid) else { return }
            enforcedWindows[pid, default: []].insert(wid)
        }

        // 先在 +0.25s 执行一次；只有确实移动/缩放了主窗、或窗口尚未就绪(axFailed)时才在 +1.0s 兜底，
        // 避免对跳过/尺寸受限的弹窗二次强拉导致闪来闪去
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, !self.isPaused else { return }
            let name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?"
            let result = self.applyRule(pid: pid, window: window)
            if result.shouldLog {
                SRLog.log("window-created+0.25s: \(name) pid=\(pid) \(self.windowTag(window, wid: wid)) -> \(result)")
            }
            guard result.shouldRetryAtSecondPass else { return }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in
                guard let self, !self.isPaused else { return }
                let secondResult = self.applyRule(pid: pid, window: window)
                if secondResult.shouldLog {
                    SRLog.log("window-created+1.0s: \(name) pid=\(pid) \(self.windowTag(window, wid: wid)) -> \(secondResult)")
                }
            }
        }
    }

    enum MoveResult: CustomStringConvertible {
        case skipped(SkipReason)   // 不是主窗口（弹窗/看图窗口/面板/最小化/尺寸受限等），不处理
        case moved(from: String, to: String)
        case resized(Int)          // 缩放百分比
        case alreadyThere
        case noRule
        case noTargetDisplay
        case noWindow
        case axFailed(String)

        var shouldLog: Bool {
            switch self {
            case .noRule: return false
            default: return true
            }
        }

        /// 只有窗口已确认为受管主窗并做过调整、或首次读取尚未就绪时，才需要 +1.0s 兜底
        var shouldRetryAtSecondPass: Bool {
            switch self {
            case .moved, .resized, .axFailed:
                return true
            case .skipped, .alreadyThere, .noRule, .noTargetDisplay, .noWindow:
                return false
            }
        }

        var isManagedOutcome: Bool {
            switch self {
            case .moved, .resized, .alreadyThere:
                return true
            default:
                return false
            }
        }

        var description: String {
            switch self {
            case .skipped(let r):      return "skipped(\(r))"
            case .moved(let f, let t): return "moved \(f) -> \(t)"
            case .resized(let p):      return "resized to \(p)%"
            case .alreadyThere:        return "already ok"
            case .noRule:              return "no rule"
            case .noTargetDisplay:     return "target display not found"
            case .noWindow:            return "no active window"
            case .axFailed(let s):     return "AX failed: \(s)"
            }
        }
    }

    @discardableResult
    func applyRule(pid: pid_t, window: AXUIElement) -> MoveResult {
        guard let app = NSRunningApplication(processIdentifier: pid),
              let bundleID = app.bundleIdentifier,
              bundleID != Bundle.main.bundleIdentifier,
              let rule = windowRule(for: bundleID) else { return .noRule }
        let all = axWindows(pid: pid)
        let liveIDs = Set(all.compactMap(windowID(of:)))
        pruneDeadWindows(pid: pid, liveIDs: liveIDs)
        return apply(rule: rule, to: window, pid: pid, wid: windowID(of: window), allWindows: all)
    }

    /// 仅本次临时调整前台窗口的尺寸或屏幕，不写入 rules.json。
    /// 明确针对用户当前聚焦的窗口，不受 .mainOnly 限制。
    @discardableResult
    func adjustFrontmostWindow(pid: pid_t, name: String, target: RuleTarget?, scale: Double?) -> MoveResult {
        guard let window = focusedOrMainWindow(pid: pid) else {
            SRLog.log("one-off: \(name) -> no active window")
            return .noWindow
        }
        // 全屏或已最小化的窗口不强行改尺寸/位置
        if boolAttr("AXFullScreen", on: window) == true {
            let result = MoveResult.skipped(.fullScreen)
            SRLog.log("one-off: \(name) \(windowTag(window, wid: windowID(of: window))) -> \(result)")
            return result
        }
        if boolAttr(kAXMinimizedAttribute, on: window) == true {
            let result = MoveResult.skipped(.minimized)
            SRLog.log("one-off: \(name) \(windowTag(window, wid: windowID(of: window))) -> \(result)")
            return result
        }
        let result = applyGeometry(targetRule: target, scale: scale, to: window, enforceSizeConstraint: true)
        SRLog.log("one-off: \(name) \(windowTag(window, wid: windowID(of: window))) -> \(result)")
        return result
    }

    /// 对单个窗口应用规则：先分类判定，再搬屏 / 调尺寸
    private func apply(rule: Rule,
                       to window: AXUIElement,
                       pid: pid_t,
                       wid: CGWindowID?,
                       allWindows: [AXUIElement]) -> MoveResult {
        let scope = rule.effectiveWindowScope
        let hasOther = (scope == .mainOnly)
            ? hasOtherManagedMainWindow(pid: pid, excluding: wid, allWindows: allWindows)
            : false
        if let reason = skipReason(for: window, scope: scope, hasOtherManagedWindow: hasOther) {
            return .skipped(reason)
        }

        let result = applyGeometry(targetRule: rule.target, scale: rule.scale, to: window, enforceSizeConstraint: true)
        if result.isManagedOutcome, let wid {
            managedWindows[pid, default: []].insert(wid)
        }
        return result
    }

    /// 核心几何调整：支持规则触发与单次临时调整。
    ///
    /// 防闪烁策略：
    /// 1. 同屏缩放：先写 AXSize，立刻回读校验；若窗口拒绝改变或被 maxSize 明显夹取，
    ///    说明是受限弹窗，直接恢复原尺寸并跳过，绝不强行挪位也不触发二次重试。
    /// 2. 跨屏搬移：先写 AXPosition 迁入目标屏，再调整尺寸并基于实际尺寸居中校准，
    ///    避免不同分辨率跨屏时被原屏边界夹取。
    private func applyGeometry(targetRule: RuleTarget?,
                               scale: Double?,
                               to window: AXUIElement,
                               enforceSizeConstraint: Bool) -> MoveResult {
        guard let currentAXRect = readAXRect(of: window) else {
            return .axFailed("read frame failed")
        }
        let axSize = currentAXRect.size
        guard axSize.width > 0, axSize.height > 0 else { return .axFailed("zero size") }

        let rect = DisplayManager.axToCocoa(currentAXRect)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        guard let current = DisplayManager.display(containingCocoaPoint: center) else {
            return .axFailed("current display not found")
        }

        let target: DisplayInfo
        if let targetRule {
            if let resolved = DisplayManager.resolve(targetRule) {
                target = resolved
            } else {
                // 单屏时指定了副屏：若规则只要求搬屏，明确报 noTargetDisplay；
                // 若同时指定了比例，则继续在当前屏缩放
                guard scale != nil else { return .noTargetDisplay }
                target = current
            }
        } else {
            target = current
        }

        if targetRule != nil && target.id == current.id && scale == nil {
            return .alreadyThere
        }
        if targetRule == nil && scale == nil {
            return .alreadyThere
        }

        let tv = target.visibleFrame
        let isCrossDisplay = (target.id != current.id)

        if let scale {
            let clamped = min(max(scale, 0.1), 1.0)
            let w = tv.width * clamped
            let h = tv.height * clamped
            let desiredSize = CGSize(width: w, height: h)

            // 已在目标屏且尺寸与居中位置已符合 -> 不动
            if !isCrossDisplay,
               abs(rect.width - w) < 6, abs(rect.height - h) < 6,
               abs(rect.midX - tv.midX) < 6, abs(rect.midY - tv.midY) < 6 {
                return .alreadyThere
            }

            let desiredRect = CGRect(x: tv.midX - w / 2, y: tv.midY - h / 2, width: w, height: h)
            let desiredAX = DisplayManager.cocoaToAX(desiredRect)

            if isCrossDisplay {
                // 跨屏：先迁移位置进入目标屏坐标系，再调尺寸，最后按实际尺寸居中
                let sp1 = writeAXPosition(desiredAX.origin, to: window)
                guard sp1 == .success else { return .axFailed("write pos=\(sp1.rawValue)") }
                let ss = writeAXSize(desiredSize, to: window)
                let actualSize = readAXRect(of: window)?.size ?? desiredSize
                let centeredRect = CGRect(
                    x: tv.midX - actualSize.width / 2,
                    y: tv.midY - actualSize.height / 2,
                    width: actualSize.width,
                    height: actualSize.height
                )
                let sp2 = writeAXPosition(DisplayManager.cocoaToAX(centeredRect).origin, to: window)
                guard sp2 == .success else { return .axFailed("write pos2=\(sp2.rawValue) size=\(ss.rawValue)") }
                return .moved(from: current.name, to: target.name)
            } else {
                // 同屏缩放：先改尺寸并立即回读，拦截受限弹窗
                let ss = writeAXSize(desiredSize, to: window)
                let actualSize = readAXRect(of: window)?.size ?? axSize
                if enforceSizeConstraint,
                   WindowClassifier.isSizeConstrained(before: axSize, requested: desiredSize, after: actualSize) {
                    // 若被轻微拉偏，恢复原尺寸，避免把小弹窗留在错位状态
                    if abs(actualSize.width - axSize.width) >= 2 || abs(actualSize.height - axSize.height) >= 2 {
                        _ = writeAXSize(axSize, to: window)
                    }
                    return .skipped(.sizeConstrained)
                }
                let centeredRect = CGRect(
                    x: tv.midX - actualSize.width / 2,
                    y: tv.midY - actualSize.height / 2,
                    width: actualSize.width,
                    height: actualSize.height
                )
                let sp = writeAXPosition(DisplayManager.cocoaToAX(centeredRect).origin, to: window)
                guard sp == .success else { return .axFailed("write pos=\(sp.rawValue) size=\(ss.rawValue)") }
                return .resized(Int(clamped * 100))
            }
        } else {
            // 只搬屏、保持尺寸：按相对位置映射到目标屏并夹取到可见区
            let cv = current.visibleFrame
            let rx = cv.width  > 0 ? (rect.minX - cv.minX) / cv.width  : 0
            let ry = cv.height > 0 ? (rect.minY - cv.minY) / cv.height : 0
            let w = min(rect.width, tv.width)
            let h = min(rect.height, tv.height)
            var newRect = CGRect(x: tv.minX + rx * tv.width,
                                 y: tv.minY + ry * tv.height,
                                 width: w, height: h)
            newRect.origin.x = min(max(newRect.minX, tv.minX), tv.maxX - w)
            newRect.origin.y = min(max(newRect.minY, tv.minY), tv.maxY - h)

            let ax = DisplayManager.cocoaToAX(newRect)
            if w < rect.width - 1 || h < rect.height - 1 {
                _ = writeAXSize(ax.size, to: window)
            }
            let sp = writeAXPosition(ax.origin, to: window)
            guard sp == .success else { return .axFailed("write pos=\(sp.rawValue)") }
            return .moved(from: current.name, to: target.name)
        }
    }

    /// 检查该 App 当前是否已经有另一个存活的受管主窗口（用于 .mainOnly 模式跳过新弹窗）
    private func hasOtherManagedMainWindow(pid: pid_t,
                                           excluding wid: CGWindowID?,
                                           allWindows: [AXUIElement]) -> Bool {
        // 1. 已追踪的存活主窗口里，只要有一个不是当前窗口，就说明主窗口已在场
        if let tracked = managedWindows[pid] {
            if tracked.contains(where: { $0 != wid }) {
                return true
            }
        }
        // 2. 兜底（比如 ScreenRules 刚重启、尚未记录过主窗，但 App 主窗早已打开）：
        //    如果当前窗口列表里已存在其它符合主窗固有条件的窗口，则也视为已有主窗
        for other in allWindows {
            guard let otherID = windowID(of: other), otherID != wid else { continue }
            if skipReason(for: other, scope: .all, hasOtherManagedWindow: false) == nil {
                managedWindows[pid, default: []].insert(otherID)
                return true
            }
        }
        return false
    }

    /// 这个窗口该不该被归位：把 AX/CG 侧的事实读出来，交给 `WindowClassifier` 判定。
    /// 只管 App 的主窗口（会话主窗口、多开窗口、文档窗口）；看图窗口、对话框、sheet、
    /// 浮动面板、HUD、输入法候选框一律跳过——那些由系统或宿主 App 自己定位。
    /// 读不出关键事实时保守跳过（返回非 nil 即跳过原因）。
    private func skipReason(for window: AXUIElement,
                            scope: WindowScope,
                            hasOtherManagedWindow: Bool) -> SkipReason? {
        var roleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXRoleAttribute as CFString, &roleRef) == .success,
              (roleRef as? String) == kAXWindowRole else { return .notStandardWindow }

        // 父元素是不是 App：挂在别的窗口下的（sheet、attach 对话框）不碰
        var parentRef: CFTypeRef?
        var parentIsApp = false
        if AXUIElementCopyAttributeValue(window, kAXParentAttribute as CFString, &parentRef) == .success,
           let parent = parentRef {
            var parentRoleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(parent as! AXUIElement, kAXRoleAttribute as CFString, &parentRoleRef) == .success,
               let role = parentRoleRef as? String {
                parentIsApp = (role == kAXApplicationRole)
            }
        }

        // CG layer 与 alpha：浮动面板/通知/候选框在别的层，透明预热窗 alpha 为 0
        var wid: CGWindowID = 0
        var cgLayer = -1
        var cgAlpha = 1.0
        if _AXUIElementGetWindow(window, &wid) == .success,
           let info = windowInfo(wid: wid) {
            cgLayer = info[kCGWindowLayer as String] as? Int ?? -1
            cgAlpha = info[kCGWindowAlpha as String] as? Double ?? 1.0
        }

        // 缩放按钮 / 缩放区的值是 AXUIElementRef（不是字符串），原样交给 make() 判元素；
        // 同时读取缩放按钮的 AXEnabled 与窗口 AXSize 是否可写，防止固定尺寸弹窗的灰掉按钮被误判为可缩放
        var zoomRef: CFTypeRef?
        AXUIElementCopyAttributeValue(window, kAXZoomButtonAttribute as CFString, &zoomRef)
        let zoomEnabled: Bool? = zoomRef.flatMap { ref in
            guard CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
            return boolAttr(kAXEnabledAttribute, on: ref as! AXUIElement)
        }

        var growRef: CFTypeRef?
        AXUIElementCopyAttributeValue(window, kAXGrowAreaAttribute as CFString, &growRef)

        var sizeSettable: DarwinBoolean = true
        let isSizeSettable: Bool? = AXUIElementIsAttributeSettable(window, kAXSizeAttribute as CFString, &sizeSettable) == .success
            ? sizeSettable.boolValue : nil

        // 最小化按钮：有标准缩放按钮但缺少或禁用了最小化按钮的，通常是弹窗/设置框/工具窗口
        var minRef: CFTypeRef?
        AXUIElementCopyAttributeValue(window, kAXMinimizeButtonAttribute as CFString, &minRef)
        let minEnabled: Bool? = minRef.flatMap { ref in
            guard CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
            return boolAttr(kAXEnabledAttribute, on: ref as! AXUIElement)
        }
        let hasZoomElement = zoomRef.map { CFGetTypeID($0) == AXUIElementGetTypeID() } ?? false

        let facts = WindowFacts.make(
            subrole: stringAttr(kAXSubroleAttribute, on: window).map { $0 as CFTypeRef },
            isMain: boolAttr(kAXMainAttribute, on: window).map { $0 as CFTypeRef },
            parentIsApp: parentIsApp,
            zoomButton: zoomRef,
            growArea: growRef,
            cgLayer: cgLayer,
            isMinimized: boolAttr(kAXMinimizedAttribute, on: window).map { $0 as CFTypeRef },
            isModal: boolAttr(kAXModalAttribute, on: window).map { $0 as CFTypeRef },
            isFullScreen: boolAttr("AXFullScreen", on: window).map { $0 as CFTypeRef },
            zoomButtonEnabled: zoomEnabled.map { $0 as CFTypeRef },
            isSizeSettable: isSizeSettable,
            minimizeButton: minRef,
            minimizeButtonEnabled: minEnabled.map { $0 as CFTypeRef },
            checkMinimizable: hasZoomElement,
            alpha: cgAlpha
        )
        guard case .skip(let reason) = WindowClassifier.classify(
            facts,
            scope: scope,
            hasOtherManagedWindow: hasOtherManagedWindow
        ) else { return nil }
        return reason
    }

    // MARK: - AX / CG 读取辅助

    private func stringAttr(_ attr: String, on element: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let s = ref as? String else { return nil }
        return s
    }

    private func boolAttr(_ attr: String, on element: AXUIElement) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let b = ref as? Bool else { return nil }
        return b
    }

    private func readAXRect(of window: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        let posErr = AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef)
        let sizeErr = AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef)
        guard posErr == .success, sizeErr == .success,
              let posVal = posRef, let sizeVal = sizeRef else { return nil }
        var axPos = CGPoint.zero
        var axSize = CGSize.zero
        AXValueGetValue(posVal as! AXValue, .cgPoint, &axPos)
        AXValueGetValue(sizeVal as! AXValue, .cgSize, &axSize)
        return CGRect(origin: axPos, size: axSize)
    }

    private func writeAXSize(_ size: CGSize, to window: AXUIElement) -> AXError {
        var s = size
        guard let sv = AXValueCreate(.cgSize, &s) else { return .failure }
        return AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sv)
    }

    private func writeAXPosition(_ origin: CGPoint, to window: AXUIElement) -> AXError {
        var p = origin
        guard let pv = AXValueCreate(.cgPoint, &p) else { return .failure }
        return AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, pv)
    }

    private func windowArea(of window: AXUIElement) -> CGFloat {
        guard let rect = readAXRect(of: window) else { return 0 }
        return max(rect.width, 0) * max(rect.height, 0)
    }

    private func windowTag(_ window: AXUIElement, wid: CGWindowID?) -> String {
        var parts: [String] = []
        if let wid { parts.append("wid=\(wid)") }
        if let rect = readAXRect(of: window) {
            parts.append("\(Int(rect.width))x\(Int(rect.height))")
        }
        if let title = stringAttr(kAXTitleAttribute, on: window), !title.isEmpty {
            let trimmed = title.count > 24 ? String(title.prefix(24)) + "…" : title
            parts.append("\"\(trimmed)\"")
        }
        return parts.isEmpty ? "" : "[\(parts.joined(separator: " "))]"
    }

    private func focusedOrMainWindow(pid: pid_t) -> AXUIElement? {
        let appEl = AXUIElementCreateApplication(pid)
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &ref) == .success,
           let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() {
            return (ref as! AXUIElement)
        }
        ref = nil
        if AXUIElementCopyAttributeValue(appEl, kAXMainWindowAttribute as CFString, &ref) == .success,
           let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() {
            return (ref as! AXUIElement)
        }
        return axWindows(pid: pid).first
    }

    /// 用 CG API 拿窗口信息（读不到返回 nil）
    private func windowInfo(wid: CGWindowID) -> [String: Any]? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow, .excludeDesktopElements], wid)
                as? [[String: Any]] else { return nil }
        return list.first
    }

    private func windowID(of element: AXUIElement) -> CGWindowID? {
        var wid: CGWindowID = 0
        return _AXUIElementGetWindow(element, &wid) == .success ? wid : nil
    }

    private func axWindows(pid: pid_t) -> [AXUIElement] {
        let element = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return [] }
        return windows
    }

    /// 显式触发（菜单改规则 / 立即整理）：把某个 App 已打开的主窗口重新归位。
    /// App 未运行则明确跳过——绝不启动它。
    func moveExistingWindows(bundleID: String) {
        guard let rule = windowRule(for: bundleID) else { return }
        guard let app = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == bundleID && !$0.isTerminated
        }) else {
            SRLog.log("move-existing: \(bundleID) skipped (not running)")
            return
        }
        let pid = app.processIdentifier
        let windows = axWindows(pid: pid)
        let liveIDs = Set(windows.compactMap(windowID(of:)))
        pruneDeadWindows(pid: pid, liveIDs: liveIDs)

        // 在 .mainOnly 模式下，优先操作已追踪的主窗口，否则选面积最大的可管理主窗口，避免动到弹窗
        let tracked = managedWindows[pid] ?? []
        let ordered = windows.sorted { lhs, rhs in
            let lTracked = windowID(of: lhs).map { tracked.contains($0) } ?? false
            let rTracked = windowID(of: rhs).map { tracked.contains($0) } ?? false
            if lTracked != rTracked { return lTracked }
            return windowArea(of: lhs) > windowArea(of: rhs)
        }

        var managedCount = 0
        for w in ordered {
            let wid = windowID(of: w)
            if let wid { enforcedWindows[pid, default: []].insert(wid) }
            let scope = rule.effectiveWindowScope
            let hasOther = (scope == .mainOnly) && (managedCount > 0)
            if let reason = skipReason(for: w, scope: scope, hasOtherManagedWindow: hasOther) {
                SRLog.log("move-existing: \(app.localizedName ?? bundleID) \(windowTag(w, wid: wid)) -> skipped(\(reason))")
                continue
            }
            let result = applyGeometry(targetRule: rule.target, scale: rule.scale, to: w, enforceSizeConstraint: true)
            if result.isManagedOutcome {
                managedCount += 1
                if let wid { managedWindows[pid, default: []].insert(wid) }
            }
            SRLog.log("move-existing: \(app.localizedName ?? bundleID) \(windowTag(w, wid: wid)) -> \(result)")
        }
    }

    /// 一键整理：所有有规则的 App，把已打开的窗口全部归位
    func applyToAllExistingWindows() {
        RuleStore.shared.reloadIfNeeded()
        for rule in RuleStore.shared.sortedRules {
            moveExistingWindows(bundleID: rule.bundleID)
        }
    }
}

private func windowCreatedCallback(observer: AXObserver, element: AXUIElement,
                                   notification: CFString, refcon: UnsafeMutableRawPointer?) {
    guard let refcon else { return }
    let mover = Unmanaged<WindowMover>.fromOpaque(refcon).takeUnretainedValue()
    var pid: pid_t = 0
    AXUIElementGetPid(element, &pid)
    mover.handleWindowCreated(pid: pid, window: element)
}
