import Foundation
import XCTest
@testable import Safarier
@testable import SafarierCore

@MainActor
final class BetaMarketplaceManagerTests: XCTestCase {
    /// S1 / S2 / S3 / S12：验证测试版首次启用告知、加载入现有库、引擎预检失败回滚及拔出后 4A 保留。
    func testBetaMarketplaceLifecycleLoadRollbackAndUnplugPreservation() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BetaMarketplaceManagerTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let model = ManagerModel(workspace: workspace)

        // S1：默认关闭，但分页入口始终常驻，且主工具栏快捷入口可一键直达外接市场分页
        XCTAssertTrue(ExtensionsWorkspaceTab.allCases.contains(.betaMarketplace))
        XCTAssertFalse(model.betaMarketplaceSettings.isEnabled)
        XCTAssertFalse(model.betaMarketplaceSettings.hasAcceptedBetaNotice)
        model.openBetaMarketplaceTab()
        XCTAssertEqual(model.selection, .extensions)
        XCTAssertEqual(model.extensionsWorkspaceTab, .betaMarketplace)

        // S2：首次请求开启先弹知情确认，确认后挂载并进入外接市场分页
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

        // S12：模拟第 4 层 Safari 引擎预检失败 → 不入库且卡片转为不满足置灰
        model.betaEnginePreflight = { _ in "Safari 引擎预检失败：模拟装载报错" }
        await model.loadBetaMarketItem(item)
        XCTAssertTrue(model.extensions.isEmpty)
        XCTAssertEqual(model.betaMarketplaceItems.first?.evaluation.verdict, .incompatible)

        // 恢复通过预检并加载 → 标准化进入现有扩展库（S3）
        model.betaMarketplaceItems[0] = item
        model.betaEnginePreflight = { _ in nil }
        await model.loadBetaMarketItem(item)
        XCTAssertEqual(model.extensions.count, 1)
        XCTAssertEqual(model.extensions[0].name, "Beta Loaded Ext")
        XCTAssertEqual(model.extensions[0].sourceKind, "beta-market:openSource")
        if case .installed(let rec) = model.betaMarketInstallState(for: item) {
            XCTAssertEqual(rec.id, model.extensions[0].id)
        } else {
            XCTFail("加载后外接市场状态应同步为 installed")
        }

        // S2 / 4A：拔出外接市场后分页退回「已安装」，已加载扩展仍保留继续运行
        model.setBetaMarketplaceEnabled(false)
        XCTAssertFalse(model.betaMarketplaceSettings.isEnabled)
        XCTAssertEqual(model.extensionsWorkspaceTab, .installed)
        XCTAssertEqual(model.extensions.count, 1)
    }

    /// 回归测试：取消体检时释放临时目录与残留状态；本地油猴脚本兼容 UTF-8 BOM 与 UTF-16 编码。
    func testCancelPackageCheckCleansStagingAndLocalUserscriptSupportsBOMAndUTF16() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BetaMarketplaceCleanupTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let model = ManagerModel(workspace: workspace)

        let stagingDir = root.appendingPathComponent("staging-tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let dummyPkg = stagingDir.appendingPathComponent("package.crx")
        try Data("dummy".utf8).write(to: dummyPkg)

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

        let bomScript = "\u{FEFF}// ==UserScript==\n// @name         BOM Helper\n// @namespace    https://safarier.test/bom\n// @version      1.0.0\n// @match        https://example.com/*\n// ==/UserScript==\nconsole.log('bom');\n"
        let bomURL = root.appendingPathComponent("bom.user.js")
        try Data(bomScript.utf8).write(to: bomURL)
        let bomOK = await model.installBetaUserscript(fromLocalFile: bomURL)
        XCTAssertTrue(bomOK)

        let utf16Script = "// ==UserScript==\n// @name         UTF16 Helper\n// @namespace    https://safarier.test/utf16\n// @version      1.0.0\n// @match        https://example.com/*\n// ==/UserScript==\nconsole.log('utf16');\n"
        let utf16URL = root.appendingPathComponent("utf16.user.js")
        try XCTUnwrap(utf16Script.data(using: .unicode)).write(to: utf16URL)
        let utf16OK = await model.installBetaUserscript(fromLocalFile: utf16URL)
        XCTAssertTrue(utf16OK)

        let installedNames = Set(try model.userscriptsHost.loadAllScripts().map(\.name))
        XCTAssertTrue(installedNames.contains("BOM Helper"))
        XCTAssertTrue(installedNames.contains("UTF16 Helper"))
    }
}
