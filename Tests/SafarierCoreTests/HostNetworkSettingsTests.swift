import Foundation
import XCTest
@testable import SafarierCore

final class HostNetworkSettingsTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-host-network-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testMissingFileReturnsDefaultBypassPolicyWithoutCreatingFile() throws {
        let workspace = SafarierWorkspace(root: tempDir)
        let loaded = try workspace.networkSettings.load()
        XCTAssertEqual(loaded, HostNetworkSettings(version: 1, hostVPNPolicy: .bypassWhenTunnelActive))
        XCTAssertEqual(workspace.hostVPNPolicy, .bypassWhenTunnelActive)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.networkSettings.fileURL.path))
    }

    func testSaveAndReloadPersistsPolicyWithPrivatePermissions() throws {
        let workspace = SafarierWorkspace(root: tempDir)
        let updated = try workspace.networkSettings.setHostVPNPolicy(.allowRelay)
        XCTAssertEqual(updated.hostVPNPolicy, .allowRelay)

        // 模拟另一进程使用同一工作区目录读取
        let anotherProcessWorkspace = SafarierWorkspace(root: tempDir)
        XCTAssertEqual(try anotherProcessWorkspace.networkSettings.load().hostVPNPolicy, .allowRelay)
        XCTAssertEqual(anotherProcessWorkspace.hostVPNPolicy, .allowRelay)

        let attrs = try FileManager.default.attributesOfItem(atPath: workspace.networkSettings.fileURL.path)
        let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(mode, 0o600)

        // 切回自动绕过
        try anotherProcessWorkspace.networkSettings.setHostVPNPolicy(.bypassWhenTunnelActive)
        XCTAssertEqual(try workspace.networkSettings.load().hostVPNPolicy, .bypassWhenTunnelActive)
    }

    func testPartialJSONDefaultsMissingPolicyToBypass() throws {
        let workspace = SafarierWorkspace(root: tempDir)
        try Data("{}".utf8).write(to: workspace.networkSettings.fileURL)
        let loaded = try workspace.networkSettings.load()
        XCTAssertEqual(loaded.hostVPNPolicy, .bypassWhenTunnelActive)
    }

    func testCorruptedOrFutureVersionJSONThrowsAndDoesNotOverwrite() throws {
        let workspace = SafarierWorkspace(root: tempDir)
        let broken = Data("{not-valid-json".utf8)
        try broken.write(to: workspace.networkSettings.fileURL)
        XCTAssertThrowsError(try workspace.networkSettings.load())
        XCTAssertEqual(workspace.hostVPNPolicy, .bypassWhenTunnelActive)
        XCTAssertEqual(try Data(contentsOf: workspace.networkSettings.fileURL), broken)

        let future = Data(#"{"version":99,"hostVPNPolicy":"allow_relay"}"#.utf8)
        try future.write(to: workspace.networkSettings.fileURL)
        XCTAssertThrowsError(try workspace.networkSettings.load()) { error in
            XCTAssertEqual(error as? HostNetworkSettingsStoreError, .unsupportedVersion(99))
        }
    }
}
