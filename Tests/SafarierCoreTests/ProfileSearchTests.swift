import XCTest
@testable import SafarierCore

final class ProfileSearchTests: XCTestCase {
    private typealias Value = ProfileSearch.FieldValue

    /// 以环境名作为反查键，让断言结果直接可读。
    private func index(_ items: [(String, [Value])]) -> (search: ProfileSearch, names: [UUID: String]) {
        var names: [UUID: String] = [:]
        let built = items.map { name, values -> ProfileSearch.Item in
            let id = UUID()
            names[id] = name
            return .init(id: id, values: [Value(.name, name)] + values)
        }
        return (ProfileSearch(items: built), names)
    }

    private func find(_ query: String, in names: [String]) -> [String] {
        find(query, in: names.map { ($0, []) })
    }

    private func find(_ query: String, in items: [(String, [Value])]) -> [String] {
        let (search, names) = index(items)
        return search.search(query).compactMap { names[$0.id] }
    }

    /// 返回名称中高亮命中的片段列表。
    private func matchedName(_ query: String, in name: String) -> [String]? {
        let (search, _) = index([(name, [])])
        return search.search(query).first?.nameRanges.map { String(name[$0]) }
    }

    // MARK: - 分词与规范化

    func testBlankQueryReturnsEverythingInOrder() {
        for query in ["", "  ", ",，、", "https://"] {
            XCTAssertEqual(find(query, in: ["b", "a", "c"]), ["b", "a", "c"], query)
            XCTAssertTrue(ProfileSearch.isBlank(query))
        }
        XCTAssertFalse(ProfileSearch.isBlank("a"))
    }

    func testEveryWordHasToMatchSomewhere() {
        let items: [(String, [Value])] = [
            ("Shop", [Value(.notes, "alice@example.com"), Value(.proxy, "US exit")]),
            ("Shop 2", [Value(.notes, "bob@example.com"), Value(.proxy, "US exit")]),
        ]
        XCTAssertEqual(find("us alice", in: items), ["Shop"])
        XCTAssertEqual(find("alice, shop", in: items), ["Shop"])
        XCTAssertEqual(find("alice bob", in: items), [])
    }

    func testCaseAccentsAndWidthAreIgnored() {
        XCTAssertEqual(find("CAFE", in: ["Café Zürich"]), ["Café Zürich"])
        XCTAssertEqual(find("zürich", in: ["Cafe Zurich"]), ["Cafe Zurich"])
        XCTAssertEqual(find("ｓｈｏｐ３", in: ["Shop3"]), ["Shop3"])
        XCTAssertEqual(find("shop3", in: ["ＳＨＯＰ３"]), ["ＳＨＯＰ３"])
        XCTAssertEqual(find("instagram", in: ["INSTAGRAM"]), ["INSTAGRAM"])
        XCTAssertEqual(find("istanbul", in: ["İstanbul", "ıstanbul"]), ["İstanbul", "ıstanbul"])
        XCTAssertEqual(find("магазин", in: ["МАГАЗИН 1"]), ["МАГАЗИН 1"])
        XCTAssertEqual(find("美区\u{3000}3", in: ["美区 3"]), ["美区 3"], "全角空格同样作为分词符")
    }

    // MARK: - 排序权重

    func testBetterMatchKindsComeFirst() {
        XCTAssertEqual(
            find("work", in: ["Homework", "My Workshop", "My Work", "Workshop", "Work"]),
            ["Work", "Workshop", "My Work", "My Workshop", "Homework"]
        )
        XCTAssertEqual(find("tok", in: ["Stoke", "TikTok"]), ["TikTok", "Stoke"], "驼峰内部大写字母也视为词首")
    }

    func testNameBeatsNotesBeatsExitBeatsAddress() {
        XCTAssertEqual(
            find("amazon", in: [
                ("d", [Value(.url, "https://amazon.com")]),
                ("c2", [Value(.subscription, "amazon")]),
                ("c1", [Value(.proxy, "amazon")]),
                ("b", [Value(.notes, "old amazon login")]),
                ("My amazonia", []),
            ]),
            ["My amazonia", "b", "c2", "c1", "d"]
        )
    }

    func testLocalFieldRankingTiers() {
        XCTAssertEqual(
            find("tokyo", in: [
                ("url-hit", [Value(.url, "https://tokyo.example.com")]),
                ("nic-hit", [Value(.networkInterface, "Tokyo Fiber")]),
                ("proxy-hit", [Value(.proxy, "Tokyo SOCKS")]),
                ("notes-hit", [Value(.notes, "tokyo backup account")]),
                ("group-hit", [Value(.groupName, "Tokyo 运营")]),
                ("My Tokyo Box", []),
            ]),
            ["My Tokyo Box", "group-hit", "notes-hit", "nic-hit", "proxy-hit", "url-hit"]
        )
    }

    func testNumbersInNamesAreWholeNumbers() {
        let names = ["Account 13", "Account 30", "30 days", "Account 103", "Account 3", "Account 03", "号3"]
        XCTAssertEqual(Array(find("3", in: names).prefix(3)), ["Account 3", "Account 03", "号3"])
        XCTAssertEqual(Set(find("3", in: names)), Set(names), "其余含 3 的环境仍应能搜到")
        XCTAssertEqual(find("account 3", in: names).first, "Account 3")
        XCTAssertEqual(find("account3", in: ["Account13", "Account30", "Account3"]), ["Account3", "Account30"])
        XCTAssertEqual(find("13", in: ["Account 1 of 3", "Account 13"]), ["Account 13"], "数字不做离散字母猜测")
    }

    func testQueryInOnePieceComesFirst() {
        XCTAssertEqual(find("account 3", in: ["3 Account", "Account 3 old", "Account 3"]).prefix(2), ["Account 3", "Account 3 old"])
    }

    func testTiesKeepTheGivenOrder() {
        XCTAssertEqual(find("shop", in: ["Shop C", "Shop A", "Shop B"]), ["Shop C", "Shop A", "Shop B"])
    }

    // MARK: - 拼音检索

    func testChineseIsFoundByPronunciation() {
        for query in ["支付宝", "付", "zhifubao", "ZhiFuBao", "zfb", "zhif", "zhifb", "zfbao", "fubao", "z", "zh"] {
            XCTAssertEqual(find(query, in: ["支付宝"]), ["支付宝"], query)
        }
        for query in ["zhifubaox", "zbf", "hifu", "b"] {
            XCTAssertEqual(find(query, in: ["支付宝"]), [], query)
        }
    }

    func testPronunciationWinsOverInitialsAndTextOverBoth() {
        XCTAssertEqual(find("fu", in: ["发票屋 复", "富", "fu"]), ["fu", "发票屋 复", "富"])
        XCTAssertEqual(find("sh", in: ["上海", "Shop"]), ["Shop", "上海"])
        XCTAssertEqual(find("xian", in: ["西安"]), ["西安"], "双音节组合也可按连续拼音命中")
        XCTAssertEqual(find("mei", in: ["买二一", "美区"]), ["美区"])
    }

    func testCharactersWithSeveralReadings() {
        XCTAssertEqual(find("yinhang", in: ["银行"]), ["银行"])
        XCTAssertEqual(find("yh", in: ["银行"]), ["银行"])
        XCTAssertEqual(find("chongqing", in: ["重庆"]), ["重庆"])
        XCTAssertEqual(find("cq", in: ["重庆"]), ["重庆"])
        XCTAssertEqual(find("zhongyao", in: ["重要"]), ["重要"])
        XCTAssertEqual(find("yinyue", in: ["音乐"]), ["音乐"])
        XCTAssertEqual(find("kuaile", in: ["快乐"]), ["快乐"])
        for query in ["lvse", "luse", "lyuse"] { XCTAssertEqual(find(query, in: ["绿色"]), ["绿色"], query) }
        for query in ["nvzhuang", "nuzhuang"] { XCTAssertEqual(find(query, in: ["女装"]), ["女装"], query) }
    }

    func testMixedText() {
        let name = "TikTok 美区 3"
        for query in ["tiktok", "tiktok meiqu", "tiktokmeiqu", "tiktokmq", "mq", "mq3", "meiqu3", "tik 3", "美区 3", "mei区"] {
            XCTAssertEqual(find(query, in: [name]), [name], query)
        }
        XCTAssertEqual(find("mq3", in: ["美区 13", "美区 3"]), ["美区 3"])
    }

    func testOneOrTwoInitialsDoNotFindEveryChineseNote() {
        let items: [(String, [Value])] = [("Shop", [Value(.notes, "这是主要的收款账号，不要修改密码")])]
        XCTAssertEqual(find("s", in: [("X", items[0].1)]), [])
        XCTAssertEqual(find("sk", in: [("X", items[0].1)]), [])
        XCTAssertEqual(find("skz", in: [("X", items[0].1)]), ["X"])
        XCTAssertEqual(find("shoukuan", in: [("X", items[0].1)]), ["X"])
    }

    // MARK: - 本地独有字段：分组名与锁定物理网卡

    func testGroupNameSupportsChinesePinyinAndInitials() throws {
        let items: [(String, [Value])] = [
            ("Store A", [Value(.groupName, "跨境电商"), Value(.proxy, "US Exit")]),
            ("Store B", [Value(.groupName, "美区运营"), Value(.proxy, "JP Exit")]),
            ("Finance", [Value(.groupName, "银行收款")]),
        ]

        // 中文直匹配、全拼、大小写无关、首字母（含 2 字母与多字母）
        for query in ["跨境电商", "跨境", "kuajingdianshang", "KuaJing", "kjds", "kj"] {
            XCTAssertEqual(find(query, in: items), ["Store A"], query)
        }
        for query in ["美区", "meiqu", "mq", "mqyy"] {
            XCTAssertEqual(find(query, in: items), ["Store B"], query)
        }
        for query in ["yinhang", "yh", "yhsk"] {
            XCTAssertEqual(find(query, in: items), ["Finance"], query)
        }
        // 多词 AND：跨名称、代理与分组拼音组合检索
        XCTAssertEqual(find("store kjds", in: items), ["Store A"])
        XCTAssertEqual(find("jp mq", in: items), ["Store B"])
        XCTAssertEqual(find("us mq", in: items), [])

        // 验证匹配原因字段与高亮范围
        let (search, _) = index(items)
        let result = try XCTUnwrap(search.search("kjds").first)
        XCTAssertTrue(result.nameRanges.isEmpty)
        XCTAssertEqual(result.otherMatches.map(\.field), [.groupName])
        let match = try XCTUnwrap(result.otherMatches.first)
        XCTAssertEqual(match.ranges.map { String(match.text[$0]) }, ["跨境电商"])
    }

    func testNetworkInterfaceMatchesDisplayNameAndInterfaceName() throws {
        let items: [(String, [Value])] = [
            ("Direct USB", [
                Value(.networkInterface, "USB 10/100/1000 LAN"),
                Value(.networkInterface, "en7"),
            ]),
            ("Direct WiFi", [
                Value(.networkInterface, "Wi-Fi"),
                Value(.networkInterface, "en0"),
            ]),
            ("Direct TB", [
                Value(.networkInterface, "雷雳以太网"),
                Value(.networkInterface, "en5"),
            ]),
        ]

        XCTAssertEqual(find("en7", in: items), ["Direct USB"])
        XCTAssertEqual(find("EN0", in: items), ["Direct WiFi"])
        XCTAssertEqual(find("usb lan", in: items), ["Direct USB"])
        XCTAssertEqual(find("usb en7", in: items), ["Direct USB"])
        XCTAssertEqual(find("wi-fi", in: items), ["Direct WiFi"])
        for query in ["雷雳", "leili", "llytw", "yitaiwang", "en5", "llytw en5"] {
            XCTAssertEqual(find(query, in: items), ["Direct TB"], query)
        }

        let (search, _) = index(items)
        let en7Result = try XCTUnwrap(search.search("en7").first)
        XCTAssertEqual(en7Result.otherMatches.map(\.field), [.networkInterface])
        let en7Match = try XCTUnwrap(en7Result.otherMatches.first)
        XCTAssertEqual(en7Match.text, "en7")
        XCTAssertEqual(en7Match.ranges.map { String(en7Match.text[$0]) }, ["en7"])

        let nameAndInterface = try XCTUnwrap(search.search("usb en7").first)
        XCTAssertEqual(nameAndInterface.nameRanges.map { String("Direct USB"[$0]) }, ["USB"])
        XCTAssertEqual(nameAndInterface.otherMatches.map(\.field), [.networkInterface])
        XCTAssertEqual(nameAndInterface.otherMatches.map(\.text), ["en7"])

        let combined = try XCTUnwrap(search.search("lan en7").first)
        XCTAssertTrue(combined.nameRanges.isEmpty)
        XCTAssertEqual(combined.otherMatches.map(\.field), [.networkInterface, .networkInterface])
        XCTAssertEqual(combined.otherMatches.map(\.text), ["USB 10/100/1000 LAN", "en7"])
    }

    func testProfileItemInitializerCoversGroupNameProxyChainAndPinnedNetworkInterface() throws {
        let group = ProfileGroup(name: "主力账号")
        let entryProxy = ProxySettings(name: "东京入口", kind: .socks5, host: "198.51.100.1", port: 1080)
        let exitProxy = ProxySettings(
            name: "美西住宅",
            kind: .socks5,
            host: "203.0.113.10",
            port: 1080,
            username: "secret-user",
            upstream: .proxy(entryProxy.id)
        )
        let sub = Subscription(
            name: "高速机场",
            url: URL(string: "https://sub.example.com/feed")!,
            nodes: [SubscriptionNode(name: "新加坡 01", type: .socks, server: "sg.example.com", serverPort: 443)]
        )

        let proxied = Profile(
            name: "Shop Alpha",
            mode: .persistent,
            proxyID: exitProxy.id,
            notes: "主店后台",
            startupTabs: [
                StartupTab(url: URL(string: "https://seller.example.com/dashboard")!, isEnabled: true),
                StartupTab(url: URL(string: "https://paused.example.com")!, isEnabled: false),
            ],
            groupID: group.id
        )
        let pinnedNIC = Profile(
            name: "Bank Direct",
            mode: .persistent,
            bypassSystemProxy: true,
            localNetworkInterface: LocalNetworkInterfacePin(
                serviceID: "svc-usb",
                displayName: "USB 10/100/1000 LAN",
                interfaceName: "en7"
            ),
            groupID: group.id
        )
        let fallbackNIC = Profile(
            name: "Minimal NIC",
            mode: .persistent,
            bypassSystemProxy: true,
            localNetworkInterface: LocalNetworkInterfacePin(
                serviceID: "svc-en0",
                displayName: "",
                interfaceName: "en0"
            )
        )
        let subscribed = Profile(
            name: "Media Hub",
            mode: .persistent,
            subscriptionID: sub.id,
            nodeName: "新加坡 01"
        )
        let customOutbound = Profile(
            name: "Custom Box",
            mode: .persistent,
            customOutboundJSON: #"{"type":"socks","password":"top-secret-password"}"#
        )

        let proxies = [entryProxy.id: entryProxy, exitProxy.id: exitProxy]
        let subs = [sub.id: sub]
        let groups = [group.id: group.name]

        let profiles = [proxied, pinnedNIC, fallbackNIC, subscribed, customOutbound]
        let items = profiles.map { profile in
            ProfileSearch.Item(
                profile: profile,
                groupName: profile.groupID.flatMap { groups[$0] },
                proxy: { proxies[$0] },
                subscription: { subs[$0] }
            )
        }
        let search = ProfileSearch(items: items)

        // 分组名（中文/全拼/首字母）同时命中同组环境
        XCTAssertEqual(search.search("主力账号").map(\.id), [proxied.id, pinnedNIC.id])
        XCTAssertEqual(search.search("zhuli").map(\.id), [proxied.id, pinnedNIC.id])
        XCTAssertEqual(search.search("zlzh").map(\.id), [proxied.id, pinnedNIC.id])

        // 独立代理名、host:port、前置代理名与启动页签均可命中，凭据与暂停页签不可命中
        XCTAssertEqual(search.search("美西住宅").map(\.id), [proxied.id])
        XCTAssertEqual(search.search("mxzz").map(\.id), [proxied.id])
        XCTAssertEqual(search.search("203.0.113.10").map(\.id), [proxied.id])
        XCTAssertEqual(search.search("东京入口").map(\.id), [proxied.id])
        XCTAssertEqual(search.search("seller.example.com").map(\.id), [proxied.id])
        XCTAssertEqual(search.search("paused.example.com").map(\.id), [])
        XCTAssertEqual(search.search("secret-user").map(\.id), [])

        // 订阅名与节点名可命中
        XCTAssertEqual(search.search("高速机场").map(\.id), [subscribed.id])
        XCTAssertEqual(search.search("gsjc xjp").map(\.id), [subscribed.id])

        // 锁定物理网卡展示名与接口名均可命中，且分组名 + 网卡可组合 AND 查询
        XCTAssertEqual(search.search("USB").map(\.id), [pinnedNIC.id])
        XCTAssertEqual(search.search("en7").map(\.id), [pinnedNIC.id])
        XCTAssertEqual(search.search("zlzh en7").map(\.id), [pinnedNIC.id])

        // 展示名为空时 resolvedDisplayName == trimmedInterfaceName，应去重只产出 1 条网卡匹配
        let fallbackResult = try XCTUnwrap(search.search("en0").first)
        XCTAssertEqual(fallbackResult.id, fallbackNIC.id)
        XCTAssertEqual(fallbackResult.otherMatches.count, 1)
        XCTAssertEqual(fallbackResult.otherMatches.first?.field, .networkInterface)
        XCTAssertEqual(fallbackResult.otherMatches.first?.text, "en0")

        // 自定义出站 JSON 绝不被索引，避免泄漏凭据
        XCTAssertEqual(search.search("top-secret-password").map(\.id), [])
    }

    // MARK: - 离散字母兜底

    func testScatteredLettersAreTheLastResort() {
        XCTAssertEqual(find("fb", in: ["Facebook"]), ["Facebook"])
        XCTAssertEqual(find("fb", in: ["Facebook", "FB ads"]), ["FB ads"], "离散猜测不与真实命中混排")
        XCTAssertEqual(find("fb", in: [("Facebook", []), ("x", [Value(.url, "https://fb.com")])]), ["x"])
        XCTAssertEqual(find("cb", in: ["Facebook"]), [], "必须从词首字母开始")
        XCTAssertEqual(find("fk", in: ["Fine and quite long name of a bank"]), [], "字母间距过远不匹配")
        XCTAssertEqual(find("fb", in: [("x", [Value(.notes, "facebook")])]), [], "仅限名称字段")
        let many = (1...30).map { "Facebook \($0)" }
        XCTAssertEqual(find("fbk", in: many), Array(many.prefix(ProfileSearch.maximumScatteredResults)))
    }

    // MARK: - 命中解释与摘录

    func testNameRangesMarkWhatMatched() {
        XCTAssertEqual(matchedName("zfb", in: "我的支付宝 2"), ["支付宝"])
        XCTAssertEqual(matchedName("fubao", in: "支付宝"), ["付宝"])
        XCTAssertEqual(matchedName("cafe 3", in: "My Café 3"), ["Café", "3"])
        XCTAssertEqual(matchedName("mq3", in: "TikTok 美区 3"), ["美区 3"])
        XCTAssertEqual(matchedName("fb", in: "Facebook"), ["F", "b"])
        XCTAssertEqual(matchedName("ab bc", in: "abc"), ["abc"], "重叠范围应合并为一个")
        XCTAssertEqual(matchedName("👩‍💻", in: "Dev 👩‍💻 box"), ["👩‍💻"])
    }

    func testOtherFieldsSayWhyAResultMatched() throws {
        let (search, _) = index([("Shop", [Value(.notes, "alice@example.com"), Value(.proxy, "alice exit")])])
        let result = try XCTUnwrap(search.search("shop alice").first)
        XCTAssertEqual(result.nameRanges.count, 1)
        XCTAssertEqual(result.otherMatches.map(\.field), [.notes])
        let match = try XCTUnwrap(result.otherMatches.first)
        XCTAssertEqual(match.ranges.map { String(match.text[$0]) }, ["alice"])
        XCTAssertEqual(try XCTUnwrap(search.search("shop").first).otherMatches, [])
    }

    func testExcerptKeepsTheHitVisibleOnOneLine() throws {
        let notes = String(repeating: "first line\n", count: 20) + "alice\nlast" + String(repeating: " more", count: 20)
        let (search, _) = index([("Shop", [Value(.notes, notes)])])
        let match = try XCTUnwrap(search.search("alice").first?.otherMatches.first)
        let excerpt = match.excerpt(maxLength: 40)
        XCTAssertEqual(excerpt.text.count, 42, excerpt.text)
        XCTAssertTrue(excerpt.text.hasPrefix("…") && excerpt.text.hasSuffix("…"))
        XCTAssertFalse(excerpt.text.contains(where: \.isNewline))
        XCTAssertEqual(excerpt.ranges.map { String(excerpt.text[$0]) }, ["alice"])

        let short = ProfileSearch.Match(field: .url, text: "a.com", ranges: ["a.com".startIndex..<"a.com".endIndex])
        XCTAssertEqual(short.excerpt().text, "a.com")
        XCTAssertEqual(short.excerpt().ranges.map { String("a.com"[$0]) }, ["a.com"])
    }

    func testAddressesMatchWithAndWithoutScheme() {
        let items: [(String, [Value])] = [("a", [Value(.url, "https://seller.example.com/login")]), ("b", [Value(.url, "http://other.example")])]
        XCTAssertEqual(find("https://seller.example.com/login", in: items), ["a"])
        XCTAssertEqual(find("seller.example", in: items), ["a"])
        XCTAssertEqual(find("https", in: items), [], "所有网址都有协议头，不应把协议头当有效检索词")
    }

    // MARK: - 增量复用

    func testRebuiltIndexSeesChangesAndKeepsTheRest() {
        let first = ProfileSearch.Item(id: UUID(), values: [Value(.name, "支付宝")])
        let second = ProfileSearch.Item(id: UUID(), values: [Value(.name, "Old")])
        let index = ProfileSearch(items: [first, second])
        let renamed = ProfileSearch.Item(id: second.id, values: [Value(.name, "New")])
        let rebuilt = ProfileSearch(items: [renamed, first], reusing: index)
        XCTAssertEqual(rebuilt.search("").map(\.id), [second.id, first.id])
        XCTAssertEqual(rebuilt.search("new").map(\.id), [second.id])
        XCTAssertEqual(rebuilt.search("old").map(\.id), [])
        XCTAssertEqual(rebuilt.search("zfb").map(\.id), [first.id])
    }

    // MARK: - 回归：多音字回溯复杂度与有效时区检索

    /// 30+ 个连续多音字在尾部不匹配时不能触发指数级回溯，必须在毫秒级返回。
    func testLongPolyphonicPinyinMismatchFinishesInMilliseconds() {
        let repeatedZhe = String(repeating: "着", count: 36)
        let mixedPolyphonic = String(repeating: "着差称长重", count: 8) // 40 个常见多音字
        let (search, names) = index([
            (repeatedZhe, []),
            (mixedPolyphonic, []),
        ])

        let worstQueries = [
            String(repeating: "zh", count: 19) + "x",
            String(repeating: "z", count: 35) + "x",
            String(repeating: "zhchchchch", count: 3) + "zhchchx",
            String(repeating: "zcccz", count: 7) + "x",
        ]

        let started = CFAbsoluteTimeGetCurrent()
        for query in worstQueries {
            XCTAssertEqual(search.search(query).compactMap { names[$0.id] }, [], query)
        }
        // 正向超长多音字匹配也应保持毫秒级且结果正确。
        let matchedQuery = String(repeating: "z", count: 30) + "zhe"
        XCTAssertEqual(search.search(matchedQuery).compactMap { names[$0.id] }, [repeatedZhe])
        let elapsed = CFAbsoluteTimeGetCurrent() - started
        XCTAssertLessThan(elapsed, 0.2, "30+ 个连续多音字回溯查询耗时异常：\(elapsed)s")
    }

    /// 有效时区字段支持短名与 IANA 标识检索、UTC 去重、遵循排序层级，且开启跟随代理时忽略历史残留时区。
    func testTimezoneFieldMatchesEffectiveTimezoneAndIgnoresStaleFollowProxy() throws {
        let explicitLA = Profile(
            name: "US Shop",
            mode: .persistent,
            timeZoneIdentifier: "America/Los_Angeles",
            followProxyTimeZone: false
        )
        let explicitUTC = Profile(
            name: "Global Cron",
            mode: .persistent,
            timeZoneIdentifier: "UTC",
            followProxyTimeZone: false
        )
        let followProxyStale = Profile(
            name: "Dynamic Exit",
            mode: .persistent,
            timeZoneIdentifier: "Asia/Tokyo",
            followProxyTimeZone: true
        )

        let items = [
            ProfileSearch.Item(profile: explicitLA, timeZoneLabel: "Los Angeles"),
            ProfileSearch.Item(profile: explicitUTC, timeZoneLabel: "UTC"),
            ProfileSearch.Item(profile: followProxyStale, timeZoneLabel: "跟随代理"),
        ]
        let search = ProfileSearch(items: items)

        for query in ["los angeles", "los_angeles", "America/Los_Angeles", "america"] {
            let results = search.search(query)
            XCTAssertEqual(results.map(\.id), [explicitLA.id], query)
            XCTAssertEqual(results.first?.otherMatches.map(\.field), [.timezone], query)
        }

        let utcResult = try XCTUnwrap(search.search("utc").first)
        XCTAssertEqual(utcResult.id, explicitUTC.id)
        XCTAssertEqual(utcResult.otherMatches.count, 1, "短名与原值相同时应去重")
        XCTAssertEqual(utcResult.otherMatches.first?.field, .timezone)

        // 开启跟随代理时，旧的手动 timeZoneIdentifier 绝不能被命中，但有效标签“跟随代理”可搜到。
        XCTAssertEqual(search.search("tokyo").map(\.id), [])
        XCTAssertEqual(search.search("asia").map(\.id), [])
        for query in ["跟随代理", "gensuidaili", "gsdl"] {
            let results = search.search(query)
            XCTAssertEqual(results.map(\.id), [followProxyStale.id], query)
            XCTAssertEqual(results.first?.otherMatches.map(\.field), [.timezone], query)
        }

        // 时区排序层级位于出口（代理/物理网卡）之后、启动网址之前。
        XCTAssertEqual(
            find("tokyo", in: [
                ("url-hit", [Value(.url, "https://tokyo.example.com")]),
                ("tz-hit", [Value(.timezone, "Asia/Tokyo")]),
                ("proxy-hit", [Value(.proxy, "Tokyo SOCKS")]),
            ]),
            ["proxy-hit", "tz-hit", "url-hit"]
        )
    }
}
