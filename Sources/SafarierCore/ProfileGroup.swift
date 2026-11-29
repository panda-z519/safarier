import Foundation

/// 分组色标，用于在侧边栏区分不同用途的环境分组。
public enum ProfileGroupColor: String, Codable, CaseIterable, Sendable {
    case blue
    case purple
    case green
    case orange
    case red
    case teal
    case gray
}

/// 环境分组元数据。分组显示顺序由 `profile-groups.json` 数组顺序决定。
public struct ProfileGroup: Codable, Equatable, Identifiable, Sendable, ValidatableRecord {
    public let id: UUID
    public var name: String
    public var color: ProfileGroupColor?
    public let createdAt: Date

    public static let maxNameLength = 64

    public init(
        id: UUID = UUID(),
        name: String,
        color: ProfileGroupColor? = .blue,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.color = color
        self.createdAt = createdAt
    }

    public func validate() throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            throw ProfileGroupValidationError.emptyName
        }
        if trimmed.count > Self.maxNameLength {
            throw ProfileGroupValidationError.nameTooLong(trimmed.count)
        }
    }
}

public enum ProfileGroupValidationError: Error, Equatable {
    case emptyName
    case nameTooLong(Int)
}
