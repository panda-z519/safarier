import Foundation
import SafarierCore

extension ManagerCLI {
    // MARK: - extensions

    /// 构造扩展列表表格（供 `ext list` 打印与单元测试复用）。
    static func extensionListTable(
        _ workspace: SafarierWorkspace,
        profileID: UUID? = nil
    ) throws -> (header: [String], rows: [[String]]) {
        let records = try workspace.extensionRecords()
        let ignoreGlobal = profileID.flatMap { (try? workspace.profiles.record(id: $0))?.ignoreGlobalExtensions } ?? false
        let header = profileID != nil
            ? ["ID", "NAME", "VERSION", "MANIFEST", "SCOPE", "ENABLED", "PROFILES"]
            : ["ID", "NAME", "VERSION", "MANIFEST", "SCOPE", "PROFILES"]
        let rows = records.map { record -> [String] in
            var row = [
                record.id.uuidString,
                record.name,
                record.version,
                SafarierExtensionRecord.formatManifestVersion(record.manifestVersion),
                extensionScopeLabel(record),
            ]
            if let profileID {
                if ignoreGlobal && record.isEnabledGlobally {
                    row.append("global-ignored")
                } else {
                    row.append(extensionProfileEnabledLabel(record.scopeState(for: profileID, ignoreGlobal: ignoreGlobal)))
                }
            }
            row.append(extensionProfilesSummary(record))
            return row
        }
        return (header, rows)
    }

    private static func extensionScopeLabel(_ record: SafarierExtensionRecord) -> String {
        record.isEnabledGlobally ? "global" : "local"
    }

    private static func extensionProfilesSummary(_ record: SafarierExtensionRecord) -> String {
        if record.isEnabledGlobally {
            let disabledCount = record.disabledProfileIDs.count
            return disabledCount == 0 ? "all" : "all (-\(disabledCount))"
        }
        return String(record.enabledProfileIDs.count)
    }

    private static func extensionProfileEnabledLabel(_ state: ExtensionProfileScopeState) -> String {
        switch state {
        case .globalInherited: return "global-on"
        case .globalDisabledForProfile: return "global-off"
        case .profileEnabled: return "enabled"
        case .disabled: return "disabled"
        }
    }

    /// 按扩展 UUID 或名称（优先精确匹配，其次忽略大小写）查找已安装扩展；遇到重名歧义时列出候选版本与 UUID 拒绝盲目操作。
    static func resolveExtension(_ workspace: SafarierWorkspace, _ identifierOrName: String) throws -> SafarierExtensionRecord {
        switch try workspace.lookupExtension(matching: identifierOrName) {
        case .exact(let record):
            return record
        case .ambiguous(let records):
            let candidates = records
                .map { "\($0.name) \(ExtensionVersion.displayString($0.version)) (\($0.id.uuidString))" }
                .joined(separator: "\n  ")
            throw CLIError(L10n.text("找到多个同名扩展「%@」，请改用 UUID 指定：\n  %@", identifierOrName, candidates))
        case .notFound:
            throw CLIError(L10n.text("找不到扩展：%@。", identifierOrName))
        }
    }

    static func listExtensions(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let targetProfile = try args.value("--profile").map {
            try resolveProfile(workspace, $0, emptyError: L10n.text("--profile 不能为空"))
        }
        let table = try extensionListTable(workspace, profileID: targetProfile?.id)
        printTable(table.header, table.rows)
        return 0
    }

    static func addExtension(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let path = try args.positional(0, name: "PATH")
        let isGlobal = args.flag("--global")
        let force = args.flag("--force")
        let rawProfile = args.value("--profile")
        if isGlobal, rawProfile != nil {
            throw CLIError(L10n.text("--global 与 --profile 不能同时使用"))
        }
        let targetProfile = try rawProfile.map {
            try resolveProfile(workspace, $0, emptyError: L10n.text("--profile 不能为空"))
        }
        let result = try workspace.importOrUpgradeExtension(
            from: URL(fileURLWithPath: path),
            allowSameVersionReinstall: force
        )
        let record = result.record
        if isGlobal {
            try workspace.setGlobalExtension(record.id, enabled: true)
        } else if let targetProfile {
            try workspace.enableExtension(record.id, for: targetProfile.id)
        }
        switch result.action {
        case .installed:
            print(L10n.text("已安装扩展 %@ %@（%@）", record.name, ExtensionVersion.displayString(record.version), record.id.uuidString))
        case .upgraded(let previousVersion):
            if previousVersion == record.version {
                print(L10n.text("已覆盖重装扩展 %@ %@（%@）", record.name, ExtensionVersion.displayString(record.version), record.id.uuidString))
            } else {
                print(L10n.text(
                    "已将扩展 %@ 从 %@ 升级到 %@（%@）",
                    record.name,
                    ExtensionVersion.displayString(previousVersion),
                    ExtensionVersion.displayString(record.version),
                    record.id.uuidString
                ))
            }
        }
        return 0
    }

    /// 构造扩展详情行（供 `ext info` 输出与单元测试复用）。
    static func extensionInfoLines(
        _ workspace: SafarierWorkspace,
        identifierOrName: String
    ) throws -> [String] {
        let record = try resolveExtension(workspace, identifierOrName)
        let resourceDir = workspace.extensionResourceDirectory(for: record)
        let manifest = try? WebExtensionManifest.load(from: resourceDir)
        let compatibility = record.compatibility ?? manifest?.compatibility
        let descriptionText = (record.descriptionText?.isEmpty == false ? record.descriptionText : nil)
            ?? (manifest?.description.isEmpty == false ? manifest?.description : nil)
        let profiles = (try? workspace.profiles.all()) ?? []
        let profileNames = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0.name) })

        var lines: [String] = [
            "ID: \(record.id.uuidString)",
            "NAME: \(record.name)",
            "VERSION: \(record.version)",
            "MANIFEST: \(record.manifestVersionLabel)",
            "REVISION: \(record.revision ?? "-")",
            "DIRECTORY: \(resourceDir.path)",
        ]
        if let sourceKind = record.sourceKind, !sourceKind.isEmpty {
            lines.append("SOURCE: \(sourceKind)")
        }
        if let descriptionText {
            lines.append("DESCRIPTION: \(descriptionText)")
        }
        if record.isEnabledGlobally {
            let ignoredProfileIDs = Set(profiles.filter(\.ignoreGlobalExtensions).map(\.id))
            let disabledNames = record.disabledProfileIDs
                .filter { !ignoredProfileIDs.contains($0) }
                .compactMap { profileNames[$0] ?? $0.uuidString }
                .sorted()
            let ignoredNames = profiles
                .filter(\.ignoreGlobalExtensions)
                .map(\.name)
                .sorted()
            var details: [String] = []
            if !disabledNames.isEmpty {
                details.append("disabled: \(disabledNames.joined(separator: ", "))")
            }
            if !ignoredNames.isEmpty {
                details.append("ignored: \(ignoredNames.joined(separator: ", "))")
            }
            if details.isEmpty {
                lines.append("SCOPE: global (all)")
            } else {
                lines.append("SCOPE: global (\(details.joined(separator: "; ")))")
            }
        } else {
            let enabledNames = record.enabledProfileIDs.compactMap { profileNames[$0] ?? $0.uuidString }.sorted()
            if enabledNames.isEmpty {
                lines.append("SCOPE: local (none)")
            } else {
                lines.append("SCOPE: local (\(enabledNames.joined(separator: ", ")))")
            }
        }
        if let compatibility {
            lines.append("COMPATIBILITY: \(compatibility.level.rawValue)")
            lines.append("NATIVE_HOST: \(compatibility.requiresNativeHost ? "required" : "none")")
            if !compatibility.unsupportedFeatures.isEmpty {
                lines.append("UNSUPPORTED_FEATURES: \(compatibility.unsupportedFeatures.joined(separator: ", "))")
            }
            for warning in compatibility.warnings {
                lines.append("WARNING: \(warning)")
            }
        }
        return lines
    }

    static func infoExtension(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let identifierOrName = try args.positional(0, name: "NAME_OR_ID")
        for line in try extensionInfoLines(workspace, identifierOrName: identifierOrName) {
            print(line)
        }
        return 0
    }

    /// 构造 Userscripts 脚本列表表格（供 `ext userscripts list` 与单元测试复用）。
    static func userscriptsListTable(
        _ workspace: SafarierWorkspace,
        profileID: UUID? = nil
    ) throws -> (mode: UserscriptsProfileMode?, header: [String], rows: [[String]]) {
        let host = UserscriptsNativeHost(workspaceRoot: workspace.root)
        let settings = host.loadSettings()
        let nativeState = host.nativeSafariState()
        let scripts = try host.loadAllScripts()
        let mode = profileID.map { settings.profileConfigs[$0]?.mode ?? .inheritGlobal }
        let header = profileID != nil
            ? ["FILENAME", "NAME", "TYPE", "VERSION", "ENABLED", "STATE"]
            : ["FILENAME", "NAME", "TYPE", "VERSION", "ENABLED"]
        let rows = scripts.map { script -> [String] in
            let enabled = settings.isScriptEnabled(script.filename, for: profileID, nativeState: nativeState)
            var row = [
                script.filename,
                script.name,
                script.type.uppercased(),
                script.version.isEmpty ? "-" : script.version,
                enabled ? "enabled" : "disabled",
            ]
            if let mode {
                let state: String
                switch mode {
                case .allowlistOnly:
                    state = enabled ? "allowlist" : "excluded"
                case .inheritGlobal:
                    let globalEnabled = settings.isScriptEnabled(script.filename, for: nil, nativeState: nativeState)
                    if enabled && !globalEnabled {
                        state = "profile-on"
                    } else if !enabled && globalEnabled {
                        state = "profile-off"
                    } else {
                        state = "global"
                    }
                }
                row.append(state)
            }
            return row
        }
        return (mode, header, rows)
    }

    static func runUserscriptsCLI(_ workspace: SafarierWorkspace, arguments: [String]) throws -> Int32 {
        guard let subcommand = arguments.first else {
            throw CLIError(L10n.text("请指定 userscripts 子命令：list、mode、enable 或 disable"))
        }
        let rest = Array(arguments.dropFirst())
        switch subcommand {
        case "list":
            let args = try ParsedArguments(rest)
            let targetProfile = try args.value("--profile").map {
                try resolveProfile(workspace, $0, emptyError: L10n.text("--profile 不能为空"))
            }
            let table = try userscriptsListTable(workspace, profileID: targetProfile?.id)
            if let targetProfile, let mode = table.mode {
                print("PROFILE: \(targetProfile.name) (\(targetProfile.id.uuidString))  MODE: \(mode.rawValue)")
            }
            printTable(table.header, table.rows)
            return 0

        case "mode":
            let args = try ParsedArguments(rest)
            let rawMode = try args.positional(0, name: "MODE").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let mode: UserscriptsProfileMode
            switch rawMode {
            case "inherit", "inheritglobal":
                mode = .inheritGlobal
            case "allowlist", "allowlistonly":
                mode = .allowlistOnly
            default:
                throw CLIError(L10n.text("模式只能是 inherit 或 allowlist：%@", rawMode))
            }
            let rawProfile = try args.required("--profile")
            let profile = try resolveProfile(workspace, rawProfile, emptyError: L10n.text("--profile 不能为空"))
            try UserscriptsNativeHost(workspaceRoot: workspace.root).setProfileMode(mode, for: profile.id)
            print(L10n.text("已将环境「%@」的 Userscripts 模式设为 %@", profile.name, mode.rawValue))
            return 0

        case "enable", "disable":
            let enabled = (subcommand == "enable")
            let args = try ParsedArguments(rest)
            let query = try args.positional(0, name: "FILENAME")
            let targetProfile = try args.value("--profile").map {
                try resolveProfile(workspace, $0, emptyError: L10n.text("--profile 不能为空"))
            }
            let host = UserscriptsNativeHost(workspaceRoot: workspace.root)
            let script = try resolveUserscript(host: host, query: query)
            try host.setScriptEnabled(enabled, filename: script.filename, for: targetProfile?.id)
            if let targetProfile {
                if enabled {
                    print(L10n.text("已为环境「%@」启用脚本 %@", targetProfile.name, script.filename))
                } else {
                    print(L10n.text("已为环境「%@」禁用脚本 %@", targetProfile.name, script.filename))
                }
            } else {
                if enabled {
                    print(L10n.text("已全局启用脚本 %@", script.filename))
                } else {
                    print(L10n.text("已全局禁用脚本 %@", script.filename))
                }
            }
            return 0

        default:
            throw CLIError(L10n.text("未知 userscripts 子命令：%@（可用 list、mode、enable、disable）", subcommand))
        }
    }

    private static func resolveUserscript(host: UserscriptsNativeHost, query: String) throws -> ParsedUserscriptFile {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CLIError(L10n.text("缺少 FILENAME"))
        }
        let scripts = try host.loadAllScripts()
        if let exactFile = scripts.first(where: { $0.filename == trimmed }) {
            return exactFile
        }
        let ciFiles = scripts.filter { $0.filename.caseInsensitiveCompare(trimmed) == .orderedSame }
        if ciFiles.count == 1 {
            return ciFiles[0]
        }
        let exactNames = scripts.filter { $0.name == trimmed }
        if exactNames.count == 1 {
            return exactNames[0]
        }
        if exactNames.count > 1 {
            let candidates = exactNames.map(\.filename).joined(separator: ", ")
            throw CLIError(L10n.text("找到多个同名脚本「%@」，请改用文件名指定：%@", trimmed, candidates))
        }
        let ciNames = scripts.filter { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }
        if ciNames.count == 1 {
            return ciNames[0]
        }
        if ciNames.count > 1 {
            let candidates = ciNames.map(\.filename).joined(separator: ", ")
            throw CLIError(L10n.text("找到多个同名脚本「%@」，请改用文件名指定：%@", trimmed, candidates))
        }
        throw CLIError(L10n.text("找不到 Userscripts 脚本：%@", trimmed))
    }

    static func setExtensionEnabled(_ workspace: SafarierWorkspace, _ args: ParsedArguments, enabled: Bool) throws -> Int32 {
        let identifierOrName = try args.positional(0, name: "NAME_OR_ID")
        let isGlobal = args.flag("--global")
        let rawProfile = args.value("--profile")
        if isGlobal, rawProfile != nil {
            throw CLIError(L10n.text("--global 与 --profile 不能同时使用"))
        }
        if !isGlobal, rawProfile == nil {
            throw CLIError(L10n.text("请指定 --global 或 --profile PROFILE_ID"))
        }

        if isGlobal {
            let record = try resolveExtension(workspace, identifierOrName)
            try workspace.setGlobalExtension(record.id, enabled: enabled)
            if enabled {
                print(L10n.text("已设为全局扩展 %@", record.name))
            } else {
                print(L10n.text("已取消全局扩展 %@", record.name))
            }
            return 0
        }

        let profile = try resolveProfile(workspace, rawProfile!, emptyError: L10n.text("--profile 不能为空"))
        let record = try resolveExtension(workspace, identifierOrName)
        if enabled {
            if record.isEnabledGlobally && profile.ignoreGlobalExtensions {
                throw CLIError(L10n.text(
                    "环境「%@」已开启「忽略全局启用的扩展」，全局扩展「%@」无法单独启用；请先对该环境执行 profile update %@ --inherit-global-extensions",
                    profile.name,
                    record.name,
                    profile.id.uuidString
                ))
            }
            try workspace.enableExtension(record.id, for: profile.id)
            if record.isEnabledGlobally {
                print(L10n.text("已为环境「%@」恢复全局扩展 %@", profile.name, record.name))
            } else {
                print(L10n.text("已为环境「%@」启用扩展 %@", profile.name, record.name))
            }
        } else {
            try workspace.disableExtension(record.id, for: profile.id)
            if record.isEnabledGlobally {
                print(L10n.text("已为环境「%@」单独禁用全局扩展 %@", profile.name, record.name))
            } else {
                print(L10n.text("已为环境「%@」停用扩展 %@", profile.name, record.name))
            }
        }
        return 0
    }

    static func removeExtension(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let identifierOrName = try args.positional(0, name: "NAME_OR_ID")
        let matched = try resolveExtension(workspace, identifierOrName)
        let record = try workspace.removeExtension(id: matched.id)
        print(L10n.text("已删除扩展 %@", record.name))
        return 0
    }
}
