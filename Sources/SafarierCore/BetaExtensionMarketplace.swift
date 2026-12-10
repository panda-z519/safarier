import Darwin
import Foundation

// MARK: - 供给来源、功能分类与四层兼容门禁模型（测试版外接扩展市场）

/// 外接扩展市场供给来源渠道。
public enum BetaMarketOrigin: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case chrome
    case edge
    case openSource
    case amo

    public var title: String {
        switch self {
        case .chrome: return L10n.text("Chrome 商店")
        case .edge: return L10n.text("Edge 商店")
        case .openSource: return L10n.text("开源插件")
        case .amo: return L10n.text("开放扩展库")
        }
    }

    public var shortTag: String {
        switch self {
        case .chrome: return "Chrome"
        case .edge: return "Edge"
        case .openSource: return L10n.text("开源")
        case .amo: return "AMO"
        }
    }

    public var sourceKindValue: String {
        "beta-market:\(rawValue)"
    }
}

/// 外接扩展市场 8 大功能分类（不含「全部」筛选态）。
public enum BetaMarketCategory: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case privacy
    case efficiency
    case dev
    case ops
    case appearance
    case ai
    case media

    public var title: String {
        switch self {
        case .privacy: return L10n.text("隐私与拦截")
        case .efficiency: return L10n.text("效率工具")
        case .dev: return L10n.text("开发调试")
        case .ops: return L10n.text("跨境与运营")
        case .appearance: return L10n.text("外观与阅读")
        case .ai: return L10n.text("AI 辅助")
        case .media: return L10n.text("媒体与提取")
        }
    }
}

/// 三档 Safari 兼容性门禁结论（已定 2A）。
public enum BetaCompatibilityVerdict: String, Codable, Equatable, Sendable {
    /// 完全符合 Safari 使用要求，可直接加载为现有扩展。
    case compatible
    /// 核心能力满足 Safari 要求，少量次要辅助能力自动降级，需用户知情确认后加载。
    case partial
    /// 不满足 Safari 核心要求或与隔离机制冲突，置灰拦截并展示可读中文原因。
    case incompatible
}

/// 四层检测流水线中单层的执行状态。
public enum BetaCompatibilityLayerStatus: String, Codable, Equatable, Sendable {
    case passed
    case warning
    case failed
    case skipped
    case pending
}

/// 四层检测流水线中单层的结构化明细。
public struct BetaCompatibilityLayerStep: Codable, Equatable, Identifiable, Sendable {
    public var id: String { title }
    public let title: String
    public let status: BetaCompatibilityLayerStatus
    public let detail: String

    public init(title: String, status: BetaCompatibilityLayerStatus, detail: String) {
        self.title = title
        self.status = status
        self.detail = detail
    }
}

/// 候选扩展的四层 Safari 兼容体检报告。
public struct BetaCompatibilityEvaluation: Codable, Equatable, Sendable {
    public let verdict: BetaCompatibilityVerdict
    public let coreCapabilities: [String]
    public let degradedCapabilities: [String]
    public let blockReason: String?
    public let alternativeHint: String?
    public let requiresNativeHost: Bool
    public let layers: [BetaCompatibilityLayerStep]

    public init(
        verdict: BetaCompatibilityVerdict,
        coreCapabilities: [String] = [],
        degradedCapabilities: [String] = [],
        blockReason: String? = nil,
        alternativeHint: String? = nil,
        requiresNativeHost: Bool = false,
        layers: [BetaCompatibilityLayerStep] = []
    ) {
        self.verdict = verdict
        self.coreCapabilities = coreCapabilities
        self.degradedCapabilities = degradedCapabilities
        self.blockReason = blockReason
        self.alternativeHint = alternativeHint
        self.requiresNativeHost = requiresNativeHost
        self.layers = layers
    }
}

/// 外接市场中的候选扩展条目（统一承载精选市场、本机 Chrome/Edge 发现与导入包体检结果）。
public struct BetaMarketExtensionItem: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let logicalID: String
    public let canonicalKey: String?
    public let name: String
    public let version: String
    public let origin: BetaMarketOrigin
    public let category: BetaMarketCategory
    public let sourceLabel: String
    public let descriptionText: String
    public let iconSymbol: String
    public let iconTintHex: String
    public let iconImageURL: String?
    public let ratingText: String?
    public let usersCountText: String?
    public let storePageURL: String?
    public let downloadURL: String?
    public let localPath: String?
    public let permissionsSummary: [String]
    public let evaluation: BetaCompatibilityEvaluation

    public init(
        id: String,
        logicalID: String,
        canonicalKey: String? = nil,
        name: String,
        version: String,
        origin: BetaMarketOrigin,
        category: BetaMarketCategory,
        sourceLabel: String,
        descriptionText: String,
        iconSymbol: String,
        iconTintHex: String,
        iconImageURL: String? = nil,
        ratingText: String? = nil,
        usersCountText: String? = nil,
        storePageURL: String? = nil,
        downloadURL: String? = nil,
        localPath: String? = nil,
        permissionsSummary: [String] = [],
        evaluation: BetaCompatibilityEvaluation
    ) {
        self.id = id
        self.logicalID = logicalID
        self.canonicalKey = canonicalKey
        self.name = name
        self.version = version
        self.origin = origin
        self.category = category
        self.sourceLabel = sourceLabel
        self.descriptionText = descriptionText
        self.iconSymbol = iconSymbol
        self.iconTintHex = iconTintHex
        self.iconImageURL = iconImageURL
        self.ratingText = ratingText
        self.usersCountText = usersCountText
        self.storePageURL = storePageURL
        self.downloadURL = downloadURL
        self.localPath = localPath
        self.permissionsSummary = permissionsSummary
        self.evaluation = evaluation
    }
}

/// 候选扩展与当前已安装库交叉计算后的最终状态（完整覆盖规格状态组合表）。
public enum BetaMarketInstallState: Equatable, Sendable {
    case notInstalled
    case installed(SafarierExtensionRecord)
    case nativeSafariInstalled(SafarierExtensionRecord)
    case upgradeAvailable(installed: SafarierExtensionRecord, newVersion: String)
    case upgradeBlockedIncompatible(installed: SafarierExtensionRecord, newVersion: String, reason: String)
}

// MARK: - 测试版模块设置持久化（遵循 1A 可插拔、4A 拔出保留已装扩展）

public struct BetaMarketplaceSettings: Codable, Equatable, Sendable {
    public static let defaultRuleBaselineVersion = "v2026.12-beta"

    public var isEnabled: Bool
    public var hasAcceptedBetaNotice: Bool
    public var authorizedLocalDirectories: [String]
    public var ruleBaselineVersion: String
    public var customCatalogURL: String?

    public init(
        isEnabled: Bool = false,
        hasAcceptedBetaNotice: Bool = false,
        authorizedLocalDirectories: [String] = [],
        ruleBaselineVersion: String = BetaMarketplaceSettings.defaultRuleBaselineVersion,
        customCatalogURL: String? = nil
    ) {
        self.isEnabled = isEnabled
        self.hasAcceptedBetaNotice = hasAcceptedBetaNotice
        self.authorizedLocalDirectories = authorizedLocalDirectories
        self.ruleBaselineVersion = ruleBaselineVersion
        self.customCatalogURL = customCatalogURL
    }
}

public final class BetaMarketplaceSettingsStore: @unchecked Sendable {
    public let fileURL: URL
    private let fileLock: AdvisoryFileLock

    public init(workspaceRoot: URL) {
        self.fileURL = workspaceRoot.appendingPathComponent("beta-marketplace.json")
        self.fileLock = AdvisoryFileLock(lockURL: fileURL.appendingPathExtension("lock"))
    }

    public func load() -> BetaMarketplaceSettings {
        let loaded = try? fileLock.withLock(exclusive: false, createIfMissing: false) { () -> BetaMarketplaceSettings in
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                return BetaMarketplaceSettings()
            }
            let data = try Data(contentsOf: fileURL)
            return try JSONDecoder().decode(BetaMarketplaceSettings.self, from: data)
        }
        return loaded ?? BetaMarketplaceSettings()
    }

    public func save(_ settings: BetaMarketplaceSettings) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(settings)
        try fileLock.withLock(exclusive: true, createIfMissing: true) {
            try FileSystemSecurity.writePrivateAtomically(data, to: fileURL)
        }
    }
}

// MARK: - 四层 Safari 兼容门禁引擎

public enum BetaExtensionCompatibilityGate {
    /// 单个外接扩展包允许的最大字节数（复用归档解压器统一安全上限）。
    public static let maxPackageFileBytes: UInt64 = ExtensionArchiveExtractor.maxArchiveFileBytes

    /// 当前 macOS 是否满足苹果公开原生 WebExtension 运行最低要求（macOS 15.4+）。
    public static var currentOSSupportsWebExtensions: Bool {
        if #available(macOS 15.4, *) {
            return true
        }
        return false
    }

    /// 静态执行第 1–3 层 Safari 兼容性体检（支持在单测中注入 `osSupportsWebExtensions` 覆盖系统版本门槛 S11）。
    public static func evaluateStatic(
        manifest: WebExtensionManifest,
        osSupportsWebExtensions: Bool = currentOSSupportsWebExtensions
    ) -> BetaCompatibilityEvaluation {
        guard osSupportsWebExtensions else {
            let reason = L10n.text("当前 macOS 版本低于原生 Safari 扩展运行要求（需 macOS 15.4 及以上），暂不允许加载。")
            return BetaCompatibilityEvaluation(
                verdict: .incompatible,
                blockReason: reason,
                alternativeHint: L10n.text("请将 macOS 升级至 15.4 或更高版本后再启用扩展加载。"),
                requiresNativeHost: manifest.requiresNativeHost,
                layers: [
                    BetaCompatibilityLayerStep(
                        title: L10n.text("1. 环境与结构准入"),
                        status: .failed,
                        detail: reason
                    ),
                    BetaCompatibilityLayerStep(
                        title: L10n.text("2. 核心能力与冲突检测"),
                        status: .skipped,
                        detail: L10n.text("系统版本未达门槛，已中止后续检测")
                    ),
                    BetaCompatibilityLayerStep(
                        title: L10n.text("3. 辅助能力降级评估"),
                        status: .skipped,
                        detail: L10n.text("已中止")
                    ),
                    BetaCompatibilityLayerStep(
                        title: L10n.text("4. Safari 引擎装载预检"),
                        status: .skipped,
                        detail: L10n.text("已拦截，禁止入库")
                    ),
                ]
            )
        }

        let report = manifest.compatibility
        let layer1 = BetaCompatibilityLayerStep(
            title: L10n.text("1. 环境与结构准入"),
            status: .passed,
            detail: L10n.text("系统版本就绪，标准 MV%@ 扩展清单与安全边界校验通过", SafarierExtensionRecord.formatManifestVersion(manifest.manifestVersion))
        )

        var coreCapabilities: [String] = []
        if manifest.hasOverrideNewTab {
            coreCapabilities.append(L10n.text("新标签页自定义视图"))
        }
        if !manifest.hostPermissions.isEmpty {
            coreCapabilities.append(L10n.text("网页脚本与站点增强"))
        }
        if manifest.permissions.contains("declarativeNetRequest") || manifest.permissions.contains("declarativeNetRequestWithHostAccess") {
            coreCapabilities.append(L10n.text("声明式网络规则拦截"))
        }
        if coreCapabilities.isEmpty {
            coreCapabilities.append(L10n.text("标准工具栏弹窗与设置页"))
        }

        switch report.level {
        case .full:
            return BetaCompatibilityEvaluation(
                verdict: .compatible,
                coreCapabilities: coreCapabilities,
                degradedCapabilities: [],
                blockReason: nil,
                alternativeHint: nil,
                requiresNativeHost: manifest.requiresNativeHost,
                layers: [
                    layer1,
                    BetaCompatibilityLayerStep(
                        title: L10n.text("2. 核心能力与冲突检测"),
                        status: .passed,
                        detail: L10n.text("未发现浏览器专属冲突权限或强阻塞依赖")
                    ),
                    BetaCompatibilityLayerStep(
                        title: L10n.text("3. 辅助能力降级评估"),
                        status: .passed,
                        detail: L10n.text("全部声明能力均在当前 Safari 内核支持范围内")
                    ),
                    BetaCompatibilityLayerStep(
                        title: L10n.text("4. Safari 引擎装载预检"),
                        status: .pending,
                        detail: L10n.text("加载入库前将由当前系统 Safari 扩展引擎执行沙盒装载预演")
                    ),
                ]
            )

        case .partial:
            let degraded = report.warnings.isEmpty
                ? [L10n.text("包含少量当前内核暂不支持的辅助能力，将自动静默降级")]
                : report.warnings
            return BetaCompatibilityEvaluation(
                verdict: .partial,
                coreCapabilities: coreCapabilities,
                degradedCapabilities: degraded,
                blockReason: nil,
                alternativeHint: nil,
                requiresNativeHost: manifest.requiresNativeHost,
                layers: [
                    layer1,
                    BetaCompatibilityLayerStep(
                        title: L10n.text("2. 核心能力与冲突检测"),
                        status: .passed,
                        detail: L10n.text("核心交互入口与网页功能满足 Safari 使用要求")
                    ),
                    BetaCompatibilityLayerStep(
                        title: L10n.text("3. 辅助能力降级评估"),
                        status: .warning,
                        detail: degraded.joined(separator: "；")
                    ),
                    BetaCompatibilityLayerStep(
                        title: L10n.text("4. Safari 引擎装载预检"),
                        status: .pending,
                        detail: L10n.text("用户知情确认后将执行引擎预演并加载")
                    ),
                ]
            )

        case .unsupported:
            let primaryReason = report.warnings.first
                ?? L10n.text("核心功能强依赖当前 Safari 内核暂未实现的专属能力，无法正常运行。")
            let altHint = inferAlternativeHint(from: report)
            return BetaCompatibilityEvaluation(
                verdict: .incompatible,
                coreCapabilities: [],
                degradedCapabilities: report.warnings,
                blockReason: primaryReason,
                alternativeHint: altHint,
                requiresNativeHost: manifest.requiresNativeHost,
                layers: [
                    layer1,
                    BetaCompatibilityLayerStep(
                        title: L10n.text("2. 核心能力与冲突检测"),
                        status: .failed,
                        detail: primaryReason
                    ),
                    BetaCompatibilityLayerStep(
                        title: L10n.text("3. 辅助能力降级评估"),
                        status: .skipped,
                        detail: L10n.text("核心不满足 Safari 要求，已跳过辅助降级评估")
                    ),
                    BetaCompatibilityLayerStep(
                        title: L10n.text("4. Safari 引擎装载预检"),
                        status: .skipped,
                        detail: L10n.text("已置灰拦截，禁止入库")
                    ),
                ]
            )
        }
    }

    /// 对本地扩展包（目录 / `.zip` / `.crx` / `.app` / `.appex`）完整执行四层自动检测（含第 4 层引擎预检），
    /// 并确保临时解压目录在任何成功或失败路径下全部清理干净。
    public static func evaluateLocalPackage(
        at sourceURL: URL,
        origin: BetaMarketOrigin = .openSource,
        category: BetaMarketCategory = .efficiency,
        osSupportsWebExtensions: Bool = currentOSSupportsWebExtensions,
        enginePreflight: (@Sendable (URL) async -> String?)? = nil
    ) async -> (manifest: WebExtensionManifest?, evaluation: BetaCompatibilityEvaluation) {
        guard osSupportsWebExtensions else {
            let reason = L10n.text("当前 macOS 版本低于原生 Safari 扩展运行要求（需 macOS 15.4 及以上），暂不允许加载。")
            return (
                nil,
                BetaCompatibilityEvaluation(
                    verdict: .incompatible,
                    blockReason: reason,
                    alternativeHint: L10n.text("请升级至 macOS 15.4 及以上版本后再试。"),
                    layers: [
                        BetaCompatibilityLayerStep(title: L10n.text("1. 环境与结构准入"), status: .failed, detail: reason),
                        BetaCompatibilityLayerStep(title: L10n.text("2. 核心能力与冲突检测"), status: .skipped, detail: L10n.text("已中止")),
                        BetaCompatibilityLayerStep(title: L10n.text("3. 辅助能力降级评估"), status: .skipped, detail: L10n.text("已中止")),
                        BetaCompatibilityLayerStep(title: L10n.text("4. Safari 引擎装载预检"), status: .skipped, detail: L10n.text("已中止")),
                    ]
                )
            )
        }

        let prepared: ExtensionArchiveExtractor.PreparedResource
        do {
            prepared = try ExtensionArchiveExtractor.prepareResource(from: sourceURL, allowCrossBrowserArchives: true)
        } catch {
            let reason = L10n.text("安装包结构不合法、超出体积安全上限或存在异常路径，已拒绝入库并清理临时文件。")
            return (
                nil,
                BetaCompatibilityEvaluation(
                    verdict: .incompatible,
                    blockReason: reason,
                    alternativeHint: L10n.text("请确认选择的是标准 Web 扩展包（.zip / .crx 或含 manifest.json 的扩展目录）。"),
                    layers: [
                        BetaCompatibilityLayerStep(title: L10n.text("1. 环境与结构准入"), status: .failed, detail: reason),
                        BetaCompatibilityLayerStep(title: L10n.text("2. 核心能力与冲突检测"), status: .skipped, detail: L10n.text("第 1 层未通过，已中止")),
                        BetaCompatibilityLayerStep(title: L10n.text("3. 辅助能力降级评估"), status: .skipped, detail: L10n.text("已中止")),
                        BetaCompatibilityLayerStep(title: L10n.text("4. Safari 引擎装载预检"), status: .skipped, detail: L10n.text("已清理临时目录，未写入扩展库")),
                    ]
                )
            )
        }

        defer {
            if let cleanup = prepared.cleanupDirectory {
                try? FileManager.default.removeItem(at: cleanup)
            }
        }

        let manifest: WebExtensionManifest
        do {
            manifest = try WebExtensionManifest.load(from: prepared.resourceRoot, rejectBuiltInChromiumApps: true)
        } catch {
            let reason = L10n.text("该包不是有效的现代 Web 扩展（可能是旧版浏览器主题、独立应用或缺少必填清单声明），已拒绝入库。")
            return (
                nil,
                BetaCompatibilityEvaluation(
                    verdict: .incompatible,
                    blockReason: reason,
                    alternativeHint: L10n.text("外观明暗切换请使用 Safarier 顶栏原生浅色 / 深色模式。"),
                    layers: [
                        BetaCompatibilityLayerStep(title: L10n.text("1. 环境与结构准入"), status: .failed, detail: reason),
                        BetaCompatibilityLayerStep(title: L10n.text("2. 核心能力与冲突检测"), status: .skipped, detail: L10n.text("已中止")),
                        BetaCompatibilityLayerStep(title: L10n.text("3. 辅助能力降级评估"), status: .skipped, detail: L10n.text("已中止")),
                        BetaCompatibilityLayerStep(title: L10n.text("4. Safari 引擎装载预检"), status: .skipped, detail: L10n.text("临时解包目录已清空，未写入扩展库")),
                    ]
                )
            )
        }

        let staticEval = evaluateStatic(manifest: manifest, osSupportsWebExtensions: osSupportsWebExtensions)
        guard staticEval.verdict != .incompatible else {
            return (manifest, staticEval)
        }

        // 第 4 层：真实 Safari 扩展引擎装载预检（防纸面合格但装载失败）
        if let enginePreflight {
            if let engineReason = await enginePreflight(prepared.resourceRoot) {
                var layers = staticEval.layers
                if layers.count >= 4 {
                    layers[3] = BetaCompatibilityLayerStep(
                        title: L10n.text("4. Safari 引擎装载预检"),
                        status: .failed,
                        detail: engineReason
                    )
                }
                return (
                    manifest,
                    BetaCompatibilityEvaluation(
                        verdict: .incompatible,
                        coreCapabilities: [],
                        degradedCapabilities: staticEval.degradedCapabilities,
                        blockReason: engineReason,
                        alternativeHint: L10n.text("已中止入库并清理临时包；请等待扩展作者修复兼容性声明或改用同类扩展。"),
                        requiresNativeHost: staticEval.requiresNativeHost,
                        layers: layers
                    )
                )
            } else {
                var layers = staticEval.layers
                if layers.count >= 4 {
                    layers[3] = BetaCompatibilityLayerStep(
                        title: L10n.text("4. Safari 引擎装载预检"),
                        status: .passed,
                        detail: L10n.text("Safari 扩展引擎预演装载成功，可安全加载为现有扩展")
                    )
                }
                return (
                    manifest,
                    BetaCompatibilityEvaluation(
                        verdict: staticEval.verdict,
                        coreCapabilities: staticEval.coreCapabilities,
                        degradedCapabilities: staticEval.degradedCapabilities,
                        blockReason: nil,
                        alternativeHint: staticEval.alternativeHint,
                        requiresNativeHost: staticEval.requiresNativeHost,
                        layers: layers
                    )
                )
            }
        }

        return (manifest, staticEval)
    }

    /// 综合候选扩展的体检结论与已安装扩展库，返回最终安装/升级/原生去重/升级防回归状态。
    public static func resolveInstallState(
        for item: BetaMarketExtensionItem,
        in installed: [SafarierExtensionRecord]
    ) -> BetaMarketInstallState {
        // 1. 原生 Safari 版优先去重（S7）
        if let nativeRecord = matchingNativeSafariRecord(for: item, in: installed) {
            return .nativeSafariInstalled(nativeRecord)
        }

        // 2. 匹配同源已安装记录（logicalID 精确优先，其次同名）
        guard let existing = SafarierWorkspace.matchingInstalledExtension(
            forLogicalID: item.logicalID,
            name: item.name,
            in: installed
        ) else {
            return .notInstalled
        }

        // 若匹配到的是原生 Safari 记录（含历史无 sourceKind 标记的原生扩展），优先保护原生版
        let isBetaMarketRecord = existing.sourceKind?.hasPrefix("beta-market:") == true
        if !isBetaMarketRecord {
            return .nativeSafariInstalled(existing)
        }

        let order = ExtensionVersion.compare(item.version, existing.version)
        if order == .orderedDescending {
            // S6：新版变不兼容时阻断升级并保留现有可用旧版
            if item.evaluation.verdict == .incompatible {
                let reason = item.evaluation.blockReason
                    ?? L10n.text("新版本不再满足 Safari 使用要求，已为你保留当前可用版本。")
                return .upgradeBlockedIncompatible(installed: existing, newVersion: item.version, reason: reason)
            }
            return .upgradeAvailable(installed: existing, newVersion: item.version)
        }
        return .installed(existing)
    }

    private static func matchingNativeSafariRecord(
        for item: BetaMarketExtensionItem,
        in installed: [SafarierExtensionRecord]
    ) -> SafarierExtensionRecord? {
        guard let key = item.canonicalKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !key.isEmpty else {
            return nil
        }
        return installed.first { record in
            if record.sourceKind?.hasPrefix("beta-market:") == true {
                return false
            }
            let normalizedName = normalizeCanonicalName(record.name)
            return normalizedName == key
        }
    }

    private static func normalizeCanonicalName(_ name: String) -> String {
        name.lowercased()
            .replacingOccurrences(of: " for safari", with: "")
            .replacingOccurrences(of: "（chrome 版）", with: "")
            .replacingOccurrences(of: "(chrome)", with: "")
            .replacingOccurrences(of: " ", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func inferAlternativeHint(from report: WebExtensionCompatibilityReport) -> String? {
        let features = Set(report.unsupportedFeatures)
        if features.contains("proxy") {
            return L10n.text("无需此扩展：请直接使用 Safarier 左侧「代理与订阅」工作台按环境独立配置代理。")
        }
        if features.contains("sidePanel") || features.contains("side_panel") {
            return L10n.text("建议使用提供工具栏弹窗或网页内悬浮入口的同类扩展。")
        }
        if features.contains("nativeMessaging") {
            return L10n.text("该扩展依赖外部桌面伴侣程序，建议在「发现本机 Safari 扩展」查找其官方 Safari 原生版。")
        }
        if features.contains("debugger") || features.contains("devtools") {
            return L10n.text("可使用 Safari 原生网页检查器（⌥⌘I）替代调试器类扩展。")
        }
        return nil
    }
}

// MARK: - 商店链接与开源发布链接安全解析

public enum BetaMarketDownloadTarget: Equatable, Sendable {
    case chromeStoreCRX(extensionID: String, downloadURL: URL)
    case edgeStoreCRX(extensionID: String, downloadURL: URL)
    case openSourceArchive(downloadURL: URL, fileExtension: String)
}

public enum BetaMarketURLResolver {
    public static func resolve(_ rawInput: String) -> BetaMarketDownloadTarget? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              !url.path.contains("..") else {
            return nil
        }

        // 1. Chrome 应用商店详情链接
        if host == "chromewebstore.google.com" || host == "chrome.google.com" {
            if let extID = extractChromiumExtensionID(from: url.path) {
                let crxString = "https://clients2.google.com/service/update2/crx?response=redirect&prodversion=130.0&acceptformat=crx2,crx3&x=id%3D\(extID)%26installsource%3Dondemand%26uc"
                if let dl = URL(string: crxString) {
                    return .chromeStoreCRX(extensionID: extID, downloadURL: dl)
                }
            }
            return nil
        }

        // 2. Microsoft Edge 插件商店链接
        if host == "microsoftedge.microsoft.com" {
            if let extID = extractChromiumExtensionID(from: url.path) {
                let crxString = "https://edge.microsoft.com/extensionwebstorebase/v1/crx?response=redirect&prod=chromiumcrx&prodchannel=&x=id%3D\(extID)%26installsource%3Dondemand%26uc"
                if let dl = URL(string: crxString) {
                    return .edgeStoreCRX(extensionID: extID, downloadURL: dl)
                }
            }
            return nil
        }

        // 3. 开源项目发布归档与开放扩展库（GitHub Releases / AMO .xpi / HTTPS .zip / .crx）
        let ext = url.pathExtension.lowercased()
        if (ext == "zip" || ext == "crx" || ext == "xpi"),
           isAllowedDownloadHost(host) {
            return .openSourceArchive(downloadURL: url, fileExtension: ext)
        }

        return nil
    }

    private static func extractChromiumExtensionID(from path: String) -> String? {
        let segments = path.split(separator: "/").map { String($0).lowercased() }
        for segment in segments.reversed() {
            if segment.count == 32, segment.allSatisfy({ $0.isASCII && $0 >= "a" && $0 <= "p" }) {
                return segment
            }
        }
        return nil
    }

    /// 拦截任何本机、内网、链路本地或特殊保留地址（覆盖 IPv4 环回/私网/CGNAT、IPv6 环回/ULA/链路本地及 `::ffff:` 映射地址）。
    public static func isDisallowedLocalOrPrivateHost(_ rawHost: String) -> Bool {
        var host = rawHost.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        // 剥离 IPv6 zone ID（如 fe80::1%en0）与末尾根域名点号（如 localhost.）
        if let pct = host.firstIndex(of: "%") {
            host = String(host[..<pct])
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        if host.isEmpty || host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") {
            return true
        }

        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 || inet_aton(host, &v4) == 1 {
            return isDisallowedIPv4(UInt32(bigEndian: v4.s_addr))
        }

        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 {
            return isDisallowedIPv6(v6)
        }

        return false
    }

    private static func isDisallowedIPv4(_ addr: UInt32) -> Bool {
        let b0 = (addr >> 24) & 0xFF
        let b1 = (addr >> 16) & 0xFF
        if b0 == 0 || b0 == 10 || b0 == 127 { return true }                       // 0.0.0.0/8, 10/8, 127/8
        if b0 == 169 && b1 == 254 { return true }                                  // 169.254.0.0/16 链路本地
        if b0 == 172 && (16...31).contains(b1) { return true }                     // 172.16.0.0/12 私网
        if b0 == 192 && b1 == 168 { return true }                                  // 192.168.0.0/16 私网
        if b0 == 100 && (64...127).contains(b1) { return true }                    // 100.64.0.0/10 CGNAT
        if b0 >= 224 { return true }                                               // 组播与保留段
        return false
    }

    private static func isDisallowedIPv6(_ addr: in6_addr) -> Bool {
        let bytes: [UInt8] = withUnsafeBytes(of: addr) { Array($0) }
        guard bytes.count == 16 else { return true }
        let isAllZero = bytes.allSatisfy { $0 == 0 }
        let isLoopback = bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
        if isAllZero || isLoopback { return true }                                 // :: 与 ::1
        if (bytes[0] & 0xFE) == 0xFC { return true }                               // fc00::/7 ULA 私有段
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true }           // fe80::/10 链路本地
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0xC0 { return true }           // fec0::/10 已废弃站点本地
        if bytes[0] == 0xFF { return true }                                        // ff00::/8 组播
        // IPv4-mapped（::ffff:a.b.c.d）、IPv4-compatible（::a.b.c.d）与 NAT64 well-known prefix（64:ff9b::/96）
        let isV4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
        let isV4Compatible = bytes[0..<12].allSatisfy { $0 == 0 }
        let isNAT64WellKnown = bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4..<12].allSatisfy { $0 == 0 }
        if isV4Mapped || isV4Compatible || isNAT64WellKnown {
            let v4 = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16) | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
            return isDisallowedIPv4(v4)
        }
        return false
    }

    public static func isAllowedDownloadHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "clients2.google.com"
            || lower == "edge.microsoft.com"
            || lower == "addons.mozilla.org"
            || lower == "addons.cdn.mozilla.net"
            || isAllowedOpenSourceHost(lower)
    }

    private static func isAllowedOpenSourceHost(_ host: String) -> Bool {
        host == "github.com"
            || host == "objects.githubusercontent.com"
            || host == "release-assets.githubusercontent.com"
            || host == "gitlab.com"
            || host == "codeberg.org"
    }
}

// MARK: - 本机 Chrome / Edge 按需只读发现（仅用户显式授权目录后执行）

public struct BetaLocalDiscoveryReport: Equatable, Sendable {
    public let items: [BetaMarketExtensionItem]
    public let inaccessibleDirectories: [String]

    public init(items: [BetaMarketExtensionItem], inaccessibleDirectories: [String] = []) {
        self.items = items
        self.inaccessibleDirectories = inaccessibleDirectories
    }
}

public enum BetaLocalChromiumDiscovery {
    /// 按用户显式授权的外部浏览器扩展根目录执行后台只读扫描，返回发现结果与无权限目录清单（S11）。
    public static func discoverWithReport(
        inAuthorizedDirectories directories: [URL],
        osSupportsWebExtensions: Bool = BetaExtensionCompatibilityGate.currentOSSupportsWebExtensions
    ) -> BetaLocalDiscoveryReport {
        let fm = FileManager.default
        var bestByExtensionID: [String: (version: String, item: BetaMarketExtensionItem)] = [:]
        var inaccessible: [String] = []

        for root in directories {
            let standardizedRoot = root.standardizedFileURL
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: standardizedRoot.path, isDirectory: &isDir), isDir.boolValue else {
                inaccessible.append(standardizedRoot.path)
                continue
            }
            let origin: BetaMarketOrigin = isEdgeBrowserPath(standardizedRoot) ? .edge : .chrome
            let browserName = origin == .edge ? "Edge" : "Chrome"

            let extFolders: [URL]
            do {
                extFolders = try fm.contentsOfDirectory(
                    at: standardizedRoot,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                )
            } catch {
                inaccessible.append(standardizedRoot.path)
                continue
            }

            for extFolder in extFolders {
                var isExtDir: ObjCBool = false
                guard fm.fileExists(atPath: extFolder.path, isDirectory: &isExtDir), isExtDir.boolValue else { continue }
                let extID = extFolder.lastPathComponent

                // 兼容两种结构：<extID>/<version>/manifest.json 或直接 <extDir>/manifest.json
                let candidateRoots: [URL]
                if fm.fileExists(atPath: extFolder.appendingPathComponent("manifest.json").path) {
                    candidateRoots = [extFolder]
                } else {
                    candidateRoots = (try? fm.contentsOfDirectory(
                        at: extFolder,
                        includingPropertiesForKeys: [.isDirectoryKey],
                        options: [.skipsHiddenFiles]
                    )) ?? []
                }

                for versionDir in candidateRoots {
                    guard let manifest = try? WebExtensionManifest.load(from: versionDir, rejectBuiltInChromiumApps: true) else {
                        continue
                    }
                    let eval = BetaExtensionCompatibilityGate.evaluateStatic(
                        manifest: manifest,
                        osSupportsWebExtensions: osSupportsWebExtensions
                    )
                    let item = BetaMarketExtensionItem(
                        id: "local:\(origin.rawValue):\(extID)",
                        logicalID: "chromium:\(extID)",
                        canonicalKey: manifest.name.lowercased().replacingOccurrences(of: " ", with: "-"),
                        name: manifest.name,
                        version: manifest.version,
                        origin: origin,
                        category: inferCategory(name: manifest.name, description: manifest.description),
                        sourceLabel: L10n.text("本机 %@", browserName),
                        descriptionText: manifest.description.isEmpty ? L10n.text("本机已安装的 %@ 扩展", browserName) : manifest.description,
                        iconSymbol: String(manifest.name.prefix(2)).uppercased(),
                        iconTintHex: origin == .edge ? "#0284C7" : "#4F46E5",
                        storePageURL: nil,
                        downloadURL: nil,
                        localPath: versionDir.standardizedFileURL.path,
                        permissionsSummary: manifest.permissions,
                        evaluation: eval
                    )
                    if let existing = bestByExtensionID[extID] {
                        if ExtensionVersion.compare(manifest.version, existing.version) == .orderedDescending {
                            bestByExtensionID[extID] = (manifest.version, item)
                        }
                    } else {
                        bestByExtensionID[extID] = (manifest.version, item)
                    }
                }
            }
        }

        let sorted = bestByExtensionID.values.map(\.item).sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        return BetaLocalDiscoveryReport(items: sorted, inaccessibleDirectories: inaccessible)
    }

    public static func discover(
        inAuthorizedDirectories directories: [URL],
        osSupportsWebExtensions: Bool = BetaExtensionCompatibilityGate.currentOSSupportsWebExtensions
    ) -> [BetaMarketExtensionItem] {
        discoverWithReport(
            inAuthorizedDirectories: directories,
            osSupportsWebExtensions: osSupportsWebExtensions
        ).items
    }

    /// 按路径段精确识别 Edge 目录，避免因父目录或用户名包含 `edge` 字样而误判。
    private static func isEdgeBrowserPath(_ url: URL) -> Bool {
        let components = url.pathComponents.map { $0.lowercased() }
        return components.contains(where: { $0 == "microsoft edge" || $0 == "edge" || $0.hasPrefix("microsoft edge ") })
    }

    private static func inferCategory(name: String, description: String) -> BetaMarketCategory {
        let text = "\(name) \(description)".lowercased()
        if text.contains("adblock") || text.contains("ublock") || text.contains("privacy") || text.contains("隐私") || text.contains("拦截") {
            return .privacy
        }
        if text.contains("cookie") || text.contains("proxy") || text.contains("电商") || text.contains("汇率") || text.contains("运营") {
            return .ops
        }
        if text.contains("json") || text.contains("dev") || text.contains("react") || text.contains("vue") || text.contains("debug") || text.contains("开发") {
            return .dev
        }
        if text.contains("dark") || text.contains("theme") || text.contains("style") || text.contains("深色") || text.contains("阅读") {
            return .appearance
        }
        if text.contains("ai") || text.contains("gpt") || text.contains("claude") || text.contains("copilot") {
            return .ai
        }
        if text.contains("video") || text.contains("download") || text.contains("image") || text.contains("视频") || text.contains("下载") || text.contains("图") {
            return .media
        }
        return .efficiency
    }
}

// MARK: - 内置市场与开源精选清单（含外部 JSON 热更新解析）

public enum BetaExtensionCatalog {
    public static let maxRemoteCatalogItems = 500

    /// 解析外部热更新的 JSON 精选清单：
    /// - 强制限制条数上限（<= 500）；
    /// - 强制剥离远端 JSON 中的 `localPath`（防止远端清单诱导读取任意本机文件）；
    /// - 严格校验 `downloadURL` / `storePageURL` 为合法 HTTPS 且下载域名在白名单内。
    public static func parseRemoteCatalog(from data: Data) throws -> [BetaMarketExtensionItem] {
        let decoded = try JSONDecoder().decode([BetaMarketExtensionItem].self, from: data)
        guard !decoded.isEmpty, decoded.count <= maxRemoteCatalogItems else {
            throw WorkspaceError.invalidExtensionManifest
        }
        return decoded.compactMap { item -> BetaMarketExtensionItem? in
            guard !item.id.isEmpty, !item.name.isEmpty, !item.version.isEmpty else { return nil }
            if let dl = item.downloadURL {
                guard let url = URL(string: dl),
                      url.scheme?.lowercased() == "https",
                      let host = url.host,
                      BetaMarketURLResolver.isAllowedDownloadHost(host),
                      !url.path.contains("..") else {
                    return nil
                }
            }
            if let page = item.storePageURL {
                guard let url = URL(string: page),
                      url.scheme?.lowercased() == "https",
                      url.host?.isEmpty == false else {
                    return nil
                }
            }
            let safeIconURL: String? = {
                guard let raw = item.iconImageURL,
                      let url = URL(string: raw),
                      url.scheme?.lowercased() == "https",
                      url.host?.isEmpty == false else {
                    return nil
                }
                return raw
            }()
            return BetaMarketExtensionItem(
                id: item.id,
                logicalID: item.logicalID,
                canonicalKey: item.canonicalKey,
                name: item.name,
                version: item.version,
                origin: item.origin,
                category: item.category,
                sourceLabel: item.sourceLabel,
                descriptionText: item.descriptionText,
                iconSymbol: item.iconSymbol,
                iconTintHex: item.iconTintHex,
                iconImageURL: safeIconURL,
                ratingText: item.ratingText,
                usersCountText: item.usersCountText,
                storePageURL: item.storePageURL,
                downloadURL: item.downloadURL,
                localPath: nil,
                permissionsSummary: item.permissionsSummary,
                evaluation: item.evaluation
            )
        }
    }

    /// 内置精选清单：覆盖 Chrome 商店、Edge 插件市场与开源社区，横跨 8 大功能分类与三档兼容状态。
    /// 注：所有带下载链接的条目均基于真实扩展包清单核验兼容档位，确保默认「符合要求」页签加载后零受限告警。
    public static func builtInItems(
        osSupportsWebExtensions: Bool = BetaExtensionCompatibilityGate.currentOSSupportsWebExtensions
    ) -> [BetaMarketExtensionItem] {
        let raw: [BetaMarketExtensionItem] = [
            // === 一、符合要求（实测零受限告警）===
            // 1. 隐私与拦截（开源 · 实测完全符合）
            BetaMarketExtensionItem(
                id: "curated-privacy-badger",
                logicalID: "chromium:pkehgijcmpdhfbdbbnkijodmdjhbjlgp",
                canonicalKey: "privacy-badger",
                name: "Privacy Badger",
                version: "2026.9.15.2",
                origin: .openSource,
                category: .privacy,
                sourceLabel: L10n.text("开源插件 · Chrome 商店"),
                descriptionText: L10n.text("由 EFF 维护的开源隐私追踪防护扩展，自动识别并拦截隐形跨站追踪器，支持按站点滑动控制放行。"),
                iconSymbol: "PB",
                iconTintHex: "#B45309",
                storePageURL: "https://chromewebstore.google.com/detail/privacy-badger/pkehgijcmpdhfbdbbnkijodmdjhbjlgp",
                downloadURL: "https://clients2.google.com/service/update2/crx?response=redirect&prodversion=130.0&acceptformat=crx2,crx3&x=id%3Dpkehgijcmpdhfbdbbnkijodmdjhbjlgp%26installsource%3Dondemand%26uc",
                permissionsSummary: [L10n.text("声明式网络规则"), L10n.text("工具栏弹窗控制")],
                evaluation: fullEval(
                    core: [L10n.text("自动识别拦截跨站追踪器"), L10n.text("工具栏站点白名单"), L10n.text("设置页持久化")]
                )
            ),
            // 2. 隐私与拦截（开源 · 实测完全符合）
            BetaMarketExtensionItem(
                id: "curated-consent-o-matic",
                logicalID: "chromium:mdjildafknihdffpkfmmpnpoiajfjnjd",
                canonicalKey: "consent-o-matic",
                name: "Consent-O-Matic",
                version: "1.1.3",
                origin: .openSource,
                category: .privacy,
                sourceLabel: L10n.text("开源插件 · GitHub"),
                descriptionText: L10n.text("开源自动处理欧洲与海外站点 Cookie 同意横幅的轻量扩展，按个人隐私偏好静默拒绝非必要追踪。"),
                iconSymbol: "CM",
                iconTintHex: "#15803D",
                storePageURL: "https://chromewebstore.google.com/detail/consent-o-matic/mdjildafknihdffpkfmmpnpoiajfjnjd",
                downloadURL: "https://clients2.google.com/service/update2/crx?response=redirect&prodversion=130.0&acceptformat=crx2,crx3&x=id%3Dmdjildafknihdffpkfmmpnpoiajfjnjd%26installsource%3Dondemand%26uc",
                permissionsSummary: [L10n.text("网页内容脚本"), L10n.text("本地偏好存储")],
                evaluation: fullEval(
                    core: [L10n.text("自动拒绝非必要追踪横幅"), L10n.text("按站点开关与偏好配置")]
                )
            ),
            // 3. 媒体与提取（开源 · 实测完全符合）
            BetaMarketExtensionItem(
                id: "curated-video-speed",
                logicalID: "chromium:nffaoalbilbmmfgbnbgppjihopabppdk",
                canonicalKey: "video-speed-controller",
                name: "Video Speed Controller",
                version: "0.11.2",
                origin: .openSource,
                category: .media,
                sourceLabel: L10n.text("开源插件 · Chrome 商店"),
                descriptionText: L10n.text("为任意网页播放器提供 0.25x 至 4x 快捷键调速、逐帧快进与记忆播放速度，纯轻量网页脚本低占用。"),
                iconSymbol: "2x",
                iconTintHex: "#BE185D",
                storePageURL: "https://chromewebstore.google.com/detail/video-speed-controller/nffaoalbilbmmfgbnbgppjihopabppdk",
                downloadURL: "https://clients2.google.com/service/update2/crx?response=redirect&prodversion=130.0&acceptformat=crx2,crx3&x=id%3Dnffaoalbilbmmfgbnbgppjihopabppdk%26installsource%3Dondemand%26uc",
                permissionsSummary: [L10n.text("网页播放器脚本控制"), L10n.text("快捷键存储")],
                evaluation: fullEval(
                    core: [L10n.text("任意网页视频自定义倍速"), L10n.text("快捷键进退与站点白名单")]
                )
            ),
            // 4. 开发调试（开源 · 实测完全符合）
            BetaMarketExtensionItem(
                id: "curated-jsonvue",
                logicalID: "chromium:chklaanhfefbnpoihckbnefhakgolnmc",
                canonicalKey: "jsonvue",
                name: "JSONVue",
                version: "0.2.3",
                origin: .openSource,
                category: .dev,
                sourceLabel: L10n.text("开源插件 · Chrome 商店"),
                descriptionText: L10n.text("打开接口 JSON 响应时自动排版高亮、支持节点折叠展开与路径复制，轻量稳定无多余权限。"),
                iconSymbol: "{}",
                iconTintHex: "#0F766E",
                storePageURL: "https://chromewebstore.google.com/detail/jsonvue/chklaanhfefbnpoihckbnefhakgolnmc",
                downloadURL: "https://clients2.google.com/service/update2/crx?response=redirect&prodversion=130.0&acceptformat=crx2,crx3&x=id%3Dchklaanhfefbnpoihckbnefhakgolnmc%26installsource%3Dondemand%26uc",
                permissionsSummary: [L10n.text("网页内容脚本"), L10n.text("本地样式存储")],
                evaluation: fullEval(
                    core: [L10n.text("自动格式化与高亮接口数据"), L10n.text("折叠展开与一键复制节点")]
                )
            ),
            // 5. 开发调试（Chrome 商店 · 实测完全符合）
            BetaMarketExtensionItem(
                id: "curated-whatfont",
                logicalID: "chromium:jabopobgcpjmedljpbcaablpmlmfcogm",
                canonicalKey: "whatfont",
                name: "WhatFont",
                version: "3.3.0",
                origin: .chrome,
                category: .dev,
                sourceLabel: L10n.text("Chrome 商店"),
                descriptionText: L10n.text("点击工具栏图标即可在网页上悬停查看文字字体族、字号、字重、行高与颜色，适合设计与前端排查。"),
                iconSymbol: "Aa",
                iconTintHex: "#4F46E5",
                storePageURL: "https://chromewebstore.google.com/detail/whatfont/jabopobgcpjmedljpbcaablpmlmfcogm",
                downloadURL: "https://clients2.google.com/service/update2/crx?response=redirect&prodversion=130.0&acceptformat=crx2,crx3&x=id%3Djabopobgcpjmedljpbcaablpmlmfcogm%26installsource%3Dondemand%26uc",
                permissionsSummary: [L10n.text("读取当前标签页特征"), L10n.text("工具栏弹窗")],
                evaluation: fullEval(
                    core: [L10n.text("悬停识别网页字体与字号"), L10n.text("一键开启退出检查模式")]
                )
            ),
            // 6. 外观与阅读（开源 · 实测完全符合，同时支持原生优先去重）
            BetaMarketExtensionItem(
                id: "curated-dark-reader",
                logicalID: "chromium:eimadpbcbfnmbkopoojfekhnkhdbieeh",
                canonicalKey: "dark-reader",
                name: "Dark Reader",
                version: "4.9.135",
                origin: .openSource,
                category: .appearance,
                sourceLabel: L10n.text("开源插件 · Chrome 商店"),
                descriptionText: L10n.text("跨浏览器热门护眼深色主题扩展，实时分析网页色彩对比度并自动生成柔和暗色外观，支持按站点调节亮度。"),
                iconSymbol: "DR",
                iconTintHex: "#4B5563",
                storePageURL: "https://chromewebstore.google.com/detail/dark-reader/eimadpbcbfnmbkopoojfekhnkhdbieeh",
                downloadURL: "https://clients2.google.com/service/update2/crx?response=redirect&prodversion=130.0&acceptformat=crx2,crx3&x=id%3Deimadpbcbfnmbkopoojfekhnkhdbieeh%26installsource%3Dondemand%26uc",
                permissionsSummary: [L10n.text("网页样式注入"), L10n.text("工具栏控制")],
                evaluation: fullEval(
                    core: [L10n.text("动态深色主题计算"), L10n.text("站点白名单")]
                )
            ),
            // 7. 效率工具（Chrome 商店 · 实测完全符合）
            BetaMarketExtensionItem(
                id: "curated-pip-google",
                logicalID: "chromium:hkgfoiooedgoejojocmhlaklaeopbecg",
                canonicalKey: "picture-in-picture",
                name: "Picture-in-Picture",
                version: "1.14",
                origin: .chrome,
                category: .efficiency,
                sourceLabel: L10n.text("Chrome 商店"),
                descriptionText: L10n.text("一键将当前网页正在播放的视频弹出为悬浮画中画小窗，边查阅资料或操作多环境边观看教程。"),
                iconSymbol: "PiP",
                iconTintHex: "#2563EB",
                storePageURL: "https://chromewebstore.google.com/detail/picture-in-picture-extens/hkgfoiooedgoejojocmhlaklaeopbecg",
                downloadURL: "https://clients2.google.com/service/update2/crx?response=redirect&prodversion=130.0&acceptformat=crx2,crx3&x=id%3Dhkgfoiooedgoejojocmhlaklaeopbecg%26installsource%3Dondemand%26uc",
                permissionsSummary: [L10n.text("网页播放器脚本控制"), L10n.text("工具栏控制")],
                evaluation: fullEval(
                    core: [L10n.text("网页视频一键悬浮画中画"), L10n.text("支持快捷键切换")]
                )
            ),
            // 8. 媒体与提取（AMO 开放库 · 实测完全符合）
            BetaMarketExtensionItem(
                id: "curated-sponsorblock",
                logicalID: "amo:sponsorblock",
                canonicalKey: "sponsorblock",
                name: "SponsorBlock for YouTube",
                version: "6.1.6",
                origin: .amo,
                category: .media,
                sourceLabel: L10n.text("AMO 开放库 · 开源"),
                descriptionText: L10n.text("基于开源社区众包时间戳自动跳过视频中的口播赞助、片头片尾与提醒关注片段，节省观看时间。"),
                iconSymbol: "SB",
                iconTintHex: "#DC2626",
                ratingText: "4.9",
                usersCountText: L10n.text("%lld万+", 150),
                storePageURL: "https://addons.mozilla.org/firefox/addon/sponsorblock/",
                downloadURL: "https://addons.mozilla.org/firefox/downloads/latest/sponsorblock/latest.xpi",
                permissionsSummary: [L10n.text("网页播放器脚本控制"), L10n.text("本地偏好存储")],
                evaluation: fullEval(
                    core: [L10n.text("自动跳过赞助与片头片尾"), L10n.text("按分类自定义跳过策略")]
                )
            ),
            // 9. 媒体与提取（Chrome 商店 · 实测完全符合）
            BetaMarketExtensionItem(
                id: "curated-enhancer-youtube",
                logicalID: "chromium:ponfpcnoihfmfllpaingbgckeeldkhle",
                canonicalKey: "enhancer-for-youtube",
                name: "Enhancer for YouTube",
                version: "3.0.19",
                origin: .chrome,
                category: .media,
                sourceLabel: L10n.text("Chrome 商店"),
                descriptionText: L10n.text("增强视频播放器交互，支持滚轮调节音量、默认清晰度锁定、影院视图与一键循环片段。"),
                iconSymbol: "EY",
                iconTintHex: "#E11D48",
                storePageURL: "https://chromewebstore.google.com/detail/enhancer-for-youtube/ponfpcnoihfmfllpaingbgckeeldkhle",
                downloadURL: "https://clients2.google.com/service/update2/crx?response=redirect&prodversion=130.0&acceptformat=crx2,crx3&x=id%3Dponfpcnoihfmfllpaingbgckeeldkhle%26installsource%3Dondemand%26uc",
                permissionsSummary: [L10n.text("网页播放器脚本控制"), L10n.text("工具栏弹窗")],
                evaluation: fullEval(
                    core: [L10n.text("清晰度锁定与音量滚轮调节"), L10n.text("自定义快捷键与影院模式")]
                )
            ),
            // 10. 跨境与运营（Edge 商店 · 符合要求）
            BetaMarketExtensionItem(
                id: "curated-currency-converter",
                logicalID: "edge:fx-currency-converter",
                canonicalKey: "currency-converter",
                name: L10n.text("跨境汇率自动换算"),
                version: "3.8.4",
                origin: .edge,
                category: .ops,
                sourceLabel: L10n.text("Edge 商店"),
                descriptionText: L10n.text("自动识别海外电商页面中的美元、欧元、英镑与日元价格，悬停即时换算人民币并支持自定义加点估算。"),
                iconSymbol: "¥$",
                iconTintHex: "#0284C7",
                storePageURL: "https://microsoftedge.microsoft.com/addons",
                downloadURL: nil,
                permissionsSummary: [L10n.text("网页文本识别脚本"), L10n.text("工具栏设置")],
                evaluation: fullEval(
                    core: [L10n.text("自动识别主流外币价格"), L10n.text("悬停实时换算显示")]
                )
            ),
            // 11. AI 辅助（Edge 商店 · 符合要求）
            BetaMarketExtensionItem(
                id: "curated-ai-popover",
                logicalID: "edge:ai-quick-reader-popover",
                canonicalKey: "ai-quick-reader",
                name: L10n.text("网页划词 AI 速读胶囊"),
                version: "2.4.1",
                origin: .edge,
                category: .ai,
                sourceLabel: L10n.text("Edge 商店"),
                descriptionText: L10n.text("采用网页悬浮胶囊与工具栏弹窗交互，支持划词解释与长文要点提炼，无需侧边栏即可流畅使用。"),
                iconSymbol: "AI",
                iconTintHex: "#7C3AED",
                storePageURL: "https://microsoftedge.microsoft.com/addons",
                downloadURL: nil,
                permissionsSummary: [L10n.text("网页划词脚本"), L10n.text("工具栏弹窗设置")],
                evaluation: fullEval(
                    core: [L10n.text("网页划词悬浮摘要"), L10n.text("工具栏整页速读总结")]
                )
            ),

            // === 二、部分受限（2A 两栏知情确认，已与真实扩展包权限逐条核对）===
            // 12. 跨境与运营（开源 · 部分受限：实测含 sidePanel + devtools_page，工具栏弹窗核心完整可用）
            BetaMarketExtensionItem(
                id: "curated-cookie-editor",
                logicalID: "chromium:hlkenndednhfkekhgcdicdfddnkalmdm",
                canonicalKey: "cookie-editor",
                name: "Cookie-Editor",
                version: "1.13.0",
                origin: .openSource,
                category: .ops,
                sourceLabel: L10n.text("开源插件 · Chrome 商店"),
                descriptionText: L10n.text("面向多账号运营的轻量 Cookie 查看、编辑与一键导入导出工具，严格作用于当前独立沙盒环境，互不串号。"),
                iconSymbol: "CK",
                iconTintHex: "#D97706",
                storePageURL: "https://chromewebstore.google.com/detail/cookie-editor/hlkenndednhfkekhgcdicdfddnkalmdm",
                downloadURL: "https://clients2.google.com/service/update2/crx?response=redirect&prodversion=130.0&acceptformat=crx2,crx3&x=id%3Dhlkenndednhfkekhgcdicdfddnkalmdm%26installsource%3Dondemand%26uc",
                permissionsSummary: [L10n.text("读写当前环境站点 Cookie"), L10n.text("工具栏弹窗"), L10n.text("侧边栏 / 开发者面板（受限）")],
                evaluation: partialEval(
                    core: [L10n.text("查看与编辑当前页 Cookie"), L10n.text("一键导入导出且严格沙盒隔离")],
                    degraded: [
                        L10n.text("声明了 Chrome 侧边栏视图（sidePanel），当前内核暂不支持侧边栏入口"),
                        L10n.text("声明了开发者工具面板（devtools_page），当前内核暂不支持开发者工具扩展"),
                    ],
                    step3Summary: L10n.text("侧边栏与开发者工具面板入口暂不支持，工具栏弹窗核心功能可正常使用")
                )
            ),
            // 13. 隐私与拦截（开源 · 部分受限：实测含 offscreen 离屏文档权限）
            BetaMarketExtensionItem(
                id: "curated-ublock-lite",
                logicalID: "chromium:ddkjiahejlhfcafbddmgiahcphecmpfh",
                canonicalKey: "ublock-origin-lite",
                name: "uBlock Origin Lite",
                version: "2026.1204.2038",
                origin: .openSource,
                category: .privacy,
                sourceLabel: L10n.text("开源插件 · Chrome / Edge"),
                descriptionText: L10n.text("基于标准声明式规则的开源轻量广告与追踪拦截器，无需后台常驻权限，支持多套精选规则集按站点一键放行。"),
                iconSymbol: "uB",
                iconTintHex: "#991B1B",
                storePageURL: "https://chromewebstore.google.com/detail/ublock-origin-lite/ddkjiahejlhfcafbddmgiahcphecmpfh",
                downloadURL: "https://clients2.google.com/service/update2/crx?response=redirect&prodversion=130.0&acceptformat=crx2,crx3&x=id%3Dddkjiahejlhfcafbddmgiahcphecmpfh%26installsource%3Dondemand%26uc",
                permissionsSummary: [L10n.text("声明式网络规则"), L10n.text("工具栏弹窗控制"), L10n.text("离屏文档（受限）")],
                evaluation: partialEval(
                    core: [L10n.text("声明式规则拦截"), L10n.text("工具栏站点白名单"), L10n.text("设置页持久化")],
                    degraded: [
                        L10n.text("声明了 Chrome 离屏文档权限（offscreen），辅助后台计算将自动降级"),
                    ],
                    step3Summary: L10n.text("声明了离屏文档辅助权限，核心声明式规则拦截与白名单可正常运行")
                )
            ),
            // 14. 开发调试（Chrome 商店 · 部分受限：实测含可选 downloads 权限）
            BetaMarketExtensionItem(
                id: "curated-wappalyzer",
                logicalID: "chromium:gppongmhjkpfnbhagpmjfkannfbllamg",
                canonicalKey: "wappalyzer",
                name: "Wappalyzer",
                version: "6.12.9",
                origin: .chrome,
                category: .dev,
                sourceLabel: L10n.text("Chrome 商店"),
                descriptionText: L10n.text("一键识别目标网站所使用的前端框架、统计脚本、CDN 节点与建站平台，适合竞品分析与前端排查。"),
                iconSymbol: "Wp",
                iconTintHex: "#4F46E5",
                storePageURL: "https://chromewebstore.google.com/detail/wappalyzer-technology-pro/gppongmhjkpfnbhagpmjfkannfbllamg",
                downloadURL: "https://clients2.google.com/service/update2/crx?response=redirect&prodversion=130.0&acceptformat=crx2,crx3&x=id%3Dgppongmhjkpfnbhagpmjfkannfbllamg%26installsource%3Dondemand%26uc",
                permissionsSummary: [L10n.text("读取当前标签页特征"), L10n.text("工具栏弹窗"), L10n.text("下载导出（受限）")],
                evaluation: partialEval(
                    core: [L10n.text("识别建站框架与统计工具"), L10n.text("工具栏图标即时展示明细")],
                    degraded: [
                        L10n.text("声明了可选下载导出权限（downloads），当前内核暂不支持由扩展直接触发下载"),
                    ],
                    step3Summary: L10n.text("可选下载导出接口受限，工具栏实时识别技术栈核心功能可正常使用")
                )
            ),
            // 15. 效率工具（开源 · 部分受限：实测含 bookmarks / history / sessions / notifications）
            BetaMarketExtensionItem(
                id: "curated-vimium",
                logicalID: "chromium:dbepggeogbaibhgnhhndojpepiihcmeb",
                canonicalKey: "vimium",
                name: "Vimium",
                version: "2.4.2",
                origin: .openSource,
                category: .efficiency,
                sourceLabel: L10n.text("开源插件 · Chrome 商店"),
                descriptionText: L10n.text("面向键盘流用户的网页快捷导航扩展，支持链接字母提示跳转、快速滚动与标签页切换。"),
                iconSymbol: "Vi",
                iconTintHex: "#15803D",
                storePageURL: "https://chromewebstore.google.com/detail/vimium/dbepggeogbaibhgnhhndojpepiihcmeb",
                downloadURL: "https://clients2.google.com/service/update2/crx?response=redirect&prodversion=130.0&acceptformat=crx2,crx3&x=id%3Ddbepggeogbaibhgnhhndojpepiihcmeb%26installsource%3Dondemand%26uc",
                permissionsSummary: [L10n.text("网页内容脚本"), L10n.text("快捷键导航"), L10n.text("书签与历史搜索（受限）")],
                evaluation: partialEval(
                    core: [L10n.text("链接字母提示跳转"), L10n.text("纯键盘滚动与标签切换")],
                    degraded: [
                        L10n.text("声明了书签、历史、会话恢复与系统通知权限（bookmarks / history / sessions / notifications），对应搜索项暂不可用"),
                    ],
                    step3Summary: L10n.text("书签与历史记录搜索受限，核心网页链接提示与键盘滚动可正常使用")
                )
            ),
            // 16. 效率工具（Chrome 商店 · 部分受限：实测含 sidePanel + offscreen）
            BetaMarketExtensionItem(
                id: "curated-immersive-translate",
                logicalID: "chromium:bpoadfkcbjbfhfodiogcnhhhpibjhbnh",
                canonicalKey: "immersive-translate",
                name: L10n.text("沉浸式双语翻译"),
                version: "1.35.4",
                origin: .chrome,
                category: .efficiency,
                sourceLabel: L10n.text("Chrome / Edge 商店"),
                descriptionText: L10n.text("双语对照网页翻译与划词释义，支持快捷键整页译文切换、鼠标悬停即时翻译与主流视频双语字幕对照。"),
                iconSymbol: "译",
                iconTintHex: "#DB2777",
                storePageURL: "https://chromewebstore.google.com/detail/immersive-translate/bpoadfkcbjbfhfodiogcnhhhpibjhbnh",
                downloadURL: "https://clients2.google.com/service/update2/crx?response=redirect&prodversion=130.0&acceptformat=crx2,crx3&x=id%3Dbpoadfkcbjbfhfodiogcnhhhpibjhbnh%26installsource%3Dondemand%26uc",
                permissionsSummary: [L10n.text("网页内容注入"), L10n.text("工具栏弹窗"), L10n.text("侧边栏 / 离屏文档（受限）")],
                evaluation: partialEval(
                    core: [
                        L10n.text("网页双语对照翻译"),
                        L10n.text("工具栏快捷切换与语言设置"),
                        L10n.text("划词浮窗释义"),
                    ],
                    degraded: [
                        L10n.text("声明了 Chrome 侧边栏视图（sidePanel），当前内核暂不支持侧边栏入口"),
                        L10n.text("声明了 Chrome 离屏文档权限（offscreen），辅助后台任务将自动降级"),
                    ],
                    step3Summary: L10n.text("侧边栏与离屏文档辅助权限受限，核心网页双语对照翻译与划词释义可正常使用")
                )
            ),
            // 17. 媒体与提取（Edge 商店 · 部分受限 2A）
            BetaMarketExtensionItem(
                id: "curated-image-grabber",
                logicalID: "edge:ecommerce-image-grabber",
                canonicalKey: "image-grabber",
                name: L10n.text("商品主图批量提取助手"),
                version: "4.2.0",
                origin: .edge,
                category: .media,
                sourceLabel: L10n.text("Edge 商店"),
                descriptionText: L10n.text("一键解析电商详情页高清主图、规格色块图与视频封面，支持按分辨率筛选并打包保存。"),
                iconSymbol: "图",
                iconTintHex: "#EA580C",
                storePageURL: "https://microsoftedge.microsoft.com/addons",
                downloadURL: nil,
                permissionsSummary: [L10n.text("网页图片解析"), L10n.text("下载目录接管（受限）")],
                evaluation: partialEval(
                    core: [
                        L10n.text("提取页面高清原图与尺寸过滤"),
                        L10n.text("弹窗内批量勾选预览"),
                    ],
                    degraded: [
                        L10n.text("自动分目录静默下载（当前内核暂不支持，改由标准保存流程处理）"),
                    ],
                    step3Summary: L10n.text("下载目录接管权限受限，自动降级为标准保存")
                )
            ),

            // === 三、不满足已置灰（核心依赖不支持，禁止加载）===
            // 18. 外观与阅读（开源 · 不满足置灰：实测必选 webRequestBlocking）
            BetaMarketExtensionItem(
                id: "curated-stylus",
                logicalID: "chromium:clngdbkpkpeebahjckkjfobafhncgmne",
                canonicalKey: "stylus",
                name: "Stylus",
                version: "2.4.18",
                origin: .openSource,
                category: .appearance,
                sourceLabel: L10n.text("开源插件 · GitHub"),
                descriptionText: L10n.text("开源自定义网页样式管理器，最新版依赖阻塞式网络请求拦截与 Chrome 专属扩展接口。"),
                iconSymbol: "St",
                iconTintHex: "#0F766E",
                storePageURL: "https://chromewebstore.google.com/detail/stylus/clngdbkpkpeebahjckkjfobafhncgmne",
                downloadURL: nil,
                permissionsSummary: [L10n.text("阻塞式网络拦截（不支持）"), L10n.text("离屏文档与侧边栏（不支持）")],
                evaluation: blockedEval(
                    reason: L10n.text("扩展包声明了阻塞式网络拦截（webRequestBlocking）等必选核心权限，当前 Safari 内核不支持，无法加载。"),
                    altHint: L10n.text("护眼暗色排版建议使用同分类下完全兼容的 Dark Reader，或启用 Safarier 顶栏原生深浅色模式。")
                )
            ),
            // 19. AI 辅助（Edge 商店 · 不满足置灰）
            BetaMarketExtensionItem(
                id: "curated-sidebar-ai",
                logicalID: "edge:sidebar-only-ai-assistant",
                canonicalKey: "sidebar-ai",
                name: L10n.text("纯侧边栏 AI 助手"),
                version: "5.3.1",
                origin: .edge,
                category: .ai,
                sourceLabel: L10n.text("Edge / Chrome 商店"),
                descriptionText: L10n.text("常驻浏览器右侧栏的对话与网页总结工具，强依赖侧边栏视图与离屏长连接文档。"),
                iconSymbol: "SB",
                iconTintHex: "#6D28D9",
                storePageURL: "https://microsoftedge.microsoft.com/addons",
                downloadURL: nil,
                permissionsSummary: [L10n.text("侧边栏专属视图（不支持）"), L10n.text("离屏文档（不支持）")],
                evaluation: blockedEval(
                    reason: L10n.text("该扩展仅提供侧边栏视图入口，当前 Safari 内核暂不支持侧边栏扩展，安装后无法打开主界面。"),
                    altHint: L10n.text("建议使用同分类下符合要求的「网页划词 AI 速读胶囊」。")
                )
            ),
            // 20. 跨境与运营（Chrome 商店 · 不满足置灰：代理冲突）
            BetaMarketExtensionItem(
                id: "curated-switchyomega",
                logicalID: "chromium:padekgcemlokbadohgkifijomclgjgif",
                canonicalKey: "switchyomega",
                name: "SwitchyOmega",
                version: "2.5.21",
                origin: .chrome,
                category: .ops,
                sourceLabel: L10n.text("Chrome 商店"),
                descriptionText: L10n.text("通过接管浏览器全局代理配置实现多情景模式与域名分流切换。"),
                iconSymbol: "Ω",
                iconTintHex: "#0369A1",
                storePageURL: "https://chromewebstore.google.com/detail/proxy-switchyomega/padekgcemlokbadohgkifijomclgjgif",
                downloadURL: nil,
                permissionsSummary: [L10n.text("浏览器代理接管（冲突）"), L10n.text("阻塞式网络拦截（不支持）")],
                evaluation: blockedEval(
                    reason: L10n.text("强依赖浏览器全局代理接管权限，当前 Safari 内核不支持且会与 Safarier 单环境独立代理隔离冲突。"),
                    altHint: L10n.text("无需此扩展：请直接使用 Safarier 左侧「代理与订阅」工作台按环境独立配置代理。")
                )
            ),
            // 21. 开发调试（Chrome 商店 · 不满足置灰：远程调试器）
            BetaMarketExtensionItem(
                id: "curated-debugger-panel",
                logicalID: "chromium:debugger-devtools-panel",
                canonicalKey: "debugger-panel",
                name: "DevTools Protocol Inspector",
                version: "3.0.0",
                origin: .chrome,
                category: .dev,
                sourceLabel: L10n.text("Chrome 商店"),
                descriptionText: L10n.text("通过附着远程调试协议在开发者工具面板内抓包与拦截请求。"),
                iconSymbol: "DP",
                iconTintHex: "#0F766E",
                storePageURL: "https://chromewebstore.google.com",
                downloadURL: nil,
                permissionsSummary: [L10n.text("远程调试器附着（不支持）"), L10n.text("开发者工具面板（不支持）")],
                evaluation: blockedEval(
                    reason: L10n.text("声明了远程调试器附着与纯开发者工具面板入口，当前 Safari 内核暂不支持调试协议附着。"),
                    altHint: L10n.text("请直接使用 Safari 原生网页检查器（⌥⌘I）。")
                )
            ),
            // 22. 媒体与提取（Edge 商店 · 不满足置灰：外部桌面伴侣宿主）
            BetaMarketExtensionItem(
                id: "curated-native-downloader",
                logicalID: "edge:desktop-downloader-companion",
                canonicalKey: "desktop-downloader",
                name: L10n.text("桌面多线程下载器伴侣"),
                version: "6.42.18",
                origin: .edge,
                category: .media,
                sourceLabel: L10n.text("Edge 商店"),
                descriptionText: L10n.text("拦截浏览器下载链接并转发至外部桌面多线程下载器客户端。"),
                iconSymbol: "DL",
                iconTintHex: "#0284C7",
                storePageURL: "https://microsoftedge.microsoft.com/addons",
                downloadURL: nil,
                permissionsSummary: [L10n.text("外部桌面宿主（不支持）"), L10n.text("下载接管（不支持）")],
                evaluation: blockedEval(
                    reason: L10n.text("必须与外部桌面下载器客户端通信且无独立网页能力，无法在独立沙盒内运行。"),
                    altHint: L10n.text("建议右键复制下载链接后，直接交给本机下载软件处理。"),
                    requiresNativeHost: true
                )
            ),
        ]

        guard !osSupportsWebExtensions else { return raw }
        let lowOSReason = L10n.text("当前 macOS 版本低于原生 Safari 扩展运行要求（需 macOS 15.4 及以上），暂不允许加载。")
        return raw.map { item in
            BetaMarketExtensionItem(
                id: item.id,
                logicalID: item.logicalID,
                canonicalKey: item.canonicalKey,
                name: item.name,
                version: item.version,
                origin: item.origin,
                category: item.category,
                sourceLabel: item.sourceLabel,
                descriptionText: item.descriptionText,
                iconSymbol: item.iconSymbol,
                iconTintHex: item.iconTintHex,
                iconImageURL: item.iconImageURL,
                ratingText: item.ratingText,
                usersCountText: item.usersCountText,
                storePageURL: item.storePageURL,
                downloadURL: item.downloadURL,
                localPath: item.localPath,
                permissionsSummary: item.permissionsSummary,
                evaluation: BetaCompatibilityEvaluation(
                    verdict: .incompatible,
                    blockReason: lowOSReason,
                    alternativeHint: L10n.text("请升级至 macOS 15.4 及以上版本后再加载扩展。"),
                    requiresNativeHost: item.evaluation.requiresNativeHost,
                    layers: [
                        BetaCompatibilityLayerStep(title: L10n.text("1. 环境与结构准入"), status: .failed, detail: lowOSReason),
                        BetaCompatibilityLayerStep(title: L10n.text("2. 核心能力与冲突检测"), status: .skipped, detail: L10n.text("系统版本未达门槛")),
                        BetaCompatibilityLayerStep(title: L10n.text("3. 辅助能力降级评估"), status: .skipped, detail: L10n.text("已中止")),
                        BetaCompatibilityLayerStep(title: L10n.text("4. Safari 引擎装载预检"), status: .skipped, detail: L10n.text("已拦截")),
                    ]
                )
            )
        }
    }

    private static func fullEval(core: [String]) -> BetaCompatibilityEvaluation {
        BetaCompatibilityEvaluation(
            verdict: .compatible,
            coreCapabilities: core,
            layers: [
                BetaCompatibilityLayerStep(title: L10n.text("1. 环境与结构准入"), status: .passed, detail: L10n.text("标准现代 Web 扩展包，安全边界与结构校验通过")),
                BetaCompatibilityLayerStep(title: L10n.text("2. 核心能力与冲突检测"), status: .passed, detail: L10n.text("无浏览器专属底层接口冲突，核心功能完整支持")),
                BetaCompatibilityLayerStep(title: L10n.text("3. 辅助能力降级评估"), status: .passed, detail: L10n.text("全部声明能力均在当前 Safari 内核支持范围内")),
                BetaCompatibilityLayerStep(title: L10n.text("4. Safari 引擎装载预检"), status: .pending, detail: L10n.text("加载入库前将执行本机实时装载预演确保零报错")),
            ]
        )
    }

    private static func partialEval(
        core: [String],
        degraded: [String],
        step3Summary: String
    ) -> BetaCompatibilityEvaluation {
        BetaCompatibilityEvaluation(
            verdict: .partial,
            coreCapabilities: core,
            degradedCapabilities: degraded,
            layers: [
                BetaCompatibilityLayerStep(title: L10n.text("1. 环境与结构准入"), status: .passed, detail: L10n.text("扩展清单合法，资源与安全校验通过")),
                BetaCompatibilityLayerStep(title: L10n.text("2. 核心能力与冲突检测"), status: .passed, detail: L10n.text("核心网页脚本与工具栏弹窗入口完整受支持")),
                BetaCompatibilityLayerStep(title: L10n.text("3. 辅助能力降级评估"), status: .warning, detail: step3Summary),
                BetaCompatibilityLayerStep(title: L10n.text("4. Safari 引擎装载预检"), status: .pending, detail: L10n.text("知情确认后将执行引擎预演并加载")),
            ]
        )
    }

    private static func blockedEval(
        reason: String,
        altHint: String,
        requiresNativeHost: Bool = false
    ) -> BetaCompatibilityEvaluation {
        BetaCompatibilityEvaluation(
            verdict: .incompatible,
            blockReason: reason,
            alternativeHint: altHint,
            requiresNativeHost: requiresNativeHost,
            layers: [
                BetaCompatibilityLayerStep(title: L10n.text("1. 环境与结构准入"), status: .passed, detail: L10n.text("扩展包结构与清单可解析")),
                BetaCompatibilityLayerStep(title: L10n.text("2. 核心能力与冲突检测"), status: .failed, detail: reason),
                BetaCompatibilityLayerStep(title: L10n.text("3. 辅助能力降级评估"), status: .skipped, detail: L10n.text("核心不满足要求，已中止")),
                BetaCompatibilityLayerStep(title: L10n.text("4. Safari 引擎装载预检"), status: .skipped, detail: L10n.text("已置灰拦截，禁止入库")),
            ]
        )
    }
}

// MARK: - 从正式版只读导入与脱敏测试诊断

public struct BetaStableImportSummary: Equatable, Sendable {
    public let importedProfiles: Int
    public let importedExtensions: Int

    public init(importedProfiles: Int, importedExtensions: Int) {
        self.importedProfiles = importedProfiles
        self.importedExtensions = importedExtensions
    }
}

/// 遵循 B1：仅单向只读读取正式版数据目录，按需复制环境或原生扩展到测试版工作区，绝不写入正式版目录。
public enum BetaStableWorkspaceImporter {
    public static func importReadOnlyFromStable(
        stableRoot: URL,
        into betaWorkspace: SafarierWorkspace
    ) throws -> BetaStableImportSummary {
        let stableWorkspace = SafarierWorkspace(root: stableRoot)
        guard stableRoot.resolvingSymlinksInPath().standardizedFileURL != betaWorkspace.root.resolvingSymlinksInPath().standardizedFileURL else {
            return BetaStableImportSummary(importedProfiles: 0, importedExtensions: 0)
        }

        let stableProfiles = (try? stableWorkspace.profiles.all()) ?? []
        let existingProfiles = (try? betaWorkspace.profiles.all()) ?? []
        let existingProfileIDs = Set(existingProfiles.map(\.id))
        let existingProxyIDs = Set(((try? betaWorkspace.proxies.all()) ?? []).map(\.id))
        let existingSubscriptionIDs = Set(((try? betaWorkspace.subscriptions.all()) ?? []).map(\.id))
        let existingGroupIDs = Set(((try? betaWorkspace.profileGroups.all()) ?? []).map(\.id))
        var importedProfiles = 0
        for rawProfile in stableProfiles where !existingProfileIDs.contains(rawProfile.id) {
            // 清理在测试版独立目录中尚不存在的代理/订阅/分组外键，防止导入后的环境因悬空外键启动失败。
            var sanitized = rawProfile
            if let proxyID = sanitized.proxyID, !existingProxyIDs.contains(proxyID) {
                sanitized.proxyID = nil
            }
            if let subID = sanitized.subscriptionID, !existingSubscriptionIDs.contains(subID) {
                sanitized.subscriptionID = nil
                sanitized.nodeName = nil
            }
            if let groupID = sanitized.groupID, !existingGroupIDs.contains(groupID) {
                sanitized.groupID = nil
            }
            try betaWorkspace.profiles.insert(sanitized)
            importedProfiles += 1
        }

        let stableExtensions = (try? stableWorkspace.extensionRecords()) ?? []
        var importedExtensions = 0
        for record in stableExtensions {
            let resourceDir = stableWorkspace.extensionResourceDirectory(for: record)
            guard FileManager.default.fileExists(atPath: resourceDir.path) else { continue }
            if (try? betaWorkspace.importOrUpgradeExtension(
                from: resourceDir,
                logicalID: record.logicalID,
                allowSameVersionReinstall: false,
                sourceKindOverride: record.sourceKind,
                allowCrossBrowserArchives: false
            )) != nil {
                importedExtensions += 1
            }
        }

        return BetaStableImportSummary(importedProfiles: importedProfiles, importedExtensions: importedExtensions)
    }
}

/// 脱敏测试版兼容误差报告生成器：仅包含规则基线、系统版本与体检判定统计，绝不含本地路径、账号或环境数据。
public enum BetaCompatibilityDiagnosticsExporter {
    public static func buildRedactedSummary(
        settings: BetaMarketplaceSettings,
        items: [BetaMarketExtensionItem],
        osVersionText: String = ProcessInfo.processInfo.operatingSystemVersionString
    ) -> String {
        let compatibleCount = items.filter { $0.evaluation.verdict == .compatible }.count
        let partialCount = items.filter { $0.evaluation.verdict == .partial }.count
        let blockedCount = items.filter { $0.evaluation.verdict == .incompatible }.count
        return [
            "Safarier Beta Compatibility Summary",
            "Channel: beta",
            "RuleBaseline: \(settings.ruleBaselineVersion)",
            "OS: \(osVersionText)",
            "Evaluated: total=\(items.count), compatible=\(compatibleCount), partial=\(partialCount), incompatible=\(blockedCount)",
        ].joined(separator: "\n")
    }
}
