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

        // 本机/内网/IPv6 私有与映射地址拦截回归
        for blockedHost in [
            "localhost",
            "localhost.",
            "foo.local",
            "127.0.0.1",
            "127.1",
            "2130706433",
            "0x7f000001",
            "10.0.0.1",
            "10.1",
            "172.16.5.1",
            "192.168.1.2",
            "100.64.0.1",
            "169.254.169.254",
            "::1",
            "[::1]",
            "::",
            "fc00::1",
            "fd12:3456:789a::1",
            "fe80::1%en0",
            "fec0::1",
            "64:ff9b::127.0.0.1",
            "::ffff:127.0.0.1",
            "::ffff:192.168.0.5",
        ] {
            XCTAssertTrue(BetaMarketURLResolver.isDisallowedLocalOrPrivateHost(blockedHost), "应拦截私网/本机地址：\(blockedHost)")
        }
        for allowedHost in ["addons.mozilla.org", "clients2.google.com", "8.8.8.8", "2606:4700:4700::1111"] {
            XCTAssertFalse(BetaMarketURLResolver.isDisallowedLocalOrPrivateHost(allowedHost), "不应误拦公网地址：\(allowedHost)")
        }

        XCTAssertNil(BetaMarketURLResolver.resolve("http://github.com/a/b/c.zip"))
        XCTAssertNil(BetaMarketURLResolver.resolve("https://evil.example/a.zip"))
        XCTAssertNil(BetaMarketURLResolver.resolve("https://github.com/a/b/../../secret.zip"))
        XCTAssertNil(BetaMarketURLResolver.resolve("not-a-url"))
    }

    func testBuiltInCatalogCoversThreeOriginsAllCategoriesAndLocalDiscoveryDeduplicates() throws {
        let catalog = BetaExtensionCatalog.builtInItems(osSupportsWebExtensions: true)
        XCTAssertGreaterThanOrEqual(catalog.count, 12)
        XCTAssertEqual(Set(catalog.map(\.origin)), Set(BetaMarketOrigin.allCases))
        XCTAssertEqual(Set(catalog.map(\.category)), Set(BetaMarketCategory.allCases))
        XCTAssertTrue(catalog.contains(where: { $0.evaluation.verdict == .compatible }))
        XCTAssertTrue(catalog.contains(where: { $0.evaluation.verdict == .partial }))
        XCTAssertTrue(catalog.contains(where: { $0.evaluation.verdict == .incompatible }))

        // 核对实测 CRX 校准档位：完全干净项归 .compatible，含受限/阻塞权限项如实归位且移除失效下载条目
        let byID = Dictionary(uniqueKeysWithValues: catalog.map { ($0.id, $0) })
        XCTAssertNil(byID["curated-clearurls"], "失效的 ClearURLs 下载条目应已移除")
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
    }

    func testReadOnlyImportFromStableDoesNotModifyStableWorkspace() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("BetaB1Isolation-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let stableRoot = base.appendingPathComponent("Safarier", isDirectory: true)
        let betaRoot = base.appendingPathComponent("Safarier Beta", isDirectory: true)
        let stableWS = SafarierWorkspace(root: stableRoot)
        let betaWS = SafarierWorkspace(root: betaRoot)

        let profile = Profile(name: "正式环境 01", mode: .persistent)
        try stableWS.profiles.insert(profile)

        let extSource = base.appendingPathComponent("ext-src", isDirectory: true)
        try writeManifest(
            to: extSource,
            json: #"{"manifest_version":3,"name":"Stable Native Ext","version":"1.0.0","action":{"default_popup":"p.html"}}"#
        )
        try stableWS.importOrUpgradeExtension(from: extSource)

        let summary = try BetaStableWorkspaceImporter.importReadOnlyFromStable(stableRoot: stableRoot, into: betaWS)
        XCTAssertEqual(summary.importedProfiles, 1)
        XCTAssertEqual(summary.importedExtensions, 1)
        XCTAssertEqual(try betaWS.profiles.all().count, 1)
        XCTAssertEqual(try betaWS.extensionRecords().count, 1)

        // 修改测试版不影响正式版目录（S14），且悬空代理/分组外键已安全清理防启动崩溃
        let imported = try XCTUnwrap(try betaWS.profiles.all().first)
        XCTAssertNil(imported.proxyID)
        XCTAssertNil(imported.subscriptionID)
        XCTAssertNil(imported.groupID)
        try betaWS.profiles.insert(Profile(name: "仅测试版新建", mode: .persistent))
        XCTAssertEqual(try stableWS.profiles.all().count, 1)
        XCTAssertEqual(try betaWS.profiles.all().count, 2)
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
            "downloadURL": "https://evil.example/ext.zip",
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
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed[0].id, "r1")
        XCTAssertNil(parsed[0].localPath, "远端清单绝不允许注入本机路径")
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
        let items = try BetaAMOExtensionClient.parseSearchResponse(from: Data(amoJSON.utf8), osSupportsWebExtensions: true)
        XCTAssertEqual(items.count, 3)

        XCTAssertEqual(items[0].name, "干净阅读器")
        XCTAssertEqual(items[0].origin, .amo)
        XCTAssertEqual(items[0].evaluation.verdict, .compatible)
        XCTAssertEqual(items[0].ratingText, "4.8")
        XCTAssertNotNil(items[0].downloadURL)
        XCTAssertEqual(items[0].iconImageURL, "https://addons.mozilla.org/user-media/addon_icons/1/1001-64.png")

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
            "https://greasyfork.org/scripts/12345/code/script.user.js"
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
        XCTAssertNil(BetaUserscriptURLResolver.resolveScriptDownloadURL("https://evil.example/a.user.js"))

        // UserscriptsNativeHost 原子安装与非法脚本拦截
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BetaUserscriptInstall-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = UserscriptsNativeHost(workspaceRoot: root)

        let validScript = """
        // ==UserScript==
        // @name         Demo Helper
        // @namespace    https://safarier.test/demo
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

    private func writeManifest(to directory: URL, json: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: directory.appendingPathComponent("manifest.json"))
    }
}
