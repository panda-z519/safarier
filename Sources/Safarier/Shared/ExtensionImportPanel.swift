import AppKit
import UniformTypeIdentifiers
import SafarierCore

/// 全局共享的扩展导入与目录选择面板：供 ManagerGUI 与 Browser 窗口共用唯一 `UTType` 与配置。
@MainActor
enum ExtensionImportPanel {
    nonisolated static let defaultTitle = L10n.text("导入 Safari 扩展")
    nonisolated static let defaultMessage = L10n.text("选择包含 manifest.json 的 Safari 扩展目录，或 .app、.appex、.zip 扩展包")
    nonisolated static let defaultPrompt = L10n.text("导入")

    static var allowedContentTypes: [UTType] {
        var types: [UTType] = [.application, .folder, .zip]
        if let appexType = UTType(filenameExtension: "appex", conformingTo: .package) {
            types.append(appexType)
        }
        return types
    }

    static func makePanel(
        title: String = defaultTitle,
        message: String = defaultMessage,
        prompt: String = defaultPrompt
    ) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.title = title
        panel.message = message
        panel.prompt = prompt
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        panel.allowedContentTypes = allowedContentTypes
        return panel
    }

    static func present(
        attachedTo window: NSWindow? = nil,
        title: String = defaultTitle,
        message: String = defaultMessage,
        prompt: String = defaultPrompt,
        onSelect: @escaping (URL) -> Void
    ) {
        let panel = makePanel(title: title, message: message, prompt: prompt)
        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            onSelect(url)
        }
        if let targetWindow = window ?? NSApp.keyWindow {
            panel.beginSheetModal(for: targetWindow, completionHandler: handleResponse)
        } else {
            handleResponse(panel.runModal())
        }
    }

    static func presentDirectoryPicker(
        attachedTo window: NSWindow? = nil,
        title: String,
        message: String,
        prompt: String,
        initialDirectory: URL?,
        canCreateDirectories: Bool = true,
        onSelect: @escaping (URL) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.message = message
        panel.prompt = prompt
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = canCreateDirectories
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        if let initialDirectory {
            panel.directoryURL = initialDirectory
        }
        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            onSelect(url)
        }
        if let targetWindow = window ?? NSApp.keyWindow {
            panel.beginSheetModal(for: targetWindow, completionHandler: handleResponse)
        } else {
            handleResponse(panel.runModal())
        }
    }
}
