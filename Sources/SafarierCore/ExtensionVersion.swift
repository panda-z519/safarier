import Foundation

/// 全仓库统一的浏览器扩展语义版本号解析、比较与展示工具。
/// 支持可选 `v`/`V` 前缀、任意段数字（含 4 段 Chrome 版本及 `_N` 重打包后缀）以及预发布后缀（如 `-beta`、`-rc.1`、`b2`）。
public struct ExtensionVersion: Comparable, Equatable, Hashable, CustomStringConvertible, Sendable {
    /// 预发布标识符：纯非负整数按数值比较，文本按小写 ASCII 字典序比较；数值优先级低于文本（SemVer 规范）。
    public enum PreReleaseToken: Equatable, Hashable, Comparable, Sendable {
        case number(UInt64)
        case text(String)

        public static func < (lhs: PreReleaseToken, rhs: PreReleaseToken) -> Bool {
            switch (lhs, rhs) {
            case let (.number(a), .number(b)):
                return a < b
            case let (.text(a), .text(b)):
                return a < b
            case (.number, .text):
                return true
            case (.text, .number):
                return false
            }
        }
    }

    /// 规范化后的核心数字段（已剔除末尾多余的 `0`，至少保留 1 段以保证 `1.0 == 1.0.0` 且哈希一致）。
    public let numbers: [UInt64]
    /// 预发布后缀标记；为空表示正式版，任何预发布版严格小于同核心数字段的正式版。
    public let preRelease: [PreReleaseToken]

    public var description: String {
        let core = numbers.map(String.init).joined(separator: ".")
        guard !preRelease.isEmpty else { return core }
        let suffix = preRelease.map { token -> String in
            switch token {
            case .number(let n): return String(n)
            case .text(let s): return s
            }
        }.joined(separator: ".")
        return "\(core)-\(suffix)"
    }

    public init?(_ raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        // 剥离可选前导 `v` / `V`（仅当后续首字符为 ASCII 数字时剥离，避免误伤普通英文词）。
        let strippedPrefix = text.drop(while: { $0 == "v" || $0 == "V" })
        if let first = strippedPrefix.first, first.isASCII, first.isNumber {
            text = String(strippedPrefix)
        }

        // 构建元数据（`+...`）不参与版本优先级比较。
        if let plusIndex = text.firstIndex(of: "+") {
            text = String(text[..<plusIndex])
        }
        guard !text.isEmpty else { return nil }

        // 拆分显式 `-` 预发布后缀；若存在 `-` 但其后为空（如 `"1.0-"`），视为非法格式。
        let corePart: Substring
        let explicitPreRelease: String?
        if let dashIndex = text.firstIndex(of: "-") {
            corePart = text[..<dashIndex]
            let tail = String(text[text.index(after: dashIndex)...])
            guard !tail.isEmpty else { return nil }
            explicitPreRelease = tail
        } else {
            corePart = text[...]
            explicitPreRelease = nil
        }
        guard !corePart.isEmpty else { return nil }

        // 按 `.` 与 `_` 切分核心段（兼容 Chrome 扩展目录 `1.10.0_1` 重打包版本号）。
        let rawSegments = corePart.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "." || $0 == "_" })
        var parsedNumbers: [UInt64] = []
        var trailingPreReleaseParts: [String] = []

        for (index, segment) in rawSegments.enumerated() {
            guard !segment.isEmpty else { return nil }

            if segment.allSatisfy({ $0.isASCII && $0.isNumber }) {
                guard let value = UInt64(segment) else { return nil }
                parsedNumbers.append(value)
                continue
            }

            // 兼容紧贴在数字后的预发布写法（如 `1.0b2`、`1.2.3rc1`）。
            let digitsPrefix = segment.prefix(while: { $0.isASCII && $0.isNumber })
            if !digitsPrefix.isEmpty {
                guard let value = UInt64(digitsPrefix) else { return nil }
                parsedNumbers.append(value)
                let remainder = String(segment.dropFirst(digitsPrefix.count))
                if !remainder.isEmpty {
                    trailingPreReleaseParts.append(remainder)
                }
            } else {
                // 如 `1.2.alpha`：首个非数字段及后续全部并入预发布段。
                guard !parsedNumbers.isEmpty else { return nil }
                trailingPreReleaseParts.append(String(segment))
            }

            let remainingIndex = index + 1
            if remainingIndex < rawSegments.count {
                for extra in rawSegments[remainingIndex...] {
                    guard !extra.isEmpty else { return nil }
                    trailingPreReleaseParts.append(String(extra))
                }
            }
            break
        }

        guard !parsedNumbers.isEmpty else { return nil }

        // 剔除末尾多余的 `0`，保证 `1.0 == 1.0.0` 且满足 Hashable 契约。
        while parsedNumbers.count > 1, parsedNumbers.last == 0 {
            parsedNumbers.removeLast()
        }

        if let explicitPreRelease {
            trailingPreReleaseParts.append(explicitPreRelease)
        }

        var tokens: [PreReleaseToken] = []
        for part in trailingPreReleaseParts {
            tokens.append(contentsOf: Self.tokenizePreRelease(part))
        }
        if !trailingPreReleaseParts.isEmpty && tokens.isEmpty {
            return nil
        }

        self.numbers = parsedNumbers
        self.preRelease = tokens
    }

    public static func < (lhs: ExtensionVersion, rhs: ExtensionVersion) -> Bool {
        let maxCount = max(lhs.numbers.count, rhs.numbers.count)
        for index in 0..<maxCount {
            let left = index < lhs.numbers.count ? lhs.numbers[index] : 0
            let right = index < rhs.numbers.count ? rhs.numbers[index] : 0
            if left != right {
                return left < right
            }
        }

        // 核心数字段相等时：有预发布标记的版本严格小于无预发布标记的正式版。
        switch (lhs.preRelease.isEmpty, rhs.preRelease.isEmpty) {
        case (true, true):
            return false
        case (false, true):
            return true
        case (true, false):
            return false
        case (false, false):
            let minCount = min(lhs.preRelease.count, rhs.preRelease.count)
            for index in 0..<minCount {
                if lhs.preRelease[index] != rhs.preRelease[index] {
                    return lhs.preRelease[index] < rhs.preRelease[index]
                }
            }
            return lhs.preRelease.count < rhs.preRelease.count
        }
    }

    /// 比较两个原始版本字符串；若某一方无法解析为语义版本，优先认为合法语义版本更高，均无法解析时回退自然排序。
    public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        switch (ExtensionVersion(lhs), ExtensionVersion(rhs)) {
        case let (.some(l), .some(r)):
            if l < r { return .orderedAscending }
            if r < l { return .orderedDescending }
            return .orderedSame
        case (.some, .none):
            return .orderedDescending
        case (.none, .some):
            return .orderedAscending
        case (.none, .none):
            let leftTrimmed = lhs.trimmingCharacters(in: .whitespacesAndNewlines)
            let rightTrimmed = rhs.trimmingCharacters(in: .whitespacesAndNewlines)
            return leftTrimmed.compare(rightTrimmed, options: [.caseInsensitive, .numeric])
        }
    }

    /// 判断候选版本号是否严格高于当前版本号。
    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        compare(candidate, current) == .orderedDescending
    }

    /// 输出统一单 `v` 前缀的展示版本号（如 `"1.2.0"`、`"v1.2.0"`、`"vv1.2.0"` 均规范化为 `"v1.2.0"`）。
    public static func displayString(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let stripped = trimmed.drop(while: { $0 == "v" || $0 == "V" })
        if let first = stripped.first, first.isASCII, first.isNumber {
            return "v\(stripped)"
        }
        return trimmed
    }

    // MARK: - 内部词法切分

    /// 将预发布段按分隔符和字母/数字边界切分为有序 token（如 `"rc1"` → `[.text("rc"), .number(1)]`）。
    private static func tokenizePreRelease(_ raw: String) -> [PreReleaseToken] {
        var tokens: [PreReleaseToken] = []
        let pieces = raw.split(whereSeparator: { $0 == "." || $0 == "-" || $0 == "_" })
        for piece in pieces {
            var current = ""
            var currentIsDigit: Bool?

            func flush() {
                guard !current.isEmpty else { return }
                if currentIsDigit == true, let number = UInt64(current) {
                    tokens.append(.number(number))
                } else {
                    tokens.append(.text(current.lowercased()))
                }
                current.removeAll(keepingCapacity: true)
            }

            for char in piece {
                let isDigit = char.isASCII && char.isNumber
                if let active = currentIsDigit, active != isDigit {
                    flush()
                }
                currentIsDigit = isDigit
                current.append(char)
            }
            flush()
        }
        return tokens
    }
}
