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
}
