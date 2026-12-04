import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SafarierCore

/// Userscripts 扩展专属附属视图：展示脚本目录状态、打开/更换目录与拖放脚本文件夹关联逻辑。
struct UserscriptsExtensionAccessoryView: View {
    @ObservedObject var model: ManagerModel
    let status: UserscriptsDirectoryStatus

    @Environment(\.managerAppearancePalette) private var palette
    @State private var isDropTargeted = false

    private var displayPath: String {
        (status.directoryURL.path as NSString).abbreviatingWithTildeInPath
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "folder.badge.gearshape")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.accentColor)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(L10n.text("脚本目录 · 已加载 %lld 个脚本", status.scriptCount))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.primaryText)
                            .fixedSize(horizontal: false, vertical: true)
                        if status.detectedRestrictedNativeContainer && status.scriptCount == 0 {
                            Text("（支持直接把原版脚本文件夹拖到这里）")
                                .font(.caption2)
                                .foregroundStyle(palette.warningBadgeText)
                                .lineLimit(1)
                        }
                    }
                    Text(verbatim: displayPath)
                        .font(.caption2)
                        .monospaced()
                        .foregroundStyle(palette.tertiaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(status.directoryURL.path)
                }

                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                if let nativeAppURL = status.nativeAppURL {
                    Button {
                        NSWorkspace.shared.open(nativeAppURL)
                    } label: {
                        Label("打开原版看目录", systemImage: "arrow.up.forward.app")
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .help("打开原版 Userscripts.app 查看当前脚本保存位置，打开后可直接把文件夹拖到此处关联")
                }

                Button {
                    model.openUserscriptsDirectory()
                } label: {
                    Label("打开目录", systemImage: "folder")
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()

                Button {
                    let startURL = status.detectedRestrictedNativeContainer
                        ? (status.suggestedNativeContainerURL ?? status.directoryURL)
                        : status.directoryURL
                    ExtensionImportPanel.presentDirectoryPicker(
                        title: L10n.text("选择 Userscripts 脚本文件夹"),
                        message: L10n.text("已自动定位到默认参考位置。若你在原版 Userscripts 改过路径，可先点「打开原版看目录」，或直接把 Finder 里的脚本文件夹拖进此弹窗后点「选择目录」。"),
                        prompt: L10n.text("选择目录"),
                        initialDirectory: startURL
                    ) { chosen in
                        model.setUserscriptsSaveLocation(chosen)
                    }
                } label: {
                    Label(
                        status.scriptCount == 0 ? L10n.text("选择脚本目录…") : L10n.text("更换目录…"),
                        systemImage: "arrow.triangle.branch"
                    )
                    .lineLimit(1)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize()

                Spacer(minLength: 0)
            }
            .padding(.leading, 22)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(isDropTargeted ? palette.accentColor.opacity(0.12) : palette.cardSecondaryBackground.opacity(0.65))
        .overlay {
            if isDropTargeted {
                UnevenRoundedRectangle(
                    topLeadingRadius: 0,
                    bottomLeadingRadius: 10,
                    bottomTrailingRadius: 10,
                    topTrailingRadius: 0
                )
                .strokeBorder(palette.accentColor, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            }
        }
        .clipShape(
            UnevenRoundedRectangle(
                topLeadingRadius: 0,
                bottomLeadingRadius: 10,
                bottomTrailingRadius: 10,
                topTrailingRadius: 0
            )
        )
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted, perform: handleDirectoryDrop)
    }

    private func handleDirectoryDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        let targetModel = model
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let rawURL: URL?
            if let data = item as? Data {
                rawURL = URL(dataRepresentation: data, relativeTo: nil)
            } else if let url = item as? URL {
                rawURL = url
            } else if let str = item as? String {
                rawURL = str.hasPrefix("file://") ? URL(string: str) : URL(fileURLWithPath: str)
            } else {
                rawURL = nil
            }

            guard let fileURL = rawURL, fileURL.isFileURL else {
                Task { @MainActor in
                    targetModel.message = ManagerModel.Message(
                        title: L10n.text("无法关联拖入项目"),
                        detail: L10n.text("请拖入本地存放 .user.js / .user.css 的脚本文件夹。")
                    )
                }
                return
            }

            let standardized = fileURL.standardizedFileURL
            let values = try? standardized.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            guard values != nil else {
                Task { @MainActor in
                    targetModel.message = ManagerModel.Message(
                        title: L10n.text("无法关联拖入项目"),
                        detail: L10n.text("所拖入的路径不存在或无权限访问。")
                    )
                }
                return
            }
            if values?.isPackage == true {
                Task { @MainActor in
                    targetModel.message = ManagerModel.Message(
                        title: L10n.text("请拖入脚本文件夹"),
                        detail: L10n.text("检测到拖入的是应用程序包（.app），请先点「打开原版看目录」找到存放 .user.js 脚本的文件夹后再拖入。")
                    )
                }
                return
            }
            let targetDir = values?.isDirectory == true ? standardized : standardized.deletingLastPathComponent()
            Task { @MainActor in
                targetModel.setUserscriptsSaveLocation(targetDir)
            }
        }
        return true
    }
}
