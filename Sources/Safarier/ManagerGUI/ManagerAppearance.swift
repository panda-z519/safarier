import AppKit
import SwiftUI
import SafarierCore

/// 侧边栏 UI 结构风格（与配色主题完全独立，可自由组合）。
enum ManagerSidebarStyle: String, CaseIterable, Identifiable, Sendable {
    /// 默认：苹果原生悬停分组头 + 经典渐变头像
    case upstream
    /// 顶部分组胶囊筛选栏（去掉多层折叠箭头，一键按组过滤）
    case pills
    /// 分组小抽屉卡片（竖向色条 + 独立圆角卡片容器）
    case drawer
    /// 紧凑极客列表（单色微章头像 + 高密度紧凑行距）
    case compact

    static let defaultsKey = "manager.ui.sidebarStyle"
    static let defaultStyle: ManagerSidebarStyle = .upstream

    var id: String { rawValue }

    var title: String {
        switch self {
        case .upstream: return L10n.text("经典原生")
        case .pills: return L10n.text("分组胶囊")
        case .drawer: return L10n.text("抽屉卡片")
        case .compact: return L10n.text("紧凑极客")
        }
    }

    var systemImage: String {
        switch self {
        case .upstream: return "sidebar.left"
        case .pills: return "line.3.horizontal.decrease.circle"
        case .drawer: return "rectangle.stack"
        case .compact: return "list.bullet.rectangle"
        }
    }

    var subtitle: String {
        switch self {
        case .upstream: return L10n.text("默认 macOS 风格，悬停显快捷操作")
        case .pills: return L10n.text("顶部胶囊切换，告别折叠箭头")
        case .drawer: return L10n.text("每组独立圆角卡片，边界分明")
        case .compact: return L10n.text("单色微章头像，一屏看更多")
        }
    }

    var avatarStyle: ManagerAvatarStyle {
        switch self {
        case .upstream: return .gradientSquare
        case .pills: return .solidRounded
        case .drawer: return .softCircle
        case .compact: return .monochromeBadge
        }
    }

    var rowVerticalPadding: CGFloat {
        self == .compact ? 4 : 6
    }

    var avatarSize: CGFloat {
        self == .compact ? 24 : 28
    }

    static func resolve(_ rawValue: String?) -> ManagerSidebarStyle {
        guard let rawValue, let style = ManagerSidebarStyle(rawValue: rawValue) else {
            return defaultStyle
        }
        return style
    }

    static func load(from defaults: UserDefaults = .standard) -> ManagerSidebarStyle {
        resolve(defaults.string(forKey: defaultsKey))
    }

    static func save(_ style: ManagerSidebarStyle, to defaults: UserDefaults = .standard) {
        defaults.set(style.rawValue, forKey: defaultsKey)
    }
}

/// 不同侧边栏风格下的头像形态。
enum ManagerAvatarStyle: Equatable, Sendable {
    case gradientSquare
    case solidRounded
    case softCircle
    case monochromeBadge
}

/// 窗口配色主题（与侧边栏风格完全独立，不改动主内容区结构）。
enum ManagerColorTheme: String, CaseIterable, Identifiable, Sendable {
    case system
    case appleBlue
    case darkConsole
    case warmPaper

    static let defaultsKey = "manager.ui.colorTheme"
    static let defaultTheme: ManagerColorTheme = .system

    var id: String { rawValue }

    private struct Swatch {
        let surface: Color
        let accent: Color
    }

    private var swatch: Swatch {
        switch self {
        case .system:
            return Swatch(
                surface: Color(red: 0.925, green: 0.933, blue: 0.945),
                accent: Color.accentColor
            )
        case .appleBlue:
            return Swatch(
                surface: Color(red: 0.953, green: 0.961, blue: 0.976),
                accent: Color(red: 0.145, green: 0.388, blue: 0.922) // #2563EB
            )
        case .darkConsole:
            return Swatch(
                surface: Color(red: 0.059, green: 0.090, blue: 0.165),
                accent: Color(red: 0.133, green: 0.773, blue: 0.369) // #22C55E
            )
        case .warmPaper:
            return Swatch(
                surface: Color(red: 0.949, green: 0.933, blue: 0.902),
                accent: Color(red: 0.706, green: 0.325, blue: 0.035) // #B45309
            )
        }
    }

    var title: String {
        switch self {
        case .system: return L10n.text("跟随系统")
        case .appleBlue: return L10n.text("苹果蓝")
        case .darkConsole: return L10n.text("极客暗黑")
        case .warmPaper: return L10n.text("暖纸工坊")
        }
    }

    /// 供 AppKit 窗口与 Popover 原子同步的外观名称；`nil` 表示恢复跟随 macOS 系统明暗。
    var appearanceName: NSAppearance.Name? {
        switch self {
        case .system: return nil
        case .appleBlue, .warmPaper: return .aqua
        case .darkConsole: return .darkAqua
        }
    }

    var nsAppearance: NSAppearance? {
        appearanceName.flatMap(NSAppearance.init(named:))
    }

    var accentColor: Color? {
        self == .system ? nil : swatch.accent
    }

    var previewColors: (surface: Color, accent: Color) {
        (swatch.surface, swatch.accent)
    }

    func palette(for colorScheme: ColorScheme, active: Bool) -> ManagerAppearancePalette {
        let base = swatch
        switch self {
        case .system:
            let isDark = colorScheme == .dark
            let selectedBg: Color = active
                ? Color.accentColor
                : Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
            return ManagerAppearancePalette(
                usesSystemChrome: true,
                windowBackground: Color(nsColor: .windowBackgroundColor),
                canvasBackground: isDark ? Color.black.opacity(0.16) : Color(red: 0.961, green: 0.965, blue: 0.973),
                sidebarBackground: .clear,
                sidebarBottomBarBackground: Color(nsColor: .windowBackgroundColor),
                cardBackground: Color(nsColor: .controlBackgroundColor),
                drawerBackground: Color(nsColor: .controlBackgroundColor).opacity(isDark ? 0.55 : 0.72),
                cardSecondaryBackground: Color.primary.opacity(isDark ? 0.07 : 0.045),
                borderColor: Color(nsColor: .separatorColor).opacity(0.6),
                strongBorderColor: Color(nsColor: .separatorColor),
                primaryText: .primary,
                secondaryText: .secondary,
                tertiaryText: Color.secondary.opacity(0.75),
                hoverBackground: Color.primary.opacity(isDark ? 0.08 : 0.055),
                accentColor: Color.accentColor,
                accentForeground: .white,
                accentSoftBackground: Color.accentColor.opacity(isDark ? 0.20 : 0.11),
                floatingShadowColor: Color.black.opacity(isDark ? 0.45 : 0.14),
                selectedRowBackground: selectedBg,
                selectedRowBorder: .clear,
                selectedRowShadow: .clear,
                selectedRowText: active ? .white : .primary,
                selectedRowSubtitle: active ? Color.white.opacity(0.86) : .secondary,
                selectedPillBackground: active ? Color.white.opacity(0.24) : Color.accentColor.opacity(0.14),
                selectedPillText: active ? .white : Color.accentColor,
                selectedPillBorder: active ? Color.white.opacity(0.36) : .clear,
                persistentPillBackground: Color.blue.opacity(isDark ? 0.22 : 0.12),
                persistentPillText: isDark ? Color(red: 0.58, green: 0.78, blue: 1.0) : Color(red: 0.04, green: 0.33, blue: 0.72),
                ephemeralPillBackground: Color.orange.opacity(isDark ? 0.24 : 0.15),
                ephemeralPillText: isDark ? Color(red: 1.0, green: 0.80, blue: 0.42) : Color(red: 0.60, green: 0.29, blue: 0.0),
                positiveBadgeText: isDark ? Color(red: 0.45, green: 0.91, blue: 0.61) : Color(red: 0.08, green: 0.46, blue: 0.22),
                positiveBadgeBackground: Color(red: 0.133, green: 0.773, blue: 0.369).opacity(isDark ? 0.18 : 0.13),
                positiveBadgeBorder: Color(red: 0.133, green: 0.773, blue: 0.369).opacity(isDark ? 0.34 : 0.28),
                warningBadgeText: isDark ? Color(red: 0.99, green: 0.78, blue: 0.38) : Color(red: 0.62, green: 0.27, blue: 0.02),
                warningBadgeBackground: Color(red: 0.92, green: 0.55, blue: 0.06).opacity(isDark ? 0.22 : 0.14),
                warningBadgeBorder: Color(red: 0.92, green: 0.55, blue: 0.06).opacity(isDark ? 0.38 : 0.30),
                dangerBadgeText: isDark ? Color(red: 1.0, green: 0.62, blue: 0.62) : Color(red: 0.68, green: 0.09, blue: 0.09),
                dangerBadgeFill: isDark
                    ? Color(red: 0.94, green: 0.27, blue: 0.27).opacity(0.20)
                    : Color(red: 0.86, green: 0.15, blue: 0.15).opacity(0.12),
                dangerBadgeStroke: isDark
                    ? Color(red: 0.94, green: 0.27, blue: 0.27).opacity(0.38)
                    : Color(red: 0.86, green: 0.15, blue: 0.15).opacity(0.28),
                runningDotColor: Color(red: 0.133, green: 0.773, blue: 0.369),
                startingDotColor: .orange
            )

        case .appleBlue:
            let ink = Color(red: 0.059, green: 0.090, blue: 0.165)
            let blue = base.accent
            return ManagerAppearancePalette(
                usesSystemChrome: false,
                windowBackground: base.surface,
                canvasBackground: base.surface,
                sidebarBackground: Color(red: 0.980, green: 0.984, blue: 0.992),
                sidebarBottomBarBackground: Color(red: 0.969, green: 0.976, blue: 0.988),
                cardBackground: .white,
                drawerBackground: .white,
                cardSecondaryBackground: Color(red: 0.953, green: 0.961, blue: 0.976),
                borderColor: ink.opacity(0.08),
                strongBorderColor: ink.opacity(0.14),
                primaryText: ink,
                secondaryText: Color(red: 0.278, green: 0.333, blue: 0.412),
                tertiaryText: Color(red: 0.431, green: 0.486, blue: 0.569),
                hoverBackground: ink.opacity(0.045),
                accentColor: blue,
                accentForeground: .white,
                accentSoftBackground: blue.opacity(0.11),
                floatingShadowColor: ink.opacity(0.14),
                selectedRowBackground: active ? ink : Color(red: 0.894, green: 0.914, blue: 0.945),
                selectedRowBorder: .clear,
                selectedRowShadow: .clear,
                selectedRowText: active ? .white : ink,
                selectedRowSubtitle: active ? Color(red: 0.796, green: 0.835, blue: 0.882) : Color(red: 0.278, green: 0.333, blue: 0.412),
                selectedPillBackground: active ? Color.white.opacity(0.18) : .white,
                selectedPillText: active ? .white : ink,
                selectedPillBorder: active ? Color.white.opacity(0.28) : Color(red: 0.820, green: 0.851, blue: 0.898),
                persistentPillBackground: Color(red: 0.933, green: 0.949, blue: 0.973),
                persistentPillText: Color(red: 0.200, green: 0.255, blue: 0.333),
                ephemeralPillBackground: Color(red: 0.996, green: 0.953, blue: 0.780),
                ephemeralPillText: Color(red: 0.573, green: 0.251, blue: 0.055),
                positiveBadgeText: Color(red: 0.075, green: 0.447, blue: 0.216),
                positiveBadgeBackground: Color(red: 0.863, green: 0.988, blue: 0.906),
                positiveBadgeBorder: Color(red: 0.525, green: 0.937, blue: 0.675),
                warningBadgeText: Color(red: 0.608, green: 0.263, blue: 0.031),
                warningBadgeBackground: Color(red: 0.996, green: 0.941, blue: 0.835),
                warningBadgeBorder: Color(red: 0.969, green: 0.780, blue: 0.451),
                dangerBadgeText: Color(red: 0.651, green: 0.094, blue: 0.125),
                dangerBadgeFill: Color(red: 0.996, green: 0.886, blue: 0.886),
                dangerBadgeStroke: Color(red: 0.969, green: 0.631, blue: 0.631),
                runningDotColor: Color(red: 0.133, green: 0.773, blue: 0.369),
                startingDotColor: .orange
            )

        case .darkConsole:
            let emerald = base.accent
            return ManagerAppearancePalette(
                usesSystemChrome: false,
                windowBackground: base.surface,
                canvasBackground: base.surface,
                sidebarBackground: Color(red: 0.075, green: 0.110, blue: 0.192),
                sidebarBottomBarBackground: Color(red: 0.090, green: 0.133, blue: 0.231),
                cardBackground: Color(red: 0.106, green: 0.141, blue: 0.220),
                drawerBackground: Color.white.opacity(0.035),
                cardSecondaryBackground: Color(red: 0.141, green: 0.188, blue: 0.286),
                borderColor: Color(red: 0.580, green: 0.639, blue: 0.722).opacity(0.18),
                strongBorderColor: Color(red: 0.580, green: 0.639, blue: 0.722).opacity(0.30),
                primaryText: Color(red: 0.973, green: 0.980, blue: 0.988),
                secondaryText: Color(red: 0.580, green: 0.639, blue: 0.722),
                tertiaryText: Color(red: 0.478, green: 0.545, blue: 0.639),
                hoverBackground: Color.white.opacity(0.06),
                accentColor: emerald,
                accentForeground: Color(red: 0.024, green: 0.157, blue: 0.078), // #062814，与 #22C55E 对比度 > 7.8:1
                accentSoftBackground: emerald.opacity(0.16),
                floatingShadowColor: Color.black.opacity(0.55),
                selectedRowBackground: Color(red: 0.145, green: 0.200, blue: 0.310),
                selectedRowBorder: emerald.opacity(active ? 0.45 : 0.22),
                selectedRowShadow: .clear,
                selectedRowText: Color(red: 0.973, green: 0.980, blue: 0.988),
                selectedRowSubtitle: Color(red: 0.796, green: 0.835, blue: 0.882),
                selectedPillBackground: emerald.opacity(0.18),
                selectedPillText: Color(red: 0.525, green: 0.937, blue: 0.675),
                selectedPillBorder: emerald.opacity(0.35),
                persistentPillBackground: Color(red: 0.580, green: 0.639, blue: 0.722).opacity(0.16),
                persistentPillText: Color(red: 0.796, green: 0.835, blue: 0.882),
                ephemeralPillBackground: Color(red: 0.961, green: 0.620, blue: 0.043).opacity(0.20),
                ephemeralPillText: Color(red: 0.988, green: 0.827, blue: 0.302),
                positiveBadgeText: Color(red: 0.525, green: 0.937, blue: 0.675),
                positiveBadgeBackground: emerald.opacity(0.18),
                positiveBadgeBorder: emerald.opacity(0.35),
                warningBadgeText: Color(red: 0.992, green: 0.812, blue: 0.349),
                warningBadgeBackground: Color(red: 0.961, green: 0.580, blue: 0.043).opacity(0.20),
                warningBadgeBorder: Color(red: 0.961, green: 0.580, blue: 0.043).opacity(0.38),
                dangerBadgeText: Color(red: 0.988, green: 0.647, blue: 0.647),
                dangerBadgeFill: Color(red: 0.937, green: 0.267, blue: 0.267).opacity(0.20),
                dangerBadgeStroke: Color(red: 0.937, green: 0.267, blue: 0.267).opacity(0.40),
                runningDotColor: emerald,
                startingDotColor: Color(red: 0.984, green: 0.749, blue: 0.141)
            )

        case .warmPaper:
            let terracotta = base.accent
            return ManagerAppearancePalette(
                usesSystemChrome: false,
                windowBackground: Color(red: 0.980, green: 0.973, blue: 0.953),
                canvasBackground: Color(red: 0.961, green: 0.949, blue: 0.922),
                sidebarBackground: base.surface,
                sidebarBottomBarBackground: Color(red: 0.918, green: 0.894, blue: 0.847),
                cardBackground: Color(red: 1.0, green: 0.992, blue: 0.976),
                drawerBackground: Color(red: 1.0, green: 0.992, blue: 0.976).opacity(0.82),
                cardSecondaryBackground: Color(red: 0.957, green: 0.937, blue: 0.902),
                borderColor: Color(red: 0.886, green: 0.859, blue: 0.816),
                strongBorderColor: Color(red: 0.812, green: 0.773, blue: 0.710),
                primaryText: Color(red: 0.153, green: 0.133, blue: 0.106),
                secondaryText: Color(red: 0.373, green: 0.333, blue: 0.286),
                tertiaryText: Color(red: 0.478, green: 0.439, blue: 0.388),
                hoverBackground: Color(red: 0.153, green: 0.133, blue: 0.106).opacity(0.05),
                accentColor: terracotta,
                accentForeground: .white,
                accentSoftBackground: terracotta.opacity(0.12),
                floatingShadowColor: Color(red: 0.267, green: 0.204, blue: 0.133).opacity(0.16),
                selectedRowBackground: .white,
                selectedRowBorder: Color(red: 0.851, green: 0.725, blue: 0.608),
                selectedRowShadow: Color(red: 0.267, green: 0.204, blue: 0.133).opacity(0.10),
                selectedRowText: Color(red: 0.133, green: 0.106, blue: 0.075),
                selectedRowSubtitle: Color(red: 0.396, green: 0.341, blue: 0.282),
                selectedPillBackground: Color(red: 0.996, green: 0.953, blue: 0.780),
                selectedPillText: Color(red: 0.573, green: 0.251, blue: 0.055),
                selectedPillBorder: Color(red: 0.992, green: 0.902, blue: 0.541),
                persistentPillBackground: Color(red: 0.925, green: 0.906, blue: 0.871),
                persistentPillText: Color(red: 0.298, green: 0.267, blue: 0.231),
                ephemeralPillBackground: Color(red: 0.992, green: 0.922, blue: 0.816),
                ephemeralPillText: Color(red: 0.604, green: 0.204, blue: 0.071),
                positiveBadgeText: Color(red: 0.118, green: 0.412, blue: 0.247),
                positiveBadgeBackground: Color(red: 0.886, green: 0.953, blue: 0.906),
                positiveBadgeBorder: Color(red: 0.620, green: 0.824, blue: 0.690),
                warningBadgeText: Color(red: 0.592, green: 0.247, blue: 0.047),
                warningBadgeBackground: Color(red: 0.988, green: 0.929, blue: 0.831),
                warningBadgeBorder: Color(red: 0.906, green: 0.729, blue: 0.467),
                dangerBadgeText: Color(red: 0.631, green: 0.133, blue: 0.118),
                dangerBadgeFill: Color(red: 0.988, green: 0.894, blue: 0.875),
                dangerBadgeStroke: Color(red: 0.894, green: 0.612, blue: 0.576),
                runningDotColor: Color(red: 0.231, green: 0.510, blue: 0.345),
                startingDotColor: Color(red: 0.851, green: 0.467, blue: 0.024)
            )
        }
    }

    static func resolve(_ rawValue: String?) -> ManagerColorTheme {
        guard let rawValue, let theme = ManagerColorTheme(rawValue: rawValue) else {
            return defaultTheme
        }
        return theme
    }

    static func load(from defaults: UserDefaults = .standard) -> ManagerColorTheme {
        resolve(defaults.string(forKey: defaultsKey))
    }

    static func save(_ theme: ManagerColorTheme, to defaults: UserDefaults = .standard) {
        defaults.set(theme.rawValue, forKey: defaultsKey)
    }
}

/// 配色语义色板（仅负责颜色与材质，不包含布局形态）。
struct ManagerAppearancePalette {
    let usesSystemChrome: Bool
    let windowBackground: Color
    let canvasBackground: Color
    let sidebarBackground: Color
    let sidebarBottomBarBackground: Color
    let cardBackground: Color
    let drawerBackground: Color
    let cardSecondaryBackground: Color
    let borderColor: Color
    let strongBorderColor: Color
    let primaryText: Color
    let secondaryText: Color
    let tertiaryText: Color
    let hoverBackground: Color
    let accentColor: Color
    let accentForeground: Color
    let accentSoftBackground: Color
    let floatingShadowColor: Color
    let selectedRowBackground: Color
    let selectedRowBorder: Color
    let selectedRowShadow: Color
    let selectedRowText: Color
    let selectedRowSubtitle: Color
    let selectedPillBackground: Color
    let selectedPillText: Color
    let selectedPillBorder: Color
    let persistentPillBackground: Color
    let persistentPillText: Color
    let ephemeralPillBackground: Color
    let ephemeralPillText: Color
    let positiveBadgeText: Color
    let positiveBadgeBackground: Color
    let positiveBadgeBorder: Color
    let warningBadgeText: Color
    let warningBadgeBackground: Color
    let warningBadgeBorder: Color
    let dangerBadgeText: Color
    let dangerBadgeFill: Color
    let dangerBadgeStroke: Color
    let runningDotColor: Color
    let startingDotColor: Color
}

// MARK: - Environment 广播与 AppKit 窗口外观原子同步

private struct ManagerSidebarStyleKey: EnvironmentKey {
    static let defaultValue: ManagerSidebarStyle = .defaultStyle
}

private struct ManagerAppearancePaletteKey: EnvironmentKey {
    static let defaultValue: ManagerAppearancePalette = ManagerColorTheme.defaultTheme.palette(for: .light, active: true)
}

extension EnvironmentValues {
    var managerSidebarStyle: ManagerSidebarStyle {
        get { self[ManagerSidebarStyleKey.self] }
        set { self[ManagerSidebarStyleKey.self] = newValue }
    }

    var managerAppearancePalette: ManagerAppearancePalette {
        get { self[ManagerAppearancePaletteKey.self] }
        set { self[ManagerAppearancePaletteKey.self] = newValue }
    }
}

/// 直接通过应用级 `NSApp.appearance` 统一驱动所有管理窗口、Sheet 与 Popover 外观，
/// 并清空窗口级覆写（`window.appearance = nil`）确保所有子窗原子继承、切回系统主题不残留旧明暗。
@MainActor
enum ManagerWindowAppearanceApplier {
    static func apply(_ theme: ManagerColorTheme) {
        guard let app = NSApp else { return }
        let appearance = theme.nsAppearance
        if app.appearance?.name != appearance?.name {
            app.appearance = appearance
        }
        for window in app.windows where window.appearance != nil {
            window.appearance = nil
        }
    }
}

/// 统一注入侧边栏风格、配色色板与底层 AppKit 窗口外观。
struct ManagerAppearanceProvider<Content: View>: View {
    let sidebarStyle: ManagerSidebarStyle
    let colorTheme: ManagerColorTheme
    @ViewBuilder let content: () -> Content

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.controlActiveState) private var controlActiveState

    private var effectiveColorScheme: ColorScheme {
        switch colorTheme {
        case .system: return colorScheme
        case .appleBlue, .warmPaper: return .light
        case .darkConsole: return .dark
        }
    }

    var body: some View {
        content()
            .environment(\.managerSidebarStyle, sidebarStyle)
            .environment(
                \.managerAppearancePalette,
                colorTheme.palette(for: effectiveColorScheme, active: controlActiveState == .key)
            )
            .onAppear {
                ManagerWindowAppearanceApplier.apply(colorTheme)
            }
            .onChange(of: colorTheme) { _, next in
                ManagerWindowAppearanceApplier.apply(next)
            }
    }
}

// MARK: - 共用视觉原子

/// 环境列表与代理/订阅列表共用的可选中卡片行容器。
struct SelectableSidebarRow<Content: View>: View {
    let isSelected: Bool
    var verticalPadding: CGFloat = 6
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    @Environment(\.managerAppearancePalette) private var palette
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            content()
                .padding(.horizontal, 8)
                .padding(.vertical, verticalPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(RoundedRectangle(cornerRadius: 8))
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(isSelected ? palette.selectedRowBackground : (isHovered ? palette.hoverBackground : Color.clear))
                        .shadow(color: isSelected ? palette.selectedRowShadow : .clear, radius: 4, x: 0, y: 1.5)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(isSelected ? palette.selectedRowBorder : Color.clear, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct ThemedWindowBackgroundModifier: ViewModifier {
    @Environment(\.managerAppearancePalette) private var palette

    func body(content: Content) -> some View {
        if palette.usesSystemChrome {
            content
        } else {
            content
                .scrollContentBackground(.hidden)
                .background(palette.windowBackground)
        }
    }
}

/// 统一语义状态徽章（直接消费色板语义令牌，适配 4 套主题明暗对比度）。
struct SemanticStatusBadge: View {
    enum Tone {
        case positive
        case warning
        case danger
        case neutral
    }

    let title: String
    let systemImage: String
    let tone: Tone

    @Environment(\.managerAppearancePalette) private var palette

    private var colors: (fg: Color, bg: Color, border: Color) {
        switch tone {
        case .positive:
            return (palette.positiveBadgeText, palette.positiveBadgeBackground, palette.positiveBadgeBorder)
        case .warning:
            return (palette.warningBadgeText, palette.warningBadgeBackground, palette.warningBadgeBorder)
        case .danger:
            return (palette.dangerBadgeText, palette.dangerBadgeFill, palette.dangerBadgeStroke)
        case .neutral:
            return (palette.secondaryText, palette.cardSecondaryBackground, palette.borderColor)
        }
    }

    var body: some View {
        let style = colors
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: 10, weight: .semibold))
            Text(title)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .foregroundStyle(style.fg)
        .background(Capsule().fill(style.bg))
        .overlay(Capsule().strokeBorder(style.border, lineWidth: 0.75))
    }
}

extension View {
    /// 非系统配色主题下为独立工作台铺设统一的窗口底色；系统主题保持零侵入。
    func themedWindowBackground() -> some View {
        modifier(ThemedWindowBackgroundModifier())
    }
}
