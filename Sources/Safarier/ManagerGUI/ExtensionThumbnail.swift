import AppKit
import ImageIO
import SwiftUI
import SafarierCore

/// 扩展 32×32 缩略图异步降采样内存缓存（上限 64 项图像缓存、128 项已安装图标路径缓存，避免主线程解码大图与无限增长）。
@MainActor
final class ExtensionIconCache {
    static let shared = ExtensionIconCache()
    static let maxInstalledIconEntries = 128

    private let imageCache: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        cache.countLimit = 64
        return cache
    }()

    /// 记录已安装扩展目录对应的图标 URL 解析结果（`nil` 表示已解析但无图标，避免重复读盘）。
    private var installedIconURLs: [UUID: URL?] = [:]
    private var installedIconOrder: [UUID] = []

    var installedIconEntryCount: Int {
        installedIconURLs.count
    }

    func cachedImage(for url: URL) -> NSImage? {
        imageCache.object(forKey: url as NSURL)
    }

    func thumbnail(for url: URL, pointSize: CGFloat = 32) async -> NSImage? {
        if let cached = imageCache.object(forKey: url as NSURL) {
            return cached
        }
        let maxPixelSize = max(32, Int((pointSize * 2).rounded()))
        let loaded = await Task.detached(priority: .utility) { () -> NSImage? in
            Self.decodeDownsampledImage(at: url, pointSize: pointSize, maxPixelSize: maxPixelSize)
        }.value
        if let loaded {
            imageCache.setObject(loaded, forKey: url as NSURL)
        }
        return loaded
    }

    func thumbnail(forInstalledExtension id: UUID, resourceRoot: URL, pointSize: CGFloat = 32) async -> NSImage? {
        let iconURL: URL?
        if let cachedEntry = installedIconURLs[id] {
            iconURL = cachedEntry
        } else {
            let resolved = await Task.detached(priority: .utility) { () -> URL? in
                WebExtensionManifest.resolveBestIconURL(in: resourceRoot)
            }.value
            cacheInstalledIconURL(resolved, for: id)
            iconURL = resolved
        }
        guard let iconURL else { return nil }
        return await thumbnail(for: iconURL, pointSize: pointSize)
    }

    func invalidateInstalledIcon(for id: UUID) {
        if let entry = installedIconURLs.removeValue(forKey: id), let url = entry {
            imageCache.removeObject(forKey: url as NSURL)
        }
        installedIconOrder.removeAll { $0 == id }
    }

    private func cacheInstalledIconURL(_ url: URL?, for id: UUID) {
        if installedIconURLs[id] == nil {
            installedIconOrder.append(id)
        }
        installedIconURLs[id] = url
        while installedIconOrder.count > Self.maxInstalledIconEntries {
            let evicted = installedIconOrder.removeFirst()
            if let entry = installedIconURLs.removeValue(forKey: evicted), let evictedURL = entry {
                imageCache.removeObject(forKey: evictedURL as NSURL)
            }
        }
    }

    private nonisolated static func decodeDownsampledImage(at url: URL, pointSize: CGFloat, maxPixelSize: Int) -> NSImage? {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
        ]
        if let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary) {
            let thumbnailOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) {
                return NSImage(cgImage: cgImage, size: NSSize(width: pointSize, height: pointSize))
            }
        }
        // 回退支持 SVG 等非位图格式，同样在后台线程加载。
        guard let fallback = NSImage(contentsOf: url) else { return nil }
        fallback.size = NSSize(width: pointSize, height: pointSize)
        return fallback
    }
}

/// 异步降采样扩展图标槽位（32×32），无本地图标时平滑回退到 SF Symbols。
struct ExtensionThumbnailView: View {
    let iconURL: URL?
    let installedRecordID: UUID?
    let installedResourceRoot: URL?
    let version: String
    var isActive = false
    var size: CGFloat = 32

    @Environment(\.managerAppearancePalette) private var palette
    @State private var image: NSImage?

    init(iconURL: URL?, isActive: Bool = false, size: CGFloat = 32) {
        self.iconURL = iconURL
        self.installedRecordID = nil
        self.installedResourceRoot = nil
        self.version = ""
        self.isActive = isActive
        self.size = size
    }

    init(recordID: UUID, resourceRoot: URL, version: String = "", isActive: Bool = false, size: CGFloat = 32) {
        self.iconURL = nil
        self.installedRecordID = recordID
        self.installedResourceRoot = resourceRoot
        self.version = version
        self.isActive = isActive
        self.size = size
    }

    private var taskKey: String {
        if let iconURL { return "url:\(iconURL.path)" }
        if let installedRecordID { return "id:\(installedRecordID.uuidString):\(version)" }
        return "none"
    }

    var body: some View {
        Group {
            if let displayImage = image ?? iconURL.flatMap({ ExtensionIconCache.shared.cachedImage(for: $0) }) {
                Image(nsImage: displayImage)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
            } else {
                Image(systemName: isActive ? "puzzlepiece.extension.fill" : "puzzlepiece.extension")
                    .font(.system(size: size * 0.46, weight: .medium))
                    .foregroundStyle(isActive ? palette.accentColor : palette.secondaryText)
                    .frame(width: size, height: size)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(isActive ? palette.accentColor.opacity(0.14) : palette.cardSecondaryBackground)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(palette.borderColor, lineWidth: 0.75)
                    )
            }
        }
        .accessibilityHidden(true)
        .task(id: taskKey) {
            if let iconURL {
                image = await ExtensionIconCache.shared.thumbnail(for: iconURL, pointSize: size)
            } else if let installedRecordID, let installedResourceRoot {
                image = await ExtensionIconCache.shared.thumbnail(
                    forInstalledExtension: installedRecordID,
                    resourceRoot: installedResourceRoot,
                    pointSize: size
                )
            } else {
                image = nil
            }
        }
    }
}
