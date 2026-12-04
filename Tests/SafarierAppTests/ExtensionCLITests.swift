import XCTest
import SafarierCore
@testable import Safarier

/// 命令行扩展管理闭环测试（对应验收场景 S11：`ext add/list/enable/disable/remove` 及参数校验）。
@MainActor
final class ExtensionCLITests: XCTestCase {
    private var root: URL!
    private var fixturesRoot: URL!
    private var previousHome: String?
    private var workspace: SafarierWorkspace { SafarierWorkspace(root: root) }

    override func setUpWithError() throws {
        let temp = FileManager.default.temporaryDirectory
        root = temp.appendingPathComponent("ext-cli-home-\(UUID().uuidString)", isDirectory: true)
        fixturesRoot = temp.appendingPathComponent("ext-cli-fixtures-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fixturesRoot, withIntermediateDirectories: true)
        previousHome = ProcessInfo.processInfo.environment["SAFARIER_HOME"]
        setenv("SAFARIER_HOME", root.path, 1)
    }

    override func tearDownWithError() throws {
        if let previousHome {
            setenv("SAFARIER_HOME", previousHome, 1)
        } else {
            unsetenv("SAFARIER_HOME")
        }
        if let root { try? FileManager.default.removeItem(at: root) }
        if let fixturesRoot { try? FileManager.default.removeItem(at: fixturesRoot) }
    }

    func testAddListEnableDisableAndRemoveByName() throws {
        let profileA = Profile(name: "工作环境", mode: .persistent)
        let profileB = Profile(name: "测试环境", mode: .persistent)
        try workspace.profiles.insert(profileA)
        try workspace.profiles.insert(profileB)

        // 空列表场景
        XCTAssertEqual(ManagerCLI.run(["ext", "list"]), 0)
        XCTAssertEqual(ManagerCLI.run(["ext", "list", "--profile", profileA.id.uuidString]), 0)
        XCTAssertTrue(try ManagerCLI.extensionListTable(workspace).rows.isEmpty)

        // 导入两个扩展：一个仅导入，一个导入并直接启用到 profileA
        let extAlphaDir = try makeExtensionFixture(name: "Alpha Helper", version: "1.2.0", manifestVersion: 3)
        let extBetaDir = try makeExtensionFixture(name: "Beta Filter", version: "2.0.1", manifestVersion: 2)

        XCTAssertEqual(ManagerCLI.run(["ext", "add", extAlphaDir.path]), 0)
        XCTAssertEqual(ManagerCLI.run(["ext", "add", extBetaDir.path, "--profile", profileA.id.uuidString]), 0)

        let installed = try workspace.extensionRecords()
        XCTAssertEqual(installed.count, 2)
        let alpha = try XCTUnwrap(installed.first { $0.name == "Alpha Helper" })
        let beta = try XCTUnwrap(installed.first { $0.name == "Beta Filter" })
        XCTAssertTrue(alpha.enabledProfileIDs.isEmpty)
        XCTAssertEqual(beta.enabledProfileIDs, [profileA.id])

        // 校验默认 ext list 表格内容
        XCTAssertEqual(ManagerCLI.run(["ext", "list"]), 0)
        let defaultTable = try ManagerCLI.extensionListTable(workspace)
        XCTAssertEqual(defaultTable.header, ["ID", "NAME", "VERSION", "MANIFEST", "SCOPE", "PROFILES"])
        XCTAssertEqual(defaultTable.rows, [
            [alpha.id.uuidString, "Alpha Helper", "1.2.0", "3", "local", "0"],
            [beta.id.uuidString, "Beta Filter", "2.0.1", "2", "local", "1"],
        ])

        // 校验带 --profile 的 ext list 表格内容
        XCTAssertEqual(ManagerCLI.run(["ext", "list", "--profile", profileA.id.uuidString]), 0)
        let profileATable = try ManagerCLI.extensionListTable(workspace, profileID: profileA.id)
        XCTAssertEqual(profileATable.header, ["ID", "NAME", "VERSION", "MANIFEST", "SCOPE", "ENABLED", "PROFILES"])
        XCTAssertEqual(profileATable.rows, [
            [alpha.id.uuidString, "Alpha Helper", "1.2.0", "3", "local", "disabled", "0"],
            [beta.id.uuidString, "Beta Filter", "2.0.1", "2", "local", "enabled", "1"],
        ])

        // 按名称（忽略大小写）在 profileA 与 profileB 上启用 Alpha Helper
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", "alpha helper", "--profile", profileA.id.uuidString]), 0)
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", "Alpha Helper", "--profile", profileB.id.uuidString]), 0)
        XCTAssertEqual(
            try workspace.extensionRecords().first { $0.id == alpha.id }?.enabledProfileIDs,
            Set([profileA.id, profileB.id])
        )

        // 在 profileA 停用 Alpha Helper，不影响 profileB
        XCTAssertEqual(ManagerCLI.run(["ext", "disable", "ALPHA HELPER", "--profile", profileA.id.uuidString]), 0)
        XCTAssertEqual(
            try workspace.extensionRecords().first { $0.id == alpha.id }?.enabledProfileIDs,
            Set([profileB.id])
        )

        // 确认带 --profile 的列表反映最新启用状态
        let afterToggle = try ManagerCLI.extensionListTable(workspace, profileID: profileA.id)
        XCTAssertEqual(afterToggle.rows[0][4], "local")
        XCTAssertEqual(afterToggle.rows[0][5], "disabled")
        XCTAssertEqual(afterToggle.rows[0][6], "1")
        XCTAssertEqual(afterToggle.rows[1][4], "local")
        XCTAssertEqual(afterToggle.rows[1][5], "enabled")

        // 按名称（忽略大小写）删除 Alpha Helper，并确认磁盘资源目录已清理
        let alphaStorageDir = workspace.extensionsDirectory.appendingPathComponent(alpha.id.uuidString, isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: alphaStorageDir.path))
        XCTAssertEqual(ManagerCLI.run(["ext", "remove", "alpha helper"]), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: alphaStorageDir.path))
        XCTAssertEqual(try workspace.extensionRecords().map(\.id), [beta.id])
    }

    func testEnableDisableAndRemoveByUUID() throws {
        let profile = Profile(name: "UUID 测试环境", mode: .persistent)
        try workspace.profiles.insert(profile)

        let extDir = try makeExtensionFixture(name: "UUID Target", version: "0.9.0", manifestVersion: 3)
        XCTAssertEqual(ManagerCLI.run(["ext", "add", extDir.path]), 0)
        let record = try XCTUnwrap(workspace.extensionRecords().first)

        // 按小写 UUID 启用
        XCTAssertEqual(
            ManagerCLI.run(["ext", "enable", record.id.uuidString.lowercased(), "--profile", profile.id.uuidString]),
            0
        )
        XCTAssertEqual(try workspace.enabledExtensions(for: profile.id).map(\.id), [record.id])

        // 按标准 UUID 停用
        XCTAssertEqual(
            ManagerCLI.run(["ext", "disable", record.id.uuidString, "--profile", profile.id.uuidString]),
            0
        )
        XCTAssertTrue(try workspace.enabledExtensions(for: profile.id).isEmpty)

        // 按 UUID 删除
        let storageDir = workspace.extensionsDirectory.appendingPathComponent(record.id.uuidString, isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: storageDir.path))
        XCTAssertEqual(ManagerCLI.run(["ext", "remove", record.id.uuidString]), 0)
        XCTAssertTrue(try workspace.extensionRecords().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: storageDir.path))
    }

    func testInvalidArgumentsAndMissingResourcesReturnExitCode64() throws {
        let profile = Profile(name: "校验环境", mode: .persistent)
        try workspace.profiles.insert(profile)
        let extDir = try makeExtensionFixture(name: "Guard Ext", version: "1.0.0", manifestVersion: 3)

        let missingProfileID = UUID().uuidString
        let missingExtensionID = UUID().uuidString

        // ext add 传入非法或不存在的 --profile 返回 64 且不应残留扩展记录
        XCTAssertEqual(ManagerCLI.run(["ext", "add", extDir.path, "--profile", "not-a-uuid"]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "add", extDir.path, "--profile", missingProfileID]), 64)
        XCTAssertTrue(try workspace.extensionRecords().isEmpty, "参数校验失败时不应写入扩展记录")

        // 先正常安装扩展，便于测试 enable/disable/list/remove 错误分支
        XCTAssertEqual(ManagerCLI.run(["ext", "add", extDir.path]), 0)
        let record = try XCTUnwrap(workspace.extensionRecords().first)

        // 缺少位置参数、缺少作用域参数，或同时传入 --global 与 --profile
        XCTAssertEqual(ManagerCLI.run(["ext", "enable"]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", "--global"]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", record.name]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", record.name, "--global", "--profile", profile.id.uuidString]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", record.id.uuidString, "--profile", profile.id.uuidString, "--global"]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "disable"]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "disable", "--global"]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "disable", record.name]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "disable", record.name, "--global", "--profile", profile.id.uuidString]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "disable", record.id.uuidString, "--profile", profile.id.uuidString, "--global"]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "remove"]), 64)

        // 非法 --profile UUID
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", record.name, "--profile", "invalid-uuid"]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "disable", record.id.uuidString, "--profile", "invalid-uuid"]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "list", "--profile", "invalid-uuid"]), 64)

        // 找不到目标 profile
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", record.name, "--profile", missingProfileID]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "disable", record.id.uuidString, "--profile", missingProfileID]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "list", "--profile", missingProfileID]), 64)

        // 找不到目标扩展（按名称或按 UUID）
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", "NoSuchExtension", "--profile", profile.id.uuidString]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", missingExtensionID, "--profile", profile.id.uuidString]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", "NoSuchExtension", "--global"]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", missingExtensionID, "--global"]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "disable", "NoSuchExtension", "--profile", profile.id.uuidString]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "disable", missingExtensionID, "--profile", profile.id.uuidString]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "disable", "NoSuchExtension", "--global"]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "disable", missingExtensionID, "--global"]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "remove", "NoSuchExtension"]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "remove", missingExtensionID]), 64)

        // 确认上述错误均未破坏已安装扩展状态
        let afterErrors = try workspace.extensionRecords()
        XCTAssertEqual(afterErrors.count, 1)
        XCTAssertEqual(afterErrors.first?.id, record.id)
        XCTAssertEqual(afterErrors.first?.isEnabledGlobally, false)
        XCTAssertTrue(afterErrors.first?.enabledProfileIDs.isEmpty == true)
        XCTAssertTrue(afterErrors.first?.disabledProfileIDs.isEmpty == true)
    }

    func testGlobalScopeEnableOverrideRestoreAndDisableFlow() throws {
        let profileA = Profile(name: "环境 A", mode: .persistent)
        let profileB = Profile(name: "环境 B", mode: .persistent)
        try workspace.profiles.insert(profileA)
        try workspace.profiles.insert(profileB)

        let extDir = try makeExtensionFixture(name: "Global Guard", version: "1.0.0", manifestVersion: 3)
        XCTAssertEqual(ManagerCLI.run(["ext", "add", extDir.path, "--profile", profileB.id.uuidString]), 0)
        let record = try XCTUnwrap(workspace.extensionRecords().first)

        // 1. 设为全局扩展（支持按名称或 UUID）
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", "global guard", "--global"]), 0)
        let afterGlobalEnable = try XCTUnwrap(workspace.extensionRecords().first { $0.id == record.id })
        XCTAssertTrue(afterGlobalEnable.isEnabledGlobally)
        XCTAssertTrue(afterGlobalEnable.disabledProfileIDs.isEmpty)

        // 不带 --profile 的列表应展示 global 与 all
        let globalTable = try ManagerCLI.extensionListTable(workspace)
        XCTAssertEqual(globalTable.header, ["ID", "NAME", "VERSION", "MANIFEST", "SCOPE", "PROFILES"])
        XCTAssertEqual(globalTable.rows, [
            [record.id.uuidString, "Global Guard", "1.0.0", "3", "global", "all"],
        ])

        // 两个环境均继承全局启用（global-on）
        let tableAOn = try ManagerCLI.extensionListTable(workspace, profileID: profileA.id)
        XCTAssertEqual(tableAOn.header, ["ID", "NAME", "VERSION", "MANIFEST", "SCOPE", "ENABLED", "PROFILES"])
        XCTAssertEqual(tableAOn.rows, [
            [record.id.uuidString, "Global Guard", "1.0.0", "3", "global", "global-on", "all"],
        ])
        let tableBOn = try ManagerCLI.extensionListTable(workspace, profileID: profileB.id)
        XCTAssertEqual(tableBOn.rows, [
            [record.id.uuidString, "Global Guard", "1.0.0", "3", "global", "global-on", "all"],
        ])
        XCTAssertEqual(try workspace.enabledExtensions(for: profileA.id).map(\.id), [record.id])
        XCTAssertEqual(try workspace.enabledExtensions(for: profileB.id).map(\.id), [record.id])

        // 2. 仅在 profileA 单独禁用该全局扩展：profileA 为 global-off，profileB 保持 global-on
        XCTAssertEqual(ManagerCLI.run(["ext", "disable", record.id.uuidString, "--profile", profileA.id.uuidString]), 0)
        let afterProfileADisable = try XCTUnwrap(workspace.extensionRecords().first { $0.id == record.id })
        XCTAssertTrue(afterProfileADisable.isEnabledGlobally)
        XCTAssertEqual(afterProfileADisable.disabledProfileIDs, [profileA.id])
        XCTAssertTrue(try workspace.enabledExtensions(for: profileA.id).isEmpty)
        XCTAssertEqual(try workspace.enabledExtensions(for: profileB.id).map(\.id), [record.id])

        let overrideDefaultTable = try ManagerCLI.extensionListTable(workspace)
        XCTAssertEqual(overrideDefaultTable.rows, [
            [record.id.uuidString, "Global Guard", "1.0.0", "3", "global", "all (-1)"],
        ])
        let tableAOff = try ManagerCLI.extensionListTable(workspace, profileID: profileA.id)
        XCTAssertEqual(tableAOff.rows, [
            [record.id.uuidString, "Global Guard", "1.0.0", "3", "global", "global-off", "all (-1)"],
        ])
        let tableBStillOn = try ManagerCLI.extensionListTable(workspace, profileID: profileB.id)
        XCTAssertEqual(tableBStillOn.rows, [
            [record.id.uuidString, "Global Guard", "1.0.0", "3", "global", "global-on", "all (-1)"],
        ])

        // 3. 在 profileA 重新启用以恢复继承全局（global-on）
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", "Global Guard", "--profile", profileA.id.uuidString]), 0)
        let afterProfileARestore = try XCTUnwrap(workspace.extensionRecords().first { $0.id == record.id })
        XCTAssertTrue(afterProfileARestore.isEnabledGlobally)
        XCTAssertTrue(afterProfileARestore.disabledProfileIDs.isEmpty)
        XCTAssertEqual(try workspace.enabledExtensions(for: profileA.id).map(\.id), [record.id])

        let tableARestored = try ManagerCLI.extensionListTable(workspace, profileID: profileA.id)
        XCTAssertEqual(tableARestored.rows, [
            [record.id.uuidString, "Global Guard", "1.0.0", "3", "global", "global-on", "all"],
        ])

        // 4. 再次在 profileA 单独禁用后关闭全局开关：必须退回 local 并清空所有单环境禁用覆盖记录
        XCTAssertEqual(ManagerCLI.run(["ext", "disable", record.name, "--profile", profileA.id.uuidString]), 0)
        XCTAssertEqual(ManagerCLI.run(["ext", "disable", record.id.uuidString, "--global"]), 0)
        let afterGlobalDisable = try XCTUnwrap(workspace.extensionRecords().first { $0.id == record.id })
        XCTAssertFalse(afterGlobalDisable.isEnabledGlobally)
        XCTAssertTrue(afterGlobalDisable.disabledProfileIDs.isEmpty, "取消全局启用时必须清空单环境禁用覆盖记录")
        XCTAssertEqual(afterGlobalDisable.enabledProfileIDs, [profileB.id])

        let localTable = try ManagerCLI.extensionListTable(workspace)
        XCTAssertEqual(localTable.rows, [
            [record.id.uuidString, "Global Guard", "1.0.0", "3", "local", "1"],
        ])
        let tableALocal = try ManagerCLI.extensionListTable(workspace, profileID: profileA.id)
        XCTAssertEqual(tableALocal.rows, [
            [record.id.uuidString, "Global Guard", "1.0.0", "3", "local", "disabled", "1"],
        ])
        let tableBLocal = try ManagerCLI.extensionListTable(workspace, profileID: profileB.id)
        XCTAssertEqual(tableBLocal.rows, [
            [record.id.uuidString, "Global Guard", "1.0.0", "3", "local", "enabled", "1"],
        ])
    }

    func testUsageDocumentsNewExtensionCommands() {
        XCTAssertTrue(ManagerCLI.usage.contains("safarier ext list [--profile PROFILE_ID]"))
        XCTAssertTrue(ManagerCLI.usage.contains("safarier ext enable NAME_OR_ID (--global | --profile PROFILE_ID)"))
        XCTAssertTrue(ManagerCLI.usage.contains("safarier ext disable NAME_OR_ID (--global | --profile PROFILE_ID)"))
        XCTAssertTrue(ManagerCLI.usage.contains("safarier ext remove NAME_OR_ID"))
        XCTAssertFalse(ManagerCLI.usage.contains("safarier ext remove NAME\n"))
        XCTAssertTrue(ManagerCLI.usage.contains("--global"))
        XCTAssertTrue(ManagerCLI.usage.contains(".app"))
    }

    func testAddExtensionUpgradesInPlacePreservingScopeAndRejectsDowngradeOrDuplicate() throws {
        let profile = Profile(name: "升级环境", mode: .persistent)
        try workspace.profiles.insert(profile)

        let v1Dir = try makeExtensionFixture(name: "UpgradeableExt", version: "1.0.0", manifestVersion: 3)
        let v2Dir = try makeExtensionFixture(name: "UpgradeableExt", version: "2.0.0", manifestVersion: 3)

        XCTAssertEqual(ManagerCLI.run(["ext", "add", v1Dir.path, "--profile", profile.id.uuidString]), 0)
        let installedV1 = try XCTUnwrap(workspace.extensionRecords().first)
        XCTAssertEqual(installedV1.version, "1.0.0")
        XCTAssertEqual(installedV1.enabledProfileIDs, [profile.id])

        // 同版本再次安装被拒绝
        XCTAssertEqual(ManagerCLI.run(["ext", "add", v1Dir.path]), 1)

        // 更高版本执行原地升级，保留原 UUID 与启用环境集合
        XCTAssertEqual(ManagerCLI.run(["ext", "add", v2Dir.path]), 0)
        let afterUpgrade = try workspace.extensionRecords()
        XCTAssertEqual(afterUpgrade.count, 1)
        let upgraded = try XCTUnwrap(afterUpgrade.first)
        XCTAssertEqual(upgraded.id, installedV1.id)
        XCTAssertEqual(upgraded.version, "2.0.0")
        XCTAssertEqual(upgraded.enabledProfileIDs, [profile.id])

        // 降级到 v1 被拒绝，记录保持 v2 不变
        XCTAssertEqual(ManagerCLI.run(["ext", "add", v1Dir.path]), 1)
        XCTAssertEqual(try workspace.extensionRecords().first?.version, "2.0.0")
    }

    func testAmbiguousSameNameExtensionsRejectNameOperationsAndAllowExactUUID() throws {
        let profile = Profile(name: "多版本环境", mode: .persistent)
        try workspace.profiles.insert(profile)

        // 预置两条历史遗留同名不同版本记录，验证歧义拦截与 UUID 精确操作
        let v1 = SafarierExtensionRecord(name: "SameNameExt", version: "1.0.0", manifestVersion: 3)
        let v2 = SafarierExtensionRecord(name: "SameNameExt", version: "2.0.0", manifestVersion: 3)
        try JSONDocumentStore<SafarierExtensionRecord>(fileURL: workspace.extensionsStoreURL).save([v1, v2])
        try FileManager.default.createDirectory(at: workspace.extensionResourceURL(for: v1.id), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workspace.extensionResourceURL(for: v2.id), withIntermediateDirectories: true)

        // 按名称查找必须抛出含候选 UUID 与版本号的歧义错误
        XCTAssertThrowsError(try ManagerCLI.resolveExtension(workspace, "SameNameExt")) { error in
            let message = (error as? CLIError)?.message ?? ""
            XCTAssertTrue(message.contains(v1.id.uuidString))
            XCTAssertTrue(message.contains(v2.id.uuidString))
            XCTAssertTrue(message.contains("v1.0.0"))
            XCTAssertTrue(message.contains("v2.0.0"))
        }

        // CLI 按名称执行 remove/enable/disable 一律拒绝（退出码 64），两条记录均完好
        XCTAssertEqual(ManagerCLI.run(["ext", "remove", "SameNameExt"]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", "SameNameExt", "--profile", profile.id.uuidString]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "disable", "SameNameExt", "--global"]), 64)
        XCTAssertEqual(try workspace.extensionRecords().count, 2)

        // 按 v2 UUID 删除时必须只删 v2，完整保留 v1 记录与资源目录
        XCTAssertEqual(ManagerCLI.run(["ext", "remove", v2.id.uuidString]), 0)
        let afterCLIRemove = try workspace.extensionRecords()
        XCTAssertEqual(afterCLIRemove.map(\.id), [v1.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.extensionResourceURL(for: v1.id).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.extensionResourceURL(for: v2.id).path))

        // 仅剩 v1 后，ManagerModel 启停与删除正常工作
        let model = ManagerModel(workspace: workspace)
        let remaining = try XCTUnwrap(model.extensions.first(where: { $0.id == v1.id }))
        model.setExtension(remaining, enabled: true, for: profile.id)
        XCTAssertTrue(model.isExtensionEnabled(remaining, for: profile.id))
        model.removeExtension(remaining)
        XCTAssertTrue(model.extensions.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.extensionResourceURL(for: v1.id).path))
    }

    // MARK: - Helpers

    private func makeExtensionFixture(name: String, version: String, manifestVersion: Int) throws -> URL {
        let dir = fixturesRoot.appendingPathComponent("ext-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let manifest: [String: Any] = [
            "manifest_version": manifestVersion,
            "name": name,
            "version": version,
        ]
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted])
        try data.write(to: dir.appendingPathComponent("manifest.json"))
        return dir
    }
}
