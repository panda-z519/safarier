import Foundation
import XCTest
@testable import SafarierCore

final class ExtensionConsentTests: XCTestCase {
    private func makeTempDirectory(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeExtension(
        at directory: URL,
        name: String,
        version: String,
        permissions: [String] = [],
        hostPermissions: [String] = [],
        contentScriptMatches: [String] = [],
        optionalPermissions: [String] = []
    ) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var manifest: [String: Any] = [
            "manifest_version": 3,
            "name": name,
            "version": version,
        ]
        if !permissions.isEmpty { manifest["permissions"] = permissions }
        if !hostPermissions.isEmpty { manifest["host_permissions"] = hostPermissions }
        if !optionalPermissions.isEmpty { manifest["optional_permissions"] = optionalPermissions }
        if !contentScriptMatches.isEmpty {
            manifest["content_scripts"] = [["matches": contentScriptMatches, "js": ["content.js"]]]
            try Data("void 0;".utf8).write(to: directory.appendingPathComponent("content.js"))
        }
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted])
        try data.write(to: directory.appendingPathComponent("manifest.json"))
    }

    func testFingerprintIsOrderIndependentAndIgnoresOptionalPermissions() {
        let a = ExtensionPermissionSummary(
            permissions: ["tabs", "storage", "tabs"],
            hosts: ["https://b.example/*", "https://a.example/*"],
            optional: ["cookies"]
        )
        let b = ExtensionPermissionSummary(
            permissions: ["storage", "tabs"],
            hosts: ["https://a.example/*", "https://b.example/*"],
            optional: []
        )
        XCTAssertEqual(a.fingerprint, b.fingerprint)
        XCTAssertTrue(a.expansion(relativeTo: b.fingerprint).isEmpty)
        XCTAssertFalse(a.coversAllSites)

        let allSites = ExtensionPermissionSummary(permissions: ["storage"], hosts: ["<all_urls>"])
        XCTAssertTrue(allSites.coversAllSites)
    }

    func testLegacyEnabledExtensionsInheritWithoutPromptAndSupportBaselineBackfill() throws {
        let root = try makeTempDirectory("consent-legacy")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        let extDir = root.appendingPathComponent("userscripts", isDirectory: true)
        try writeExtension(
            at: extDir,
            name: "Userscripts",
            version: "4.8.6",
            permissions: ["nativeMessaging", "storage"],
            hostPermissions: ["<all_urls>"]
        )
        let record = try workspace.importOrUpgradeExtension(from: extDir, logicalID: "com.userscripts.macos").record
        let profile = Profile(name: "LegacyProfile", mode: .persistent)

        // 模拟存量老版本已全局启用（或已单环境启用），但无任何 consent 字段
        try workspace.setGlobalExtension(record.id, enabled: true)
        let legacyGlobal = try XCTUnwrap(workspace.extensionRecords().first { $0.id == record.id })
        XCTAssertNil(legacyGlobal.globalConsentFingerprint)
        XCTAssertTrue(legacyGlobal.profileConsents.isEmpty)

        let globalEval = try workspace.evaluateExtensionConsent(for: legacyGlobal, scope: .global)
        XCTAssertEqual(globalEval.status, .legacyInherited)
        XCTAssertFalse(globalEval.requiresConfirmation)

        let profileEval = try workspace.evaluateExtensionConsent(for: legacyGlobal, profile: profile)
        XCTAssertEqual(profileEval.status, .legacyInherited)
        XCTAssertFalse(profileEval.requiresConfirmation)
        XCTAssertTrue(try workspace.pendingConsentEvaluations(for: profile).isEmpty)

        // 补记基线指纹后升级为 .consented，重复调用为幂等 no-op
        XCTAssertTrue(try workspace.recordLegacyBaselineConsentIfNeeded(for: record.id, scope: .global))
        XCTAssertFalse(try workspace.recordLegacyBaselineConsentIfNeeded(for: record.id, scope: .global))

        let backfilled = try XCTUnwrap(workspace.extensionRecords().first { $0.id == record.id })
        XCTAssertNotNil(backfilled.globalConsentFingerprint)
        XCTAssertEqual(try workspace.evaluateExtensionConsent(for: backfilled, profile: profile).status, .consented)
    }

    func testInitialEnableRequiresConfirmationAndGlobalConsentCoversInheritedProfiles() throws {
        let root = try makeTempDirectory("consent-global-cover")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        let extDir = root.appendingPathComponent("ext", isDirectory: true)
        try writeExtension(
            at: extDir,
            name: "Reader Helper",
            version: "1.0.0",
            permissions: ["storage", "tabs"],
            contentScriptMatches: ["https://docs.example.com/*"]
        )
        let installed = try workspace.importOrUpgradeExtension(from: extDir, logicalID: "com.test.reader").record
        let profileA = Profile(name: "ProfileA", mode: .persistent)
        let profileB = Profile(name: "ProfileB", mode: .persistent)
        let cleanProfile = Profile(name: "Clean", mode: .persistent, ignoreGlobalExtensions: true)

        // 新安装未启用：全局与单环境均需首次确认
        let initGlobal = try workspace.evaluateExtensionConsent(for: installed, scope: .global)
        XCTAssertEqual(initGlobal.status, .needsConfirmation(reason: .initialEnable))
        XCTAssertTrue(initGlobal.requiresConfirmation)
        XCTAssertEqual(Set(initGlobal.addedSummary.permissions), ["storage", "tabs"])
        XCTAssertEqual(initGlobal.addedSummary.hosts, ["https://docs.example.com/*"])

        let initProfileA = try workspace.evaluateExtensionConsent(for: installed, profile: profileA)
        XCTAssertEqual(initProfileA.status, .needsConfirmation(reason: .initialEnable))

        // 全局启用并确认一次：所有继承全局的环境均自动覆盖放行，无需逐环境重复弹窗
        try workspace.setGlobalExtension(installed.id, enabled: true, consentedTo: initGlobal.currentSummary)
        let afterGlobal = try XCTUnwrap(workspace.extensionRecords().first { $0.id == installed.id })

        XCTAssertEqual(try workspace.evaluateExtensionConsent(for: afterGlobal, scope: .global).status, .consented)
        XCTAssertEqual(try workspace.evaluateExtensionConsent(for: afterGlobal, profile: profileA).status, .consented)
        XCTAssertEqual(try workspace.evaluateExtensionConsent(for: afterGlobal, profile: profileB).status, .consented)
        // 开启 ignoreGlobalExtensions 的环境不继承全局启用，若准备单独启用仍需确认
        XCTAssertEqual(
            try workspace.evaluateExtensionConsent(for: afterGlobal, profile: cleanProfile).status,
            .needsConfirmation(reason: .initialEnable)
        )

        // 关闭全局后重新启用应重新需要首次确认
        try workspace.setGlobalExtension(installed.id, enabled: false)
        let afterDisableGlobal = try XCTUnwrap(workspace.extensionRecords().first { $0.id == installed.id })
        XCTAssertNil(afterDisableGlobal.globalConsentFingerprint)
        XCTAssertEqual(
            try workspace.evaluateExtensionConsent(for: afterDisableGlobal, scope: .global).status,
            .needsConfirmation(reason: .initialEnable)
        )
    }

    func testPermissionExpansionRequiresReconfirmationWhileReductionOrUnchangedPasses() throws {
        let root = try makeTempDirectory("consent-upgrade-diff")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        let v1Dir = root.appendingPathComponent("v1", isDirectory: true)
        let v2ReducedDir = root.appendingPathComponent("v2-reduced", isDirectory: true)
        let v3UnchangedDir = root.appendingPathComponent("v3-unchanged", isDirectory: true)
        let v4ExpandedDir = root.appendingPathComponent("v4-expanded", isDirectory: true)

        try writeExtension(
            at: v1Dir,
            name: "Evolving Ext",
            version: "1.0.0",
            permissions: ["storage", "tabs"],
            hostPermissions: ["https://a.example.com/*", "https://b.example.com/*"]
        )
        try writeExtension(
            at: v2ReducedDir,
            name: "Evolving Ext",
            version: "2.0.0",
            permissions: ["storage"],
            hostPermissions: ["https://a.example.com/*"]
        )
        try writeExtension(
            at: v3UnchangedDir,
            name: "Evolving Ext",
            version: "3.0.0",
            permissions: ["storage", "tabs"],
            hostPermissions: ["https://b.example.com/*", "https://a.example.com/*"]
        )
        try writeExtension(
            at: v4ExpandedDir,
            name: "Evolving Ext",
            version: "4.0.0",
            permissions: ["storage", "tabs", "cookies"],
            hostPermissions: ["https://a.example.com/*", "https://c.example.com/*"]
        )

        let profile = Profile(name: "UpgradeProfile", mode: .persistent)
        let v1 = try workspace.importOrUpgradeExtension(from: v1Dir, logicalID: "com.test.evolving").record
        let v1Summary = try workspace.extensionPermissions(for: v1)
        try workspace.enableExtension(v1.id, for: profile.id, consentedTo: v1Summary)

        // 1. 升级到 v2（权限缩减）：免重复确认
        let v2 = try workspace.importOrUpgradeExtension(from: v2ReducedDir, logicalID: "com.test.evolving").record
        let evalV2 = try workspace.evaluateExtensionConsent(for: v2, profile: profile)
        XCTAssertEqual(evalV2.status, .consented)
        XCTAssertFalse(evalV2.requiresConfirmation)
        XCTAssertTrue(evalV2.addedSummary.isEmpty)

        // 2. 升级到 v3（权限与 v1 完全等价、仅顺序不同）：免重复确认
        let v3 = try workspace.importOrUpgradeExtension(from: v3UnchangedDir, logicalID: "com.test.evolving").record
        let evalV3 = try workspace.evaluateExtensionConsent(for: v3, profile: profile)
        XCTAssertEqual(evalV3.status, .consented)
        XCTAssertFalse(evalV3.requiresConfirmation)

        // 3. 升级到 v4（新增 cookies 与 https://c.example.com/*）：必须重新确认，且精准报告新增权限
        let v4 = try workspace.importOrUpgradeExtension(from: v4ExpandedDir, logicalID: "com.test.evolving").record
        let evalV4 = try workspace.evaluateExtensionConsent(for: v4, profile: profile)
        XCTAssertEqual(evalV4.status, .needsConfirmation(reason: .permissionsExpanded))
        XCTAssertTrue(evalV4.requiresConfirmation)
        XCTAssertEqual(evalV4.addedSummary.permissions, ["cookies"])
        XCTAssertEqual(evalV4.addedSummary.hosts, ["https://c.example.com/*"])

        let pendingList = try workspace.pendingConsentEvaluations(for: profile)
        XCTAssertEqual(pendingList.map(\.recordID), [v4.id])

        // 4. 用户重新确认 v4 权限后恢复 .consented
        try workspace.recordProfileExtensionConsent(v4.id, for: profile.id, summary: evalV4.currentSummary)
        let updatedV4 = try XCTUnwrap(workspace.extensionRecords().first { $0.id == v4.id })
        XCTAssertEqual(try workspace.evaluateExtensionConsent(for: updatedV4, profile: profile).status, .consented)
        XCTAssertTrue(try workspace.pendingConsentEvaluations(for: profile).isEmpty)
    }

    func testCloneAndRemoveProfileSynchronizeProfileConsents() throws {
        let root = try makeTempDirectory("consent-clone-cleanup")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        let extDir = root.appendingPathComponent("ext", isDirectory: true)
        try writeExtension(at: extDir, name: "Clone Ext", version: "1.0.0", permissions: ["storage"])
        let record = try workspace.importOrUpgradeExtension(from: extDir).record
        let summary = try workspace.extensionPermissions(for: record)

        let sourceID = UUID()
        let targetID = UUID()
        try workspace.enableExtension(record.id, for: sourceID, consentedTo: summary)
        try workspace.cloneExtensionScopes(from: sourceID, to: targetID)

        let cloned = try XCTUnwrap(workspace.extensionRecords().first { $0.id == record.id })
        XCTAssertEqual(cloned.profileConsents[targetID.uuidString], summary.fingerprint)

        workspace.removeRunnerArtifacts(for: targetID)
        let cleaned = try XCTUnwrap(workspace.extensionRecords().first { $0.id == record.id })
        XCTAssertNil(cleaned.profileConsents[targetID.uuidString])
        XCTAssertEqual(cleaned.profileConsents[sourceID.uuidString], summary.fingerprint)
    }

    func testDisplayLinesExplainEphemeralDNRRestriction() {
        let summary = ExtensionPermissionSummary(
            permissions: ["storage", "declarativeNetRequest"],
            hosts: ["https://example.com/*"]
        )
        let persistentLines = summary.displayLines(ephemeral: false)
        XCTAssertTrue(persistentLines.contains { $0.contains("declarativeNetRequest") })
        XCTAssertFalse(persistentLines.contains { $0.contains("临时无痕环境") })

        let ephemeralLines = summary.displayLines(ephemeral: true)
        XCTAssertTrue(ephemeralLines.contains { $0.contains("临时无痕环境") })
        XCTAssertTrue(ephemeralLines.contains { $0.contains("storage") })
    }

    func testLegacyEnabledExtensionUpgradeBackfillsBaselineAndBlocksExpansion() throws {
        let root = try makeTempDirectory("consent-legacy-upgrade")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        let v1Dir = root.appendingPathComponent("v1", isDirectory: true)
        let v2ReducedDir = root.appendingPathComponent("v2-reduced", isDirectory: true)
        let v3ExpandedDir = root.appendingPathComponent("v3-expanded", isDirectory: true)
        let v4FurtherExpandedDir = root.appendingPathComponent("v4-further", isDirectory: true)

        try writeExtension(
            at: v1Dir,
            name: "Legacy Ext",
            version: "1.0.0",
            permissions: ["storage", "tabs"],
            hostPermissions: ["https://a.example.com/*"]
        )
        try writeExtension(
            at: v2ReducedDir,
            name: "Legacy Ext",
            version: "2.0.0",
            permissions: ["storage"],
            hostPermissions: ["https://a.example.com/*"]
        )
        try writeExtension(
            at: v3ExpandedDir,
            name: "Legacy Ext",
            version: "3.0.0",
            permissions: ["storage", "tabs", "cookies"],
            hostPermissions: ["https://a.example.com/*", "https://evil.example.net/*"]
        )
        try writeExtension(
            at: v4FurtherExpandedDir,
            name: "Legacy Ext",
            version: "4.0.0",
            permissions: ["storage", "tabs", "cookies", "history"],
            hostPermissions: ["https://a.example.com/*", "https://evil.example.net/*"]
        )

        let globalProfile = Profile(name: "Inherited", mode: .persistent)
        let singleProfile = Profile(name: "Single", mode: .persistent)

        // 1. 存量全局已启且无指纹 -> 先升级到权限缩减版：自动补记 v1 基线指纹且平稳放行 (.consented)
        let v1Global = try workspace.importOrUpgradeExtension(from: v1Dir, logicalID: "com.legacy.global").record
        let v1BaselineFP = try workspace.extensionPermissions(for: v1Global).fingerprint
        try workspace.setGlobalExtension(v1Global.id, enabled: true)
        let beforeGlobalUpgrade = try XCTUnwrap(workspace.extensionRecords().first { $0.id == v1Global.id })
        XCTAssertNil(beforeGlobalUpgrade.globalConsentFingerprint)

        let v2Global = try workspace.importOrUpgradeExtension(from: v2ReducedDir, logicalID: "com.legacy.global").record
        XCTAssertEqual(v2Global.globalConsentFingerprint, v1BaselineFP, "升级前必须为存量已全局启用记录补记旧 revision 基线指纹")
        XCTAssertEqual(try workspace.evaluateExtensionConsent(for: v2Global, scope: .global).status, .consented)
        XCTAssertEqual(try workspace.evaluateExtensionConsent(for: v2Global, profile: globalProfile).status, .consented)

        // 2. 继续升级到权限扩张版 v3：必须触发 .permissionsExpanded，绝不逃逸为 .legacyInherited
        let v3Global = try workspace.importOrUpgradeExtension(from: v3ExpandedDir, logicalID: "com.legacy.global").record
        XCTAssertEqual(v3Global.globalConsentFingerprint, v1BaselineFP, "已有基线指纹不得被未确认版本覆盖")
        let v3GlobalEval = try workspace.evaluateExtensionConsent(for: v3Global, scope: .global)
        XCTAssertEqual(v3GlobalEval.status, .needsConfirmation(reason: .permissionsExpanded))
        XCTAssertEqual(v3GlobalEval.addedSummary.permissions, ["cookies"])
        XCTAssertEqual(v3GlobalEval.addedSummary.hosts, ["https://evil.example.net/*"])

        let v3InheritedEval = try workspace.evaluateExtensionConsent(for: v3Global, profile: globalProfile)
        XCTAssertEqual(v3InheritedEval.status, .needsConfirmation(reason: .permissionsExpanded))

        // 3. 存量单环境已启且无 profileConsents -> 直接升级扩张权限 v3，再连续升级 v4：均必拦截且保留 v1 基线
        let v1Single = try workspace.importOrUpgradeExtension(from: v1Dir, logicalID: "com.legacy.single").record
        try workspace.enableExtension(v1Single.id, for: singleProfile.id)
        let beforeSingleUpgrade = try XCTUnwrap(workspace.extensionRecords().first { $0.id == v1Single.id })
        XCTAssertNil(beforeSingleUpgrade.profileConsents[singleProfile.id.uuidString])

        let v3Single = try workspace.importOrUpgradeExtension(from: v3ExpandedDir, logicalID: "com.legacy.single").record
        XCTAssertEqual(v3Single.profileConsents[singleProfile.id.uuidString], v1BaselineFP)
        let v3SingleEval = try workspace.evaluateExtensionConsent(for: v3Single, profile: singleProfile)
        XCTAssertEqual(v3SingleEval.status, .needsConfirmation(reason: .permissionsExpanded))
        XCTAssertEqual(v3SingleEval.addedSummary.permissions, ["cookies"])

        let v4Single = try workspace.importOrUpgradeExtension(from: v4FurtherExpandedDir, logicalID: "com.legacy.single").record
        XCTAssertEqual(v4Single.profileConsents[singleProfile.id.uuidString], v1BaselineFP)
        let v4SingleEval = try workspace.evaluateExtensionConsent(for: v4Single, profile: singleProfile)
        XCTAssertEqual(v4SingleEval.status, .needsConfirmation(reason: .permissionsExpanded))
        XCTAssertEqual(Set(v4SingleEval.addedSummary.permissions), ["cookies", "history"])
    }

    func testGlobalAndProfileConsentUnionAvoidsRedundantPromptAndReportsOnlyNewPermissions() {
        let profileID = UUID()
        let globalSummary = ExtensionPermissionSummary(
            permissions: ["storage", "cookies"],
            hosts: ["https://b.example.com/*"]
        )
        let profileSummary = ExtensionPermissionSummary(
            permissions: ["storage", "tabs"],
            hosts: ["https://a.example.com/*"]
        )
        let record = SafarierExtensionRecord(
            name: "Union Ext",
            version: "2.0.0",
            manifestVersion: 3,
            isEnabledGlobally: true,
            globalConsentFingerprint: globalSummary.fingerprint,
            profileConsents: [profileID.uuidString: profileSummary.fingerprint]
        )

        // 当前权限恰好是全局已授与单环境已授的并集：应直接放行，绝不重复提示
        let unionSummary = ExtensionPermissionSummary(
            permissions: ["storage", "cookies", "tabs"],
            hosts: ["https://a.example.com/*", "https://b.example.com/*"]
        )
        let unionEval = SafarierWorkspace.evaluateExtensionConsent(
            for: record,
            currentSummary: unionSummary,
            scope: .profile(profileID, ignoreGlobal: false)
        )
        XCTAssertEqual(unionEval.status, .consented)
        XCTAssertTrue(unionEval.addedSummary.isEmpty)

        // 若再额外申请真正未授权权限：仅报告超出并集的新增部分
        let expandedSummary = ExtensionPermissionSummary(
            permissions: ["storage", "cookies", "tabs", "history"],
            hosts: ["https://a.example.com/*", "https://b.example.com/*", "https://c.example.com/*"]
        )
        let expandedEval = SafarierWorkspace.evaluateExtensionConsent(
            for: record,
            currentSummary: expandedSummary,
            scope: .profile(profileID, ignoreGlobal: false)
        )
        XCTAssertEqual(expandedEval.status, .needsConfirmation(reason: .permissionsExpanded))
        XCTAssertEqual(expandedEval.addedSummary.permissions, ["history"])
        XCTAssertEqual(expandedEval.addedSummary.hosts, ["https://c.example.com/*"])
    }
}
