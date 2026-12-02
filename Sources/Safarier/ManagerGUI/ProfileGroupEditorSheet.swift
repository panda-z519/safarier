import SwiftUI
import SafarierCore

/// 详情页顶部展示的所属分组小徽章。
struct ProfileGroupBadge: View {
    let group: ProfileGroup

    var body: some View {
        HStack(spacing: 5) {
            if let color = group.color {
                Circle()
                    .fill(DisplayText.groupColor(color))
                    .frame(width: 7, height: 7)
            }
            Text(group.name)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .foregroundStyle(.secondary)
        .background(Capsule().fill(Color.secondary.opacity(0.12)))
    }
}

/// 新建 / 编辑分组弹窗。
struct ProfileGroupEditorSheet: View {
    @ObservedObject var model: ManagerModel
    let original: ProfileGroup?
    let assigningProfileID: UUID?

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var selectedColor: ProfileGroupColor
    @State private var errorText: String?

    init(model: ManagerModel, original: ProfileGroup?, assigningProfileID: UUID? = nil) {
        self.model = model
        self.original = original
        self.assigningProfileID = assigningProfileID
        _name = State(initialValue: original?.name ?? "")
        _selectedColor = State(initialValue: original?.color ?? .blue)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(original == nil ? L10n.text("新建分组") : L10n.text("编辑分组"))
                .font(.title3.bold())

            VStack(alignment: .leading, spacing: 6) {
                Text("分组名称")
                    .font(.callout.weight(.medium))
                TextField("例如：主力账号、Muse 账号、测试环境", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(save)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("分组色标")
                    .font(.callout.weight(.medium))
                HStack(spacing: 10) {
                    ForEach(ProfileGroupColor.allCases, id: \.self) { color in
                        Button {
                            selectedColor = color
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(DisplayText.groupColor(color))
                                    .frame(width: 22, height: 22)
                                if selectedColor == color {
                                    Circle()
                                        .stroke(Color.primary, lineWidth: 2)
                                        .frame(width: 28, height: 28)
                                }
                            }
                            .frame(width: 28, height: 28)
                        }
                        .buttonStyle(.plain)
                        .help(DisplayText.groupColorName(color))
                    }
                }
            }

            if let errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(original == nil ? L10n.text("创建") : L10n.text("保存")) { save() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func save() {
        errorText = nil
        do {
            if var updated = original {
                updated.name = name
                updated.color = selectedColor
                try model.updateGroup(updated)
            } else {
                try model.createGroup(name: name, color: selectedColor, assigningProfileID: assigningProfileID)
            }
            dismiss()
        } catch {
            errorText = DisplayText.describe(error)
        }
    }
}
