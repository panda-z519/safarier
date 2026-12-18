import XCTest
import SafarierCore
import SafarierNetwork
import SafarierWebKit
@testable import Safarier

@MainActor
final class ProxyManagementTests: XCTestCase {
    private var root: URL!
    private var workspace: SafarierWorkspace!
    private var credentials: InMemoryCredentialStore!
    private var model: ManagerModel!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        workspace = SafarierWorkspace(root: root)
        credentials = InMemoryCredentialStore()
        model = ManagerModel(workspace: workspace, credentials: credentials)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testAuthenticatedProxyIsReusableAndUsesExistingWebKitPath() throws {
        let proxy = ProxySettings(name: "Shared", kind: .httpConnect, host: "127.0.0.1", port: 8080, username: "user")
        try model.saveProxy(proxy, password: "secret-password", isNew: true)
        XCTAssertEqual(try credentials.password(forKey: proxy.credentialKey), "secret-password")
        XCTAssertFalse(try String(contentsOf: root.appendingPathComponent("proxies.json"), encoding: .utf8).contains("secret-password"))
        for name in ["One", "Two"] {
            let profile = Profile(name: name, mode: .ephemeral, proxyID: proxy.id)
            try model.save(profile, isNew: true)
            let output = try WebViewConfigurationFactory(credentials: credentials).make(profile: profile, proxy: proxy)
            XCTAssertEqual(output.configuration.websiteDataStore.proxyConfigurations.count, 1)
            XCTAssertNil(profile.customOutboundJSON)
        }
        XCTAssertEqual(model.profiles(using: proxy).count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.singboxDirectory.path))
        var edited = proxy
        edited.kind = .socks5
        edited.host = "proxy.example"
        try model.saveProxy(edited, password: nil, isNew: false)
        XCTAssertEqual(try workspace.proxies.record(id: proxy.id), edited)
        XCTAssertEqual(try credentials.password(forKey: proxy.credentialKey), "secret-password")
        XCTAssertEqual(try workspace.profiles.all().map(\.proxyID), [proxy.id, proxy.id])
    }

    func testPasswordReplacementAuthenticationRemovalAndDelete() throws {
        var proxy = ProxySettings(name: "Auth", kind: .socks5, host: "127.0.0.1", port: 1080, username: "user")
        XCTAssertThrowsError(try model.saveProxy(proxy, password: nil, isNew: true))
        XCTAssertTrue(try workspace.proxies.all().isEmpty)
        try model.saveProxy(proxy, password: "old", isNew: true)
        try model.saveProxy(proxy, password: "new", isNew: false)
        XCTAssertEqual(try credentials.password(forKey: proxy.credentialKey), "new")
        proxy.username = nil
        try model.saveProxy(proxy, password: nil, isNew: false)
        XCTAssertNil(try credentials.password(forKey: proxy.credentialKey))
        proxy.username = "user"
        try model.saveProxy(proxy, password: "again", isNew: false)
        try model.deleteProxy(proxy)
        XCTAssertTrue(model.proxies.isEmpty)
        XCTAssertNil(try credentials.password(forKey: proxy.credentialKey))
        XCTAssertEqual(model.selection, .networkResources)
    }

    func testDeleteChecksLatestProfileReferencesAndKeepsCredentials() throws {
        let proxy = ProxySettings(name: "Used", kind: .socks5, host: "127.0.0.1", port: 1080, username: "user")
        try model.saveProxy(proxy, password: "secret", isNew: true)
        // 模拟 CLI 在管理器刷新前添加引用。
        let profile = Profile(name: "CLI profile", mode: .ephemeral, proxyID: proxy.id)
        try workspace.profiles.insert(profile)
        XCTAssertTrue(model.profiles.isEmpty)
        XCTAssertThrowsError(try model.deleteProxy(proxy))
        XCTAssertNotNil(try workspace.proxies.record(id: proxy.id))
        XCTAssertEqual(try credentials.password(forKey: proxy.credentialKey), "secret")
    }

    func testMetadataWriteFailureRestoresOriginalPassword() throws {
        let proxy = ProxySettings(name: "Before", kind: .socks5, host: "127.0.0.1", port: 1080, username: "user")
        try model.saveProxy(proxy, password: "old", isNew: true)
        let lock = root.appendingPathComponent("proxies.json.lock")
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: true)
        var edited = proxy
        edited.name = "After"
        XCTAssertThrowsError(try model.saveProxy(edited, password: "new", isNew: false))
        XCTAssertEqual(try workspace.proxies.record(id: proxy.id), proxy)
        XCTAssertEqual(try credentials.password(forKey: proxy.credentialKey), "old")
    }

    func testCredentialFailureDoesNotSaveMetadata() throws {
        struct UnavailableCredentials: CredentialStore {
            func password(forKey key: String) throws -> String? { nil }
            func setPassword(_ password: String, forKey key: String) throws { throw CredentialStoreError.keychain(-1) }
            func removePassword(forKey key: String) throws {}
        }
        let model = ManagerModel(workspace: workspace, credentials: UnavailableCredentials())
        let proxy = ProxySettings(name: "Auth", kind: .socks5, host: "127.0.0.1", port: 1080, username: "user")
        XCTAssertThrowsError(try model.saveProxy(proxy, password: "secret", isNew: true))
        XCTAssertTrue(try workspace.proxies.all().isEmpty)
    }

    func testLegacyCustomOutboundIsPreservedWhenChoosingAnotherProxy() throws {
        let json = #"{"type":"http","server":"proxy.example","server_port":8080,"username":"user","password":"secret"}"#
        let old = Profile(name: "Previous manual config", mode: .ephemeral, customOutboundJSON: json)
        try workspace.profiles.insert(old)
        model.reload()
        XCTAssertEqual(model.profile(old.id)?.customOutboundJSON, json)
        XCTAssertEqual(model.duplicate(old)?.customOutboundJSON, json)
        let proxy = ProxySettings(name: "Shared", kind: .httpConnect, host: "proxy.example", port: 8080)
        try model.saveProxy(proxy, password: nil, isNew: true)
        var switched = old
        switched.customOutboundJSON = nil
        switched.proxyID = proxy.id
        try model.save(switched, isNew: false)
        XCTAssertEqual(try workspace.profiles.record(id: old.id)?.proxyID, proxy.id)
        XCTAssertNil(try workspace.profiles.record(id: old.id)?.customOutboundJSON)
    }

    func testUpstreamReferencesProtectUnusedProxiesAndSubscriptions() throws {
        var entry = ProxySettings(name: "Entry", kind: .socks5, host: "192.0.2.1", port: 1080)
        try model.saveProxy(entry, password: nil, isNew: true)
        var exit = ProxySettings(name: "Exit", kind: .httpConnect, host: "192.0.2.2", port: 8080, upstream: .proxy(entry.id))
        try model.saveProxy(exit, password: nil, isNew: true)
        XCTAssertThrowsError(try model.deleteProxy(entry))
        XCTAssertEqual(model.proxies(using: entry).map(\.id), [exit.id])
        entry.upstream = .custom(#"{"type":"socks","server":"192.0.2.3","server_port":1080}"#)
        XCTAssertThrowsError(try model.saveProxy(entry, password: nil, isNew: false))
        let subscription = Subscription(name: "Entry nodes", url: URL(string: "https://example.com/sub")!, nodes: [
            SubscriptionNode(name: "Node", type: .socks, server: "192.0.2.3", serverPort: 1080),
        ])
        try workspace.subscriptions.insert(subscription)
        exit.upstream = .node(subscriptionID: subscription.id, name: "Node")
        try model.saveProxy(exit, password: nil, isNew: false)
        model.delete(subscription)
        XCTAssertNotNil(try workspace.subscriptions.record(id: subscription.id))
        XCTAssertNotNil(model.message)
        try model.deleteProxy(entry)
        exit.upstream = nil
        try model.saveProxy(exit, password: nil, isNew: false)
        model.delete(subscription)
        XCTAssertNil(try workspace.subscriptions.record(id: subscription.id))
    }

    func testChainedProxyCannotBeAppliedDirectlyToWebKit() throws {
        let proxy = ProxySettings(name: "Chain", kind: .socks5, host: "192.0.2.1", port: 1080, upstream: .proxy(UUID()))
        XCTAssertThrowsError(try ProxyConfigurationBuilder.makeConfiguration(for: proxy, password: nil)) {
            XCTAssertEqual($0 as? ProxyConfigurationError, .unresolvedChain)
        }
        for kind in ProxyKind.allCases {
            let single = ProxySettings(name: "Single", kind: kind, host: "192.0.2.1", port: 1080)
            XCTAssertFalse(try ProxyConfigurationBuilder.makeConfiguration(for: single, password: nil).allowFailover)
        }
    }

    func testInvalidCustomUpstreamDoesNotReplaceSavedConfigOrPassword() async throws {
        guard SingboxProcessManager.locateExecutable() != nil else { throw XCTSkip("本机没有 sing-box") }
        let proxy = ProxySettings(name: "Original", kind: .socks5, host: "192.0.2.1", port: 1080, username: "user")
        try model.saveProxy(proxy, password: "old-password", isNew: true)
        var draft = proxy
        draft.upstream = .custom(#"{"type":"socks","server":"192.0.2.2","server_port":1080,"invalid_option":true}"#)
        do {
            try await model.saveProxyValidated(draft, password: "new-password", isNew: false)
            XCTFail("无效自定义前置不能覆盖旧配置")
        } catch { }
        XCTAssertEqual(try workspace.proxies.record(id: proxy.id), proxy)
        XCTAssertEqual(try credentials.password(forKey: proxy.credentialKey), "old-password")
        draft.upstream = .custom(#"{"type":"socks","server":"192.0.2.2","server_port":1080}"#)
        try await model.saveProxyValidated(draft, password: nil, isNew: false)
        XCTAssertNotNil(try workspace.proxies.record(id: proxy.id)?.upstream)
        XCTAssertEqual(try credentials.password(forKey: proxy.credentialKey), "old-password")
    }

    func testDeleteProxyDetachingProfileReferencesSwitchesProfilesToDirectAndClearsFollowProxyRegion() throws {
        let proxy = ProxySettings(name: "Broken", kind: .httpConnect, host: "192.0.2.10", port: 10001, username: "user")
        let other = ProxySettings(name: "Healthy", kind: .socks5, host: "192.0.2.11", port: 1080)
        try model.saveProxy(proxy, password: "secret", isNew: true)
        try model.saveProxy(other, password: nil, isNew: true)

        let persistent = Profile(
            name: "Main",
            mode: .persistent,
            proxyID: proxy.id,
            followProxyLanguages: true,
            followProxyTimeZone: true
        )
        let ephemeral = Profile(
            name: "IP Check",
            mode: .ephemeral,
            proxyID: proxy.id,
            timeZoneIdentifier: "Asia/Singapore"
        )
        let unrelated = Profile(name: "Other", mode: .ephemeral, proxyID: other.id)
        try model.save(persistent, isNew: true)
        try model.save(ephemeral, isNew: true)
        try model.save(unrelated, isNew: true)

        let plan = model.proxyDeletionPlan(for: proxy)
        XCTAssertTrue(plan.hasReferences)
        XCTAssertEqual(plan.directProfileNames, ["Main", "IP Check"])
        XCTAssertTrue(plan.downstreamProxyNames.isEmpty)
        XCTAssertTrue(plan.clearsFollowProxyRegion)
        XCTAssertEqual(plan.confirmButtonTitle, L10n.text("切回直连并删除"))

        try model.deleteProxy(proxy, detachReferences: true)

        XCTAssertNil(try workspace.proxies.record(id: proxy.id))
        XCTAssertNil(try credentials.password(forKey: proxy.credentialKey))

        let updatedPersistent = try XCTUnwrap(workspace.profiles.record(id: persistent.id))
        XCTAssertEqual(updatedPersistent.outbound, .direct(bypassSystemProxy: false))
        XCTAssertFalse(updatedPersistent.followProxyLanguages)
        XCTAssertFalse(updatedPersistent.followProxyTimeZone)

        let updatedEphemeral = try XCTUnwrap(workspace.profiles.record(id: ephemeral.id))
        XCTAssertEqual(updatedEphemeral.outbound, .direct(bypassSystemProxy: false))
        XCTAssertEqual(updatedEphemeral.timeZoneIdentifier, "Asia/Singapore")

        XCTAssertEqual(try workspace.profiles.record(id: unrelated.id)?.proxyID, other.id)
    }

    func testDeleteUpstreamProxyDetachingReferencesClearsDownstreamUpstreamWithoutDetachingExitProfiles() throws {
        let entry = ProxySettings(name: "Entry", kind: .socks5, host: "192.0.2.1", port: 1080, username: "user")
        try model.saveProxy(entry, password: "entry-secret", isNew: true)
        let exit = ProxySettings(name: "Exit", kind: .httpConnect, host: "192.0.2.2", port: 8080, upstream: .proxy(entry.id))
        try model.saveProxy(exit, password: nil, isNew: true)

        let directProfile = Profile(name: "DirectEntry", mode: .ephemeral, proxyID: entry.id)
        let exitProfile = Profile(name: "ViaExit", mode: .ephemeral, proxyID: exit.id)
        try model.save(directProfile, isNew: true)
        try model.save(exitProfile, isNew: true)

        let plan = model.proxyDeletionPlan(for: entry)
        XCTAssertEqual(plan.directProfileNames, ["DirectEntry"])
        XCTAssertEqual(plan.downstreamProxyNames, ["Exit"])
        XCTAssertEqual(plan.confirmButtonTitle, L10n.text("解除引用并删除"))

        try model.deleteProxy(entry, detachReferences: true)

        XCTAssertNil(try workspace.proxies.record(id: entry.id))
        XCTAssertNil(try credentials.password(forKey: entry.credentialKey))
        XCTAssertNil(try workspace.proxies.record(id: exit.id)?.upstream)
        XCTAssertNil(try workspace.profiles.record(id: directProfile.id)?.proxyID)
        XCTAssertEqual(try workspace.profiles.record(id: exitProfile.id)?.proxyID, exit.id, "通过下游出口间接使用前置的环境不应被切回直连")
    }

    func testDeleteProxyDetachingRollsBackProfilesWhenProxyWriteFails() throws {
        let proxy = ProxySettings(name: "Broken", kind: .socks5, host: "192.0.2.10", port: 1080, username: "user")
        try model.saveProxy(proxy, password: "secret", isNew: true)
        let profile = Profile(name: "Bound", mode: .persistent, proxyID: proxy.id, followProxyLanguages: true)
        try model.save(profile, isNew: true)

        let lock = root.appendingPathComponent("proxies.json.lock")
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: true)

        XCTAssertThrowsError(try model.deleteProxy(proxy, detachReferences: true))
        let restored = try XCTUnwrap(workspace.profiles.record(id: profile.id))
        XCTAssertEqual(restored.proxyID, proxy.id)
        XCTAssertTrue(restored.followProxyLanguages)
        XCTAssertEqual(try credentials.password(forKey: proxy.credentialKey), "secret")
    }

    func testDeleteProxyDoesNotReadKeychainAndIgnoresKeychainRemoveFailure() throws {
        final class DeleteOnlyCredentials: CredentialStore, @unchecked Sendable {
            private let lock = NSLock()
            private(set) var readCount = 0
            private(set) var removeCount = 0

            func password(forKey key: String) throws -> String? {
                lock.lock(); defer { lock.unlock() }
                readCount += 1
                throw CredentialStoreError.keychain(errSecAuthFailed)
            }

            func setPassword(_ password: String, forKey key: String) throws {}

            func removePassword(forKey key: String) throws {
                lock.lock(); defer { lock.unlock() }
                removeCount += 1
                throw CredentialStoreError.keychain(errSecAuthFailed)
            }
        }

        let spy = DeleteOnlyCredentials()
        let isolated = ManagerModel(workspace: workspace, credentials: spy)
        let proxy = ProxySettings(name: "Auth", kind: .httpConnect, host: "192.0.2.99", port: 8080, username: "user")
        try isolated.saveProxy(proxy, password: "secret", isNew: true)
        XCTAssertEqual(spy.readCount, 0, "新建代理不应预读钥匙串")

        try isolated.deleteProxy(proxy)
        XCTAssertEqual(spy.readCount, 0, "删除代理不应读取钥匙串")
        XCTAssertEqual(spy.removeCount, 1)
        XCTAssertNil(try workspace.proxies.record(id: proxy.id))
    }

    func testUnauthenticatedProxyEditAndDeleteNeverTouchKeychain() throws {
        final class StrictNoKeychainStore: CredentialStore, @unchecked Sendable {
            func password(forKey key: String) throws -> String? {
                XCTFail("无认证代理不应读取钥匙串")
                return nil
            }
            func setPassword(_ password: String, forKey key: String) throws {
                XCTFail("无认证代理不应写入钥匙串")
            }
            func removePassword(forKey key: String) throws {
                XCTFail("无认证代理不应删除钥匙串")
            }
        }

        let isolated = ManagerModel(workspace: workspace, credentials: StrictNoKeychainStore())
        var proxy = ProxySettings(name: "Plain", kind: .httpConnect, host: "127.0.0.1", port: 7890)
        try isolated.saveProxy(proxy, password: nil, isNew: true)
        proxy.port = 7891
        try isolated.saveProxy(proxy, password: nil, isNew: false)
        try isolated.deleteProxy(proxy)
        XCTAssertNil(try workspace.proxies.record(id: proxy.id))
    }

    func testDeleteProxyDetachingDoesNotRevertProfilesWhenProxyAlreadyDeletedExternally() throws {
        let proxy = ProxySettings(name: "Gone", kind: .socks5, host: "192.0.2.50", port: 1080)
        try model.saveProxy(proxy, password: nil, isNew: true)
        let profile = Profile(name: "Bound", mode: .ephemeral, proxyID: proxy.id)
        try model.save(profile, isNew: true)

        // 模拟另一进程提前删除了该代理。
        _ = try workspace.proxies.delete(id: proxy.id)

        XCTAssertThrowsError(try model.deleteProxy(proxy, detachReferences: true)) { error in
            XCTAssertEqual(error as? RepositoryError, .notFound(proxy.id))
        }
        // 环境应保持已切回直连，不能再指回磁盘上已不存在的代理。
        XCTAssertNil(try workspace.profiles.record(id: profile.id)?.proxyID)
    }

    func testDeletingSelectedProxyOrSubscriptionStaysInNetworkResourcesAndSelectsNeighbor() throws {
        let p1 = ProxySettings(name: "P1", kind: .socks5, host: "192.0.2.1", port: 1080)
        let p2 = ProxySettings(name: "P2", kind: .socks5, host: "192.0.2.2", port: 1080)
        let p3 = ProxySettings(name: "P3", kind: .socks5, host: "192.0.2.3", port: 1080)
        try model.saveProxy(p1, password: nil, isNew: true)
        try model.saveProxy(p2, password: nil, isNew: true)
        try model.saveProxy(p3, password: nil, isNew: true)

        model.selection = .proxy(p2.id)
        try model.deleteProxy(p2)
        XCTAssertEqual(model.selection, .proxy(p3.id), "删除中间代理应停留在代理页并选中下一项")

        try model.deleteProxy(p3)
        XCTAssertEqual(model.selection, .proxy(p1.id), "删除末尾代理应回退到前一项")

        try model.deleteProxy(p1)
        XCTAssertEqual(model.selection, .networkResources, "删除最后一个代理应停留在代理与订阅工作台空态，而非跳到空白页")

        let s1 = Subscription(name: "Sub1", url: URL(string: "https://example.com/s1")!, nodes: [])
        let s2 = Subscription(name: "Sub2", url: URL(string: "https://example.com/s2")!, nodes: [])
        try workspace.subscriptions.insert(s1)
        try workspace.subscriptions.insert(s2)
        model.reload()

        model.selection = .subscription(s1.id)
        model.delete(s1)
        XCTAssertEqual(model.selection, .subscription(s2.id))
        model.delete(s2)
        XCTAssertEqual(model.selection, .networkResources)
    }

    func testDeleteProxyReplaceWithProxyPreservesFollowRegionAndUpdatesDownstream() throws {
        let oldEntry = ProxySettings(name: "OldEntry", kind: .socks5, host: "127.0.0.1", port: 1080)
        let newEntry = ProxySettings(name: "NewEntry", kind: .httpConnect, host: "127.0.0.1", port: 8080)
        let chained = ProxySettings(name: "Exit", kind: .socks5, host: "127.0.0.1", port: 2080, upstream: .proxy(oldEntry.id))
        try model.saveProxy(oldEntry, password: nil, isNew: true)
        try model.saveProxy(newEntry, password: nil, isNew: true)
        try model.saveProxy(chained, password: nil, isNew: true)

        var directProfile = Profile(name: "DirectP", mode: .persistent, proxyID: oldEntry.id)
        directProfile.followProxyLanguages = true
        directProfile.followProxyTimeZone = true
        try model.save(directProfile, isNew: true)

        let indirectProfile = Profile(name: "IndirectP", mode: .ephemeral, proxyID: chained.id)
        try model.save(indirectProfile, isNew: true)

        let plan = model.proxyDeletionPlan(for: oldEntry)
        XCTAssertEqual(plan.directProfileNames, ["DirectP"])
        XCTAssertEqual(plan.downstreamProxyNames, ["Exit"])
        XCTAssertEqual(plan.indirectProfileNames, ["IndirectP"])

        try model.deleteProxy(oldEntry, strategy: .replaceWithProxy(newEntry.id))

        XCTAssertNil(try workspace.proxies.record(id: oldEntry.id))
        let updatedDirect = try XCTUnwrap(try workspace.profiles.record(id: directProfile.id))
        XCTAssertEqual(updatedDirect.proxyID, newEntry.id)
        XCTAssertTrue(updatedDirect.followProxyLanguages, "替换为其他代理时应保留跟随代理语言")
        XCTAssertTrue(updatedDirect.followProxyTimeZone, "替换为其他代理时应保留跟随代理时区")

        let updatedExit = try XCTUnwrap(try workspace.proxies.record(id: chained.id))
        XCTAssertEqual(updatedExit.upstream, .proxy(newEntry.id), "替代代理本身无前置时应同步换绑下游前置")
    }

    func testDeleteProxyReplaceWithChainedProxyClearsDownstreamUpstreamToKeepTwoHops() throws {
        let oldEntry = ProxySettings(name: "OldEntry", kind: .socks5, host: "127.0.0.1", port: 1080)
        let helper = ProxySettings(name: "Helper", kind: .socks5, host: "127.0.0.1", port: 1081)
        let chainedReplacement = ProxySettings(name: "TwoHopReplacement", kind: .socks5, host: "127.0.0.1", port: 1082, upstream: .proxy(helper.id))
        let downstream = ProxySettings(name: "Downstream", kind: .socks5, host: "127.0.0.1", port: 2080, upstream: .proxy(oldEntry.id))
        try model.saveProxy(oldEntry, password: nil, isNew: true)
        try model.saveProxy(helper, password: nil, isNew: true)
        try model.saveProxy(chainedReplacement, password: nil, isNew: true)
        try model.saveProxy(downstream, password: nil, isNew: true)

        try model.deleteProxy(oldEntry, strategy: .replaceWithProxy(chainedReplacement.id))

        let updatedDownstream = try XCTUnwrap(try workspace.proxies.record(id: downstream.id))
        XCTAssertNil(updatedDownstream.upstream, "替代代理已有前置时，下游代理必须移除前置避免产生三跳")
    }

    func testDeleteSubscriptionMigrateToSubscriptionPrefersSameNameAndSkipsUnrunnableNode() throws {
        let oldNodeA = SubscriptionNode(name: "HK-01", type: .trojan, server: "hk1.example", serverPort: 443, password: "p", tls: true)
        let oldNodeB = SubscriptionNode(name: "US-Old", type: .trojan, server: "us.example", serverPort: 443, password: "p", tls: true)
        let oldSub = Subscription(name: "OldSub", url: URL(string: "https://example.com/old")!, nodes: [oldNodeA, oldNodeB])

        let unrunnableSocksTLS = SubscriptionNode(name: "BadSocks", type: .socks, server: "bad.example", serverPort: 1080, tls: true)
        let targetFallback = SubscriptionNode(name: "JP-01", type: .trojan, server: "jp1.example", serverPort: 443, password: "p", tls: true)
        let targetSameName = SubscriptionNode(name: "HK-01", type: .trojan, server: "hk2.example", serverPort: 443, password: "p", tls: true)
        let targetSub = Subscription(
            name: "TargetSub",
            url: URL(string: "https://example.com/new")!,
            nodes: [unrunnableSocksTLS, targetFallback, targetSameName]
        )
        try workspace.subscriptions.insert(oldSub)
        try workspace.subscriptions.insert(targetSub)

        var pSame = Profile(name: "KeepHK", mode: .persistent, subscriptionID: oldSub.id, nodeName: "HK-01")
        pSame.followProxyLanguages = true
        pSame.followProxyTimeZone = true
        let pFallback = Profile(name: "FallbackUS", mode: .ephemeral, subscriptionID: oldSub.id, nodeName: "US-Old")
        try model.save(pSame, isNew: true)
        try model.save(pFallback, isNew: true)

        let exitProxy = ProxySettings(name: "ExitViaSub", kind: .socks5, host: "127.0.0.1", port: 3080, upstream: .node(subscriptionID: oldSub.id, name: "HK-01"))
        try model.saveProxy(exitProxy, password: nil, isNew: true)
        model.reload()

        XCTAssertEqual(model.migrationSubscriptions(excluding: oldSub).map(\.id), [targetSub.id])
        try model.deleteSubscription(oldSub, strategy: .migrateToSubscription(targetSub.id))

        XCTAssertNil(try workspace.subscriptions.record(id: oldSub.id))
        let updatedSame = try XCTUnwrap(try workspace.profiles.record(id: pSame.id))
        XCTAssertEqual(updatedSame.subscriptionID, targetSub.id)
        XCTAssertEqual(updatedSame.nodeName, "HK-01")
        XCTAssertTrue(updatedSame.followProxyLanguages)
        XCTAssertTrue(updatedSame.followProxyTimeZone)

        let updatedFallback = try XCTUnwrap(try workspace.profiles.record(id: pFallback.id))
        XCTAssertEqual(updatedFallback.subscriptionID, targetSub.id)
        XCTAssertEqual(updatedFallback.nodeName, "JP-01", "应跳过 socks+tls 不可运行节点，回退到首个可运行节点")

        let updatedExit = try XCTUnwrap(try workspace.proxies.record(id: exitProxy.id))
        XCTAssertEqual(updatedExit.upstream, .node(subscriptionID: targetSub.id, name: "HK-01"))
    }

    func testDeleteSubscriptionMigrateToProxyDetachAndRefreshingGuard() throws {
        let node = SubscriptionNode(name: "SG-01", type: .trojan, server: "sg.example", serverPort: 443, password: "p", tls: true)
        let sub1 = Subscription(name: "SubA", url: URL(string: "https://example.com/a")!, nodes: [node])
        let sub2 = Subscription(name: "SubB", url: URL(string: "https://example.com/b")!, nodes: [node])
        try workspace.subscriptions.insert(sub1)
        try workspace.subscriptions.insert(sub2)

        let standalone = ProxySettings(name: "Standalone", kind: .socks5, host: "127.0.0.1", port: 1080)
        try model.saveProxy(standalone, password: nil, isNew: true)

        var p1 = Profile(name: "P1", mode: .persistent, subscriptionID: sub1.id, nodeName: "SG-01")
        p1.followProxyLanguages = true
        var p2 = Profile(name: "P2", mode: .persistent, subscriptionID: sub2.id, nodeName: "SG-01")
        p2.followProxyTimeZone = true
        try model.save(p1, isNew: true)
        try model.save(p2, isNew: true)
        model.reload()

        // 刷新中不允许删除
        model.refreshing.insert(sub1.id)
        XCTAssertThrowsError(try model.deleteSubscription(sub1, strategy: .detachToDirect))
        model.refreshing.remove(sub1.id)

        // 改绑到独立代理
        try model.deleteSubscription(sub1, strategy: .migrateToProxy(standalone.id))
        let updatedP1 = try XCTUnwrap(try workspace.profiles.record(id: p1.id))
        XCTAssertEqual(updatedP1.proxyID, standalone.id)
        XCTAssertTrue(updatedP1.followProxyLanguages)

        // 解绑切直连
        try model.deleteSubscription(sub2, strategy: .detachToDirect)
        let updatedP2 = try XCTUnwrap(try workspace.profiles.record(id: p2.id))
        XCTAssertEqual(updatedP2.outbound, .direct(bypassSystemProxy: false))
        XCTAssertFalse(updatedP2.followProxyTimeZone)
    }

    func testSaveProxyWithoutSelectingKeepsCurrentSelectionAndBatchImportAvoidsKeychainForNoAuth() throws {
        final class CountingCredentials: CredentialStore, @unchecked Sendable {
            var calls = 0
            private var store: [String: String] = [:]
            func password(forKey key: String) throws -> String? { calls += 1; return store[key] }
            func setPassword(_ password: String, forKey key: String) throws { calls += 1; store[key] = password }
            func removePassword(forKey key: String) throws { calls += 1; store[key] = nil }
        }
        let counting = CountingCredentials()
        let localModel = ManagerModel(workspace: workspace, credentials: counting)

        let profile = Profile(name: "StayHere", mode: .ephemeral)
        try localModel.save(profile, isNew: true)
        localModel.selection = .profile(profile.id)

        let inlineProxy = ProxySettings(name: "InlineNew", kind: .socks5, host: "127.0.0.1", port: 1080)
        try localModel.saveProxy(inlineProxy, password: nil, isNew: true, selectSavedProxy: false)
        XCTAssertEqual(localModel.selection, .profile(profile.id), "就地新增代理不应切走当前环境选中项")
        XCTAssertEqual(counting.calls, 0, "无认证代理保存不应触碰钥匙串")

        let batch = localModel.importProxiesBatch([
            (proxy: ProxySettings(name: "US-IP", kind: .socks5, host: "1.1.1.1", port: 1080), password: nil),
            (proxy: ProxySettings(name: "US-IP", kind: .httpConnect, host: "2.2.2.2", port: 8080), password: nil),
            (proxy: ProxySettings(name: "BadHost", kind: .socks5, host: "   ", port: 1080), password: nil)
        ], selectFirstImported: false)
        XCTAssertEqual(batch.imported.count, 2)
        XCTAssertEqual(batch.imported.map(\.name), ["US-IP", "US-IP (2)"])
        XCTAssertEqual(batch.skipped.count, 1)
        XCTAssertEqual(counting.calls, 0, "批量导入无认证代理全程不应触碰钥匙串")
    }

    func testDraftProxyTestDoesNotPersistOrModifyCredentials() async throws {
        final class Capture: @unchecked Sendable {
            var host: String?
            var password: String?
        }
        let capture = Capture()
        let localModel = ManagerModel(
            workspace: workspace,
            credentials: credentials,
            proxyTester: { proxy, password in
                capture.host = proxy.host
                capture.password = password
                return ProxyConnectionResult(exitIP: "203.0.113.9", duration: 0.12, testedAt: Date())
            }
        )
        let draft = ProxySettings(name: "Unsaved", kind: .socks5, host: "198.51.100.7", port: 1080, username: "u1")
        let result = try await localModel.testDraftProxy(draft, password: "p1", isNew: true)
        XCTAssertEqual(result.exitIP, "203.0.113.9")
        XCTAssertEqual(capture.host, "198.51.100.7")
        XCTAssertEqual(capture.password, "p1")
        XCTAssertTrue(try workspace.proxies.all().isEmpty, "保存前草稿测速不应写盘")
        XCTAssertNil(try credentials.password(forKey: draft.credentialKey), "保存前草稿测速不应写钥匙串")
    }

    func testUpdateInlineSubscriptionSourcePreservesIDAndProfileBindingsAndDescribesSocksTLS() async throws {
        XCTAssertFalse(
            DisplayText.describe(SubscriptionNodeValidationError.socksTLSUnsupported).contains("socksTLSUnsupported"),
            "错误文案不得露出 Swift 枚举名"
        )

        let profile = Profile(name: "StayProfile", mode: .ephemeral)
        try model.save(profile, isNew: true)
        model.selection = .profile(profile.id)

        let initialRaw = "trojan://pass1@hk1.example:443#HK-01"
        let added = try await model.addSubscription(name: "InlineSub", input: initialRaw, selectSavedSubscription: false)
        XCTAssertEqual(model.selection, .profile(profile.id), "就地添加订阅不应抢走当前环境选中项")
        XCTAssertTrue(model.isInline(added))
        XCTAssertTrue(model.inlineSubscriptionRawText(for: added).contains("hk1.example"))

        var bound = profile
        bound.setOutbound(.subscriptionNode(subscriptionID: added.id, nodeName: "HK-01"))
        try model.save(bound, isNew: false)

        let updatedRaw = """
        trojan://pass2@hk2.example:443#HK-01
        trojan://pass3@jp1.example:443#JP-01
        """
        try await model.updateSubscriptionSource(added, input: updatedRaw)

        let refreshed = try XCTUnwrap(model.subscription(added.id))
        XCTAssertEqual(refreshed.id, added.id)
        XCTAssertEqual(refreshed.nodes.map(\.name), ["HK-01", "JP-01"])
        XCTAssertEqual(refreshed.nodes.first?.server, "hk2.example")
        let stillBound = try XCTUnwrap(try workspace.profiles.record(id: bound.id))
        XCTAssertEqual(stillBound.subscriptionID, added.id)
        XCTAssertEqual(stillBound.nodeName, "HK-01")
    }

    func testUpdateInlineSubscriptionSourceRestoresPreviousFileOnCancellation() async throws {
        let initialRaw = "trojan://pass1@hk-keep.example.com:443#HK-Keep"
        let added = try await model.addSubscription(name: "InlineCancel", input: initialRaw, selectSavedSubscription: false)
        let originalFileText = model.inlineSubscriptionRawText(for: added)
        XCTAssertTrue(originalFileText.contains("hk-keep.example.com"))
        let inlineFileURL = added.url
        let updatedRaw = "trojan://pass2@jp-new.example.com:443#JP-New"

        final class ObservedState: @unchecked Sendable {
            private let lock = NSLock()
            var sawNewFileOnDisk = false
            func markSawNewFile(_ value: Bool) {
                lock.lock()
                sawNewFileOnDisk = value
                lock.unlock()
            }
        }
        let observed = ObservedState()

        let task = Task { @MainActor in
            try await model.updateSubscriptionSource(
                added,
                input: updatedRaw,
                mode: .inlineContent,
                beforeCommit: {
                    // 验证进入提交前内联文件已真实覆写为新内容，再在中途触发取消
                    let currentDisk = try String(contentsOf: inlineFileURL, encoding: .utf8)
                    observed.markSawNewFile(currentDisk.contains("jp-new.example.com"))
                    withUnsafeCurrentTask { $0?.cancel() }
                    try Task.checkCancellation()
                }
            )
        }
        do {
            try await task.value
            XCTFail("中途取消任务应抛出 CancellationError")
        } catch is CancellationError {
            // 符合预期
        }

        XCTAssertTrue(observed.sawNewFileOnDisk, "取消必须真实发生在内联文件已被覆写之后")
        XCTAssertEqual(model.inlineSubscriptionRawText(for: added), originalFileText, "中途取消后原磁盘节点文本必须被原子恢复")
        let attrs = try FileManager.default.attributesOfItem(atPath: inlineFileURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600, "回滚后的内联文件权限必须保持 0600")
        XCTAssertEqual(model.subscription(added.id)?.nodes.map(\.name), ["HK-Keep"])
        XCTAssertFalse(model.refreshing.contains(added.id), "取消结束后必须释放单飞互斥锁")
    }

    func testUpdateInlineSubscriptionSourceDoesNotResurrectFileAfterConcurrentDelete() async throws {
        let initialRaw = "trojan://pass1@hk-del.example.com:443#HK-Del"
        let added = try await model.addSubscription(name: "InlineConcurrentDelete", input: initialRaw, selectSavedSubscription: false)
        let inlineFileURL = added.url
        XCTAssertTrue(FileManager.default.fileExists(atPath: inlineFileURL.path))
        let subID = added.id
        let ws = workspace!

        let task = Task { @MainActor in
            try await model.updateSubscriptionSource(
                added,
                input: "trojan://pass2@jp-del.example.com:443#JP-Del",
                mode: .inlineContent,
                beforeCommit: {
                    _ = try? ws.subscriptions.delete(id: subID)
                    try? FileManager.default.removeItem(at: inlineFileURL)
                    withUnsafeCurrentTask { $0?.cancel() }
                    try Task.checkCancellation()
                }
            )
        }
        do {
            try await task.value
            XCTFail("并发删除后取消应抛出错误")
        } catch {
            // 预期 CancellationError 或 notFound
        }

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: inlineFileURL.path),
            "订阅已被并发删除时，回滚绝不能把旧内联文件重新写回磁盘形成孤儿文件"
        )
        XCTAssertFalse(model.refreshing.contains(subID))
    }

    func testUpdateSubscriptionSourceRejectsConcurrentUpdate() async throws {
        let added = try await model.addSubscription(
            name: "SingleFlightSub",
            input: "trojan://pass1@sf1.example.com:443#SF-1",
            selectSavedSubscription: false
        )
        let entered = expectation(description: "first update entered beforeCommit")
        let gate = AsyncStream<Void>.makeStream()

        let firstTask = Task { @MainActor in
            try await model.updateSubscriptionSource(
                added,
                input: "trojan://pass2@sf2.example.com:443#SF-2",
                mode: .inlineContent,
                beforeCommit: {
                    entered.fulfill()
                    for await _ in gate.stream { break }
                }
            )
        }

        await fulfillment(of: [entered], timeout: 2.0)
        XCTAssertTrue(model.refreshing.contains(added.id))

        do {
            try await model.updateSubscriptionSource(
                added,
                input: "trojan://pass3@sf3.example.com:443#SF-3",
                mode: .inlineContent
            )
            XCTFail("并发修改同一订阅源必须被单飞锁拒绝")
        } catch let error as ProxyManagementError {
            if case .subscriptionRefreshing = error {
                // 符合预期
            } else {
                XCTFail("期望 subscriptionRefreshing，实际得到 \(error)")
            }
        }

        gate.continuation.yield(())
        gate.continuation.finish()
        try await firstTask.value
        XCTAssertFalse(model.refreshing.contains(added.id))
        XCTAssertEqual(model.subscription(added.id)?.nodes.map(\.name), ["SF-2"])
    }

    func testValidateSubscriptionSourceInputAndFileSizeLimit() throws {
        let inlineDir = InlineSubscription.directory(in: workspace.root)
        try FileManager.default.createDirectory(at: inlineDir, withIntermediateDirectories: true)
        let selfID = UUID()
        let otherID = UUID()
        let otherInlineFile = inlineDir.appendingPathComponent("\(otherID.uuidString).txt")
        try "trojan://p@other.example.com:443#Other".write(to: otherInlineFile, atomically: true, encoding: .utf8)

        // 远端模式允许 http/https，严禁 file:// 与本地路径
        XCTAssertNil(ManagerModel.validateSubscriptionSourceInput(
            "https://sub.example.com/feed",
            mode: .remoteURL,
            subscriptionID: selfID,
            inlineDirectory: inlineDir
        ))
        XCTAssertNotNil(ManagerModel.validateSubscriptionSourceInput(
            "file:///tmp/demo.yaml",
            mode: .remoteURL,
            subscriptionID: selfID,
            inlineDirectory: inlineDir
        ))
        XCTAssertNotNil(ManagerModel.validateSubscriptionSourceInput(
            otherInlineFile.absoluteString,
            mode: .remoteURL,
            subscriptionID: selfID,
            inlineDirectory: inlineDir
        ))

        // 本地模式禁止引用其他订阅的内联缓存文件
        XCTAssertNotNil(ManagerModel.validateSubscriptionSourceInput(
            otherInlineFile.path,
            mode: .localFile,
            subscriptionID: selfID,
            inlineDirectory: inlineDir
        ))
        XCTAssertNotNil(ManagerModel.validateSubscriptionSourceInput(
            otherInlineFile.absoluteString,
            mode: .localFile,
            subscriptionID: selfID,
            inlineDirectory: inlineDir
        ))

        // 合法外部本地文件通过校验，超大文件（> 4 MiB）与目录被拦截
        let externalFile = root.appendingPathComponent("valid-sub.yaml")
        try "trojan://p@ext.example.com:443#Ext".write(to: externalFile, atomically: true, encoding: .utf8)
        XCTAssertNil(ManagerModel.validateSubscriptionSourceInput(
            externalFile.path,
            mode: .localFile,
            subscriptionID: selfID,
            inlineDirectory: inlineDir
        ))
        XCTAssertNoThrow(try ManagerModel.validateImportFileSize(at: externalFile))

        let oversizedFile = root.appendingPathComponent("oversized.txt")
        let oversizedData = Data(repeating: UInt8(ascii: "a"), count: ManagerModel.maxImportFileBytes + 1)
        try oversizedData.write(to: oversizedFile)
        XCTAssertThrowsError(try ManagerModel.validateImportFileSize(at: oversizedFile))
        XCTAssertThrowsError(try ManagerModel.validateImportFileSize(at: root))

        // 内联模式拦截远程 URL 与超限正文
        XCTAssertNotNil(ManagerModel.validateSubscriptionSourceInput(
            "https://sub.example.com/feed",
            mode: .inlineContent,
            subscriptionID: selfID,
            inlineDirectory: inlineDir
        ))
        let oversizedText = String(repeating: "a", count: ManagerModel.maxImportFileBytes + 1)
        XCTAssertNotNil(ManagerModel.validateSubscriptionSourceInput(
            oversizedText,
            mode: .inlineContent,
            subscriptionID: selfID,
            inlineDirectory: inlineDir
        ))
    }

    func testImportProxiesBatchMatchesPreviewNamesAndRollsBackCredentialsOnFailure() throws {
        // 先存入一个既有带密码的代理，确认预览编号一致且回滚绝不误删存量密钥
        let existing = ProxySettings(name: "HK-Node", kind: .socks5, host: "192.0.2.10", port: 1080, username: "keep")
        try model.saveProxy(existing, password: "keep-secret", isNew: true, selectSavedProxy: false)

        let rawLines = """
        socks5://u1:p1@198.51.100.11:1080#HK-Node
        socks5://u2:p2@198.51.100.12:1080#hk-node
        socks5://u3:p3@198.51.100.13:1080#JP-Node
        """
        let parsed = ProxyStringParser.parseBatch(rawLines)
        let drafts = parsed.compactMap(\.parsed)
        let previewNames = ManagerModel.resolveBatchProxyNames(
            draftNames: drafts.map { $0.suggestedName ?? "\($0.host):\($0.port)" },
            existingNames: model.proxies.map(\.name)
        )
        XCTAssertEqual(previewNames, ["HK-Node (2)", "hk-node (3)", "JP-Node"])

        let batchItems: [(proxy: ProxySettings, password: String?)] = drafts.map { draft in
            (
                proxy: ProxySettings(
                    name: draft.suggestedName ?? "\(draft.host):\(draft.port)",
                    kind: draft.kind ?? .socks5,
                    host: draft.host,
                    port: draft.port,
                    username: draft.username
                ),
                password: draft.password
            )
        }
        let imported = model.importProxiesBatch(batchItems, selectFirstImported: false)
        XCTAssertNil(imported.transactionError)
        XCTAssertEqual(imported.imported.map(\.name), previewNames, "实际落盘重名编号必须与预览完全一致")

        // 模拟第 2 条密钥写入失败：整批回滚，已写的第 1 条新密钥必须被清除，存量密钥与 proxies.json 保持原样
        final class FailOnSecondWriteCredentials: CredentialStore, @unchecked Sendable {
            private let lock = NSLock()
            private let backing = InMemoryCredentialStore()
            private var writeCount = 0
            private var _writtenKeys: [String] = []
            var writtenKeys: [String] {
                lock.lock()
                defer { lock.unlock() }
                return _writtenKeys
            }

            func password(forKey key: String) throws -> String? {
                try backing.password(forKey: key)
            }
            func setPassword(_ password: String, forKey key: String) throws {
                lock.lock()
                writeCount += 1
                let current = writeCount
                lock.unlock()
                if current == 2 {
                    throw CredentialStoreError.keychain(-25291)
                }
                lock.lock()
                _writtenKeys.append(key)
                lock.unlock()
                try backing.setPassword(password, forKey: key)
            }
            func removePassword(forKey key: String) throws {
                try backing.removePassword(forKey: key)
            }
        }

        let flakyCredentials = FailOnSecondWriteCredentials()
        let failingModel = ManagerModel(workspace: workspace, credentials: flakyCredentials)
        let beforeCount = try workspace.proxies.all().count
        let batchDrafts = ProxyStringParser.parseBatch(
            """
            socks5://a:secret1@203.0.113.10:1080#Batch-A
            socks5://b:secret2@203.0.113.11:1080#Batch-B
            """
        ).compactMap(\.parsed)
        let failingItems: [(proxy: ProxySettings, password: String?)] = batchDrafts.map { draft in
            (
                proxy: ProxySettings(
                    name: draft.suggestedName ?? "\(draft.host):\(draft.port)",
                    kind: draft.kind ?? .socks5,
                    host: draft.host,
                    port: draft.port,
                    username: draft.username
                ),
                password: draft.password
            )
        }

        let failedResult = failingModel.importProxiesBatch(failingItems, selectFirstImported: false)
        XCTAssertNotNil(failedResult.transactionError)
        XCTAssertTrue(failedResult.imported.isEmpty, "事务失败时不得返回部分成功条目")
        XCTAssertEqual(try workspace.proxies.all().count, beforeCount, "事务失败时 proxies.json 不得残留新记录")
        for key in flakyCredentials.writtenKeys {
            XCTAssertNil(try flakyCredentials.password(forKey: key), "事务回滚后必须清理本批已写入的临时钥匙串密码")
        }
        XCTAssertEqual(try credentials.password(forKey: existing.credentialKey), "keep-secret", "存量代理密码不得受影响")
    }

    func testProfileEditorPreservesDraftOnExternalProxyMigrationAndRejectsStaleReferenceOnSave() async throws {
        let proxyA = ProxySettings(name: "Proxy-A", kind: .socks5, host: "192.0.2.21", port: 1080)
        let proxyB = ProxySettings(name: "Proxy-B", kind: .socks5, host: "192.0.2.22", port: 1080)
        try model.saveProxy(proxyA, password: nil, isNew: true, selectSavedProxy: false)
        try model.saveProxy(proxyB, password: nil, isNew: true, selectSavedProxy: false)

        let profile = Profile(name: "OriginName", mode: .ephemeral, proxyID: proxyA.id)
        try model.save(profile, isNew: true)

        let editor = ProfileEditorState(original: profile)
        editor.values.name = "UnsavedDraftName"
        editor.values.notes = "Draft notes must survive migration"
        XCTAssertTrue(editor.hasChanges)

        // 外部在代理工作台删除 Proxy-A 并迁移到 Proxy-B
        try model.deleteProxy(proxyA, strategy: .replaceWithProxy(proxyB.id))
        let migratedOnDisk = try XCTUnwrap(model.profile(profile.id))
        XCTAssertEqual(migratedOnDisk.proxyID, proxyB.id)

        // 编辑器收到外部变更后，保留用户未保存的 name/notes，同时把出站基准同步到 Proxy-B
        editor.receive(migratedOnDisk)
        XCTAssertEqual(editor.values.name, "UnsavedDraftName")
        XCTAssertEqual(editor.values.notes, "Draft notes must survive migration")
        XCTAssertEqual(editor.values.proxyID, proxyB.id)

        // 保存时不应误报 changedExternally，且草稿与新出站一并落盘成功
        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(saved, "外部迁移同步基准后保存草稿应成功，错误：\(editor.errorText ?? "none")")
        let finalProfile = try XCTUnwrap(try workspace.profiles.record(id: profile.id))
        XCTAssertEqual(finalProfile.name, "UnsavedDraftName")
        XCTAssertEqual(finalProfile.notes, "Draft notes must survive migration")
        XCTAssertEqual(finalProfile.proxyID, proxyB.id)

        // Fail-Closed：尝试直接保存引用已不存在的 proxyID 或 subscriptionID 必须被拦截
        var danglingProxyProfile = finalProfile
        danglingProxyProfile.setOutbound(.proxy(UUID()))
        do {
            try await model.saveValidated(danglingProxyProfile, isNew: false)
            XCTFail("引用已删除 proxyID 时 saveValidated 必须 Fail-Closed 报错")
        } catch let error as ProfileEditorError {
            if case .invalid = error {
                // 符合预期
            } else {
                XCTFail("期望 ProfileEditorError.invalid，实际得到 \(error)")
            }
        }

        var danglingSubProfile = finalProfile
        danglingSubProfile.setOutbound(.subscriptionNode(subscriptionID: UUID(), nodeName: "Ghost"))
        do {
            try await model.saveValidated(danglingSubProfile, isNew: false)
            XCTFail("引用已删除 subscriptionID 时 saveValidated 必须 Fail-Closed 报错")
        } catch let error as ProfileEditorError {
            if case .invalid = error {
                // 符合预期
            } else {
                XCTFail("期望 ProfileEditorError.invalid，实际得到 \(error)")
            }
        }
    }

    func testDisplayTextSanitizesCredentialsTokensAndPathsAndDescribesProxyValidationError() {
        let rawDiagnostic = """
        拉取失败：socks5://alice:p#ss@word@proxy.example.com:1080/path?token=topsecret123&API_Key=k999&email=alice@example.com#HK@01
        本地文件：/Users/alice/Documents/private/sub.yaml 临时目录：/private/var/folders/ab/cd123/T/safarier-tmp
        """
        let sanitized = DisplayText.sanitizeDiagnosticText(rawDiagnostic)
        XCTAssertFalse(sanitized.contains("p#ss@word"), "明文代理密码不得出现在脱敏诊断中")
        XCTAssertFalse(sanitized.contains("topsecret123"), "token 查询参数值必须脱敏")
        XCTAssertFalse(sanitized.contains("k999"), "API_Key 查询参数值必须脱敏")
        XCTAssertFalse(sanitized.contains("/Users/alice"), "本机用户目录路径必须脱敏")
        XCTAssertFalse(sanitized.contains("/private/var/folders/ab"), "临时目录绝对路径必须脱敏")
        XCTAssertTrue(sanitized.contains("socks5://***@proxy.example.com:1080"), "保留脱敏后的主机与端口供排障")
        XCTAssertTrue(sanitized.contains("email=alice@example.com"), "非敏感普通查询参数不应误伤")

        let emptyHostText = DisplayText.describe(ProxyValidationError.emptyHost)
        XCTAssertFalse(emptyHostText.contains("ProxyValidationError"))
        let badHostText = DisplayText.describe(ProxyValidationError.invalidHost("http://bob:hunter2@bad.invalid"))
        XCTAssertFalse(badHostText.contains("hunter2"), "invalidHost 报错描述也必须脱敏密码")
        let badPortText = DisplayText.describe(ProxyValidationError.invalidPort(70000))
        XCTAssertTrue(badPortText.contains("70000"))
        XCTAssertFalse(badPortText.contains("ProxyValidationError"))
    }

    func testDeleteSubscriptionMigrateToProxyDowngradesDownstreamWhenTargetAlreadyChained() async throws {
        let sub = try await model.addSubscription(name: "SubToReplace", input: "trojan://p1@s1.example:443#N1", selectSavedSubscription: false)
        let entry = ProxySettings(name: "EntryA", kind: .socks5, host: "10.0.0.1", port: 1080)
        try model.saveProxy(entry, password: nil, isNew: true, selectSavedProxy: false)
        var targetChained = ProxySettings(name: "TargetChained", kind: .socks5, host: "10.0.0.2", port: 1080)
        targetChained.upstream = .proxy(entry.id)
        try model.saveProxy(targetChained, password: nil, isNew: true, selectSavedProxy: false)

        var downstream = ProxySettings(name: "DownstreamExit", kind: .socks5, host: "10.0.0.3", port: 1080)
        downstream.upstream = .node(subscriptionID: sub.id, name: "N1")
        try model.saveProxy(downstream, password: nil, isNew: true, selectSavedProxy: false)

        var profile = Profile(name: "SubBoundProfile", mode: .ephemeral)
        profile.setOutbound(.subscriptionNode(subscriptionID: sub.id, nodeName: "N1"))
        try model.save(profile, isNew: true)

        try model.deleteSubscription(sub, strategy: .migrateToProxy(targetChained.id))

        let migratedProfile = try XCTUnwrap(try workspace.profiles.record(id: profile.id))
        XCTAssertEqual(migratedProfile.outbound, .proxy(targetChained.id))
        XCTAssertEqual(migratedProfile.proxyID, targetChained.id)
        XCTAssertNil(migratedProfile.subscriptionID)
        let updatedDownstream = try XCTUnwrap(try workspace.proxies.record(id: downstream.id))
        XCTAssertNil(updatedDownstream.upstream, "目标代理已有前置时，下游出口必须降为单跳以防形成三跳链路")
        XCTAssertNil(try workspace.subscriptions.record(id: sub.id))
    }

    func testSubscriptionEditorValidateInputEnforcesSelectedMode() {
        XCTAssertNil(SubscriptionEditorView.validateInput("https://example.com/sub?token=1", for: .remoteURL))
        XCTAssertNotNil(SubscriptionEditorView.validateInput("ss://YWVzLTEyOC1nY206cGFzcw@1.2.3.4:8388#HK", for: .remoteURL))
        XCTAssertNotNil(SubscriptionEditorView.validateInput("file:///tmp/clash.yaml", for: .remoteURL))

        XCTAssertNil(SubscriptionEditorView.validateInput("trojan://pass@hk.example:443#HK", for: .inlineText))
        XCTAssertNotNil(SubscriptionEditorView.validateInput("https://example.com/sub", for: .inlineText))
        XCTAssertNotNil(SubscriptionEditorView.validateInput("file:///tmp/clash.yaml", for: .inlineText))

        XCTAssertNil(SubscriptionEditorView.validateInput("file:///tmp/clash.yaml", for: .localFile))
        XCTAssertNotNil(SubscriptionEditorView.validateInput("https://example.com/sub", for: .localFile))
    }

    func testProxyDeletionSheetReconciledSelectionFallsBackWhenCandidatesChange() {
        let first = UUID()
        let second = UUID()

        let switched = ProxyDeletionSheet.reconciledSelection(
            actionMode: .replace,
            replacementProxyID: first,
            candidateIDs: [second]
        )
        XCTAssertEqual(switched.actionMode, .replace)
        XCTAssertEqual(switched.replacementProxyID, second)

        let fallenBack = ProxyDeletionSheet.reconciledSelection(
            actionMode: .replace,
            replacementProxyID: second,
            candidateIDs: []
        )
        XCTAssertEqual(fallenBack.actionMode, .detach)
        XCTAssertNil(fallenBack.replacementProxyID)
    }

    func testSubscriptionDeletionSheetReconciledSelectionFallsBackAcrossModes() {
        let subA = UUID()
        let proxyA = UUID()

        let toProxy = SubscriptionDeletionSheet.reconciledSelection(
            actionMode: .migrateSubscription,
            targetSubscriptionID: subA,
            targetProxyID: proxyA,
            subscriptionCandidateIDs: [],
            proxyCandidateIDs: [proxyA]
        )
        XCTAssertEqual(toProxy.actionMode, .migrateProxy)
        XCTAssertNil(toProxy.targetSubscriptionID)
        XCTAssertEqual(toProxy.targetProxyID, proxyA)

        let toDetach = SubscriptionDeletionSheet.reconciledSelection(
            actionMode: .migrateProxy,
            targetSubscriptionID: nil,
            targetProxyID: proxyA,
            subscriptionCandidateIDs: [],
            proxyCandidateIDs: []
        )
        XCTAssertEqual(toDetach.actionMode, .detach)
        XCTAssertNil(toDetach.targetProxyID)

        let backToSub = SubscriptionDeletionSheet.reconciledSelection(
            actionMode: .migrateProxy,
            targetSubscriptionID: nil,
            targetProxyID: proxyA,
            subscriptionCandidateIDs: [subA],
            proxyCandidateIDs: []
        )
        XCTAssertEqual(backToSub.actionMode, .migrateSubscription)
        XCTAssertEqual(backToSub.targetSubscriptionID, subA)
    }

    func testDraftProxyAbortsImmediatelyWhenTaskAlreadyCancelled() async throws {
        final class AtomicFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func mark() {
                lock.lock()
                value = true
                lock.unlock()
            }
            var isSet: Bool {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }
        let testerCalled = AtomicFlag()
        let modelWithGuard = ManagerModel(
            workspace: workspace,
            credentials: credentials,
            proxyTester: { _, _ in
                testerCalled.mark()
                return ProxyConnectionResult(exitIP: "1.1.1.1", duration: 0.01)
            }
        )
        let draft = ProxySettings(name: "DraftCancel", kind: .socks5, host: "10.0.0.8", port: 1080)
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await modelWithGuard.testDraftProxy(draft, password: nil, isNew: true)
        }
        do {
            _ = try await task.value
            XCTFail("已取消任务应提前抛出 CancellationError")
        } catch is CancellationError {
            // 符合预期
        }
        XCTAssertFalse(testerCalled.isSet, "已取消任务不应继续触发底层测速调用")
    }

    func testDisplayTextSanitizesTrailingPunctuationSlashPasswordAndFragmentEmail() {
        let colonError = "dial http://alice:secret@proxy.example.com:8080: connection refused"
        let sanitizedColon = DisplayText.sanitizeDiagnosticText(colonError)
        XCTAssertFalse(sanitizedColon.contains("secret"))
        XCTAssertTrue(sanitizedColon.contains("http://***@proxy.example.com:8080:"))

        let bracketError = "[http://alice:secret@proxy.example.com:8080] and [http://bob:hunter2@[2001:db8::1]:8080]"
        let sanitizedBracket = DisplayText.sanitizeDiagnosticText(bracketError)
        XCTAssertFalse(sanitizedBracket.contains("secret"))
        XCTAssertFalse(sanitizedBracket.contains("hunter2"))
        XCTAssertTrue(sanitizedBracket.contains("[http://***@proxy.example.com:8080]"))
        XCTAssertTrue(sanitizedBracket.contains("[http://***@[2001:db8::1]:8080]"))

        let numericSlashPass = "http://alice:2026/secret@proxy.example.com:8080"
        let sanitizedNumericSlash = DisplayText.sanitizeDiagnosticText(numericSlashPass)
        XCTAssertFalse(sanitizedNumericSlash.contains("2026/secret"))
        XCTAssertEqual(sanitizedNumericSlash, "http://***@proxy.example.com:8080")

        let emailUserSlashPass = "http://alice@corp.example.com:p/ss@proxy.example.com:8080"
        let sanitizedEmailSlash = DisplayText.sanitizeDiagnosticText(emailUserSlashPass)
        XCTAssertFalse(sanitizedEmailSlash.contains("p/ss"))
        XCTAssertEqual(sanitizedEmailSlash, "http://***@proxy.example.com:8080")

        let fragmentEmail = "http://alice:secret@proxy.example.com:8080#contact@ops.example.com"
        let sanitizedFragment = DisplayText.sanitizeDiagnosticText(fragmentEmail)
        XCTAssertFalse(sanitizedFragment.contains("secret"))
        XCTAssertEqual(sanitizedFragment, "http://***@proxy.example.com:8080#contact@ops.example.com")
    }

    func testLocalSubscriptionPathCanonicalizationBlocksSymlinkTraversalCaseVariantsHardLinksAndPreservesSelfSymlink() async throws {
        let inlineDir = InlineSubscription.directory(in: workspace.root)
        try FileManager.default.createDirectory(at: inlineDir, withIntermediateDirectories: true)

        let otherID = UUID()
        let otherInlineFile = inlineDir.appendingPathComponent("\(otherID.uuidString).txt")
        try "trojan://pass@other.example.com:443#Other".write(to: otherInlineFile, atomically: true, encoding: .utf8)

        let selfID = UUID()
        // 1. symlink + `..` 穿越绕过：`linkdir -> inlineDir/sub`，访问 `linkdir/../<otherID>.txt`
        let subDir = inlineDir.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        let linkDir = root.appendingPathComponent("linkdir")
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: subDir)
        let traversalPath = linkDir.path + "/../\(otherID.uuidString).txt"
        XCTAssertNotNil(
            ManagerModel.validateSubscriptionSourceInput(
                traversalPath,
                mode: .localFile,
                subscriptionID: selfID,
                inlineDirectory: inlineDir
            ),
            "symlink + `..` 指向其他订阅内联文件必须被拦截"
        )

        // 2. 大小写变体绕过（仅在大小写不敏感卷上生效，验证在 macOS 默认 APFS 上拦截）
        let isCaseSensitive = (try? inlineDir.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? false
        if !isCaseSensitive {
            let uppercaseInlineDir = inlineDir.deletingLastPathComponent()
                .appendingPathComponent(inlineDir.lastPathComponent.uppercased(), isDirectory: true)
            let uppercaseOtherPath = uppercaseInlineDir.appendingPathComponent("\(otherID.uuidString).txt").path
            XCTAssertNotNil(
                ManagerModel.validateSubscriptionSourceInput(
                    uppercaseOtherPath,
                    mode: .localFile,
                    subscriptionID: selfID,
                    inlineDirectory: inlineDir
                ),
                "大小写不敏感卷上使用 SUBSCRIPTIONS-INLINE 变体必须被拦截"
            )
        }

        // 3. 外部硬链接指向其他订阅的内联文件必须被拦截
        let externalHardLink = root.appendingPathComponent("external-hardlink.txt")
        try FileManager.default.linkItem(at: otherInlineFile, to: externalHardLink)
        XCTAssertNotNil(
            ManagerModel.validateSubscriptionSourceInput(
                externalHardLink.path,
                mode: .localFile,
                subscriptionID: selfID,
                inlineDirectory: inlineDir
            ),
            "指向其他订阅内联文件的外部硬链接必须被拦截"
        )

        // 4. 指向当前订阅自身内联文件的符号链接：切换来源时不得误删自身底层内联文件
        let ownSub = try await model.addSubscription(
            name: "SelfInline",
            input: "trojan://pass1@self.example.com:443#Self-1",
            selectSavedSubscription: false
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: ownSub.url.path))
        let selfSymlink = root.appendingPathComponent("self-link.txt")
        try FileManager.default.createSymbolicLink(at: selfSymlink, withDestinationURL: ownSub.url)

        try await model.updateSubscriptionSource(
            ownSub,
            input: selfSymlink.absoluteString,
            mode: .localFile
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: ownSub.url.path),
            "切换到指向自身内联文件的符号链接时，绝不能误删自身内联文件"
        )
    }

    func testUpdateSubscriptionSourcePreservesPreviousInlineFileOnTransientReadError() async throws {
        let added = try await model.addSubscription(
            name: "TransientRollback",
            input: "trojan://oldpass@old.example.com:443#Old-Node",
            selectSavedSubscription: false
        )
        let originalData = try Data(contentsOf: added.url)
        let subscriptionsFile = workspace.root.appendingPathComponent("subscriptions.json")
        let originalStoreData = try Data(contentsOf: subscriptionsFile)
        defer { try? originalStoreData.write(to: subscriptionsFile, options: .atomic) }

        struct TransientError: Error {}
        do {
            try await model.updateSubscriptionSource(
                added,
                input: "trojan://newpass@new.example.com:443#New-Node",
                mode: .inlineContent,
                beforeCommit: {
                    // 模拟回滚检查订阅是否存在时遇到瞬态读库/解码失败
                    try Data("{corrupted".utf8).write(to: subscriptionsFile, options: .atomic)
                    throw TransientError()
                }
            )
            XCTFail("期望抛出 TransientError")
        } catch is TransientError {
            // 符合预期
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: added.url.path), "回滚期读取异常时不得误删原有内联文件")
        XCTAssertEqual(try Data(contentsOf: added.url), originalData, "回滚期读取异常时必须原子恢复旧内联内容")
    }

    func testSaveValidatedRejectsDanglingTwoHopUpstreamProxyAndSubscriptionNode() async throws {
        // 场景 A：上游独立代理已被底层删除
        let upstreamProxy = ProxySettings(name: "Upstream-Entry", kind: .socks5, host: "192.0.2.31", port: 1080)
        try model.saveProxy(upstreamProxy, password: nil, isNew: true, selectSavedProxy: false)
        var chainedExit = ProxySettings(name: "Chained-Exit", kind: .socks5, host: "192.0.2.32", port: 1080)
        chainedExit.upstream = .proxy(upstreamProxy.id)
        try model.saveProxy(chainedExit, password: nil, isNew: true, selectSavedProxy: false)

        // 绕过 UI 直接删除底层上游代理，制造悬空两跳引用
        _ = try workspace.proxies.delete(id: upstreamProxy.id)

        var profileWithBrokenProxyUpstream = Profile(name: "BrokenUpstreamProxy", mode: .ephemeral)
        profileWithBrokenProxyUpstream.setOutbound(.proxy(chainedExit.id))
        do {
            try await model.saveValidated(profileWithBrokenProxyUpstream, isNew: true)
            XCTFail("上游独立代理缺失时 saveValidated 必须 Fail-Closed 拦截")
        } catch let error as ProfileEditorError {
            if case .invalid = error {
                // 符合预期
            } else {
                XCTFail("期望 ProfileEditorError.invalid，实际得到 \(error)")
            }
        }

        // 场景 B：上游订阅节点最初存在，后续订阅更新将其移除造成悬空两跳引用
        let sub = try await model.addSubscription(
            name: "UpstreamSub",
            input: "trojan://pass@up.example.com:443#UpNode",
            selectSavedSubscription: false
        )
        var chainedSubExit = ProxySettings(name: "Chained-Sub-Exit", kind: .socks5, host: "192.0.2.33", port: 1080)
        chainedSubExit.upstream = .node(subscriptionID: sub.id, name: "UpNode")
        try model.saveProxy(chainedSubExit, password: nil, isNew: true, selectSavedProxy: false)

        try workspace.subscriptions.mutate(id: sub.id) { record in
            record.nodes = [
                SubscriptionNode(name: "OtherNode", type: .trojan, server: "other.example.com", serverPort: 443, password: "pass")
            ]
        }
        model.reload()

        var profileWithBrokenSubUpstream = Profile(name: "BrokenUpstreamSub", mode: .ephemeral)
        profileWithBrokenSubUpstream.setOutbound(.proxy(chainedSubExit.id))
        do {
            try await model.saveValidated(profileWithBrokenSubUpstream, isNew: true)
            XCTFail("上游订阅节点不存在时 saveValidated 必须 Fail-Closed 拦截")
        } catch let error as ProfileEditorError {
            if case .invalid = error {
                // 符合预期
            } else {
                XCTFail("期望 ProfileEditorError.invalid，实际得到 \(error)")
            }
        }
    }

    func testDeleteSubscriptionRemovesInlineFileEvenWithStaleRemoteSnapshot() async throws {
        let initialRemoteURL = URL(string: "https://sub.example.com/feed.txt")!
        let staleRemoteSnapshot = Subscription(
            name: "SwitchToInline",
            url: initialRemoteURL,
            nodes: [
                SubscriptionNode(name: "R1", type: .trojan, server: "r1.example.com", serverPort: 443, password: "p")
            ]
        )
        try workspace.subscriptions.insert(staleRemoteSnapshot)
        model.reload()

        // 先在线切换到内联订阅，此时磁盘生成了 subscriptions-inline/<id>.txt
        try await model.updateSubscriptionSource(
            staleRemoteSnapshot,
            input: "trojan://pass@inline.example.com:443#InlineNode",
            mode: .inlineContent
        )
        let updated = try XCTUnwrap(model.subscription(staleRemoteSnapshot.id))
        XCTAssertTrue(InlineSubscription.isInline(updated.url, in: workspace.root))
        XCTAssertTrue(FileManager.default.fileExists(atPath: updated.url.path))

        // 使用过时的远程快照调用 deleteSubscription，也必须通过最新删除记录清理掉内联文件
        try model.deleteSubscription(staleRemoteSnapshot, strategy: .forbidIfReferenced)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: updated.url.path),
            "使用旧远程快照删除订阅后，磁盘上最新的内联文件也必须被清理"
        )
    }

    func testBatchProxyLineReadinessAndPartialSuccessPhysicalLineRemoval() {
        let blankUserLine = ProxyStringParser.parseBatch("socks5://%20:secret@192.0.2.40:1080#BlankUser").first
        XCTAssertNotNil(blankUserLine)
        XCTAssertFalse(ProxyEditorView.isBatchLineReady(blankUserLine!), "纯空白用户名不得显示为可导入")

        let rawBatch = """
        # keep comment
        socks5://u1:p1@192.0.2.41:1080#OK-1
        socks5://u2@192.0.2.42:1080#MissingPass
        socks5://u3:p3@192.0.2.43:1080#OK-2
        """
        let lines = ProxyStringParser.parseBatch(rawBatch)
        let submitted: [(lineNumber: Int, proxy: ProxySettings, password: String?)] = lines.compactMap { line in
            guard let parsed = line.parsed else { return nil }
            let proxy = ProxySettings(
                name: parsed.defaultDisplayName(fallbackKind: .socks5),
                kind: parsed.kind ?? .socks5,
                host: parsed.host,
                port: parsed.port,
                username: parsed.username
            )
            return (line.lineNumber, proxy, parsed.password)
        }
        let imported = [submitted[0].proxy, submitted[2].proxy]
        let importedNumbers = ProxyEditorView.importedLineNumbers(submitted: submitted, imported: imported)
        XCTAssertEqual(importedNumbers, [2, 4])

        let remaining = ProxyEditorView.removingPhysicalLines(importedNumbers, from: rawBatch)
        XCTAssertEqual(
            remaining,
            """
            # keep comment
            socks5://u2@192.0.2.42:1080#MissingPass
            """
        )
    }

    func testNetworkResourcesSteppedSelectionStartsAtEdgesWhenSelectionFilteredOut() {
        XCTAssertEqual(NetworkResourcesView.steppedSelectionIndex(currentIndex: nil, count: 3, direction: 1), 0)
        XCTAssertEqual(NetworkResourcesView.steppedSelectionIndex(currentIndex: nil, count: 3, direction: -1), 2)
        XCTAssertEqual(NetworkResourcesView.steppedSelectionIndex(currentIndex: 0, count: 3, direction: 1), 1)
        XCTAssertEqual(NetworkResourcesView.steppedSelectionIndex(currentIndex: 0, count: 3, direction: -1), 0)
        XCTAssertNil(NetworkResourcesView.steppedSelectionIndex(currentIndex: nil, count: 0, direction: 1))
    }

    func testDisplayTextSanitizesExclamationBacktickAndPreservesIntranetAndSlashPasswordHosts() {
        let exclamation = "Failed: socks5://alice:s3cr3t@proxy.example.com:1080! and https://bob:hunter2@proxy.example.com!"
        let sanitizedExclamation = DisplayText.sanitizeDiagnosticText(exclamation)
        XCTAssertFalse(sanitizedExclamation.contains("s3cr3t"))
        XCTAssertFalse(sanitizedExclamation.contains("hunter2"))
        XCTAssertTrue(sanitizedExclamation.contains("socks5://***@proxy.example.com:1080!"))
        XCTAssertTrue(sanitizedExclamation.contains("https://***@proxy.example.com!"))

        let backtick = "Invalid proxy `socks5://alice:s3cr3t@proxy.example.com:1080`"
        let sanitizedBacktick = DisplayText.sanitizeDiagnosticText(backtick)
        XCTAssertFalse(sanitizedBacktick.contains("s3cr3t"))
        XCTAssertEqual(sanitizedBacktick, "Invalid proxy `socks5://***@proxy.example.com:1080`")

        let intranetWithPort = "http://intranet:8080/api?email=alice@example.com"
        XCTAssertEqual(DisplayText.sanitizeDiagnosticText(intranetWithPort), intranetWithPort)

        let intranetNoPort = "http://intranet/api?email=alice@example.com"
        XCTAssertEqual(DisplayText.sanitizeDiagnosticText(intranetNoPort), intranetNoPort)

        let slashPassNoPortWithEmailQuery = "https://alice:p/w@proxy.example.com/api?email=a@example.com"
        XCTAssertEqual(
            DisplayText.sanitizeDiagnosticText(slashPassNoPortWithEmailQuery),
            "https://***@proxy.example.com/api?email=a@example.com"
        )
    }
}
