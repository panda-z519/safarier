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
}
