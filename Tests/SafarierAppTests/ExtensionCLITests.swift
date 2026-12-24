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
        XCTAssertTrue(ManagerCLI.usage.contains("safarier ext add PATH [--global | --profile PROFILE_ID] [--force]"))
        XCTAssertTrue(ManagerCLI.usage.contains("safarier ext info NAME_OR_ID"))
        XCTAssertTrue(ManagerCLI.usage.contains("safarier ext enable NAME_OR_ID (--global | --profile PROFILE_ID)"))
        XCTAssertTrue(ManagerCLI.usage.contains("safarier ext disable NAME_OR_ID (--global | --profile PROFILE_ID)"))
        XCTAssertTrue(ManagerCLI.usage.contains("safarier ext remove NAME_OR_ID"))
        XCTAssertTrue(ManagerCLI.usage.contains("safarier ext userscripts list [--profile PROFILE_ID]"))
        XCTAssertTrue(ManagerCLI.usage.contains("safarier ext userscripts mode inherit|allowlist --profile PROFILE_ID"))
        XCTAssertTrue(ManagerCLI.usage.contains("safarier ext userscripts enable|disable FILENAME [--profile PROFILE_ID]"))
        XCTAssertFalse(ManagerCLI.usage.contains("safarier ext remove NAME\n"))
        XCTAssertFalse(ManagerCLI.usage.contains("ext 子命令支持 ext list"), "主用法模板不应残留末尾硬拼补丁")
        XCTAssertTrue(ManagerCLI.usage.contains("--global"))
        XCTAssertTrue(ManagerCLI.usage.contains("--force"))
        XCTAssertTrue(ManagerCLI.usage.contains("--bypass-system-proxy"))
        XCTAssertTrue(ManagerCLI.usage.contains("ext info"))
        XCTAssertTrue(ManagerCLI.usage.contains("ext userscripts"))
        XCTAssertTrue(ManagerCLI.usage.contains(".app"))
        XCTAssertTrue(ManagerCLI.usage.contains(".zip"))
        XCTAssertFalse(ManagerCLI.usage.contains(".crx"))
        XCTAssertFalse(ManagerCLI.usage.contains(".xpi"))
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

    func testProfileLookupByNameAndAmbiguityProtection() throws {
        let work = Profile(name: "工作环境", mode: .persistent)
        let test = Profile(name: "Test Env", mode: .persistent)
        try workspace.profiles.insert(work)
        try workspace.profiles.insert(test)

        let extDir = try makeExtensionFixture(name: "NameLookupExt", version: "1.0.0", manifestVersion: 3)
        // ext add / list / enable / disable 均支持直接传环境名称（含大小写不敏感）
        XCTAssertEqual(ManagerCLI.run(["ext", "add", extDir.path, "--profile", "工作环境"]), 0)
        XCTAssertEqual(ManagerCLI.run(["ext", "list", "--profile", "工作环境"]), 0)
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", "NameLookupExt", "--profile", "test env"]), 0)
        XCTAssertEqual(ManagerCLI.run(["ext", "disable", "NameLookupExt", "--profile", "工作环境"]), 0)

        let record = try XCTUnwrap(workspace.extensionRecords().first)
        XCTAssertEqual(record.enabledProfileIDs, [test.id])

        // 重名环境必须返回 64 拒绝歧义操作，改用 UUID 仍可精确生效
        let dupA = Profile(name: "重名环境", mode: .persistent)
        let dupB = Profile(name: "重名环境", mode: .persistent)
        try workspace.profiles.insert(dupA)
        try workspace.profiles.insert(dupB)
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", "NameLookupExt", "--profile", "重名环境"]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", "NameLookupExt", "--profile", dupA.id.uuidString]), 0)
        XCTAssertTrue(try workspace.enabledExtensions(for: dupA.id).contains(where: { $0.id == record.id }))

        // 统一 resolveProfile：支持前后空白裁剪、大小写不敏感匹配，并对 ext 与 agent 一致拦截重名歧义
        XCTAssertEqual(try ManagerCLI.resolveProfile(workspace, "  工作环境  ").id, work.id)
        XCTAssertEqual(try ManagerCLI.resolveProfile(workspace, "  test env\n").id, test.id)
        XCTAssertThrowsError(try ManagerCLI.resolveProfile(workspace, "   "))
        XCTAssertThrowsError(try ManagerCLI.resolveProfile(workspace, "重名环境")) { error in
            let message = (error as? CLIError)?.message ?? ""
            XCTAssertTrue(message.contains(dupA.id.uuidString))
            XCTAssertTrue(message.contains(dupB.id.uuidString))
        }
        XCTAssertEqual(ManagerCLI.run(["agent", "snapshot", "重名环境"]), 64, "agent 子命令必须复用统一 resolveProfile 的重名歧义保护")
    }

    func testAddExtensionSupportsGlobalAndForceFlags() throws {
        let profile = Profile(name: "重装环境", mode: .persistent)
        try workspace.profiles.insert(profile)

        let extDir = try makeExtensionFixture(name: "ForceGlobalExt", version: "1.0.0", manifestVersion: 3)
        // --global 与 --profile 互斥
        XCTAssertEqual(ManagerCLI.run(["ext", "add", extDir.path, "--global", "--profile", profile.name]), 64)
        XCTAssertTrue(try workspace.extensionRecords().isEmpty)

        // ext add --global 安装并设为全局启用
        XCTAssertEqual(ManagerCLI.run(["ext", "add", extDir.path, "--global"]), 0)
        let first = try XCTUnwrap(workspace.extensionRecords().first)
        XCTAssertTrue(first.isEnabledGlobally)
        let firstRevision = try XCTUnwrap(first.revision)

        // 不带 --force 同版本重装被拒绝
        XCTAssertEqual(ManagerCLI.run(["ext", "add", extDir.path]), 1)

        // 带 --force 允许同版本覆盖重装并生成新 revision，保持全局启用状态
        XCTAssertEqual(ManagerCLI.run(["ext", "add", extDir.path, "--force"]), 0)
        let second = try XCTUnwrap(workspace.extensionRecords().first)
        XCTAssertEqual(second.id, first.id)
        XCTAssertTrue(second.isEnabledGlobally)
        XCTAssertNotEqual(second.revision, firstRevision)
    }

    func testExtInfoOutputsMetadataCompatibilityAndResourceDirectory() throws {
        let profile = Profile(name: "体检环境", mode: .persistent)
        try workspace.profiles.insert(profile)

        let dir = fixturesRoot.appendingPathComponent("ext-info-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let manifest: [String: Any] = [
            "manifest_version": 3,
            "name": "Inspectable Ext",
            "version": "3.2.1",
            "description": "用于测试兼容性体检详情输出",
            "permissions": ["storage", "sidePanel"],
            "side_panel": ["default_path": "panel.html"],
            "action": ["default_popup": "popup.html"],
        ]
        try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted])
            .write(to: dir.appendingPathComponent("manifest.json"))

        XCTAssertEqual(ManagerCLI.run(["ext", "add", dir.path, "--profile", profile.name, "--consent", "allow"]), 0)
        XCTAssertEqual(ManagerCLI.run(["ext", "info", "Inspectable Ext"]), 0)
        XCTAssertEqual(ManagerCLI.run(["ext", "info", "NoSuchExt"]), 64)

        let record = try XCTUnwrap(workspace.extensionRecords().first)
        let lines = try ManagerCLI.extensionInfoLines(workspace, identifierOrName: "inspectable ext")
        let joined = lines.joined(separator: "\n")
        XCTAssertTrue(joined.contains("ID: \(record.id.uuidString)"))
        XCTAssertTrue(joined.contains("VERSION: 3.2.1"))
        XCTAssertTrue(joined.contains("REVISION: \(record.revision ?? "-")"))
        XCTAssertTrue(joined.contains("DIRECTORY: \(workspace.extensionResourceDirectory(for: record).path)"))
        XCTAssertTrue(joined.contains("DESCRIPTION: 用于测试兼容性体检详情输出"))
        XCTAssertTrue(joined.contains("COMPATIBILITY: partial"))
        XCTAssertTrue(joined.contains("UNSUPPORTED_FEATURES: sidePanel"))
        XCTAssertTrue(joined.contains("SCOPE: local (体检环境)"))
    }

    func testProfileCloneSyncsExtensionsAndUserscriptsConfig() throws {
        let source = Profile(name: "源环境", mode: .persistent)
        try workspace.profiles.insert(source)

        let extDir = try makeExtensionFixture(name: "CloneSyncExt", version: "1.0.0", manifestVersion: 3)
        XCTAssertEqual(ManagerCLI.run(["ext", "add", extDir.path, "--profile", source.name]), 0)

        let host = UserscriptsNativeHost(workspaceRoot: workspace.root)
        try host.setProfileMode(.allowlistOnly, for: source.id)
        try host.setScriptEnabled(true, filename: "keep.user.js", for: source.id)

        XCTAssertEqual(ManagerCLI.run(["profile", "clone", source.id.uuidString, "--name", "克隆环境"]), 0)
        let cloned = try XCTUnwrap(workspace.profiles.all().first(where: { $0.name == "克隆环境" }))

        XCTAssertEqual(try workspace.enabledExtensions(for: cloned.id).map(\.name), ["CloneSyncExt"])
        let clonedUS = host.profileConfig(for: cloned.id)
        XCTAssertEqual(clonedUS.mode, .allowlistOnly)
        XCTAssertEqual(clonedUS.enabledFilenames, ["keep.user.js"])
    }

    func testExtUserscriptsCLICommands() throws {
        let profileA = Profile(name: "脚本环境A", mode: .persistent)
        let profileB = Profile(name: "脚本环境B", mode: .persistent)
        try workspace.profiles.insert(profileA)
        try workspace.profiles.insert(profileB)

        let host = UserscriptsNativeHost(workspaceRoot: workspace.root)
        let scriptsDir = try host.currentScriptsDirectory()
        try """
        // ==UserScript==
        // @name Alpha Tool
        // @version 1.0.0
        // @match https://example.com/*
        // ==/UserScript==
        console.log('a');
        """.write(to: scriptsDir.appendingPathComponent("alpha.user.js"), atomically: true, encoding: .utf8)
        try """
        /* ==UserStyle==
        @name Beta Style
        @version 2.0.0
        @match https://example.com/*
        ==/UserStyle== */
        body {}
        """.write(to: scriptsDir.appendingPathComponent("beta.user.css"), atomically: true, encoding: .utf8)

        // list（全局与按环境名）
        XCTAssertEqual(ManagerCLI.run(["ext", "userscripts", "list"]), 0)
        XCTAssertEqual(ManagerCLI.run(["ext", "userscripts", "list", "--profile", "脚本环境A"]), 0)
        let initialTable = try ManagerCLI.userscriptsListTable(workspace, profileID: profileA.id)
        XCTAssertEqual(initialTable.mode, .inheritGlobal)
        XCTAssertEqual(initialTable.rows.count, 2)
        XCTAssertEqual(initialTable.rows[0][4], "enabled")

        // mode 切换为 allowlist 并仅启用 alpha.user.js
        XCTAssertEqual(ManagerCLI.run(["ext", "userscripts", "mode", "allowlist", "--profile", "脚本环境A"]), 0)
        XCTAssertEqual(host.profileConfig(for: profileA.id).mode, .allowlistOnly)
        XCTAssertFalse(host.isScriptEnabled("alpha.user.js", for: profileA.id))
        XCTAssertFalse(host.isScriptEnabled("beta.user.css", for: profileA.id))

        XCTAssertEqual(ManagerCLI.run(["ext", "userscripts", "enable", "alpha.user.js", "--profile", "脚本环境A"]), 0)
        XCTAssertTrue(host.isScriptEnabled("alpha.user.js", for: profileA.id))
        XCTAssertFalse(host.isScriptEnabled("beta.user.css", for: profileA.id))
        // 环境 B 不受影响
        XCTAssertTrue(host.isScriptEnabled("beta.user.css", for: profileB.id))

        let allowlistTable = try ManagerCLI.userscriptsListTable(workspace, profileID: profileA.id)
        XCTAssertEqual(allowlistTable.mode, .allowlistOnly)
        XCTAssertEqual(allowlistTable.rows[0][5], "allowlist")
        XCTAssertEqual(allowlistTable.rows[1][5], "excluded")

        // 禁用单脚本 & 切回 inherit
        XCTAssertEqual(ManagerCLI.run(["ext", "userscripts", "disable", "alpha.user.js", "--profile", profileA.id.uuidString]), 0)
        XCTAssertFalse(host.isScriptEnabled("alpha.user.js", for: profileA.id))
        XCTAssertEqual(ManagerCLI.run(["ext", "userscripts", "mode", "inherit", "--profile", "脚本环境A"]), 0)
        XCTAssertTrue(host.isScriptEnabled("alpha.user.js", for: profileA.id))

        // 全局禁用/启用脚本
        XCTAssertEqual(ManagerCLI.run(["ext", "userscripts", "disable", "beta.user.css"]), 0)
        XCTAssertFalse(host.isScriptEnabled("beta.user.css", for: nil))
        XCTAssertEqual(ManagerCLI.run(["ext", "userscripts", "enable", "beta.user.css"]), 0)
        XCTAssertTrue(host.isScriptEnabled("beta.user.css", for: nil))

        // 同步原生 Safari manifest.json 后，CLI 列表（全局与继承环境）必须反映原生禁用状态
        try #"{"disabled":["alpha.user.js"]}"#.write(
            to: scriptsDir.appendingPathComponent("manifest.json"),
            atomically: true,
            encoding: .utf8
        )
        let nativeSyncedGlobalTable = try ManagerCLI.userscriptsListTable(workspace, profileID: nil)
        let alphaGlobalRow = try XCTUnwrap(nativeSyncedGlobalTable.rows.first { $0[0] == "alpha.user.js" })
        XCTAssertEqual(alphaGlobalRow[4], "disabled")
        let nativeSyncedProfileTable = try ManagerCLI.userscriptsListTable(workspace, profileID: profileA.id)
        let alphaProfileRow = try XCTUnwrap(nativeSyncedProfileTable.rows.first { $0[0] == "alpha.user.js" })
        XCTAssertEqual(alphaProfileRow[4], "disabled")
        XCTAssertEqual(alphaProfileRow[5], "global")
        try? FileManager.default.removeItem(at: scriptsDir.appendingPathComponent("manifest.json"))

        // 参数校验错误返回 64
        XCTAssertEqual(ManagerCLI.run(["ext", "userscripts"]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "userscripts", "unknown"]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "userscripts", "mode", "invalid", "--profile", "脚本环境A"]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "userscripts", "mode", "allowlist"]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "userscripts", "enable", "missing.user.js"]), 64)
    }

    func testCLIConsentFlowForInitialEnableGlobalCoverExpansionAndLegacyUserscripts() throws {
        let profileA = Profile(name: "CLI 权限环境 A", mode: .persistent)
        let profileB = Profile(name: "CLI 权限环境 B", mode: .persistent)
        try workspace.profiles.insert(profileA)
        try workspace.profiles.insert(profileB)

        // 1. 声明了权限的新扩展：未传 --consent allow 时 ext add --profile 安装但拒绝启用
        let v1Dir = try makeExtensionFixture(
            name: "Consent CLI Ext",
            version: "1.0.0",
            manifestVersion: 3,
            permissions: ["storage", "tabs"],
            hostPermissions: ["https://a.example.com/*"]
        )
        XCTAssertEqual(ManagerCLI.run(["ext", "add", v1Dir.path, "--profile", profileA.name]), 64)
        let installed = try XCTUnwrap(workspace.extensionRecords().first { $0.name == "Consent CLI Ext" })
        XCTAssertFalse(installed.isEnabled(for: profileA.id))
        XCTAssertNil(installed.globalConsentFingerprint)
        XCTAssertTrue(installed.profileConsents.isEmpty)

        // 显式拒绝或冲突参数返回 64 且保持未启用
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", installed.id.uuidString, "--profile", profileA.name, "--consent", "deny"]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", installed.id.uuidString, "--profile", profileA.name, "--consent", "allow", "--allow-permissions", "no"]), 64)
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", installed.id.uuidString, "--profile", profileA.name, "--consent", "maybe"]), 64)
        XCTAssertFalse(try XCTUnwrap(workspace.extensionRecords().first { $0.id == installed.id }).isEnabled(for: profileA.id))

        // 2. 通过 --allow-permissions yes 单环境确认启用，写入 profileConsents
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", installed.id.uuidString, "--profile", profileA.name, "--allow-permissions", "yes"]), 0)
        let afterProfileA = try XCTUnwrap(workspace.extensionRecords().first { $0.id == installed.id })
        XCTAssertTrue(afterProfileA.isEnabled(for: profileA.id))
        XCTAssertNotNil(afterProfileA.profileConsents[profileA.id.uuidString])
        XCTAssertEqual(try workspace.evaluateExtensionConsent(for: afterProfileA, profile: profileA).status, .consented)

        // 3. 通过 --consent allow 全局启用，写入 globalConsentFingerprint 并覆盖所有继承环境
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", installed.id.uuidString, "--global", "--consent", "allow"]), 0)
        let afterGlobal = try XCTUnwrap(workspace.extensionRecords().first { $0.id == installed.id })
        XCTAssertTrue(afterGlobal.isEnabledGlobally)
        XCTAssertNotNil(afterGlobal.globalConsentFingerprint)
        XCTAssertEqual(try workspace.evaluateExtensionConsent(for: afterGlobal, profile: profileB).status, .consented)

        // 4. 升级到 v2（权限缩减）：无需重新确认
        let v2ReducedDir = try makeExtensionFixture(
            name: "Consent CLI Ext",
            version: "2.0.0",
            manifestVersion: 3,
            permissions: ["storage"],
            hostPermissions: ["https://a.example.com/*"]
        )
        XCTAssertEqual(ManagerCLI.run(["ext", "add", v2ReducedDir.path]), 0)
        let afterV2 = try XCTUnwrap(workspace.extensionRecords().first { $0.id == installed.id })
        XCTAssertEqual(try workspace.evaluateExtensionConsent(for: afterV2, scope: .global).status, .consented)

        // 5. 升级到 v3（权限扩张：新增 cookies 与新域名）：
        // ext add 完成文件升级但保留旧指纹不静默放行，ext info 显示待重新确认；不带 --consent allow 的 ext enable 必须拦截
        let v3ExpandedDir = try makeExtensionFixture(
            name: "Consent CLI Ext",
            version: "3.0.0",
            manifestVersion: 3,
            permissions: ["storage", "tabs", "cookies"],
            hostPermissions: ["https://a.example.com/*", "https://b.example.com/*"]
        )
        XCTAssertEqual(ManagerCLI.run(["ext", "add", v3ExpandedDir.path]), 0)
        let afterV3 = try XCTUnwrap(workspace.extensionRecords().first { $0.id == installed.id })
        let expandedEval = try workspace.evaluateExtensionConsent(for: afterV3, scope: .global)
        XCTAssertEqual(expandedEval.status, .needsConfirmation(reason: .permissionsExpanded))
        XCTAssertEqual(expandedEval.addedSummary.permissions, ["cookies"])
        XCTAssertEqual(expandedEval.addedSummary.hosts, ["https://b.example.com/*"])

        let infoLines = try ManagerCLI.extensionInfoLines(workspace, identifierOrName: installed.id.uuidString)
        XCTAssertTrue(infoLines.contains { $0.contains("CONSENT: needs-reconfirmation (global)") })
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", installed.id.uuidString, "--global"]), 64)

        // 显式重新确认后恢复 .consented，覆盖所有继承环境
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", installed.id.uuidString, "--global", "--consent", "allow"]), 0)
        let afterReconfirm = try XCTUnwrap(workspace.extensionRecords().first { $0.id == installed.id })
        XCTAssertEqual(try workspace.evaluateExtensionConsent(for: afterReconfirm, scope: .global).status, .consented)
        XCTAssertEqual(try workspace.evaluateExtensionConsent(for: afterReconfirm, profile: profileB).status, .consented)

        // 6. 存量已启用 Userscripts 扩展（无 consent 记录）平稳继承放行，不打断 CLI 重新启用
        let userscriptsDir = try makeExtensionFixture(
            name: "Userscripts",
            version: "4.8.6",
            manifestVersion: 3,
            permissions: ["nativeMessaging", "storage"],
            hostPermissions: ["<all_urls>"]
        )
        let legacyUserscripts = try workspace.importOrUpgradeExtension(from: userscriptsDir).record
        try workspace.setGlobalExtension(legacyUserscripts.id, enabled: true)
        let reloadedLegacy = try XCTUnwrap(workspace.extensionRecords().first { $0.id == legacyUserscripts.id })
        XCTAssertNil(reloadedLegacy.globalConsentFingerprint)
        XCTAssertEqual(try workspace.evaluateExtensionConsent(for: reloadedLegacy, profile: profileA).status, .legacyInherited)
        XCTAssertEqual(ManagerCLI.run(["ext", "enable", legacyUserscripts.id.uuidString, "--global"]), 0)
    }

    func testCLIProfileCreateAndCloneMarkPersistentDerivedIdentityPreservingLegacy() throws {
        // 1. 存量老持久环境（升级前已存在、未写入注册表）：必须保持 .legacyRecordID
        let legacyProfile = Profile(name: "存量老环境", mode: .persistent)
        try workspace.profiles.insert(legacyProfile)
        XCTAssertEqual(workspace.extensionIdentityPolicy(for: legacyProfile), .legacyRecordID)

        // 2. CLI profile create 新建持久环境：自动获得 .derivedPerProfile
        XCTAssertEqual(ManagerCLI.run(["profile", "create", "--name", "新建持久环境"]), 0)
        let createdPersistent = try XCTUnwrap(workspace.profiles.all().first { $0.name == "新建持久环境" })
        XCTAssertEqual(createdPersistent.mode, .persistent)
        XCTAssertEqual(workspace.extensionIdentityPolicy(for: createdPersistent), .derivedPerProfile)

        // 3. CLI profile create 新建临时无痕环境：保持 .ephemeralRandom 且不写入持久派生集
        XCTAssertEqual(ManagerCLI.run(["profile", "create", "--name", "新建临时环境", "--mode", "ephemeral"]), 0)
        let createdEphemeral = try XCTUnwrap(workspace.profiles.all().first { $0.name == "新建临时环境" })
        XCTAssertEqual(createdEphemeral.mode, .ephemeral)
        XCTAssertEqual(workspace.extensionIdentityPolicy(for: createdEphemeral), .ephemeralRandom)
        XCTAssertFalse(try workspace.extensionIdentityRegistry().derivedPersistentProfileIDs.contains(createdEphemeral.id))

        // 4. CLI profile clone 克隆存量老持久环境：克隆得到的新持久环境自动标记 .derivedPerProfile，老环境纹丝不动
        XCTAssertEqual(ManagerCLI.run(["profile", "clone", legacyProfile.id.uuidString, "--name", "克隆自老环境"]), 0)
        let clonedPersistent = try XCTUnwrap(workspace.profiles.all().first { $0.name == "克隆自老环境" })
        XCTAssertEqual(clonedPersistent.mode, .persistent)
        XCTAssertEqual(workspace.extensionIdentityPolicy(for: clonedPersistent), .derivedPerProfile)
        XCTAssertEqual(workspace.extensionIdentityPolicy(for: legacyProfile), .legacyRecordID, "绝不可改动存量老持久环境的身份策略")

        // 5. CLI profile clone 克隆临时环境：保持 .ephemeralRandom 且不污染 derivedPersistentProfileIDs
        XCTAssertEqual(ManagerCLI.run(["profile", "clone", createdEphemeral.id.uuidString, "--name", "克隆自临时环境"]), 0)
        let clonedEphemeral = try XCTUnwrap(workspace.profiles.all().first { $0.name == "克隆自临时环境" })
        XCTAssertEqual(clonedEphemeral.mode, .ephemeral)
        XCTAssertEqual(workspace.extensionIdentityPolicy(for: clonedEphemeral), .ephemeralRandom)
        XCTAssertFalse(try workspace.extensionIdentityRegistry().derivedPersistentProfileIDs.contains(clonedEphemeral.id))
    }

    // MARK: - Helpers

    private func makeExtensionFixture(
        name: String,
        version: String,
        manifestVersion: Int,
        permissions: [String] = [],
        hostPermissions: [String] = []
    ) throws -> URL {
        let dir = fixturesRoot.appendingPathComponent("ext-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var manifest: [String: Any] = [
            "manifest_version": manifestVersion,
            "name": name,
            "version": version,
        ]
        if !permissions.isEmpty { manifest["permissions"] = permissions }
        if !hostPermissions.isEmpty { manifest["host_permissions"] = hostPermissions }
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted])
        try data.write(to: dir.appendingPathComponent("manifest.json"))
        return dir
    }
}
