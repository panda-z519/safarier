import Darwin
import XCTest
@testable import SafarierCore

final class UserscriptsNativeHostTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("safarier-userscripts-host-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        tempRoot = nil
    }

    private func sendDict(
        _ host: UserscriptsNativeHost,
        _ payload: [String: Any],
        onSaveLocationChanged: (@Sendable () -> Void)? = nil
    ) async throws -> [String: Any] {
        let raw = await host.handleMessage(payload, onSaveLocationChanged: onSaveLocationChanged)
        return try XCTUnwrap(raw as? [String: Any])
    }

    // MARK: - 元数据解析与网址匹配

    func testParserAndMatcherHandleStandardMetadataRules() throws {
        let content = """
        // ==UserScript==
        // @name         Example Helper
        // @description  Clean timeline
        // @version      1.2.0
        // @match        https://*.example.com/*
        // @include      /https:\\/\\/example\\.org\\/home/i
        // @exclude      https://example.com/settings/*
        // @run-at       document-start
        // @inject-into  content
        // @grant        GM_getValue
        // @grant        GM_setValue
        // @noframes
        // @weight       5
        // @updateURL    https://example.invalid/helper.meta.js
        // ==/UserScript==
        console.log("hello");
        """
        let url = tempRoot.appendingPathComponent("Example Helper.user.js")
        let parsed = try XCTUnwrap(UserscriptParser.parse(content: content, filename: "Example Helper.user.js", fileURL: url))

        XCTAssertEqual(parsed.name, "Example Helper")
        XCTAssertEqual(parsed.description, "Clean timeline")
        XCTAssertEqual(parsed.version, "1.2.0")
        XCTAssertEqual(parsed.runAt, "document-start")
        XCTAssertEqual(parsed.injectInto, "content")
        XCTAssertEqual(parsed.grants, ["GM_getValue", "GM_setValue"])
        XCTAssertTrue(parsed.noframes)
        XCTAssertEqual(parsed.weight, "5")
        XCTAssertTrue(parsed.canUpdate)

        XCTAssertTrue(UserscriptMatcher.matches(script: parsed, urlString: "https://example.com/home", isTopFrame: true, blacklist: []))
        XCTAssertTrue(UserscriptMatcher.matches(script: parsed, urlString: "https://sub.example.com/user", isTopFrame: true, blacklist: []))
        XCTAssertTrue(UserscriptMatcher.matches(script: parsed, urlString: "https://EXAMPLE.ORG/HOME", isTopFrame: true, blacklist: []))
        XCTAssertFalse(UserscriptMatcher.matches(script: parsed, urlString: "https://example.com/home", isTopFrame: false, blacklist: []), "@noframes 应在子框架跳过")
        XCTAssertFalse(UserscriptMatcher.matches(script: parsed, urlString: "https://example.com/settings/account", isTopFrame: true, blacklist: []), "@exclude 应优先生效")
        XCTAssertFalse(UserscriptMatcher.matches(script: parsed, urlString: "https://example.com/home", isTopFrame: true, blacklist: ["*://example.com/*"]), "全局黑名单应拦截注入")
    }

    // MARK: - 完整原生消息协议闭环

    func testFullNativeMessageProtocolLifecycleAndSecurity() async throws {
        let customDir = tempRoot.appendingPathComponent("shared-scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: customDir, withIntermediateDirectories: true)

        final class FlagBox: @unchecked Sendable {
            var changed = false
            var openedURL: URL?
        }
        let box = FlagBox()

        let host = UserscriptsNativeHost(
            workspaceRoot: tempRoot.appendingPathComponent("ws", isDirectory: true),
            remoteFetcher: { url in
                if url.absoluteString == "https://example.invalid/demo.user.js" {
                    return """
                    // ==UserScript==
                    // @name Demo Script
                    // @version 2.0.0
                    // @match https://example.com/*
                    // @downloadURL https://example.invalid/demo.user.js
                    // ==/UserScript==
                    console.log("v2");
                    """
                }
                throw URLError(.fileDoesNotExist)
            },
            openDirectoryHandler: { url in
                box.openedURL = url
                return true
            },
            chooseDirectoryHandler: { _ in customDir }
        )

        // 1. REQ_PLATFORM & NATIVE_CHECKS & PAGE_INIT_DATA
        let platform = try await sendDict(host, ["name": "REQ_PLATFORM"])
        XCTAssertEqual(platform["platform"] as? String, "macos")

        let checks = try await sendDict(host, ["name": "NATIVE_CHECKS"])
        XCTAssertNil(checks["error"])

        let initData = try await sendDict(host, ["name": "PAGE_INIT_DATA"])
        XCTAssertEqual(initData["platform"] as? String, "macos")
        XCTAssertEqual(initData["active"] as? Bool, true)
        XCTAssertNotNil(initData["saveLocation"] as? String)

        // 2. CHANGE_SAVE_LOCATION -> 切换到自定义共享目录并通知回调
        let changeResp = try await sendDict(host, ["name": "CHANGE_SAVE_LOCATION"]) {
            box.changed = true
        }
        XCTAssertEqual(changeResp["success"] as? Bool, true)
        XCTAssertTrue(box.changed)
        XCTAssertEqual(try host.currentScriptsDirectory().standardizedFileURL, customDir.standardizedFileURL)

        let openResp = try await sendDict(host, ["name": "OPEN_SAVE_LOCATION"])
        XCTAssertEqual(openResp["success"] as? Bool, true)
        XCTAssertEqual(box.openedURL?.standardizedFileURL, customDir.standardizedFileURL)

        // 3. POPUP_INSTALL_CHECK & POPUP_INSTALL_SCRIPT
        let scriptV1 = """
        // ==UserScript==
        // @name Demo Script
        // @description Demo desc
        // @version 1.0.0
        // @match https://example.com/*
        // @downloadURL https://example.invalid/demo.user.js
        // @grant GM_getValue
        // ==/UserScript==
        window.__demoV1 = true;
        """
        let checkBefore = try await sendDict(host, ["name": "POPUP_INSTALL_CHECK", "content": scriptV1])
        XCTAssertEqual(checkBefore["installed"] as? Bool, false)

        let installResp = try await sendDict(host, ["name": "POPUP_INSTALL_SCRIPT", "content": scriptV1])
        XCTAssertEqual(installResp["success"] as? Bool, true)
        XCTAssertEqual(installResp["filename"] as? String, "Demo Script.user.js")

        let checkAfter = try await sendDict(host, ["name": "POPUP_INSTALL_CHECK", "content": scriptV1])
        XCTAssertEqual(checkAfter["installed"] as? Bool, true)

        // 4. REQ_USERSCRIPTS / POPUP_MATCHES / POPUP_BADGE_COUNT
        let req = try await sendDict(host, ["name": "REQ_USERSCRIPTS", "url": "https://example.com/page", "isTop": true])
        let files = try XCTUnwrap(req["files"] as? [String: Any])
        let jsList = try XCTUnwrap(files["js"] as? [[String: Any]])
        XCTAssertEqual(jsList.count, 1)
        let scriptObj = try XCTUnwrap(jsList[0]["scriptObject"] as? [String: Any])
        XCTAssertEqual(scriptObj["name"] as? String, "Demo Script")
        XCTAssertEqual(scriptObj["grant"] as? [String], ["GM_getValue"])

        let badge = try await sendDict(host, ["name": "POPUP_BADGE_COUNT", "url": "https://example.com/page", "frameUrls": []])
        XCTAssertEqual(badge["count"] as? Int, 1)

        // 子框架命中标记 subframe = true
        let popupSub = try await sendDict(host, ["name": "POPUP_MATCHES", "url": "https://other.invalid/", "frameUrls": ["https://example.com/embed"]])
        let subMatches = try XCTUnwrap(popupSub["matches"] as? [[String: Any]])
        XCTAssertEqual(subMatches.count, 1)
        XCTAssertEqual(subMatches[0]["subframe"] as? Bool, true)

        // 5. TOGGLE_ITEM & TOGGLE_EXTENSION
        _ = await host.handleMessage(["name": "TOGGLE_ITEM", "item": ["filename": "Demo Script.user.js"]])
        let badgeAfterDisable = try await sendDict(host, ["name": "POPUP_BADGE_COUNT", "url": "https://example.com/page", "frameUrls": []])
        XCTAssertEqual(badgeAfterDisable["count"] as? Int, 0)

        _ = await host.handleMessage(["name": "TOGGLE_ITEM", "item": ["filename": "Demo Script.user.js"]])
        _ = await host.handleMessage(["name": "TOGGLE_EXTENSION", "active": "false"])
        let badgeGlobalOff = try await sendDict(host, ["name": "POPUP_BADGE_COUNT", "url": "https://example.com/page", "frameUrls": []])
        XCTAssertEqual(badgeGlobalOff["count"] as? Int, 0)
        _ = await host.handleMessage(["name": "TOGGLE_EXTENSION", "active": "true"])

        // 6. POPUP_CHECK_UPDATES & PAGE_UPDATE
        let updatesResp = try await sendDict(host, ["name": "POPUP_CHECK_UPDATES"])
        let updates = try XCTUnwrap(updatesResp["updates"] as? [[String: Any]])
        XCTAssertEqual(updates.count, 1)
        XCTAssertEqual(updates[0]["version"] as? String, "2.0.0")

        let pageUpdate = try await sendDict(host, ["name": "PAGE_UPDATE", "content": scriptV1])
        XCTAssertTrue((pageUpdate["content"] as? String)?.contains("2.0.0") == true)

        // 7. PAGE_SAVE（编辑器保存新 CSS）与 PAGE_TRASH（含路径穿越拦截）
        let cssSave = try await sendDict(host, [
            "name": "PAGE_SAVE",
            "item": ["name": "Dark Mode", "filename": "Dark Mode.css", "type": "css", "temp": true],
            "content": "/* ==UserStyle==\n@name Dark Mode\n@match https://example.com/*\n==/UserStyle== */\nbody { background: #111; }"
        ])
        XCTAssertNil(cssSave["error"])
        XCTAssertEqual(cssSave["filename"] as? String, "Dark Mode.user.css")
        XCTAssertEqual(cssSave["type"] as? String, "css")

        let rawAllFiles = await host.handleMessage(["name": "PAGE_ALL_FILES"])
        let allFiles = try XCTUnwrap(rawAllFiles as? [[String: Any]])
        XCTAssertEqual(allFiles.count, 2)

        // 路径穿越必须被拒绝
        let traversalTrash = try await sendDict(host, ["name": "PAGE_TRASH", "item": ["filename": "../ws/userscripts-host.json"]])
        XCTAssertNotNil(traversalTrash["error"])

        let okTrash = try await sendDict(host, ["name": "PAGE_TRASH", "item": ["filename": "Dark Mode.user.css"]])
        XCTAssertEqual(okTrash["success"] as? Bool, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: customDir.appendingPathComponent("Dark Mode.user.css").path))
    }

    // MARK: - 安全加固与边界回归测试

    func testSecurityHardeningAndEdgeCases() async throws {
        let wsRoot = tempRoot.appendingPathComponent("ws-sec", isDirectory: true)
        let outsideSecret = tempRoot.appendingPathComponent("secret.js")
        try Data("// ==UserScript==\n// @name Secret\n// @match https://example.com/*\n// ==/UserScript==\nwindow.secret=1;".utf8).write(to: outsideSecret)

        final class FetchRecorder: @unchecked Sendable {
            var fetchedURLs: [URL] = []
        }
        let recorder = FetchRecorder()

        let host = UserscriptsNativeHost(
            workspaceRoot: wsRoot,
            remoteFetcher: { url in
                recorder.fetchedURLs.append(url)
                if url.absoluteString == "https://example.invalid/bad.html" {
                    return "<html><body>502 Bad Gateway</body></html>"
                }
                if url.absoluteString == "https://example.invalid/style.user.css" {
                    return "/* ==UserStyle==\n@name My Style\n@version 2.0.0\n@match https://example.com/*\n==/UserStyle== */\nbody { color: red; }"
                }
                throw URLError(.unsupportedURL)
            }
        )

        let scriptsDir = try host.currentScriptsDirectory()

        // 1. file:// 协议的 @downloadURL / @updateURL 必须被拦截，绝不调用 remoteFetcher
        let fileSchemeScript = """
        // ==UserScript==
        // @name FileProbe
        // @version 1.0.0
        // @match https://example.com/*
        // @downloadURL file://\(outsideSecret.path)
        // ==/UserScript==
        console.log("x");
        """
        let pageUpdateFileErr = try await sendDict(host, ["name": "PAGE_UPDATE", "content": fileSchemeScript])
        XCTAssertNotNil(pageUpdateFileErr["error"], "PAGE_UPDATE 必须拒绝 file:// URL")
        XCTAssertTrue(recorder.fetchedURLs.isEmpty, "file:// URL 绝不能传递到 remoteFetcher")

        _ = try await sendDict(host, ["name": "POPUP_INSTALL_SCRIPT", "content": fileSchemeScript])
        let singleFileErr = try await sendDict(host, ["name": "POPUP_UPDATE_SINGLE", "filename": "FileProbe.user.js", "url": "https://example.com/", "frameUrls": []])
        XCTAssertNotNil(singleFileErr["error"], "POPUP_UPDATE_SINGLE 必须拒绝 file:// URL")
        XCTAssertTrue(recorder.fetchedURLs.isEmpty)

        // 2. 符号链接逃逸：目录内指向外部文件的 symlink 不得被 loadAllScripts 或本地 @require 读取
        let symlinkPath = scriptsDir.appendingPathComponent("Escape.user.js")
        try FileManager.default.createSymbolicLink(at: symlinkPath, withDestinationURL: outsideSecret)
        let loaded = try host.loadAllScripts()
        XCTAssertFalse(loaded.contains(where: { $0.filename == "Escape.user.js" }), "指向目录外的符号链接必须被 loadAllScripts 忽略")
        let trashEscape = try await sendDict(host, ["name": "PAGE_TRASH", "item": ["filename": "Escape.user.js"]])
        XCTAssertNotNil(trashEscape["error"], "指向目录外的符号链接不得通过 PAGE_TRASH 操作")

        // 3. 文件名中间含连续点号（如 Wait... Done）应可正常安装、读取与删除
        let ellipsisScript = """
        // ==UserScript==
        // @name Wait... Done
        // @version 1.0.0
        // @match https://example.com/*
        // ==/UserScript==
        console.log("ellipsis");
        """
        let ellipsisInstall = try await sendDict(host, ["name": "POPUP_INSTALL_SCRIPT", "content": ellipsisScript])
        XCTAssertEqual(ellipsisInstall["success"] as? Bool, true)
        XCTAssertEqual(ellipsisInstall["filename"] as? String, "Wait... Done.user.js")
        let ellipsisTrash = try await sendDict(host, ["name": "PAGE_TRASH", "item": ["filename": "Wait... Done.user.js"]])
        XCTAssertEqual(ellipsisTrash["success"] as? Bool, true)

        // 4. APFS 大小写不敏感场景下仅改大小写重命名不得报错
        let renameSave = try await sendDict(host, [
            "name": "PAGE_SAVE",
            "item": ["name": "FileProbe", "filename": "FileProbe.user.js", "type": "js", "temp": false],
            "content": """
            // ==UserScript==
            // @name fileprobe
            // @version 1.0.0
            // @match https://example.com/*
            // @downloadURL https://example.invalid/bad.html
            // ==/UserScript==
            console.log("renamed");
            """
        ])
        XCTAssertNil(renameSave["error"], "仅修改脚本名大小写不应报文件已存在：\(String(describing: renameSave["error"]))")
        XCTAssertEqual(renameSave["filename"] as? String, "fileprobe.user.js")

        // 5. POPUP_UPDATE_SINGLE 收到无元数据的 HTML 错误页时不得覆写本地脚本
        let badHtmlUpdate = try await sendDict(host, ["name": "POPUP_UPDATE_SINGLE", "filename": "fileprobe.user.js", "url": "https://example.com/", "frameUrls": []])
        XCTAssertNotNil(badHtmlUpdate["error"], "远端返回无效 HTML 时必须拒绝覆写")
        let stillIntact = try String(contentsOf: scriptsDir.appendingPathComponent("fileprobe.user.js"), encoding: .utf8)
        XCTAssertTrue(stillIntact.contains("renamed"))

        // 6. .user.css（==UserStyle==）使用小写 @updateurl 应支持 PAGE_UPDATE
        let cssV1 = "/* ==UserStyle==\n@name My Style\n@version 1.0.0\n@updateurl https://example.invalid/style.user.css\n@match https://example.com/*\n==/UserStyle== */\nbody {}"
        let cssUpdate = try await sendDict(host, ["name": "PAGE_UPDATE", "content": cssV1])
        XCTAssertNil(cssUpdate["error"])
        XCTAssertTrue((cssUpdate["content"] as? String)?.contains("2.0.0") == true)

        // 7. TOGGLE_ITEM 携带 item.disabled 时幂等按目标态设置，多视图并发点击禁用不会反转回启用
        _ = try await sendDict(host, ["name": "TOGGLE_ITEM", "item": ["filename": "fileprobe.user.js", "disabled": false]])
        _ = try await sendDict(host, ["name": "TOGGLE_ITEM", "item": ["filename": "fileprobe.user.js", "disabled": false]])
        XCTAssertTrue(host.loadSettings().disabledFilenames.contains("fileprobe.user.js"))
    }

    func testAutoDetectsExistingNativeUserscriptsContainerDirectory() throws {
        let fakeHome = tempRoot.appendingPathComponent("fake-home", isDirectory: true)
        let nativeScripts = fakeHome.appendingPathComponent("Library/Containers/com.userscripts.macos/Data/Documents/scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: nativeScripts, withIntermediateDirectories: true)
        try Data("// ==UserScript==\n// @name AutoFound\n// @match https://example.com/*\n// ==/UserScript==\nconsole.log(1);".utf8)
            .write(to: nativeScripts.appendingPathComponent("AutoFound.user.js"))

        let wsRoot = tempRoot.appendingPathComponent("ws-auto", isDirectory: true)
        let host = UserscriptsNativeHost(
            workspaceRoot: wsRoot,
            homeDirectory: fakeHome
        )
        // 纯只读 directoryStatus() 不得创建默认目录或写入 userscripts-host.json
        let status = host.directoryStatus()
        XCTAssertEqual(status.directoryURL.standardizedFileURL, nativeScripts.standardizedFileURL)
        XCTAssertEqual(status.scriptCount, 1)
        XCTAssertTrue(status.isCustomDirectory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: wsRoot.appendingPathComponent("userscripts-host.json").path), "directoryStatus() 不应有写盘副作用")
        XCTAssertFalse(FileManager.default.fileExists(atPath: wsRoot.appendingPathComponent("userscripts").path), "directoryStatus() 不应提前创建默认脚本目录")

        // 明确加载时才自动持久化保存目录
        XCTAssertEqual(try host.loadAllScripts().map(\.name), ["AutoFound"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: wsRoot.appendingPathComponent("userscripts-host.json").path))
    }

    // MARK: - 重构加固专项回归测试

    func testUnclosedMetadataBlockDoesNotSwallowJSDocTags() async throws {
        let unclosed = """
        // ==UserScript==
        // @name Broken Header
        // @match https://example.com/*
        /**
         * @param {string} input
         * @returns {boolean}
         */
        function demo(input) { return !!input; }
        """
        let extracted = UserscriptParser.extractMetadataBlock(from: unclosed, isCSS: false)
        XCTAssertTrue(extracted.metadata.isEmpty, "缺少 ==/UserScript== 结束标记时必须视为无效元数据")
        XCTAssertTrue(extracted.metaString.isEmpty)
        XCTAssertNil(extracted.metadata["param"], "不得吞噬后续 JSDoc @param 标签")

        let host = UserscriptsNativeHost(workspaceRoot: tempRoot.appendingPathComponent("ws-unclosed", isDirectory: true))
        let checkResp = try await sendDict(host, ["name": "POPUP_INSTALL_CHECK", "content": unclosed])
        XCTAssertNotNil(checkResp["error"])
        let installResp = try await sendDict(host, ["name": "POPUP_INSTALL_SCRIPT", "content": unclosed])
        XCTAssertNotNil(installResp["error"])
    }

    func testNamespaceIdentityAndFilenameCollisionAvoidance() async throws {
        let host = UserscriptsNativeHost(workspaceRoot: tempRoot.appendingPathComponent("ws-ns", isDirectory: true))

        let nsAlphaV1 = """
        // ==UserScript==
        // @name Shared Helper
        // @namespace https://alpha.example/
        // @version 1.0.0
        // @match https://example.com/*
        // ==/UserScript==
        console.log("alpha-v1");
        """
        let nsBetaV1 = """
        // ==UserScript==
        // @name Shared Helper
        // @namespace https://beta.example/
        // @version 1.0.0
        // @match https://example.com/*
        // ==/UserScript==
        console.log("beta-v1");
        """
        let nsBetaV2 = nsBetaV1.replacingOccurrences(of: "1.0.0", with: "2.0.0").replacingOccurrences(of: "beta-v1", with: "beta-v2")

        let r1 = try await sendDict(host, ["name": "POPUP_INSTALL_SCRIPT", "content": nsAlphaV1])
        XCTAssertEqual(r1["filename"] as? String, "Shared Helper.user.js")

        let checkBeta = try await sendDict(host, ["name": "POPUP_INSTALL_CHECK", "content": nsBetaV1])
        XCTAssertEqual(checkBeta["installed"] as? Bool, false, "同 @name 不同 @namespace 不应误判为已安装")

        let r2 = try await sendDict(host, ["name": "POPUP_INSTALL_SCRIPT", "content": nsBetaV1])
        let betaFilename = try XCTUnwrap(r2["filename"] as? String)
        XCTAssertNotEqual(betaFilename, "Shared Helper.user.js", "不同 @namespace 必须分配独立防碰撞文件名")
        XCTAssertTrue(betaFilename.hasSuffix(".user.js"))

        // 再次检测并重装 beta 应命中 beta 自身文件而非覆盖 alpha
        let checkBetaAfter = try await sendDict(host, ["name": "POPUP_INSTALL_CHECK", "content": nsBetaV2])
        XCTAssertEqual(checkBetaAfter["installed"] as? Bool, true)
        let r2Reinstall = try await sendDict(host, ["name": "POPUP_INSTALL_SCRIPT", "content": nsBetaV2])
        XCTAssertEqual(r2Reinstall["filename"] as? String, betaFilename)

        let scripts = try host.loadAllScripts()
        XCTAssertEqual(scripts.count, 2)
        XCTAssertEqual(scripts.first(where: { $0.namespace == "https://alpha.example/" })?.version, "1.0.0")
        XCTAssertEqual(scripts.first(where: { $0.namespace == "https://beta.example/" })?.version, "2.0.0")

        // 不同原始 @name 经 sanitizedFilename 清理后碰撞（Foo/Bar vs Foo:Bar）亦不得互相覆盖
        let slashScript = "// ==UserScript==\n// @name Foo/Bar\n// @match https://example.com/*\n// ==/UserScript==\nconsole.log('slash');"
        let colonScript = "// ==UserScript==\n// @name Foo:Bar\n// @match https://example.com/*\n// ==/UserScript==\nconsole.log('colon');"
        let slashResp = try await sendDict(host, ["name": "POPUP_INSTALL_SCRIPT", "content": slashScript])
        let colonResp = try await sendDict(host, ["name": "POPUP_INSTALL_SCRIPT", "content": colonScript])
        XCTAssertNotEqual(slashResp["filename"] as? String, colonResp["filename"] as? String)
        XCTAssertEqual(try host.loadAllScripts().count, 4)
    }

    func testUnifiedUserscriptSuffixIgnoresPlainRequireLibrary() async throws {
        let host = UserscriptsNativeHost(workspaceRoot: tempRoot.appendingPathComponent("ws-suffix", isDirectory: true))
        let dir = try host.currentScriptsDirectory()

        try Data("window.__helperLibLoaded = true;".utf8).write(to: dir.appendingPathComponent("lib.js"))
        try Data("body { margin: 0; }".utf8).write(to: dir.appendingPathComponent("plain.css"))
        let mainScript = """
        // ==UserScript==
        // @name Main Consumer
        // @match https://example.com/*
        // @require lib.js
        // ==/UserScript==
        console.log("main");
        """
        try Data(mainScript.utf8).write(to: dir.appendingPathComponent("Main Consumer.user.js"))

        XCTAssertEqual(host.directoryStatus().scriptCount, 1, "普通 lib.js 与 plain.css 不得计入正式脚本数")
        XCTAssertEqual(try host.loadAllScripts().map(\.filename), ["Main Consumer.user.js"])

        let req = try await sendDict(host, ["name": "REQ_USERSCRIPTS", "url": "https://example.com/a", "isTop": true])
        let files = try XCTUnwrap(req["files"] as? [String: Any])
        let jsList = try XCTUnwrap(files["js"] as? [[String: Any]])
        XCTAssertEqual(jsList.count, 1)
        let code = try XCTUnwrap(jsList[0]["code"] as? String)
        XCTAssertTrue(code.contains("__helperLibLoaded"), "同目录本地 @require lib.js 仍应正常拼接加载")
    }

    func testCorruptedSettingsAreNeverOverwrittenWithEmptyDefaults() async throws {
        let wsRoot = tempRoot.appendingPathComponent("ws-corrupt", isDirectory: true)
        try FileManager.default.createDirectory(at: wsRoot, withIntermediateDirectories: true)
        let settingsURL = wsRoot.appendingPathComponent("userscripts-host.json")
        let corruptedRaw = Data("{ \"isActive\": not_valid_json".utf8)
        try corruptedRaw.write(to: settingsURL)

        let host = UserscriptsNativeHost(workspaceRoot: wsRoot)
        let toggleResp = try await sendDict(host, ["name": "TOGGLE_EXTENSION", "active": false])
        XCTAssertNotNil(toggleResp["error"], "配置损坏时写操作必须报错中止")
        let itemResp = try await sendDict(host, ["name": "TOGGLE_ITEM", "item": ["filename": "Demo.user.js"]])
        XCTAssertNotNil(itemResp["error"])
        XCTAssertThrowsError(try host.setSaveLocation(tempRoot))

        // 原始损坏文件字节必须原封不动，绝不被空默认覆盖
        XCTAssertEqual(try Data(contentsOf: settingsURL), corruptedRaw)
        XCTAssertEqual(host.loadSettings(), UserscriptsHostSettings())
        XCTAssertEqual(try Data(contentsOf: settingsURL), corruptedRaw)
    }

    func testVersionComparisonSupportsVPrefixRejectsDowngradeAndDoesNotResurrectDeletedScript() async throws {
        final class UpdateFixture: @unchecked Sendable {
            var remoteBody: String = ""
            var onFetch: (() -> Void)?
        }
        let fixture = UpdateFixture()
        let host = UserscriptsNativeHost(
            workspaceRoot: tempRoot.appendingPathComponent("ws-ver", isDirectory: true),
            remoteFetcher: { _ in
                fixture.onFetch?()
                return fixture.remoteBody
            }
        )

        let scriptV1 = """
        // ==UserScript==
        // @name Version Guard
        // @version 1.0.0
        // @match https://example.com/*
        // @downloadURL https://example.invalid/ver.user.js
        // ==/UserScript==
        console.log("v1");
        """
        _ = try await sendDict(host, ["name": "POPUP_INSTALL_SCRIPT", "content": scriptV1])

        // 1. 远端带 v 前缀版本 v2.0 必须正确识别为新版本（修复旧实现把 v2.0 解析为 0.0 的致命 Bug）
        fixture.remoteBody = """
        // ==UserScript==
        // @name Version Guard
        // @version v2.0
        // @match https://example.com/*
        // @downloadURL https://example.invalid/ver.user.js
        // ==/UserScript==
        console.log("v2");
        """
        let checkUpdates = try await sendDict(host, ["name": "POPUP_CHECK_UPDATES"])
        let updateList = try XCTUnwrap(checkUpdates["updates"] as? [[String: Any]])
        XCTAssertEqual(updateList.count, 1)
        XCTAssertEqual(updateList[0]["version"] as? String, "v2.0")

        let upgradeResp = try await sendDict(host, [
            "name": "POPUP_UPDATE_SINGLE",
            "filename": "Version Guard.user.js",
            "url": "https://example.com/",
            "frameUrls": [],
        ])
        XCTAssertNil(upgradeResp["error"])
        XCTAssertEqual(try host.loadAllScripts().first?.version, "v2.0")

        // 2. 远端版本更低（v1.5 < v2.0）时 POPUP_UPDATE_SINGLE 必须拒绝静默降级
        fixture.remoteBody = """
        // ==UserScript==
        // @name Version Guard
        // @version v1.5
        // @match https://example.com/*
        // @downloadURL https://example.invalid/ver.user.js
        // ==/UserScript==
        console.log("downgrade");
        """
        let downgradeResp = try await sendDict(host, [
            "name": "POPUP_UPDATE_SINGLE",
            "filename": "Version Guard.user.js",
            "url": "https://example.com/",
            "frameUrls": [],
        ])
        XCTAssertNotNil(downgradeResp["error"], "远端版本低于已安装版本时必须拒绝降级")
        XCTAssertEqual(try host.loadAllScripts().first?.version, "v2.0")

        // 3. 拉取更新期间脚本被删除时，写入前二次确认必须拒绝落盘，绝不复活已删脚本
        let scriptURL = try host.currentScriptsDirectory().appendingPathComponent("Version Guard.user.js")
        fixture.remoteBody = """
        // ==UserScript==
        // @name Version Guard
        // @version v3.0
        // @match https://example.com/*
        // @downloadURL https://example.invalid/ver.user.js
        // ==/UserScript==
        console.log("v3");
        """
        fixture.onFetch = { try? FileManager.default.removeItem(at: scriptURL) }
        let deletedUpdateResp = try await sendDict(host, [
            "name": "POPUP_UPDATE_SINGLE",
            "filename": "Version Guard.user.js",
            "url": "https://example.com/",
            "frameUrls": [],
        ])
        XCTAssertNotNil(deletedUpdateResp["error"], "目标脚本在网络更新期间被删除时不得复活写入")
        XCTAssertFalse(FileManager.default.fileExists(atPath: scriptURL.path))
    }

    func testScriptsListMtimeCacheAndRemoteRequireDiskCacheWithSizeLimit() async throws {
        final class FetchCounter: @unchecked Sendable {
            var counts: [String: Int] = [:]
        }
        let counter = FetchCounter()
        let wsRoot = tempRoot.appendingPathComponent("ws-cache", isDirectory: true)
        let host = UserscriptsNativeHost(
            workspaceRoot: wsRoot,
            remoteFetcher: { url in
                counter.counts[url.absoluteString, default: 0] += 1
                switch url.lastPathComponent {
                case "a.js": return String(repeating: "a", count: 40)
                case "b.js": return String(repeating: "b", count: 45)
                case "c.js": return String(repeating: "c", count: 45)
                case "huge.js": return String(repeating: "h", count: 120)
                default: throw URLError(.fileDoesNotExist)
                }
            }
        )
        host.store.maxRequireCacheEntryBytes = 64
        host.store.maxRequireCacheTotalBytes = 100

        let dir = try host.currentScriptsDirectory()
        let scriptURL = dir.appendingPathComponent("Cached.user.js")
        let contentV1 = """
        // ==UserScript==
        // @name Cached
        // @version 1.0.0
        // @match https://example.com/*
        // @require https://example.invalid/a.js
        // ==/UserScript==
        console.log("v1");
        """
        try Data(contentV1.utf8).write(to: scriptURL)

        // 1. mtime 脚本列表缓存命中与失效
        XCTAssertEqual(try host.loadAllScripts().first?.version, "1.0.0")
        XCTAssertEqual(host.store.scriptsCacheHitCount, 0)
        XCTAssertEqual(try host.loadAllScripts().first?.version, "1.0.0")
        XCTAssertEqual(host.store.scriptsCacheHitCount, 1)

        let contentV2 = contentV1.replacingOccurrences(of: "1.0.0", with: "1.1.0-updated")
        try Data(contentV2.utf8).write(to: scriptURL)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: scriptURL.path)
        XCTAssertEqual(try host.loadAllScripts().first?.version, "1.1.0-updated")
        XCTAssertEqual(try host.loadAllScripts().first?.version, "1.1.0-updated")
        XCTAssertEqual(host.store.scriptsCacheHitCount, 2)

        // 2. 远程 @require 本地目录缓存命中（两次 REQ_USERSCRIPTS 仅触发一次远端拉取）
        _ = try await sendDict(host, ["name": "REQ_USERSCRIPTS", "url": "https://example.com/1", "isTop": true])
        _ = try await sendDict(host, ["name": "REQ_USERSCRIPTS", "url": "https://example.com/2", "isTop": true])
        XCTAssertEqual(counter.counts["https://example.invalid/a.js"], 1, "远程 @require 应命中本地目录缓存")

        // 3. 超过单条目或总上限的远程 @require 不会突破缓存体积上限
        let multiReq = """
        // ==UserScript==
        // @name MultiReq
        // @match https://example.com/*
        // @require https://example.invalid/huge.js
        // @require https://example.invalid/b.js
        // @require https://example.invalid/c.js
        // ==/UserScript==
        console.log("multi");
        """
        try Data(multiReq.utf8).write(to: dir.appendingPathComponent("MultiReq.user.js"))
        _ = try await sendDict(host, ["name": "REQ_USERSCRIPTS", "url": "https://example.com/3", "isTop": true])

        let cacheFiles = try FileManager.default.contentsOfDirectory(
            at: host.store.requireCacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        )
        let totalCachedBytes = cacheFiles.reduce(0) { sum, file in
            sum + ((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        XCTAssertLessThanOrEqual(totalCachedBytes, 100, "远程 @require 本地缓存总字节数不得超过上限")
    }

    func testPartialCacheReuseDoesNotMisalignWhenDirectoryContainsUnreadableOrNonUTF8File() throws {
        let host = UserscriptsNativeHost(workspaceRoot: tempRoot.appendingPathComponent("ws-cache-align", isDirectory: true))
        let dir = try host.currentScriptsDirectory()
        // 写入一个非法 UTF-8 坏文件（按字典序排在最前）与两个正常脚本
        try Data([0xFF, 0xFE, 0xFD]).write(to: dir.appendingPathComponent("00_broken.user.js"))
        try Data("// ==UserScript==\n// @name Alpha\n// @match https://example.com/*\n// ==/UserScript==\nconsole.log('a');".utf8)
            .write(to: dir.appendingPathComponent("01_alpha.user.js"))
        try Data("// ==UserScript==\n// @name Beta\n// @match https://example.com/*\n// ==/UserScript==\nconsole.log('b');".utf8)
            .write(to: dir.appendingPathComponent("02_beta.user.js"))

        let first = try host.loadAllScripts()
        XCTAssertEqual(first.map(\.name), ["Alpha", "Beta"])

        // 新增第三个脚本触发部分缓存复用，必须准确按文件名复用，绝不因前面的坏文件产生错位重复
        try Data("// ==UserScript==\n// @name Gamma\n// @match https://example.com/*\n// ==/UserScript==\nconsole.log('g');".utf8)
            .write(to: dir.appendingPathComponent("03_gamma.user.js"))

        let second = try host.loadAllScripts()
        XCTAssertEqual(second.map(\.name), ["Alpha", "Beta", "Gamma"])
        XCTAssertEqual(second.map(\.filename), ["01_alpha.user.js", "02_beta.user.js", "03_gamma.user.js"])
    }

    // MARK: - 按环境精准启停、跨进程文件锁、并发加载与解析修复测试

    func testPerProfileIsolationInheritGlobalAllowlistOnlyAndZeroGhostState() async throws {
        let wsRoot = tempRoot.appendingPathComponent("ws-profiles", isDirectory: true)
        try FileManager.default.createDirectory(at: wsRoot, withIntermediateDirectories: true)

        // 1. 兼容解码旧版 userscripts-host.json（无 profileConfigs 字段不报错）
        let legacyJSON = #"{"isActive":true,"disabledFilenames":["DisabledGlobal.user.js"],"blacklist":["*://blocked.example/*"]}"#
        try Data(legacyJSON.utf8).write(to: wsRoot.appendingPathComponent("userscripts-host.json"))

        final class FetchTracker: @unchecked Sendable {
            private let lock = NSLock()
            var fetched: [String] = []
            func record(_ url: URL) {
                lock.lock(); fetched.append(url.absoluteString); lock.unlock()
            }
        }
        let tracker = FetchTracker()

        let profileA = UUID()
        let profileB = UUID()
        let profileC = UUID()

        let globalHost = UserscriptsNativeHost(workspaceRoot: wsRoot)
        let hostA = UserscriptsNativeHost(workspaceRoot: wsRoot, profileID: profileA, remoteFetcher: { url in
            tracker.record(url)
            return "window.__lib = 1;"
        })
        let hostB = UserscriptsNativeHost(workspaceRoot: wsRoot, profileID: profileB, remoteFetcher: { url in
            tracker.record(url)
            return "window.__lib = 1;"
        })

        let loadedLegacy = globalHost.loadSettings()
        XCTAssertTrue(loadedLegacy.profileConfigs.isEmpty)
        XCTAssertEqual(loadedLegacy.disabledFilenames, ["DisabledGlobal.user.js"])

        // 写入两个脚本（其中一个带远程 @require，用于验证禁用时不触发远程拉取）
        let dir = try globalHost.currentScriptsDirectory()
        let scriptA = """
        // ==UserScript==
        // @name Alpha Script
        // @match https://example.com/*
        // @require https://cdn.example.invalid/alpha-dep.js
        // ==/UserScript==
        console.log("alpha");
        """
        let scriptB = """
        // ==UserScript==
        // @name DisabledGlobal
        // @match https://example.com/*
        // @run-at context-menu
        // ==/UserScript==
        console.log("disabled-global");
        """
        try Data(scriptA.utf8).write(to: dir.appendingPathComponent("Alpha Script.user.js"))
        try Data(scriptB.utf8).write(to: dir.appendingPathComponent("DisabledGlobal.user.js"))

        // 验证跨进程 userscripts.lock 权限为 0600
        let lockPath = wsRoot.appendingPathComponent("userscripts.lock").path
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockPath))
        let lockPerms = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: lockPath)[.posixPermissions] as? Int)
        XCTAssertEqual(lockPerms, 0o600)

        // 2. Profile A（inheritGlobal）：单独禁用 Alpha、单独启用全局禁用的 DisabledGlobal
        try hostA.setScriptEnabled(false, filename: "Alpha Script.user.js", for: profileA)
        try hostA.setScriptEnabled(true, filename: "DisabledGlobal.user.js", for: profileA)

        // REQ_USERSCRIPTS 在 Profile A 中跳过已禁用的 Alpha，绝不拉取其远程 @require
        let reqA = try await sendDict(hostA, ["name": "REQ_USERSCRIPTS", "url": "https://example.com/home", "isTop": true])
        let filesA = try XCTUnwrap(reqA["files"] as? [String: Any])
        XCTAssertTrue((filesA["js"] as? [[String: Any]])?.isEmpty == true)
        XCTAssertEqual((filesA["menu"] as? [[String: Any]])?.count, 1)
        XCTAssertTrue(tracker.fetched.isEmpty, "当前环境未启用的脚本不得触发 @require 远程拉取")

        // Profile B 仍继承全局：Alpha 启用、DisabledGlobal 禁用
        let badgeA = try await sendDict(hostA, ["name": "POPUP_BADGE_COUNT", "url": "https://example.com/home", "frameUrls": []])
        let badgeB = try await sendDict(hostB, ["name": "POPUP_BADGE_COUNT", "url": "https://example.com/home", "frameUrls": []])
        XCTAssertEqual(badgeA["count"] as? Int, 1)
        XCTAssertEqual(badgeB["count"] as? Int, 1)
        let matchesAResp = try await sendDict(hostA, ["name": "POPUP_MATCHES", "url": "https://example.com/home", "frameUrls": []])
        let matchesA = try XCTUnwrap(matchesAResp["matches"] as? [[String: Any]])
        XCTAssertEqual(matchesA.first(where: { $0["filename"] as? String == "Alpha Script.user.js" })?["disabled"] as? Bool, true)
        XCTAssertEqual(matchesA.first(where: { $0["filename"] as? String == "DisabledGlobal.user.js" })?["disabled"] as? Bool, false)

        // 3. 零幽灵态校验：全局禁用 Alpha 后再全局重新启用，Profile A 不会残留旧的 disabledFilenames 覆盖
        try globalHost.setScriptEnabled(false, filename: "Alpha Script.user.js", for: nil)
        XCTAssertFalse(globalHost.profileConfig(for: profileA).disabledFilenames.contains("Alpha Script.user.js"))
        try globalHost.setScriptEnabled(true, filename: "Alpha Script.user.js", for: nil)
        XCTAssertTrue(globalHost.isScriptEnabled("Alpha Script.user.js", for: profileA))

        // 4. Profile B 切换为 allowlistOnly：只启用白名单脚本，新装脚本绝不自动启用
        try hostB.setProfileMode(.allowlistOnly, for: profileB)
        try hostB.setAllScriptsEnabled(true, filenames: ["Alpha Script.user.js"], for: profileB)
        XCTAssertTrue(hostB.isScriptEnabled("Alpha Script.user.js", for: profileB))
        XCTAssertFalse(hostB.isScriptEnabled("DisabledGlobal.user.js", for: profileB))

        let brandNewScript = """
        // ==UserScript==
        // @name Brand New Tool
        // @match https://example.com/*
        // ==/UserScript==
        console.log("new");
        """
        let installResp = try await sendDict(globalHost, ["name": "POPUP_INSTALL_SCRIPT", "content": brandNewScript])
        XCTAssertEqual(installResp["success"] as? Bool, true)
        XCTAssertTrue(globalHost.isScriptEnabled("Brand New Tool.user.js", for: profileA), "inheritGlobal 环境应自动继承新装脚本")
        XCTAssertFalse(globalHost.isScriptEnabled("Brand New Tool.user.js", for: profileB), "allowlistOnly 环境新装脚本绝不可自动启用")

        // 5. TOGGLE_EXTENSION 与 PAGE_UPDATE_BLACKLIST 按环境隔离
        _ = try await sendDict(hostA, ["name": "TOGGLE_EXTENSION", "active": false])
        _ = try await sendDict(hostB, ["name": "PAGE_UPDATE_BLACKLIST", "blacklist": ["*://only-b.example/*"]])
        let initA = try await sendDict(hostA, ["name": "PAGE_INIT_DATA"])
        let initB = try await sendDict(hostB, ["name": "PAGE_INIT_DATA"])
        XCTAssertEqual(initA["active"] as? Bool, false)
        XCTAssertEqual(initB["active"] as? Bool, true)
        XCTAssertEqual(initA["blacklist"] as? [String], ["*://blocked.example/*"])
        XCTAssertEqual(initB["blacklist"] as? [String], ["*://only-b.example/*"])

        // 6. cloneProfileConfig 与 removeProfileConfig
        try globalHost.cloneProfileConfig(from: profileB, to: profileC)
        XCTAssertEqual(globalHost.profileConfig(for: profileC), globalHost.profileConfig(for: profileB))
        try globalHost.removeProfileConfig(for: profileC)
        XCTAssertNil(globalHost.loadSettings().profileConfigs[profileC])

        // 7. 并发多宿主修改配置，跨进程 flock + NSLock 保护不丢更新
        let profileIDs = (0..<8).map { _ in UUID() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for pid in profileIDs {
                group.addTask {
                    let concurrentHost = UserscriptsNativeHost(workspaceRoot: wsRoot, profileID: pid)
                    try concurrentHost.setProfileMode(.allowlistOnly, for: pid)
                    try concurrentHost.setScriptEnabled(true, filename: "Alpha Script.user.js", for: pid)
                }
            }
            try await group.waitForAll()
        }
        let finalSettings = globalHost.loadSettings()
        for pid in profileIDs {
            XCTAssertEqual(finalSettings.profileConfigs[pid]?.mode, .allowlistOnly)
            XCTAssertEqual(finalSettings.profileConfigs[pid]?.enabledFilenames, ["Alpha Script.user.js"])
        }
    }

    func testConcurrentRequireOrderBOMStrippingFragmentMatchAndNamespaceRename() async throws {
        let wsRoot = tempRoot.appendingPathComponent("ws-concurrent", isDirectory: true)
        let host = UserscriptsNativeHost(
            workspaceRoot: wsRoot,
            remoteFetcher: { url in
                switch url.lastPathComponent {
                case "first.js":
                    try await Task.sleep(nanoseconds: 30_000_000)
                    return "/*FIRST*/"
                case "second.js":
                    return "/*SECOND*/"
                case "theme.css":
                    return "body{color:green;}"
                default:
                    throw URLError(.fileDoesNotExist)
                }
            }
        )

        // 1. @match 不再拼接 #fragment：带 #hash 的页面必须正常命中精确路径规则
        XCTAssertTrue(UserscriptMatcher.matchPattern("https://example.com/page", urlString: "https://example.com/page#section-2"))
        XCTAssertTrue(UserscriptMatcher.matchPattern("https://example.com/page?tab=1", urlString: "https://example.com/page?tab=1#top"))
        XCTAssertFalse(UserscriptMatcher.matchPattern("https://example.com/other", urlString: "https://example.com/page#other"))

        // 2. 带 UTF-8 BOM 的脚本文件读取与并发 @require / @resource 加载保持声明顺序
        let dir = try host.currentScriptsDirectory()
        let bom = Data([0xEF, 0xBB, 0xBF])
        let bomScript = """
        // ==UserScript==
        // @name BOM Script
        // @match https://example.com/page
        // @require https://cdn.example.invalid/first.js
        // @require https://cdn.example.invalid/second.js
        // @resource theme https://cdn.example.invalid/theme.css
        // ==/UserScript==
        /*BODY*/
        """
        try (bom + Data(bomScript.utf8)).write(to: dir.appendingPathComponent("BOM Script.user.js"))

        let loaded = try host.loadAllScripts()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].name, "BOM Script")
        XCTAssertFalse(loaded[0].content.hasPrefix("\u{FEFF}"), "读取脚本时应自动剥离 UTF-8 BOM")

        let req = try await sendDict(host, ["name": "REQ_USERSCRIPTS", "url": "https://example.com/page#anchor", "isTop": true])
        let files = try XCTUnwrap(req["files"] as? [String: Any])
        let jsList = try XCTUnwrap(files["js"] as? [[String: Any]])
        XCTAssertEqual(jsList.count, 1)
        let code = try XCTUnwrap(jsList[0]["code"] as? String)
        let firstIdx = try XCTUnwrap(code.range(of: "/*FIRST*/")?.lowerBound)
        let secondIdx = try XCTUnwrap(code.range(of: "/*SECOND*/")?.lowerBound)
        let bodyIdx = try XCTUnwrap(code.range(of: "/*BODY*/")?.lowerBound)
        XCTAssertLessThan(firstIdx, secondIdx, "并发加载多个 @require 后必须按声明顺序拼接")
        XCTAssertLessThan(secondIdx, bodyIdx)
        let scriptObj = try XCTUnwrap(jsList[0]["scriptObject"] as? [String: Any])
        let resources = try XCTUnwrap(scriptObj["resources"] as? [String: String])
        XCTAssertEqual(resources["theme"], "body{color:green;}")

        // 3. PAGE_SAVE 重命名时遇到同 @name 不同 @namespace 的既有文件，自动分配防碰撞文件名并迁移单环境开关
        let nsA = """
        // ==UserScript==
        // @name Common Name
        // @namespace https://ns-a.example/
        // @match https://example.com/*
        // ==/UserScript==
        console.log("ns-a");
        """
        let nsB = """
        // ==UserScript==
        // @name Original B
        // @namespace https://ns-b.example/
        // @match https://example.com/*
        // ==/UserScript==
        console.log("ns-b");
        """
        _ = try await sendDict(host, ["name": "POPUP_INSTALL_SCRIPT", "content": nsA])
        let installB = try await sendDict(host, ["name": "POPUP_INSTALL_SCRIPT", "content": nsB])
        let oldBFilename = try XCTUnwrap(installB["filename"] as? String)

        let pid = UUID()
        try host.setProfileMode(.allowlistOnly, for: pid)
        try host.setScriptEnabled(true, filename: oldBFilename, for: pid)

        let renamedBContent = nsB.replacingOccurrences(of: "Original B", with: "Common Name")
        let renameResp = try await sendDict(host, [
            "name": "PAGE_SAVE",
            "item": ["name": "Original B", "filename": oldBFilename, "type": "js", "temp": false],
            "content": renamedBContent,
        ])
        XCTAssertNil(renameResp["error"], "不同 @namespace 重命名为同名时不应碰撞失败：\(String(describing: renameResp["error"]))")
        let newBFilename = try XCTUnwrap(renameResp["filename"] as? String)
        XCTAssertNotEqual(newBFilename, "Common Name.user.js")
        XCTAssertTrue(host.isScriptEnabled(newBFilename, for: pid), "重命名后应同步迁移单环境白名单文件名")
        XCTAssertFalse(host.profileConfig(for: pid).enabledFilenames.contains(oldBFilename))

        // 删除脚本时同步清理单环境配置中的残留文件名
        let trashResp = try await sendDict(host, ["name": "PAGE_TRASH", "item": ["filename": newBFilename]])
        XCTAssertEqual(trashResp["success"] as? Bool, true)
        XCTAssertFalse(host.profileConfig(for: pid).enabledFilenames.contains(newBFilename))
    }

    func testScriptWriteMessagesPostConfigChangedNotification() async throws {
        let wsRoot = tempRoot.appendingPathComponent("ws-notify-\(UUID().uuidString)", isDirectory: true)
        let expectedScope = UserscriptsNativeHost.notificationScope(for: wsRoot)

        final class NotificationWaiter: @unchecked Sendable {
            private let lock = NSLock()
            private var pendingExpectation: XCTestExpectation?
            private var count = 0

            var totalCount: Int {
                lock.lock()
                defer { lock.unlock() }
                return count
            }

            func expectNext(_ expectation: XCTestExpectation) {
                lock.lock()
                pendingExpectation = expectation
                lock.unlock()
            }

            func recordDelivery() {
                lock.lock()
                count += 1
                let exp = pendingExpectation
                pendingExpectation = nil
                lock.unlock()
                exp?.fulfill()
            }
        }

        let waiter = NotificationWaiter()
        let observerQueue = OperationQueue()
        observerQueue.maxConcurrentOperationCount = 1
        let observer = DistributedNotificationCenter.default().addObserver(
            forName: UserscriptsNativeHost.configChangedNotification,
            object: expectedScope,
            queue: observerQueue
        ) { _ in
            waiter.recordDelivery()
        }
        defer { DistributedNotificationCenter.default().removeObserver(observer) }

        final class RemoteVersionBox: @unchecked Sendable {
            private let lock = NSLock()
            private var versions: [String: String] = [:]
            func set(_ version: String, for key: String) {
                lock.lock(); versions[key] = version; lock.unlock()
            }
            func get(_ key: String) -> String? {
                lock.lock(); defer { lock.unlock() }; return versions[key]
            }
        }
        let remoteVersions = RemoteVersionBox()
        remoteVersions.set("2.0.0", for: "alpha.user.js")
        remoteVersions.set("2.0.0", for: "beta.user.js")

        let host = UserscriptsNativeHost(
            workspaceRoot: wsRoot,
            remoteFetcher: { url in
                let key = url.lastPathComponent
                guard let version = remoteVersions.get(key) else {
                    throw URLError(.fileDoesNotExist)
                }
                let scriptName = key == "alpha.user.js" ? "Alpha Notify" : "Beta Notify"
                return """
                // ==UserScript==
                // @name \(scriptName)
                // @version \(version)
                // @match https://example.com/*
                // @downloadURL \(url.absoluteString)
                // ==/UserScript==
                console.log("\(version)");
                """
            }
        )

        // 1. POPUP_INSTALL_SCRIPT 成功写盘后应广播 configChangedNotification
        let installExp = expectation(description: "POPUP_INSTALL_SCRIPT 触发跨进程配置变更通知")
        waiter.expectNext(installExp)
        let alphaV1 = """
        // ==UserScript==
        // @name Alpha Notify
        // @version 1.0.0
        // @match https://example.com/*
        // @downloadURL https://example.invalid/alpha.user.js
        // ==/UserScript==
        console.log("1.0.0");
        """
        let installResp = try await sendDict(host, ["name": "POPUP_INSTALL_SCRIPT", "content": alphaV1])
        XCTAssertEqual(installResp["success"] as? Bool, true)
        await fulfillment(of: [installExp], timeout: 3.0)

        // 2. PAGE_SAVE 成功写盘后应广播 configChangedNotification
        let saveExp = expectation(description: "PAGE_SAVE 触发跨进程配置变更通知")
        waiter.expectNext(saveExp)
        let betaV1 = """
        // ==UserScript==
        // @name Beta Notify
        // @version 1.0.0
        // @match https://example.com/*
        // @downloadURL https://example.invalid/beta.user.js
        // ==/UserScript==
        console.log("beta-1.0.0");
        """
        let saveResp = try await sendDict(host, [
            "name": "PAGE_SAVE",
            "item": ["name": "Beta Notify", "filename": "Beta Notify.user.js", "type": "js", "temp": true],
            "content": betaV1,
        ])
        XCTAssertNil(saveResp["error"])
        await fulfillment(of: [saveExp], timeout: 3.0)

        // 3. POPUP_UPDATE_SINGLE 成功写盘后应广播 configChangedNotification
        let updateSingleExp = expectation(description: "POPUP_UPDATE_SINGLE 触发跨进程配置变更通知")
        waiter.expectNext(updateSingleExp)
        let singleResp = try await sendDict(host, [
            "name": "POPUP_UPDATE_SINGLE",
            "filename": "Alpha Notify.user.js",
            "url": "https://example.com/",
            "frameUrls": [],
        ])
        XCTAssertNil(singleResp["error"])
        await fulfillment(of: [updateSingleExp], timeout: 3.0)

        // 4. POPUP_UPDATE_ALL 成功写盘后应广播 configChangedNotification
        let updateAllExp = expectation(description: "POPUP_UPDATE_ALL 触发跨进程配置变更通知")
        waiter.expectNext(updateAllExp)
        let allResp = try await sendDict(host, ["name": "POPUP_UPDATE_ALL"])
        XCTAssertNil(allResp["error"])
        await fulfillment(of: [updateAllExp], timeout: 3.0)

        // 5. 无实际写盘的 POPUP_UPDATE_ALL（所有脚本均已最新）不应重复触发多余通知
        let countBeforeNoop = waiter.totalCount
        let noopResp = try await sendDict(host, ["name": "POPUP_UPDATE_ALL"])
        XCTAssertNil(noopResp["error"])
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(waiter.totalCount, countBeforeNoop, "未发生实际写盘的更新调用不应发送多余广播")
    }

    func testAllowlistSwitchClearsInheritOverrideNoopBatchDoesNotPersistAndReturnSettings() throws {
        let wsRoot = tempRoot.appendingPathComponent("ws-allowlist-clean", isDirectory: true)
        let host = UserscriptsNativeHost(workspaceRoot: wsRoot)
        let profileA = UUID()
        let profileB = UUID()
        let freshProfile = UUID()

        // 1. 空操作 setAllScriptsEnabled 绝不凭空创建 userscripts-host.json 或默认 profileConfig
        let noopEmpty = try host.setAllScriptsEnabled(true, filenames: [], for: freshProfile)
        XCTAssertTrue(noopEmpty.profileConfigs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: wsRoot.appendingPathComponent("userscripts-host.json").path))

        let noopAlreadyGlobal = try host.setAllScriptsEnabled(true, filenames: ["GlobalOn.user.js"], for: freshProfile)
        XCTAssertNil(noopAlreadyGlobal.profileConfigs[freshProfile])
        XCTAssertFalse(FileManager.default.fileExists(atPath: wsRoot.appendingPathComponent("userscripts-host.json").path))

        // 2. 在 inheritGlobal 下对全局禁用脚本做反向覆写启用，随后切换到 allowlistOnly（默认 initialEnabledFilenames = nil）
        let afterGlobalDisable = try host.setGlobalScriptEnabled(false, filename: "GlobalOff.user.js")
        XCTAssertEqual(afterGlobalDisable.disabledFilenames, ["GlobalOff.user.js"])

        let afterReverseOverride = try host.setScriptEnabled(true, filename: "GlobalOff.user.js", for: profileA)
        XCTAssertEqual(afterReverseOverride.profileConfigs[profileA]?.enabledFilenames, ["GlobalOff.user.js"])
        XCTAssertTrue(afterReverseOverride.isScriptEnabled("GlobalOff.user.js", for: profileA))

        let afterSwitchClean = try host.setProfileMode(.allowlistOnly, for: profileA)
        XCTAssertEqual(afterSwitchClean.profileConfigs[profileA]?.mode, .allowlistOnly)
        XCTAssertEqual(
            afterSwitchClean.profileConfigs[profileA]?.enabledFilenames,
            [],
            "从 inheritGlobal 切到 allowlistOnly 默认必须清空，绝不能把全局禁用反向覆写残留误当作白名单"
        )
        XCTAssertFalse(afterSwitchClean.isScriptEnabled("GlobalOff.user.js", for: profileA))

        // 3. 显式传入 initialEnabledFilenames 时按去重排序结果初始化白名单
        let afterExplicitInit = try host.setProfileMode(
            .allowlistOnly,
            for: profileB,
            initialEnabledFilenames: ["b.user.js", "a.user.js", "a.user.js"]
        )
        XCTAssertEqual(afterExplicitInit.profileConfigs[profileB]?.enabledFilenames, ["a.user.js", "b.user.js"])
        XCTAssertEqual(afterExplicitInit, host.loadSettings())

        // 4. 批量单次 Set 运算：同时启用/禁用多脚本正确处理全局禁用覆写与白名单
        let afterBatchInherit = try host.setAllScriptsEnabled(false, filenames: ["GlobalOff.user.js", "NormalA.user.js", "NormalB.user.js"], for: freshProfile)
        XCTAssertEqual(afterBatchInherit.profileConfigs[freshProfile]?.disabledFilenames, ["NormalA.user.js", "NormalB.user.js"])
        XCTAssertEqual(afterBatchInherit.profileConfigs[freshProfile]?.enabledFilenames, [])

        let afterBatchClearAllowlist = try host.setAllScriptsEnabled(false, filenames: [], for: profileB)
        XCTAssertEqual(afterBatchClearAllowlist.profileConfigs[profileB]?.enabledFilenames, [])
    }

    func testWriteLockFailureThrowsAndPreventsUnlockedWrites() async throws {
        let wsRoot = tempRoot.appendingPathComponent("ws-lock-fail", isDirectory: true)
        try FileManager.default.createDirectory(at: wsRoot, withIntermediateDirectories: true)
        // 用同名目录占位 userscripts.lock，模拟写锁 open() 失败（EISDIR）
        try FileManager.default.createDirectory(
            at: wsRoot.appendingPathComponent("userscripts.lock", isDirectory: true),
            withIntermediateDirectories: true
        )

        let host = UserscriptsNativeHost(workspaceRoot: wsRoot)
        let pid = UUID()
        XCTAssertThrowsError(try host.setProfileMode(.allowlistOnly, for: pid)) { error in
            let nsError = error as NSError
            XCTAssertEqual(nsError.domain, NSPOSIXErrorDomain)
            XCTAssertEqual(nsError.code, Int(EISDIR))
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: wsRoot.appendingPathComponent("userscripts-host.json").path),
            "写锁失败时绝不能静默无锁落盘配置"
        )

        let saveResp = try await sendDict(host, [
            "name": "PAGE_SAVE",
            "item": ["name": "Blocked", "filename": "Blocked.user.js", "type": "js", "temp": true],
            "content": "// ==UserScript==\n// @name Blocked\n// @match https://example.com/*\n// ==/UserScript==\nconsole.log(1);",
        ])
        XCTAssertNotNil(saveResp["error"], "写锁失败时 PAGE_SAVE 必须拒绝写入并返回错误")

        // 纯只读 directoryStatus() 在全新不存在目录上绝不创建锁文件或配置
        let untouchedRoot = tempRoot.appendingPathComponent("ws-untouched-\(UUID().uuidString)", isDirectory: true)
        let untouchedHost = UserscriptsNativeHost(workspaceRoot: untouchedRoot, homeDirectory: tempRoot)
        _ = untouchedHost.directoryStatus()
        XCTAssertFalse(FileManager.default.fileExists(atPath: untouchedRoot.path))
    }

    func testAsyncGateWithPermitReleasesOnErrorAndNotificationScopeAndSingleSaveLocationBroadcast() async throws {
        // 1. UserscriptsAsyncGate.withPermit 抛出异常后必须释放许可，后续等待者不得死锁
        enum GateTestError: Error { case boom }
        let gate = UserscriptsAsyncGate()

        do {
            let _: Int = try await gate.withPermit {
                throw GateTestError.boom
            }
            XCTFail("预期抛出 GateTestError.boom")
        } catch GateTestError.boom {
            // expected
        }

        let secondResult = await gate.withPermit { "released-ok" }
        XCTAssertEqual(secondResult, "released-ok")

        // 2. notificationScope 与 ExtensionsSyncNotification.workspaceScope 路径顺序完全一致（含符号链接）
        let realWS = tempRoot.appendingPathComponent("ws-real-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: realWS, withIntermediateDirectories: true)
        let symlinkWS = tempRoot.appendingPathComponent("ws-link-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: symlinkWS, withDestinationURL: realWS)
        XCTAssertEqual(
            UserscriptsNativeHost.notificationScope(for: symlinkWS),
            ExtensionsSyncNotification.workspaceScope(for: symlinkWS)
        )
        XCTAssertEqual(
            UserscriptsNativeHost.notificationScope(for: symlinkWS),
            UserscriptsNativeHost.notificationScope(for: realWS)
        )

        // 3. setSaveLocation 只发 saveLocationChangedNotification，不再叠加重复 configChangedNotification
        let customDir = tempRoot.appendingPathComponent("custom-save-loc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: customDir, withIntermediateDirectories: true)

        final class DualCounter: @unchecked Sendable {
            private let lock = NSLock()
            var saveLocCount = 0
            var configCount = 0
            var onSaveLoc: XCTestExpectation?
            func recordSaveLoc() {
                lock.lock()
                saveLocCount += 1
                let exp = onSaveLoc
                onSaveLoc = nil
                lock.unlock()
                exp?.fulfill()
            }
            func recordConfig() {
                lock.lock()
                configCount += 1
                lock.unlock()
            }
            func snapshot() -> (Int, Int) {
                lock.lock(); defer { lock.unlock() }
                return (saveLocCount, configCount)
            }
        }
        let dual = DualCounter()
        let scope = UserscriptsNativeHost.notificationScope(for: realWS)
        let obsQueue = OperationQueue()
        obsQueue.maxConcurrentOperationCount = 1
        let saveObs = DistributedNotificationCenter.default().addObserver(
            forName: UserscriptsNativeHost.saveLocationChangedNotification,
            object: scope,
            queue: obsQueue
        ) { _ in dual.recordSaveLoc() }
        let cfgObs = DistributedNotificationCenter.default().addObserver(
            forName: UserscriptsNativeHost.configChangedNotification,
            object: scope,
            queue: obsQueue
        ) { _ in dual.recordConfig() }
        defer {
            DistributedNotificationCenter.default().removeObserver(saveObs)
            DistributedNotificationCenter.default().removeObserver(cfgObs)
        }

        let saveExp = expectation(description: "setSaveLocation 仅触发一次 saveLocationChangedNotification")
        dual.onSaveLoc = saveExp
        let host = UserscriptsNativeHost(workspaceRoot: realWS)
        try host.setSaveLocation(customDir)
        await fulfillment(of: [saveExp], timeout: 3.0)
        try await Task.sleep(nanoseconds: 150_000_000)

        let counts = dual.snapshot()
        XCTAssertEqual(counts.0, 1)
        XCTAssertEqual(counts.1, 0, "setSaveLocation 不应同时叠加发送 configChangedNotification")
    }

    func testNativeSafariSyncThreeTierPolicyStateMatrixAndFallback() async throws {
        let wsRoot = tempRoot.appendingPathComponent("ws-native-sync", isDirectory: true)
        let fakeHome = tempRoot.appendingPathComponent("home-native-sync", isDirectory: true)
        let scriptsDir = tempRoot.appendingPathComponent("shared-scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: wsRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: scriptsDir, withIntermediateDirectories: true)

        for name in ["Alpha", "Beta", "Gamma", "Delta"] {
            let content = """
            // ==UserScript==
            // @name \(name)
            // @match https://example.com/*
            // ==/UserScript==
            console.log("\(name)");
            """
            try Data(content.utf8).write(to: scriptsDir.appendingPathComponent("\(name).user.js"))
        }

        let profileA = UUID()
        let profileB = UUID()
        let globalHost = UserscriptsNativeHost(workspaceRoot: wsRoot, homeDirectory: fakeHome)
        let hostA = UserscriptsNativeHost(workspaceRoot: wsRoot, profileID: profileA, homeDirectory: fakeHome)
        let hostB = UserscriptsNativeHost(workspaceRoot: wsRoot, profileID: profileB, homeDirectory: fakeHome)
        try globalHost.setSaveLocation(scriptsDir)

        // 1. 原生状态不可用时，followNativeSafari 降级为默认启用
        XCTAssertEqual(globalHost.nativeSafariState().status, .notAvailable)
        XCTAssertTrue(globalHost.isScriptEnabled("Alpha.user.js", for: profileA))

        // 2. 写入脚本目录同级 manifest.json 模拟原生 Safari 状态：禁用 Beta 与 Gamma
        let nativeManifest = #"{"disabled":["Beta.user.js","Gamma.user.js"],"settings":{"active":"true"}}"#
        try Data(nativeManifest.utf8).write(to: scriptsDir.appendingPathComponent("manifest.json"))

        let synced = globalHost.nativeSafariState()
        XCTAssertEqual(synced.status, .synced)
        XCTAssertEqual(synced.disabledFilenames, ["Beta.user.js", "Gamma.user.js"])

        // 跟随原生 Safari：Alpha 启用，Beta/Gamma 禁用
        XCTAssertTrue(globalHost.isScriptEnabled("Alpha.user.js", for: profileA))
        XCTAssertFalse(globalHost.isScriptEnabled("Beta.user.js", for: profileA))
        XCTAssertFalse(globalHost.isScriptEnabled("Gamma.user.js", for: profileA))

        // 3. 第 2 层全局策略覆盖原生：Beta 强制全局启用，Alpha 强制全局禁用
        try globalHost.setGlobalScriptPolicy(.forceEnabled, filename: "Beta.user.js")
        try globalHost.setGlobalScriptPolicy(.forceDisabled, filename: "Alpha.user.js")
        XCTAssertTrue(globalHost.isScriptEnabled("Beta.user.js", for: profileA))
        XCTAssertFalse(globalHost.isScriptEnabled("Alpha.user.js", for: profileA))

        // 4. 第 3 层单环境覆写与恢复继承：Profile A 单独启用原生禁用的 Gamma
        try hostA.setScriptEnabled(true, filename: "Gamma.user.js", for: profileA)
        XCTAssertEqual(
            hostA.loadSettings().scriptEffectiveSource("Gamma.user.js", for: profileA, nativeState: synced),
            .profileOverrideEnabled
        )
        XCTAssertTrue(hostA.isScriptEnabled("Gamma.user.js", for: profileA))
        XCTAssertFalse(hostB.isScriptEnabled("Gamma.user.js", for: profileB))

        // 验证 REQ_USERSCRIPTS 在 Profile A 仅注入 Beta、Gamma、Delta（Alpha 已全局禁用）
        let reqA = try await sendDict(hostA, ["name": "REQ_USERSCRIPTS", "url": "https://example.com/a", "isTop": true])
        let jsA = try XCTUnwrap((reqA["files"] as? [String: Any])?["js"] as? [[String: Any]])
        let injectedFilenames = Set(jsA.compactMap { ($0["scriptObject"] as? [String: Any])?["filename"] as? String })
        XCTAssertEqual(injectedFilenames, ["Beta.user.js", "Gamma.user.js", "Delta.user.js"])

        // 恢复继承后 Gamma 回到跟随原生 Safari（禁用）
        try hostA.restoreProfileScriptInherit(filename: "Gamma.user.js", for: profileA)
        XCTAssertFalse(hostA.isScriptEnabled("Gamma.user.js", for: profileA))
        XCTAssertEqual(
            hostA.loadSettings().scriptEffectiveSource("Gamma.user.js", for: profileA, nativeState: synced),
            .nativeSafariDisabled
        )

        // 5. Profile B 白名单隔离：仅勾选 Alpha，即便全局禁用 Alpha 或原生启用 Delta 均不干扰白名单
        try hostB.setProfileMode(.allowlistOnly, for: profileB, initialEnabledFilenames: ["Alpha.user.js"])
        XCTAssertTrue(hostB.isScriptEnabled("Alpha.user.js", for: profileB))
        XCTAssertFalse(hostB.isScriptEnabled("Beta.user.js", for: profileB))
        XCTAssertFalse(hostB.isScriptEnabled("Delta.user.js", for: profileB))

        // 6. 授权原生容器根目录（内含 Data/Documents/manifest.json）时应正确定位并同步原生状态
        let containerRoot = tempRoot.appendingPathComponent("mock-native-container", isDirectory: true)
        let containerDocs = containerRoot.appendingPathComponent("Data/Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: containerDocs, withIntermediateDirectories: true)
        try #"{"disabled":["Delta.user.js"]}"#.write(
            to: containerDocs.appendingPathComponent("manifest.json"),
            atomically: true,
            encoding: .utf8
        )
        try hostA.setNativeStateDirectory(containerRoot)
        let containerSynced = hostA.nativeSafariState()
        XCTAssertEqual(containerSynced.status, .synced)
        XCTAssertEqual(containerSynced.disabledFilenames, ["Delta.user.js"])

        // 7. 解码同时含 legacy disabledFilenames 与显式 followNativeSafari 策略时，显式策略不得被旧字段覆写
        let mixedJSON = """
        {
          "isActive": true,
          "disabledFilenames": ["Gamma.user.js", "LegacyOnly.user.js"],
          "globalScriptPolicies": {
            "Gamma.user.js": "followNativeSafari"
          }
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(UserscriptsHostSettings.self, from: mixedJSON)
        XCTAssertEqual(decoded.globalPolicy(for: "Gamma.user.js"), .followNativeSafari)
        XCTAssertEqual(decoded.globalPolicy(for: "LegacyOnly.user.js"), .forceDisabled)
    }

    func testAppStoreExtensionContainerAndPermissionDeniedDirectoryStatus() throws {
        let wsRoot = tempRoot.appendingPathComponent("ws-appstore-container", isDirectory: true)
        let fakeHome = tempRoot.appendingPathComponent("home-appstore-container", isDirectory: true)
        let extDocs = fakeHome.appendingPathComponent(
            "Library/Containers/com.userscripts.macos.Userscripts-Extension/Data/Documents",
            isDirectory: true
        )
        let extScripts = extDocs.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: wsRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: extScripts, withIntermediateDirectories: true)
        try """
        // ==UserScript==
        // @name Demo Script
        // @match https://example.com/*
        // ==/UserScript==
        console.log('demo');
        """.write(to: extScripts.appendingPathComponent("demo.user.js"), atomically: true, encoding: .utf8)
        try #"{"disabled":["demo.user.js"]}"#.write(
            to: extDocs.appendingPathComponent("manifest.json"),
            atomically: true,
            encoding: .utf8
        )

        let host = UserscriptsNativeHost(workspaceRoot: wsRoot, homeDirectory: fakeHome)
        let status = host.directoryStatus()
        XCTAssertEqual(status.directoryURL.standardizedFileURL, extScripts.standardizedFileURL)
        XCTAssertEqual(status.scriptCount, 1)
        XCTAssertFalse(status.isDirectoryAccessDenied)
        let nativeState = host.nativeSafariState()
        XCTAssertEqual(nativeState.status, .synced)
        XCTAssertEqual(nativeState.disabledFilenames, ["demo.user.js"])

        // 1. 首次未配置自定义目录时，若原版容器脚本目录被系统隐私保护拒读，needsDirectoryAuthorization 必须为 true 且指向真实 scripts 目录
        if geteuid() != 0 {
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: extScripts.path)
            let unconfiguredDenied = host.directoryStatus()
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: extScripts.path)
            XCTAssertTrue(unconfiguredDenied.detectedRestrictedNativeContainer)
            XCTAssertTrue(unconfiguredDenied.needsDirectoryAuthorization)
            XCTAssertEqual(unconfiguredDenied.suggestedNativeContainerURL?.standardizedFileURL, extScripts.standardizedFileURL)
        }

        // 2. 用户在授权弹窗直接选择 Data/Documents（上级目录）时，setSaveLocation 自动下钻到真实 scripts/ 子目录
        try host.setSaveLocation(extDocs)
        XCTAssertEqual(
            URL(fileURLWithPath: host.loadSettings().saveLocationPath ?? "").standardizedFileURL,
            extScripts.standardizedFileURL
        )

        // 3. 将已配置的自定义脚本目录改为不可读（0000），验证 directoryStatus 精确上报 isDirectoryAccessDenied 而非误报空目录
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: extScripts.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: extDocs.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: extScripts.path)
        }
        if geteuid() != 0 {
            let deniedStatus = host.directoryStatus()
            XCTAssertTrue(deniedStatus.isDirectoryAccessDenied)
            XCTAssertTrue(deniedStatus.needsDirectoryAuthorization)
            XCTAssertTrue(deniedStatus.detectedRestrictedNativeContainer)
            XCTAssertEqual(deniedStatus.scriptCount, 0)
            XCTAssertEqual(deniedStatus.suggestedNativeContainerURL?.standardizedFileURL, extScripts.standardizedFileURL)

            // 4. 父目录 Data/Documents 受限时（stat 返回 EACCES 导致 fileExists 为 false），仍上报权限拒绝而非目录不存在
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: extScripts.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: extDocs.path)
            let parentDeniedStatus = host.directoryStatus()
            XCTAssertTrue(parentDeniedStatus.isDirectoryAccessDenied)
            XCTAssertTrue(parentDeniedStatus.needsDirectoryAuthorization)
            XCTAssertThrowsError(try host.loadAllScripts()) { error in
                XCTAssertTrue(FileSystemSecurity.isPermissionDeniedError(error))
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: extDocs.path)
        }
    }

    func testUserStyleCSSPreviewAtomicInstallUpgradeAndMissingNameRejection() throws {
        let wsRoot = tempRoot.appendingPathComponent("ws-userstyle-install", isDirectory: true)
        let fakeHome = tempRoot.appendingPathComponent("fake-home-userstyle", isDirectory: true)
        let nativeScriptsDir = fakeHome.appendingPathComponent(
            "Library/Containers/com.userscripts.macos.Userscripts-Extension/Data/Documents/scripts",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: nativeScriptsDir, withIntermediateDirectories: true)
        try """
        // ==UserScript==
        // @name Existing Native Script
        // @match *://*/*
        // ==/UserScript==
        console.log('native');
        """.write(to: nativeScriptsDir.appendingPathComponent("Existing_Native.user.js"), atomically: true, encoding: .utf8)

        let host = UserscriptsNativeHost(workspaceRoot: wsRoot, homeDirectory: fakeHome)

        // 1. 合法 ==UserStyle== 预览（纯只读，scriptType == "css"，unsupportedSafariGrants 为空）
        let styleV1 = """
        /* ==UserStyle==
        @name         Clean Reader Theme
        @namespace    https://example.org/styles
        @version      1.0.0
        @description  Dark reading theme
        @match        https://example.com/*
        ==/UserStyle== */
        body { background: #111 !important; color: #eee !important; }
        """
        let previewV1 = try host.previewUserscript(content: styleV1)
        XCTAssertEqual(previewV1.scriptType, "css")
        XCTAssertEqual(previewV1.name, "Clean Reader Theme")
        XCTAssertEqual(previewV1.version, "1.0.0")
        XCTAssertTrue(previewV1.unsupportedSafariGrants.isEmpty)
        XCTAssertFalse(previewV1.willOverwriteExisting)
        XCTAssertFalse(FileManager.default.fileExists(atPath: wsRoot.appendingPathComponent("userscripts").path))

        // 2. 原子落盘至 Safarier 默认私有目录，后缀为 .user.css，权限 0600，绝不隐式劫持外部目录
        let installedV1 = try host.installUserscript(content: styleV1)
        XCTAssertEqual(installedV1.type, "css")
        XCTAssertTrue(installedV1.filename.hasSuffix(".user.css"), "样式文件必须使用 .user.css 后缀，实际：\(installedV1.filename)")
        let defaultDir = wsRoot.appendingPathComponent("userscripts", isDirectory: true).standardizedFileURL
        XCTAssertTrue(installedV1.fileURL.standardizedFileURL.path.hasPrefix(defaultDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: nativeScriptsDir.appendingPathComponent(installedV1.filename).path))
        XCTAssertNil(host.loadSettings().saveLocationPath, "安装 .user.css 不得隐式改写 saveLocationPath")
        let fileMode = (try FileManager.default.attributesOfItem(atPath: installedV1.fileURL.path)[.posixPermissions] as? Int) ?? 0
        XCTAssertEqual(fileMode & 0o777, 0o600)

        // 3. 同身份原地升级覆盖保持同一文件名
        let styleV2 = styleV1
            .replacingOccurrences(of: "1.0.0", with: "2.0.0")
            .replacingOccurrences(of: "#111", with: "#000")
        let previewV2 = try host.previewUserscript(content: styleV2)
        XCTAssertEqual(previewV2.scriptType, "css")
        XCTAssertTrue(previewV2.willOverwriteExisting)
        XCTAssertEqual(previewV2.existingFilename, installedV1.filename)
        XCTAssertEqual(previewV2.existingVersion, "1.0.0")
        XCTAssertFalse(previewV2.isDowngrade)

        let installedV2 = try host.installUserscript(content: styleV2)
        XCTAssertEqual(installedV2.filename, installedV1.filename)
        XCTAssertEqual(installedV2.version, "2.0.0")
        XCTAssertTrue(installedV2.content.contains("#000"))

        // 4. 缺少 @name 的 ==UserStyle== 必须被拒绝
        let namelessStyle = """
        /* ==UserStyle==
        @version      1.0.0
        @match        https://example.com/*
        ==/UserStyle== */
        body { color: red; }
        """
        XCTAssertThrowsError(try host.previewUserscript(content: namelessStyle))
        XCTAssertThrowsError(try host.installUserscript(content: namelessStyle))
        XCTAssertFalse(FileManager.default.fileExists(atPath: defaultDir.appendingPathComponent("candidate.user.css").path))

        // 5. 缺少元数据头的文本应报错
        XCTAssertThrowsError(try host.installUserscript(content: "body { color: blue; }"))
    }

    func testPreviewUserscriptDetectsUnsupportedSafariGrantsWithoutFalsePositives() throws {
        let wsRoot = tempRoot.appendingPathComponent("ws-safari-grants", isDirectory: true)
        let host = UserscriptsNativeHost(workspaceRoot: wsRoot)

        let script = """
        // ==UserScript==
        // @name         Tampermonkey Heavy Script
        // @version      3.1.0
        // @match        https://example.com/*
        // @grant        GM_getValue
        // @grant        GM_setValue
        // @grant        GM_xmlhttpRequest
        // @grant        GM_addStyle
        // @grant        GM_cookie
        // @grant        GM_download
        // @grant        GM_registerMenuCommand
        // @grant        GM.cookie
        // @grant        gm_cookie
        // @grant        GM_download
        // @grant        GM_notification
        // @grant        GM.unregisterMenuCommand
        // ==/UserScript==
        console.log('demo');
        """

        let preview = try host.previewUserscript(content: script)
        XCTAssertEqual(preview.scriptType, "js")
        XCTAssertEqual(
            preview.unsupportedSafariGrants,
            [
                "GM_cookie",
                "GM_download",
                "GM_registerMenuCommand",
                "GM.cookie",
                "GM_notification",
                "GM.unregisterMenuCommand",
            ],
            "必须精确提取并按大小写不敏感去重保留首次原始声明，且不误报 GM_getValue / GM_xmlhttpRequest / GM_addStyle"
        )
        XCTAssertFalse(preview.unsupportedSafariGrants.contains("GM_getValue"))
        XCTAssertFalse(preview.unsupportedSafariGrants.contains("GM_xmlhttpRequest"))
        XCTAssertFalse(preview.unsupportedSafariGrants.contains("GM_addStyle"))

        // 仅使用标准 Safari 支持接口时 unsupportedSafariGrants 应为空
        let standardScript = """
        // ==UserScript==
        // @name         Standard Safari Script
        // @version      1.0.0
        // @match        https://example.com/*
        // @grant        GM_getValue
        // @grant        GM_xmlhttpRequest
        // @grant        GM_addStyle
        // ==/UserScript==
        console.log('ok');
        """
        let standardPreview = try host.previewUserscript(content: standardScript)
        XCTAssertEqual(standardPreview.scriptType, "js")
        XCTAssertTrue(standardPreview.unsupportedSafariGrants.isEmpty)
    }

    // MARK: - 安全补丁专项回归：SRI 校验和、Tampermonkey 版本比较、体积上限与依赖并发限流

    func testRequireAndResourceSRIVerificationAndTamperedCacheInvalidation() async throws {
        final class FetchBox: @unchecked Sendable {
            private let lock = NSLock()
            var fetchCount = 0
            var body = "window.__verifiedLib = true;"
            func fetch() -> String {
                lock.lock()
                defer { lock.unlock() }
                fetchCount += 1
                return body
            }
            func count() -> Int {
                lock.lock()
                defer { lock.unlock() }
                return fetchCount
            }
        }

        let box = FetchBox()
        let wsRoot = tempRoot.appendingPathComponent("ws-sri", isDirectory: true)
        let host = UserscriptsNativeHost(
            workspaceRoot: wsRoot,
            remoteFetcher: { url in
                switch url.lastPathComponent {
                case "good.js":
                    return box.fetch()
                case "bad.js":
                    return "window.__tampered = true;"
                case "res.txt":
                    return "hello"
                default:
                    throw URLError(.fileDoesNotExist)
                }
            }
        )

        let dir = try host.currentScriptsDirectory()
        // "hello" 的标准 SHA-256 与 MD5
        let helloSHA256 = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        box.body = "hello"

        // 本地 @require 也支持 #sha256 核验
        try Data("hello".utf8).write(to: dir.appendingPathComponent("local-ok.js"))
        try Data("tampered".utf8).write(to: dir.appendingPathComponent("local-bad.js"))

        let script = """
        // ==UserScript==
        // @name SRI Script
        // @match https://example.com/*
        // @require https://cdn.example.invalid/good.js#sha256=\(helloSHA256)
        // @require https://cdn.example.invalid/bad.js#sha256=\(helloSHA256)
        // @require local-ok.js#sha256=\(helloSHA256)
        // @require local-bad.js#sha256=\(helloSHA256)
        // @resource goodRes https://cdn.example.invalid/res.txt#sha256=\(helloSHA256)
        // @resource badRes https://cdn.example.invalid/bad.js#sha256=\(helloSHA256)
        // ==/UserScript==
        /*MAIN*/
        """
        try Data(script.utf8).write(to: dir.appendingPathComponent("SRI Script.user.js"))

        let req1 = try await sendDict(host, ["name": "REQ_USERSCRIPTS", "url": "https://example.com/a", "isTop": true])
        let js1 = try XCTUnwrap((req1["files"] as? [String: Any])?["js"] as? [[String: Any]])
        XCTAssertEqual(js1.count, 1)
        let code1 = try XCTUnwrap(js1[0]["code"] as? String)
        XCTAssertTrue(code1.hasPrefix("hello\nhello\n// ==UserScript=="), "仅通过 SRI 校验的远程与本地 @require 可拼接")
        XCTAssertTrue(code1.contains("/*MAIN*/"))
        XCTAssertFalse(code1.contains("__tampered"), "SRI 校验失败的远程 @require 绝不可拼接")
        XCTAssertFalse(code1.contains("tampered"), "SRI 校验失败的本地 @require 绝不可拼接")
        let resources1 = try XCTUnwrap((js1[0]["scriptObject"] as? [String: Any])?["resources"] as? [String: String])
        XCTAssertEqual(resources1["goodRes"], "hello")
        XCTAssertNil(resources1["badRes"], "SRI 校验失败的 @resource 绝不可注入")
        XCTAssertEqual(box.count(), 1)

        // 篡改磁盘缓存文件后再次请求：读取缓存时应因 SRI 校验失败自动失效并重新拉取
        let cacheFiles = try FileManager.default.contentsOfDirectory(at: host.store.requireCacheDirectory, includingPropertiesForKeys: nil)
        XCTAssertFalse(cacheFiles.isEmpty)
        for cacheFile in cacheFiles where cacheFile.pathExtension == "cache" {
            try Data("corrupted-on-disk".utf8).write(to: cacheFile)
        }
        let req2 = try await sendDict(host, ["name": "REQ_USERSCRIPTS", "url": "https://example.com/b", "isTop": true])
        let js2 = try XCTUnwrap((req2["files"] as? [String: Any])?["js"] as? [[String: Any]])
        let code2 = try XCTUnwrap(js2[0]["code"] as? String)
        XCTAssertFalse(code2.contains("corrupted-on-disk"), "磁盘缓存被篡改后绝不可原样返回")
        XCTAssertEqual(box.count(), 2, "篡改缓存失效后应重新从远端拉取并校验")
    }

    func testTampermonkeyVersionSemanticsPreventDowngradeAndDetectPreReleaseUpgrades() async throws {
        final class RemoteBox: @unchecked Sendable {
            var version = "1.1"
        }
        let remoteBox = RemoteBox()
        let host = UserscriptsNativeHost(
            workspaceRoot: tempRoot.appendingPathComponent("ws-tm-ver", isDirectory: true),
            remoteFetcher: { _ in
                """
                // ==UserScript==
                // @name TM Version
                // @version \(remoteBox.version)
                // @match https://example.com/*
                // @downloadURL https://example.invalid/tm.user.js
                // ==/UserScript==
                console.log("\(remoteBox.version)");
                """
            }
        )

        let scriptPre = """
        // ==UserScript==
        // @name TM Version
        // @version 1.1a
        // @match https://example.com/*
        // @downloadURL https://example.invalid/tm.user.js
        // ==/UserScript==
        console.log("1.1a");
        """
        _ = try await sendDict(host, ["name": "POPUP_INSTALL_SCRIPT", "content": scriptPre])

        // 1.1 > 1.1a（Tampermonkey 规则：无文本后缀版本高于带文本后缀版本）
        let check1 = try await sendDict(host, ["name": "POPUP_CHECK_UPDATES"])
        let updates1 = try XCTUnwrap(check1["updates"] as? [[String: Any]])
        XCTAssertEqual(updates1.count, 1)
        XCTAssertEqual(updates1[0]["version"] as? String, "1.1")

        // 升级到 1.10 > 1.9
        remoteBox.version = "1.10"
        let upResp = try await sendDict(host, ["name": "POPUP_UPDATE_SINGLE", "filename": "TM Version.user.js", "url": "https://example.com/", "frameUrls": []])
        XCTAssertNil(upResp["error"])
        XCTAssertEqual(try host.loadAllScripts().first?.version, "1.10")

        // 1.10.0-alpha < 1.10，必须拒绝降级
        remoteBox.version = "1.10.0-alpha"
        let downResp = try await sendDict(host, ["name": "POPUP_UPDATE_SINGLE", "filename": "TM Version.user.js", "url": "https://example.com/", "frameUrls": []])
        XCTAssertNotNil(downResp["error"], "1.10.0-alpha 低于 1.10，必须拒绝降级")
        XCTAssertEqual(try host.loadAllScripts().first?.version, "1.10")
    }

    func testSizeLimitsAndDependencyDownloadConcurrencyCap() async throws {
        final class ConcurrencyProbe: @unchecked Sendable {
            private let lock = NSLock()
            private var current = 0
            private(set) var peak = 0

            func enter() {
                lock.lock()
                current += 1
                if current > peak { peak = current }
                lock.unlock()
            }

            func leave() {
                lock.lock()
                current -= 1
                lock.unlock()
            }
        }

        let probe = ConcurrencyProbe()
        let host = UserscriptsNativeHost(
            workspaceRoot: tempRoot.appendingPathComponent("ws-limits", isDirectory: true),
            remoteFetcher: { url in
                if url.lastPathComponent == "oversized-dep.js" {
                    return String(repeating: "x", count: 512)
                }
                if url.lastPathComponent == "oversized-update.user.js" {
                    return "// ==UserScript==\n// @name Small\n// @version 2.0\n// @match https://example.com/*\n// ==/UserScript==\n" + String(repeating: "u", count: 1024)
                }
                probe.enter()
                defer { probe.leave() }
                try await Task.sleep(nanoseconds: 40_000_000)
                return "/*\(url.lastPathComponent)*/"
            },
            maxConcurrentDependencyDownloads: 2,
            maxScriptBytes: 512,
            maxDependencyBytes: 128
        )

        // 1. 单脚本写盘体积上限：超过 maxScriptBytes 必须被 PAGE_SAVE / POPUP_INSTALL_SCRIPT / POPUP_INSTALL_CHECK 拒绝
        let hugeScript = """
        // ==UserScript==
        // @name TooBig
        // @version 1.0
        // @match https://example.com/*
        // ==/UserScript==
        """ + "\n" + String(repeating: "a", count: 600)

        let checkBig = try await sendDict(host, ["name": "POPUP_INSTALL_CHECK", "content": hugeScript])
        XCTAssertNotNil(checkBig["error"])
        let installBig = try await sendDict(host, ["name": "POPUP_INSTALL_SCRIPT", "content": hugeScript])
        XCTAssertNotNil(installBig["error"])
        let saveBig = try await sendDict(host, [
            "name": "PAGE_SAVE",
            "item": ["name": "TooBig", "filename": "TooBig.user.js", "type": "js", "temp": true],
            "content": hugeScript,
        ])
        XCTAssertNotNil(saveBig["error"])
        XCTAssertTrue((try host.loadAllScripts()).isEmpty)

        // 远端更新响应超过 maxScriptBytes 时 PAGE_UPDATE / POPUP_UPDATE_SINGLE 必须拒绝
        let smallUpdatable = """
        // ==UserScript==
        // @name Small
        // @version 1.0
        // @match https://example.com/*
        // @downloadURL https://example.invalid/oversized-update.user.js
        // ==/UserScript==
        console.log(1);
        """
        let installSmall = try await sendDict(host, ["name": "POPUP_INSTALL_SCRIPT", "content": smallUpdatable])
        XCTAssertEqual(installSmall["success"] as? Bool, true)
        let pageUpdateBig = try await sendDict(host, ["name": "PAGE_UPDATE", "content": smallUpdatable])
        XCTAssertNotNil(pageUpdateBig["error"])
        let singleUpdateBig = try await sendDict(host, ["name": "POPUP_UPDATE_SINGLE", "filename": "Small.user.js", "url": "https://example.com/", "frameUrls": []])
        XCTAssertNotNil(singleUpdateBig["error"])

        // 2. 依赖下载并发上限（maxConcurrentDependencyDownloads == 2）+ 超限依赖（远程/本地）拒绝
        let dir = try host.currentScriptsDirectory()
        try Data(String(repeating: "L", count: 256).utf8).write(to: dir.appendingPathComponent("local-huge.js"))
        let depScript = """
        // ==UserScript==
        // @name Conc
        // @match https://conc.example/*
        // @require https://cdn.example.invalid/d1.js
        // @require https://cdn.example.invalid/d2.js
        // @require https://cdn.example.invalid/d3.js
        // @require https://cdn.example.invalid/d4.js
        // @require https://cdn.example.invalid/d5.js
        // @require https://cdn.example.invalid/oversized-dep.js
        // @require local-huge.js
        // ==/UserScript==
        /*END*/
        """
        try Data(depScript.utf8).write(to: dir.appendingPathComponent("Conc.user.js"))

        let req = try await sendDict(host, ["name": "REQ_USERSCRIPTS", "url": "https://conc.example/page", "isTop": true])
        let jsList = try XCTUnwrap((req["files"] as? [String: Any])?["js"] as? [[String: Any]])
        XCTAssertEqual(jsList.count, 1)
        let code = try XCTUnwrap(jsList[0]["code"] as? String)
        XCTAssertLessThanOrEqual(probe.peak, 2, "远程依赖并发下载数不得超过 maxConcurrentDependencyDownloads 上限")
        XCTAssertGreaterThanOrEqual(probe.peak, 1)
        XCTAssertTrue(code.hasPrefix("/*d1.js*/\n/*d2.js*/\n/*d3.js*/\n/*d4.js*/\n/*d5.js*/\n// ==UserScript=="), "限流并发下载后仍须按声明顺序拼接")
        XCTAssertTrue(code.contains("/*END*/"))
        XCTAssertFalse(code.contains(String(repeating: "x", count: 200)), "超过体积上限的远程 @require 不得拼接")
        XCTAssertFalse(code.contains(String(repeating: "L", count: 200)), "超过体积上限的本地 @require 不得拼接")
    }

    // MARK: - 传输层 maxBytes 透传、目录限额、入口前置拦截、本地依赖有界读取与锁外匹配

    func testBoundedRemoteFetcherReceivesExactMaxBytesAndEarlyBodyRejectionAndDirectoryQuotas() async throws {
        final class FetchAudit: @unchecked Sendable {
            private let lock = NSLock()
            var recorded: [(url: String, maxBytes: Int)] = []
            func append(_ url: URL, maxBytes: Int) {
                lock.lock()
                recorded.append((url.absoluteString, maxBytes))
                lock.unlock()
            }
            func snapshot() -> [(url: String, maxBytes: Int)] {
                lock.lock()
                defer { lock.unlock() }
                return recorded
            }
        }

        struct SimulatedTransportLimitError: Error {}
        let audit = FetchAudit()
        let host = UserscriptsNativeHost(
            workspaceRoot: tempRoot.appendingPathComponent("ws-bounded-quota", isDirectory: true),
            maxScriptBytes: 300,
            maxDependencyBytes: 96,
            maxScriptCount: 2,
            maxTotalScriptsBytes: 420,
            boundedRemoteFetcher: { url, maxBytes in
                audit.append(url, maxBytes: maxBytes)
                if url.lastPathComponent == "too-large-dep.js" {
                    // 模拟传输层在读取超限时立即截断抛错
                    throw SimulatedTransportLimitError()
                }
                if url.lastPathComponent == "small-dep.js" {
                    return "/*SMALL_DEP*/"
                }
                if url.lastPathComponent == "update.user.js" {
                    return """
                    // ==UserScript==
                    // @name Alpha
                    // @version 2.0
                    // @match https://example.com/*
                    // @downloadURL https://cdn.example.invalid/update.user.js
                    // ==/UserScript==
                    console.log("v2");
                    """
                }
                throw URLError(.fileDoesNotExist)
            }
        )

        // 1. PAGE_SAVE / POPUP_INSTALL_SCRIPT / PAGE_UPDATE 入口最前置拦截超限正文（不触发远端拉取）
        let oversizedContent = """
        // ==UserScript==
        // @name TooLarge
        // @version 1.0
        // @match https://example.com/*
        // @downloadURL https://cdn.example.invalid/update.user.js
        // ==/UserScript==
        """ + "\n" + String(repeating: "x", count: 350)

        let saveOver = try await sendDict(host, [
            "name": "PAGE_SAVE",
            "item": ["name": "TooLarge", "filename": "TooLarge.user.js", "type": "js", "temp": true],
            "content": oversizedContent,
        ])
        XCTAssertNotNil(saveOver["error"], "PAGE_SAVE 入口必须最前置拦截超限正文")

        let installOver = try await sendDict(host, ["name": "POPUP_INSTALL_SCRIPT", "content": oversizedContent])
        XCTAssertNotNil(installOver["error"], "POPUP_INSTALL_SCRIPT 入口必须最前置拦截超限正文")

        let pageUpdateOver = try await sendDict(host, ["name": "PAGE_UPDATE", "content": oversizedContent])
        XCTAssertNotNil(pageUpdateOver["error"], "PAGE_UPDATE 入口必须最前置拦截超限正文")
        XCTAssertTrue(audit.snapshot().isEmpty, "入口前置拦截时绝不应发起远程拉取")

        // 2. 安装第 1 个脚本并验证远程依赖与远程更新分别透传 maxDependencyBytes(96) 与 maxScriptBytes(300)
        let scriptA = """
        // ==UserScript==
        // @name Alpha
        // @version 1.0
        // @match https://example.com/*
        // @require https://cdn.example.invalid/small-dep.js
        // @require https://cdn.example.invalid/too-large-dep.js
        // @downloadURL https://cdn.example.invalid/update.user.js
        // ==/UserScript==
        /*A*/
        """
        let installA = try await sendDict(host, ["name": "POPUP_INSTALL_SCRIPT", "content": scriptA])
        XCTAssertEqual(installA["success"] as? Bool, true)

        let req = try await sendDict(host, ["name": "REQ_USERSCRIPTS", "url": "https://example.com/p", "isTop": true])
        let jsList = try XCTUnwrap((req["files"] as? [String: Any])?["js"] as? [[String: Any]])
        XCTAssertEqual(jsList.count, 1)
        let code = try XCTUnwrap(jsList[0]["code"] as? String)
        XCTAssertTrue(code.contains("/*SMALL_DEP*/"))

        let checkUpdates = try await sendDict(host, ["name": "POPUP_CHECK_UPDATES"])
        XCTAssertEqual((checkUpdates["updates"] as? [[String: Any]])?.count, 1)

        let calls = audit.snapshot()
        XCTAssertEqual(calls.first(where: { $0.url.hasSuffix("/small-dep.js") })?.maxBytes, 96, "远程依赖必须透传 maxDependencyBytes")
        XCTAssertEqual(calls.first(where: { $0.url.hasSuffix("/too-large-dep.js") })?.maxBytes, 96)
        XCTAssertEqual(calls.first(where: { $0.url.hasSuffix("/update.user.js") })?.maxBytes, 300, "远端脚本更新必须透传 maxScriptBytes")

        // 3. 目录脚本总数上限（maxScriptCount == 2）与目录总大小上限（maxTotalScriptsBytes == 420）
        let scriptB = """
        // ==UserScript==
        // @name Beta
        // @match https://example.com/*
        // ==/UserScript==
        /*B*/
        """
        let installB = try await sendDict(host, ["name": "POPUP_INSTALL_SCRIPT", "content": scriptB])
        XCTAssertEqual(installB["success"] as? Bool, true)

        // 第 3 个脚本突破 maxScriptCount == 2，必须拒绝
        let scriptC = """
        // ==UserScript==
        // @name Gamma
        // @match https://example.com/*
        // ==/UserScript==
        /*C*/
        """
        let installC = try await sendDict(host, ["name": "POPUP_INSTALL_SCRIPT", "content": scriptC])
        XCTAssertNotNil(installC["error"], "新增脚本突破 maxScriptCount 时必须拒绝")
        XCTAssertEqual(try host.loadAllScripts().count, 2)

        // 覆盖既有脚本 Beta 若体积膨胀突破 maxTotalScriptsBytes(420) 也必须拒绝，且保留旧内容
        let expandedB = """
        // ==UserScript==
        // @name Beta
        // @match https://example.com/*
        // ==/UserScript==
        """ + "\n" + String(repeating: "b", count: 160)
        XCTAssertLessThanOrEqual(expandedB.utf8.count, 300)
        let saveExpandedB = try await sendDict(host, [
            "name": "PAGE_SAVE",
            "item": ["name": "Beta", "filename": "Beta.user.js", "type": "js", "temp": false],
            "content": expandedB,
        ])
        XCTAssertNotNil(saveExpandedB["error"], "覆盖脚本导致目录总字节数超过 maxTotalScriptsBytes 时必须拒绝")
        let intactB = try XCTUnwrap((try host.loadAllScripts()).first(where: { $0.filename == "Beta.user.js" }))
        XCTAssertTrue(intactB.content.contains("/*B*/"))
    }

    func testLocalRequireAndResourceRejectsSymlinkEscapeOversizedSymlinkAndNonRegularFiles() async throws {
        let wsRoot = tempRoot.appendingPathComponent("ws-local-dep-sec", isDirectory: true)
        let outsideSecret = tempRoot.appendingPathComponent("outside-secret.js")
        try Data("window.__outsideSecret = true;".utf8).write(to: outsideSecret)

        let host = UserscriptsNativeHost(
            workspaceRoot: wsRoot,
            maxDependencyBytes: 64
        )
        let dir = try host.currentScriptsDirectory()

        // 1. 目录内合法文件 + 指向目录内合法文件的符号链接
        let insideOK = dir.appendingPathComponent("inside-ok.js")
        try Data("/*INSIDE_OK*/".utf8).write(to: insideOK)
        let symlinkInsideOK = dir.appendingPathComponent("link-ok.js")
        try FileManager.default.createSymbolicLink(at: symlinkInsideOK, withDestinationURL: insideOK)

        // 2. 指向目录内超限文件的符号链接（必须解析后校验真实文件大小并拒绝）
        let insideBig = dir.appendingPathComponent("inside-big.js")
        try Data(String(repeating: "B", count: 200).utf8).write(to: insideBig)
        let symlinkInsideBig = dir.appendingPathComponent("link-big.js")
        try FileManager.default.createSymbolicLink(at: symlinkInsideBig, withDestinationURL: insideBig)

        // 3. 指向目录外文件的符号链接逃逸（必须拒绝）
        let symlinkEscape = dir.appendingPathComponent("link-escape.js")
        try FileManager.default.createSymbolicLink(at: symlinkEscape, withDestinationURL: outsideSecret)

        // 4. 非普通文件：子目录与 FIFO 命名管道（强校验 isRegularFile，绝不能阻塞挂死）
        let subDir = dir.appendingPathComponent("subdir-as-dep.js")
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        let fifoPath = dir.appendingPathComponent("pipe-dep.js").path
        XCTAssertEqual(Darwin.mkfifo(fifoPath, 0o600), 0)

        let script = """
        // ==UserScript==
        // @name LocalDepSec
        // @match https://example.com/*
        // @require link-ok.js
        // @require link-big.js
        // @require link-escape.js
        // @require subdir-as-dep.js
        // @require pipe-dep.js
        // @require javascript:alert(1)
        // @resource escapeRes link-escape.js
        // @resource bigRes link-big.js
        // ==/UserScript==
        /*MAIN*/
        """
        try Data(script.utf8).write(to: dir.appendingPathComponent("LocalDepSec.user.js"))

        let started = Date()
        let req = try await sendDict(host, ["name": "REQ_USERSCRIPTS", "url": "https://example.com/page", "isTop": true])
        XCTAssertLessThan(Date().timeIntervalSince(started), 3.0, "遇到 FIFO 命名管道本地依赖时绝不可阻塞挂死")

        let jsList = try XCTUnwrap((req["files"] as? [String: Any])?["js"] as? [[String: Any]])
        XCTAssertEqual(jsList.count, 1)
        let code = try XCTUnwrap(jsList[0]["code"] as? String)
        XCTAssertTrue(code.contains("/*INSIDE_OK*/"), "指向目录内合法小文件的符号链接应正常读取")
        XCTAssertFalse(code.contains(String(repeating: "B", count: 64)), "指向目录内超限文件的符号链接必须被拒绝")
        XCTAssertFalse(code.contains("__outsideSecret"), "指向目录外的符号链接绝不可被本地 @require 读取")

        let resources = try XCTUnwrap((jsList[0]["scriptObject"] as? [String: Any])?["resources"] as? [String: String])
        XCTAssertFalse(resources["escapeRes"]?.contains("__outsideSecret") == true, "目录外符号链接绝不可通过 @resource 泄露")
        XCTAssertNil(resources["bigRes"], "超限本地 @resource 必须被拒绝")

        // javascript: 伪协议作为 @downloadURL 必须被 PAGE_UPDATE 拒绝
        let jsSchemeUpdate = """
        // ==UserScript==
        // @name JSScheme
        // @version 1.0
        // @match https://example.com/*
        // @downloadURL javascript:alert(1)
        // ==/UserScript==
        console.log(1);
        """
        let jsSchemeResp = try await sendDict(host, ["name": "PAGE_UPDATE", "content": jsSchemeUpdate])
        XCTAssertNotNil(jsSchemeResp["error"], "PAGE_UPDATE 必须拒绝 javascript: 伪协议")
    }

    func testPopupMatchesAndBadgeCountRunOutsideStoreLock() async throws {
        let wsRoot = tempRoot.appendingPathComponent("ws-popup-unlocked", isDirectory: true)
        let host = UserscriptsNativeHost(workspaceRoot: wsRoot)
        let dir = try host.currentScriptsDirectory()

        // 构造一个带慢回溯正则的脚本，使匹配阶段消耗约 100ms，用于实证锁已提前释放
        let slowScript = """
        // ==UserScript==
        // @name SlowMatcher
        // @include /^https:\\/\\/slow\\.example\\/(a+)+$/
        // ==/UserScript==
        console.log("slow");
        """
        let fastScript = """
        // ==UserScript==
        // @name FastMatcher
        // @match https://slow.example/*
        // ==/UserScript==
        console.log("fast");
        """
        try Data(slowScript.utf8).write(to: dir.appendingPathComponent("SlowMatcher.user.js"))
        try Data(fastScript.utf8).write(to: dir.appendingPathComponent("FastMatcher.user.js"))

        // 预热脚本缓存，确保 POPUP_MATCHES / POPUP_BADGE_COUNT 在锁内快照极快完成
        _ = try host.loadAllScripts()

        let hostileURL = "https://slow.example/" + String(repeating: "a", count: 8_000) + "!"

        // 并发在 POPUP_MATCHES 与 POPUP_BADGE_COUNT 执行期间尝试获取 store.withLock，验证锁不被匹配耗时长时间阻塞
        let lockWaitSamples: [TimeInterval] = try await withThrowingTaskGroup(of: [TimeInterval].self) { group in
            group.addTask {
                let matchesResp = await host.handleMessage([
                    "name": "POPUP_MATCHES",
                    "url": hostileURL,
                    "frameUrls": [],
                ]) as? [String: Any]
                let matches = matchesResp?["matches"] as? [[String: Any]] ?? []
                XCTAssertEqual(matches.count, 1)
                XCTAssertEqual(matches.first?["filename"] as? String, "FastMatcher.user.js")

                let badgeResp = await host.handleMessage([
                    "name": "POPUP_BADGE_COUNT",
                    "url": hostileURL,
                    "frameUrls": [],
                ]) as? [String: Any]
                XCTAssertEqual(badgeResp?["count"] as? Int, 1)
                return []
            }
            group.addTask {
                var durations: [TimeInterval] = []
                for _ in 0..<6 {
                    try await Task.sleep(nanoseconds: 25_000_000)
                    let t0 = Date()
                    _ = try host.store.withLock { () -> Int in 1 }
                    durations.append(Date().timeIntervalSince(t0))
                }
                return durations
            }
            var collected: [TimeInterval] = []
            for try await part in group {
                collected.append(contentsOf: part)
            }
            return collected
        }

        let maxLockWait = lockWaitSamples.max() ?? 0
        XCTAssertLessThan(maxLockWait, 0.08, "POPUP_MATCHES / POPUP_BADGE_COUNT 必须在锁外执行匹配，不应持锁阻塞 store.withLock（实测最大等待：\(maxLockWait)s）")
    }
}
