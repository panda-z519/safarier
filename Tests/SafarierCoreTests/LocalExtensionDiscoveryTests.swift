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
            chromiumRoots: [],
            homeDirectory: fakeHome,
            pluginkitOutputProvider: { pluginkitOutput }
        )

        let items = discovery.discoverAll()
        XCTAssertEqual(items.count, 4, "pluginkit 与目录扫描重合的 Userscripts.appex 应去重，无效项应跳过")
        XCTAssertEqual(
            items.map(\.name),
            ["Alpha Native Helper", "Pure Web Blocker", "Registered Via Pluginkit", "Userscripts"],
            "同来源结果应按名称本地化不区分大小写稳定排序"
        )

        let alpha = try XCTUnwrap(items.first(where: { $0.name == "Alpha Native Helper" }))
        XCTAssertEqual(alpha.source, .safari)
        XCTAssertEqual(alpha.sourceDetail, "Safari (.appex)")
        XCTAssertTrue(alpha.requiresNativeHost)
        XCTAssertEqual(alpha.resourceURL, optionalNativeAppex.standardizedFileURL)
        XCTAssertTrue(alpha.displayPath.hasPrefix("~/Applications/OptionalHost.app/"), "家目录下路径应脱敏为 ~/...")

        let pure = try XCTUnwrap(items.first(where: { $0.name == "Pure Web Blocker" }))
        XCTAssertFalse(pure.requiresNativeHost)
        XCTAssertEqual(pure.manifestVersion, 2)
        XCTAssertEqual(pure.resourceURL, pureWebAppex.standardizedFileURL)

        let userscripts = try XCTUnwrap(items.first(where: { $0.name == "Userscripts" }))
        XCTAssertTrue(userscripts.requiresNativeHost)
        XCTAssertEqual(userscripts.description, "Manage userscripts locally.")
        XCTAssertEqual(userscripts.iconURL?.lastPathComponent, "icon64.png")

        // 验证发现到的 Safari .appex resourceURL 可直接传给 SafarierWorkspace.importExtension(from:)
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("workspace", isDirectory: true))
        let imported = try workspace.importExtension(from: userscripts.resourceURL)
        XCTAssertEqual(imported.name, "Userscripts")
        XCTAssertEqual(imported.version, "4.8.6")
    }

    func testChromiumMultiBrowserMultiProfileHighestVersionAndLocalization() throws {
        let root = try makeTempDirectory("local-discovery-chromium")
        defer { try? FileManager.default.removeItem(at: root) }

        let fakeHome = root.appendingPathComponent("Home", isDirectory: true)
        let chromeRoot = fakeHome.appendingPathComponent("Library/Application Support/Google/Chrome", isDirectory: true)
        let edgeRoot = fakeHome.appendingPathComponent("Library/Application Support/Microsoft Edge", isDirectory: true)
        let arcRoot = fakeHome.appendingPathComponent("Library/Application Support/Arc/User Data", isDirectory: true)
        let braveRoot = fakeHome.appendingPathComponent("Library/Application Support/BraveSoftware/Brave-Browser", isDirectory: true)

        // Chrome Default：同一扩展含 1.9.0_0 与 1.10.0_0 两个版本，必须仅选最高版本 1.10.0_0
        let chromeExtV19 = chromeRoot.appendingPathComponent("Default/Extensions/abcdefghijklmnopabcdefghijklmnop/1.9.0_0", isDirectory: true)
        let chromeExtV110 = chromeRoot.appendingPathComponent("Default/Extensions/abcdefghijklmnopabcdefghijklmnop/1.10.0_0", isDirectory: true)
        try writeManifest(
            to: chromeExtV19,
            content: #"{"manifest_version":3,"name":"Old Version Ext","version":"1.9.0"}"#
        )
        try writeManifest(
            to: chromeExtV110,
            content: #"{"manifest_version":3,"name":"Zeta Highlighter","version":"1.10.0","description":"Latest release"}"#
        )

        // Chrome Profile 1：带 UTF-8 BOM 的 __MSG_*__ 名称与简介本地化解析
        let chromeProfile1Ext = chromeRoot.appendingPathComponent("Profile 1/Extensions/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/2.4.1_0", isDirectory: true)
        let bom = Data([0xEF, 0xBB, 0xBF])
        try FileManager.default.createDirectory(at: chromeProfile1Ext.appendingPathComponent("_locales/zh_CN", isDirectory: true), withIntermediateDirectories: true)
        try (bom + Data(#"{"manifest_version":3,"name":"__MSG_extName__","description":"__MSG_extDesc__","version":"2.4.1","default_locale":"zh_CN"}"#.utf8))
            .write(to: chromeProfile1Ext.appendingPathComponent("manifest.json"))
        try (bom + Data(#"{"extName":{"message":"翻译助手"},"extDesc":{"message":"划词即时翻译网页内容"}}"#.utf8))
            .write(to: chromeProfile1Ext.appendingPathComponent("_locales/zh_CN/messages.json"))

        // Chrome Default 放置非扩展杂项：内置组件 ID、主题包、Chrome App、MV1 与空白版本，均应过滤
        try writeManifest(
            to: chromeRoot.appendingPathComponent("Default/Extensions/nmmhkkegccagdldgiimedpiccmgmieda/1.0.0_0", isDirectory: true),
            content: #"{"manifest_version":3,"name":"Chrome Web Store Payments","version":"1.0.0"}"#
        )
        try writeManifest(
            to: chromeRoot.appendingPathComponent("Default/Extensions/cccccccccccccccccccccccccccccccc/1.0.0_0", isDirectory: true),
            content: #"{"manifest_version":3,"name":"Dark Theme","version":"1.0.0","theme":{"colors":{}}}"#
        )
        try writeManifest(
            to: chromeRoot.appendingPathComponent("Default/Extensions/dddddddddddddddddddddddddddddddd/1.0.0_0", isDirectory: true),
            content: #"{"manifest_version":2,"name":"Legacy Chrome App","version":"1.0.0","app":{"launch":{"web_url":"https://example.com"}}}"#
        )
        try writeManifest(
            to: chromeRoot.appendingPathComponent("Default/Extensions/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee/1.0.0_0", isDirectory: true),
            content: #"{"manifest_version":1,"name":"MV1 Extension","version":"1.0.0"}"#
        )
        try writeManifest(
            to: chromeRoot.appendingPathComponent("Default/Extensions/ffffffffffffffffffffffffffffffff/1.0.0_0", isDirectory: true),
            content: #"{"manifest_version":3,"name":"   ","version":"1.0.0"}"#
        )
        try writeManifest(
            to: chromeRoot.appendingPathComponent("Default/Extensions/gggggggggggggggggggggggggggggggg/1.0.0_0", isDirectory: true),
            content: #"{"manifest_version":3,"name":"__MSG_unresolvedName__","version":"1.0.0"}"#
        )

        // Edge Default：放置 MV2 扩展 + 不可读敏感浏览器数据诱饵（验证绝不访问敏感文件）
        let edgeExt = edgeRoot.appendingPathComponent("Default/Extensions/hhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhh/3.0.0_0", isDirectory: true)
        try writeManifest(
            to: edgeExt,
            content: #"{"manifest_version":2,"name":"Edge Reader","version":"3.0.0"}"#
        )
        let sensitiveFiles = ["Cookies", "History", "Login Data", "Preferences"]
        for fileName in sensitiveFiles {
            let fileURL = edgeRoot.appendingPathComponent("Default/\(fileName)")
            try Data("SECRET".utf8).write(to: fileURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fileURL.path)
        }
        defer {
            for fileName in sensitiveFiles {
                let fileURL = edgeRoot.appendingPathComponent("Default/\(fileName)")
                try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fileURL.path)
            }
        }

        // Arc Default：放置 MV3 扩展
        let arcExt = arcRoot.appendingPathComponent("Default/Extensions/iiiiiiiiiiiiiiiiiiiiiiiiiiiiiiii/0.9.5_0", isDirectory: true)
        try writeManifest(
            to: arcExt,
            content: #"{"manifest_version":3,"name":"Arc Boost Helper","version":"0.9.5"}"#
        )

        // Brave 目录故意不创建，模拟未安装

        let discovery = LocalExtensionDiscovery(
            applicationDirectories: [],
            chromiumRoots: [
                ChromiumBrowserRoot(source: .chrome, displayName: "Google Chrome", userDataDirectory: chromeRoot),
                ChromiumBrowserRoot(source: .edge, displayName: "Microsoft Edge", userDataDirectory: edgeRoot),
                ChromiumBrowserRoot(source: .arc, displayName: "Arc", userDataDirectory: arcRoot),
                ChromiumBrowserRoot(source: .brave, displayName: "Brave", userDataDirectory: braveRoot),
            ],
            homeDirectory: fakeHome,
            pluginkitOutputProvider: { nil }
        )

        let items = discovery.discoverAll()
        XCTAssertEqual(items.count, 4)
        // 验证来源顺序：chrome -> edge -> arc
        XCTAssertEqual(items.map(\.source), [.chrome, .chrome, .edge, .arc])

        let zeta = try XCTUnwrap(items.first(where: { $0.name == "Zeta Highlighter" }))
        XCTAssertEqual(zeta.version, "1.10.0")
        XCTAssertEqual(zeta.sourceDetail, "Google Chrome · Default")
        XCTAssertEqual(zeta.resourceURL, chromeExtV110.standardizedFileURL)
        XCTAssertTrue(zeta.displayPath.hasPrefix("~/Library/Application Support/Google/Chrome/Default/Extensions/"))

        let translated = try XCTUnwrap(items.first(where: { $0.name == "翻译助手" }))
        XCTAssertEqual(translated.description, "划词即时翻译网页内容")
        XCTAssertEqual(translated.sourceDetail, "Google Chrome · Profile 1")

        let edgeItem = try XCTUnwrap(items.first(where: { $0.source == .edge }))
        XCTAssertEqual(edgeItem.name, "Edge Reader")
        XCTAssertEqual(edgeItem.sourceDetail, "Microsoft Edge · Default")
        XCTAssertEqual(edgeItem.manifestVersion, 2)

        let arcItem = try XCTUnwrap(items.first(where: { $0.source == .arc }))
        XCTAssertEqual(arcItem.name, "Arc Boost Helper")
        XCTAssertEqual(arcItem.sourceDetail, "Arc · Default")

        // 验证 Chromium 发现结果可直接导入 SafarierWorkspace
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("workspace", isDirectory: true))
        let imported = try workspace.importExtension(from: translated.resourceURL)
        XCTAssertEqual(imported.name, "翻译助手")
        XCTAssertEqual(imported.version, "2.4.1")
    }

    func testIconSelectionPreferenceAndPathTraversalProtection() throws {
        let root = try makeTempDirectory("local-discovery-icons")
        defer { try? FileManager.default.removeItem(at: root) }

        let outsideSecret = root.appendingPathComponent("outside-secret.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: outsideSecret)

        // 1. 同时存在 16 / 32 / 48 / 64 / 128 时优先选 64；且支持合法前导 "/" 相对路径
        let extPrefer64 = root.appendingPathComponent("prefer-64", isDirectory: true)
        try writeFiles(in: extPrefer64, files: [
            "icons/16.png": Data([1]),
            "icons/32.png": Data([1]),
            "icons/48.png": Data([1]),
            "icons/64.png": Data([1]),
            "icons/128.png": Data([1]),
        ])
        let manifest64: [String: Any] = [
            "icons": [
                "16": "icons/16.png",
                "32": "icons/32.png",
                "48": "icons/48.png",
                "64": "/icons/64.png",
                "128": "icons/128.png",
            ],
        ]
        let picked64 = LocalExtensionDiscovery.resolveBestIconURL(in: manifest64, resourceRoot: extPrefer64)
        XCTAssertEqual(picked64?.lastPathComponent, "64.png")

        // 2. 缺失 icons 时回退到 action.default_icon（支持字符串与字典）
        let extActionFallback = root.appendingPathComponent("action-fallback", isDirectory: true)
        try writeFiles(in: extActionFallback, files: [
            "toolbar/btn48.png": Data([1]),
        ])
        let manifestAction: [String: Any] = [
            "action": [
                "default_icon": [
                    "16": "toolbar/missing.png",
                    "48": "toolbar/btn48.png",
                ],
            ],
        ]
        let pickedAction = LocalExtensionDiscovery.resolveBestIconURL(in: manifestAction, resourceRoot: extActionFallback)
        XCTAssertEqual(pickedAction?.lastPathComponent, "btn48.png")

        // 3. 防路径穿越：64 指向 ../outside-secret.png 必须被拦截，降级选中合法的 48
        let extPartialEvil = root.appendingPathComponent("partial-evil", isDirectory: true)
        try writeFiles(in: extPartialEvil, files: [
            "icons/safe48.png": Data([1]),
        ])
        let manifestPartialEvil: [String: Any] = [
            "icons": [
                "64": "../outside-secret.png",
                "48": "icons/safe48.png",
            ],
        ]
        let pickedSafe = LocalExtensionDiscovery.resolveBestIconURL(in: manifestPartialEvil, resourceRoot: extPartialEvil)
        XCTAssertEqual(pickedSafe?.lastPathComponent, "safe48.png")

        // 4. 全部是恶意路径（..、外部绝对路径、逃逸符号链接）必须返回 nil
        let extAllEvil = root.appendingPathComponent("all-evil", isDirectory: true)
        let iconsDir = extAllEvil.appendingPathComponent("icons", isDirectory: true)
        try FileManager.default.createDirectory(at: iconsDir, withIntermediateDirectories: true)
        let escapeSymlink = iconsDir.appendingPathComponent("symlink.png")
        try FileManager.default.createSymbolicLink(atPath: escapeSymlink.path, withDestinationPath: outsideSecret.path)

        let manifestAllEvil: [String: Any] = [
            "icons": [
                "64": "../outside-secret.png",
                "48": outsideSecret.path,
                "32": "icons/symlink.png",
            ],
            "action": [
                "default_icon": "../../outside-secret.png",
            ],
        ]
        XCTAssertNil(LocalExtensionDiscovery.resolveBestIconURL(in: manifestAllEvil, resourceRoot: extAllEvil))
    }

    func testGracefulDegradationOnCorruptedJSONMissingOrUnreadableDirectories() throws {
        let root = try makeTempDirectory("local-discovery-degrade")
        defer { try? FileManager.default.removeItem(at: root) }

        let chromeRoot = root.appendingPathComponent("Chrome", isDirectory: true)
        let edgeRoot = root.appendingPathComponent("Edge", isDirectory: true)
        let missingApps = root.appendingPathComponent("MissingApps", isDirectory: true)

        // Chrome 含损坏 JSON 与无权限目录
        let brokenExt = chromeRoot.appendingPathComponent("Default/Extensions/brokenext/1.0.0_0", isDirectory: true)
        try FileManager.default.createDirectory(at: brokenExt, withIntermediateDirectories: true)
        try Data("{ not valid json".utf8).write(to: brokenExt.appendingPathComponent("manifest.json"))

        let unreadableProfile = chromeRoot.appendingPathComponent("Profile 2", isDirectory: true)
        try FileManager.default.createDirectory(at: unreadableProfile, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadableProfile.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: unreadableProfile.path)
        }

        // Edge 含一个完好扩展，验证 Chrome 损坏与不可读不会阻断 Edge 发现
        let healthyEdgeExt = edgeRoot.appendingPathComponent("Default/Extensions/healthyext/1.0.0_0", isDirectory: true)
        try writeManifest(
            to: healthyEdgeExt,
            content: #"{"manifest_version":3,"name":"Healthy Edge Ext","version":"1.0.0"}"#
        )

        let discovery = LocalExtensionDiscovery(
            applicationDirectories: [missingApps],
            chromiumRoots: [
                ChromiumBrowserRoot(source: .chrome, displayName: "Google Chrome", userDataDirectory: chromeRoot),
                ChromiumBrowserRoot(source: .edge, displayName: "Microsoft Edge", userDataDirectory: edgeRoot),
                ChromiumBrowserRoot(source: .arc, displayName: "Arc", userDataDirectory: root.appendingPathComponent("MissingArc")),
            ],
            homeDirectory: root,
            pluginkitOutputProvider: { nil }
        )

        let items = discovery.discoverAll()
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.name, "Healthy Edge Ext")
        XCTAssertEqual(items.first?.source, .edge)

        // 所有来源均缺失时返回空数组而不抛错
        let emptyDiscovery = LocalExtensionDiscovery(
            applicationDirectories: [missingApps],
            chromiumRoots: [
                ChromiumBrowserRoot(source: .chrome, displayName: "Google Chrome", userDataDirectory: root.appendingPathComponent("NoChrome")),
            ],
            homeDirectory: root,
            pluginkitOutputProvider: { nil }
        )
        XCTAssertTrue(emptyDiscovery.discoverAll().isEmpty)
    }

    func testSemanticVersionComparison() {
        XCTAssertEqual(LocalExtensionDiscovery.compareVersionStrings("1.9.0", "1.10.0"), .orderedAscending)
        XCTAssertEqual(LocalExtensionDiscovery.compareVersionStrings("1.9.0_0", "1.10.0_0"), .orderedAscending)
        XCTAssertEqual(LocalExtensionDiscovery.compareVersionStrings("1.10.0_0", "1.10.0_1"), .orderedAscending)
        XCTAssertEqual(LocalExtensionDiscovery.compareVersionStrings("2.0", "2.0.1"), .orderedAscending)
        XCTAssertEqual(LocalExtensionDiscovery.compareVersionStrings("1.2.alpha", "1.2.beta"), .orderedAscending)
        XCTAssertEqual(LocalExtensionDiscovery.compareVersionStrings("3.0.0", "2.99.99"), .orderedDescending)
    }

    // MARK: - 测试辅助

    private func makeTempDirectory(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    private func createSafariAppex(
        in appsDirectory: URL,
        appName: String,
        appexName: String,
        manifest: String,
        files: [String: Data] = [:]
    ) throws -> URL {
        let appexURL = appsDirectory
            .appendingPathComponent(appName, isDirectory: true)
            .appendingPathComponent("Contents/PlugIns", isDirectory: true)
            .appendingPathComponent(appexName, isDirectory: true)
        let resourcesDir = appexURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        try writeManifest(to: resourcesDir, content: manifest)
        try writeFiles(in: resourcesDir, files: files)
        return appexURL
    }

    private func writeManifest(to directory: URL, content: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(content.utf8).write(to: directory.appendingPathComponent("manifest.json"))
    }

    private func writeFiles(in root: URL, files: [String: Data]) throws {
        for (relativePath, data) in files {
            let fileURL = root.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL)
        }
    }

    func testDefaultPluginkitOutputTimeoutDoesNotCrashUnderRapidStress() {
        // 复用共享 SubprocessRunner：极短超时压力下安全回收且不崩溃
        for _ in 0..<15 {
            _ = LocalExtensionDiscovery.defaultPluginkitOutput(timeoutSeconds: 0.001)
        }
        // 充裕超时下可正常返回字符串输出（或环境缺失时安全返回 nil）
        if FileManager.default.isExecutableFile(atPath: "/usr/bin/pluginkit") {
            XCTAssertNotNil(LocalExtensionDiscovery.defaultPluginkitOutput(timeoutSeconds: 5.0))
        }
    }

    func testRestrictedChromiumRootReportingAuthorizedScanAndUserscriptsCompatBadge() throws {
        let root = try makeTempDirectory("local-discovery-restricted")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. 模拟受权限保护的 Chrome 根目录
        let restrictedChrome = root.appendingPathComponent("Google/Chrome", isDirectory: true)
        try FileManager.default.createDirectory(at: restrictedChrome, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: restrictedChrome.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: restrictedChrome.path)
        }

        // 2. 模拟用户手动授权选中的 Chrome Extensions 目录
        let authorizedExtDir = root.appendingPathComponent("Authorized/Google/Chrome/Default/Extensions", isDirectory: true)
        try writeManifest(
            to: authorizedExtDir.appendingPathComponent("extchromeid/2.3.0_0", isDirectory: true),
            content: #"{"manifest_version":3,"name":"Chrome Immersive","version":"2.3.0","description":"Translate"}"#
        )

        // 3. 模拟带 nativeMessaging 的 Userscripts Safari 扩展
        let appsDir = root.appendingPathComponent("Applications", isDirectory: true)
        _ = try createSafariAppex(
            in: appsDir,
            appName: "Userscripts.app",
            appexName: "Userscripts-Extension.appex",
            manifest: #"{"manifest_version":2,"name":"Userscripts","version":"4.8.6","permissions":["nativeMessaging"]}"#
        )

        let discovery = LocalExtensionDiscovery(
            applicationDirectories: [appsDir],
            chromiumRoots: [
                ChromiumBrowserRoot(source: .chrome, displayName: "Google Chrome", userDataDirectory: restrictedChrome),
            ],
            homeDirectory: root,
            pluginkitOutputProvider: { "" }
        )

        // 未授权额外目录时，应准确报告 Google Chrome 受到权限限制，同时 Userscripts 标记为内置兼容
        let reportBefore = discovery.discoverAllWithReport()
        XCTAssertEqual(reportBefore.restrictedSources.map(\.source), [.chrome])
        let usItem = try XCTUnwrap(reportBefore.extensions.first { $0.name == "Userscripts" })
        XCTAssertTrue(usItem.requiresNativeHost)
        XCTAssertTrue(usItem.hasBuiltInNativeHostSupport)

        // 传入授权扫描目录后，成功扫出 Chrome 扩展并自动消除 Chrome 的受限提示
        let reportAfter = discovery.discoverAllWithReport(additionalDirectories: [authorizedExtDir])
        XCTAssertTrue(reportAfter.extensions.contains { $0.name == "Chrome Immersive" && $0.source == .chrome })
        XCTAssertTrue(reportAfter.restrictedSources.isEmpty)
    }

    func testLogicalIDAggregationAcrossBrowsersProfilesAndSafariAppex() throws {
        let root = try makeTempDirectory("local-discovery-dedupe")
        defer { try? FileManager.default.removeItem(at: root) }

        let chromeRoot = root.appendingPathComponent("Google/Chrome", isDirectory: true)
        let edgeRoot = root.appendingPathComponent("Microsoft Edge", isDirectory: true)
        let arcRoot = root.appendingPathComponent("Arc/User Data", isDirectory: true)
        let appsDir = root.appendingPathComponent("Applications", isDirectory: true)

        // 1. 同一 32 位 logicalID 在 Chrome Default（1.0.0）、Chrome Profile 1（1.5.0）和 Edge Default（2.0.0）：
        //    应聚合为 1 条记录，保留最高版本 Edge 2.0.0 为主项，其余来源写入 additionalSources。
        let sharedID = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        try writeManifest(
            to: chromeRoot.appendingPathComponent("Default/Extensions/\(sharedID)/1.0.0_0", isDirectory: true),
            content: #"{"manifest_version":3,"name":"Multi Browser Ext","version":"1.0.0"}"#
        )
        try writeManifest(
            to: chromeRoot.appendingPathComponent("Profile 1/Extensions/\(sharedID)/1.5.0_0", isDirectory: true),
            content: #"{"manifest_version":3,"name":"Multi Browser Ext","version":"1.5.0"}"#
        )
        try writeManifest(
            to: edgeRoot.appendingPathComponent("Default/Extensions/\(sharedID)/2.0.0_0", isDirectory: true),
            content: #"{"manifest_version":3,"name":"Multi Browser Ext","version":"2.0.0"}"#
        )

        // 2. 同版本跨浏览器（Chrome 3.0.0 与 Arc 3.0.0）：应按 source.sortOrder 选 Chrome 为主项，Arc 进 additionalSources。
        let sameVerID = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        try writeManifest(
            to: chromeRoot.appendingPathComponent("Default/Extensions/\(sameVerID)/3.0.0_0", isDirectory: true),
            content: #"{"manifest_version":3,"name":"Same Version Ext","version":"3.0.0"}"#
        )
        try writeManifest(
            to: arcRoot.appendingPathComponent("Default/Extensions/\(sameVerID)/3.0.0_0", isDirectory: true),
            content: #"{"manifest_version":3,"name":"Same Version Ext","version":"3.0.0"}"#
        )

        // 3. Safari .appex 从 Contents/Info.plist 提取 CFBundleIdentifier 作为 logicalID，并聚合重复副本选高版本。
        let safariOld = try createSafariAppex(
            in: appsDir,
            appName: "OldSafariTool.app",
            appexName: "Tool.appex",
            manifest: #"{"manifest_version":3,"name":"Safari Tool","version":"1.0.0"}"#
        )
        let safariNew = try createSafariAppex(
            in: appsDir,
            appName: "NewSafariTool.app",
            appexName: "Tool.appex",
            manifest: #"{"manifest_version":3,"name":"Safari Tool","version":"1.2.0"}"#
        )
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.example.safari.tool"],
            format: .xml,
            options: 0
        )
        try plistData.write(to: safariOld.appendingPathComponent("Contents/Info.plist"))
        try plistData.write(to: safariNew.appendingPathComponent("Contents/Info.plist"))

        let discovery = LocalExtensionDiscovery(
            applicationDirectories: [appsDir],
            chromiumRoots: [
                ChromiumBrowserRoot(source: .chrome, displayName: "Google Chrome", userDataDirectory: chromeRoot),
                ChromiumBrowserRoot(source: .edge, displayName: "Microsoft Edge", userDataDirectory: edgeRoot),
                ChromiumBrowserRoot(source: .arc, displayName: "Arc", userDataDirectory: arcRoot),
            ],
            homeDirectory: root,
            pluginkitOutputProvider: { nil }
        )

        let items = discovery.discoverAll()
        XCTAssertEqual(items.count, 3)

        let safariItem = try XCTUnwrap(items.first { $0.logicalID == "com.example.safari.tool" })
        XCTAssertEqual(safariItem.version, "1.2.0")
        XCTAssertEqual(safariItem.source, .safari)

        let multiItem = try XCTUnwrap(items.first { $0.logicalID == sharedID })
        XCTAssertEqual(multiItem.version, "2.0.0")
        XCTAssertEqual(multiItem.source, .edge)
        XCTAssertEqual(multiItem.sourceDetail, "Microsoft Edge · Default")
        XCTAssertEqual(multiItem.additionalSources, ["Google Chrome · Profile 1", "Google Chrome · Default"])

        let sameVerItem = try XCTUnwrap(items.first { $0.logicalID == sameVerID })
        XCTAssertEqual(sameVerItem.source, .chrome)
        XCTAssertEqual(sameVerItem.additionalSources, ["Arc · Default"])
    }

    func testChromiumCorruptedHighestVersionFallbackCustomProfilesAdditionalBrowsersAndUsernameSafeInference() throws {
        let root = try makeTempDirectory("local-discovery-robust")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. 模拟用户主目录名为 "arc"，验证 Google/Chrome 不会被 inferChromiumSource 误判为 Arc
        let arcNamedHome = root.appendingPathComponent("Users/arc", isDirectory: true)
        let defaultRoots = LocalExtensionDiscovery.defaultChromiumRoots(homeDirectory: arcNamedHome)
        XCTAssertTrue(defaultRoots.contains { $0.displayName == "Google Chrome Beta" && $0.source == .chrome })
        XCTAssertTrue(defaultRoots.contains { $0.displayName == "Google Chrome Canary" && $0.source == .chrome })
        XCTAssertTrue(defaultRoots.contains { $0.displayName == "Vivaldi" && $0.source == .vivaldi })
        XCTAssertTrue(defaultRoots.contains { $0.displayName == "Opera" && $0.source == .opera })

        let chromeRoot = arcNamedHome.appendingPathComponent("Library/Application Support/Google/Chrome", isDirectory: true)
        let chromeBetaRoot = arcNamedHome.appendingPathComponent("Library/Application Support/Google/Chrome Beta", isDirectory: true)
        let vivaldiRoot = arcNamedHome.appendingPathComponent("Library/Application Support/Vivaldi", isDirectory: true)
        let operaRoot = arcNamedHome.appendingPathComponent("Library/Application Support/com.operasoftware.Opera", isDirectory: true)

        // 2. 最高版本目录 2.0.0_0 损坏（非法 JSON），应自动回退到次高有效版本目录 1.5.0_0
        let fallbackExtID = "cccccccccccccccccccccccccccccccc"
        let brokenHighest = chromeRoot.appendingPathComponent("Default/Extensions/\(fallbackExtID)/2.0.0_0", isDirectory: true)
        let validLower = chromeRoot.appendingPathComponent("Default/Extensions/\(fallbackExtID)/1.5.0_0", isDirectory: true)
        try FileManager.default.createDirectory(at: brokenHighest, withIntermediateDirectories: true)
        try Data("{ broken json".utf8).write(to: brokenHighest.appendingPathComponent("manifest.json"))
        try writeManifest(
            to: validLower,
            content: #"{"manifest_version":3,"name":"Fallback Survived","version":"1.5.0"}"#
        )

        // 3. 自定义名称 Profile 目录（非 Default / Profile N，但包含 Extensions 子目录）应被发现
        let customProfileExt = chromeBetaRoot.appendingPathComponent("WorkTeam/Extensions/dddddddddddddddddddddddddddddddd/1.0.0_0", isDirectory: true)
        try writeManifest(
            to: customProfileExt,
            content: #"{"manifest_version":3,"name":"Beta Custom Profile Ext","version":"1.0.0"}"#
        )

        // 4. Vivaldi 与 Opera（直挂 Extensions 目录）扩展发现
        let vivaldiExt = vivaldiRoot.appendingPathComponent("Default/Extensions/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee/1.2.0_0", isDirectory: true)
        try writeManifest(
            to: vivaldiExt,
            content: #"{"manifest_version":3,"name":"Vivaldi Helper","version":"1.2.0"}"#
        )
        let operaExt = operaRoot.appendingPathComponent("Extensions/ffffffffffffffffffffffffffffffff/2.1.0_0", isDirectory: true)
        try writeManifest(
            to: operaExt,
            content: #"{"manifest_version":3,"name":"Opera Helper","version":"2.1.0"}"#
        )

        let discovery = LocalExtensionDiscovery(
            applicationDirectories: [],
            chromiumRoots: defaultRoots,
            homeDirectory: arcNamedHome,
            pluginkitOutputProvider: { nil }
        )

        // 校验用户名为 arc / edge / brave 时，inferChromiumSource 不会误判 Chrome 目录
        let inferredChrome = discovery.inferChromiumSource(for: chromeRoot.appendingPathComponent("Default/Extensions", isDirectory: true))
        XCTAssertEqual(inferredChrome.source, .chrome)
        let inferredVivaldi = discovery.inferChromiumSource(for: vivaldiRoot.appendingPathComponent("Default/Extensions", isDirectory: true))
        XCTAssertEqual(inferredVivaldi.source, .vivaldi)
        let inferredOpera = discovery.inferChromiumSource(for: operaRoot.appendingPathComponent("Extensions", isDirectory: true))
        XCTAssertEqual(inferredOpera.source, .opera)
        let edgeNamedHomeChrome = URL(fileURLWithPath: "/Users/edge/Library/Application Support/Google/Chrome/Default/Extensions")
        XCTAssertEqual(discovery.inferChromiumSource(for: edgeNamedHomeChrome).source, .chrome)

        let items = discovery.discoverAll()
        let fallbackItem = try XCTUnwrap(items.first { $0.logicalID == fallbackExtID })
        XCTAssertEqual(fallbackItem.name, "Fallback Survived")
        XCTAssertEqual(fallbackItem.version, "1.5.0")

        let customProfileItem = try XCTUnwrap(items.first { $0.name == "Beta Custom Profile Ext" })
        XCTAssertEqual(customProfileItem.source, .chrome)
        XCTAssertEqual(customProfileItem.sourceDetail, "Google Chrome Beta · WorkTeam")

        let vivaldiItem = try XCTUnwrap(items.first { $0.name == "Vivaldi Helper" })
        XCTAssertEqual(vivaldiItem.source, .vivaldi)

        let operaItem = try XCTUnwrap(items.first { $0.name == "Opera Helper" })
        XCTAssertEqual(operaItem.source, .opera)
    }
}
