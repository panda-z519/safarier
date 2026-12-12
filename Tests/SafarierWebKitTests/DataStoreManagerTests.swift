import XCTest
import WebKit
@testable import SafarierWebKit
import SafarierCore

final class DataStoreManagerTests: XCTestCase {
    private var usedPersistentIDs: [UUID] = []

    @MainActor
    func testEphemeralProfileGetsNonPersistentStore() {
        let manager = DataStoreManager()
        let profile = Profile(name: "Eph", mode: .ephemeral)

        let first = manager.dataStore(for: profile)
        let second = manager.dataStore(for: profile)

        XCTAssertFalse(first.isPersistent)
        XCTAssertFalse(first === second)
    }

    @MainActor
    func testPersistentProfileGetsStoreWithProfileID() {
        let manager = DataStoreManager()
        let profile = Profile(name: "Per", mode: .persistent)
        usedPersistentIDs.append(profile.id)

        let store = manager.dataStore(for: profile)

        XCTAssertTrue(store.isPersistent)
        XCTAssertEqual(store.identifier, profile.id)
    }

    // MARK: - 照 Safari 建

    @MainActor
    private func statistics(_ store: WKWebsiteDataStore, _ symbols: DataStoreManager.Symbols = .webKit) throws -> Bool {
        try SPIRuntimeBridge.getBool(symbols.statisticsGetter, on: store).get()
    }

    /// 临时环境照 Safari 无痕的做法建：内存存储、两项配置开关回读一致、智能防跟踪开着。
    @MainActor
    func testSafariEphemeralStoreUsesNativeNonPersistentConfiguration() throws {
        let symbols = DataStoreManager.Symbols.webKit
        guard NSClassFromString(symbols.configurationClass) != nil else { throw XCTSkip("本机 WebKit 没有数据存储配置类") }
        let manager = DataStoreManager()
        let created = manager.safariDataStore(for: Profile(name: "Eph", mode: .ephemeral))
        XCTAssertFalse(created.store.isPersistent, "临时环境绝不落盘")
        guard case .active(let text) = created.state else { return XCTFail("\(created.state)") }
        XCTAssertTrue(text.contains("Safari 无痕同款内存数据存储（快速证书校验、缓存推测校验已打开，回读一致）"), text)
        XCTAssertTrue(text.contains("智能防跟踪（ITP）开启（回读一致）"), text)
        XCTAssertTrue(try statistics(created.store))
        XCTAssertFalse(created.store === manager.safariDataStore(for: Profile(name: "Eph", mode: .ephemeral)).store, "每次新建一个")
    }

    /// 本机没有这套接口：退回公开 API 的内存存储，照样隔离，如实说明。
    @MainActor
    func testSafariEphemeralStoreFallsBackWhenNativePathIsUnavailable() {
        var symbols = DataStoreManager.Symbols.webKit
        symbols.configurationClass = "_SafarierNoSuchDataStoreConfiguration"
        symbols.statisticsGetter = "_safarierNoSuchStatistics"
        symbols.statisticsSetter = "_setSafarierNoSuchStatistics:"
        let created = DataStoreManager(symbols: symbols).safariDataStore(for: Profile(name: "Eph", mode: .ephemeral))
        XCTAssertFalse(created.store.isPersistent)
        guard case .active(let text) = created.state else { return XCTFail("\(created.state)") }
        XCTAssertTrue(text.hasPrefix("WKWebsiteDataStore.nonPersistent()，窗口关闭即销毁；Safari 无痕数据存储配置不可用，已退回公开 API"), text)
        XCTAssertTrue(text.contains("本机引擎没有智能防跟踪开关，保持默认"), text)
    }

    /// 安全底线：原生路径建出来的若是持久存储（这里换成普通 init，本机实测得到的就是持久配置），绝不使用，退回内存存储并降级。
    @MainActor
    func testSafariEphemeralStoreNeverUsesAPersistentStore() throws {
        var symbols = DataStoreManager.Symbols.webKit
        guard NSClassFromString(symbols.configurationClass) != nil else { throw XCTSkip("本机 WebKit 没有数据存储配置类") }
        symbols.nonPersistentInitializer = "init"
        let created = DataStoreManager(symbols: symbols).safariDataStore(for: Profile(name: "Eph", mode: .ephemeral))
        XCTAssertFalse(created.store.isPersistent, "退回了内存存储")
        guard case .degraded(let text) = created.state else { return XCTFail("\(created.state)") }
        XCTAssertTrue(text.contains("没有生效") && text.contains("建出来的不是内存存储"), text)
    }

    /// 持久环境照旧绑定 profile 标识，另外确认智能防跟踪开着。
    @MainActor
    func testSafariPersistentStoreKeepsIdentifierAndEnablesStatistics() throws {
        let profile = Profile(name: "Per", mode: .persistent)
        usedPersistentIDs.append(profile.id)
        let created = DataStoreManager().safariDataStore(for: profile)
        XCTAssertTrue(created.store.isPersistent)
        XCTAssertEqual(created.store.identifier, profile.id)
        guard case .active(let text) = created.state else { return XCTFail("\(created.state)") }
        XCTAssertTrue(text.hasPrefix("WKWebsiteDataStore(forIdentifier: \(profile.id.uuidString))"), text)
        if WKWebsiteDataStore.instancesRespond(to: NSSelectorFromString(DataStoreManager.Symbols.webKit.statisticsSetter)) {
            XCTAssertTrue(try statistics(created.store))
        }
    }

    /// 配置工厂：开着 Safari 专有接口才照 Safari 建；独立代理照常配置在建出来的数据存储上。
    @MainActor
    func testFactoryUsesSafariDataStoreOnlyWithSafariAPIs() throws {
        let profile = Profile(name: "Eph", mode: .ephemeral)
        let proxy = ProxySettings(name: "x", kind: .socks5, host: "127.0.0.1", port: 20001)
        var withProxy = profile
        withProxy.proxyID = proxy.id
        let safari = WebViewConfigurationFactory(credentials: InMemoryCredentialStore(),
                                                 privacy: CompositePrivacyAdapter([PublicAPIPrivacyAdapter(), SPIPrivacyAdapter(features: .safariAPIs)]),
                                                 safariApplicationName: nil)
        let output = try safari.make(profile: withProxy, proxy: proxy, processLanguages: [])
        XCTAssertFalse(output.configuration.websiteDataStore.isPersistent)
        XCTAssertEqual(output.configuration.websiteDataStore.proxyConfigurations.count, 1, "代理配置在照 Safari 建的数据存储上照常生效")
        if NSClassFromString(DataStoreManager.Symbols.webKit.configurationClass) != nil {
            XCTAssertTrue(output.report[.dataIsolation].summary.contains("Safari 无痕同款内存数据存储"), output.report[.dataIsolation].summary)
        }

        let publicOnly = try WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), safariApplicationName: nil)
            .make(profile: profile, proxy: nil, processLanguages: [])
        XCTAssertEqual(publicOnly.report[.dataIsolation], .active("WKWebsiteDataStore.nonPersistent()，窗口关闭即销毁"), "只用公开 API 时不碰原生接口")
        XCTAssertTrue(publicOnly.configuration.preferences.javaScriptCanOpenWindowsAutomatically, "macOS 默认保留自动弹窗行为，不破坏既有环境")
    }

    /// 显式关闭智能防跟踪（ITP）时：持久与临时存储均可写入 false 并回读一致，且临时存储绝不落盘。
    @MainActor
    func testDisableTrackingPreventionAppliesAndReadsBackFalse() throws {
        let symbols = DataStoreManager.Symbols.webKit
        guard WKWebsiteDataStore.instancesRespond(to: NSSelectorFromString(symbols.statisticsSetter)) else {
            throw XCTSkip("本机 WebKit 没有智能防跟踪开关")
        }

        let persistent = Profile(name: "PerNoITP", mode: .persistent, disableTrackingPrevention: true)
        usedPersistentIDs.append(persistent.id)
        let perCreated = DataStoreManager().safariDataStore(for: persistent)
        XCTAssertTrue(perCreated.store.isPersistent)
        guard case .active(let perText) = perCreated.state else { return XCTFail("\(perCreated.state)") }
        XCTAssertTrue(perText.contains("智能防跟踪（ITP）已关闭（回读一致）"), perText)
        XCTAssertFalse(try statistics(perCreated.store))

        let ephemeral = Profile(name: "EphNoITP", mode: .ephemeral, disableTrackingPrevention: true)
        let ephCreated = DataStoreManager().safariDataStore(for: ephemeral)
        XCTAssertFalse(ephCreated.store.isPersistent, "关闭 ITP 时临时环境仍绝不落盘")
        guard case .active(let ephText) = ephCreated.state else { return XCTFail("\(ephCreated.state)") }
        XCTAssertTrue(ephText.contains("智能防跟踪（ITP）已关闭（回读一致）"), ephText)
        XCTAssertFalse(try statistics(ephCreated.store))

        // 引擎不支持 ITP 开关但用户显式要求关闭时，应如实报告 degraded。
        var missingSymbols = DataStoreManager.Symbols.webKit
        missingSymbols.statisticsGetter = "safarierNoSuchStatistics"
        missingSymbols.statisticsSetter = "setSafarierNoSuchStatistics:"
        let unsupported = DataStoreManager(symbols: missingSymbols).safariDataStore(for: ephemeral)
        guard case .degraded(let degradedText) = unsupported.state else { return XCTFail("\(unsupported.state)") }
        XCTAssertTrue(degradedText.contains("无法关闭"), degradedText)

        // 未启用 safari 特性时，只要显式开启 disableTrackingPrevention 也能生效（含持久与降级路径），并同步自动弹窗配置到主视图和弹窗。
        let compatProfile = Profile(
            name: "Compat",
            mode: .persistent,
            disableTrackingPrevention: true,
            allowAutomaticPopups: true
        )
        usedPersistentIDs.append(compatProfile.id)
        let output = try WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), safariApplicationName: nil)
            .make(profile: compatProfile, proxy: nil, processLanguages: [])
        XCTAssertTrue(output.configuration.preferences.javaScriptCanOpenWindowsAutomatically)
        XCTAssertTrue(output.report[.dataIsolation].summary.contains("智能防跟踪（ITP）已关闭（回读一致）"))
        XCTAssertFalse(try statistics(output.configuration.websiteDataStore))

        let popupConfig = WKWebViewConfiguration()
        popupConfig.preferences.javaScriptCanOpenWindowsAutomatically = false
        _ = output.preparePopup(popupConfig)
        XCTAssertTrue(popupConfig.preferences.javaScriptCanOpenWindowsAutomatically)

        // 显式关闭 allowAutomaticPopups 时，主视图与弹窗均同步关闭。
        let blockedPopupsProfile = Profile(name: "NoPopups", mode: .ephemeral, allowAutomaticPopups: false)
        let blockedOutput = try WebViewConfigurationFactory(credentials: InMemoryCredentialStore(), safariApplicationName: nil)
            .make(profile: blockedPopupsProfile, proxy: nil, processLanguages: [])
        XCTAssertFalse(blockedOutput.configuration.preferences.javaScriptCanOpenWindowsAutomatically)
        let blockedPopupConfig = WKWebViewConfiguration()
        blockedPopupConfig.preferences.javaScriptCanOpenWindowsAutomatically = true
        _ = blockedOutput.preparePopup(blockedPopupConfig)
        XCTAssertFalse(blockedPopupConfig.preferences.javaScriptCanOpenWindowsAutomatically)

        // 未启用 safari 特性且引擎缺少 ITP 开关时，显式关闭 ITP 同样报告 degraded。
        let degradedPublic = try WebViewConfigurationFactory(
            dataStores: DataStoreManager(symbols: missingSymbols),
            credentials: InMemoryCredentialStore(),
            safariApplicationName: nil
        ).make(profile: ephemeral, proxy: nil, processLanguages: [])
        guard case .degraded(let publicDegradedText) = degradedPublic.report[.dataIsolation] else {
            return XCTFail("\(degradedPublic.report[.dataIsolation])")
        }
        XCTAssertTrue(publicDegradedText.contains("无法关闭"), publicDegradedText)
    }

    override func tearDown() async throws {
        let ids = usedPersistentIDs
        usedPersistentIDs = []
        let manager = await DataStoreManager()
        for id in ids {
            try? await manager.removePersistentData(for: id)
        }
        try await super.tearDown()
    }
}
