import AppKit
import SwiftUI
import LaunchGridCore

/// An action's icon, the size of an app's: its SF Symbol or emoji on a rounded square, or
/// the picture chosen for it, loaded off the main thread and cached as app icons are.
struct ActionTile: View {
    let action: Action
    let size: CGFloat

    var body: some View {
        Group {
            if let pane = SettingsPane.pane(for: action.id) {
                SettingsPaneGlyph(pane: pane, size: size)
            } else if case .image(let path) = action.icon {
                ActionPicture(path: path, size: size, fallback: action.kind.defaultIcon)
            } else {
                ActionGlyph(icon: action.icon, size: size, hue: ActionTile.hue(for: action.id))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    /// A steady hue per action, so tiles side by side tell apart (not `hashValue`, which
    /// changes from launch to launch).
    static func hue(for id: UUID) -> Double {
        let bytes = withUnsafeBytes(of: id.uuid) { Array($0) }
        return Double(bytes.reduce(0) { ($0 &* 31 &+ Int($1)) % 360 }) / 360
    }
}

/// A symbol or an emoji on a rounded square shaped like an app icon's.
struct ActionGlyph: View {
    @Environment(\.colorSchemeContrast) var contrast
    let icon: ActionIcon
    let size: CGFloat
    let hue: Double

    var body: some View {
        // Inset like the artwork of a macOS app icon, which leaves a margin inside its frame.
        let side = size * 0.82
        ZStack {
            RoundedRectangle(cornerRadius: side * 0.225, style: .continuous)
                .fill(LinearGradient(colors: [Color(hue: hue, saturation: 0.55, brightness: 0.82),
                                              Color(hue: hue, saturation: 0.7, brightness: 0.55)],
                                     startPoint: .top, endPoint: .bottom))
                .overlay(RoundedRectangle(cornerRadius: side * 0.225, style: .continuous)
                    .strokeBorder(.white.opacity(contrast == .increased ? 0.6 : 0.18), lineWidth: 1))
                .shadow(color: .black.opacity(0.25), radius: size * 0.03, y: size * 0.015)
            switch icon {
            case .symbol(let name):
                Image(systemName: NSImage(systemSymbolName: name, accessibilityDescription: nil) == nil ? "questionmark" : name)
                    .resizable()
                    .scaledToFit()
                    .fontWeight(.medium)
                    .foregroundStyle(.white)
                    .frame(width: side * 0.52, height: side * 0.52)
            case .emoji(let value):
                Text(verbatim: value)
                    .font(.system(size: side * 0.58))
                    .minimumScaleFactor(0.3)
                    .lineLimit(1)
            case .image:
                EmptyView()
            }
        }
        .frame(width: side, height: side)
    }
}

/// The picture chosen as an action's icon. Until it loads, or when it can't be read, the
/// action's default symbol stands in.
struct ActionPicture: View {
    let path: String
    let size: CGFloat
    let fallback: ActionIcon
    @State var loaded: NSImage?

    var body: some View {
        Group {
            if let image = ActionPictureCache.shared.cached(path) ?? loaded {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
            } else {
                ActionGlyph(icon: fallback, size: size, hue: 0.6)
            }
        }
        .task(id: path) {
            let image = await ActionPictureCache.shared.image(path)
            guard !Task.isCancelled else { return }
            if image !== loaded { loaded = image }
        }
    }
}

/// Pictures chosen as action icons, read off the main thread, scaled down once and kept.
@MainActor
final class ActionPictureCache {
    static let shared = ActionPictureCache()
    let cache = NSCache<NSString, NSImage>()

    func cached(_ path: String) -> NSImage? { cache.object(forKey: path as NSString) }

    func image(_ path: String) async -> NSImage? {
        if let image = cached(path) { return image }
        // Through its bookmark in the sandbox, whose access is in use.
        let url = FileAccess.url(for: path)
        let pixels = IconProvider.pixelSize
        let image = await Disk.run { () -> SendableImage? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: pixels,
                  ] as CFDictionary) else { return nil }
            return SendableImage(image: NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
        }?.image
        if let image { cache.setObject(image, forKey: path as NSString) }
        return image
    }
}
