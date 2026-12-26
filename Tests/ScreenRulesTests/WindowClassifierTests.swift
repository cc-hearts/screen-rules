import XCTest
@testable import ScreenRules

/// 窗口判定测试：只搬「主窗口」，弹窗/看图窗口/面板一律跳过。
/// 每个用例都对应一条会被改坏的生产逻辑。
final class WindowClassifierTests: XCTestCase {

    // MARK: - 该管的：App 的顶级、可调尺寸的标准主窗口

    func testManagesResizableTopLevelStandardWindow() {
        // 破坏点：删掉「可调尺寸」或「顶级」任一律，正常主窗口会被漏掉
        let facts = WindowFacts(subrole: "AXStandardWindow",
                                isMain: nil,
                                parentIsApp: true,
                                isResizable: true,
                                cgLayer: 0,
                                isMinimized: false)
        XCTAssertEqual(WindowClassifier.classify(facts), .manage)
    }

    func testManagesWindowWhenMainFlagUnknown() {
        // 破坏点：把 isMain == nil 当成「非主窗口」跳过，不报 AXMain 的 App 主窗口会全部失效
        let facts = WindowFacts(subrole: "AXStandardWindow",
                                isMain: nil,
                                parentIsApp: true,
                                isResizable: true,
                                cgLayer: 0,
                                isMinimized: false)
        XCTAssertEqual(WindowClassifier.classify(facts), .manage)
    }

    func testManagesSecondWindowOfMultiWindowApp() {
        // 破坏点：改成「每个 App 只归位第一个窗口」，Chrome/Zed 多窗口会被漏掉
        let facts = WindowFacts(subrole: "AXStandardWindow",
                                isMain: true,
                                parentIsApp: true,
                                isResizable: true,
                                cgLayer: 0,
                                isMinimized: false)
        XCTAssertEqual(WindowClassifier.classify(facts), .manage)
    }

    // MARK: - 该跳过的

    func testSkipsWindowAttachedToAnotherWindow() {
        // 破坏点：删掉「父元素必须是 App」这一条，挂在别的窗口下的 sheet/对话框会被当主窗口搬走
        let facts = WindowFacts(subrole: "AXStandardWindow",
                                isMain: nil,
                                parentIsApp: false,
                                isResizable: true,
                                cgLayer: 0,
                                isMinimized: false)
        XCTAssertEqual(WindowClassifier.classify(facts), .skip(.attachedToWindow))
    }

    func testSkipsNonResizablePanel() {
        // 破坏点：删掉「必须可调尺寸」，固定尺寸的 HUD/attach 面板会被搬走
        let facts = WindowFacts(subrole: "AXStandardWindow",
                                isMain: nil,
                                parentIsApp: true,
                                isResizable: false,
                                cgLayer: 0,
                                isMinimized: false)
        XCTAssertEqual(WindowClassifier.classify(facts), .skip(.notResizable))
    }

    func testSkipsFloatingWindow() {
        // 破坏点：删掉「layer 必须为 0」，浮动面板/通知/候选框会被搬走
        let facts = WindowFacts(subrole: "AXStandardWindow",
                                isMain: nil,
                                parentIsApp: true,
                                isResizable: true,
                                cgLayer: 21,
                                isMinimized: false)
        XCTAssertEqual(WindowClassifier.classify(facts), .skip(.floating))
    }

    func testSkipsMinimizedWindow() {
        // 破坏点：删掉「已最小化不处理」，收回 Dock 的窗口会被强行拉出来归位
        let facts = WindowFacts(subrole: "AXStandardWindow",
                                isMain: nil,
                                parentIsApp: true,
                                isResizable: true,
                                cgLayer: 0,
                                isMinimized: true)
        XCTAssertEqual(WindowClassifier.classify(facts), .skip(.minimized))
    }

    func testSkipsNonStandardSubrole() {
        // 破坏点：放宽 subrole 白名单，系统对话框/抽屉会被搬走
        let facts = WindowFacts(subrole: "AXDialog",
                                isMain: nil,
                                parentIsApp: true,
                                isResizable: true,
                                cgLayer: 0,
                                isMinimized: false)
        XCTAssertEqual(WindowClassifier.classify(facts), .skip(.notStandardWindow))
    }

    func testSkipsWindowDeclaringItIsNotMain() {
        // 破坏点：删掉「AXMain 为 false 就跳过」，看图窗口/临时弹窗会被当主窗口搬走
        let facts = WindowFacts(subrole: "AXStandardWindow",
                                isMain: false,
                                parentIsApp: true,
                                isResizable: true,
                                cgLayer: 0,
                                isMinimized: false)
        XCTAssertEqual(WindowClassifier.classify(facts), .skip(.notMainWindow))
    }

    func testSkipsModalDialogEvenIfStandardWindow() {
        // 破坏点：删掉「AXModal 为 true 就跳过」，自报 AXStandardWindow 的模态弹窗会被一起放大
        let facts = WindowFacts(subrole: "AXStandardWindow",
                                isMain: true,
                                parentIsApp: true,
                                isResizable: true,
                                cgLayer: 0,
                                isMinimized: false,
                                isModal: true)
        XCTAssertEqual(WindowClassifier.classify(facts), .skip(.modal))
    }

    func testSkipsFullScreenWindow() {
        let facts = WindowFacts(subrole: "AXStandardWindow",
                                isMain: true,
                                parentIsApp: true,
                                isResizable: true,
                                cgLayer: 0,
                                isMinimized: false,
                                isFullScreen: true)
        XCTAssertEqual(WindowClassifier.classify(facts), .skip(.fullScreen))
    }

    func testSkipsNonMinimizablePopupWindow() {
        // 破坏点：删掉「不可最小化就跳过」，禁用最小化的设置框/弹窗会被当主窗口调整尺寸
        let facts = WindowFacts(subrole: "AXStandardWindow",
                                isMain: true,
                                parentIsApp: true,
                                isResizable: true,
                                cgLayer: 0,
                                isMinimized: false,
                                isMinimizable: false)
        XCTAssertEqual(WindowClassifier.classify(facts), .skip(.notMinimizable))
    }

    func testSkipsInvisibleWindow() {
        // 破坏点：删掉 alpha 守卫，alpha == 0 的隐藏/预热窗会被归位
        let facts = WindowFacts(subrole: "AXStandardWindow",
                                isMain: true,
                                parentIsApp: true,
                                isResizable: true,
                                cgLayer: 0,
                                isMinimized: false,
                                alpha: 0.0)
        XCTAssertEqual(WindowClassifier.classify(facts), .skip(.invisible))
    }

    func testMainOnlyScopeSkipsPopupWhenMainWindowAlreadyExists() {
        // 破坏点：主窗已存在时，Electron/Qt 的标准窗口弹窗在 mainOnly 模式下仍被放大/搬屏
        let facts = WindowFacts(subrole: "AXStandardWindow",
                                isMain: true,
                                parentIsApp: true,
                                isResizable: true,
                                cgLayer: 0,
                                isMinimized: false)
        XCTAssertEqual(
            WindowClassifier.classify(facts, scope: .mainOnly, hasOtherManagedWindow: true),
            .skip(.secondaryWindow)
        )
        // 没有其他主窗时（首次启动或关主窗后重开），正常归位
        XCTAssertEqual(
            WindowClassifier.classify(facts, scope: .mainOnly, hasOtherManagedWindow: false),
            .manage
        )
        // 多窗模式（.all）下，即使已有主窗也继续管理
        XCTAssertEqual(
            WindowClassifier.classify(facts, scope: .all, hasOtherManagedWindow: true),
            .manage
        )
    }

    func testIsSizeConstrainedDetectsFixedAndMaxSizePopups() {
        // 固定尺寸弹窗：请求拉大到 1536x840，实际纹丝不动
        XCTAssertTrue(WindowClassifier.isSizeConstrained(
            before: CGSize(width: 480, height: 360),
            requested: CGSize(width: 1536, height: 840),
            after: CGSize(width: 480, height: 360)
        ))
        // maxSize 受限弹窗：只拉大到 600x450（远小于 1536x840）
        XCTAssertTrue(WindowClassifier.isSizeConstrained(
            before: CGSize(width: 480, height: 360),
            requested: CGSize(width: 1536, height: 840),
            after: CGSize(width: 600, height: 450)
        ))
        // 正常主窗口（含终端字符网格对齐带来的少量像素误差）：不算受限
        XCTAssertFalse(WindowClassifier.isSizeConstrained(
            before: CGSize(width: 900, height: 600),
            requested: CGSize(width: 1536, height: 840),
            after: CGSize(width: 1528, height: 832)
        ))
        // 本来就差不多大，不需要明显改动：不算受限
        XCTAssertFalse(WindowClassifier.isSizeConstrained(
            before: CGSize(width: 1530, height: 838),
            requested: CGSize(width: 1536, height: 840),
            after: CGSize(width: 1530, height: 838)
        ))
    }

    func testRuleBackwardCompatibleJSONDecodingDefaultsToMainOnly() throws {
        // 旧版 rules.json 不含 windowScope 字段时，解码默认 effectiveWindowScope == .mainOnly
        let json = """
        {"bundleID":"com.bytedance.macos.feishu","appName":"飞书","scale":0.8}
        """.data(using: .utf8)!
        let rule = try JSONDecoder().decode(Rule.self, from: json)
        XCTAssertNil(rule.windowScope)
        XCTAssertEqual(rule.effectiveWindowScope, .mainOnly)
        XCTAssertEqual(rule.summary, "80%")

        let multiJSON = """
        {"bundleID":"com.google.Chrome","appName":"Google Chrome","scale":0.8,"windowScope":"all"}
        """.data(using: .utf8)!
        let multiRule = try JSONDecoder().decode(Rule.self, from: multiJSON)
        XCTAssertEqual(multiRule.effectiveWindowScope, .all)
        XCTAssertEqual(multiRule.summary, "80% · 多窗")
    }
}
