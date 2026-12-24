import XCTest
import AppKit
import SafarierCore
import SafarierWebKit
@testable import Safarier

/// 启动页签等待扩展后台脚本就绪后再打开与开放 Agent 桥接，超时时仍能正常启动。
@MainActor
final class ExtensionStartupTests: XCTestCase {
    func testTimeoutStartsEvenWhenExtensionsNeverSettle() async throws {
        var runs = 0
        BrowserSession.runOnce(
            after: { await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in } },
            timeout: 0.1
        ) {
            runs += 1
        }
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(runs, 1)
    }

    func testReadyStartsOnceBeforeTimeout() async throws {
        var runs = 0
        BrowserSession.runOnce(after: {}, timeout: 0.3) { runs += 1 }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(runs, 1)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(runs, 1, "超时分支不应再次触发启动")
    }

    /// 没有启用扩展时无需等待：`start` 返回时窗口与 Agent 桥接均已就绪。
    func testStartsImmediatelyWithoutExtensions() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("safarier-start-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let profile = Profile(name: "start", mode: .ephemeral)
        let output = try WebViewConfigurationFactory(
            credentials: InMemoryCredentialStore(),
            safariApplicationName: nil,
            extensionWorkspace: workspace
        ).make(profile: profile, proxy: nil, processLanguages: [])
        let session = BrowserSession(
            profile: profile,
            output: output,
            outboundDescription: "直连",
            diagnostics: SPIDiagnostics(),
            workspace: workspace
        )
        defer {
            session.stopAgentBridge()
            for controller in session.openControllers { controller.window.close() }
        }
        session.start(urls: [], background: true)
        XCTAssertEqual(session.openControllers.count, 1)
        XCTAssertNotNil(session.agentBridge)
    }

    /// 启用了扩展且后台脚本尚未就绪时：`start` 先等待后台脚本就绪，期间不提前建启动页签也不开放 Agent socket；
    /// 后台就绪后再依次创建启动页签并启动 Agent 桥接。
    func testStartupWaitsForExtensionBackgroundAndStartsAgentBridgeAfterOpeningTabs() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("safarier-ext-start-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let profile = Profile(name: "ext-start", mode: .ephemeral)
        let baseOutput = try WebViewConfigurationFactory(
            credentials: InMemoryCredentialStore(),
            safariApplicationName: nil
        ).make(profile: profile, proxy: nil, processLanguages: [])

        let stubRuntime = StubExtensionRuntime(pendingID: UUID())
        let output = WebViewConfigurationFactory.Output(
            configuration: baseOutput.configuration,
            extensionRuntime: stubRuntime,
            report: baseOutput.report,
            preparePopup: baseOutput.preparePopup,
            prepareNavigationPreferences: baseOutput.prepareNavigationPreferences,
            effectiveOutboundProxy: baseOutput.effectiveOutboundProxy
        )
        let session = BrowserSession(
            profile: profile,
            output: output,
            outboundDescription: "直连",
            diagnostics: SPIDiagnostics(),
            workspace: workspace
        )
        defer {
            session.stopAgentBridge()
            for controller in session.openControllers { controller.window.close() }
        }

        let startURL = URL(string: "about:blank#startup")!
        session.start(urls: [startURL], background: true)

        // 后台尚未就绪：既不能提前打开启动页签，也不能提前开放 Agent 桥接。
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(session.openControllers.isEmpty, "扩展后台就绪前不应打开启动页签")
        XCTAssertNil(session.agentBridge, "启动页签尚未创建时不应开放 Agent 桥接")

        // 放行扩展后台就绪后，应尽快建好启动页签并启动 Agent 桥接。
        stubRuntime.finishBackgroundStartup()
        let deadline = Date().addingTimeInterval(2.0)
        while (session.openControllers.isEmpty || session.agentBridge == nil) && Date() < deadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(session.openControllers.count, 1)
        XCTAssertNotNil(session.agentBridge)
    }
}

@MainActor
private final class StubExtensionRuntime: WebExtensionRuntimeProtocol {
    var states: [UUID: WebExtensionLoadState]
    var onStateChange: (@MainActor () -> Void)?
    private var settled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(pendingID: UUID) {
        self.states = [pendingID: .pending]
    }

    func finishBackgroundStartup() {
        guard !settled else { return }
        settled = true
        for id in states.keys { states[id] = .loaded }
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
        onStateChange?()
    }

    func waitUntilSettled() async {
        guard !settled else { return }
        await withCheckedContinuation { continuation in
            if settled {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }

    func load(_ record: SafarierExtensionRecord) async { states[record.id] = .loaded }
    func reload(_ record: SafarierExtensionRecord) async { states[record.id] = .loaded }
    func unload(_ recordID: UUID) { states.removeValue(forKey: recordID) }
    func removeExtensionData(for recordID: UUID) async {}
    func runtimeErrors(for recordID: UUID) -> [String] { [] }
    func setInspectable(_ inspectable: Bool) {}
    func loadedRecordIDs() -> [UUID] { states.compactMap { $0.value == .loaded ? $0.key : nil } }
    func snapshots() -> [WebExtensionSnapshot] { [] }
}
