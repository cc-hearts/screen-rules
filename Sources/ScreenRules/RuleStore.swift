import Foundation

enum RuleTarget: String, Codable {
    case main, secondary
    var displayName: String { self == .main ? "主屏" : "副屏" }
}

/// 窗口作用范围：控制只管主窗口（跳过后续弹出层），还是管理该 App 的所有标准窗口
enum WindowScope: String, Codable {
    case mainOnly
    case all

    var displayName: String {
        switch self {
        case .mainOnly: return "仅主窗口"
        case .all:      return "所有窗口"
        }
    }
}

struct Rule: Codable {
    var bundleID: String
    var appName: String
    var target: RuleTarget?         // nil = 屏幕位置跟随系统默认
    var scale: Double?              // nil = 尺寸跟随系统默认；0.8 表示窗口占目标屏可见区域的 80%
    var inputSourceID: String?      // nil = 输入法跟随系统；否则切到该 App 时自动切换
    var windowScope: WindowScope?   // nil = 默认 .mainOnly（已有主窗时跳过后续弹窗）

    var effectiveWindowScope: WindowScope { windowScope ?? .mainOnly }

    /// 菜单里展示用，如「副屏 · 80%」或「80% · 多窗」；屏幕与尺寸都未设置时返回 nil
    var summary: String? {
        var parts: [String] = []
        if let t = target { parts.append(t.displayName) }
        if let s = scale { parts.append("\(Int(s * 100))%") }
        guard !parts.isEmpty else { return nil }
        if effectiveWindowScope == .all { parts.append("多窗") }
        return parts.joined(separator: " · ")
    }
}

/// 规则持久化: ~/Library/Application Support/ScreenRules/rules.json
final class RuleStore {
    static let shared = RuleStore()
    private(set) var rules: [String: Rule] = [:]   // bundleID -> rule
    private var lastLoadedModDate: Date?

    var configFileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ScreenRules", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("rules.json")
    }

    private init() { load() }

    func rule(for bundleID: String) -> Rule? { rules[bundleID] }

    var sortedRules: [Rule] { rules.values.sorted { $0.appName < $1.appName } }

    /// 外部手工编辑 rules.json 时自动热重载
    func reloadIfNeeded() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: configFileURL.path),
              let modDate = attrs[.modificationDate] as? Date else { return }
        if lastLoadedModDate == nil || modDate > lastLoadedModDate! {
            load()
            SRLog.log("rules reloaded from disk (\(rules.count) rules)")
        }
    }

    func setTarget(bundleID: String, appName: String, target: RuleTarget?) {
        var rule = rules[bundleID] ?? Rule(bundleID: bundleID, appName: appName, target: nil, scale: nil, inputSourceID: nil, windowScope: nil)
        rule.appName = appName
        rule.target = target
        store(rule)
    }

    func setScale(bundleID: String, appName: String, scale: Double?) {
        var rule = rules[bundleID] ?? Rule(bundleID: bundleID, appName: appName, target: nil, scale: nil, inputSourceID: nil, windowScope: nil)
        rule.appName = appName
        rule.scale = scale
        store(rule)
    }

    func setInputSource(bundleID: String, appName: String, inputSourceID: String?) {
        var rule = rules[bundleID] ?? Rule(bundleID: bundleID, appName: appName, target: nil, scale: nil, inputSourceID: nil, windowScope: nil)
        rule.appName = appName
        rule.inputSourceID = inputSourceID
        store(rule)
    }

    func setWindowScope(bundleID: String, appName: String, scope: WindowScope) {
        guard var rule = rules[bundleID] else { return }
        rule.appName = appName
        rule.windowScope = (scope == .mainOnly) ? nil : scope
        store(rule)
    }

    /// 三项核心规则都为空时删除整条规则
    private func store(_ rule: Rule) {
        if rule.target == nil && rule.scale == nil && rule.inputSourceID == nil {
            rules.removeValue(forKey: rule.bundleID)
        } else {
            rules[rule.bundleID] = rule
        }
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: configFileURL),
              let list = try? JSONDecoder().decode([Rule].self, from: data) else { return }
        rules = Dictionary(list.map { ($0.bundleID, $0) }, uniquingKeysWith: { a, _ in a })
        if let attrs = try? FileManager.default.attributesOfItem(atPath: configFileURL.path),
           let modDate = attrs[.modificationDate] as? Date {
            lastLoadedModDate = modDate
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(sortedRules) else { return }
        try? data.write(to: configFileURL, options: .atomic)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: configFileURL.path),
           let modDate = attrs[.modificationDate] as? Date {
            lastLoadedModDate = modDate
        }
    }
}
