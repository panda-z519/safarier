import AppKit
import SwiftUI
import SafarierCore

/// 在保持输入焦点的同时，将 ↓ ↑ ↩ Esc 透传给旁侧结果列表的搜索框。
/// macOS 14 下 SwiftUI 原生 `.searchable` 既无法被 ⌘F 主动聚焦，也无法拦截这些导航键，因此采用 `NSSearchField`。
struct ProfileSearchField: NSViewRepresentable {
    enum Command {
        case next, previous, open, cancel
    }

    @Binding var text: String
    let prompt: String
    var size: NSControl.ControlSize = .regular
    /// 请求获取焦点；拿到焦点后通过 `onFocused` 通知调用方撤回请求。
    var wantsFocus = false
    var onFocused: () -> Void = {}
    /// 返回 false 表示放行给搜索框自身按系统默认行为处理该按键。
    let onCommand: (Command) -> Bool

    @Environment(\.managerAppearancePalette) private var palette

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.delegate = context.coordinator
        // 点击清空按钮会改写文本，但不一定发出 controlTextDidChange 通知，因此同时绑定 action。
        field.target = context.coordinator
        field.action = #selector(Coordinator.textChanged(_:))
        field.sendsSearchStringImmediately = true
        field.controlSize = size
        field.font = .systemFont(ofSize: NSFont.systemFontSize(for: size))
        applyPlaceholder(to: field)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        applyPlaceholder(to: field)
        // 中文输入法处于组字态（hasMarkedText）时绝不覆写 stringValue，避免打断拼音选词。
        if field.stringValue != text, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            field.stringValue = text
        }
        if wantsFocus { context.coordinator.focus(field) }
    }

    private func applyPlaceholder(to field: NSSearchField) {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: size))
        let attributed = Self.makePlaceholderAttributedString(
            prompt: prompt,
            font: font,
            color: palette.searchPlaceholderColor
        )
        if field.placeholderAttributedString != attributed {
            field.placeholderAttributedString = attributed
        }
        if field.accessibilityLabel() != prompt {
            field.setAccessibilityLabel(prompt)
        }
    }

    static func makePlaceholderAttributedString(
        prompt: String,
        font: NSFont,
        color: Color
    ) -> NSAttributedString {
        NSAttributedString(
            string: prompt,
            attributes: [
                .font: font,
                .foregroundColor: NSColor(color),
            ]
        )
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: ProfileSearchField
        private var isFocusing = false

        init(_ parent: ProfileSearchField) { self.parent = parent }

        @objc func textChanged(_ sender: NSSearchField) { update(from: sender) }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSearchField { update(from: field) }
        }

        private func update(from field: NSSearchField) {
            if parent.text != field.stringValue { parent.text = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveDown(_:)): return parent.onCommand(.next)
            case #selector(NSResponder.moveUp(_:)): return parent.onCommand(.previous)
            case #selector(NSResponder.insertNewline(_:)): return parent.onCommand(.open)
            case #selector(NSResponder.cancelOperation(_:)): return parent.onCommand(.cancel)
            default: return false
            }
        }

        /// 搜索框可能尚未挂载到窗口（例如刚新建窗口或刚展开折叠侧栏），轮询重试直到成功获焦。
        func focus(_ field: NSSearchField, attempts: Int = 20) {
            guard attempts == 20 ? !isFocusing : true else { return }
            isFocusing = true
            DispatchQueue.main.asyncAfter(deadline: .now() + (attempts == 20 ? 0 : 0.05)) { [weak self, weak field] in
                MainActor.assumeIsolated {
                    guard let self, let field else { return }
                    if let window = field.window, !field.isHiddenOrHasHiddenAncestor, window.makeFirstResponder(field) {
                        field.currentEditor()?.selectAll(nil)
                    } else if attempts > 0 {
                        self.focus(field, attempts: attempts - 1)
                        return
                    }
                    self.isFocusing = false
                    self.parent.onFocused()
                }
            }
        }
    }
}

enum SearchHighlight {
    /// 使用加粗与下划线而非彩色高亮：选中行的强调色背景会吞掉彩色文字。
    static func attributed(_ text: String, ranges: [Range<String.Index>]) -> AttributedString {
        var out = AttributedString()
        var position = text.startIndex
        for range in ranges {
            out += AttributedString(String(text[position..<range.lowerBound]))
            var hit = AttributedString(String(text[range]))
            hit.inlinePresentationIntent = .stronglyEmphasized
            hit.swiftUI.underlineStyle = Text.LineStyle.single
            out += hit
            position = range.upperBound
        }
        out += AttributedString(String(text[position...]))
        return out
    }
}

/// 当命中字段不在环境名称中时，补充解释该环境为何出现在搜索结果中。
struct SearchMatchReason: View {
    let match: ProfileSearch.Match
    var isSelected = false

    @Environment(\.managerAppearancePalette) private var palette

    var body: some View {
        let excerpt = match.excerpt()
        Label {
            Text(SearchHighlight.attributed(excerpt.text, ranges: excerpt.ranges))
        } icon: {
            Image(systemName: symbol)
        }
        .labelStyle(CompactLabelStyle())
        .font(.caption)
        .foregroundStyle(isSelected ? palette.selectedRowSubtitle : palette.secondaryText)
        .lineLimit(1)
        .help(title)
        .accessibilityLabel(Text(verbatim: "\(title): \(excerpt.text)"))
    }

    var title: String {
        switch match.field {
        case .name: return L10n.text("名称")
        case .groupName: return L10n.text("分组")
        case .notes: return L10n.text("备注")
        case .proxy: return L10n.text("代理")
        case .node: return L10n.text("节点")
        case .subscription: return L10n.text("订阅")
        case .networkInterface: return L10n.text("物理网卡")
        case .timezone: return L10n.text("时区")
        case .url: return L10n.text("网址")
        }
    }

    var symbol: String {
        switch match.field {
        case .name: return "textformat"
        case .groupName: return "folder"
        case .notes: return "note.text"
        case .proxy: return "network"
        case .node, .subscription: return "antenna.radiowaves.left.and.right"
        case .networkInterface: return "cable.connector"
        case .timezone: return "clock"
        case .url: return "link"
        }
    }
}

struct NoSearchResults: View {
    let query: String

    @Environment(\.managerAppearancePalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.text("没有与「%@」匹配的环境", query.trimmingCharacters(in: .whitespacesAndNewlines)))
                .foregroundStyle(palette.secondaryText)
            Text("可以搜索名称、分组、备注、代理、节点、订阅、物理网卡和网址；中文也可以输入拼音或首字母。")
                .font(.caption)
                .foregroundStyle(palette.tertiaryText)
        }
        // 侧栏列表默认会把行限制为单行，显式放开以便完整折行显示提示语。
        .lineLimit(nil)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 4)
    }
}
