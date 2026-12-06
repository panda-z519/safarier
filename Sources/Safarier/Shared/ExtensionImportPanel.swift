import AppKit
import UniformTypeIdentifiers
import SafarierCore

/// 全局共享的扩展导入与目录选择面板：供 ManagerGUI 与 Browser 窗口共用唯一 `UTType` 与配置。
@MainActor
enum ExtensionImportPanel {
    static var allowedContentTypes: [UTType] {
        var types: [UTType] = [.application, .folder, .zip]
        if let appexType = UTType(filenameExtension: "appex", conformingTo: .package) {
            types.append(appexType)
        }
        if let xpiType = UTType(filenameExtension: "xpi") {
            types.append(xpiType)
        }
        if let crxType = UTType(filenameExtension: "crx") {
            types.append(crxType)
        }
        return types
    }

    static func makePanel(
        title: String = L10n.text("导入扩展"),
        message: String = L10n.text("选择包含 manifest.json 的扩展目录，或 .app、.appex、.zip、.xpi、.crx 扩展包"),
        prompt: String = L10n.text("导入")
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
        title: String = L10n.text("导入扩展"),
        message: String = L10n.text("选择包含 manifest.json 的扩展目录，或 .app、.appex、.zip、.xpi、.crx 扩展包"),
        prompt: String = L10n.text("导入"),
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
