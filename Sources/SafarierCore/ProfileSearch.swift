import Foundation

/// 按用户常用来回忆环境的标签进行检索与排序：名称、所属分组名、备注、出口（代理/订阅节点/订阅/锁定物理网卡）、有效时区、启动网址。
/// 索引在构建时一次性完成字符折叠与拼音展开，查询阶段只做整数序列比对。
///
/// 查询中的每个词都必须在某处命中（多词 AND）。结果先按命中字段层级排序，再按匹配质量（`MatchKind`）排序，
/// 同分时保持输入条目的原始顺序。
public struct ProfileSearch: Sendable {
    public enum Field: Int, CaseIterable, Sendable {
        case name
        case groupName
        case notes
        case proxy
        case node
        case subscription
        case networkInterface
        case timezone
        case url

        /// 出口方式（独立代理、订阅节点、订阅、锁定物理网卡）同属一档：用户通常只记出口标识而不区分底层类型。
        var tier: Int {
            switch self {
            case .name: return 0
            case .groupName: return 1
            case .notes: return 2
            case .proxy, .node, .subscription, .networkInterface: return 3
            case .timezone: return 4
            case .url: return 5
            }
        }
    }

    /// 匹配质量，从高到低排列。
    public enum MatchKind: Int, Comparable, Sendable {
        /// 整个字段完全匹配。
        case exact
        /// 字段前缀匹配。
        case prefix
        /// 完整词匹配。
        case word
        /// 词首前缀匹配。
        case wordStart
        case substring
        /// 中文按全拼匹配（最后一个音节允许未输完）。
        case pinyin
        /// 中文按首字母或首字母与全拼混排匹配。
        case initials
        /// 仅名称兜底：按顺序离散出现的字母。
        case scattered

        public static func < (lhs: MatchKind, rhs: MatchKind) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public struct FieldValue: Equatable, Sendable {
        public let field: Field
        public let text: String

        public init(_ field: Field, _ text: String) {
            self.field = field
            // 几乎所有网址都带协议头：若保留 scheme，搜 "http" 会命中所有带启动页的环境。
            self.text = field == .url ? ProfileSearch.withoutScheme(text) : text
        }
    }

    public struct Item: Equatable, Sendable {
        public let id: UUID
        public let values: [FieldValue]

        public init(id: UUID, values: [FieldValue]) {
            self.id = id
            self.values = values.filter { !$0.text.isEmpty }
        }

        /// 从环境记录及其关联的分组名、有效时区标签、代理与订阅构造搜索条目。
        /// 显式纳入名称、所属分组名、备注、出口代理（含前置代理/订阅节点）、锁定物理网卡（展示名与 BSD 接口名）、
        /// 有效时区（开启「跟随代理」时忽略历史遗留的手动 IANA 标识）和启用的启动网址；
        /// 不会收录代理用户名与自定义 sing-box JSON，避免搜索结果回显凭据。
        public init(
            profile: Profile,
            groupName: String? = nil,
            timeZoneLabel: String? = nil,
            proxy: (UUID) -> ProxySettings? = { _ in nil },
            subscription: (UUID) -> Subscription? = { _ in nil }
        ) {
            var collected: [FieldValue] = [.init(.name, profile.name)]
            if let trimmedGroup = groupName?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmedGroup.isEmpty {
                collected.append(.init(.groupName, trimmedGroup))
            }
            collected.append(.init(.notes, profile.notes))

            func addSubscriptionNode(subscriptionID: UUID, nodeName: String) {
                collected.append(.init(.node, nodeName))
                if let sub = subscription(subscriptionID) {
                    collected.append(.init(.subscription, sub.name))
                }
            }

            switch profile.outbound {
            case .proxy(let id):
                if let exit = proxy(id) {
                    collected.append(.init(.proxy, exit.name))
                    collected.append(.init(.proxy, "\(exit.host):\(exit.port)"))
                    switch exit.upstream {
                    case .proxy(let upstreamID):
                        if let entry = proxy(upstreamID) {
                            collected.append(.init(.proxy, entry.name))
                        }
                    case .node(let subscriptionID, let nodeName):
                        addSubscriptionNode(subscriptionID: subscriptionID, nodeName: nodeName)
                    case .custom, nil:
                        break
                    }
                }
            case .subscriptionNode(let subscriptionID, let nodeName):
                addSubscriptionNode(subscriptionID: subscriptionID, nodeName: nodeName)
            case .direct(_, let localInterface):
                if let pin = localInterface {
                    let displayName = pin.resolvedDisplayName
                    let interfaceName = pin.trimmedInterfaceName
                    if !displayName.isEmpty {
                        collected.append(.init(.networkInterface, displayName))
                    }
                    if !interfaceName.isEmpty,
                       displayName.caseInsensitiveCompare(interfaceName) != .orderedSame {
                        collected.append(.init(.networkInterface, interfaceName))
                    }
                }
            case .customSingbox:
                // 自定义出站 JSON 可能包含认证信息，且用户通常不会靠 JSON 内容检索环境。
                break
            }

            var timeZoneValues: [String] = []
            func appendTimeZone(_ raw: String?) {
                guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return }
                if !timeZoneValues.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                    timeZoneValues.append(trimmed)
                }
            }
            appendTimeZone(timeZoneLabel)
            if !profile.followProxyTimeZone,
               let identifier = profile.timeZoneIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
               !identifier.isEmpty {
                let shortName = (identifier.split(separator: "/").last.map(String.init) ?? identifier)
                    .replacingOccurrences(of: "_", with: " ")
                appendTimeZone(shortName)
                appendTimeZone(identifier)
            }
            collected += timeZoneValues.map { FieldValue(.timezone, $0) }

            collected += profile.startupURLs.map { FieldValue(.url, $0.absoluteString) }
            self.init(id: profile.id, values: collected)
        }
    }

    /// 单个字段内的命中文本与高亮范围。
    public struct Match: Equatable, Sendable {
        public let field: Field
        public let text: String
        public let ranges: [Range<String.Index>]

        public init(field: Field, text: String, ranges: [Range<String.Index>]) {
            self.field = field
            self.text = text
            self.ranges = ranges
        }

        /// 生成围绕首个命中点的单行摘录（备注可能有多页长）。
        public func excerpt(maxLength: Int = 48) -> (text: String, ranges: [Range<String.Index>]) {
            let characters = Array(text)
            var offsets = ranges.map { range -> Range<Int> in
                let start = text.distance(from: text.startIndex, to: range.lowerBound)
                return start..<(start + text.distance(from: range.lowerBound, to: range.upperBound))
            }
            var start = 0
            var end = characters.count
            if characters.count > maxLength, let first = offsets.first {
                // 命中前留少量上下文，命中后留更多上下文。
                start = max(0, min(first.lowerBound - maxLength / 4, characters.count - maxLength))
                end = min(characters.count, max(start + maxLength, first.upperBound))
            }
            var line: [Character] = characters[start..<end].map { $0.isNewline ? " " : $0 }
            if start > 0 { line.insert("…", at: 0) }
            if end < characters.count { line.append("…") }
            let shift = start - (start > 0 ? 1 : 0)
            offsets = offsets.compactMap {
                let clamped = $0.clamped(to: start..<end)
                return clamped.isEmpty ? nil : (clamped.lowerBound - shift)..<(clamped.upperBound - shift)
            }
            let result = String(line)
            return (result, offsets.map {
                result.index(result.startIndex, offsetBy: $0.lowerBound)..<result.index(result.startIndex, offsetBy: $0.upperBound)
            })
        }
    }

    public struct Result: Equatable, Identifiable, Sendable {
        public let id: UUID
        /// 环境名称中命中的字符范围。
        public let nameRanges: [Range<String.Index>]
        /// 名称之外的命中字段（分组、备注、代理、节点、订阅、物理网卡、时区、网址），用于向用户解释为何出现在结果中。
        public let otherMatches: [Match]

        public init(id: UUID, nameRanges: [Range<String.Index>], otherMatches: [Match]) {
            self.id = id
            self.nameRanges = nameRanges
            self.otherMatches = otherMatches
        }
    }

    /// 离散字母匹配仅作兜底猜测：只在没有任何真实命中时返回，且限制最大条数。
    public static let maximumScatteredResults = 8

    private let entries: [Entry]

    /// `previous` 允许直接复用未发生变化的条目预处理结果，避免重建整份拼音索引。
    public init(items: [Item], reusing previous: ProfileSearch? = nil) {
        let known = Dictionary((previous?.entries ?? []).map { ($0.item.id, $0) }, uniquingKeysWith: { first, _ in first })
        var pinyin = Pinyin()
        entries = items.map { item in
            if let entry = known[item.id], entry.item == item { return entry }
            return Entry(item: item, texts: item.values.map { PreparedText($0.text, pinyin: &pinyin) })
        }
    }

    /// 查询不包含有效检索词时返回 true；此时 `search` 会按原顺序返回所有条目。
    public static func isBlank(_ query: String) -> Bool { tokens(in: query).isEmpty }

    public func search(_ query: String) -> [Result] {
        let tokens = Self.tokens(in: query)
        guard !tokens.isEmpty else {
            return entries.map { Result(id: $0.item.id, nameRanges: [], otherMatches: []) }
        }
        let phrase = Token(Array(tokens.map(\.scalars).joined(separator: [0x20])))

        var hits: [(entry: Entry, hits: [Hit], score: Score)] = []
        for (position, entry) in entries.enumerated() {
            var found: [Hit] = []
            for token in tokens {
                guard let hit = entry.bestHit(for: token) else { break }
                found.append(hit)
            }
            guard found.count == tokens.count else { continue }
            hits.append((entry, found, Score(
                scattered: found.contains { $0.kind == .scattered },
                cost: found.reduce(0) { $0 + $1.cost },
                phrase: entry.phraseRank(phrase),
                position: position
            )))
        }
        if hits.contains(where: { !$0.score.scattered }) {
            hits.removeAll { $0.score.scattered }
        }
        hits.sort { $0.score < $1.score }
        if hits.first?.score.scattered == true { hits = Array(hits.prefix(Self.maximumScatteredResults)) }
        return hits.map { $0.entry.result(for: $0.hits) }
    }

    // MARK: - Query

    struct Token {
        let scalars: [UInt32]
        let isNumberStart: Bool
        let isNumberEnd: Bool
        /// 拼音查询可以混排汉字和数字，但至少需要包含一个拉丁字母。
        let hasLatinLetter: Bool
        let isAllLetters: Bool

        init(_ scalars: [UInt32]) {
            self.scalars = scalars
            isNumberStart = scalars.first.map(CharacterClass.isDigit) ?? false
            isNumberEnd = scalars.last.map(CharacterClass.isDigit) ?? false
            hasLatinLetter = scalars.contains { (0x61...0x7A).contains($0) }
            isAllLetters = scalars.allSatisfy { CharacterClass($0) == .letter }
        }
    }

    static func tokens(in query: String) -> [Token] {
        query.split { $0.isWhitespace || ",，、;；".contains($0) }
            .map { Token(Folding.scalars(of: withoutScheme(String($0)))) }
            .filter { !$0.scalars.isEmpty }
    }

    private static func withoutScheme(_ text: String) -> String {
        for scheme in ["https://", "http://"] where text.lowercased().hasPrefix(scheme) {
            return String(text.dropFirst(scheme.count))
        }
        return text
    }

    // MARK: - Ranking

    private struct Score: Comparable {
        let scattered: Bool
        let cost: Int
        let phrase: Int
        let position: Int

        static func < (lhs: Score, rhs: Score) -> Bool {
            if lhs.scattered != rhs.scattered { return rhs.scattered }
            if lhs.cost != rhs.cost { return lhs.cost < rhs.cost }
            if lhs.phrase != rhs.phrase { return lhs.phrase < rhs.phrase }
            return lhs.position < rhs.position
        }
    }

    private struct Hit {
        let valueIndex: Int
        let field: Field
        let kind: MatchKind
        /// 对应原文中的字符偏移范围。
        let ranges: [Range<Int>]

        /// 字段层级优先决定排序；同一层级内 `MatchKind` 数量小于步长 16，不会跨层级反转。
        var cost: Int { kind == .scattered ? 1000 : field.tier * 16 + kind.rawValue }
    }

    private struct Entry: Sendable {
        let item: Item
        let texts: [PreparedText]

        func bestHit(for token: Token) -> Hit? {
            var best: Hit?
            for (index, text) in texts.enumerated() {
                let field = item.values[index].field
                // 低优先级字段无法击败高优先级字段的真实命中；离散匹配无法击败任何真实命中。
                if let best, best.kind != .scattered, field.tier > best.field.tier { continue }
                guard let match = text.bestMatch(for: token, in: field) else { continue }
                let hit = Hit(valueIndex: index, field: field, kind: match.kind, ranges: match.ranges)
                if best == nil || hit.cost < best!.cost { best = hit }
            }
            return best
        }

        /// 当分词得分相同时，整句连续出现在名称中的结果优先。
        func phraseRank(_ phrase: Token) -> Int {
            guard let index = item.values.firstIndex(where: { $0.field == .name }),
                  let match = texts[index].literalMatch(for: phrase) else { return 4 }
            switch match.kind {
            case .exact: return 0
            case .prefix: return 1
            case .word, .wordStart: return 2
            default: return 3
            }
        }

        func result(for hits: [Hit]) -> Result {
            var ranges: [Int: [Range<Int>]] = [:]
            for hit in hits { ranges[hit.valueIndex, default: []] += hit.ranges }
            var nameRanges: [Range<String.Index>] = []
            var others: [Match] = []
            for index in ranges.keys.sorted() {
                let value = item.values[index]
                let converted = Self.merged(ranges[index] ?? []).map { range -> Range<String.Index> in
                    let start = value.text.index(value.text.startIndex, offsetBy: range.lowerBound)
                    return start..<value.text.index(start, offsetBy: range.count)
                }
                if value.field == .name {
                    nameRanges = converted
                } else {
                    others.append(Match(field: value.field, text: value.text, ranges: converted))
                }
            }
            return Result(id: item.id, nameRanges: nameRanges, otherMatches: others)
        }

        private static func merged(_ ranges: [Range<Int>]) -> [Range<Int>] {
            var out: [Range<Int>] = []
            for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                if let last = out.last, range.lowerBound <= last.upperBound {
                    out[out.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
                } else {
                    out.append(range)
                }
            }
            return out
        }
    }
}

// MARK: - Text

private enum CharacterClass {
    case letter, digit, han, separator

    static func isDigit(_ scalar: UInt32) -> Bool { (0x30...0x39).contains(scalar) }

    static func isHan(_ scalar: UInt32) -> Bool {
        switch scalar {
        case 0x3007, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x323AF: return true
        default: return false
        }
    }

    init(_ scalar: UInt32) {
        if Self.isDigit(scalar) {
            self = .digit
        } else if (0x61...0x7A).contains(scalar) {
            self = .letter
        } else if Self.isHan(scalar) {
            self = .han
        } else if let value = Unicode.Scalar(scalar), value.properties.isAlphabetic {
            self = .letter
        } else {
            self = .separator
        }
    }
}

private enum Folding {
    /// Unicode 不会把这些字符归为带变音符字母，但用户通常会按无修饰拉丁字母输入。
    private static let plain: [Character: String] = ["ı": "i", "ł": "l", "ø": "o", "đ": "d", "ß": "ss", "æ": "ae", "œ": "oe"]

    static func scalars(of character: Character) -> [UInt32] {
        if let ascii = character.asciiValue, character != "\r\n" {
            return [UInt32((0x41...0x5A).contains(ascii) ? ascii + 0x20 : ascii)]
        }
        // 不传 locale：避免土耳其语环境下把 "I" 折叠成 "ı" 导致搜不到 "Instagram"。
        let folded = String(character).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).lowercased()
        return folded.flatMap { Array((plain[$0] ?? String($0)).unicodeScalars) }.map(\.value)
    }

    static func scalars(of text: String) -> [UInt32] { text.flatMap { scalars(of: $0) } }
}

/// 单个字段的预处理表示：已折叠大小写/全半角/变音符号，并在含中文时展开拼音。
private struct PreparedText: Sendable {
    /// 供拼音匹配使用的字符单元，与原文字符一一对应。
    private struct Unit: Sendable {
        let character: Int
        let scalars: [UInt32]
        /// 仅汉字非空。
        let syllables: [[UInt32]]
        let isSeparator: Bool
        let startsWord: Bool
    }

    private let scalars: [UInt32]
    /// 每个折叠标量对应的原文字符偏移。
    private let characters: [Int]
    private let startsWord: [Bool]
    /// 不含汉字时为空数组，避免无谓遍历。
    private let units: [Unit]

    init(_ text: String, pinyin: inout Pinyin) {
        var scalars: [UInt32] = []
        var characters: [Int] = []
        var startsWord: [Bool] = []
        var units: [Unit] = []
        var previous = CharacterClass.separator
        var previousIsLowercase = false
        var hasHan = false
        for (offset, character) in text.enumerated() {
            let folded = Folding.scalars(of: character)
            guard let first = folded.first else { continue }
            let kind = CharacterClass(first)
            let isUppercase = character.isUppercase
            let starts = kind != .separator && (kind != previous || (kind == .letter && isUppercase && previousIsLowercase))
            for (index, scalar) in folded.enumerated() {
                scalars.append(scalar)
                characters.append(offset)
                startsWord.append(index == 0 && starts)
            }
            var syllables: [[UInt32]] = []
            if kind == .han {
                hasHan = true
                syllables = pinyin.syllables(of: character)
            }
            units.append(Unit(character: offset, scalars: folded, syllables: syllables,
                              isSeparator: kind == .separator, startsWord: starts))
            previous = kind
            previousIsLowercase = character.isLowercase
        }
        self.scalars = scalars
        self.characters = characters
        self.startsWord = startsWord
        self.units = hasHan ? units : []
    }

    typealias Found = (kind: ProfileSearch.MatchKind, ranges: [Range<Int>])

    func bestMatch(for token: ProfileSearch.Token, in field: ProfileSearch.Field) -> Found? {
        literalMatch(for: token) ?? pinyinMatch(for: token, in: field) ?? (field == .name ? scatteredMatch(for: token) : nil)
    }

    // MARK: Literal

    func literalMatch(for token: ProfileSearch.Token) -> Found? {
        let needle = token.scalars
        guard let first = needle.first, needle.count <= scalars.count else { return nil }
        var best: Found?
        for start in 0...(scalars.count - needle.count) where scalars[start] == first {
            let end = start + needle.count
            guard scalars[start..<end].elementsEqual(needle) else { continue }
            let kind = self.kind(start: start, end: end, token: token)
            if best == nil || kind < best!.kind {
                best = (kind, [originalRange(start..<end)])
                if kind == .exact || kind == .prefix { break }
            }
        }
        return best
    }

    private func kind(start: Int, end: Int, token: ProfileSearch.Token) -> ProfileSearch.MatchKind {
        if start == 0, end == scalars.count { return .exact }
        // "3" 不应把 "13" 或 "30" 算作词首/整词，但前导零 "03" 视为同一个数。
        if token.isNumberStart, start > 0, CharacterClass.isDigit(scalars[start - 1]) {
            var index = start - 1
            while index >= 0, scalars[index] == 0x30 { index -= 1 }
            if index >= 0, CharacterClass.isDigit(scalars[index]) { return .substring }
            return endsWord(end) ? .word : .substring
        }
        if token.isNumberEnd, end < scalars.count, CharacterClass.isDigit(scalars[end]) { return .substring }
        if start == 0 { return .prefix }
        guard startsWord[start] else { return .substring }
        return endsWord(end) ? .word : .wordStart
    }

    private func endsWord(_ end: Int) -> Bool {
        end == scalars.count || startsWord[end] || CharacterClass(scalars[end]) == .separator
    }

    private func originalRange(_ range: Range<Int>) -> Range<Int> {
        characters[range.lowerBound]..<(characters[range.upperBound - 1] + 1)
    }

    // MARK: Pinyin

    /// 足够覆盖完整名称与分组的拼音输入，同时限制粘贴超长文本时的回溯开销。
    private static let maximumPinyinLength = 40

    private func pinyinMatch(for token: ProfileSearch.Token, in field: ProfileSearch.Field) -> Found? {
        guard !units.isEmpty, field != .url, token.hasLatinLetter, token.scalars.count <= Self.maximumPinyinLength else { return nil }
        // 单个字母几乎能命中任何中文文本的某个字；长备注也很容易巧合包含任意两个首字母。
        let isSingle = token.scalars.count == 1
        if isSingle, field != .name { return nil }
        let allowsInitials = field != .notes || token.scalars.count > 2

        var best: (abbreviated: Bool, range: Range<Int>)?
        var matcher = PinyinMatcher(units: units, allowsInitials: allowsInitials)
        for start in units.indices where !units[start].isSeparator {
            let unit = units[start]
            // 拉丁字母间只从词首起配；单字母查询只从一段连续汉字的开头起配。
            if unit.syllables.isEmpty || isSingle, !unit.startsWord { continue }
            guard let end = matcher.walk(
                from: start,
                token: token.scalars[...],
                abbreviated: false,
                readHan: false,
                fullSyllable: false
            ) else { continue }
            let range = unit.character..<(units[end.unit].character + 1)
            if best == nil || (best!.abbreviated && !end.abbreviated) { best = (end.abbreviated, range) }
            if !end.abbreviated { break }
        }
        guard let best else { return nil }
        return (best.abbreviated ? .initials : .pinyin, [best.range])
    }

    /// 带状态记忆表的拼音匹配器：通过 `(unitIndex, tokenStartIndex, flags)` 记忆失败与缩写命中状态，
    /// 并将首字母消费按 `length in [2, 1]` 去重，把多音字回溯的最坏时间复杂度严格封顶为 O(N * L)。
    private struct PinyinMatcher {
        let units: [Unit]
        let allowsInitials: Bool
        var failed: Set<UInt64> = []
        var abbreviatedMemo: [UInt64: Int] = [:]

        mutating func walk(
            from index: Int,
            token: ArraySlice<UInt32>,
            abbreviated: Bool,
            readHan: Bool,
            fullSyllable: Bool
        ) -> (unit: Int, abbreviated: Bool)? {
            guard index < units.count else { return nil }
            let stateKey: UInt64 = (UInt64(index) << 16)
                | (UInt64(token.startIndex) << 3)
                | (abbreviated ? 1 : 0)
                | (readHan ? 2 : 0)
                | (fullSyllable ? 4 : 0)
            if failed.contains(stateKey) { return nil }
            if let cachedUnit = abbreviatedMemo[stateKey] { return (cachedUnit, true) }

            let unit = units[index]

            if token.starts(with: unit.scalars) {
                let result = advance(
                    from: index,
                    token: token,
                    consumed: unit.scalars.count,
                    abbreviated: abbreviated,
                    readHan: readHan,
                    fullSyllable: fullSyllable
                )
                return record(result, for: stateKey)
            }
            // 用户输入 "TikTok 美区 3" 的拼音时通常不会敲空格（如 "tiktokmq3"）。
            if unit.isSeparator {
                let result = walk(
                    from: index + 1,
                    token: token,
                    abbreviated: abbreviated,
                    readHan: readHan,
                    fullSyllable: fullSyllable
                )
                return record(result, for: stateKey)
            }
            guard !unit.syllables.isEmpty else {
                failed.insert(stateKey)
                return nil
            }

            var fallback: (unit: Int, abbreviated: Bool)?
            for syllable in unit.syllables {
                if token.starts(with: syllable) {
                    if let found = advance(from: index, token: token, consumed: syllable.count, abbreviated: abbreviated, readHan: true, fullSyllable: true) {
                        if !found.abbreviated { return found }
                        if fallback == nil { fallback = found }
                    }
                } else if syllable.starts(with: token) {
                    // 正在输入中的音节："z" 或 "zh" 单独出现算首字母，"zhif" 算全拼前缀。
                    let isInitial = !fullSyllable && (token.count == 1 || PreparedText.isDoubleInitial(token))
                    if !(abbreviated || isInitial) { return (index, false) }
                    if allowsInitials, fallback == nil { fallback = (index, true) }
                }
            }
            guard allowsInitials else { return record(fallback, for: stateKey) }
            if fallback == nil {
                for length in [2, 1] where token.count > length {
                    let prefix = token.prefix(length)
                    if length == 2, !PreparedText.isDoubleInitial(prefix) { continue }
                    guard unit.syllables.contains(where: { $0.count > length && $0.starts(with: prefix) }) else { continue }
                    if let found = advance(from: index, token: token, consumed: length, abbreviated: true, readHan: true, fullSyllable: fullSyllable) {
                        fallback = found
                        break
                    }
                }
            }
            return record(fallback, for: stateKey)
        }

        private mutating func advance(
            from index: Int,
            token: ArraySlice<UInt32>,
            consumed: Int,
            abbreviated: Bool,
            readHan: Bool,
            fullSyllable: Bool
        ) -> (unit: Int, abbreviated: Bool)? {
            let rest = token.dropFirst(consumed)
            // 若全程没有通过汉字读音匹配，则属于字面匹配（前面已尝试过），不计为拼音命中。
            if rest.isEmpty { return readHan ? (index, abbreviated) : nil }
            return walk(from: index + 1, token: rest, abbreviated: abbreviated, readHan: readHan, fullSyllable: fullSyllable)
        }

        private mutating func record(_ result: (unit: Int, abbreviated: Bool)?, for stateKey: UInt64) -> (unit: Int, abbreviated: Bool)? {
            guard let result else {
                failed.insert(stateKey)
                return nil
            }
            if result.abbreviated {
                abbreviatedMemo[stateKey] = result.unit
            }
            return result
        }
    }

    /// 翘舌双声母：zh、ch、sh。
    private static func isDoubleInitial(_ scalars: ArraySlice<UInt32>) -> Bool {
        guard scalars.count == 2, let first = scalars.first, scalars.last == 0x68 else { return false }
        return first == 0x7A || first == 0x63 || first == 0x73
    }

    // MARK: Scattered letters

    private func scatteredMatch(for token: ProfileSearch.Token) -> Found? {
        // 排除数字（"13" 不应误匹配 "Account 1 of 3"）；过长词总能在某处凑齐字母。
        guard token.isAllLetters, (2...12).contains(token.scalars.count) else { return nil }
        var best: [Int]?
        for start in scalars.indices where startsWord[start] && scalars[start] == token.scalars[0] {
            var positions = [start]
            var index = start + 1
            for scalar in token.scalars.dropFirst() {
                while index < scalars.count, scalars[index] != scalar { index += 1 }
                guard index < scalars.count else { break }
                positions.append(index)
                index += 1
            }
            guard positions.count == token.scalars.count else { break }
            let span = positions.last! - start
            // 跨度过大的离散字母彼此毫无关联。
            guard span <= token.scalars.count * 5 else { continue }
            if best == nil || span < best!.last! - best!.first! { best = positions }
        }
        guard let best else { return nil }
        return (.scattered, best.map { originalRange($0..<($0 + 1)) })
    }
}
