import Foundation
import GRDB

/// 原版 DirectoryRule：按文件夹名称、相对路径或完整源目录路径排除、仅查看或例外保留。
/// 只判断文件所在的文件夹，不检查文件名；不区分大小写。例外保留优先于排除。
public struct DirectoryRule: Codable, Sendable, Hashable {
    public enum Action: String, Codable, Sendable, CaseIterable { case exclude, include, keep }
    public enum Target: String, Codable, Sendable { case name, path, sourcePath }
    public enum Match: String, Codable, Sendable, CaseIterable { case equals, contains, startsWith, wildcard, regex }
    public var action: Action
    public var target: Target
    public var match: Match
    public var pattern: String
    public var includeChildren: Bool
    public var enabled: Bool

    public init(action: Action, target: Target, match: Match, pattern: String, includeChildren: Bool = true, enabled: Bool = true) {
        self.action = action; self.target = target; self.match = match
        self.pattern = pattern; self.includeChildren = includeChildren; self.enabled = enabled
    }

    public func validate() throws {
        guard !pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, pattern.count <= 512,
              !pattern.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ReadingError("文件夹规则不能为空，且最多为 512 个字符。")
        }
        if match == .regex {
            _ = try expression()
            return
        }
        switch target {
        case .name where pattern.contains("/"):
            throw ReadingError("文件夹名称不应包含路径分隔符，请改用相对路径。")
        case .path where pattern.hasPrefix("/") || pattern.split(separator: "/", omittingEmptySubsequences: false)
                .contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }):
            throw ReadingError("请填写当前根目录内的相对文件夹路径。")
        case .sourcePath where (match == .equals || match == .startsWith) && !pattern.hasPrefix("/"):
            throw ReadingError("请填写以 / 开头的完整文件夹路径。")
        default: break
        }
    }

    /// 通配符匹配完整的名称或路径，* 和 ? 都不跨越文件夹层级。
    func expression() throws -> NSRegularExpression? {
        switch match {
        case .wildcard:
            let escaped = NSRegularExpression.escapedPattern(for: pattern)
                .replacingOccurrences(of: "\\*", with: "[^/]*").replacingOccurrences(of: "\\?", with: "[^/]")
            return try NSRegularExpression(pattern: "\\A" + escaped + "\\z", options: [.caseInsensitive])
        case .regex:
            // 原版用不回溯的正则引擎，不支持回溯引用和环视。
            let unsupported = ["(?=", "(?!", "(?<=", "(?<!", "\\k<"]
            if unsupported.contains(where: pattern.contains) || pattern.range(of: #"\\[1-9]"#, options: .regularExpression) != nil {
                throw ReadingError("正则不支持回溯引用或环视，请使用普通匹配、分组和重复。")
            }
            do { return try NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) }
            catch { throw ReadingError("正则表达式无效：" + pattern) }
        default: return nil
        }
    }
}

/// 每次查询编译一次，只对文件夹调用，不对单个文件调用。
package struct DirectoryRuleSet: @unchecked Sendable {
    private let rules: [(DirectoryRule, NSRegularExpression?)]
    private let includes: Bool
    package var active: Bool { !rules.isEmpty }

    package init(_ source: [DirectoryRule]) throws {
        guard source.count <= 64 else { throw ReadingError("最多支持 64 条文件夹规则。") }
        for rule in source { try rule.validate() }
        rules = try source.filter(\.enabled).map { ($0, try $0.expression()) }
        includes = rules.contains { $0.0.action == .include }
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive], locale: nil).precomposedStringWithCanonicalMapping
    }

    /// relative 是根目录内的相对文件夹（根为空字符串）；source 是完整路径。收藏夹没有相对路径。
    package func isVisible(relative: String?, source: String?) -> Bool {
        var included = !includes, excluded = false, kept = false
        for (rule, regex) in rules {
            let start: String?
            switch rule.target {
            case .name: start = relative ?? source
            case .path: start = relative
            case .sourcePath: start = source
            }
            guard var candidate = start else { continue }
            while candidate.count > 1 && candidate.hasSuffix("/") { candidate.removeLast() }
            let pattern = Self.fold(rule.target == .sourcePath && rule.match != .regex && rule.pattern.count > 1 && rule.pattern.hasSuffix("/")
                                    ? String(rule.pattern.dropLast()) : rule.pattern)
            while !candidate.isEmpty && candidate != "/" {
                var raw = candidate
                if rule.target == .name, let slash = candidate.lastIndex(of: "/") { raw = String(candidate[candidate.index(after: slash)...]) }
                let value = Self.fold(raw)
                let matched: Bool
                switch rule.match {
                case .equals: matched = value == pattern
                case .contains: matched = value.contains(pattern)
                case .startsWith: matched = value.hasPrefix(pattern)
                case .wildcard, .regex:
                    let range = NSRange(raw.startIndex..., in: raw)
                    matched = raw.count <= 4096 && regex?.firstMatch(in: raw, range: range) != nil
                }
                if matched {
                    switch rule.action {
                    case .keep: kept = true
                    case .include: included = true
                    case .exclude: excluded = true
                    }
                    break
                }
                guard rule.includeChildren, let slash = candidate.lastIndex(of: "/") else { break }
                candidate = String(candidate[..<slash])
            }
        }
        return kept || (included && !excluded)
    }
}

/// 扫描范围：是否包含隐藏项，以及不进入的文件夹（相对根目录）。改变后需要重新扫描。
package struct ScanScope: Sendable, Equatable {
    package var hidden = false
    package var direct = false
    package var skip: Set<String> = []
    package init(hidden: Bool = false, skip: Set<String> = []) { self.hidden = hidden; self.skip = skip }

    /// 一个路径组件能否进入：默认跳过以点开头的项；显示隐藏项时只跳过系统卷数据目录。
    package func allows(component: Substring) -> Bool {
        hidden ? !DirectoryScanner.systemStores.contains(String(component)) : !component.hasPrefix(".")
    }

    /// 相对路径是否在扫描范围外：任一组件不允许，或位于不扫描的文件夹之内。
    package func excludes(_ relative: String) -> Bool {
        let parts = relative.split(separator: "/")
        if parts.contains(where: { !allows(component: $0) }) { return true }
        guard !skip.isEmpty else { return false }
        var prefix = ""
        for part in parts {
            prefix = prefix.isEmpty ? String(part) : prefix + "/" + part
            if skip.contains(prefix) { return true }
        }
        return false
    }
}

/// 原版“预览筛选结果”：只计算文件夹规则，按当前已扫描的内容统计。
package struct RulePreview: Sendable, Equatable {
    package var shownFolders = 0, hiddenFolders = 0, shownFiles = 0, hiddenFiles = 0
    package var examples: [String] = []
}

extension Catalog {
    package func previewRules(_ rules: [DirectoryRule]) throws -> RulePreview {
        let set = try DirectoryRuleSet(rules)
        let folder = root.isFileURL
        let base = root.path == "/" ? "" : root.path
        return try pool.read { db in
            var preview = RulePreview()
            let rows = try Row.fetchAll(db, sql: "SELECT parent,count(*) FROM files WHERE present=1 GROUP BY parent ORDER BY parent")
            for row in rows {
                let parent: String = row[0], count: Int = row[1]
                let source = folder ? (parent.isEmpty ? root.path : base + "/" + parent) : parent
                if set.isVisible(relative: folder ? parent : nil, source: source) {
                    preview.shownFolders += 1
                    preview.shownFiles += count
                } else {
                    preview.hiddenFolders += 1
                    preview.hiddenFiles += count
                    if preview.examples.count < 20 { preview.examples.append(parent.isEmpty ? "当前文件夹" : parent) }
                }
            }
            return preview
        }
    }
}
