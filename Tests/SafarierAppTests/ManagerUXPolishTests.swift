import AppKit
import SwiftUI
import XCTest
import SafarierCore
@testable import Safarier

/// 刑部实机验收 4 项 P3 体验微调回归测试（占位符宽度、工具栏无障碍本地化、胶囊溢出渐隐、深/浅色 WCAG 对比度）。
@MainActor
final class ManagerUXPolishTests: XCTestCase {
    private static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    // MARK: - 1. 270px 侧栏搜索框占位符防截断与三语本地化核对

    func testSidebarSearchPlaceholdersFitIn270pxSidebarWithoutTruncation() throws {
        _ = NSApplication.shared
        // 侧栏默认宽 270pt，搜索框左右各留 12pt 内边距 -> NSSearchField 宽 246pt。
        let fieldBounds = NSRect(x: 0, y: 0, width: 246, height: 22)
        let field = NSSearchField(frame: fieldBounds)
        field.controlSize = .regular
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .regular))
        field.font = font
        let cell = try XCTUnwrap(field.cell as? NSSearchFieldCell)
        let searchTextRect = cell.searchTextRect(forBounds: fieldBounds)
        // 为清除按钮与 NSTextContainer 内边距预留 24pt，确保实机渲染零截断。
        let safeUsableWidth = searchTextRect.width - 24

        let zhPlaceholder = "搜索环境、账号或备注"
        var candidates: [(String, String)] = [("zh-Hans", zhPlaceholder)]
        for language in ["en", "ru", "tr"] {
            let table = try loadLocalizationTable(language: language)
            let value = try XCTUnwrap(table[zhPlaceholder], "\(language) 缺少搜索框占位符译文")
            candidates.append((language, value))
        }

        for (language, text) in candidates {
            let renderedWidth = (text as NSString).size(withAttributes: [.font: font]).width
            XCTAssertLessThan(
                renderedWidth,
                safeUsableWidth,
                "\(language) 搜索框占位符「\(text)」宽 \(renderedWidth)pt，超出 270px 侧栏安全可用宽度 \(safeUsableWidth)pt"
            )
        }
    }

    func testToolbarAndSidebarAccessibilityLabelsAreLocalizedAcrossAllTables() throws {
        let en = try loadLocalizationTable(language: "en")
        let ru = try loadLocalizationTable(language: "ru")
        let tr = try loadLocalizationTable(language: "tr")

        XCTAssertEqual(en["更多"], "More")
        XCTAssertEqual(ru["更多"], "Ещё")
        XCTAssertEqual(tr["更多"], "Daha Fazla")

        let requiredKeys = [
            "更多",
            "外观风格",
            "AI Agent 接入",
            "同步 Skill 并查看 AI Agent 接入指南",
            "检查更新、关于 Safarier 与 GitHub 页面",
            "隐藏本次提醒",
            "新建环境到此分组…",
            "分组操作",
            "sing-box 出站 JSON",
            "清空",
            "重新扫描本机物理网卡并刷新公网出口 IP",
            "正在读取代理列表",
            "代理列表，每行一条",
        ]
        for (name, table) in [("en", en), ("ru", ru), ("tr", tr)] {
            for key in requiredKeys {
                let value = try XCTUnwrap(table[key], "\(name) 缺少键「\(key)」")
                XCTAssertFalse(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(name) 键「\(key)」译文为空")
                XCTAssertFalse(containsHan(value), "\(name) 键「\(key)」译文「\(value)」仍包含中文字符")
            }
        }
    }

    // MARK: - 2. 分组胶囊水平溢出边缘渐隐状态

    func testHorizontalScrollFadeStateDetectsOverflowEdgesAccurately() {
        // 未溢出：左右都不渐隐
        let fits = HorizontalScrollFadeState.compute(contentMinX: 0, contentWidth: 220, viewportWidth: 270)
        XCTAssertEqual(fits, HorizontalScrollFadeState(showsLeadingFade: false, showsTrailingFade: false))

        // 亚像素容差内（≤ 2pt）：不误触发渐隐
        let withinTolerance = HorizontalScrollFadeState.compute(contentMinX: 0, contentWidth: 271.5, viewportWidth: 270)
        XCTAssertEqual(withinTolerance, HorizontalScrollFadeState(showsLeadingFade: false, showsTrailingFade: false))

        // 初始右侧溢出：仅右端渐隐
        let initialOverflow = HorizontalScrollFadeState.compute(contentMinX: 0, contentWidth: 420, viewportWidth: 270)
        XCTAssertEqual(initialOverflow, HorizontalScrollFadeState(showsLeadingFade: false, showsTrailingFade: true))

        // 滚到中间：左右同时渐隐
        let middle = HorizontalScrollFadeState.compute(contentMinX: -60, contentWidth: 420, viewportWidth: 270)
        XCTAssertEqual(middle, HorizontalScrollFadeState(showsLeadingFade: true, showsTrailingFade: true))

        // 滚到最右端：仅左端渐隐
        let end = HorizontalScrollFadeState.compute(contentMinX: -150, contentWidth: 420, viewportWidth: 270)
        XCTAssertEqual(end, HorizontalScrollFadeState(showsLeadingFade: true, showsTrailingFade: false))

        // 渐隐遮罩 stops 边界与单调性校验
        let trailingStops = initialOverflow.maskStops(viewportWidth: 270)
        XCTAssertEqual(trailingStops.first?.location, 0)
        XCTAssertEqual(trailingStops.last?.location, 1)
        XCTAssertEqual(trailingStops.count, 3)

        let bothStops = middle.maskStops(viewportWidth: 270)
        XCTAssertEqual(bothStops.count, 4)
        for pair in zip(bothStops, bothStops.dropFirst()) {
            XCTAssertLessThanOrEqual(pair.0.location, pair.1.location)
        }
        XCTAssertEqual(bothStops.first?.location, 0)
        XCTAssertEqual(bothStops.last?.location, 1)
    }

    // MARK: - 3. WCAG 2.1 对比度门禁（≥ 4.5:1）

    func testAppearancePopoverSelectedIconContrastMeetsWCAGAA() throws {
        // 深色态：校验系统深色窗口底面与更亮半透明 Popover 材质保守底面
        let darkPalette = ManagerColorTheme.dark.palette(for: .dark, active: true)
        let darkIcon = try sRGBComponents(of: darkPalette.selectedOptionIconColor, appearance: .darkAqua)
        let darkRowBg = try sRGBComponents(of: darkPalette.selectedOptionBackground, appearance: .darkAqua)
        let darkIconBoxBg = try sRGBComponents(of: darkPalette.selectedOptionIconBackground, appearance: .darkAqua)

        let darkSurfaces: [(String, SRGB)] = [
            ("DarkAqua windowBackground", try sRGBComponents(of: NSColor.windowBackgroundColor, appearance: .darkAqua)),
            ("DarkAqua elevated popover", SRGB(r: 0.19, g: 0.19, b: 0.20, a: 1)),
        ]
        for (name, surface) in darkSurfaces {
            let rowComposite = darkRowBg.over(surface)
            let rowRatio = darkIcon.contrastRatio(against: rowComposite)
            XCTAssertGreaterThanOrEqual(
                rowRatio,
                4.5,
                "深色外观弹层选中项（✓/磁贴图标）在 \(name) 选中底色上的对比度为 \(String(format: "%.2f", rowRatio)):1，低于 4.5:1"
            )

            let iconBoxComposite = darkIconBoxBg.over(rowComposite)
            let iconBoxRatio = darkIcon.contrastRatio(against: iconBoxComposite)
            XCTAssertGreaterThanOrEqual(
                iconBoxRatio,
                4.5,
                "深色外观弹层选中项图标盒在 \(name) 上的对比度为 \(String(format: "%.2f", iconBoxRatio)):1，低于 4.5:1"
            )
        }

        // 浅色态：校验纯白底面与保守浅灰 Popover 底面
        let lightPalette = ManagerColorTheme.light.palette(for: .light, active: true)
        let lightIcon = try sRGBComponents(of: lightPalette.selectedOptionIconColor, appearance: .aqua)
        let lightRowBg = try sRGBComponents(of: lightPalette.selectedOptionBackground, appearance: .aqua)
        let lightIconBoxBg = try sRGBComponents(of: lightPalette.selectedOptionIconBackground, appearance: .aqua)

        let lightSurfaces: [(String, SRGB)] = [
            ("Aqua windowBackground", try sRGBComponents(of: NSColor.windowBackgroundColor, appearance: .aqua)),
            ("Aqua tinted popover", SRGB(r: 0.93, g: 0.93, b: 0.94, a: 1)),
        ]
        for (name, surface) in lightSurfaces {
            let rowComposite = lightRowBg.over(surface)
            let rowRatio = lightIcon.contrastRatio(against: rowComposite)
            XCTAssertGreaterThanOrEqual(
                rowRatio,
                4.5,
                "浅色外观弹层选中项（✓/磁贴图标）在 \(name) 选中底色上的对比度为 \(String(format: "%.2f", rowRatio)):1，低于 4.5:1"
            )

            let iconBoxComposite = lightIconBoxBg.over(rowComposite)
            let iconBoxRatio = lightIcon.contrastRatio(against: iconBoxComposite)
            XCTAssertGreaterThanOrEqual(
                iconBoxRatio,
                4.5,
                "浅色外观弹层选中项图标盒在 \(name) 上的对比度为 \(String(format: "%.2f", iconBoxRatio)):1，低于 4.5:1"
            )
        }
    }

    func testQuickSwitcherSearchPlaceholderContrastMeetsWCAGAAAndAppliesToSearchField() throws {
        // 深色态占位符对比度（相对窗口底色与 NSSearchField 实机深灰填充底色均 ≥ 4.5:1）
        let darkPalette = ManagerColorTheme.dark.palette(for: .dark, active: true)
        let darkPlaceholder = try sRGBComponents(of: darkPalette.searchPlaceholderColor, appearance: .darkAqua)
        let darkWindowBg = try sRGBComponents(of: NSColor.windowBackgroundColor, appearance: .darkAqua)
        let darkFieldSurface = SRGB(r: 0.22, g: 0.22, b: 0.23, a: 1)

        let darkWindowRatio = darkPlaceholder.contrastRatio(against: darkWindowBg)
        let darkFieldRatio = darkPlaceholder.contrastRatio(against: darkFieldSurface)
        XCTAssertGreaterThanOrEqual(darkWindowRatio, 4.5, "深色占位符相对窗口底色对比度不足：\(darkWindowRatio)")
        XCTAssertGreaterThanOrEqual(darkFieldRatio, 4.5, "深色占位符相对深色搜索框填充底色对比度不足：\(darkFieldRatio)")
        // 与正常深色输入文字（高亮白）保留清晰视觉层次区分
        XCTAssertLessThan(darkPlaceholder.relativeLuminance, 0.70, "深色占位符应与正常输入高亮文字保持明显层次区分")

        // 浅色态占位符对比度（相对窗口底色与浅灰搜索框填充底色均 ≥ 4.5:1）
        let lightPalette = ManagerColorTheme.light.palette(for: .light, active: true)
        let lightPlaceholder = try sRGBComponents(of: lightPalette.searchPlaceholderColor, appearance: .aqua)
        let lightWindowBg = try sRGBComponents(of: NSColor.windowBackgroundColor, appearance: .aqua)
        let lightFieldSurface = SRGB(r: 0.92, g: 0.92, b: 0.93, a: 1)

        let lightWindowRatio = lightPlaceholder.contrastRatio(against: lightWindowBg)
        let lightFieldRatio = lightPlaceholder.contrastRatio(against: lightFieldSurface)
        XCTAssertGreaterThanOrEqual(lightWindowRatio, 4.5, "浅色占位符相对窗口底色对比度不足：\(lightWindowRatio)")
        XCTAssertGreaterThanOrEqual(lightFieldRatio, 4.5, "浅色占位符相对浅色搜索框填充底色对比度不足：\(lightFieldRatio)")
        XCTAssertGreaterThan(lightPlaceholder.relativeLuminance, 0.05, "浅色占位符应与纯黑正常输入文字保持明显层次区分")

        // 验证 ProfileSearchField 实际写入 NSSearchField 的 placeholderAttributedString 携带高对比度语义色
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .large))
        let attributed = ProfileSearchField.makePlaceholderAttributedString(
            prompt: "Search profiles, notes…",
            font: font,
            color: darkPalette.searchPlaceholderColor
        )
        let fgColor = try XCTUnwrap(attributed.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
        let actual = try sRGBComponents(of: fgColor, appearance: .darkAqua)
        XCTAssertEqual(actual.r, darkPlaceholder.r, accuracy: 0.01)
        XCTAssertEqual(actual.g, darkPlaceholder.g, accuracy: 0.01)
        XCTAssertEqual(actual.b, darkPlaceholder.b, accuracy: 0.01)
    }

    // MARK: - Helpers

    private struct SRGB {
        let r: Double
        let g: Double
        let b: Double
        let a: Double

        /// Alpha Source-Over 合成到不透明底色上。
        func over(_ background: SRGB) -> SRGB {
            let alpha = min(1, max(0, a))
            return SRGB(
                r: r * alpha + background.r * (1 - alpha),
                g: g * alpha + background.g * (1 - alpha),
                b: b * alpha + background.b * (1 - alpha),
                a: 1
            )
        }

        /// WCAG 2.1 相对亮度公式。
        var relativeLuminance: Double {
            func linearize(_ channel: Double) -> Double {
                channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
        }

        /// WCAG 2.1 对比度公式：(L1 + 0.05) / (L2 + 0.05)。
        func contrastRatio(against background: SRGB) -> Double {
            let fg = a < 1 ? over(background) : self
            let l1 = max(fg.relativeLuminance, background.relativeLuminance)
            let l2 = min(fg.relativeLuminance, background.relativeLuminance)
            return (l1 + 0.05) / (l2 + 0.05)
        }
    }

    private func sRGBComponents(of color: Color, appearance: NSAppearance.Name) throws -> SRGB {
        try sRGBComponents(of: NSColor(color), appearance: appearance)
    }

    private func sRGBComponents(of color: NSColor, appearance: NSAppearance.Name) throws -> SRGB {
        let nsAppearance = try XCTUnwrap(NSAppearance(named: appearance))
        var resolved: NSColor?
        nsAppearance.performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB)
        }
        let srgb = try XCTUnwrap(resolved, "无法在 \(appearance.rawValue) 下解析 sRGB 颜色分量")
        return SRGB(
            r: Double(srgb.redComponent),
            g: Double(srgb.greenComponent),
            b: Double(srgb.blueComponent),
            a: Double(srgb.alphaComponent)
        )
    }

    private func loadLocalizationTable(language: String) throws -> [String: String] {
        let url = Self.repositoryRoot.appendingPathComponent("Resources/\(language).lproj/Localizable.strings")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        return try XCTUnwrap(plist as? [String: String])
    }

    private func containsHan(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FA1F:
                return true
            default:
                return false
            }
        }
    }
}
