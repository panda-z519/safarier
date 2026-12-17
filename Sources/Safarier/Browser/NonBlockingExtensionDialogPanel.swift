import AppKit

/// 轻量非阻塞独立对话面板：用于扩展动态权限审批（瞬态 Popup 打开或窗口已有 Sheet 时）与 Popup JS 对话框，
/// 杜绝退化为阻塞主线程的 `NSAlert.runModal()`，也不掐死瞬态 Popover。
@MainActor
final class NonBlockingExtensionDialogPanel: NSPanel, NSWindowDelegate {
    enum Choice {
        case primary
        case secondary
        case cancel
    }

    var onResolve: (@MainActor (Choice, String?) -> Void)?
    private(set) var resolved = false
    private let inputField: NSTextField?

    init(
        title: String,
        message: String,
        inputDefault: String?,
        primaryTitle: String,
        secondaryTitle: String?,
        cancelTitle: String?
    ) {
        let field = inputDefault.map { NSTextField(string: $0) }
        self.inputField = field
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 180),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        self.title = title
        self.isFloatingPanel = true
        self.level = .floating
        self.isReleasedWhenClosed = false
        self.delegate = self

        let titleField = NSTextField(wrappingLabelWithString: title)
        titleField.font = .systemFont(ofSize: 13, weight: .semibold)
        titleField.textColor = .labelColor

        let messageField = NSTextField(wrappingLabelWithString: message)
        messageField.font = .systemFont(ofSize: 12)
        messageField.textColor = .secondaryLabelColor

        var arrangedViews: [NSView] = [titleField, messageField]
        if let field {
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 360).isActive = true
            arrangedViews.append(field)
        }

        let buttonRow = NSStackView()
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.spacing = 8

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        buttonRow.addArrangedSubview(spacer)

        if let cancelTitle {
            let cancelButton = NSButton(title: cancelTitle, target: self, action: #selector(cancelClicked(_:)))
            cancelButton.bezelStyle = .rounded
            cancelButton.keyEquivalent = "\u{1b}"
            buttonRow.addArrangedSubview(cancelButton)
        }
        if let secondaryTitle {
            let secondaryButton = NSButton(title: secondaryTitle, target: self, action: #selector(secondaryClicked(_:)))
            secondaryButton.bezelStyle = .rounded
            buttonRow.addArrangedSubview(secondaryButton)
        }
        let primaryButton = NSButton(title: primaryTitle, target: self, action: #selector(primaryClicked(_:)))
        primaryButton.bezelStyle = .rounded
        primaryButton.keyEquivalent = "\r"
        buttonRow.addArrangedSubview(primaryButton)

        arrangedViews.append(buttonRow)

        let stack = NSStackView(views: arrangedViews)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 180))
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            container.widthAnchor.constraint(equalToConstant: 420),
            titleField.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            messageField.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            buttonRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
        ])
        contentView = container
        container.layoutSubtreeIfNeeded()
        setContentSize(NSSize(width: 420, height: max(140, container.fittingSize.height)))
        if let field {
            initialFirstResponder = field
        }
    }

    func present(relativeTo parentWindow: NSWindow?) {
        if let parentWindow {
            let parentFrame = parentWindow.frame
            let x = parentFrame.midX - frame.width / 2
            let y = parentFrame.midY - frame.height / 2
            setFrameOrigin(NSPoint(x: x, y: y))
        } else {
            center()
        }
        TestWindowPresentation.present(self)
    }

    func resolveIfNeeded(_ choice: Choice) {
        guard !resolved else { return }
        resolved = true
        let text = inputField?.stringValue
        let callback = onResolve
        onResolve = nil
        orderOut(nil)
        callback?(choice, text)
    }

    @objc private func primaryClicked(_ sender: Any?) { resolveIfNeeded(.primary) }
    @objc private func secondaryClicked(_ sender: Any?) { resolveIfNeeded(.secondary) }
    @objc private func cancelClicked(_ sender: Any?) { resolveIfNeeded(.cancel) }

    func windowWillClose(_ notification: Notification) {
        resolveIfNeeded(.cancel)
    }
}
