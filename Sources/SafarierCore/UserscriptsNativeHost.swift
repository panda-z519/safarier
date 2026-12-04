import Foundation

/// 串行化异步更新任务（`POPUP_UPDATE_SINGLE` / `POPUP_UPDATE_ALL`），防止并发更新竞态且不在 `await` 期间持锁。
private actor UserscriptsAsyncGate {
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func acquire() async { if !locked { locked = true; return }; await withCheckedContinuation { waiters.append($0) } }
    func release() { if let next = waiters.first { waiters.removeFirst(); next.resume() } else { locked = false } }
}

/// Userscripts 原生消息宿主引擎：通过苹果公开 `WKWebExtensionControllerDelegate` 原生消息通道，
/// 为 Userscripts 扩展提供完整的脚本目录管理、匹配注入、编辑保存、安装与更新能力。
public final class UserscriptsNativeHost: @unchecked Sendable {
    public typealias RemoteTextFetcher = @Sendable (URL) async throws -> String
    public typealias OpenDirectoryHandler = @Sendable (URL) -> Bool
    public typealias ChooseDirectoryHandler = @Sendable (URL) async -> URL?

    /// 跨进程同步通知名：管理器或浏览器更换 Userscripts 脚本目录后通知所有进程即时刷新。
    public static let saveLocationChangedNotification = Notification.Name("com.safarier.userscripts.saveLocationChanged")

    public static func notificationScope(for workspaceRoot: URL) -> String {
        workspaceRoot.standardizedFileURL.resolvingSymlinksInPath().path
    }

    public static func postSaveLocationChanged(for workspaceRoot: URL) {
        DistributedNotificationCenter.default().postNotificationName(
            saveLocationChangedNotification, object: notificationScope(for: workspaceRoot), userInfo: nil, deliverImmediately: true
        )
    }

    private static let handlerVersion = "4.8.6"
    private static let handlerBuild = "136"

    internal let store: UserscriptsStore
    private let updateGate = UserscriptsAsyncGate()
    private let remoteFetcher: RemoteTextFetcher?
    private let openDirectoryHandler: OpenDirectoryHandler?
    private let chooseDirectoryHandler: ChooseDirectoryHandler?

    /// 已知的 Userscripts 原生消息名称集合，用于精确识别并路由 Userscripts 原生通信。
    public static let knownMessageNames: Set<String> = [
        "REQ_PLATFORM", "NATIVE_CHECKS", "PAGE_INIT_DATA", "PAGE_LEGACY_IMPORT", "PAGE_ALL_FILES",
        "REQ_USERSCRIPTS", "POPUP_MATCHES", "POPUP_BADGE_COUNT", "REQ_CONTEXT_MENU_SCRIPTS", "REQ_REQUESTS",
        "TOGGLE_EXTENSION", "TOGGLE_ITEM", "PAGE_UPDATE_BLACKLIST", "PAGE_SAVE", "PAGE_TRASH",
        "POPUP_INSTALL_CHECK", "POPUP_INSTALL_SCRIPT", "POPUP_CHECK_UPDATES", "POPUP_UPDATE_SINGLE",
        "POPUP_UPDATE_ALL", "PAGE_UPDATE", "CANCEL_REQUESTS", "OPEN_SAVE_LOCATION", "CHANGE_SAVE_LOCATION", "OPEN_APP",
    ]

    public init(
        workspaceRoot: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default,
        remoteFetcher: RemoteTextFetcher? = nil,
        openDirectoryHandler: OpenDirectoryHandler? = nil,
        chooseDirectoryHandler: ChooseDirectoryHandler? = nil
    ) {
        self.store = UserscriptsStore(workspaceRoot: workspaceRoot, homeDirectory: homeDirectory, fileManager: fileManager)
        self.remoteFetcher = remoteFetcher
        self.openDirectoryHandler = openDirectoryHandler
        self.chooseDirectoryHandler = chooseDirectoryHandler
    }

    public static func isUserscriptsExtensionName(_ name: String) -> Bool { name.lowercased().contains("userscript") }

    public static func isUserscriptsMessage(_ message: Any?) -> Bool {
        guard let dict = message as? [String: Any], let name = dict["name"] as? String else { return false }
        return knownMessageNames.contains(name)
    }

    public func loadSettings() -> UserscriptsHostSettings { store.loadSettingsBestEffort() }
    public func currentScriptsDirectory() throws -> URL { try store.currentScriptsDirectory() }
    public func directoryStatus() -> UserscriptsDirectoryStatus { store.directoryStatus() }
    public func setSaveLocation(_ directoryURL: URL) throws { try store.setSaveLocation(directoryURL) }
    public func loadAllScripts() throws -> [ParsedUserscriptFile] { try store.loadAllScripts() }

    // MARK: - 主消息分发入口

    public func handleMessage(_ message: Any?, onSaveLocationChanged: (@Sendable () -> Void)? = nil) async -> Any {
        guard let payload = message as? [String: Any], let name = payload["name"] as? String else {
            return ["error": "Invalid native message payload"]
        }
        switch name {
        case "REQ_PLATFORM": return ["platform": "macos"]
        case "NATIVE_CHECKS":
            do { _ = try store.currentScriptsDirectory(); return [String: Any]() }
            catch { return ["error": "Unable to access userscripts directory: \(error.localizedDescription)"] }
        case "PAGE_LEGACY_IMPORT", "OPEN_APP": return [String: Any]()
        case "CANCEL_REQUESTS": return ["success": true]
        case "REQ_REQUESTS": return [Any]()
        case "PAGE_INIT_DATA": return handlePageInitData()
        case "PAGE_ALL_FILES": return handlePageAllFiles()
        case "REQ_USERSCRIPTS":
            return await handleReqUserscripts(urlString: payload["url"] as? String ?? "", isTop: payload["isTop"] as? Bool ?? true)
        case "POPUP_MATCHES":
            return handlePopupMatches(urlString: payload["url"] as? String ?? "", frameUrls: payload["frameUrls"] as? [String] ?? [])
        case "POPUP_BADGE_COUNT":
            return handlePopupBadgeCount(urlString: payload["url"] as? String ?? "", frameUrls: payload["frameUrls"] as? [String] ?? [])
        case "REQ_CONTEXT_MENU_SCRIPTS": return await handleContextMenuScripts()
        case "TOGGLE_EXTENSION": return handleToggleExtension(payload: payload)
        case "TOGGLE_ITEM": return handleToggleItem(payload: payload)
        case "PAGE_UPDATE_BLACKLIST":
            do { try store.mutateSettings { $0.blacklist = payload["blacklist"] as? [String] ?? [] }; return ["success": true] }
            catch { return ["error": "Failed to update blacklist: \(error.localizedDescription)"] }
        case "PAGE_SAVE": return handlePageSave(payload: payload)
        case "PAGE_TRASH": return handlePageTrash(payload: payload)
        case "POPUP_INSTALL_CHECK": return handlePopupInstallCheck(content: payload["content"] as? String ?? "")
        case "POPUP_INSTALL_SCRIPT": return handlePopupInstallScript(content: payload["content"] as? String ?? "")
        case "OPEN_SAVE_LOCATION":
            do { return (openDirectoryHandler?(try store.currentScriptsDirectory()) ?? true) ? ["success": true] : ["error": "Failed to open save location"] }
            catch { return ["error": "Unable to access save location: \(error.localizedDescription)"] }
        case "CHANGE_SAVE_LOCATION": return await handleChangeSaveLocation(onSaveLocationChanged: onSaveLocationChanged)
        case "POPUP_CHECK_UPDATES": return await handleCheckUpdates()
        case "POPUP_UPDATE_SINGLE":
            return await handleUpdateSingle(
                filename: payload["filename"] as? String ?? "",
                urlString: payload["url"] as? String ?? "",
                frameUrls: payload["frameUrls"] as? [String] ?? []
            )
        case "POPUP_UPDATE_ALL": return await handleUpdateAll()
        case "PAGE_UPDATE": return await handlePageUpdate(content: payload["content"] as? String ?? "")
        default: return ["error": "Unsupported Userscripts message: \(name)"]
        }
    }

    // MARK: - 查询与注入消息处理

    private func handlePageInitData() -> [String: Any] {
        do {
            let (dir, settings) = try store.withLock { (try store.currentScriptsDirectoryUnlocked(), try store.loadSettingsStrictUnlocked()) }
            let lang = (Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true) ? "zh_hans" : "en"
            return [
                "active": settings.isActive, "blacklist": settings.blacklist, "build": Self.handlerBuild,
                "languageCode": lang, "platform": "macos", "saveLocation": dir.path, "version": Self.handlerVersion,
            ]
        } catch { return ["error": "Unable to initialize userscripts directory: \(error.localizedDescription)"] }
    }

    private func handlePageAllFiles() -> Any {
        do {
            let (settings, scripts) = try store.withLock { (try store.loadSettingsStrictUnlocked(), try store.loadAllScriptsUnlocked()) }
            let disabled = Set(settings.disabledFilenames)
            return UserscriptParser.encodeJSON(scripts.map { UserscriptEditorItemPayload($0, disabled: disabled.contains($0.filename), includeContent: true) })
        } catch { return ["error": "Failed to read userscripts directory: \(error.localizedDescription)"] }
    }

    private func handleReqUserscripts(urlString: String, isTop: Bool) async -> [String: Any] {
        do {
            let (settings, dir, scripts) = try loadActiveSnapshot()
            guard settings.isActive else {
                return ["files": ["js": [Any](), "css": [Any](), "menu": [Any]()], "scriptHandler": "Userscripts", "scriptHandlerVersion": Self.handlerVersion]
            }
            let disabled = Set(settings.disabledFilenames)
            var jsFiles: [UserscriptInjectableJSPayload] = [], cssFiles: [UserscriptInjectableCSSPayload] = [], menuFiles: [UserscriptInjectableJSPayload] = []
            for script in scripts where !disabled.contains(script.filename) && !script.isRequestRule {
                guard UserscriptMatcher.matches(script: script, urlString: urlString, isTopFrame: isTop, blacklist: settings.blacklist) else { continue }
                if script.type == "css" {
                    cssFiles.append(.init(name: script.name, filename: script.filename, code: script.content, weight: script.weight))
                } else {
                    let wrapped = await buildInjectableJSObject(for: script, in: dir)
                    if script.runAt == "context-menu" { menuFiles.append(wrapped) } else { jsFiles.append(wrapped) }
                }
            }
            return [
                "files": ["js": UserscriptParser.encodeJSON(jsFiles), "css": UserscriptParser.encodeJSON(cssFiles), "menu": UserscriptParser.encodeJSON(menuFiles)],
                "scriptHandler": "Userscripts", "scriptHandlerVersion": Self.handlerVersion,
            ]
        } catch { return ["error": "Failed to load userscripts: \(error.localizedDescription)"] }
    }

    private func handleContextMenuScripts() async -> [String: Any] {
        do {
            let (settings, dir, scripts) = try loadActiveSnapshot()
            guard settings.isActive else { return ["files": ["menu": [Any]()]] }
            let disabled = Set(settings.disabledFilenames)
            var menuFiles: [UserscriptInjectableJSPayload] = []
            for script in scripts where script.type == "js" && script.runAt == "context-menu" && !disabled.contains(script.filename) {
                menuFiles.append(await buildInjectableJSObject(for: script, in: dir))
            }
            return ["files": ["menu": UserscriptParser.encodeJSON(menuFiles)]]
        } catch { return ["error": "Failed to load context-menu scripts: \(error.localizedDescription)"] }
    }

    private func handlePopupMatches(urlString: String, frameUrls: [String]) -> [String: Any] {
        do { return ["matches": UserscriptParser.encodeJSON(try store.withLock { try matchedPopupItemsUnlocked(urlString: urlString, frameUrls: frameUrls) })] }
        catch { return ["error": "Failed to match userscripts: \(error.localizedDescription)"] }
    }

    private func handlePopupBadgeCount(urlString: String, frameUrls: [String]) -> [String: Any] {
        do {
            let count = try store.withLock { () -> Int in
                (try store.loadSettingsStrictUnlocked()).isActive
                    ? try matchedPopupItemsUnlocked(urlString: urlString, frameUrls: frameUrls).filter { !$0.disabled }.count : 0
            }
            return ["count": count]
        } catch { return ["error": "Failed to count userscripts: \(error.localizedDescription)"] }
    }

    // MARK: - 配置与脚本编辑/安装消息处理

    private func handleToggleExtension(payload: [String: Any]) -> [String: Any] {
        let nextActive: Bool
        if let b = payload["active"] as? Bool { nextActive = b }
        else if let s = payload["active"] as? String { nextActive = s.lowercased() == "true" }
        else { return ["error": "Missing active flag"] }
        do { try store.mutateSettings { $0.isActive = nextActive }; return ["success": true] }
        catch { return ["error": "Failed to save active state: \(error.localizedDescription)"] }
    }

    private func handleToggleItem(payload: [String: Any]) -> [String: Any] {
        guard let item = payload["item"] as? [String: Any], let filename = item["filename"] as? String, !filename.isEmpty else {
            return ["error": "Missing script item filename"]
        }
        let requestedNextDisabled = (item["disabled"] as? Bool).map { !$0 }
        do {
            try store.mutateSettings { settings in
                var disabled = Set(settings.disabledFilenames)
                if requestedNextDisabled ?? !disabled.contains(filename) { disabled.insert(filename) } else { disabled.remove(filename) }
                settings.disabledFilenames = disabled.sorted()
            }
            return ["success": true]
        } catch { return ["error": "Failed to toggle script: \(error.localizedDescription)"] }
    }

    private func handlePageSave(payload: [String: Any]) -> Any {
        guard let item = payload["item"] as? [String: Any], let content = payload["content"] as? String else {
            return ["error": "Missing item or content"]
        }
        let itemType = (item["type"] as? String)?.lowercased() == "css" ? "css" : "js"
        let isTemp = item["temp"] as? Bool ?? false
        let oldFilename = item["filename"] as? String

        return store.withLock {
            do {
                let dir = try store.currentScriptsDirectoryUnlocked()
                let info = UserscriptParser.parseMetadataSummary(from: content, isCSS: itemType == "css")
                let effectiveName = info.name ?? ((item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "userscript")
                let targetFilename = resolveSaveTargetFilenameUnlocked(
                    isTemp: isTemp, oldFilename: oldFilename, effectiveName: effectiveName,
                    namespace: info.namespace, itemType: itemType, in: dir
                )
                let outcome = try store.renameAndWriteScriptUnlocked(
                    content: content, oldFilename: oldFilename, targetFilename: targetFilename, isTemp: isTemp, in: dir
                )
                if let renamedFrom = outcome.renamedFrom { store.updateDisabledFilenameUnlocked(removing: renamedFrom, adding: targetFilename) }
                let modDate = (try? store.fileManager.attributesOfItem(atPath: outcome.targetURL.path))?[.modificationDate] as? Date ?? Date()
                guard let parsed = UserscriptParser.parse(content: content, filename: targetFilename, fileURL: outcome.targetURL, lastModified: modDate) else {
                    return ["error": "Failed to parse saved script"]
                }
                let disabled = Set((try store.loadSettingsStrictUnlocked()).disabledFilenames).contains(parsed.filename)
                return UserscriptParser.encodeJSON(UserscriptEditorItemPayload(parsed, disabled: disabled, includeContent: true))
            } catch { return ["error": "Failed to save script: \(error.localizedDescription)"] }
        }
    }

    private func handlePageTrash(payload: [String: Any]) -> [String: Any] {
        guard let item = payload["item"] as? [String: Any], let filename = item["filename"] as? String, !filename.isEmpty else {
            return ["error": "Missing filename to trash"]
        }
        return store.withLock {
            do { return (try store.trashScriptUnlocked(filename: filename)).map { ["error": $0] } ?? ["success": true] }
            catch { return ["error": "Failed to trash script: \(error.localizedDescription)"] }
        }
    }

    private func handlePopupInstallCheck(content: String) -> [String: Any] {
        let isCSS = UserscriptParser.detectIsCSS(content)
        let info = UserscriptParser.parseMetadataSummary(from: content, isCSS: isCSS)
        guard !info.metadata.isEmpty, let name = info.name else { return ["error": "Invalid userscript metadata"] }
        let identity = UserscriptIdentity(type: isCSS ? "css" : "js", namespace: info.namespace, name: name)
        let installed = store.withLock { (try? store.findScriptUnlocked(identity: identity)) != nil }
        return ["installed": installed, "metadata": info.metadata, "success": installed ? "Click to re-install" : "Click to install"]
    }

    private func handlePopupInstallScript(content: String) -> [String: Any] {
        let isCSS = UserscriptParser.detectIsCSS(content)
        let scriptType = isCSS ? "css" : "js"
        let info = UserscriptParser.parseMetadataSummary(from: content, isCSS: isCSS)
        guard !info.metadata.isEmpty, let name = info.name else { return ["error": "Invalid userscript metadata: missing @name"] }
        let identity = UserscriptIdentity(type: scriptType, namespace: info.namespace, name: name)
        // 安装全流程受锁保护：按 (@namespace, @name) 精准识别已有脚本或分配防碰撞文件名后原子落盘。
        return store.withLock {
            do {
                let dir = try store.currentScriptsDirectoryUnlocked()
                let filename = try store.findScriptUnlocked(identity: identity)?.filename
                    ?? (try store.allocateFilenameUnlocked(name: name, namespace: info.namespace, type: scriptType, in: dir))
                try store.writeScriptAtomicallyUnlocked(content, to: try store.validatedChildURL(filename: filename, in: dir), in: dir)
                store.updateDisabledFilenameUnlocked(removing: filename)
                return ["success": true, "filename": filename]
            } catch { return ["error": "Failed to install userscript: \(error.localizedDescription)"] }
        }
    }

    private func handleChangeSaveLocation(onSaveLocationChanged: (@Sendable () -> Void)?) async -> [String: Any] {
        guard let chooseDirectoryHandler else { return ["error": "Directory picker unavailable"] }
        guard let chosen = await chooseDirectoryHandler((try? store.currentScriptsDirectory()) ?? store.defaultScriptsDirectory) else {
            return ["success": false]
        }
        do {
            try store.setSaveLocation(chosen)
            onSaveLocationChanged?()
            return ["success": true, "saveLocation": chosen.path]
        } catch { return ["error": "Failed to update save location: \(error.localizedDescription)"] }
    }

    // MARK: - 远程更新检查与受锁保护的更新执行

    private func handleCheckUpdates() async -> [String: Any] {
        guard let remoteFetcher else { return ["updates": [Any]()] }
        do {
            var updates: [UserscriptUpdateEntryPayload] = []
            for script in try store.loadAllScripts() where script.canUpdate {
                guard let urlStr = script.updateURL ?? script.downloadURL,
                      let url = UserscriptParser.validatedRemoteHTTPURL(urlStr),
                      let text = try? await remoteFetcher(url) else { continue }
                let remote = UserscriptParser.parseMetadataSummary(from: text, isCSS: script.type == "css")
                if !remote.version.isEmpty, ExtensionVersion.isNewer(remote.version, than: script.version) {
                    updates.append(.init(filename: script.filename, name: script.name, url: urlStr, version: remote.version))
                }
            }
            return ["updates": UserscriptParser.encodeJSON(updates)]
        } catch { return ["error": "Failed to check updates: \(error.localizedDescription)"] }
    }

    private func handleUpdateSingle(filename: String, urlString: String, frameUrls: [String]) async -> [String: Any] {
        guard let remoteFetcher else { return ["error": "Remote script updates are unavailable in isolated network mode"] }
        await updateGate.acquire()
        let response: [String: Any]
        do {
            let snapshot: (filename: String, type: String, version: String, sourceURL: URL)? = try store.withLock {
                guard let target = (try store.loadAllScriptsUnlocked()).first(where: { $0.filename == filename }),
                      let url = UserscriptParser.validatedRemoteHTTPURL(target.downloadURL ?? target.updateURL) else { return nil }
                return (target.filename, target.type, target.version, url)
            }
            if let snap = snapshot {
                let text = try await remoteFetcher(snap.sourceURL)
                let remote = UserscriptParser.parseMetadataSummary(from: text, isCSS: snap.type == "css")
                if remote.name == nil {
                    response = ["error": "Downloaded update is missing valid userscript metadata"]
                } else if !snap.version.isEmpty && (remote.version.isEmpty || ExtensionVersion.compare(remote.version, snap.version) == .orderedAscending) {
                    response = ["error": "Remote version is older than or incompatible with installed version \(snap.version)"]
                } else {
                    response = try store.withLock {
                        if let err = try commitUpdateUnlocked(filename: snap.filename, content: text, remoteVersion: remote.version, fallbackVersion: snap.version, rejectDowngrade: true) {
                            return ["error": err]
                        }
                        return ["items": UserscriptParser.encodeJSON(try matchedPopupItemsUnlocked(urlString: urlString, frameUrls: frameUrls))]
                    }
                }
            } else {
                response = ["error": "Valid HTTP(S) update URL not found for \(filename)"]
            }
        } catch { response = ["error": "Failed to update script: \(error.localizedDescription)"] }
        await updateGate.release()
        return response
    }

    private func handleUpdateAll() async -> [String: Any] {
        guard let remoteFetcher else { return ["updates": [Any]()] }
        await updateGate.acquire()
        let response: [String: Any]
        do {
            var remaining: [UserscriptUpdateEntryPayload] = []
            for script in try store.loadAllScripts() where script.canUpdate {
                guard let urlStr = script.downloadURL ?? script.updateURL, let url = UserscriptParser.validatedRemoteHTTPURL(urlStr) else { continue }
                do {
                    let text = try await remoteFetcher(url)
                    let remote = UserscriptParser.parseMetadataSummary(from: text, isCSS: script.type == "css")
                    guard remote.name != nil, !remote.version.isEmpty, ExtensionVersion.isNewer(remote.version, than: script.version) else { continue }
                    _ = try store.withLock {
                        try commitUpdateUnlocked(filename: script.filename, content: text, remoteVersion: remote.version, fallbackVersion: script.version, rejectDowngrade: false)
                    }
                } catch { remaining.append(.init(filename: script.filename, name: script.name, url: urlStr, version: nil)) }
            }
            response = ["updates": UserscriptParser.encodeJSON(remaining)]
        } catch { response = ["error": "Failed to update scripts: \(error.localizedDescription)"] }
        await updateGate.release()
        return response
    }

    /// 写入更新前的锁内二次校验：确认目标文件仍存在（不复活已删脚本）且远端版本不低于当前磁盘版本。
    private func commitUpdateUnlocked(
        filename: String, content: String, remoteVersion: String, fallbackVersion: String, rejectDowngrade: Bool
    ) throws -> String? {
        let dir = try store.currentScriptsDirectoryUnlocked()
        let targetURL = try store.validatedChildURL(filename: filename, in: dir)
        guard store.fileManager.fileExists(atPath: targetURL.path) else { return "Script no longer exists: \(filename)" }
        let localVer = currentOnDiskVersionUnlocked(at: targetURL, filename: filename, fallback: fallbackVersion)
        if !localVer.isEmpty, remoteVersion.isEmpty || ExtensionVersion.compare(remoteVersion, localVer) == .orderedAscending {
            return rejectDowngrade ? "Remote version is older than current installed version \(localVer)" : nil
        }
        if localVer.isEmpty || ExtensionVersion.isNewer(remoteVersion, than: localVer) {
            try store.writeScriptAtomicallyUnlocked(content, to: targetURL, in: dir)
        }
        return nil
    }

    private func handlePageUpdate(content: String) async -> [String: Any] {
        guard let remoteFetcher else { return ["error": "Remote script updates are unavailable in isolated network mode"] }
        let isCSS = UserscriptParser.detectIsCSS(content)
        let local = UserscriptParser.parseMetadataSummary(from: content, isCSS: isCSS)
        guard let remoteURLStr = local.remoteURL else { return ["info": "No @updateURL or @downloadURL defined"] }
        guard let remoteURL = UserscriptParser.validatedRemoteHTTPURL(remoteURLStr) else {
            return ["error": "Only http:// and https:// update URLs are allowed"]
        }
        do {
            let text = try await remoteFetcher(remoteURL)
            let remote = UserscriptParser.parseMetadataSummary(from: text, isCSS: isCSS)
            guard remote.name != nil else { return ["error": "Downloaded update is missing valid userscript metadata"] }
            if !remote.version.isEmpty, !local.version.isEmpty, !ExtensionVersion.isNewer(remote.version, than: local.version) {
                return ["info": "Script is already up to date"]
            }
            return ["content": text]
        } catch { return ["error": "Failed to fetch update: \(error.localizedDescription)"] }
    }

    // MARK: - 内部辅助方法

    private func loadActiveSnapshot() throws -> (UserscriptsHostSettings, URL, [ParsedUserscriptFile]) {
        try store.withLock {
            let s = try store.loadSettingsStrictUnlocked()
            return s.isActive ? (s, try store.currentScriptsDirectoryUnlocked(), try store.loadAllScriptsUnlocked())
                : (s, store.defaultScriptsDirectory, [])
        }
    }

    private func matchedPopupItemsUnlocked(urlString: String, frameUrls: [String]) throws -> [UserscriptEditorItemPayload] {
        let settings = try store.loadSettingsStrictUnlocked()
        let disabled = Set(settings.disabledFilenames)
        return (try store.loadAllScriptsUnlocked()).compactMap { script in
            guard !script.isRequestRule else { return nil }
            let top = UserscriptMatcher.matches(script: script, urlString: urlString, isTopFrame: true, blacklist: settings.blacklist)
            let sub = !top && frameUrls.contains { UserscriptMatcher.matches(script: script, urlString: $0, isTopFrame: false, blacklist: settings.blacklist) }
            guard top || sub else { return nil }
            return UserscriptEditorItemPayload(script, disabled: disabled.contains(script.filename), includeContent: false, subframe: sub)
        }
    }

    private func resolveSaveTargetFilenameUnlocked(
        isTemp: Bool, oldFilename: String?, effectiveName: String, namespace: String?, itemType: String, in dir: URL
    ) -> String {
        if !isTemp, let oldFilename, !oldFilename.isEmpty, UserscriptParser.isUserscriptFilename(oldFilename),
           let oldURL = try? store.validatedChildURL(filename: oldFilename, in: dir),
           let text = (try? Data(contentsOf: oldURL)).flatMap({ String(data: $0, encoding: .utf8) }),
           UserscriptParser.parse(content: text, filename: oldFilename, fileURL: oldURL)?.identityKey == UserscriptIdentity(type: itemType, namespace: namespace, name: effectiveName) {
            return oldFilename
        }
        return UserscriptParser.sanitizedFilename(name: effectiveName, type: itemType)
    }

    private func buildInjectableJSObject(for script: ParsedUserscriptFile, in dir: URL) async -> UserscriptInjectableJSPayload {
        var combinedCode = ""
        for req in script.requires { if let loaded = await loadRequireCode(req, relativeTo: dir) { combinedCode += loaded + "\n" } }
        combinedCode += script.content
        var loadedResources: [String: String] = [:]
        for (key, value) in script.resources { loadedResources[key] = await loadRequireCode(value, relativeTo: dir) ?? value }
        return UserscriptInjectableJSPayload(script: script, combinedCode: combinedCode, loadedResources: loadedResources)
    }

    private func loadRequireCode(_ spec: String, relativeTo dir: URL) async -> String? {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = UserscriptParser.validatedRemoteHTTPURL(trimmed) {
            if let cached = store.readCachedRemoteRequire(for: url) { return cached }
            guard let remoteFetcher, let fetched = try? await remoteFetcher(url) else { return nil }
            store.writeCachedRemoteRequire(fetched, for: url)
            return fetched
        }
        guard let localURL = try? store.validatedChildURL(filename: trimmed, in: dir),
              let data = try? Data(contentsOf: localURL) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func currentOnDiskVersionUnlocked(at fileURL: URL, filename: String, fallback: String) -> String {
        guard let data = try? Data(contentsOf: fileURL), let text = String(data: data, encoding: .utf8),
              let parsed = UserscriptParser.parse(content: text, filename: filename, fileURL: fileURL) else { return fallback }
        return parsed.version
    }
}
