import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SafarierCore

struct CookieImportView: View {
    @ObservedObject var model: ManagerModel
    let profile: Profile
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managerAppearancePalette) private var palette

    @State private var rawText = ""
    @State private var status: Status = .empty
    @State private var isImporting = false
    @State private var isDropTargeted = false
    @State private var previewRevision = 0
    @State private var fileLoadTask: Task<Void, Never>?

    private static let livePreviewByteLimit = 512 * 1024

    private struct PreviewRequest: Equatable {
        let text: String
        let revision: Int
    }

    /// 单一状态真相：统一承载空态、文件加载、解析中、超阈值待解析、有效预览（绑定源文本防串读）与错误。
    private enum Status {
        case empty
        case loadingFile
        case parsing
        case tooLargeForLivePreview
        case valid(source: String, result: CookieImportResult)
        case error(String)

        var isLoadingFile: Bool {
            if case .loadingFile = self { return true }
            return false
        }

        var isError: Bool {
            if case .error = self { return true }
            return false
        }
    }

    private var isBusy: Bool { isImporting || status.isLoadingFile }

    private var canImport: Bool {
        guard !isBusy else { return false }
        switch status {
        case .valid(let source, _):
            return source == rawText
        case .tooLargeForLivePreview:
            return !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .empty, .loadingFile, .parsing, .error:
            return false
        }
    }

    private var importButtonTitle: String {
        if case .valid(let source, let result) = status, source == rawText {
            return L10n.text("导入 %lld 条 Cookie", result.cookies.count)
        }
        return L10n.text("导入 Cookie")
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            VStack(alignment: .leading, spacing: 12) {
                editorCard
                statusBanner
            }
            .padding(20)

            Divider()
            footerBar
        }
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
        .interactiveDismissDisabled(isBusy)
        .outsideClickDismissDisabled(isBusy)
        .task(id: PreviewRequest(text: rawText, revision: previewRevision)) {
            await refreshPreview(for: rawText)
        }
        .onDisappear {
            fileLoadTask?.cancel()
            fileLoadTask = nil
        }
    }

    private func refreshPreview(for text: String) async {
        // 文件加载中或正在写入时不覆盖当前状态；加载完成后会触发新的 PreviewRequest。
        guard !status.isLoadingFile, !isImporting else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if !status.isError {
                status = .empty
            }
            return
        }
        if text.utf8.count > Self.livePreviewByteLimit {
            status = .tooLargeForLivePreview
            return
        }
        // 进入防抖与后台解析前先清空上一份过期预览，杜绝窗口期内误用旧 preParsed 导入。
        if case .valid(let source, _) = status, source == text {
            return
        }
        status = .parsing
        // 轻防抖 + 后台线程解析，连续输入与较大粘贴文本均不阻塞主线程。
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled, text == rawText, !isImporting, !status.isLoadingFile else { return }
        let outcome: Status = await Task.detached(priority: .userInitiated) {
            do {
                let result = try CookieImportParser.parse(text)
                return .valid(source: text, result: result)
            } catch {
                return .error(DisplayText.describe(error))
            }
        }.value
        guard !Task.isCancelled, text == rawText, !isImporting, !status.isLoadingFile else { return }
        status = outcome
    }

    // MARK: - 头部锚点

    private var headerBar: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "key.horizontal.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(palette.accentColor)
                .frame(width: 36, height: 36)
                .background(RoundedRectangle(cornerRadius: 10).fill(palette.accentSoftBackground))

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("导入 Cookie")
                        .font(.headline)
                    Text(profile.name)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(palette.cardSecondaryBackground))
                        .overlay(Capsule().strokeBorder(palette.borderColor, lineWidth: 0.75))
                }
                Text("支持 EditThisCookie / Cookie-Editor / AdsPower 导出的 JSON 数组，或标准 Netscape cookies.txt。")
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 14)
    }

    // MARK: - 编辑区卡片（工具条 + 占位提示 + 拖拽文件）

    private var editorCard: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                formatTag("JSON")
                formatTag("cookies.txt")
                Spacer(minLength: 8)
                Button { pasteFromClipboard() } label: {
                    Label("粘贴", systemImage: "doc.on.clipboard")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isBusy)

                Button { chooseFile() } label: {
                    Label("选择文件…", systemImage: "folder")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isBusy)

                if !rawText.isEmpty || status.isError {
                    Button("清空") {
                        rawText = ""
                        status = .empty
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(palette.cardSecondaryBackground)

            Divider()

            ZStack(alignment: .topLeading) {
                if rawText.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("在此粘贴 Cookie JSON 数组或 Netscape cookies.txt，例如：")
                            .font(.caption)
                            .foregroundStyle(palette.tertiaryText)
                        Text(verbatim: "[{\"name\":\"session_id\",\"value\":\"demo\",\"domain\":\".example.com\"}]")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(palette.tertiaryText.opacity(0.9))
                        Text("也可直接将 .json / .txt 文件拖入此区域")
                            .font(.caption)
                            .foregroundStyle(palette.tertiaryText)
                            .padding(.top, 2)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .allowsHitTesting(false)
                }

                TextEditor(text: $rawText)
                    .font(.system(.caption, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 6)
                    .frame(height: 220)
                    .disabled(isBusy)
            }
            .background(isDropTargeted ? palette.accentSoftBackground : palette.cardBackground)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    isDropTargeted ? palette.accentColor : palette.strongBorderColor,
                    lineWidth: isDropTargeted ? 1.5 : 1
                )
        )
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleFileDrop(providers)
        }
    }

    private func formatTag(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(palette.secondaryText)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(palette.cardBackground))
            .overlay(Capsule().strokeBorder(palette.borderColor, lineWidth: 0.75))
    }

    // MARK: - 实时解析状态条

    @ViewBuilder
    private var statusBanner: some View {
        switch status {
        case .empty:
            semanticRow(
                icon: "info.circle",
                text: L10n.text("等待粘贴或拖入 .json / .txt 文件，输入后自动校验格式与条数"),
                textColor: palette.secondaryText,
                fill: palette.cardSecondaryBackground,
                stroke: palette.borderColor
            )
        case .loadingFile:
            semanticRow(
                icon: "doc.text.magnifyingglass",
                text: L10n.text("正在读取文件…"),
                textColor: palette.secondaryText,
                fill: palette.cardSecondaryBackground,
                stroke: palette.borderColor
            )
        case .parsing:
            semanticRow(
                icon: "doc.text.magnifyingglass",
                text: L10n.text("等待粘贴或拖入 .json / .txt 文件，输入后自动校验格式与条数"),
                textColor: palette.secondaryText,
                fill: palette.cardSecondaryBackground,
                stroke: palette.borderColor
            )
        case .tooLargeForLivePreview:
            semanticRow(
                icon: "doc.text.magnifyingglass",
                text: L10n.text("内容较大，将在点击导入时解析校验"),
                textColor: palette.secondaryText,
                fill: palette.cardSecondaryBackground,
                stroke: palette.borderColor
            )
        case .valid(_, let result):
            let formatName = result.format == .json ? "JSON" : "Netscape cookies.txt"
            let summary = result.skippedCount > 0
                ? L10n.text("已识别 %@ · 共 %lld 条有效 Cookie（跳过 %lld 条无效项）", formatName, result.cookies.count, result.skippedCount)
                : L10n.text("已识别 %@ · 共 %lld 条有效 Cookie", formatName, result.cookies.count)
            semanticRow(
                icon: "checkmark.circle.fill",
                text: summary,
                textColor: palette.positiveBadgeText,
                fill: palette.positiveBadgeBackground,
                stroke: palette.positiveBadgeBorder
            )
        case .error(let reason):
            semanticRow(
                icon: "xmark.circle.fill",
                text: reason,
                textColor: palette.dangerBadgeText,
                fill: palette.dangerBadgeFill,
                stroke: palette.dangerBadgeStroke
            )
        }
    }

    private func semanticRow(icon: String, text: String, textColor: Color, fill: Color, stroke: Color) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(textColor)
            Text(text)
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(textColor)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(fill))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(stroke, lineWidth: 1))
    }

    // MARK: - 规范底栏

    private var footerBar: some View {
        HStack(spacing: 10) {
            Label("仅写入本地沙盒，不会上传", systemImage: "lock.fill")
                .font(.caption)
                .foregroundStyle(palette.tertiaryText)
            Spacer(minLength: 8)
            if isBusy {
                ProgressView().controlSize(.small)
            }
            Button("取消", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .disabled(isImporting)
            Button(importButtonTitle) { runImport() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!canImport)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(palette.cardSecondaryBackground)
    }

    // MARK: - 动作

    private func pasteFromClipboard() {
        guard !isBusy, let content = NSPasteboard.general.string(forType: .string), !content.isEmpty else { return }
        if content == rawText {
            previewRevision &+= 1
        } else {
            rawText = content
        }
    }

    private func chooseFile() {
        guard !isBusy else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.json, .plainText, .text]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadFileAsync(url)
    }

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !isBusy, let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        // 在异步回调到达前立即进入加载态，防止并发二次拖入、选择文件或误点导入。
        status = .loadingFile
        fileLoadTask?.cancel()
        fileLoadTask = Task {
            let outcome = await Self.resolveDroppedFileURL(from: provider)
            guard !Task.isCancelled, !isImporting else { return }
            switch outcome {
            case .success(let url):
                await readFileOnBackground(url)
            case .failure(let error):
                status = .error(DisplayText.describe(error))
            }
        }
        return true
    }

    private static func resolveDroppedFileURL(from provider: NSItemProvider) async -> Result<URL, CookieImportFileError> {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, loadError in
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let direct = item as? URL {
                    url = direct
                } else if let path = item as? String {
                    if let parsed = URL(string: path), parsed.scheme != nil {
                        url = parsed
                    } else {
                        url = URL(fileURLWithPath: path)
                    }
                } else {
                    url = nil
                }
                if let url {
                    continuation.resume(returning: .success(url))
                } else {
                    let message = loadError?.localizedDescription
                        ?? L10n.text("无法读取拖入的文件，请改用「选择文件…」打开。")
                    continuation.resume(returning: .failure(.unreadable(message)))
                }
            }
        }
    }

    private func loadFileAsync(_ url: URL) {
        guard !isBusy else { return }
        status = .loadingFile
        fileLoadTask?.cancel()
        fileLoadTask = Task {
            await readFileOnBackground(url)
        }
    }

    private func readFileOnBackground(_ url: URL) async {
        let outcome: Result<String, Error> = await Task.detached(priority: .userInitiated) {
            do {
                return .success(try CookieFileLoader.load(from: url))
            } catch {
                return .failure(error)
            }
        }.value

        guard !Task.isCancelled, !isImporting else { return }
        switch outcome {
        case .success(let text):
            status = .empty
            if text == rawText {
                previewRevision &+= 1
            } else {
                rawText = text
            }
        case .failure(let error):
            status = .error(DisplayText.describe(error))
        }
    }

    private func runImport() {
        guard canImport else { return }
        let snapshotText = rawText
        let cached: CookieImportResult?
        if case .valid(let source, let parsed) = status, source == snapshotText {
            cached = parsed
        } else {
            cached = nil
        }
        isImporting = true
        Task {
            defer { isImporting = false }
            do {
                let result = try await model.importCookies(from: snapshotText, for: profile, preParsed: cached)
                dismiss()
                let detail = result.skippedCount > 0
                    ? L10n.text("已导入 %lld 条 Cookie（跳过 %lld 条无效项）。", result.cookies.count, result.skippedCount)
                    : L10n.text("已导入 %lld 条 Cookie。", result.cookies.count)
                model.message = ManagerModel.Message(title: L10n.text("导入成功"), detail: detail)
            } catch {
                status = .error(DisplayText.describe(error))
            }
        }
    }
}
