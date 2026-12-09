import XCTest
import SafarierCore
@testable import Safarier

/// 重命名订阅：只改名称，节点、来源和环境绑定不变，刷新后名称保留。
@MainActor
final class SubscriptionRenameTests: XCTestCase {
    private var root: URL!
    private let link = "ss://2022-blake3-aes-128-gcm:++++////AQIDBAUGBwgJCg==@ss.example.com:8388#node-a"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sub-rename-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        setenv("SAFARIER_HOME", root.path, 1)
    }

    override func tearDownWithError() throws {
        unsetenv("SAFARIER_HOME")
        try? FileManager.default.removeItem(at: root)
    }

    private var workspace: SafarierWorkspace { SafarierWorkspace(root: root) }

    private func spin(until condition: () -> Bool, timeout: TimeInterval = 10) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    func testRenameKeepsSourceNodesAndBindings() throws {
        XCTAssertEqual(ManagerCLI.run(["sub", "add", "--name", "1", "--url", link]), 0)
        let original = try XCTUnwrap(workspace.subscriptions.all().first)
        let bound = Profile(name: "bound", mode: .ephemeral, subscriptionID: original.id, nodeName: "node-a")
        try workspace.profiles.insert(bound)

        let model = ManagerModel(workspace: workspace)
        let saved = try model.renameSubscription(original, to: "  机场 A  ")
        XCTAssertEqual(saved, "机场 A")

        let renamed = try XCTUnwrap(workspace.subscriptions.record(id: original.id))
        XCTAssertEqual(renamed.name, "机场 A")
        XCTAssertEqual(renamed.url, original.url)
        XCTAssertEqual(renamed.nodes, original.nodes)
        XCTAssertEqual(model.subscriptions.first?.name, "机场 A")
        let profile = try XCTUnwrap(workspace.profiles.record(id: bound.id))
        XCTAssertEqual(profile.subscriptionID, original.id)
        XCTAssertEqual(profile.nodeName, "node-a")
    }

    func testRenameRejectsEmptyName() throws {
        XCTAssertEqual(ManagerCLI.run(["sub", "add", "--name", "keep", "--url", link]), 0)
        let original = try XCTUnwrap(workspace.subscriptions.all().first)
        let model = ManagerModel(workspace: workspace)
        XCTAssertThrowsError(try model.renameSubscription(original, to: "   "))
        XCTAssertEqual(try workspace.subscriptions.record(id: original.id)?.name, "keep")
    }

    func testRefreshKeepsRenamedName() throws {
        XCTAssertEqual(ManagerCLI.run(["sub", "add", "--name", "old", "--url", link]), 0)
        let original = try XCTUnwrap(workspace.subscriptions.all().first)
        let model = ManagerModel(workspace: workspace)
        try model.renameSubscription(original, to: "new")
        let current = try XCTUnwrap(model.subscriptions.first)
        model.refresh(current)
        spin(until: { !model.refreshing.contains(current.id) && model.subscriptions.first?.updatedAt != original.updatedAt })
        XCTAssertEqual(try workspace.subscriptions.record(id: original.id)?.name, "new")
        XCTAssertEqual(model.subscriptions.first?.name, "new")
    }

    func testRenameEnforcesMaxNameLengthBoundary() throws {
        XCTAssertEqual(ManagerCLI.run(["sub", "add", "--name", "base", "--url", link]), 0)
        let original = try XCTUnwrap(workspace.subscriptions.all().first)
        let model = ManagerModel(workspace: workspace)

        let maxAllowed = String(repeating: "a", count: Subscription.maxNameLength)
        XCTAssertEqual(try model.renameSubscription(original, to: maxAllowed), maxAllowed)
        XCTAssertEqual(try workspace.subscriptions.record(id: original.id)?.name, maxAllowed)

        let tooLong = String(repeating: "b", count: Subscription.maxNameLength + 1)
        XCTAssertThrowsError(try model.renameSubscription(original, to: tooLong))
        XCTAssertEqual(try workspace.subscriptions.record(id: original.id)?.name, maxAllowed)
    }

    func testSaveProxyRejectsSilentOldPasswordReuseWhenDisallowed() throws {
        let store = InMemoryCredentialStore()
        let model = ManagerModel(workspace: workspace, credentials: store)
        var proxy = ProxySettings(name: "corp", kind: .socks5, host: "127.0.0.1", port: 1080, username: "olduser")
        try model.saveProxy(proxy, password: "old-secret", isNew: true)

        proxy.username = "newuser"
        XCTAssertThrowsError(try model.saveProxy(proxy, password: nil, isNew: false, allowExistingPassword: false)) { error in
            XCTAssertTrue(error is ProxyManagementError)
        }
        // 原凭据与记录保持不变
        XCTAssertEqual(try store.password(forKey: proxy.credentialKey), "old-secret")
        XCTAssertEqual(try workspace.proxies.record(id: proxy.id)?.username, "olduser")

        // 显式提供新密码时可保存成功
        try model.saveProxy(proxy, password: "new-secret", isNew: false, allowExistingPassword: false)
        XCTAssertEqual(try store.password(forKey: proxy.credentialKey), "new-secret")
        XCTAssertEqual(try workspace.proxies.record(id: proxy.id)?.username, "newuser")
    }
}

private final class InMemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private var storage: [String: String] = [:]

    func password(forKey key: String) throws -> String? { storage[key] }
    func setPassword(_ password: String, forKey key: String) throws { storage[key] = password }
    func removePassword(forKey key: String) throws { storage.removeValue(forKey: key) }
}
