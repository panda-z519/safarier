import AppKit
import Foundation
import XCTest
@testable import Safarier
@testable import SafarierCore
@testable import SafarierWebKit

// MARK: - 本地 URLProtocol 测试桩（零外网访问）

private final class BetaStubURLProtocol: URLProtocol, @unchecked Sendable {
    enum StubAction: @unchecked Sendable {
        case data(statusCode: Int, headers: [String: String], chunks: [Data])
        case redirect(statusCode: Int, location: String)
        case slowChunks(chunks: [Data], delayNs: UInt64)
        case error(Error)
    }

    private static let lock = NSLock()
    private static var handler: (@Sendable (URLRequest) -> StubAction)?
    private static var requestCountStorage = 0

    static func setHandler(_ newHandler: (@Sendable (URLRequest) -> StubAction)?) {
        lock.withLock {
            handler = newHandler
            requestCountStorage = 0
        }
    }

    static var requestCount: Int {
        lock.withLock { requestCountStorage }
    }

    static func makeConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BetaStubURLProtocol.self]
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return config
    }

    private var cancelled = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let action: StubAction? = Self.lock.withLock {
            Self.requestCountStorage += 1
            return Self.handler?(request)
        }
        guard let url = request.url, let client else { return }
        guard let action else {
            client.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        switch action {
        case .error(let err):
            client.urlProtocol(self, didFailWithError: err)

        case .redirect(let statusCode, let location):
            let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": location]
            )!
            if let redirectURL = URL(string: location, relativeTo: url)?.absoluteURL {
                var nextReq = URLRequest(url: redirectURL)
                nextReq.httpMethod = request.httpMethod
                client.urlProtocol(self, wasRedirectedTo: nextReq, redirectResponse: response)
            } else {
                client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client.urlProtocolDidFinishLoading(self)
            }

        case .data(let statusCode, let headers, let chunks):
            let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks {
                if cancelled { return }
                client.urlProtocol(self, didLoad: chunk)
            }
            if !cancelled {
                client.urlProtocolDidFinishLoading(self)
            }

        case .slowChunks(let chunks, let delayNs):
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                for chunk in chunks {
                    if self.cancelled { return }
                    usleep(useconds_t(delayNs / 1_000))
                    if self.cancelled { return }
                    self.client?.urlProtocol(self, didLoad: chunk)
                }
                if !self.cancelled {
                    self.client?.urlProtocolDidFinishLoading(self)
                }
            }
        }
    }

    override func stopLoading() {
        cancelled = true
    }
}

/// 线程安全原子计数器，供并发测试桩零警告使用。
private final class AtomicIntBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func incrementAndGet() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }
}

/// 线程安全请求 URL 收集器，供测试桩校验实际发出的查询参数。
private final class AtomicURLListBox: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []

    func append(_ url: URL) {
        lock.withLock { urls.append(url) }
    }

    func snapshot() -> [URL] {
        lock.withLock { urls }
    }
}

/// 异步信号门闩，供 `async` 闭包安全等待与释放，避免在异步上下文调用 `DispatchSemaphore.wait`。
private actor AsyncGateLatch {
    private var signalled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        signalled = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        if signalled { return }
        await withCheckedContinuation { continuation in
            if signalled {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }
}

@MainActor
final class BetaMarketplaceManagerTests: XCTestCase {
    override func tearDown() {
        BetaStubURLProtocol.setHandler(nil)
        BetaSafeIconLoader.shared.clearCache()
        BetaSafeIconLoader.shared.sessionConfiguration = nil
        AboutAndUpdateController.prereleaseOverrideForTesting = nil
        super.tearDown()
    }

    private func makeTempRoot(_ prefix: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func makeModel(workspace: SafarierWorkspace) -> ManagerModel {
        ManagerModel(workspace: workspace, extensionDiscovery: { [] })
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertTrue(condition(), "等待异步状态收敛超时")
    }

    // MARK: - 生命周期、第 4 层预检与拔出保留

    /// 验证测试版首次启用告知、加载入现有库、第 4 层引擎预检失败回滚、非致命告警降级及停用后保留已装扩展。
    func testBetaMarketplaceLifecycleLoadRollbackAndUnplugPreservation() async throws {
        AboutAndUpdateController.prereleaseOverrideForTesting = true
        let root = try makeTempRoot("BetaMarketplaceManagerTests")
        let workspace = SafarierWorkspace(root: root)
        let model = makeModel(workspace: workspace)

        // 初始化零同步扫盘，内置目录按需懒加载
        XCTAssertTrue(ExtensionsWorkspaceTab.allCases.contains(.betaMarketplace))
        XCTAssertFalse(model.betaMarketplaceSettings.isEnabled)
        XCTAssertFalse(model.betaMarketplaceSettings.hasAcceptedBetaNotice)
        model.openBetaMarketplaceTab()
        XCTAssertEqual(model.selection, .extensions)
        XCTAssertEqual(model.extensionsWorkspaceTab, .betaMarketplace)
        XCTAssertFalse(model.betaMarketplaceItems.isEmpty, "进入外接市场后应按需加载内置目录")

        // 首次请求开启先弹知情确认，确认后挂载并进入外接市场分页
        model.requestEnableBetaMarketplace()
        XCTAssertTrue(model.showingBetaOptInAlert)
        XCTAssertFalse(model.betaMarketplaceSettings.isEnabled)

        model.confirmEnableBetaMarketplaceFromNotice()
        XCTAssertFalse(model.showingBetaOptInAlert)
        XCTAssertTrue(model.betaMarketplaceSettings.isEnabled)
        XCTAssertEqual(model.extensionsWorkspaceTab, .betaMarketplace)

        // 准备本地合规扩展目录
        let extDir = root.appendingPathComponent("local-ext", isDirectory: true)
        try FileManager.default.createDirectory(at: extDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Beta Loaded Ext","version":"1.0.0","action":{"default_popup":"p.html"}}"#.utf8)
            .write(to: extDir.appendingPathComponent("manifest.json"))

        let item = BetaMarketExtensionItem(
            id: "test-item-1",
            logicalID: "chromium:testitem1",
            name: "Beta Loaded Ext",
            version: "1.0.0",
            origin: .openSource,
            category: .efficiency,
            sourceLabel: "开源插件",
            descriptionText: "测试扩展",
            iconSymbol: "BE",
            iconTintHex: "#15803D",
            localPath: extDir.path,
            evaluation: BetaCompatibilityEvaluation(verdict: .compatible)
        )
        model.betaMarketplaceItems.insert(item, at: 0)

        // 第 4 层 Safari 引擎预检阻断 → 不入库且卡片转为不满足置灰
        model.betaEnginePreflight = { _ in "Safari 引擎预检失败：模拟装载报错" }
        await model.loadBetaMarketItem(item)
        XCTAssertTrue(model.extensions.isEmpty)
        XCTAssertEqual(model.betaMarketplaceItems.first?.evaluation.verdict, .incompatible)

        // 第 4 层结构化预检返回非致命告警 → 自动降级为 .partial 并弹出两栏知情确认，不直接入库
        model.betaMarketplaceItems[0] = item
        model.betaEnginePreflight = nil
        model.betaEnginePreflightDetailed = { _ in
            WebExtensionPreflightReport(blockingError: nil, warnings: ["部分后台权限在当前系统降级"])
        }
        await model.loadBetaMarketItem(item)
        XCTAssertTrue(model.extensions.isEmpty, "降级为 partial 且未确认时绝不直接入库")
        let pendingPartial = try XCTUnwrap(model.pendingBetaPartialConfirmationItem)
        XCTAssertEqual(pendingPartial.evaluation.verdict, .partial)
        XCTAssertTrue(pendingPartial.evaluation.degradedCapabilities.contains("部分后台权限在当前系统降级"))

        // 用户知情确认后正常入库
        model.pendingBetaPartialConfirmationItem = nil
        await model.loadBetaMarketItem(pendingPartial, allowPartialConfirmed: true)
        XCTAssertEqual(model.extensions.count, 1)
        XCTAssertEqual(model.extensions[0].name, "Beta Loaded Ext")
        XCTAssertEqual(model.extensions[0].sourceKind, "beta-market:openSource")
        if case .installed(let rec) = model.betaMarketInstallState(for: item) {
            XCTAssertEqual(rec.id, model.extensions[0].id)
        } else {
            XCTFail("加载后外接市场状态应同步为 installed")
        }

        // 停用外接市场后分页退回「已安装」，已加载扩展仍保留继续运行
        model.setBetaMarketplaceEnabled(false)
        XCTAssertFalse(model.betaMarketplaceSettings.isEnabled)
        XCTAssertEqual(model.extensionsWorkspaceTab, .installed)
        XCTAssertEqual(model.extensions.count, 1)
    }

    // MARK: - 体检清理、logicalID 保留、原生 Safari 去重与损坏配置保护

    func testCancelPackageCheckCleansStagingAndLocalUserscriptSupportsBOMAndUTF16() async throws {
        AboutAndUpdateController.prereleaseOverrideForTesting = true
        let root = try makeTempRoot("BetaMarketplaceCleanupTests")
        let workspace = SafarierWorkspace(root: root)
        let model = makeModel(workspace: workspace)

        let stagingDir = root.appendingPathComponent("staging-tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let dummyPkg = stagingDir.appendingPathComponent("package.crx")
        try Data("dummy".utf8).write(to: dummyPkg)

        model.betaStagingTracker.register(stagingDir)
        model.betaPackageCheckState = BetaPackageCheckState(
            inputDisplay: "https://example.invalid/ext.crx",
            candidateName: "Pending",
            candidateVersion: "1.0.0",
            origin: .openSource,
            sourceFileURL: dummyPkg,
            temporaryCleanupDirectory: stagingDir,
            isRunning: false,
            isLoaded: false,
            evaluation: BetaCompatibilityEvaluation(verdict: .compatible)
        )
        model.cancelBetaPackageCheck()
        XCTAssertNil(model.betaPackageCheckState)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDir.path), "关闭或取消体检弹窗后必须清理临时目录")

        let bomScript = "\u{FEFF}// ==UserScript==\n// @name         BOM Helper\n// @namespace    https://example.com/bom\n// @version      1.0.0\n// @match        https://example.com/*\n// ==/UserScript==\nconsole.log('bom');\n"
        let bomURL = root.appendingPathComponent("bom.user.js")
        try Data(bomScript.utf8).write(to: bomURL)
        let bomOK = await model.installBetaUserscript(fromLocalFile: bomURL)
        XCTAssertTrue(bomOK)

        let utf16Script = "// ==UserScript==\n// @name         UTF16 Helper\n// @namespace    https://example.com/utf16\n// @version      1.0.0\n// @match        https://example.com/*\n// ==/UserScript==\nconsole.log('utf16');\n"
        let utf16URL = root.appendingPathComponent("utf16.user.js")
        try XCTUnwrap(utf16Script.data(using: .unicode)).write(to: utf16URL)
        let utf16OK = await model.installBetaUserscript(fromLocalFile: utf16URL)
        XCTAssertTrue(utf16OK)

        // 未安装 Userscripts 宿主扩展时，安装成功后 userscriptsList 仍必须刷新可见
        try await waitUntil { model.userscriptsList.count == 2 }
        let installedNames = Set(model.userscriptsList.map(\.name))
        XCTAssertTrue(installedNames.contains("BOM Helper"))
        XCTAssertTrue(installedNames.contains("UTF16 Helper"))

        let marketItem = BetaUserscriptMarketItem(
            id: "scriptcat:9999",
            name: "BOM Helper",
            version: "1.0.0",
            author: "tester",
            sourceLabel: "ScriptCat",
            scene: .general,
            descriptionText: "测试",
            iconSymbol: "BH",
            iconTintHex: "#2563EB",
            scriptCodeURL: "https://scriptcat.org/scripts/code/9999/script.user.js"
        )
        XCTAssertTrue(model.isBetaUserscriptInstalled(marketItem), "未安装宿主扩展时也应识别脚本已入本地库")
    }

    /// 验证商店链接体检保留 chromium logicalID，且当已存在同名原生 Safari 扩展时阻止覆盖。
    func testPackageCheckPreservesLogicalIDAndProtectsNativeSafariExtension() async throws {
        AboutAndUpdateController.prereleaseOverrideForTesting = true
        let root = try makeTempRoot("BetaPackageLogicalIDTests")
        let workspace = SafarierWorkspace(root: root)
        let model = makeModel(workspace: workspace)
        model.betaEnginePreflightDetailed = { _ in WebExtensionPreflightReport() }

        // 先构造本地合规扩展目录并模拟 Chrome 商店链接体检后的保留 logicalID 状态
        let extDir = root.appendingPathComponent("checked-ext", isDirectory: true)
        try FileManager.default.createDirectory(at: extDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Alpha Guard","version":"1.2.0","action":{"default_popup":"p.html"}}"#.utf8)
            .write(to: extDir.appendingPathComponent("manifest.json"))

        // 1. 商店链接解析应把 chromium:<id> 写入 BetaPackageCheckState.logicalID
        let chromeStoreURL = "https://chromewebstore.google.com/detail/alpha-guard/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        BetaStubURLProtocol.setHandler { _ in
            .error(URLError(.cannotConnectToHost))
        }
        model.betaDownloadSessionConfiguration = BetaStubURLProtocol.makeConfiguration()
        model.runBetaPackageCheck(rawInput: chromeStoreURL)
        try await waitUntil { model.betaPackageCheckState?.isRunning == false }
        XCTAssertEqual(model.betaPackageCheckState?.logicalID, "chromium:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")

        // 2. 通过本地包体检带入 logicalID 并成功入库
        model.startBetaLocalPackageCheck(
            sourceURL: extDir,
            display: chromeStoreURL,
            origin: .chrome,
            logicalID: "chromium:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            cleanupDir: nil
        )
        try await waitUntil { model.betaPackageCheckState?.isRunning == false }
        let loaded = await model.loadCheckedBetaPackage()
        XCTAssertTrue(loaded)
        XCTAssertEqual(model.extensions.first?.logicalID, "chromium:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")

        // 3. 当存在同名原生 Safari 扩展（appex 来源）时，体检入库必须拒绝覆盖原生版
        let nativeDir = root.appendingPathComponent("native-ext", isDirectory: true)
        try FileManager.default.createDirectory(at: nativeDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Native Shield","version":"2.0.0","action":{"default_popup":"p.html"}}"#.utf8)
            .write(to: nativeDir.appendingPathComponent("manifest.json"))
        _ = try workspace.importOrUpgradeExtension(
            from: nativeDir,
            logicalID: "com.example.nativeshield",
            sourceKindOverride: "appex"
        )
        model.reloadExtensions()

        let crossDir = root.appendingPathComponent("cross-ext", isDirectory: true)
        try FileManager.default.createDirectory(at: crossDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Native Shield","version":"3.0.0","action":{"default_popup":"p.html"}}"#.utf8)
            .write(to: crossDir.appendingPathComponent("manifest.json"))

        model.startBetaLocalPackageCheck(
            sourceURL: crossDir,
            display: "Native Shield",
            origin: .chrome,
            logicalID: "chromium:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            cleanupDir: nil
        )
        try await waitUntil { model.betaPackageCheckState?.isRunning == false }
        let blockedByNative = await model.loadCheckedBetaPackage()
        XCTAssertFalse(blockedByNative, "同名原生 Safari 扩展存在时不得覆盖导入")
        XCTAssertEqual(model.extensions.first(where: { $0.name == "Native Shield" })?.version, "2.0.0")
    }

    // MARK: - 油猴脚本高危权限与覆盖/降级确认流

    func testUserscriptHighRiskAndOverwriteConfirmationFlow() async throws {
        AboutAndUpdateController.prereleaseOverrideForTesting = true
        let root = try makeTempRoot("BetaUserscriptConfirmTests")
        let workspace = SafarierWorkspace(root: root)
        let model = makeModel(workspace: workspace)

        let highRiskScript = """
        // ==UserScript==
        // @name         Power Tool
        // @namespace    https://example.com/power
        // @version      2.0.0
        // @match        *://*/*
        // @grant        GM_xmlhttpRequest
        // @connect      api.example.com
        // ==/UserScript==
        console.log('power');
        """
        let highRiskURL = root.appendingPathComponent("power.user.js")
        try Data(highRiskScript.utf8).write(to: highRiskURL)

        // 含高危权限与全站 @match：首次导入必须挂起等待确认，不得直接写盘
        let firstAttempt = await model.installBetaUserscript(fromLocalFile: highRiskURL)
        XCTAssertFalse(firstAttempt)
        let pending = try XCTUnwrap(model.pendingBetaUserscriptConfirmation)
        XCTAssertEqual(pending.preview.name, "Power Tool")
        XCTAssertTrue(pending.hasAllSitesMatch)
        XCTAssertTrue(pending.preview.highRiskGrants.contains("GM_xmlhttpRequest"))
        XCTAssertTrue(try model.userscriptsHost.loadAllScripts().isEmpty)

        // 用户确认后经串行队列正式落盘并刷新状态
        let confirmed = await model.confirmPendingBetaUserscriptInstall()
        XCTAssertTrue(confirmed)
        XCTAssertNil(model.pendingBetaUserscriptConfirmation)
        try await waitUntil { model.userscriptsList.contains(where: { $0.name == "Power Tool" }) }

        // 再次导入更低版本（即使无高危权限）：应识别覆盖 + 版本降级并拦截确认
        let downgradeScript = """
        // ==UserScript==
        // @name         Power Tool
        // @namespace    https://example.com/power
        // @version      1.0.0
        // @match        https://example.com/*
        // ==/UserScript==
        console.log('older');
        """
        let downgradeURL = root.appendingPathComponent("power-old.user.js")
        try Data(downgradeScript.utf8).write(to: downgradeURL)
        let secondAttempt = await model.installBetaUserscript(fromLocalFile: downgradeURL)
        XCTAssertFalse(secondAttempt)
        let pendingDowngrade = try XCTUnwrap(model.pendingBetaUserscriptConfirmation)
        XCTAssertTrue(pendingDowngrade.preview.willOverwriteExisting)
        XCTAssertTrue(pendingDowngrade.preview.isDowngrade)
        XCTAssertEqual(pendingDowngrade.preview.existingVersion, "2.0.0")
        model.cancelPendingBetaUserscriptInstall()
        XCTAssertNil(model.pendingBetaUserscriptConfirmation)
    }

    // MARK: - 并发任务防重入令牌与取消保护

    func testConcurrentTaskTokenProtectsRestartedLoadFromStaleDefer() async throws {
        AboutAndUpdateController.prereleaseOverrideForTesting = true
        let root = try makeTempRoot("BetaConcurrentTokenTests")
        let workspace = SafarierWorkspace(root: root)
        let model = makeModel(workspace: workspace)
        model.confirmEnableBetaMarketplaceFromNotice()

        let extDir = root.appendingPathComponent("slow-ext", isDirectory: true)
        try FileManager.default.createDirectory(at: extDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Slow Ext","version":"1.0.0","action":{"default_popup":"p.html"}}"#.utf8)
            .write(to: extDir.appendingPathComponent("manifest.json"))

        let item = BetaMarketExtensionItem(
            id: "concurrent-item",
            logicalID: "chromium:concurrentitem",
            name: "Slow Ext",
            version: "1.0.0",
            origin: .openSource,
            category: .efficiency,
            sourceLabel: "开源插件",
            descriptionText: "并发测试",
            iconSymbol: "SE",
            iconTintHex: "#2563EB",
            localPath: extDir.path,
            evaluation: BetaCompatibilityEvaluation(verdict: .compatible)
        )

        let firstStarted = AsyncGateLatch()
        let releaseFirst = AsyncGateLatch()
        let secondStarted = AsyncGateLatch()
        let releaseSecond = AsyncGateLatch()
        let callCounter = AtomicIntBox()

        model.betaEnginePreflightDetailed = { _ in
            let seq = callCounter.incrementAndGet()
            if seq == 1 {
                await firstStarted.signal()
                await releaseFirst.wait()
                return WebExtensionPreflightReport()
            } else {
                await secondStarted.signal()
                await releaseSecond.wait()
                return WebExtensionPreflightReport()
            }
        }

        // 第 1 次启动 → 停用模块取消第 1 次 → 迅速重新启用并启动第 2 次
        model.startLoadBetaMarketItem(item)
        await firstStarted.wait()
        model.setBetaMarketplaceEnabled(false)
        model.setBetaMarketplaceEnabled(true)

        model.startLoadBetaMarketItem(item)
        await secondStarted.wait()
        let secondToken = try XCTUnwrap(model.betaMarketLoadTasks[item.id]?.token)

        // 释放第 1 次已取消任务，确认其 defer 绝不会误删第 2 次任务的令牌与 loading 集合
        await releaseFirst.signal()
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(model.betaMarketLoadTasks[item.id]?.token, secondToken, "旧任务退出不得清除新任务的令牌占位")
        XCTAssertTrue(model.loadingBetaMarketItemIDs.contains(item.id), "旧任务退出不得提前解除新任务的 loading 状态")

        // 释放第 2 次任务并等待正常完成
        await releaseSecond.signal()
        try await waitUntil { !model.loadingBetaMarketItemIDs.contains(item.id) && model.extensions.count == 1 }
        XCTAssertNil(model.betaMarketLoadTasks[item.id])
    }

    // MARK: - 损坏配置文件防覆写保护

    func testCorruptedSettingsProtectedAndExplicitResetCreatesBackup() async throws {
        AboutAndUpdateController.prereleaseOverrideForTesting = true
        let root = try makeTempRoot("BetaCorruptedSettingsTests")
        let workspace = SafarierWorkspace(root: root)
        let brokenContent = Data("{not valid json".utf8)
        try brokenContent.write(to: root.appendingPathComponent("beta-marketplace.json"))

        let model = makeModel(workspace: workspace)
        model.ensureBetaMarketplaceReady()
        try await waitUntil { model.hasLoadedBetaMarketplaceSettings }
        XCTAssertTrue(model.isBetaMarketplaceSettingsCorrupted)
        // 尝试切开关时绝不静默覆写原损坏文件
        model.confirmEnableBetaMarketplaceFromNotice()
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("beta-marketplace.json")), brokenContent)

        // 显式备份并重置后，原文件备份留存，新配置可正常读取
        model.resetCorruptedBetaMarketplaceSettings()
        XCTAssertFalse(model.isBetaMarketplaceSettingsCorrupted)
        if case .loaded = model.betaMarketplaceSettingsStore.loadResult() {
            // 预期通过
        } else {
            XCTFail("显式重置后应生成合法配置文件")
        }
    }

    // MARK: - 卸载当前选中项停驻相邻项

    func testRemoveSelectedExtensionStaysOnAdjacentItem() async throws {
        let root = try makeTempRoot("BetaAdjacentSelectionTests")
        let workspace = SafarierWorkspace(root: root)
        let model = makeModel(workspace: workspace)

        func makeExt(_ folder: String, _ name: String) throws -> URL {
            let dir = root.appendingPathComponent(folder, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(#"{"manifest_version":3,"name":"\#(name)","version":"1.0.0"}"#.utf8)
                .write(to: dir.appendingPathComponent("manifest.json"))
            return dir
        }

        let raw1 = await model.importExtension(from: try makeExt("e1", "Ext A"))
        let r1 = try XCTUnwrap(raw1).record
        let raw2 = await model.importExtension(from: try makeExt("e2", "Ext B"))
        let r2 = try XCTUnwrap(raw2).record
        let raw3 = await model.importExtension(from: try makeExt("e3", "Ext C"))
        let r3 = try XCTUnwrap(raw3).record
        let ordered = model.extensions
        XCTAssertEqual(ordered.count, 3)

        // 选中中间第 2 项并卸载，应停驻到相邻的下一项而非弹回第 1 项
        let middle = ordered[1]
        let nextNeighbor = ordered[2]
        model.selectedExtensionID = middle.id
        model.removeExtension(middle)
        XCTAssertEqual(model.selectedExtensionID, nextNeighbor.id, "删除中间项后应自动选中相邻下一项")

        // 卸载末尾项，应回退到新的末尾项（即原来的第 1 项）
        model.removeExtension(nextNeighbor)
        XCTAssertEqual(model.selectedExtensionID, ordered[0].id)

        // 删光所有项，停留在空态（selectedExtensionID == nil）
        model.removeExtension(ordered[0])
        XCTAssertNil(model.selectedExtensionID)
        _ = (r1, r2, r3)
    }

    // MARK: - BetaBoundedStreamDownloader 网络安全与边界回归测试（URLProtocol Stub）

    func testBoundedStreamDownloaderSuccessAndErrorBoundaries() async throws {
        let root = try makeTempRoot("BetaDownloaderTests")
        let config = BetaStubURLProtocol.makeConfiguration()

        // 1. 正常分块流式落盘
        let payload = Data("chunk-1-".utf8) + Data("chunk-2-end".utf8)
        BetaStubURLProtocol.setHandler { _ in
            .data(statusCode: 200, headers: [:], chunks: [Data("chunk-1-".utf8), Data("chunk-2-end".utf8)])
        }
        let dest = root.appendingPathComponent("ok.crx")
        FileManager.default.createFile(atPath: dest.path, contents: nil)
        let okURL = URL(string: "https://clients2.google.com/service/update2/crx?test=1")!
        let written = try await BetaBoundedStreamDownloader.downloadToFile(
            request: URLRequest(url: okURL),
            destinationURL: dest,
            maxBytes: 1024,
            httpsErrorDetail: "https-only",
            sizeErrorDetail: "too-large",
            sessionConfiguration: config
        )
        XCTAssertEqual(written, UInt64(payload.count))
        XCTAssertEqual(try Data(contentsOf: dest), payload)

        // 2. 非 2xx 状态码拦截
        BetaStubURLProtocol.setHandler { _ in
            .data(statusCode: 404, headers: [:], chunks: [Data("not found".utf8)])
        }
        do {
            _ = try await BetaBoundedStreamDownloader.fetchData(
                request: URLRequest(url: okURL),
                maxBytes: 1024,
                httpsErrorDetail: "https-only",
                sizeErrorDetail: "too-large",
                sessionConfiguration: config
            )
            XCTFail("HTTP 404 应被拒绝")
        } catch let error as NSError {
            XCTAssertEqual(error.code, 404)
        }

        // 3. 0 字节响应拦截
        BetaStubURLProtocol.setHandler { _ in
            .data(statusCode: 200, headers: [:], chunks: [])
        }
        let emptyDest = root.appendingPathComponent("empty.crx")
        FileManager.default.createFile(atPath: emptyDest.path, contents: nil)
        do {
            _ = try await BetaBoundedStreamDownloader.downloadToFile(
                request: URLRequest(url: okURL),
                destinationURL: emptyDest,
                maxBytes: 1024,
                httpsErrorDetail: "https-only",
                sizeErrorDetail: "empty-or-large",
                sessionConfiguration: config
            )
            XCTFail("0 字节落盘应被拒绝")
        } catch let error as NSError {
            XCTAssertEqual(error.code, -1)
        }

        // 4. 超字节上限即时中断
        BetaStubURLProtocol.setHandler { _ in
            .data(statusCode: 200, headers: [:], chunks: [Data(repeating: 0x41, count: 60), Data(repeating: 0x42, count: 60)])
        }
        do {
            _ = try await BetaBoundedStreamDownloader.fetchData(
                request: URLRequest(url: okURL),
                maxBytes: 100,
                httpsErrorDetail: "https-only",
                sizeErrorDetail: "too-large",
                sessionConfiguration: config
            )
            XCTFail("超字节上限应立即中断")
        } catch let error as NSError {
            XCTAssertEqual(error.code, -1)
        }
    }

    func testBoundedStreamDownloaderRedirectSecurityAndDNSRebinding() async throws {
        let config = BetaStubURLProtocol.makeConfiguration()
        let startURL = URL(string: "https://clients2.google.com/dl/start.crx")!

        // 1. 拦截降级至 HTTP 重定向
        BetaStubURLProtocol.setHandler { _ in
            .redirect(statusCode: 302, location: "http://clients2.googleusercontent.com/pkg.crx")
        }
        do {
            _ = try await BetaBoundedStreamDownloader.fetchData(
                request: URLRequest(url: startURL),
                maxBytes: 1024,
                httpsErrorDetail: "https-only",
                sizeErrorDetail: "too-large",
                sessionConfiguration: config
            )
            XCTFail("降级到 HTTP 重定向必须拦截")
        } catch let error as NSError {
            XCTAssertEqual(error.code, -2)
        }

        // 2. 拦截私网 / 前导零八进制 IP 重定向
        BetaStubURLProtocol.setHandler { _ in
            .redirect(statusCode: 302, location: "https://0177.0.0.1/secret")
        }
        do {
            _ = try await BetaBoundedStreamDownloader.fetchData(
                request: URLRequest(url: startURL),
                maxBytes: 1024,
                httpsErrorDetail: "https-only",
                sizeErrorDetail: "too-large",
                sessionConfiguration: config
            )
            XCTFail("私网/八进制环回 IP 重定向必须拦截")
        } catch let error as NSError {
            XCTAssertEqual(error.code, -2)
        }

        // 3. 拦截非白名单域名重定向
        BetaStubURLProtocol.setHandler { _ in
            .redirect(statusCode: 302, location: "https://evil.example.invalid/malware.crx")
        }
        do {
            _ = try await BetaBoundedStreamDownloader.fetchData(
                request: URLRequest(url: startURL),
                maxBytes: 1024,
                httpsErrorDetail: "https-only",
                sizeErrorDetail: "too-large",
                sessionConfiguration: config
            )
            XCTFail("非白名单重定向必须拦截")
        } catch let error as NSError {
            XCTAssertEqual(error.code, -2)
        }

        // 4. 拦截超过 5 跳重定向
        let hopCounter = AtomicIntBox()
        BetaStubURLProtocol.setHandler { _ in
            let nextHop = hopCounter.incrementAndGet()
            return .redirect(statusCode: 302, location: "https://clients2.googleusercontent.com/hop/\(nextHop)")
        }
        do {
            _ = try await BetaBoundedStreamDownloader.fetchData(
                request: URLRequest(url: startURL),
                maxBytes: 1024,
                httpsErrorDetail: "https-only",
                sizeErrorDetail: "too-large",
                maxRedirects: 5,
                sessionConfiguration: config
            )
            XCTFail("超过 5 跳重定向必须中止")
        } catch let error as NSError {
            XCTAssertEqual(error.code, -5)
        }

        // 5. 显式开启 validateDNS: true 时，DNS Rebinding 指向私网 IP 必须 Fail-Closed 拦截
        BetaStubURLProtocol.setHandler { _ in
            .data(statusCode: 200, headers: [:], chunks: [Data("ok".utf8)])
        }
        do {
            _ = try await BetaBoundedStreamDownloader.fetchData(
                request: URLRequest(url: startURL),
                maxBytes: 1024,
                httpsErrorDetail: "https-only",
                sizeErrorDetail: "too-large",
                sessionConfiguration: config,
                validateDNS: true,
                dnsResolver: { _ in ["127.0.0.1"] }
            )
            XCTFail("显式开启 validateDNS 时，DNS 解析返回环回 IP 必须阻断下载")
        } catch let error as NSError {
            XCTAssertEqual(error.code, -2)
        }

        // 6. 默认配置（validateDNS: nil）下，TUN Fake-IP / 系统代理场景不触发前置本地 DNS 校验，官方白名单域名及白名单重定向正常通过
        let dnsCallCounter = AtomicIntBox()
        let fakeIPRedirectURL = "https://clients2.googleusercontent.com/dl/final.crx"
        BetaStubURLProtocol.setHandler { req in
            if req.url?.absoluteString == startURL.absoluteString {
                return .redirect(statusCode: 302, location: fakeIPRedirectURL)
            }
            return .data(statusCode: 200, headers: [:], chunks: [Data("tun-proxy-ok".utf8)])
        }
        let downloaded = try await BetaBoundedStreamDownloader.fetchData(
            request: URLRequest(url: startURL),
            maxBytes: 1024,
            httpsErrorDetail: "https-only",
            sizeErrorDetail: "too-large",
            sessionConfiguration: config,
            validateDNS: nil,
            dnsResolver: { _ in
                _ = dnsCallCounter.incrementAndGet()
                return ["198.18.0.1"]
            }
        )
        XCTAssertEqual(downloaded, Data("tun-proxy-ok".utf8))
        XCTAssertEqual(dnsCallCounter.incrementAndGet(), 1, "默认配置下白名单下载不得触发本地前置 DNS 解析，避免 TUN Fake-IP 误杀与 DNS 泄露")

        // 7. 默认配置下，字面量 TUN Fake-IP（198.18.0.1）、前导零八进制环回 IP（0177.0.0.1）与非白名单跳转仍 100% 被拦截
        for forbiddenLiteral in ["https://198.18.0.1/pkg.crx", "https://0177.0.0.1/pkg.crx"] {
            do {
                _ = try await BetaBoundedStreamDownloader.fetchData(
                    request: URLRequest(url: URL(string: forbiddenLiteral)!),
                    maxBytes: 1024,
                    httpsErrorDetail: "https-only",
                    sizeErrorDetail: "too-large",
                    sessionConfiguration: config,
                    validateDNS: nil
                )
                XCTFail("字面量禁止地址 \(forbiddenLiteral) 必须被拦截")
            } catch let error as NSError {
                XCTAssertEqual(error.code, -2)
            }
        }

        BetaStubURLProtocol.setHandler { _ in
            .redirect(statusCode: 302, location: "https://198.18.0.1/pkg.crx")
        }
        do {
            _ = try await BetaBoundedStreamDownloader.fetchData(
                request: URLRequest(url: startURL),
                maxBytes: 1024,
                httpsErrorDetail: "https-only",
                sizeErrorDetail: "too-large",
                sessionConfiguration: config,
                validateDNS: nil
            )
            XCTFail("重定向至字面量 198.18.0.1 必须被拦截")
        } catch let error as NSError {
            XCTAssertEqual(error.code, -2)
        }
    }

    func testBoundedStreamDownloaderCancellationAndSafeIconLoader() async throws {
        let config = BetaStubURLProtocol.makeConfiguration()
        let slowURL = URL(string: "https://clients2.google.com/dl/slow.crx")!

        // 取消流式下载不发生二次 resume 崩溃
        BetaStubURLProtocol.setHandler { _ in
            .slowChunks(chunks: [Data("part1".utf8), Data("part2".utf8)], delayNs: 300_000_000)
        }
        let task = Task {
            try await BetaBoundedStreamDownloader.fetchData(
                request: URLRequest(url: slowURL),
                maxBytes: 4096,
                httpsErrorDetail: "https-only",
                sizeErrorDetail: "too-large",
                sessionConfiguration: config
            )
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("取消后的下载不应返回成功")
        } catch {
            // 正常抛出 CancellationError 或 URLError.cancelled，无双 resume 崩溃
        }

        // 受控安全图标加载器：非白名单直接静默拒载；白名单命中缓存不重复请求
        let image = NSImage(size: NSSize(width: 16, height: 16))
        image.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: 16, height: 16).fill()
        image.unlockFocus()
        let pngData = try XCTUnwrap(image.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) })

        BetaSafeIconLoader.shared.clearCache()
        BetaSafeIconLoader.shared.sessionConfiguration = config
        BetaStubURLProtocol.setHandler { _ in
            .data(statusCode: 200, headers: ["Content-Type": "image/png"], chunks: [pngData])
        }

        let blockedIcon = await BetaSafeIconLoader.shared.loadImage(from: "https://evil.example.invalid/icon.png")
        XCTAssertNil(blockedIcon, "非白名单图标主机必须被拒载")
        XCTAssertEqual(BetaStubURLProtocol.requestCount, 0)

        let allowedIconURL = "https://addons.cdn.mozilla.net/user-media/addon_icons/1/test-64.png"
        let firstLoad = await BetaSafeIconLoader.shared.loadImage(from: allowedIconURL)
        XCTAssertNotNil(firstLoad)
        XCTAssertEqual(BetaStubURLProtocol.requestCount, 1)

        let cachedLoad = await BetaSafeIconLoader.shared.loadImage(from: allowedIconURL)
        XCTAssertNotNil(cachedLoad)
        XCTAssertEqual(BetaStubURLProtocol.requestCount, 1, "命中 NSCache 后不得重复发网络请求")
    }

    // MARK: - beta.4：Greasy Fork 双源切换、按域名反查、.user.css 导入与 Safari GM_* 兼容确认

    /// 验证切换 Greasy Fork 源后按域名 `site=` 反查脚本、`greasyfork:<id>` 已安装识别，以及失败后切回 ScriptCat 恢复。
    func testGreasyForkDualSourceDomainLookupAndInstalledRecognition() async throws {
        AboutAndUpdateController.prereleaseOverrideForTesting = true
        let root = try makeTempRoot("BetaGreasyForkDualSourceTests")
        let workspace = SafarierWorkspace(root: root)
        let model = makeModel(workspace: workspace)
        model.betaDownloadSessionConfiguration = BetaStubURLProtocol.makeConfiguration()

        let capturedURLs = AtomicURLListBox()
        let greasyForkPayload = """
        [
          {
            "id": 491001,
            "name": "Bili Player Plus",
            "version": "3.4.0",
            "description": "增强视频播放快捷键与清晰度记忆",
            "code_url": "https://update.greasyfork.org/scripts/491001/Bili%20Player%20Plus.user.js",
            "url": "https://greasyfork.org/zh-CN/scripts/491001-bili-player-plus",
            "users": [{ "name": "BiliDev" }],
            "total_installs": 125000,
            "daily_installs": 860,
            "good_ratings": 95,
            "ok_ratings": 4,
            "bad_ratings": 1,
            "applies_to": ["bilibili.com"]
          }
        ]
        """

        BetaStubURLProtocol.setHandler { req in
            if let url = req.url {
                capturedURLs.append(url)
            }
            return .data(
                statusCode: 200,
                headers: ["Content-Type": "application/json; charset=utf-8"],
                chunks: [Data(greasyForkPayload.utf8)]
            )
        }

        XCTAssertEqual(model.selectedBetaUserscriptSource, .all, "新建模型默认应选择全部来源")
        XCTAssertEqual(model.betaUserscriptLoadedSource, .all)

        model.selectedBetaUserscriptSource = .greasyFork
        model.fetchBetaUserscripts(query: "bilibili.com", sort: .todayDownload)
        try await waitUntil { !model.isLoadingBetaUserscripts && model.betaUserscriptItems.count == 1 }

        XCTAssertEqual(model.betaUserscriptLoadedSource, .greasyFork)
        XCTAssertNil(model.betaUserscriptError)
        let firstURL = try XCTUnwrap(capturedURLs.snapshot().first)
        XCTAssertEqual(firstURL.host?.lowercased(), "api.greasyfork.org")
        let firstComponents = try XCTUnwrap(URLComponents(url: firstURL, resolvingAgainstBaseURL: false))
        let firstQueryItems = Dictionary(uniqueKeysWithValues: (firstComponents.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(firstQueryItems["site"], "bilibili.com")
        XCTAssertEqual(firstQueryItems["sort"], "daily_installs")

        let item = try XCTUnwrap(model.betaUserscriptItems.first)
        XCTAssertEqual(item.id, "greasyfork:491001")
        XCTAssertFalse(model.isBetaUserscriptInstalled(item))

        // 验证 `site:github.com` 语法也会转换为 `site=github.com`
        model.fetchBetaUserscripts(query: "site:github.com", sort: .totalDownload, source: .greasyFork)
        try await waitUntil { !model.isLoadingBetaUserscripts && capturedURLs.snapshot().count >= 2 }
        let secondURL = try XCTUnwrap(capturedURLs.snapshot().last)
        let secondComponents = try XCTUnwrap(URLComponents(url: secondURL, resolvingAgainstBaseURL: false))
        let secondQueryItems = Dictionary(uniqueKeysWithValues: (secondComponents.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(secondQueryItems["site"], "github.com")
        XCTAssertEqual(secondQueryItems["sort"], "total_installs")

        // 本地安装带 Greasy Fork @downloadURL 但自定义 @name 的脚本，验证通过 greasyfork:491001 ID 识别已安装
        let aliasScript = """
        // ==UserScript==
        // @name         Bili Custom Alias
        // @namespace    https://example.com/bili
        // @version      3.4.0
        // @match        https://www.bilibili.com/*
        // @downloadURL  https://update.greasyfork.org/scripts/491001/Bili%20Player%20Plus.user.js
        // ==/UserScript==
        console.log('bili');
        """
        let aliasFile = root.appendingPathComponent("bili-alias.user.js")
        try Data(aliasScript.utf8).write(to: aliasFile)
        let installedAlias = await model.installBetaUserscript(fromLocalFile: aliasFile)
        XCTAssertTrue(installedAlias)
        try await waitUntil { model.userscriptsList.contains(where: { $0.name == "Bili Custom Alias" }) }
        XCTAssertTrue(model.isBetaUserscriptInstalled(item), "应能按 greasyfork:<id> 识别已安装脚本")

        // 1) 同源下 Greasy Fork 网络失败：展示可读错误，不混入 ScriptCat 精选脚本
        BetaStubURLProtocol.setHandler { _ in .error(URLError(.cannotConnectToHost)) }
        model.fetchBetaUserscripts(query: "", sort: .todayDownload, source: .greasyFork)
        try await waitUntil { !model.isLoadingBetaUserscripts && model.betaUserscriptError != nil }
        XCTAssertTrue(model.betaUserscriptItems.allSatisfy { $0.id.hasPrefix("greasyfork:") }, "Greasy Fork 失败时不应静默混入 ScriptCat 精选脚本")

        // 2) 切回 ScriptCat 且离线时自动回退内置精选脚本
        model.selectedBetaUserscriptSource = .scriptCat
        model.fetchBetaUserscripts(query: "", sort: .todayDownload, source: .scriptCat)
        try await waitUntil { !model.isLoadingBetaUserscripts && !model.betaUserscriptItems.isEmpty }
        XCTAssertEqual(model.betaUserscriptLoadedSource, .scriptCat)

        // 3) 从 ScriptCat 切到 Greasy Fork 且拉取失败：清空旧源列表并保持错误态，不伪装成 ScriptCat 精选
        model.fetchBetaUserscripts(query: "", sort: .todayDownload, source: .greasyFork)
        try await waitUntil { !model.isLoadingBetaUserscripts && model.betaUserscriptError != nil }
        XCTAssertTrue(model.betaUserscriptItems.isEmpty, "切换到 Greasy Fork 拉取失败时应保持空列表与错误态")
    }

    /// 验证本地 `.user.css`（`==UserStyle==`）全链路导入落盘、计入已安装列表以及覆盖确认弹窗准确携带 `scriptType == "css"`。
    func testLocalUserCSSImportAndConfirmationTypeTag() async throws {
        AboutAndUpdateController.prereleaseOverrideForTesting = true
        let root = try makeTempRoot("BetaUserCSSImportTests")
        let workspace = SafarierWorkspace(root: root)
        let model = makeModel(workspace: workspace)

        let styleContentV1 = """
        /* ==UserStyle==
        @name         Clean Docs Dark
        @namespace    https://userstyles.world/style/1024
        @version      1.0.0
        @description  极简文档夜间主题
        @match        https://example.com/*
        ==/UserStyle== */
        body { background: #111; color: #eee; }
        """
        let cssFileV1 = root.appendingPathComponent("clean-docs.user.css")
        try Data(styleContentV1.utf8).write(to: cssFileV1)

        // 1. 首次安装无高危、非全站、无覆盖的 `.user.css` 应直接落盘成功并进入 userscriptsList
        let firstOK = await model.installBetaUserscript(fromLocalFile: cssFileV1)
        XCTAssertTrue(firstOK)
        XCTAssertNil(model.pendingBetaUserscriptConfirmation)
        try await waitUntil { model.userscriptsList.contains(where: { $0.name == "Clean Docs Dark" }) }
        let installedCSS = try XCTUnwrap(model.userscriptsList.first(where: { $0.name == "Clean Docs Dark" }))
        XCTAssertEqual(installedCSS.type, "css")
        XCTAssertTrue(installedCSS.filename.lowercased().hasSuffix(".user.css"))

        let styleMarketItem = BetaUserscriptMarketItem(
            id: "userstyles:1024",
            name: "Clean Docs Dark",
            version: "1.0.0",
            author: "StyleAuthor",
            sourceLabel: "UserStyles.world",
            scene: .general,
            descriptionText: "夜间样式",
            iconSymbol: "CSS",
            iconTintHex: "#7C3AED",
            scriptCodeURL: "https://userstyles.world/api/style/1024.user.css"
        )
        XCTAssertTrue(model.isBetaUserscriptInstalled(styleMarketItem), "本地 .user.css 落盘后应被市场识别为已安装")

        // 2. 再次导入同名新版样式触发覆盖确认弹窗，确认 preview.scriptType == "css"
        let styleContentV2 = """
        /* ==UserStyle==
        @name         Clean Docs Dark
        @namespace    https://userstyles.world/style/1024
        @version      1.2.0
        @description  极简文档夜间主题（升级版）
        @match        https://example.com/*
        ==/UserStyle== */
        body { background: #0f172a; color: #f8fafc; }
        """
        let cssFileV2 = root.appendingPathComponent("clean-docs-v2.user.css")
        try Data(styleContentV2.utf8).write(to: cssFileV2)

        let secondAttempt = await model.installBetaUserscript(fromLocalFile: cssFileV2)
        XCTAssertFalse(secondAttempt)
        let pending = try XCTUnwrap(model.pendingBetaUserscriptConfirmation)
        XCTAssertEqual(pending.preview.scriptType, "css")
        XCTAssertTrue(pending.preview.willOverwriteExisting)
        XCTAssertEqual(pending.preview.existingVersion, "1.0.0")
        XCTAssertTrue(pending.preview.unsupportedSafariGrants.isEmpty)

        let confirmed = await model.confirmPendingBetaUserscriptInstall()
        XCTAssertTrue(confirmed)
        try await waitUntil { model.userscriptsList.first(where: { $0.name == "Clean Docs Dark" })?.version == "1.2.0" }
    }

    /// 验证即使脚本无高危权限、非全站且不覆盖旧版，只要声明了 Safari Userscripts 不支持的 Tampermonkey `GM_*` 接口，
    /// 也会强制触发 `pendingBetaUserscriptConfirmation` 兼容确认弹窗并携带完整 `unsupportedSafariGrants`。
    func testUnsupportedSafariGMGrantsTriggerConfirmationEvenWithoutHighRisk() async throws {
        AboutAndUpdateController.prereleaseOverrideForTesting = true
        let root = try makeTempRoot("BetaSafariGMCompatTests")
        let workspace = SafarierWorkspace(root: root)
        let model = makeModel(workspace: workspace)

        // 1. 仅含非高危但 Safari 暂不支持的 GM_registerMenuCommand 与 GM_notification
        let compatOnlyScript = """
        // ==UserScript==
        // @name         Menu Command Helper
        // @namespace    https://example.com/menu-helper
        // @version      1.0.0
        // @match        https://example.com/*
        // @grant        GM_registerMenuCommand
        // @grant        GM_notification
        // ==/UserScript==
        console.log('menu');
        """
        let compatFile = root.appendingPathComponent("menu-helper.user.js")
        try Data(compatOnlyScript.utf8).write(to: compatFile)

        let firstAttempt = await model.installBetaUserscript(fromLocalFile: compatFile)
        XCTAssertFalse(firstAttempt, "声明了 Safari 不支持的 GM_* 接口时必须先弹窗知情确认")
        let pending = try XCTUnwrap(model.pendingBetaUserscriptConfirmation)
        XCTAssertEqual(pending.preview.scriptType, "js")
        XCTAssertTrue(pending.preview.highRiskGrants.isEmpty)
        XCTAssertFalse(pending.preview.willOverwriteExisting)
        XCTAssertFalse(pending.hasAllSitesMatch)
        XCTAssertEqual(pending.preview.unsupportedSafariGrants, ["GM_registerMenuCommand", "GM_notification"])
        XCTAssertTrue(try model.userscriptsHost.loadAllScripts().isEmpty, "用户未确认前不得写盘")

        let confirmed = await model.confirmPendingBetaUserscriptInstall()
        XCTAssertTrue(confirmed)
        XCTAssertNil(model.pendingBetaUserscriptConfirmation)
        try await waitUntil { model.userscriptsList.contains(where: { $0.name == "Menu Command Helper" }) }

        // 2. 同时包含 GM_cookie 的脚本应同时进入 highRiskGrants 与 unsupportedSafariGrants
        let cookieScript = """
        // ==UserScript==
        // @name         Cookie Inspector
        // @namespace    https://example.com/cookie-inspector
        // @version      1.0.0
        // @match        https://example.com/*
        // @grant        GM_cookie
        // @grant        GM_registerMenuCommand
        // ==/UserScript==
        console.log('cookie');
        """
        let cookieFile = root.appendingPathComponent("cookie-inspector.user.js")
        try Data(cookieScript.utf8).write(to: cookieFile)

        let secondAttempt = await model.installBetaUserscript(fromLocalFile: cookieFile)
        XCTAssertFalse(secondAttempt)
        let pendingCookie = try XCTUnwrap(model.pendingBetaUserscriptConfirmation)
        XCTAssertTrue(pendingCookie.preview.highRiskGrants.contains("GM_cookie"))
        XCTAssertEqual(pendingCookie.preview.unsupportedSafariGrants, ["GM_cookie", "GM_registerMenuCommand"])
        model.cancelPendingBetaUserscriptInstall()
        XCTAssertNil(model.pendingBetaUserscriptConfirmation)
    }

    // MARK: - 多源升级：默认「全部来源」四源并发聚合、单源容错与样式已安装识别

    /// 验证默认 `.all` 并发拉取 4 源并交错融合、2 源 500 失败时另 2 源无报错正常展示、4 源全败回退内置精选，
    /// 以及 `greasyfork-css:<id>` 与 `userstylesworld:<id>` 的已安装识别。
    func testMultiSourceAllAggregationPartialFaultToleranceAndStyleInstalledRecognition() async throws {
        AboutAndUpdateController.prereleaseOverrideForTesting = true
        let root = try makeTempRoot("BetaMultiSourceAllTests")
        let workspace = SafarierWorkspace(root: root)
        let model = makeModel(workspace: workspace)
        model.betaDownloadSessionConfiguration = BetaStubURLProtocol.makeConfiguration()

        XCTAssertEqual(model.selectedBetaUserscriptSource, .all)
        XCTAssertEqual(model.betaUserscriptLoadedSource, .all)

        let scriptCatJSON = """
        {
          "data": {
            "list": [
              {
                "id": 7701,
                "name": "ScriptCat Helper",
                "description": "脚本猫社区工具",
                "username": "CatDev",
                "total_install": 12000,
                "today_install": 90,
                "score": 480,
                "score_num": 10,
                "script": { "version": "1.1.0", "meta_json": { "match": ["https://bilibili.com/*"] } }
              }
            ]
          }
        }
        """
        let greasyForkJSJSON = """
        [
          {
            "id": 492001,
            "name": "Greasy JS Enhance",
            "version": "2.0.0",
            "description": "Greasy Fork 脚本增强",
            "code_url": "https://update.greasyfork.org/scripts/492001/Greasy%20JS%20Enhance.user.js",
            "url": "https://greasyfork.org/zh-CN/scripts/492001-greasy-js-enhance",
            "users": [{ "name": "GFDev" }],
            "total_installs": 98000,
            "daily_installs": 420,
            "good_ratings": 80,
            "ok_ratings": 2,
            "bad_ratings": 0,
            "applies_to": ["bilibili.com"]
          }
        ]
        """
        let greasyForkCSSJSON = """
        [
          {
            "id": 552001,
            "name": "Greasy Dark Theme",
            "version": "1.5.0",
            "description": "Greasy Fork 暗色样式",
            "code_url": "https://update.greasyfork.org/scripts/552001/Greasy%20Dark%20Theme.user.css",
            "url": "https://greasyfork.org/zh-CN/scripts/552001-greasy-dark-theme",
            "users": [{ "name": "CSSDev" }],
            "total_installs": 31000,
            "daily_installs": 130,
            "good_ratings": 40,
            "ok_ratings": 1,
            "bad_ratings": 0,
            "applies_to": ["bilibili.com"]
          }
        ]
        """
        let userStylesWorldHTML = """
        <html><body>
          <div class="card">
            <a class="name" href="/style/8899/bili-amoled-black">Bili AMOLED Black</a>
            <a href="/user/stylecraft">StyleCraft</a>
            <span data-tooltip="12,345 total views"></span>
          </div>
        </body></html>
        """

        // 1. 全 4 源成功并发聚合 + 交错融合校验
        let capturedAllURLs = AtomicURLListBox()
        BetaStubURLProtocol.setHandler { req in
            guard let url = req.url, let host = url.host?.lowercased() else {
                return .error(URLError(.badURL))
            }
            capturedAllURLs.append(url)
            if host == "scriptcat.org" {
                return .data(statusCode: 200, headers: ["Content-Type": "application/json"], chunks: [Data(scriptCatJSON.utf8)])
            }
            if host == "api.greasyfork.org" {
                let query = url.query ?? ""
                if query.contains("language=css") {
                    return .data(statusCode: 200, headers: ["Content-Type": "application/json"], chunks: [Data(greasyForkCSSJSON.utf8)])
                }
                return .data(statusCode: 200, headers: ["Content-Type": "application/json"], chunks: [Data(greasyForkJSJSON.utf8)])
            }
            if host == "userstyles.world" {
                return .data(statusCode: 200, headers: ["Content-Type": "text/html; charset=utf-8"], chunks: [Data(userStylesWorldHTML.utf8)])
            }
            return .error(URLError(.unsupportedURL))
        }

        model.fetchBetaUserscripts(query: "bilibili.com", sort: .todayDownload)
        try await waitUntil { !model.isLoadingBetaUserscripts && model.betaUserscriptItems.count == 4 }

        XCTAssertEqual(model.betaUserscriptLoadedSource, .all)
        XCTAssertNil(model.betaUserscriptError)
        let urls = capturedAllURLs.snapshot()
        XCTAssertEqual(urls.count, 4, "默认「全部来源」应并发发出 4 路请求")
        XCTAssertTrue(urls.contains { $0.host?.lowercased() == "scriptcat.org" })
        XCTAssertTrue(urls.contains { $0.host?.lowercased() == "api.greasyfork.org" && !($0.query ?? "").contains("language=css") && ($0.query ?? "").contains("site=bilibili.com") })
        XCTAssertTrue(urls.contains { $0.host?.lowercased() == "api.greasyfork.org" && ($0.query ?? "").contains("language=css") && ($0.query ?? "").contains("site=bilibili.com") })
        XCTAssertTrue(urls.contains { $0.host?.lowercased() == "userstyles.world" && ($0.query ?? "").contains("search=bilibili.com") })
        // 校验按轮询交错序融合：Greasy Fork JS -> ScriptCat -> Greasy Fork CSS -> UserStyles.world
        XCTAssertEqual(
            model.betaUserscriptItems.map(\.id),
            ["greasyfork:492001", "scriptcat:7701", "greasyfork-css:552001", "userstylesworld:8899"]
        )

        // 2. 部分源容错：2 路返回 HTTP 500，另 2 路成功 → 成功源正常展示且不弹报错条（betaUserscriptError == nil）
        BetaStubURLProtocol.setHandler { req in
            guard let url = req.url, let host = url.host?.lowercased() else {
                return .error(URLError(.badURL))
            }
            if host == "scriptcat.org" {
                return .data(statusCode: 500, headers: [:], chunks: [Data("server error".utf8)])
            }
            if host == "api.greasyfork.org" {
                if (url.query ?? "").contains("language=css") {
                    return .data(statusCode: 500, headers: [:], chunks: [Data("server error".utf8)])
                }
                return .data(statusCode: 200, headers: ["Content-Type": "application/json"], chunks: [Data(greasyForkJSJSON.utf8)])
            }
            if host == "userstyles.world" {
                return .data(statusCode: 200, headers: ["Content-Type": "text/html; charset=utf-8"], chunks: [Data(userStylesWorldHTML.utf8)])
            }
            return .error(URLError(.unsupportedURL))
        }

        model.fetchBetaUserscripts(query: "bilibili.com", sort: .todayDownload, source: .all)
        try await waitUntil { !model.isLoadingBetaUserscripts && model.betaUserscriptItems.count == 2 }
        XCTAssertNil(model.betaUserscriptError, "部分源成功时不得展示全局报错条干扰正常使用")
        XCTAssertEqual(model.betaUserscriptItems.map(\.id), ["greasyfork:492001", "userstylesworld:8899"])

        // 3. 4 路全部失败：保留可读错误并回退内置精选脚本
        model.betaUserscriptItems = []
        BetaStubURLProtocol.setHandler { _ in .data(statusCode: 500, headers: [:], chunks: [Data("down".utf8)]) }
        model.fetchBetaUserscripts(query: "", sort: .todayDownload, source: .all)
        try await waitUntil { !model.isLoadingBetaUserscripts && model.betaUserscriptError != nil }
        XCTAssertFalse(model.betaUserscriptItems.isEmpty, "四源全败时应回退内置精选脚本")

        // 4. 验证 greasyfork-css:<id> 与 userstylesworld:<id> 按远程链接识别已安装
        let gfCSSFile = root.appendingPathComponent("gf-css-alias.user.css")
        let gfCSSContent = """
        /* ==UserStyle==
        @name         Custom GF CSS Alias
        @namespace    https://example.com/gfcss
        @version      1.5.0
        @match        https://example.com/*
        @downloadURL  https://update.greasyfork.org/scripts/552001/Greasy%20Dark%20Theme.user.css
        ==/UserStyle== */
        body { color: #fff; }
        """
        try Data(gfCSSContent.utf8).write(to: gfCSSFile)
        let okGF = await model.installBetaUserscript(fromLocalFile: gfCSSFile)
        XCTAssertTrue(okGF)

        let uswCSSFile = root.appendingPathComponent("usw-css-alias.user.css")
        let uswCSSContent = """
        /* ==UserStyle==
        @name         Custom USW Alias
        @namespace    https://example.com/uswcss
        @version      1.0.0
        @match        https://example.com/*
        @downloadURL  https://userstyles.world/api/style/8899.user.css
        ==/UserStyle== */
        body { background: #000; }
        """
        try Data(uswCSSContent.utf8).write(to: uswCSSFile)
        let okUSW = await model.installBetaUserscript(fromLocalFile: uswCSSFile)
        XCTAssertTrue(okUSW)

        try await waitUntil { model.userscriptsList.count == 2 }
        let gfCSSItem = BetaUserscriptMarketItem(
            id: "greasyfork-css:552001",
            name: "Greasy Dark Theme",
            version: "1.5.0",
            author: "CSSDev",
            sourceLabel: "Greasy Fork 样式",
            scene: .reading,
            descriptionText: "暗色样式",
            iconSymbol: "CSS",
            iconTintHex: "#7C3AED",
            scriptCodeURL: "https://update.greasyfork.org/scripts/552001/other-slug.user.css"
        )
        let uswItem = BetaUserscriptMarketItem(
            id: "userstylesworld:8899",
            name: "Bili AMOLED Black",
            version: "latest",
            author: "StyleCraft",
            sourceLabel: "UserStyles.world",
            scene: .video,
            descriptionText: "样式",
            iconSymbol: "CSS",
            iconTintHex: "#4F46E5",
            scriptCodeURL: "https://userstyles.world/api/style/8899.user.css"
        )
        XCTAssertTrue(model.isBetaUserscriptInstalled(gfCSSItem), "应能通过 greasyfork-css:<id> 识别已安装样式")
        XCTAssertTrue(model.isBetaUserscriptInstalled(uswItem), "应能通过 userstylesworld:<id> 识别已安装样式")
    }

    // MARK: - Userscripts 宿主三态智能分流（态 C 未安装 / 态 B 已装未导入 / 态 A 已导入就绪）

    /// 验证本机仅存在 Userscripts.app 但尚未导入 Safarier 时绝不假就绪，验证 App Store 链接安全合法，
    /// 以及一键导入启用后立即切入就绪态并全局生效。
    func testUserscriptsHostThreeStateGuidanceAndOneClickImport() async throws {
        AboutAndUpdateController.prereleaseOverrideForTesting = true
        let root = try makeTempRoot("BetaUserscriptsThreeStateTests")
        let workspace = SafarierWorkspace(root: root)
        let model = makeModel(workspace: workspace)

        // 校验官方 Mac App Store 链接合法且通过 HTTPS 安全门控
        let storeURL = try XCTUnwrap(URL(string: ManagerModel.userscriptsAppStoreURLString))
        XCTAssertEqual(storeURL.scheme?.lowercased(), "https")
        XCTAssertEqual(storeURL.host?.lowercased(), "apps.apple.com")
        XCTAssertTrue(BetaMarketURLResolver.isSafeHTTPSURL(storeURL))

        // 态 C：本机未检测到 Userscripts.app 且扩展库为空
        XCTAssertFalse(model.isBetaUserscriptsHostInstalled)
        XCTAssertNil(model.detectedNativeUserscriptsAppURL)

        // 构造临时合法 Userscripts 扩展目录模拟探测到的本机应用包
        let mockUserscriptsDir = root.appendingPathComponent("UserscriptsHost", isDirectory: true)
        try FileManager.default.createDirectory(at: mockUserscriptsDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Userscripts","version":"4.8.6","action":{"default_popup":"popup.html"}}"#.utf8)
            .write(to: mockUserscriptsDir.appendingPathComponent("manifest.json"))

        // 态 B：检测到本机 Userscripts，但尚未导入 Safarier 扩展库 → 必须返回 false（杜绝假就绪）
        model.userscriptsDirectoryStatus = UserscriptsDirectoryStatus(
            directoryURL: root.appendingPathComponent("userscripts", isDirectory: true),
            scriptCount: 0,
            isCustomDirectory: false,
            detectedRestrictedNativeContainer: false,
            suggestedNativeContainerURL: nil,
            nativeAppURL: mockUserscriptsDir
        )
        XCTAssertNotNil(model.detectedNativeUserscriptsAppURL)
        XCTAssertFalse(model.isBetaUserscriptsHostInstalled, "仅本机存在 Userscripts.app 但未导入 Safarier 扩展库时不得误判为已就绪")

        // 一键导入启用 → 态 A：自动导入扩展库、设为全局启用并刷新就绪态
        model.importDetectedNativeUserscriptsHost()
        try await waitUntil { !model.isImportingExtension && model.isBetaUserscriptsHostInstalled }
        XCTAssertTrue(model.isBetaUserscriptsHostInstalled)
        let hostRecord = try XCTUnwrap(model.userscriptsExtensionRecord)
        XCTAssertTrue(hostRecord.isEnabledGlobally, "一键导入 Userscripts 宿主后应默认设为全局启用")
        XCTAssertNotNil(model.extensionBanner)
    }
}
