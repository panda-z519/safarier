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
