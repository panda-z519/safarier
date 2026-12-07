import XCTest
@testable import SafarierCore

final class LocalExtensionDiscoveryTests: XCTestCase {
    func testSafariDiscoveryCombinesPluginkitAndAppScanDeduplicatesAndDetectsNativeMessaging() throws {
        let root = try makeTempDirectory("local-discovery-safari")
        defer { try? FileManager.default.removeItem(at: root) }

        let fakeHome = root.appendingPathComponent("Home", isDirectory: true)
        let userApps = fakeHome.appendingPathComponent("Applications", isDirectory: true)
        let systemApps = root.appendingPathComponent("SystemApplications", isDirectory: true)
        let externalApps = root.appendingPathComponent("External Apps", isDirectory: true)

        // 1. 含 permissions.nativeMessaging 的 Safari 扩展（同时由目录扫描与 pluginkit 报告，用于验证去重）
        let userscriptsAppex = try createSafariAppex(
            in: systemApps,
            appName: "Userscripts.app",
            appexName: "Userscripts-Extension.appex",
            manifest: #"""
            {
              "manifest_version": 3,
              "name": "Userscripts",
              "version": "4.8.6",
              "description": "Manage userscripts locally.",
              "permissions": ["tabs", "nativeMessaging"],
              "icons": {
                "32": "icons/icon32.png",
                "64": "icons/icon64.png"
              }
            }
            """#,
            files: [
                "icons/icon32.png": Data([0x89, 0x50, 0x4E, 0x47]),
                "icons/icon64.png": Data([0x89, 0x50, 0x4E, 0x47]),
            ]
        )

        // 2. 含 optional_permissions.nativeMessaging 的 Safari 扩展（位于 ~/Applications，验证 displayPath 脱敏）
        let optionalNativeAppex = try createSafariAppex(
            in: userApps,
            appName: "OptionalHost.app",
            appexName: "OptionalHost.appex",
            manifest: #"""
            {
              "manifest_version": 3,
              "name": "Alpha Native Helper",
              "version": "1.2.0",
              "optional_permissions": ["nativeMessaging"]
            }
            """#
        )

        // 3. 纯 Web 扩展（无 nativeMessaging）
        let pureWebAppex = try createSafariAppex(
            in: systemApps,
            appName: "PureWeb.app",
            appexName: "PureWeb.appex",
            manifest: #"""
            {
              "manifest_version": 2,
              "name": "Pure Web Blocker",
              "version": "2.0.1",
              "permissions": ["storage", "tabs"]
            }
            """#
        )

        // 4. 普通非扩展 .app（无 manifest.json），应被安全忽略
        let nonExtPluginDir = systemApps
            .appendingPathComponent("Ordinary.app/Contents/PlugIns/Share.appex/Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: nonExtPluginDir, withIntermediateDirectories: true)

        // 5. 仅存在于 pluginkit 输出、不在扫描目录内且路径包含空格的 Safari 扩展
        let externalAppex = try createSafariAppex(
            in: externalApps,
            appName: "My External App.app",
            appexName: "My Web Ext.appex",
            manifest: #"""
            {
              "manifest_version": 3,
              "name": "Registered Via Pluginkit",
              "version": "3.1.0"
            }
            """#
        )

        let pluginkitOutput = """
             com.example.userscripts(4.8.6)\t11111111-1111-1111-1111-111111111111\t2026-11-20 02:44:54 +0000\t\(userscriptsAppex.path)
             com.example.external(3.1.0)\t22222222-2222-2222-2222-222222222222\t2026-11-21 02:44:54 +0000\t\(externalAppex.path)
             com.example.ghost(1.0.0)\t33333333-3333-3333-3333-333333333333\t2026-11-21 02:44:54 +0000\t/Applications/DoesNotExist.app/Contents/PlugIns/Ghost.appex
         (3 plug-ins)
        """

        let discovery = LocalExtensionDiscovery(
            applicationDirectories: [systemApps, userApps],
            homeDirectory: fakeHome,
            pluginkitOutputProvider: { pluginkitOutput }
        )

        let items = discovery.discoverAll()
        XCTAssertEqual(LocalExtensionSourceKind.allCases, [.safari], "本机发现来源应仅保留 Safari")
        XCTAssertEqual(items.count, 4, "pluginkit 与目录扫描重合的 Userscripts.appex 应去重，无效项应跳过")
        XCTAssertEqual(
            items.map(\.name),
            ["Alpha Native Helper", "Pure Web Blocker", "Registered Via Pluginkit", "Userscripts"]
        )

        let alpha = try XCTUnwrap(items.first(where: { $0.name == "Alpha Native Helper" }))
        XCTAssertEqual(alpha.source, .safari)
        XCTAssertEqual(alpha.sourceDetail, "Safari · OptionalHost.app")
        XCTAssertTrue(alpha.requiresNativeHost)
        XCTAssertEqual(alpha.resourceURL, optionalNativeAppex.standardizedFileURL)
        XCTAssertTrue(alpha.displayPath.hasPrefix("~/Applications/OptionalHost.app/"))

        let userscripts = try XCTUnwrap(items.first(where: { $0.name == "Userscripts" }))
        XCTAssertTrue(userscripts.hasBuiltInNativeHostSupport)
        XCTAssertEqual(userscripts.iconURL?.lastPathComponent, "icon64.png")

        let pure = try XCTUnwrap(items.first(where: { $0.name == "Pure Web Blocker" }))
        XCTAssertFalse(pure.requiresNativeHost)
        XCTAssertEqual(pure.manifestVersion, 2)
        XCTAssertEqual(pure.resourceURL, pureWebAppex.standardizedFileURL)
    }

    func testSafariLogicalIDDeduplicationKeepsHighestVersionAndMergesSources() throws {
        let root = try makeTempDirectory("local-discovery-dedupe")
        defer { try? FileManager.default.removeItem(at: root) }

        let dirA = root.appendingPathComponent("AppsA", isDirectory: true)
        let dirB = root.appendingPathComponent("AppsB", isDirectory: true)

        _ = try createSafariAppex(
            in: dirA,
            appName: "ReaderOld.app",
            appexName: "Reader.appex",
            bundleID: "com.example.reader.ext",
            manifest: #"{"manifest_version":3,"name":"Reader","version":"1.2.0"}"#
        )
        let newer = try createSafariAppex(
            in: dirB,
            appName: "ReaderNew.app",
            appexName: "Reader.appex",
            bundleID: "com.example.reader.ext",
            manifest: #"{"manifest_version":3,"name":"Reader","version":"2.0.1"}"#
        )

        let discovery = LocalExtensionDiscovery(
            applicationDirectories: [dirA, dirB],
            homeDirectory: root,
            pluginkitOutputProvider: { "" }
        )

        let items = discovery.discoverAll()
        XCTAssertEqual(items.count, 1)
        let primary = try XCTUnwrap(items.first)
        XCTAssertEqual(primary.version, "2.0.1")
        XCTAssertEqual(primary.resourceURL, newer.standardizedFileURL)
        XCTAssertEqual(primary.sourceDetail, "Safari · ReaderNew.app")
        XCTAssertEqual(primary.additionalSources, ["Safari · ReaderOld.app"])
    }

    func testMissingDirectoriesAndEmptySourcesReturnEmptyGracefully() throws {
        let root = try makeTempDirectory("local-discovery-empty")
        defer { try? FileManager.default.removeItem(at: root) }

        let discovery = LocalExtensionDiscovery(
            applicationDirectories: [root.appendingPathComponent("NoSuchApps")],
            homeDirectory: root,
            pluginkitOutputProvider: { nil }
        )

        XCTAssertTrue(discovery.discoverAll().isEmpty)
        XCTAssertTrue(discovery.discover(sources: []).isEmpty)
    }

    // MARK: - Helpers

    private func makeTempDirectory(_ prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    private func createSafariAppex(
        in appsDirectory: URL,
        appName: String,
        appexName: String,
        bundleID: String? = nil,
        manifest: String,
        files: [String: Data] = [:]
    ) throws -> URL {
        let appexURL = appsDirectory
            .appendingPathComponent(appName, isDirectory: true)
            .appendingPathComponent("Contents/PlugIns/\(appexName)", isDirectory: true)
        let resourcesURL = appexURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resourcesURL, withIntermediateDirectories: true)
        try Data(manifest.utf8).write(to: resourcesURL.appendingPathComponent("manifest.json"))
        if let bundleID {
            let infoPlist: [String: Any] = ["CFBundleIdentifier": bundleID]
            let data = try PropertyListSerialization.data(fromPropertyList: infoPlist, format: .xml, options: 0)
            try data.write(to: appexURL.appendingPathComponent("Contents/Info.plist"))
        }
        for (relativePath, content) in files {
            let fileURL = resourcesURL.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: fileURL)
        }
        return appexURL
    }
}
