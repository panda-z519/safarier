import Foundation

/// 按 Tampermonkey `@version` 规范比较用户脚本版本号：
/// 以 `.` 分段，缺失段补 `0`，每段依次拆分为「数字、文本、数字、尾部文本」；
/// 相同数字下无后缀版本高于带文本后缀版本（例如 `1.10 > 1.9`、`1.1 > 1.1a`），同时兼容常见前导 `v`/`V` 数字前缀（如 `v2.0 > 1.0.0`）。
public enum UserScriptVersion {
    public static func compare(_ left: String, _ right: String) -> ComparisonResult {
        let a = parts(left)
        let b = parts(right)
        for index in 0..<max(a.count, b.count) {
            let result = compare(
                part: index < a.count ? a[index] : "",
                index < b.count ? b[index] : ""
            )
            if result != .orderedSame { return result }
        }
        return .orderedSame
    }

    public static func isNewer(_ candidate: String, than installed: String) -> Bool {
        compare(candidate, installed) == .orderedDescending
    }

    private static func parts(_ version: String) -> [Substring] {
        var trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)[...]
        if let first = trimmed.first, first == "v" || first == "V",
           let second = trimmed.dropFirst().first, second.isASCIIDigit {
            trimmed = trimmed.dropFirst()
        }
        return trimmed.split(separator: ".", omittingEmptySubsequences: false)
    }

    private static func compare(part left: Substring, _ right: Substring) -> ComparisonResult {
        var a = left
        var b = right
        var result = compareNumbers(takeNumber(&a), takeNumber(&b))
        if result == .orderedSame { result = compareTexts(takeText(&a), takeText(&b)) }
        if result == .orderedSame { result = compareNumbers(takeNumber(&a), takeNumber(&b)) }
        // 第二段数字后的剩余内容视为整体文本比较：`2023-08-17` < `2023-08-17_14-04`。
        return result == .orderedSame ? compareTexts(a, b) : result
    }

    /// 保留纯数字字符串避免超长日期版本号溢出整数类型。
    private static func takeNumber(_ text: inout Substring) -> (negative: Bool, digits: Substring) {
        var rest = text
        let negative = rest.first == "-" && rest.dropFirst().first?.isASCIIDigit == true
        if negative { rest.removeFirst() }
        let digits = rest.prefix { $0.isASCIIDigit }
        // 仅整段形如 `-1` 才视为负数；`2023-08` 中的连字符属于文本段。
        guard !negative || digits.count == rest.count else { return (false, "") }
        text = rest.dropFirst(digits.count)
        return (negative, digits.drop { $0 == "0" })
    }

    private static func takeText(_ text: inout Substring) -> Substring {
        let result = text.prefix { !$0.isASCIIDigit }
        text = text.dropFirst(result.count)
        return result
    }

    private static func compareNumbers(
        _ a: (negative: Bool, digits: Substring),
        _ b: (negative: Bool, digits: Substring)
    ) -> ComparisonResult {
        let aNegative = a.negative && !a.digits.isEmpty
        let bNegative = b.negative && !b.digits.isEmpty
        if aNegative != bNegative { return aNegative ? .orderedAscending : .orderedDescending }
        var result: ComparisonResult = a.digits == b.digits ? .orderedSame : .orderedAscending
        if a.digits.count != b.digits.count {
            result = a.digits.count < b.digits.count ? .orderedAscending : .orderedDescending
        } else if a.digits > b.digits {
            result = .orderedDescending
        }
        guard aNegative, result != .orderedSame else { return result }
        return result == .orderedAscending ? .orderedDescending : .orderedAscending
    }

    private static func compareTexts(_ a: Substring, _ b: Substring) -> ComparisonResult {
        if a.isEmpty || b.isEmpty {
            return a.isEmpty == b.isEmpty ? .orderedSame : (a.isEmpty ? .orderedDescending : .orderedAscending)
        }
        return String(a).compare(String(b), options: .numeric, range: nil, locale: Locale(identifier: "en_US"))
    }
}

private extension Character {
    var isASCIIDigit: Bool { "0" <= self && self <= "9" }
}
