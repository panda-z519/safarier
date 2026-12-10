import XCTest
@testable import SafarierCore

final class ExtensionVersionAndSecurityTests: XCTestCase {
    // MARK: - ExtensionVersion

    func testExtensionVersionParsingEquivalenceAndOrdering() throws {
        // 规范化等价与 Hashable 一致性：1.0 == 1.0.0、v2.0 == 2.0.0
        let v10 = try XCTUnwrap(ExtensionVersion("1.0"))
        let v100 = try XCTUnwrap(ExtensionVersion("1.0.0"))
        let v1000 = try XCTUnwrap(ExtensionVersion("v1.0.0.0"))
        XCTAssertEqual(v10, v100)
        XCTAssertEqual(v10, v1000)
        XCTAssertEqual(Set([v10, v100, v1000]).count, 1)

        // 预发布版本严格小于正式版
        let v10Beta = try XCTUnwrap(ExtensionVersion("1.0-beta"))
        let v10RC1 = try XCTUnwrap(ExtensionVersion("1.0.0-rc.1"))
        let v10RC2 = try XCTUnwrap(ExtensionVersion("1.0.0-rc.2"))
        let v10B2 = try XCTUnwrap(ExtensionVersion("1.0b2"))
        let v10B10 = try XCTUnwrap(ExtensionVersion("1.0b10"))
        XCTAssertLessThan(v10Beta, v10)
        XCTAssertLessThan(v10RC1, v10)
        XCTAssertLessThan(v10RC1, v10RC2)
        XCTAssertLessThan(v10Beta, v10RC1)
        XCTAssertLessThan(v10B2, v10B10)
        XCTAssertLessThan(v10B10, v10)

        // 可选 v/V 前缀与 4 段 Chrome 版本号
        XCTAssertGreaterThan(try XCTUnwrap(ExtensionVersion("v2.0")), v10)
        XCTAssertGreaterThan(try XCTUnwrap(ExtensionVersion("V2.1")), try XCTUnwrap(ExtensionVersion("v2.0")))
        XCTAssertGreaterThan(try XCTUnwrap(ExtensionVersion("1.2.3.4")), try XCTUnwrap(ExtensionVersion("1.2.3.3")))

        // Chrome 目录 _N 重打包后缀与点分隔预发布后缀
        XCTAssertEqual(ExtensionVersion.compare("1.9.0_0", "1.10.0_0"), .orderedAscending)
        XCTAssertEqual(ExtensionVersion.compare("1.10.0_0", "1.10.0_1"), .orderedAscending)
        XCTAssertEqual(ExtensionVersion.compare("1.2.alpha", "1.2.beta"), .orderedAscending)
        XCTAssertEqual(ExtensionVersion.compare("1.2.beta", "1.2"), .orderedAscending)

        // isNewer 与 compare 语义
        XCTAssertTrue(ExtensionVersion.isNewer("v2.0", than: "1.0"))
        XCTAssertTrue(ExtensionVersion.isNewer("1.2.3.4", than: "1.2.3.3"))
        XCTAssertTrue(ExtensionVersion.isNewer("1.0", than: "1.0-beta"))
        XCTAssertFalse(ExtensionVersion.isNewer("1.0.0", than: "1.0"))
        XCTAssertFalse(ExtensionVersion.isNewer("1.0-beta", than: "1.0"))
        XCTAssertEqual(ExtensionVersion.compare("1.0", "1.0.0"), .orderedSame)

        // 非法字符串返回 nil，且合法版本在 compare 中优于不可解析字符串
        XCTAssertNil(ExtensionVersion(""))
        XCTAssertNil(ExtensionVersion("latest"))
        XCTAssertNil(ExtensionVersion("1.0-"))
        XCTAssertNil(ExtensionVersion("1..2"))
        XCTAssertEqual(ExtensionVersion.compare("1.0.0", "invalid"), .orderedDescending)
        XCTAssertEqual(ExtensionVersion.compare("invalid", "1.0.0"), .orderedAscending)
    }

    func testExtensionVersionDisplayStringAvoidsDuplicateVPrefix() {
        XCTAssertEqual(ExtensionVersion.displayString("1.2.0"), "v1.2.0")
        XCTAssertEqual(ExtensionVersion.displayString("v1.2.0"), "v1.2.0")
        XCTAssertEqual(ExtensionVersion.displayString("V1.2.0"), "v1.2.0")
        XCTAssertEqual(ExtensionVersion.displayString("vv1.2.0"), "v1.2.0")
        XCTAssertEqual(ExtensionVersion.displayString("  Vv1.2.3-rc.1  "), "v1.2.3-rc.1")
        XCTAssertEqual(ExtensionVersion.displayString("version-next"), "version-next")
        XCTAssertEqual(ExtensionVersion.displayString("   "), "")
    }

    // MARK: - FileSystemSecurity

    func testCanonicalRootBoundaryAndSymlinkTreeValidation() throws {
        let root = try makeTempDirectory("fs-security")
        defer { try? FileManager.default.removeItem(at: root) }

        let sandbox = root.appendingPathComponent("sandbox", isDirectory: true)
        let siblingPrefix = root.appendingPathComponent("sandbox-sibling", isDirectory: true)
        let nested = sandbox.appendingPathComponent("sub/file.txt")
        try FileManager.default.createDirectory(at: nested.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: siblingPrefix, withIntermediateDirectories: true)
        try Data("ok".utf8).write(to: nested)
        let outsideFile = siblingPrefix.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: outsideFile)

        // 同前缀兄弟目录绝不能误判为在根目录内
        XCTAssertTrue(FileSystemSecurity.isWithinCanonicalRoot(sandbox, root: sandbox))
        XCTAssertTrue(FileSystemSecurity.isWithinCanonicalRoot(nested, root: sandbox))
        XCTAssertFalse(FileSystemSecurity.isWithinCanonicalRoot(siblingPrefix, root: sandbox))
        XCTAssertFalse(FileSystemSecurity.isWithinCanonicalRoot(outsideFile, root: sandbox))

        // 合法目录内相对符号链接应通过校验
        let internalLink = sandbox.appendingPathComponent("sub/internal-link.txt")
        try FileManager.default.createSymbolicLink(atPath: internalLink.path, withDestinationPath: "file.txt")
        XCTAssertNoThrow(try FileSystemSecurity.validateDirectoryTreeNoEscapingSymlinks(at: sandbox))

        // 逃逸到根目录外的相对符号链接必须被拦截
        let escapingLink = sandbox.appendingPathComponent("escape.txt")
        try FileManager.default.createSymbolicLink(atPath: escapingLink.path, withDestinationPath: "../sandbox-sibling/secret.txt")
        XCTAssertThrowsError(try FileSystemSecurity.validateDirectoryTreeNoEscapingSymlinks(at: sandbox)) { error in
            guard case FileSystemSecurityError.symlinkEscape = error else {
                return XCTFail("预期 symlinkEscape，实际：\(error)")
            }
        }
        try FileManager.default.removeItem(at: escapingLink)

        // 悬空外部符号链接也必须被拦截
        let danglingEscape = sandbox.appendingPathComponent("dangling-escape")
        try FileManager.default.createSymbolicLink(atPath: danglingEscape.path, withDestinationPath: "../../does-not-exist-outside")
        XCTAssertThrowsError(try FileSystemSecurity.validateDirectoryTreeNoEscapingSymlinks(at: sandbox)) { error in
            guard case FileSystemSecurityError.symlinkEscape = error else {
                return XCTFail("预期 symlinkEscape，实际：\(error)")
            }
        }
    }

    func testEnsurePrivateDirectoryWritePrivateAtomicallyAndPermissionDetection() throws {
        let root = try makeTempDirectory("fs-private-io")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. 已存在 0755 目录会被加固到 0700
        let privateDir = root.appendingPathComponent("vault", isDirectory: true)
        try FileManager.default.createDirectory(at: privateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try FileSystemSecurity.ensurePrivateDirectory(privateDir)
        XCTAssertEqual(try posixPermissions(of: privateDir), 0o700)

        // 2. 若路径是普通文件而非目录，ensurePrivateDirectory 必须报错
        let blockingFile = root.appendingPathComponent("not-a-dir")
        try Data("x".utf8).write(to: blockingFile)
        XCTAssertThrowsError(try FileSystemSecurity.ensurePrivateDirectory(blockingFile)) { error in
            XCTAssertEqual(error as? FileSystemSecurityError, .notADirectory(blockingFile.path))
        }

        // 3. writePrivateAtomically 写入 0700 目录 + 0600 文件且不遗留 .tmp
        let targetFile = root.appendingPathComponent("nested/secrets.json")
        try FileSystemSecurity.writePrivateAtomically(Data("{\"token\":\"demo\"}".utf8), to: targetFile)
        XCTAssertEqual(try posixPermissions(of: targetFile.deletingLastPathComponent()), 0o700)
        XCTAssertEqual(try posixPermissions(of: targetFile), 0o600)
        XCTAssertEqual(try String(contentsOf: targetFile, encoding: .utf8), "{\"token\":\"demo\"}")
        let leftoverTmps = try FileManager.default.contentsOfDirectory(atPath: targetFile.deletingLastPathComponent().path)
            .filter { $0.hasSuffix(".tmp") }
        XCTAssertTrue(leftoverTmps.isEmpty)

        // 4. JSONDocumentStore privateFile 复用 FileSystemSecurity.writePrivateAtomically
        let storeFile = root.appendingPathComponent("store-dir/records.json")
        let store = JSONDocumentStore<ProfileGroup>(fileURL: storeFile, privateFile: true)
        try store.save([ProfileGroup(name: "Work")])
        XCTAssertEqual(try posixPermissions(of: storeFile.deletingLastPathComponent()), 0o700)
        XCTAssertEqual(try posixPermissions(of: storeFile), 0o600)

        // 5. 权限拒绝错误识别（含底层链）
        XCTAssertTrue(FileSystemSecurity.isPermissionDeniedError(CocoaError(.fileReadNoPermission)))
        XCTAssertTrue(FileSystemSecurity.isPermissionDeniedError(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))))
        XCTAssertTrue(FileSystemSecurity.isPermissionDeniedError(NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))))
        let wrapped = NSError(
            domain: "test",
            code: 1,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))]
        )
        XCTAssertTrue(FileSystemSecurity.isPermissionDeniedError(wrapped))
        XCTAssertFalse(FileSystemSecurity.isPermissionDeniedError(CocoaError(.fileNoSuchFile)))
    }

    // MARK: - WebExtensionManifest

    func testWebExtensionManifestRejectsBooleanVersionAndEscapingLocalesSymlink() throws {
        let root = try makeTempDirectory("manifest-security")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. manifest_version 为布尔值 true/false 必须被拒绝（防止 NSNumber 桥接绕过）
        let boolDir = root.appendingPathComponent("bool-mv", isDirectory: true)
        try FileManager.default.createDirectory(at: boolDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":true,"name":"Bool MV","version":"1.0"}"#.utf8)
            .write(to: boolDir.appendingPathComponent("manifest.json"))
        XCTAssertThrowsError(try WebExtensionManifest.load(from: boolDir)) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }
        XCTAssertFalse(WebExtensionManifest.isValidManifest(in: boolDir))

        // 2. _locales 指向扩展目录外部的符号链接绝不能泄漏外部 messages.json
        let outsideLocales = root.appendingPathComponent("outside-locales/en", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideLocales, withIntermediateDirectories: true)
        try Data(#"{"extName":{"message":"LEAKED"}}"#.utf8)
            .write(to: outsideLocales.appendingPathComponent("messages.json"))

        let symlinkLocaleExt = root.appendingPathComponent("symlink-locale-ext", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkLocaleExt, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"__MSG_extName__","version":"1.0","default_locale":"en"}"#.utf8)
            .write(to: symlinkLocaleExt.appendingPathComponent("manifest.json"))
        try FileManager.default.createSymbolicLink(
            at: symlinkLocaleExt.appendingPathComponent("_locales"),
            withDestinationURL: root.appendingPathComponent("outside-locales")
        )

        let loaded = try WebExtensionManifest.load(from: symlinkLocaleExt)
        XCTAssertEqual(loaded.name, "__MSG_extName__", "逃逸的 _locales 符号链接不应被读取")

        // 3. 合法 UTF-8 BOM + _locales + nativeMessaging + 最佳图标
        let validExt = root.appendingPathComponent("valid-ext", isDirectory: true)
        try FileManager.default.createDirectory(at: validExt.appendingPathComponent("_locales/zh_CN", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: validExt.appendingPathComponent("icons", isDirectory: true), withIntermediateDirectories: true)
        let bom = Data([0xEF, 0xBB, 0xBF])
        try (bom + Data(#"{"manifest_version":3,"name":"__MSG_title__","description":"__MSG_desc__","version":"2.3.4","default_locale":"zh_CN","permissions":["nativeMessaging"],"icons":{"32":"icons/32.png","64":"icons/64.png"}}"#.utf8))
            .write(to: validExt.appendingPathComponent("manifest.json"))
        try (bom + Data(#"{"title":{"message":"脚本助手"},"desc":{"message":"本地脚本管理"}}"#.utf8))
            .write(to: validExt.appendingPathComponent("_locales/zh_CN/messages.json"))
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: validExt.appendingPathComponent("icons/32.png"))
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: validExt.appendingPathComponent("icons/64.png"))

        let manifest = try WebExtensionManifest.load(from: validExt, rejectBuiltInChromiumApps: true)
        XCTAssertEqual(manifest.name, "脚本助手")
        XCTAssertEqual(manifest.description, "本地脚本管理")
        XCTAssertEqual(manifest.version, "2.3.4")
        XCTAssertEqual(manifest.manifestVersion, 3)
        XCTAssertTrue(manifest.requiresNativeHost)
        XCTAssertEqual(manifest.iconURL?.lastPathComponent, "64.png")
        XCTAssertEqual(WebExtensionManifest.resolveBestIconURL(in: validExt)?.lastPathComponent, "64.png")
        XCTAssertTrue(WebExtensionManifest.isValidManifest(in: validExt))
    }

    func testWebExtensionManifestCompatibilityReportAndEmbeddedLocalization() throws {
        let root = try makeTempDirectory("manifest-compat-i18n")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. 纯标准 Web 扩展（含 declarative_net_request 与 host_permissions）→ .full
        let pureDir = root.appendingPathComponent("pure-web", isDirectory: true)
        try FileManager.default.createDirectory(at: pureDir, withIntermediateDirectories: true)
        try Data(#"""
        {
          "manifest_version": 3,
          "name": "Pure Blocker",
          "version": "1.0.0",
          "permissions": ["storage", "tabs", "declarativeNetRequest"],
          "host_permissions": ["https://*.example.com/*"],
          "declarative_net_request": { "rule_resources": [] }
        }
        """#.utf8).write(to: pureDir.appendingPathComponent("manifest.json"))
        let pureManifest = try WebExtensionManifest.load(from: pureDir)
        XCTAssertEqual(pureManifest.compatibility.level, .full)
        XCTAssertTrue(pureManifest.compatibility.warnings.isEmpty)
        XCTAssertTrue(pureManifest.compatibility.unsupportedFeatures.isEmpty)
        XCTAssertFalse(pureManifest.compatibility.requiresNativeHost)
        XCTAssertEqual(pureManifest.permissions, ["storage", "tabs", "declarativeNetRequest"])
        XCTAssertEqual(pureManifest.hostPermissions, ["https://*.example.com/*"])

        // 2. 内置支持的 Userscripts（含 nativeMessaging 但无其他不支持能力）→ .full 且 requiresNativeHost = true
        let usDir = root.appendingPathComponent("userscripts-ext", isDirectory: true)
        try FileManager.default.createDirectory(at: usDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Userscripts","version":"4.8.6","permissions":["tabs","nativeMessaging"]}"#.utf8)
            .write(to: usDir.appendingPathComponent("manifest.json"))
        let usManifest = try WebExtensionManifest.load(from: usDir)
        XCTAssertTrue(usManifest.compatibility.requiresNativeHost)
        XCTAssertEqual(usManifest.compatibility.level, .full)
        XCTAssertTrue(usManifest.compatibility.unsupportedFeatures.isEmpty)

        // 3. 混合能力扩展（带 content_scripts / action 同时含 side_panel、downloads、chrome_url_overrides.newtab）→ .partial
        //    其中 chrome_url_overrides.newtab 已原生支持，仅记录 hasOverrideNewTab，不记入 unsupportedFeatures。
        let partialDir = root.appendingPathComponent("partial-ext", isDirectory: true)
        try FileManager.default.createDirectory(at: partialDir, withIntermediateDirectories: true)
        try Data(#"""
        {
          "manifest_version": 3,
          "name": "Partial Companion",
          "version": "2.0.0",
          "permissions": ["storage", "notifications"],
          "optional_permissions": ["downloads", "offscreen"],
          "side_panel": { "default_path": "panel.html" },
          "chrome_url_overrides": { "newtab": "newtab.html" },
          "action": { "default_popup": "popup.html" }
        }
        """#.utf8).write(to: partialDir.appendingPathComponent("manifest.json"))
        let partialManifest = try WebExtensionManifest.load(from: partialDir)
        XCTAssertEqual(partialManifest.compatibility.level, .partial)
        XCTAssertTrue(partialManifest.hasOverrideNewTab)
        XCTAssertTrue(partialManifest.compatibility.unsupportedFeatures.contains("sidePanel"))
        XCTAssertTrue(partialManifest.compatibility.unsupportedFeatures.contains("notifications"))
        XCTAssertTrue(partialManifest.compatibility.unsupportedFeatures.contains("downloads"))
        XCTAssertTrue(partialManifest.compatibility.unsupportedFeatures.contains("offscreen"))
        XCTAssertFalse(partialManifest.compatibility.unsupportedFeatures.contains("chrome_url_overrides.newtab"))
        XCTAssertFalse(partialManifest.compatibility.warnings.isEmpty)

        // 3.5 纯新标签页接管扩展（chrome_url_overrides.newtab 且无不支持权限）→ .full，绝不误报不兼容
        let newTabDir = root.appendingPathComponent("newtab-ext", isDirectory: true)
        try FileManager.default.createDirectory(at: newTabDir, withIntermediateDirectories: true)
        try Data(#"""
        {
          "manifest_version": 3,
          "name": "Minimal New Tab",
          "version": "1.0.0",
          "permissions": ["storage"],
          "chrome_url_overrides": { "newtab": "newtab.html" }
        }
        """#.utf8).write(to: newTabDir.appendingPathComponent("manifest.json"))
        let newTabManifest = try WebExtensionManifest.load(from: newTabDir)
        XCTAssertTrue(newTabManifest.hasOverrideNewTab)
        XCTAssertEqual(newTabManifest.compatibility.level, .full)
        XCTAssertTrue(newTabManifest.compatibility.warnings.isEmpty)
        XCTAssertTrue(newTabManifest.compatibility.unsupportedFeatures.isEmpty)

        // 4. 强依赖不支持能力（如 proxy / debugger / 仅 devtools_page / 非内置 nativeMessaging）→ .unsupported
        let proxyDir = root.appendingPathComponent("proxy-ext", isDirectory: true)
        try FileManager.default.createDirectory(at: proxyDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Proxy Switcher","version":"1.0","permissions":["proxy","tabs"]}"#.utf8)
            .write(to: proxyDir.appendingPathComponent("manifest.json"))
        let proxyManifest = try WebExtensionManifest.load(from: proxyDir)
        XCTAssertEqual(proxyManifest.compatibility.level, .unsupported)
        XCTAssertTrue(proxyManifest.compatibility.unsupportedFeatures.contains("proxy"))

        let devtoolsOnlyDir = root.appendingPathComponent("devtools-only", isDirectory: true)
        try FileManager.default.createDirectory(at: devtoolsOnlyDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"React Inspector","version":"1.0","devtools_page":"devtools.html"}"#.utf8)
            .write(to: devtoolsOnlyDir.appendingPathComponent("manifest.json"))
        let devtoolsManifest = try WebExtensionManifest.load(from: devtoolsOnlyDir)
        XCTAssertEqual(devtoolsManifest.compatibility.level, .unsupported)
        XCTAssertTrue(devtoolsManifest.compatibility.unsupportedFeatures.contains("devtools"))

        // 5. 内嵌 __MSG_*__ 占位符（如 "__MSG_extName__ Beta"）与 zh_CN / en 回退
        let embeddedDir = root.appendingPathComponent("embedded-i18n", isDirectory: true)
        try FileManager.default.createDirectory(at: embeddedDir.appendingPathComponent("_locales/zh_CN", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: embeddedDir.appendingPathComponent("_locales/en", isDirectory: true), withIntermediateDirectories: true)
        try Data(#"""
        {
          "manifest_version": 3,
          "name": "__MSG_extName__ Beta",
          "description": "__MSG_prefix__: __MSG_enOnly__",
          "version": "1.0.0",
          "default_locale": "zh-CN"
        }
        """#.utf8).write(to: embeddedDir.appendingPathComponent("manifest.json"))
        try Data(#"{"extName":{"message":"翻译器"},"prefix":{"message":"简介"}}"#.utf8)
            .write(to: embeddedDir.appendingPathComponent("_locales/zh_CN/messages.json"))
        try Data(#"{"enOnly":{"message":"Fast translation"}}"#.utf8)
            .write(to: embeddedDir.appendingPathComponent("_locales/en/messages.json"))

        let embeddedManifest = try WebExtensionManifest.load(from: embeddedDir, rejectBuiltInChromiumApps: true)
        XCTAssertEqual(embeddedManifest.name, "翻译器 Beta")
        XCTAssertEqual(embeddedManifest.description, "简介: Fast translation")

        // 缺省 default_locale 时仍能回退命中 _locales/zh_CN
        let zhFallbackDir = root.appendingPathComponent("zh-fallback", isDirectory: true)
        try FileManager.default.createDirectory(at: zhFallbackDir.appendingPathComponent("_locales/zh_CN", isDirectory: true), withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"__MSG_appTitle__ Pro","version":"1.0.0"}"#.utf8)
            .write(to: zhFallbackDir.appendingPathComponent("manifest.json"))
        try Data(#"{"appTitle":{"message":"极简阅读"}}"#.utf8)
            .write(to: zhFallbackDir.appendingPathComponent("_locales/zh_CN/messages.json"))
        let zhFallbackManifest = try WebExtensionManifest.load(from: zhFallbackDir)
        XCTAssertEqual(zhFallbackManifest.name, "极简阅读 Pro")
    }

    // MARK: - AdvisoryFileLock、SubprocessRunner 与单一权威 UnsupportedAPI

    func testAdvisoryFileLockThrowsOnWriteFailureAndKeepsReadOnlyZeroSideEffects() throws {
        let root = try makeTempDirectory("advisory-lock")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. 纯只读锁在锁文件与父目录均不存在时绝不创建任何文件
        let absentDir = root.appendingPathComponent("nonexistent-dir", isDirectory: true)
        let absentLockURL = absentDir.appendingPathComponent("demo.lock")
        let readOnlyLock = AdvisoryFileLock(lockURL: absentLockURL)
        let readValue = try readOnlyLock.withLock(exclusive: false, createIfMissing: false) { 42 }
        XCTAssertEqual(readValue, 42)
        XCTAssertFalse(FileManager.default.fileExists(atPath: absentDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: absentLockURL.path))

        // 2. 写锁自动加固目录为 0700、锁文件为 0600
        let createdLockURL = root.appendingPathComponent("private/app.lock")
        let writeLock = AdvisoryFileLock(lockURL: createdLockURL)
        try writeLock.withLock(exclusive: true, createIfMissing: true) { }
        XCTAssertEqual(try posixPermissions(of: createdLockURL.deletingLastPathComponent()), 0o700)
        XCTAssertEqual(try posixPermissions(of: createdLockURL), 0o600)

        // 3. 锁路径被同名目录占位时，写锁必须显式抛出 POSIX EISDIR 错误，严禁静默进入临界区
        let dirAsLock = root.appendingPathComponent("blocked.lock", isDirectory: true)
        try FileManager.default.createDirectory(at: dirAsLock, withIntermediateDirectories: true)
        let blockedLock = AdvisoryFileLock(lockURL: dirAsLock)
        var enteredOnDirError = false
        XCTAssertThrowsError(try blockedLock.withLock(exclusive: true, createIfMissing: true) {
            enteredOnDirError = true
        }) { error in
            let nsError = error as NSError
            XCTAssertEqual(nsError.domain, NSPOSIXErrorDomain)
            XCTAssertEqual(nsError.code, Int(EISDIR))
        }
        XCTAssertFalse(enteredOnDirError, "open() 失败时严禁无锁放行临界区")

        // 4. 锁文件为只读 0400 时，写锁（O_RDWR）必须显式抛出 POSIX EACCES 错误
        let readOnlyFile = root.appendingPathComponent("ro.lock")
        try Data().write(to: readOnlyFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: readOnlyFile.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: readOnlyFile.path) }
        var enteredOnPermissionError = false
        XCTAssertThrowsError(try AdvisoryFileLock(lockURL: readOnlyFile).withLock(exclusive: true, createIfMissing: true) {
            enteredOnPermissionError = true
        }) { error in
            let nsError = error as NSError
            XCTAssertEqual(nsError.domain, NSPOSIXErrorDomain)
            XCTAssertEqual(nsError.code, Int(EACCES))
        }
        XCTAssertFalse(enteredOnPermissionError, "权限不足时严禁无锁放行临界区")
    }

    func testSubprocessRunnerCapturesStdoutIsolatesEnvironmentAndEnforcesTimeout() throws {
        // 1. 正常捕获 stdout 且仅暴露最小隔离环境变量
        let envOutput = try SubprocessRunner.run(
            executablePath: "/usr/bin/env",
            arguments: [],
            captureStdout: true,
            environment: ["SAFARIER_TEST_ONLY": "ok", "PATH": "/usr/bin:/bin"],
            timeoutSeconds: 3.0
        )
        let envText = try XCTUnwrap(String(data: envOutput, encoding: .utf8))
        XCTAssertTrue(envText.contains("SAFARIER_TEST_ONLY=ok"))
        XCTAssertFalse(envText.contains("HOME="), "显式隔离环境不应泄露宿主 HOME 变量")

        // 2. 超时必须强杀并抛出 timedOut
        XCTAssertThrowsError(try SubprocessRunner.run(
            executablePath: "/bin/sleep",
            arguments: ["10"],
            captureStdout: false,
            timeoutSeconds: 0.1
        )) { error in
            guard case SubprocessRunnerError.timedOut = error else {
                return XCTFail("预期 timedOut，实际：\(error)")
            }
        }

        // 3. 非零退出码返回 nonZeroExit
        XCTAssertThrowsError(try SubprocessRunner.run(
            executablePath: "/usr/bin/false",
            arguments: [],
            captureStdout: false,
            timeoutSeconds: 2.0
        )) { error in
            guard case SubprocessRunnerError.nonZeroExit(let status, _) = error else {
                return XCTFail("预期 nonZeroExit，实际：\(error)")
            }
            XCTAssertNotEqual(status, 0)
        }

        // 4. 不存在的可执行文件返回 launchFailed
        XCTAssertThrowsError(try SubprocessRunner.run(
            executablePath: "/nonexistent/safarier-binary-\(UUID().uuidString)",
            arguments: [],
            captureStdout: false,
            timeoutSeconds: 2.0
        )) { error in
            guard case SubprocessRunnerError.launchFailed = error else {
                return XCTFail("预期 launchFailed，实际：\(error)")
            }
        }
    }

    func testWebExtensionUnsupportedAPISingleSourceOfTruth() {
        XCTAssertEqual(WebExtensionUnsupportedAPI.runtimeAPINames.count, 17)
        XCTAssertTrue(WebExtensionUnsupportedAPI.runtimeAPINames.contains("sidePanel"))
        XCTAssertTrue(WebExtensionUnsupportedAPI.runtimeAPINames.contains("proxy"))
        XCTAssertFalse(WebExtensionUnsupportedAPI.runtimeAPINames.contains("webRequestBlocking"), "webRequestBlocking 为权限声明而非 JS 命名空间")
        XCTAssertTrue(WebExtensionUnsupportedAPI.descriptors.contains(where: { $0.name == "webRequestBlocking" && $0.blockingWhenRequired }))
        XCTAssertEqual(
            WebExtensionUnsupportedAPI.runtimeUnsupportedAPIIdentifiers.count,
            WebExtensionUnsupportedAPI.runtimeAPINames.count * 3
        )
        XCTAssertTrue(WebExtensionUnsupportedAPI.runtimeUnsupportedAPIIdentifiers.contains("chrome.sidePanel"))
        XCTAssertTrue(WebExtensionUnsupportedAPI.runtimeUnsupportedAPIIdentifiers.contains("browser.sidePanel"))
    }

    func testCompatibilityReportDeduplicatesSameCapabilityAcrossManifestFieldsAndPermissions() throws {
        let dir = try makeTempDirectory("manifest-dedup")
        defer { try? FileManager.default.removeItem(at: dir) }
        // 还原 Cookie-Editor v1.13.0 真实声明：同时出现顶层 side_panel、devtools_page 与权限 sidePanel
        let manifestJSON = """
        {
          "manifest_version": 3,
          "name": "Cookie-Editor",
          "version": "1.13.0",
          "permissions": ["cookies", "sidePanel", "tabs"],
          "side_panel": { "default_path": "interface/sidepanel/index.html" },
          "devtools_page": "interface/devtools/devtools.html",
          "action": { "default_popup": "interface/popup/cookie-list.html" }
        }
        """
        try Data(manifestJSON.utf8).write(to: dir.appendingPathComponent("manifest.json"))

        let manifest = try WebExtensionManifest.load(from: dir)
        XCTAssertEqual(manifest.compatibility.level, .partial)
        XCTAssertEqual(manifest.compatibility.unsupportedFeatures, ["sidePanel", "devtools"])
        XCTAssertEqual(manifest.compatibility.warnings.count, 2, "同能力（side_panel + sidePanel）必须合并为 1 条说明，不得重复膨胀")
    }

    // MARK: - 辅助

    private func makeTempDirectory(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func posixPermissions(of url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }
}
