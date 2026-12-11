import Foundation
import XCTest
@testable import SafarierCore

final class BuildChannelAndBetaMarketplaceTests: XCTestCase {
    // MARK: - 测试版四层兼容门禁、精选清单与本机发现（S1–S15）

    func testFourLayerGateEvaluatesCompatiblePartialBlockedAndLowOS() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BetaGateTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. 完全符合要求（S3）
        let okDir = dir.appendingPathComponent("ok-ext", isDirectory: true)
        try writeManifest(
            to: okDir,
            json: #"{"manifest_version":3,"name":"Clean Rules","version":"1.0.0","action":{"default_popup":"popup.html"},"permissions":["storage","declarativeNetRequest"]}"#
        )
        let okManifest = try WebExtensionManifest.load(from: okDir)
        let okEval = BetaExtensionCompatibilityGate.evaluateStatic(manifest: okManifest, osSupportsWebExtensions: true)
        XCTAssertEqual(okEval.verdict, .compatible)
        XCTAssertNil(okEval.blockReason)

        // 2. 部分受限（S5 / 2A）
        let partialDir = dir.appendingPathComponent("partial-ext", isDirectory: true)
        try writeManifest(
            to: partialDir,
            json: #"{"manifest_version":3,"name":"Bilingual Helper","version":"1.2.0","action":{"default_popup":"popup.html"},"permissions":["storage","notifications"]}"#
        )
        let partialManifest = try WebExtensionManifest.load(from: partialDir)
        let partialEval = BetaExtensionCompatibilityGate.evaluateStatic(manifest: partialManifest, osSupportsWebExtensions: true)
        XCTAssertEqual(partialEval.verdict, .partial)
        XCTAssertFalse(partialEval.coreCapabilities.isEmpty)
        XCTAssertFalse(partialEval.degradedCapabilities.isEmpty)

        // 3. 代理接管冲突 → 不满足置灰并给出替代建议（S4）
        let proxyDir = dir.appendingPathComponent("proxy-ext", isDirectory: true)
        try writeManifest(
            to: proxyDir,
            json: #"{"manifest_version":3,"name":"Global Proxy Switch","version":"2.0.0","action":{"default_popup":"popup.html"},"permissions":["proxy"]}"#
        )
        let proxyManifest = try WebExtensionManifest.load(from: proxyDir)
        let proxyEval = BetaExtensionCompatibilityGate.evaluateStatic(manifest: proxyManifest, osSupportsWebExtensions: true)
        XCTAssertEqual(proxyEval.verdict, .incompatible)
        XCTAssertNotNil(proxyEval.blockReason)
        XCTAssertNotNil(proxyEval.alternativeHint)

        // 4. macOS 版本不足 → 全部置灰（S11）
        let lowOSEval = BetaExtensionCompatibilityGate.evaluateStatic(manifest: okManifest, osSupportsWebExtensions: false)
        XCTAssertEqual(lowOSEval.verdict, .incompatible)
        XCTAssertTrue(lowOSEval.blockReason?.contains("15.4") == true)
    }

    func testEnginePreflightFailureTurnsStaticPassIntoBlocked() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BetaPreflightTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeManifest(
            to: dir,
            json: #"{"manifest_version":3,"name":"Preflight Target","version":"1.0.0","action":{"default_popup":"popup.html"}}"#
        )

        let (_, passed) = await BetaExtensionCompatibilityGate.evaluateLocalPackage(
            at: dir,
            osSupportsWebExtensions: true,
            enginePreflight: { _ in nil }
        )
        XCTAssertEqual(passed.verdict, .compatible)
        XCTAssertEqual(passed.layers.last?.status, .passed)

        let (_, failed) = await BetaExtensionCompatibilityGate.evaluateLocalPackage(
            at: dir,
            osSupportsWebExtensions: true,
            enginePreflight: { _ in "Safari 引擎预检失败：模拟非标准后台字段" }
        )
        XCTAssertEqual(failed.verdict, .incompatible)
        XCTAssertEqual(failed.layers.last?.status, .failed)
        XCTAssertTrue(failed.blockReason?.contains("非标准后台字段") == true)
    }

    func testResolveInstallStateHandlesNativePriorityAndUpgradeRegressionBlock() {
        let nativeDarkReader = SafarierExtensionRecord(
            name: "Dark Reader for Safari",
            version: "1.5.8",
            manifestVersion: 3,
            logicalID: "safari:dark-reader",
            sourceKind: "app"
        )
        let marketDarkReader = BetaMarketExtensionItem(
            id: "mk-dr",
            logicalID: "chromium:eimadpbcbfnmbkopoojfekhnkhdbieeh",
            canonicalKey: "dark-reader",
            name: "Dark Reader",
            version: "4.9.96",
            origin: .openSource,
            category: .appearance,
            sourceLabel: "开源",
            descriptionText: "",
            iconSymbol: "DR",
            iconTintHex: "#333333",
            evaluation: BetaCompatibilityEvaluation(verdict: .compatible)
        )
        // S7：已有官方原生 Safari 版 → 优先防重复
        XCTAssertEqual(
            BetaExtensionCompatibilityGate.resolveInstallState(for: marketDarkReader, in: [nativeDarkReader]),
            .nativeSafariInstalled(nativeDarkReader)
        )

        // S6：已装同源旧版，新版变不兼容 → 拦截升级保留旧版
        let installedJSON = SafarierExtensionRecord(
            name: "JSON Formatter Pro",
            version: "2.1.0",
            manifestVersion: 3,
            logicalID: "chromium:json-pro",
            sourceKind: "beta-market:chrome"
        )
        let brokenUpgrade = BetaMarketExtensionItem(
            id: "mk-json-v3",
            logicalID: "chromium:json-pro",
            name: "JSON Formatter Pro",
            version: "3.0.0",
            origin: .chrome,
            category: .dev,
            sourceLabel: "Chrome",
            descriptionText: "",
            iconSymbol: "{}",
            iconTintHex: "#0F766E",
            evaluation: BetaCompatibilityEvaluation(verdict: .incompatible, blockReason: "新增远程调试器强依赖")
        )
        let state = BetaExtensionCompatibilityGate.resolveInstallState(for: brokenUpgrade, in: [installedJSON])
        if case .upgradeBlockedIncompatible(let rec, let newVer, let reason) = state {
            XCTAssertEqual(rec.id, installedJSON.id)
            XCTAssertEqual(newVer, "3.0.0")
            XCTAssertEqual(reason, "新增远程调试器强依赖")
        } else {
            XCTFail("应触发升级防回归置灰，实际为 \(state)")
        }

        // 全 5 态完整核对：.notInstalled / .installed / .upgradeAvailable / .nativeSafariInstalled（含 zip/unpacked 不误判原生 Safari）
        let zipInstalled = SafarierExtensionRecord(
            name: "Clean Tool",
            version: "1.0.0",
            manifestVersion: 3,
            logicalID: "chromium:cleantool",
            sourceKind: "zip"
        )
        let cleanToolV1 = BetaMarketExtensionItem(
            id: "mk-clean-1",
            logicalID: "chromium:cleantool",
            canonicalKey: "clean-tool",
            name: "Clean Tool",
            version: "1.0.0",
            origin: .openSource,
            category: .efficiency,
            sourceLabel: "开源",
            descriptionText: "",
            iconSymbol: "CT",
            iconTintHex: "#0F766E",
            evaluation: BetaCompatibilityEvaluation(verdict: .compatible)
        )
        let cleanToolV2 = BetaMarketExtensionItem(
            id: "mk-clean-2",
            logicalID: "chromium:cleantool",
            canonicalKey: "clean-tool",
            name: "Clean Tool",
            version: "2.0.0",
            origin: .openSource,
            category: .efficiency,
            sourceLabel: "开源",
            descriptionText: "",
            iconSymbol: "CT",
            iconTintHex: "#0F766E",
            evaluation: BetaCompatibilityEvaluation(verdict: .compatible)
        )
        XCTAssertEqual(BetaExtensionCompatibilityGate.resolveInstallState(for: cleanToolV1, in: []), .notInstalled)
        XCTAssertEqual(BetaExtensionCompatibilityGate.resolveInstallState(for: cleanToolV1, in: [zipInstalled]), .installed(zipInstalled))
        XCTAssertEqual(
            BetaExtensionCompatibilityGate.resolveInstallState(for: cleanToolV2, in: [zipInstalled]),
            .upgradeAvailable(installed: zipInstalled, newVersion: "2.0.0")
        )

        // unpacked 同样不得误判为原生 Safari
        let unpackedInstalled = SafarierExtensionRecord(
            name: "Clean Tool",
            version: "1.0.0",
            manifestVersion: 3,
            logicalID: "chromium:cleantool",
            sourceKind: "unpacked"
        )
        XCTAssertEqual(
            BetaExtensionCompatibilityGate.resolveInstallState(for: cleanToolV2, in: [unpackedInstalled]),
            .upgradeAvailable(installed: unpackedInstalled, newVersion: "2.0.0")
        )

        // appex 与无 sourceKind 但含原生 Bundle ID 的历史记录视为原生 Safari 版
        let nativeBundleRecord = SafarierExtensionRecord(
            name: "Dark Reader for Safari",
            version: "1.0.0",
            manifestVersion: 3,
            logicalID: "com.example.darkreader.safari",
            sourceKind: nil
        )
        XCTAssertEqual(
            BetaExtensionCompatibilityGate.resolveInstallState(for: marketDarkReader, in: [nativeBundleRecord]),
            .nativeSafariInstalled(nativeBundleRecord)
        )
    }

    func testURLResolverAcceptsChromeEdgeOpenSourceAndRejectsUnsafeInputs() {
        let chromeID = "ddkjiahejlhfcafbddmgiahcphecmpfh"
        if case .chromeStoreCRX(let id, let dl) = BetaMarketURLResolver.resolve("https://chromewebstore.google.com/detail/ublock-origin-lite/\(chromeID)") {
            XCTAssertEqual(id, chromeID)
            XCTAssertEqual(dl.scheme, "https")
        } else {
            XCTFail("应识别 Chrome 商店链接")
        }

        if case .edgeStoreCRX(let id, _) = BetaMarketURLResolver.resolve("https://microsoftedge.microsoft.com/addons/detail/example/\(chromeID)") {
            XCTAssertEqual(id, chromeID)
        } else {
            XCTFail("应识别 Edge 商店链接")
        }

        if case .openSourceArchive(_, let ext) = BetaMarketURLResolver.resolve("https://github.com/gorhill/uBlock/releases/download/v1.0/ubol.zip") {
            XCTAssertEqual(ext, "zip")
        } else {
            XCTFail("应识别 GitHub 开源压缩包链接")
        }

        if case .chromeStoreCRX(let id, let dl) = BetaMarketURLResolver.resolve("https://chromewebstore.google.com/detail/ublock-origin-lite/\(chromeID.uppercased())") {
            XCTAssertEqual(id, chromeID)
            XCTAssertEqual(dl.scheme, "https")
        } else {
            XCTFail("应识别大小写混合的 Chrome 商店链接")
        }

        // 本机/内网/IPv6 私有与映射地址拦截回归（含 Darwin 前导零绕过、TUN Fake-IP、本地 NAT64 与特殊域名）
        for blockedHost in [
            "localhost",
            "localhost.",
            "local",
            "localhost.localdomain",
            "foo.local",
            "127.0.0.1",
            "127.1",
            "0177.0.0.1",
            "012.0.0.1",
            "0251.254.169.254",
            "2130706433",
            "0x7f000001",
            "10.0.0.1",
            "10.1",
            "172.16.5.1",
            "192.168.1.2",
            "100.64.0.1",
            "169.254.169.254",
            "198.18.0.1",
            "198.19.255.254",
            "::1",
            "[::1]",
            "::",
            "fc00::1",
            "fd12:3456:789a::1",
            "fe80::1%en0",
            "fec0::1",
            "64:ff9b::127.0.0.1",
            "64:ff9b:1::1",
            "::ffff:127.0.0.1",
            "::ffff:192.168.0.5",
        ] {
            XCTAssertTrue(BetaMarketURLResolver.isDisallowedLocalOrPrivateHost(blockedHost), "应拦截私网/本机地址：\(blockedHost)")
        }
        for allowedHost in ["addons.mozilla.org", "clients2.google.com", "8.8.8.8", "2606:4700:4700::1111"] {
            XCTAssertFalse(BetaMarketURLResolver.isDisallowedLocalOrPrivateHost(allowedHost), "不应误拦公网地址：\(allowedHost)")
        }

        // 图标白名单与重定向 CDN 白名单契约
        for allowedIcon in ["addons.mozilla.org", "addons.cdn.mozilla.net", "scriptcat.org", "cdn.scriptcat.org"] {
            XCTAssertTrue(BetaMarketURLResolver.isAllowedIconHost(allowedIcon), "应放行官方图标主机：\(allowedIcon)")
        }
        for blockedIcon in ["evil-scriptcat.org", "attacker.example.com", "127.0.0.1", "0177.0.0.1", "198.18.0.1"] {
            XCTAssertFalse(BetaMarketURLResolver.isAllowedIconHost(blockedIcon), "应拒绝非官方或私网图标主机：\(blockedIcon)")
        }
        for allowedRedirect in [
            "clients2.google.com",
            "clients2.googleusercontent.com",
            "edge.microsoft.com",
            "msedgeextensions.sf.tlu.dl.delivery.mp.microsoft.com",
            "addons.mozilla.org",
            "addons.cdn.mozilla.net",
            "github.com",
            "objects.githubusercontent.com",
            "release-assets.githubusercontent.com",
            "raw.githubusercontent.com",
            "codeload.github.com",
            "scriptcat.org",
            "greasyfork.org",
            "www.greasyfork.org",
            "api.greasyfork.org",
            "update.greasyfork.org",
            "sleazyfork.org",
            "www.sleazyfork.org",
            "update.sleazyfork.org",
            "openuserjs.org",
            "gist.github.com",
            "gist.githubusercontent.com",
            "userstyles.world",
            "www.userstyles.world",
        ] {
            XCTAssertTrue(BetaMarketURLResolver.isAllowedRedirectHost(allowedRedirect), "应放行官方重定向主机：\(allowedRedirect)")
        }
        for blockedRedirect in ["evil.invalid", "0177.0.0.1", "198.18.0.1", "64:ff9b:1::1", "github.com.evil.invalid"] {
            XCTAssertFalse(BetaMarketURLResolver.isAllowedRedirectHost(blockedRedirect), "应拒绝非官方或私网重定向主机：\(blockedRedirect)")
        }

        XCTAssertNil(BetaMarketURLResolver.resolve("http://github.com/a/b/c.zip"))
        XCTAssertNil(BetaMarketURLResolver.resolve("https://user:pass@github.com/a/b/c.zip"))
        XCTAssertNil(BetaMarketURLResolver.resolve("https://evil.invalid/a.zip"))
        XCTAssertNil(BetaMarketURLResolver.resolve("https://github.com/a/b/../../secret.zip"))
        XCTAssertNil(BetaMarketURLResolver.resolve("not-a-url"))
    }

    func testBuiltInCatalogCoversThreeOriginsAllCategoriesAndLocalDiscoveryDeduplicates() throws {
        let catalog = BetaExtensionCatalog.builtInItems(osSupportsWebExtensions: true)
        XCTAssertEqual(catalog.count, 16, "内置精选应仅包含 14 款实测可直装扩展与 2 款真实不兼容示例，无任何虚构占位项")
        XCTAssertTrue(catalog.contains(where: { $0.evaluation.verdict == .compatible }))
        XCTAssertTrue(catalog.contains(where: { $0.evaluation.verdict == .partial }))
        XCTAssertTrue(catalog.contains(where: { $0.evaluation.verdict == .incompatible }))

        // 核对实测 CRX 校准档位：完全干净项归 .compatible，含受限/阻塞权限项如实归位，6 个虚构占位项已彻底清除
        let byID = Dictionary(uniqueKeysWithValues: catalog.map { ($0.id, $0) })
        for removedPlaceholderID in [
            "curated-clearurls",
            "curated-currency-converter",
            "curated-ai-popover",
            "curated-image-grabber",
            "curated-sidebar-ai",
            "curated-debugger-panel",
            "curated-native-downloader",
        ] {
            XCTAssertNil(byID[removedPlaceholderID], "虚构或失效条目应已移除：\(removedPlaceholderID)")
        }

        // 硬守卫：所有非不兼容内置精选条目必须拥有真实、安全、白名单内的 downloadURL，且所有条目的 storePageURL 均不得为商店总首页占位
        let placeholderStorePages: Set<String> = [
            "https://chromewebstore.google.com",
            "https://chromewebstore.google.com/",
            "https://microsoftedge.microsoft.com/addons",
            "https://microsoftedge.microsoft.com/addons/",
            "https://addons.mozilla.org",
            "https://addons.mozilla.org/",
        ]
        let installableItems = catalog.filter { $0.evaluation.verdict != .incompatible }
        XCTAssertEqual(installableItems.count, 14)
        for item in installableItems {
            let dlStr = try XCTUnwrap(item.downloadURL, "可安装内置扩展「\(item.name)」必须具备真实 downloadURL")
            let dlURL = try XCTUnwrap(URL(string: dlStr), "downloadURL 必须为合法 URL：\(dlStr)")
            XCTAssertTrue(BetaMarketURLResolver.isSafeHTTPSURL(dlURL), "downloadURL 必须通过 isSafeHTTPSURL：\(dlStr)")
            let dlHost = try XCTUnwrap(dlURL.host)
            XCTAssertTrue(BetaMarketURLResolver.isAllowedDownloadHost(dlHost), "downloadURL 主机必须在下载白名单内：\(dlHost)")
        }
        for item in catalog {
            let pageStr = try XCTUnwrap(item.storePageURL, "内置扩展「\(item.name)」必须提供具体商店详情页")
            XCTAssertFalse(placeholderStorePages.contains(pageStr), "storePageURL 不得为商店总首页占位地址：\(pageStr)")
            let pageURL = try XCTUnwrap(URL(string: pageStr))
            XCTAssertTrue(BetaMarketURLResolver.isSafeHTTPSURL(pageURL))
            XCTAssertGreaterThanOrEqual(pageURL.path.split(separator: "/").count, 2, "storePageURL 须指向具体扩展详情页：\(pageStr)")
        }

        XCTAssertEqual(byID["curated-privacy-badger"]?.evaluation.verdict, .compatible)
        XCTAssertEqual(byID["curated-consent-o-matic"]?.evaluation.verdict, .compatible)
        XCTAssertEqual(byID["curated-video-speed"]?.evaluation.verdict, .compatible)
        XCTAssertEqual(byID["curated-jsonvue"]?.evaluation.verdict, .compatible)
        XCTAssertEqual(byID["curated-whatfont"]?.evaluation.verdict, .compatible)
        XCTAssertEqual(byID["curated-dark-reader"]?.evaluation.verdict, .compatible)
        XCTAssertEqual(byID["curated-cookie-editor"]?.evaluation.verdict, .partial)
        XCTAssertEqual(byID["curated-ublock-lite"]?.evaluation.verdict, .partial)
        XCTAssertEqual(byID["curated-wappalyzer"]?.evaluation.verdict, .partial)
        XCTAssertEqual(byID["curated-vimium"]?.evaluation.verdict, .partial)
        XCTAssertEqual(byID["curated-stylus"]?.evaluation.verdict, .incompatible)
        XCTAssertEqual(byID["curated-switchyomega"]?.evaluation.verdict, .incompatible)
        // AMO 条目商店页与下载地址必须真实指向 addons.mozilla.org
        XCTAssertEqual(byID["curated-sponsorblock"]?.origin, .amo)
        XCTAssertTrue(byID["curated-sponsorblock"]?.storePageURL?.hasPrefix("https://addons.mozilla.org/") == true)
        XCTAssertTrue(byID["curated-sponsorblock"]?.downloadURL?.hasPrefix("https://addons.mozilla.org/") == true)

        // 本机目录只读发现：版本去重 + 过滤主题 + 自动体检
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BetaLocalDiscover-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let extRoot = root.appendingPathComponent("Chrome/Extensions", isDirectory: true)
        try writeManifest(
            to: extRoot.appendingPathComponent("aaaa/1.0.0", isDirectory: true),
            json: #"{"manifest_version":3,"name":"Sample Tool","version":"1.0.0","action":{"default_popup":"p.html"}}"#
        )
        try writeManifest(
            to: extRoot.appendingPathComponent("aaaa/1.2.0", isDirectory: true),
            json: #"{"manifest_version":3,"name":"Sample Tool","version":"1.2.0","action":{"default_popup":"p.html"}}"#
        )
        try writeManifest(
            to: extRoot.appendingPathComponent("theme1/1.0.0", isDirectory: true),
            json: #"{"manifest_version":3,"name":"Dark Theme","version":"1.0.0","theme":{"colors":{}}}"#
        )

        let discovered = BetaLocalChromiumDiscovery.discover(inAuthorizedDirectories: [extRoot], osSupportsWebExtensions: true)
        XCTAssertEqual(discovered.count, 1)
        XCTAssertEqual(discovered[0].name, "Sample Tool")
        XCTAssertEqual(discovered[0].version, "1.2.0")
        XCTAssertEqual(discovered[0].evaluation.verdict, .compatible)

        // 低系统版本门禁：全部内置条目均置为 incompatible 且剥离 downloadURL
        let lowOSCatalog = BetaExtensionCatalog.builtInItems(osSupportsWebExtensions: false)
        XCTAssertTrue(lowOSCatalog.allSatisfy { $0.evaluation.verdict == .incompatible && $0.downloadURL == nil })

        // 本机发现：缺失/不可访问目录记入 inaccessibleDirectories，且指向外部的符号链接目录必须被拦截
        let outsideExt = root.appendingPathComponent("outside-secret-ext", isDirectory: true)
        try writeManifest(
            to: outsideExt,
            json: #"{"manifest_version":3,"name":"Escaped Ext","version":"9.9.9","action":{"default_popup":"p.html"}}"#
        )
        try FileManager.default.createSymbolicLink(
            at: extRoot.appendingPathComponent("escaped-link"),
            withDestinationURL: outsideExt
        )
        let missingDir = root.appendingPathComponent("does-not-exist", isDirectory: true)
        let report = BetaLocalChromiumDiscovery.discoverWithReport(
            inAuthorizedDirectories: [extRoot, missingDir],
            osSupportsWebExtensions: true
        )
        XCTAssertEqual(report.items.count, 1, "逃逸出授权目录的符号链接扩展绝不应被扫描读取")
        XCTAssertEqual(report.inaccessibleDirectories, [missingDir.standardizedFileURL.path])
    }

    func testReadOnlyImportFromStableDoesNotModifyStableWorkspace() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("BetaB1Isolation-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let stableRoot = base.appendingPathComponent("Safarier", isDirectory: true)
        let betaRoot = base.appendingPathComponent("Safarier Beta", isDirectory: true)
        let stableWS = SafarierWorkspace(root: stableRoot)
        let betaWS = SafarierWorkspace(root: betaRoot)

        // 在测试版预置一个有效代理与分组，验证保留有效外键、清理悬空外键
        let sharedProxy = ProxySettings(name: "Shared Proxy", kind: .httpConnect, host: "proxy.example.com", port: 8080)
        try betaWS.proxies.insert(sharedProxy)
        let sharedGroup = ProfileGroup(name: "Shared Group")
        try betaWS.profileGroups.insert(sharedGroup)

        let danglingProxyProfile = Profile(
            name: "悬空代理环境",
            mode: .persistent,
            proxyID: UUID(),
            groupID: UUID()
        )
        let danglingSubProfile = Profile(
            name: "悬空订阅环境",
            mode: .persistent,
            subscriptionID: UUID(),
            nodeName: "stale-node",
            groupID: UUID()
        )
        let validFKProfile = Profile(
            name: "有效外键环境",
            mode: .persistent,
            proxyID: sharedProxy.id,
            groupID: sharedGroup.id
        )
        try stableWS.profiles.insert(danglingProxyProfile)
        try stableWS.profiles.insert(danglingSubProfile)
        try stableWS.profiles.insert(validFKProfile)

        let extSource = base.appendingPathComponent("ext-src", isDirectory: true)
        try writeManifest(
            to: extSource,
            json: #"{"manifest_version":3,"name":"Stable Native Ext","version":"1.0.0","action":{"default_popup":"p.html"}}"#
        )
        try stableWS.importOrUpgradeExtension(from: extSource)

        let summary = try BetaStableWorkspaceImporter.importReadOnlyFromStable(stableRoot: stableRoot, into: betaWS)
        XCTAssertEqual(summary.importedProfiles, 3)
        XCTAssertEqual(summary.importedExtensions, 1)
        let betaProfiles = try betaWS.profiles.all()
        XCTAssertEqual(betaProfiles.count, 3)
        XCTAssertEqual(try betaWS.extensionRecords().count, 1)

        // 悬空代理/分组外键必须全部清零
        let importedDanglingProxy = try XCTUnwrap(betaProfiles.first { $0.id == danglingProxyProfile.id })
        XCTAssertNil(importedDanglingProxy.proxyID)
        XCTAssertNil(importedDanglingProxy.groupID)

        // 悬空订阅/节点名/分组外键必须全部清零
        let importedDanglingSub = try XCTUnwrap(betaProfiles.first { $0.id == danglingSubProfile.id })
        XCTAssertNil(importedDanglingSub.subscriptionID)
        XCTAssertNil(importedDanglingSub.nodeName)
        XCTAssertNil(importedDanglingSub.groupID)

        // 测试版已存在的有效外键必须保留
        let importedValid = try XCTUnwrap(betaProfiles.first { $0.id == validFKProfile.id })
        XCTAssertEqual(importedValid.proxyID, sharedProxy.id)
        XCTAssertEqual(importedValid.groupID, sharedGroup.id)

        // 同目录传入必须短路返回 (0, 0)
        let sameDirSummary = try BetaStableWorkspaceImporter.importReadOnlyFromStable(stableRoot: betaRoot, into: betaWS)
        XCTAssertEqual(sameDirSummary, BetaStableImportSummary(importedProfiles: 0, importedExtensions: 0))

        // 修改测试版不影响正式版目录（S14）
        try betaWS.profiles.insert(Profile(name: "仅测试版新建", mode: .persistent))
        XCTAssertEqual(try stableWS.profiles.all().count, 3)
        XCTAssertEqual(try betaWS.profiles.all().count, 4)
    }

    func testRemoteCatalogStripsLocalPathAndRejectsUntrustedDownloadHost() throws {
        let injectedJSON = """
        [
          {
            "id": "r1",
            "logicalID": "chromium:test1",
            "name": "Safe OSS",
            "version": "1.0.0",
            "origin": "openSource",
            "category": "privacy",
            "sourceLabel": "GitHub",
            "descriptionText": "desc",
            "iconSymbol": "OK",
            "iconTintHex": "#15803D",
            "iconImageURL": "https://attacker.invalid/pixel.png",
            "downloadURL": "https://github.com/org/repo/releases/download/v1/ext.zip",
            "localPath": "/etc/passwd",
            "permissionsSummary": [],
            "evaluation": {
              "verdict": "compatible",
              "coreCapabilities": [],
              "degradedCapabilities": [],
              "requiresNativeHost": false,
              "layers": []
            }
          },
          {
            "id": "r-unknown-enum",
            "logicalID": "future:x",
            "name": "Future Category Item",
            "version": "1.0.0",
            "origin": "futureStore",
            "category": "quantum",
            "sourceLabel": "Future",
            "descriptionText": "unknown enum should be skipped",
            "iconSymbol": "FU",
            "iconTintHex": "#111111",
            "permissionsSummary": [],
            "evaluation": {
              "verdict": "compatible",
              "coreCapabilities": [],
              "degradedCapabilities": [],
              "requiresNativeHost": false,
              "layers": []
            }
          },
          {
            "id": "r2",
            "logicalID": "chromium:evil",
            "name": "Evil Host",
            "version": "1.0.0",
            "origin": "openSource",
            "category": "privacy",
            "sourceLabel": "Evil",
            "descriptionText": "desc",
            "iconSymbol": "EV",
            "iconTintHex": "#000000",
            "downloadURL": "https://evil.invalid/ext.zip",
            "permissionsSummary": [],
            "evaluation": {
              "verdict": "compatible",
              "coreCapabilities": [],
              "degradedCapabilities": [],
              "requiresNativeHost": false,
              "layers": []
            }
          }
        ]
        """
        let parsed = try BetaExtensionCatalog.parseRemoteCatalog(from: Data(injectedJSON.utf8))
        XCTAssertEqual(parsed.count, 1, "未知枚举条目与非白名单下载主机应被逐条跳过，不影响其余有效条目")
        XCTAssertEqual(parsed[0].id, "r1")
        XCTAssertNil(parsed[0].localPath, "远端清单绝不允许注入本机路径")
        XCTAssertNil(parsed[0].iconImageURL, "非官方图标域名必须剥离为 nil")
    }

    func testAMOSearchParserPrechecksPermissionsAndBlocksIncompatibleDownload() throws {
        let amoJSON = """
        {
          "results": [
            {
              "id": 1001,
              "slug": "clean-reader",
              "name": { "zh-CN": "干净阅读器", "en-US": "Clean Reader" },
              "summary": { "zh-CN": "纯标准网页阅读增强" },
              "icon_url": "https://addons.mozilla.org/user-media/addon_icons/1/1001-64.png",
              "url": "https://addons.mozilla.org/zh-CN/firefox/addon/clean-reader/",
              "average_daily_users": 125000,
              "ratings": { "average": 4.82 },
              "current_version": {
                "version": "2.1.0",
                "file": {
                  "url": "https://addons.mozilla.org/firefox/downloads/file/111/clean_reader-2.1.0.xpi",
                  "permissions": ["storage", "activeTab"],
                  "optional_permissions": []
                }
              }
            },
            {
              "id": 1002,
              "slug": "partial-helper",
              "name": { "en-US": "Partial Helper" },
              "summary": { "en-US": "Uses sidePanel" },
              "url": "https://addons.mozilla.org/firefox/addon/partial-helper/",
              "current_version": {
                "version": "1.0.0",
                "file": {
                  "url": "https://addons.mozilla.org/firefox/downloads/file/112/partial.xpi",
                  "permissions": ["storage", "sidePanel"],
                  "optional_permissions": []
                }
              }
            },
            {
              "id": 1003,
              "slug": "blocked-proxy",
              "name": { "en-US": "Blocked Proxy" },
              "summary": { "en-US": "Blocks network" },
              "url": "https://addons.mozilla.org/firefox/addon/blocked-proxy/",
              "current_version": {
                "version": "3.0.0",
                "file": {
                  "url": "https://addons.mozilla.org/firefox/downloads/file/113/blocked.xpi",
                  "permissions": ["webRequestBlocking", "proxy"],
                  "optional_permissions": []
                }
              }
            }
          ]
        }
        """
        let items = try BetaAMOExtensionClient.parseSearchResponse(
            from: Data(amoJSON.utf8),
            osSupportsWebExtensions: true,
            languageCode: "zh-Hans"
        )
        XCTAssertEqual(items.count, 3)

        XCTAssertEqual(items[0].name, "干净阅读器")
        XCTAssertEqual(items[0].origin, .amo)
        XCTAssertEqual(items[0].evaluation.verdict, .compatible)
        XCTAssertEqual(items[0].ratingText, "4.8")
        XCTAssertEqual(items[0].usersCountText, "12.5万+")
        XCTAssertNotNil(items[0].downloadURL)
        XCTAssertEqual(items[0].iconImageURL, "https://addons.mozilla.org/user-media/addon_icons/1/1001-64.png")

        let enItems = try BetaAMOExtensionClient.parseSearchResponse(
            from: Data(amoJSON.utf8),
            osSupportsWebExtensions: true,
            languageCode: "en"
        )
        XCTAssertEqual(enItems[0].name, "Clean Reader")
        XCTAssertEqual(enItems[0].usersCountText, "125K+")

        // AMO searchURL 按语言动态生成 lang 参数
        XCTAssertTrue(BetaAMOExtensionClient.searchURL(query: "dark", languageCode: "en")?.absoluteString.contains("lang=en-US") == true)
        XCTAssertTrue(BetaAMOExtensionClient.searchURL(query: "dark", languageCode: "ru")?.absoluteString.contains("lang=ru") == true)
        XCTAssertTrue(BetaAMOExtensionClient.searchURL(query: "dark", languageCode: "zh-Hans")?.absoluteString.contains("lang=zh-CN") == true)

        // AMO 远程预检 nativeMessaging 口径统一：Userscripts 放行、必选阻断、可选降级
        let userscriptsNativeEval = BetaAMOExtensionClient.evaluateRemotePermissions(
            requiredPermissions: ["nativeMessaging", "tabs"],
            optionalPermissions: [],
            extensionName: "Userscripts",
            osSupportsWebExtensions: true
        )
        XCTAssertEqual(userscriptsNativeEval.verdict, .compatible)
        let optionalNativeEval = BetaAMOExtensionClient.evaluateRemotePermissions(
            requiredPermissions: ["storage"],
            optionalPermissions: ["nativeMessaging"],
            extensionName: "Helper",
            osSupportsWebExtensions: true
        )
        XCTAssertEqual(optionalNativeEval.verdict, .partial)
        XCTAssertTrue(optionalNativeEval.requiresNativeHost)

        XCTAssertEqual(items[1].evaluation.verdict, .partial)
        XCTAssertFalse(items[1].evaluation.degradedCapabilities.isEmpty)
        XCTAssertNotNil(items[1].downloadURL)

        XCTAssertEqual(items[2].evaluation.verdict, .incompatible)
        XCTAssertNil(items[2].downloadURL, "不兼容扩展在列表解析阶段即剥离下载链接")
    }

    func testScriptCatParserURLResolverAndUserscriptAtomicInstall() throws {
        let scriptCatJSON = """
        {
          "code": 0,
          "data": {
            "list": [
              {
                "id": 522,
                "name": "Bilibili Evolved",
                "description": "强大的哔哩哔哩增强脚本",
                "username": "the1812",
                "today_install": 320,
                "total_install": 1800000,
                "score": 490,
                "score_num": 10,
                "script": {
                  "version": "2.9.6",
                  "meta_json": {
                    "icon": ["/api/v2/scripts/522/icon"],
                    "match": ["*://*.bilibili.com/*"],
                    "grant": ["GM_setValue", "GM_addStyle"]
                  }
                }
              }
            ]
          }
        }
        """
        let scripts = try BetaScriptCatClient.parseListResponse(from: Data(scriptCatJSON.utf8))
        XCTAssertEqual(scripts.count, 1)
        XCTAssertEqual(scripts[0].id, "scriptcat:522")
        XCTAssertEqual(scripts[0].scene, .video)
        XCTAssertEqual(scripts[0].iconImageURL, "https://scriptcat.org/api/v2/scripts/522/icon")
        XCTAssertEqual(scripts[0].scriptCodeURL, "https://scriptcat.org/scripts/code/522/script.user.js")
        XCTAssertEqual(scripts[0].ratingText, "4.9")

        // 油猴链接安全解析器
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://scriptcat.org/zh-CN/script-show-page/522")?.absoluteString,
            "https://scriptcat.org/scripts/code/522/script.user.js"
        )
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://greasyfork.org/zh-CN/scripts/12345-demo")?.absoluteString,
            "https://update.greasyfork.org/scripts/12345/script.user.js"
        )
        XCTAssertNotNil(BetaUserscriptURLResolver.resolveScriptDownloadURL("https://raw.githubusercontent.com/org/repo/main/demo.user.js"))
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://github.com/org/repo/blob/main/scripts/demo.user.js")?.absoluteString,
            "https://raw.githubusercontent.com/org/repo/main/scripts/demo.user.js"
        )
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://github.com/org/repo/raw/main/scripts/demo.user.js")?.absoluteString,
            "https://raw.githubusercontent.com/org/repo/main/scripts/demo.user.js"
        )
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://github.com/org/repo/blob/main/scripts/a%23b%3Fc.user.js")?.absoluteString,
            "https://raw.githubusercontent.com/org/repo/main/scripts/a%23b%3Fc.user.js"
        )
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://github.com/org/repo/releases/download/v1.0/demo.user.js")?.absoluteString,
            "https://github.com/org/repo/releases/download/v1.0/demo.user.js"
        )
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://github.com/org/repo/releases/latest/download/demo.user.js")?.absoluteString,
            "https://github.com/org/repo/releases/latest/download/demo.user.js"
        )
        XCTAssertNil(BetaUserscriptURLResolver.resolveScriptDownloadURL("https://github.com/org/repo/tree/main/demo.user.js"))
        XCTAssertNil(BetaUserscriptURLResolver.resolveScriptDownloadURL("http://scriptcat.org/scripts/code/522/script.user.js"))
        XCTAssertNil(BetaUserscriptURLResolver.resolveScriptDownloadURL("https://user:pass@scriptcat.org/scripts/code/522/script.user.js"))
        XCTAssertNil(BetaUserscriptURLResolver.resolveScriptDownloadURL("https://evil.invalid/a.user.js"))

        // ScriptCat 非白名单 / 私网图标必须被剥离为 nil
        let evilIconScriptCatJSON = """
        {
          "code": 0,
          "data": {
            "list": [
              {
                "id": 901,
                "name": "Third Party Icon Script",
                "script": { "version": "1.0", "meta_json": { "icon": ["https://tracker.invalid/icon.png"] } }
              },
              {
                "id": 902,
                "name": "Private Icon Script",
                "script": { "version": "1.0", "meta_json": { "icon": ["https://0177.0.0.1/icon.png"] } }
              }
            ]
          }
        }
        """
        let sanitizedScripts = try BetaScriptCatClient.parseListResponse(from: Data(evilIconScriptCatJSON.utf8), languageCode: "en")
        XCTAssertEqual(sanitizedScripts.count, 2)
        XCTAssertNil(sanitizedScripts[0].iconImageURL)
        XCTAssertNil(sanitizedScripts[1].iconImageURL)
        XCTAssertEqual(sanitizedScripts[0].author, L10n.text("社区作者"))

        // UserscriptsNativeHost 原子安装与非法脚本拦截
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BetaUserscriptInstall-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = UserscriptsNativeHost(workspaceRoot: root)

        let validScript = """
        // ==UserScript==
        // @name         Demo Helper
        // @namespace    https://example.com/demo
        // @version      1.0.0
        // @description  Clean demo script
        // @match        https://example.com/*
        // ==/UserScript==
        console.log("ok");
        """
        let installedV1 = try host.installUserscript(content: validScript)
        XCTAssertEqual(installedV1.name, "Demo Helper")
        XCTAssertEqual(try host.loadAllScripts().count, 1)

        // 同身份原地升级不产生重复文件
        let validScriptV2 = validScript.replacingOccurrences(of: "1.0.0", with: "1.1.0")
        let installedV2 = try host.installUserscript(content: validScriptV2)
        XCTAssertEqual(installedV2.filename, installedV1.filename)
        XCTAssertEqual(installedV2.version, "1.1.0")
        XCTAssertEqual(try host.loadAllScripts().count, 1)

        // 非法无头脚本必须拒绝
        XCTAssertThrowsError(try host.installUserscript(content: "alert('not a userscript');"))
    }

    func testLocalizedCompactCountsChannelGateAndSettingsStoreCorruptionProtection() throws {
        // 1. 多语种用户数/安装量精确格式化（消除 10 倍量纲错位）
        XCTAssertEqual(BetaAMOExtensionClient.formatCompactUsers(15_000, languageCode: "zh-Hans"), "1.5万+")
        XCTAssertEqual(BetaAMOExtensionClient.formatCompactUsers(15_000, languageCode: "en"), "15K+")
        XCTAssertEqual(BetaAMOExtensionClient.formatCompactUsers(15_000, languageCode: "ru"), "15 тыс.+")

        XCTAssertEqual(BetaAMOExtensionClient.formatCompactUsers(1_800_000, languageCode: "zh-Hans"), "180万+")
        XCTAssertEqual(BetaAMOExtensionClient.formatCompactUsers(1_800_000, languageCode: "en"), "1.8M+")
        XCTAssertEqual(BetaAMOExtensionClient.formatCompactUsers(1_800_000, languageCode: "ru"), "1.8 млн+")

        XCTAssertEqual(BetaScriptCatClient.formatInstallCount(15_000, languageCode: "zh-Hans"), "1.5万+")
        XCTAssertEqual(BetaScriptCatClient.formatInstallCount(15_000, languageCode: "en"), "15K+")
        XCTAssertEqual(BetaScriptCatClient.formatInstallCount(15_000, languageCode: "ru"), "15 тыс.+")

        XCTAssertEqual(BetaScriptCatClient.formatInstallCount(1_800_000, languageCode: "zh-Hans"), "180万+")
        XCTAssertEqual(BetaScriptCatClient.formatInstallCount(1_800_000, languageCode: "en"), "1.8M+")
        XCTAssertEqual(BetaScriptCatClient.formatInstallCount(1_800_000, languageCode: "ru"), "1.8 млн+")
        XCTAssertEqual(BetaAMOExtensionClient.formatCompactUsers(150_000_000, languageCode: "zh-Hans"), "1.5亿+")

        // 2. 渠道统一判定门控（严格忽略 +build 构建元数据，与 SemanticVersion 语义一致）
        XCTAssertTrue(BetaChannelGate.isBetaVersion("1.5.22-beta.2"))
        XCTAssertTrue(BetaChannelGate.isBetaVersion("1.5.22-beta.2+build.1"))
        XCTAssertTrue(BetaChannelGate.isBetaVersion("2.0.0-alpha.1"))
        XCTAssertTrue(BetaChannelGate.isBetaVersion("1.6.0-rc.1"))
        XCTAssertFalse(BetaChannelGate.isBetaVersion("1.5.22"))
        XCTAssertFalse(BetaChannelGate.isBetaVersion("1.5.22+build-1"))
        XCTAssertFalse(BetaChannelGate.isBetaVersion("1.5.22+beta"))
        XCTAssertFalse(BetaChannelGate.isBetaVersion(""))

        // 3. BetaMarketplaceSettings 缺字段解码容错与损坏文件防静默覆写
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BetaSettingsStore-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BetaMarketplaceSettingsStore(workspaceRoot: root)

        // 首次不存在 → .notFound
        if case .notFound(let def) = store.loadResult() {
            XCTAssertFalse(def.isEnabled)
            XCTAssertEqual(def.ruleBaselineVersion, BetaMarketplaceSettings.defaultRuleBaselineVersion)
        } else {
            XCTFail("首次不存在应返回 .notFound")
        }

        // 缺少部分字段的历史精简 JSON 应安全解码并补齐默认值
        try FileSystemSecurity.writePrivateAtomically(Data(#"{"isEnabled":true}"#.utf8), to: store.fileURL)
        if case .loaded(let partialSettings) = store.loadResult() {
            XCTAssertTrue(partialSettings.isEnabled)
            XCTAssertFalse(partialSettings.hasAcceptedBetaNotice)
            XCTAssertTrue(partialSettings.authorizedLocalDirectories.isEmpty)
            XCTAssertEqual(partialSettings.ruleBaselineVersion, BetaMarketplaceSettings.defaultRuleBaselineVersion)
        } else {
            XCTFail("缺字段 JSON 应兼容解码返回 .loaded")
        }

        // 损坏文件 → loadResult 返回 .corrupted 且原文件完好；默认 save 拒绝静默覆写；显式 forceOverwriteCorrupted 先备份 .corrupted 再覆盖
        let corruptPayload = Data("{broken-json".utf8)
        try FileSystemSecurity.writePrivateAtomically(corruptPayload, to: store.fileURL)
        if case .corrupted(let fallback, _) = store.loadResult() {
            XCTAssertFalse(fallback.isEnabled)
        } else {
            XCTFail("损坏文件应返回 .corrupted")
        }
        XCTAssertEqual(try Data(contentsOf: store.fileURL), corruptPayload, "读取损坏文件绝不得修改原文件")

        XCTAssertThrowsError(try store.save(BetaMarketplaceSettings(isEnabled: true))) { error in
            XCTAssertEqual(error as? BetaMarketplaceSettingsStoreError, .corruptedExistingFile)
        }
        XCTAssertEqual(try Data(contentsOf: store.fileURL), corruptPayload, "拒绝静默覆写后原损坏文件必须保持完整")

        try store.save(BetaMarketplaceSettings(isEnabled: true, hasAcceptedBetaNotice: true), forceOverwriteCorrupted: true)
        let backupURL = store.fileURL.appendingPathExtension("corrupted")
        XCTAssertEqual(try Data(contentsOf: backupURL), corruptPayload)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: backupURL.path)[.posixPermissions] as? Int, 0o600)
        if case .loaded(let recovered) = store.loadResult() {
            XCTAssertTrue(recovered.isEnabled)
            XCTAssertTrue(recovered.hasAcceptedBetaNotice)
        } else {
            XCTFail("显式强制覆写后应可正常加载新配置")
        }
    }

    func testGreasyForkClientAndUnifiedUserscriptAndUserCSSURLResolver() throws {
        // 1. 来源枚举与标题（5 大来源，默认全部来源为首项）
        XCTAssertEqual(BetaUserscriptSource.allCases, [.all, .scriptCat, .greasyFork, .greasyForkCSS, .userStylesWorld])
        XCTAssertEqual(BetaUserscriptSource.all.title, L10n.text("全部来源"))
        XCTAssertEqual(BetaUserscriptSource.scriptCat.title, L10n.text("ScriptCat 脚本猫"))
        XCTAssertEqual(BetaUserscriptSource.greasyFork.title, "Greasy Fork")
        XCTAssertEqual(BetaUserscriptSource.greasyForkCSS.title, L10n.text("Greasy Fork 样式"))
        XCTAssertEqual(BetaUserscriptSource.userStylesWorld.title, "UserStyles.world")

        // 2. Greasy Fork 站点域名智能识别（放行合法公网域名，拦截普通词/版本号/本机私网）
        XCTAssertEqual(BetaGreasyForkClient.extractSiteDomainQuery(from: "site:youtube.com"), "youtube.com")
        XCTAssertEqual(BetaGreasyForkClient.extractSiteDomainQuery(from: "site: https://www.github.com/org/repo"), "github.com")
        XCTAssertEqual(BetaGreasyForkClient.extractSiteDomainQuery(from: "bilibili.com"), "bilibili.com")
        XCTAssertEqual(BetaGreasyForkClient.extractSiteDomainQuery(from: "https://www.zhihu.com/question/123"), "zhihu.com")
        XCTAssertNil(BetaGreasyForkClient.extractSiteDomainQuery(from: "bilibili 弹幕"))
        XCTAssertNil(BetaGreasyForkClient.extractSiteDomainQuery(from: "youtube"))
        XCTAssertNil(BetaGreasyForkClient.extractSiteDomainQuery(from: "1.5.22"))
        XCTAssertNil(BetaGreasyForkClient.extractSiteDomainQuery(from: "127.0.0.1"))
        XCTAssertNil(BetaGreasyForkClient.extractSiteDomainQuery(from: "localhost.local"))

        // 3. Greasy Fork searchURL 多语种路径（官方 api.greasyfork.org）、排序、关键词与 site= 反查
        let zhURL = try XCTUnwrap(BetaGreasyForkClient.searchURL(query: "adblock", sort: .todayDownload, page: 2, languageCode: "zh-Hans"))
        XCTAssertEqual(zhURL.host, "api.greasyfork.org")
        XCTAssertEqual(zhURL.path, "/zh-CN/scripts.json")
        let zhItems = URLComponents(url: zhURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(zhItems.first(where: { $0.name == "page" })?.value, "2")
        XCTAssertEqual(zhItems.first(where: { $0.name == "filter_locale" })?.value, "0")
        XCTAssertEqual(zhItems.first(where: { $0.name == "sort" })?.value, "daily_installs")
        XCTAssertEqual(zhItems.first(where: { $0.name == "q" })?.value, "adblock")
        XCTAssertNil(zhItems.first(where: { $0.name == "site" }))

        let ruSiteURL = try XCTUnwrap(BetaGreasyForkClient.searchURL(query: "site:youtube.com", sort: .totalDownload, page: 1, languageCode: "ru"))
        XCTAssertEqual(ruSiteURL.path, "/ru/scripts.json")
        let ruItems = URLComponents(url: ruSiteURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(ruItems.first(where: { $0.name == "sort" })?.value, "total_installs")
        XCTAssertEqual(ruItems.first(where: { $0.name == "site" })?.value, "youtube.com")
        XCTAssertNil(ruItems.first(where: { $0.name == "q" }))

        let enDomainURL = try XCTUnwrap(BetaGreasyForkClient.searchURL(query: "github.com", sort: .score, page: 1, languageCode: "en"))
        XCTAssertEqual(enDomainURL.path, "/en/scripts.json")
        let enItems = URLComponents(url: enDomainURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(enItems.first(where: { $0.name == "sort" })?.value, "ratings")
        XCTAssertEqual(enItems.first(where: { $0.name == "site" })?.value, "github.com")

        // 4. Greasy Fork JSON 数组解析 + 安全 code_url 过滤 + 多语种安装量格式化
        let greasyJSON = """
        [
          {
            "id": 412345,
            "name": "YouTube Clean Player",
            "version": "3.2.1",
            "description": "Clean video layout for YouTube",
            "users": [{ "id": 1, "name": "alice" }],
            "url": "https://greasyfork.org/en/scripts/412345-youtube-clean-player",
            "code_url": "https://update.greasyfork.org/scripts/412345/YouTube%20Clean%20Player.user.js",
            "total_installs": 1800000,
            "daily_installs": 1250,
            "good_ratings": 90,
            "ok_ratings": 10,
            "bad_ratings": 0,
            "applies_to": ["youtube.com"]
          },
          {
            "id": 412346,
            "name": "Unnamed Author Script",
            "version": "1.0.0",
            "description": "",
            "users": [],
            "url": "https://other.invalid/bad-detail",
            "code_url": "https://greasyfork.org/scripts/412346/code/demo.user.js",
            "total_installs": 15000,
            "daily_installs": 0
          },
          {
            "id": 999999,
            "name": "Evil Redirect Script",
            "version": "1.0.0",
            "code_url": "https://evil.invalid/payload.user.js",
            "total_installs": 100
          }
        ]
        """
        let gfItemsEN = try BetaGreasyForkClient.parseListResponse(from: Data(greasyJSON.utf8), languageCode: "en")
        XCTAssertEqual(gfItemsEN.count, 2, "非白名单 code_url 条目必须被自动过滤")
        XCTAssertEqual(gfItemsEN[0].id, "greasyfork:412345")
        XCTAssertEqual(gfItemsEN[0].sourceLabel, "Greasy Fork")
        XCTAssertEqual(gfItemsEN[0].author, "alice")
        XCTAssertEqual(gfItemsEN[0].scene, .video)
        XCTAssertNil(gfItemsEN[0].iconImageURL, "Greasy Fork 条目应使用安全缩写徽章而非外部图标请求")
        XCTAssertEqual(gfItemsEN[0].installCountText, "1.8M+")
        XCTAssertEqual(gfItemsEN[0].todayInstallText, "+1250")
        XCTAssertEqual(gfItemsEN[0].ratingText, "4.8")
        XCTAssertEqual(gfItemsEN[0].detailPageURL, "https://greasyfork.org/en/scripts/412345-youtube-clean-player")

        XCTAssertEqual(gfItemsEN[1].author, L10n.text("社区作者"))
        XCTAssertEqual(gfItemsEN[1].installCountText, "15K+")
        XCTAssertNil(gfItemsEN[1].detailPageURL, "私网 detailPageURL 必须置 nil")

        let gfItemsZH = try BetaGreasyForkClient.parseListResponse(from: Data(greasyJSON.utf8), languageCode: "zh-Hans")
        XCTAssertEqual(gfItemsZH[0].installCountText, "180万+")
        XCTAssertEqual(gfItemsZH[1].installCountText, "1.5万+")

        // 4.5 Greasy Fork 样式（language=css + isCSS: true）
        let gfCSSURL = try XCTUnwrap(BetaGreasyForkClient.searchURL(
            query: "dark",
            sort: .totalDownload,
            page: 1,
            language: "css",
            languageCode: "zh-Hans"
        ))
        let gfCSSItems = URLComponents(url: gfCSSURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(gfCSSItems.first(where: { $0.name == "language" })?.value, "css")
        XCTAssertEqual(gfCSSItems.first(where: { $0.name == "q" })?.value, "dark")

        let gfCSSJSON = """
        [
          {
            "id": 500001,
            "name": "Clean Dark Theme",
            "version": "1.2.0",
            "description": "",
            "users": [{ "name": "stylist" }],
            "url": "https://greasyfork.org/zh-CN/scripts/500001-clean-dark-theme",
            "code_url": "https://update.greasyfork.org/scripts/500001/Clean%20Dark%20Theme.user.css",
            "total_installs": 25000,
            "daily_installs": 88
          }
        ]
        """
        let cssItems = try BetaGreasyForkClient.parseListResponse(from: Data(gfCSSJSON.utf8), isCSS: true, languageCode: "en")
        XCTAssertEqual(cssItems.count, 1)
        XCTAssertEqual(cssItems[0].id, "greasyfork-css:500001")
        XCTAssertEqual(cssItems[0].sourceLabel, L10n.text("Greasy Fork 样式"))
        XCTAssertEqual(cssItems[0].iconSymbol, "CSS")
        XCTAssertEqual(cssItems[0].scene, .reading)
        XCTAssertEqual(cssItems[0].descriptionText, L10n.text("来自 Greasy Fork 社区的网页样式（.user.css）"))
        XCTAssertEqual(cssItems[0].installCountText, "25K+")

        // 4.6 UserStyles.world 在线探索客户端（searchURL + parseExploreHTML）
        XCTAssertEqual(
            BetaUserStylesWorldClient.searchURL(query: "", page: 1)?.absoluteString,
            "https://userstyles.world/explore"
        )
        let uswURL = try XCTUnwrap(BetaUserStylesWorldClient.searchURL(query: "github dark", page: 2))
        XCTAssertEqual(uswURL.host, "userstyles.world")
        XCTAssertEqual(uswURL.path, "/explore")
        let uswQuery = URLComponents(url: uswURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(uswQuery.first(where: { $0.name == "page" })?.value, "2")
        XCTAssertEqual(uswQuery.first(where: { $0.name == "search" })?.value, "github dark")

        let uswHTML = """
        <html><body>
        <div class="card col gap">
          <div class="card-header">
            <a class="name link" href="/style/12345/github-catppuccin">GitHub &amp; Docs &quot;Dark&quot; &#39;Pro&#39;</a>
            <a class="author" href="/user/catppuccin">Catppuccin &lt;Team&gt;</a>
          </div>
          <span data-tooltip="15000 total views">15k</span>
        </div>
        <div class="card col gap">
          <a class="name" href="/style/12345/github-catppuccin">Duplicate Should Be Skipped</a>
        </div>
        <div class="card col gap">
          <a href="/style/67890/..%2Fevil" class="name">Traversal Slug Fallback</a>
          <span data-tooltip="1,800,000 total views">1.8m</span>
        </div>
        </body></html>
        """
        let uswItemsEN = try BetaUserStylesWorldClient.parseExploreHTML(from: Data(uswHTML.utf8), languageCode: "en")
        XCTAssertEqual(uswItemsEN.count, 2, "重复 styleID 必须去重")
        XCTAssertEqual(uswItemsEN[0].id, "userstylesworld:12345")
        XCTAssertEqual(uswItemsEN[0].name, "GitHub & Docs \"Dark\" 'Pro'")
        XCTAssertEqual(uswItemsEN[0].author, "Catppuccin <Team>")
        XCTAssertEqual(uswItemsEN[0].sourceLabel, "UserStyles.world")
        XCTAssertEqual(uswItemsEN[0].iconSymbol, "CSS")
        XCTAssertNil(uswItemsEN[0].iconImageURL)
        XCTAssertEqual(uswItemsEN[0].scene, .dev)
        XCTAssertEqual(uswItemsEN[0].installCountText, "15K+")
        XCTAssertEqual(uswItemsEN[0].scriptCodeURL, "https://userstyles.world/api/style/12345.user.css")
        XCTAssertEqual(uswItemsEN[0].detailPageURL, "https://userstyles.world/style/12345/github-catppuccin")

        XCTAssertEqual(uswItemsEN[1].id, "userstylesworld:67890")
        XCTAssertEqual(uswItemsEN[1].author, L10n.text("社区作者"))
        XCTAssertEqual(uswItemsEN[1].installCountText, "1.8M+")
        XCTAssertEqual(uswItemsEN[1].detailPageURL, "https://userstyles.world/style/67890", "畸形遍历 slug 应安全降级至纯数字详情页")

        // 无卡片的有效 HTML 返回空数组，空数据抛错
        XCTAssertTrue(try BetaUserStylesWorldClient.parseExploreHTML(from: Data("<html><body>empty</body></html>".utf8)).isEmpty)
        XCTAssertThrowsError(try BetaUserStylesWorldClient.parseExploreHTML(from: Data()))

        // 5. 全站点油猴与 UserCSS 链接解析大一统
        XCTAssertTrue(BetaUserscriptURLResolver.isSupportedScriptFileExtension("demo.user.js"))
        XCTAssertTrue(BetaUserscriptURLResolver.isSupportedScriptFileExtension("theme.USER.CSS"))
        XCTAssertFalse(BetaUserscriptURLResolver.isSupportedScriptFileExtension("plain.js"))

        // Greasy Fork / www.greasyfork.org / Sleazy Fork / www.sleazyfork.org 统一改写至官方 update 域
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://www.greasyfork.org/zh-CN/scripts/98765-demo-tool")?.absoluteString,
            "https://update.greasyfork.org/scripts/98765/script.user.js"
        )
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://greasyfork.org/scripts/98765/code/foo.user.js")?.absoluteString,
            "https://update.greasyfork.org/scripts/98765/script.user.js"
        )
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://greasyfork.org/scripts/98765/code/theme.user.css")?.absoluteString,
            "https://update.greasyfork.org/scripts/98765/script.user.css"
        )
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://www.sleazyfork.org/en/scripts/54321-sample")?.absoluteString,
            "https://update.sleazyfork.org/scripts/54321/script.user.js"
        )
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://sleazyfork.org/scripts/54321/code/bar.user.css")?.absoluteString,
            "https://update.sleazyfork.org/scripts/54321/script.user.css"
        )
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://update.greasyfork.org/scripts/98765/foo.user.js")?.absoluteString,
            "https://update.greasyfork.org/scripts/98765/foo.user.js"
        )
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://update.sleazyfork.org/scripts/54321/sample.user.js")?.absoluteString,
            "https://update.sleazyfork.org/scripts/54321/sample.user.js"
        )

        // OpenUserJS 详情页与直链
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://openuserjs.org/scripts/alice/My%20Helper")?.absoluteString,
            "https://openuserjs.org/install/alice/My%20Helper.user.js"
        )
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://openuserjs.org/install/alice/My_Helper.user.js")?.absoluteString,
            "https://openuserjs.org/install/alice/My_Helper.user.js"
        )

        // GitHub .user.css（/blob/、/raw/、/releases/download/）
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://github.com/org/repo/blob/main/styles/dark.user.css")?.absoluteString,
            "https://raw.githubusercontent.com/org/repo/main/styles/dark.user.css"
        )
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://github.com/org/repo/raw/main/styles/dark.user.css")?.absoluteString,
            "https://raw.githubusercontent.com/org/repo/main/styles/dark.user.css"
        )
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://github.com/org/repo/releases/download/v1.0/dark.user.css")?.absoluteString,
            "https://github.com/org/repo/releases/download/v1.0/dark.user.css"
        )

        // GitHub Gist raw
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://gist.github.com/alice/0123456789abcdef/raw/v1/tool.user.js")?.absoluteString,
            "https://gist.githubusercontent.com/alice/0123456789abcdef/raw/v1/tool.user.js"
        )
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://gist.github.com/alice/0123456789abcdef/raw/v1/theme.user.css")?.absoluteString,
            "https://gist.githubusercontent.com/alice/0123456789abcdef/raw/v1/theme.user.css"
        )

        // GitLab /-/blob/ -> /-/raw/
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://gitlab.com/group/sub/project/-/blob/main/scripts/helper.user.js")?.absoluteString,
            "https://gitlab.com/group/sub/project/-/raw/main/scripts/helper.user.js"
        )
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://gitlab.com/group/project/-/blob/main/dark.user.css")?.absoluteString,
            "https://gitlab.com/group/project/-/raw/main/dark.user.css"
        )

        // Codeberg /src/branch/ -> /raw/branch/
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://codeberg.org/owner/repo/src/branch/main/scripts/helper.user.js")?.absoluteString,
            "https://codeberg.org/owner/repo/raw/branch/main/scripts/helper.user.js"
        )
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://codeberg.org/owner/repo/src/branch/main/dark.user.css")?.absoluteString,
            "https://codeberg.org/owner/repo/raw/branch/main/dark.user.css"
        )

        // UserStyles.world 详情页与直链
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://userstyles.world/style/12345/dark-github")?.absoluteString,
            "https://userstyles.world/api/style/12345.user.css"
        )
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://www.userstyles.world/style/12345")?.absoluteString,
            "https://userstyles.world/api/style/12345.user.css"
        )
        XCTAssertEqual(
            BetaUserscriptURLResolver.resolveScriptDownloadURL("https://userstyles.world/api/style/12345.user.css")?.absoluteString,
            "https://userstyles.world/api/style/12345.user.css"
        )

        // 安全反例拦截
        XCTAssertNil(BetaUserscriptURLResolver.resolveScriptDownloadURL("http://userstyles.world/style/12345"))
        XCTAssertNil(BetaUserscriptURLResolver.resolveScriptDownloadURL("https://user:pass@userstyles.world/style/12345"))
        XCTAssertNil(BetaUserscriptURLResolver.resolveScriptDownloadURL("https://gitlab.com/org/repo/-/blob/main/readme.md"))
        XCTAssertNil(BetaUserscriptURLResolver.resolveScriptDownloadURL("https://gist.github.com/alice/0123456789abcdef"))
        XCTAssertNil(BetaUserscriptURLResolver.resolveScriptDownloadURL("https://evil.invalid/api/style/12345.user.css"))
    }

    func testDetectSuggestedBrowserDirectoriesFindsEdgeChromeBraveProfilesAndSortsByAvailability() throws {
        let fakeHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("BetaBrowserDetect-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: fakeHome) }
        let appSupport = fakeHome.appendingPathComponent("Library/Application Support", isDirectory: true)
        let fm = FileManager.default

        let chromeDefault = appSupport.appendingPathComponent("Google/Chrome/Default/Extensions", isDirectory: true)
        let chromeProfile1 = appSupport.appendingPathComponent("Google/Chrome/Profile 1/Extensions", isDirectory: true)
        let chromeProfile2NoExt = appSupport.appendingPathComponent("Google/Chrome/Profile 2", isDirectory: true)
        let edgeDefault = appSupport.appendingPathComponent("Microsoft Edge/Default/Extensions", isDirectory: true)
        let braveDefault = appSupport.appendingPathComponent("BraveSoftware/Brave-Browser/Default/Extensions", isDirectory: true)
        let emptyVivaldi = appSupport.appendingPathComponent("Vivaldi", isDirectory: true)

        for dir in [chromeDefault, chromeProfile1, chromeProfile2NoExt, edgeDefault, braveDefault, emptyVivaldi] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // 1. 多浏览器候选目录探测：精准覆盖 Chrome Default / Profile 1 + Microsoft Edge + Brave，不误报无 Extensions 目录
        let detected = BetaLocalChromiumDiscovery.detectSuggestedBrowserDirectories(homeDirectory: fakeHome)
        XCTAssertEqual(detected.count, 4)
        XCTAssertEqual(detected.map(\.browserName), ["Google Chrome", "Google Chrome", "Microsoft Edge", "Brave"])
        XCTAssertEqual(detected.map(\.profileName), ["Default", "Profile 1", "Default", "Default"])
        XCTAssertEqual(detected.map(\.origin), [.chrome, .chrome, .edge, .chrome])
        XCTAssertEqual(
            detected.map(\.directoryURL.path),
            [
                chromeDefault.standardizedFileURL.path,
                chromeProfile1.standardizedFileURL.path,
                edgeDefault.standardizedFileURL.path,
                braveDefault.standardizedFileURL.path,
            ]
        )

        // 2. 本机扫描准确识别 Microsoft Edge 与 Brave 的 sourceLabel
        try writeManifest(
            to: edgeDefault.appendingPathComponent("edgeext1/1.0.0", isDirectory: true),
            json: #"{"manifest_version":3,"name":"Edge Helper","version":"1.0.0","action":{"default_popup":"p.html"}}"#
        )
        try writeManifest(
            to: braveDefault.appendingPathComponent("braveext1/1.0.0", isDirectory: true),
            json: #"{"manifest_version":3,"name":"Brave Helper","version":"1.0.0","action":{"default_popup":"p.html"}}"#
        )
        let discovered = BetaLocalChromiumDiscovery.discover(
            inAuthorizedDirectories: [edgeDefault, braveDefault],
            osSupportsWebExtensions: true
        )
        let byName = Dictionary(uniqueKeysWithValues: discovered.map { ($0.name, $0) })
        XCTAssertEqual(byName["Edge Helper"]?.sourceLabel, L10n.text("本机 %@", "Microsoft Edge"))
        XCTAssertEqual(byName["Edge Helper"]?.origin, .edge)
        XCTAssertEqual(byName["Brave Helper"]?.sourceLabel, L10n.text("本机 %@", "Brave"))
        XCTAssertEqual(byName["Brave Helper"]?.origin, .chrome)

        // 3. sortByAvailability 稳定排序：.compatible 排最前 → .partial 居中 → .incompatible 沉底，同类内保序
        func makeItem(id: String, verdict: BetaCompatibilityVerdict) -> BetaMarketExtensionItem {
            BetaMarketExtensionItem(
                id: id,
                logicalID: "chromium:\(id)",
                name: id,
                version: "1.0.0",
                origin: .openSource,
                category: .efficiency,
                sourceLabel: "开源",
                descriptionText: "",
                iconSymbol: "EX",
                iconTintHex: "#0F766E",
                evaluation: BetaCompatibilityEvaluation(verdict: verdict)
            )
        }
        let unsorted = [
            makeItem(id: "incomp-1", verdict: .incompatible),
            makeItem(id: "part-1", verdict: .partial),
            makeItem(id: "comp-1", verdict: .compatible),
            makeItem(id: "incomp-2", verdict: .incompatible),
            makeItem(id: "comp-2", verdict: .compatible),
            makeItem(id: "part-2", verdict: .partial),
        ]
        let sorted = BetaExtensionCompatibilityGate.sortByAvailability(unsorted)
        XCTAssertEqual(
            sorted.map(\.id),
            ["comp-1", "comp-2", "part-1", "part-2", "incomp-1", "incomp-2"]
        )
    }

    private func writeManifest(to directory: URL, json: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: directory.appendingPathComponent("manifest.json"))
    }
}
