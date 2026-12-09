import AppKit
import Carbon.HIToolbox
import CoreServices
import os
import ServiceManagement
import LaunchGridCore

// MARK: - Icons

/// Loads app icons off the main thread and keeps them rendered at grid size.
final class IconProvider: @unchecked Sendable {
    static let shared: IconProvider = {
        #if !APP_STORE
        // LAUNCHGRID_DEBUG_ICON_DELAY=secs: each icon takes that long to draw, so a scratch run
        // shows icons arriving while the grid is up (their placeholders fade into them).
        if Preferences.isScratch, let delay = ProcessInfo.processInfo.environment["LAUNCHGRID_DEBUG_ICON_DELAY"].flatMap(Double.init) {
            return IconProvider(beforeCaching: { _ in Thread.sleep(forTimeInterval: delay) })
        }
        // LAUNCHGRID_DEBUG_ICON_PLACEHOLDER=1: each icon's first draw is a blank placeholder, as
        // macOS hands out while it renders a newly chosen icon style, to see them come in after.
        if Preferences.isScratch, ProcessInfo.processInfo.environment["LAUNCHGRID_DEBUG_ICON_PLACEHOLDER"] != nil {
            let drawn = OSAllocatedUnfairLock(initialState: Set<String>())
            return IconProvider(source: { path in
                drawn.withLock { $0.insert(path).inserted } ? SendableImage(image: NSImage(size: NSSize(width: 128, height: 128)))
                    : SendableImage(image: NSWorkspace.shared.icon(forFile: path))
            })
        }
        #endif
        return IconProvider()
    }()
    /// Icons are rendered once at this pixel size and scaled down by SwiftUI.
    static let pixelSize = 256

    let cache = NSCache<NSString, NSImage>()
    let queue = DispatchQueue(label: "launchgrid.icons", qos: .userInitiated, attributes: .concurrent)
    /// Each cached icon's app version and render generation. A refresh invalidates older
    /// renders before drawing, so one already in flight cannot put a stale icon back.
    struct CacheState {
        var versions: [String: String] = [:]
        var generations: [String: UInt64] = [:]
    }
    let cacheState = OSAllocatedUnfairLock(initialState: CacheState())
    /// A test can hold an older draw just before it would enter the cache.
    let beforeCaching: @Sendable (String) -> Void
    let afterDrawing: @Sendable (String) -> Void
    /// Renders under way, so a prewarm and an icon view asking for the same path share one:
    /// each holds who's waiting for it.
    let inFlight = OSAllocatedUnfairLock(initialState: [String: [@Sendable (NSImage) -> Void]]())

    /// Where icons come from: macOS, or a test's stand-in.
    let source: @Sendable (String) -> SendableImage

    init(beforeCaching: @escaping @Sendable (String) -> Void = { _ in },
         afterDrawing: @escaping @Sendable (String) -> Void = { _ in },
         source: @escaping @Sendable (String) -> SendableImage = { SendableImage(image: NSWorkspace.shared.icon(forFile: $0)) }) {
        self.beforeCaching = beforeCaching
        self.afterDrawing = afterDrawing
        self.source = source
        cache.countLimit = 2000
        // Each icon is a 256 px RGBA bitmap (256 KB): about 1000 icons.
        cache.totalCostLimit = 256 << 20
    }

    func cached(_ path: String) -> NSImage? {
        cache.object(forKey: path as NSString)
    }

    /// Each drawn icon's most vivid colour, brightened, for the glow behind it on hover; nil
    /// for a grey one, or one not drawn yet.
    let tints = OSAllocatedUnfairLock(initialState: [String: Tint]())

    struct Tint: Equatable, Sendable {
        let red: Double, green: Double, blue: Double
    }

    func tint(_ path: String) -> Tint? {
        tints.withLock { $0[path] }
    }

    /// Called (on any thread) when icons drawn as placeholders were drawn again for real, so
    /// the views ask for them again.
    var onRedrawn: (@Sendable () -> Void)? {
        get { redrawState.withLock { $0.onRedrawn } }
        set { redrawState.withLock { $0.onRedrawn = newValue } }
    }

    struct RedrawState {
        /// Paths waiting to be drawn again, with how many tries they've had.
        var attempts: [String: Int] = [:]
        var onRedrawn: (@Sendable () -> Void)?
    }
    let redrawState = OSAllocatedUnfairLock(initialState: RedrawState())

    /// Waits before each new try, longer each time; then the placeholder stays until the next
    /// scan or Regenerate Icons.
    static let redrawDelays: [Double] = [0.4, 1, 2, 4, 8, 15]

    func scheduleRedraw(_ path: String) {
        let attempt: Int? = redrawState.withLock { state in
            let n = state.attempts[path, default: -1] + 1
            guard n < Self.redrawDelays.count else {
                state.attempts[path] = nil
                return nil
            }
            state.attempts[path] = n
            return n
        }
        guard let attempt else { return }
        queue.asyncAfter(deadline: .now() + Self.redrawDelays[attempt]) {
            let image = self.draw(path)
            guard let rep = image.representations.first as? NSBitmapImageRep, Self.looksDrawn(rep) else { return }
            let notify = self.redrawState.withLock { state -> (@Sendable () -> Void)? in
                state.attempts[path] = nil
                return state.onRedrawn
            }
            notify?()
        }
    }

    /// Whether a drawn icon has something in it: an app icon covers much of its square, a
    /// placeholder only its dashed outline.
    nonisolated static func looksDrawn(_ rep: NSBitmapImageRep) -> Bool {
        guard let data = rep.bitmapData, rep.samplesPerPixel == 4, rep.bitsPerSample == 8 else { return true }
        var solid = 0, total = 0
        for y in stride(from: 0, to: rep.pixelsHigh, by: 8) {
            for x in stride(from: 0, to: rep.pixelsWide, by: 8) {
                total += 1
                if data[y * rep.bytesPerRow + x * 4 + 3] > 128 { solid += 1 }
            }
        }
        return total == 0 || Double(solid) / Double(total) > 0.08
    }

    /// The icon style chosen in System Settings › Appearance (and its tint), which the icons
    /// macOS hands out follow: when it changes, icons drawn before are out of date.
    static var systemStyle: String {
        let d = UserDefaults.standard
        return "\(d.string(forKey: "AppleIconAppearanceTheme") ?? "")|\(d.string(forKey: "AppleIconAppearanceTintColor") ?? "")"
    }

    /// The colour an icon's saturated pixels share, weighted toward the most vivid, then made
    /// bright enough to glow on a dark background. nil when it's mostly grey.
    nonisolated static func tint(of rep: NSBitmapImageRep) -> Tint? {
        guard let data = rep.bitmapData, rep.samplesPerPixel == 4, rep.bitsPerSample == 8 else { return nil }
        let width = rep.pixelsWide, height = rep.pixelsHigh, row = rep.bytesPerRow
        var r = 0.0, g = 0.0, b = 0.0, weight = 0.0, opaque = 0.0
        // Every fourth pixel each way is plenty for an average.
        for y in stride(from: 0, to: height, by: 4) {
            for x in stride(from: 0, to: width, by: 4) {
                let p = data + y * row + x * 4
                let a = Double(p[3]) / 255
                guard a > 0.8 else { continue }
                opaque += 1
                // Premultiplied: undo it to read the colour.
                let pr = Double(p[0]) / 255 / a, pg = Double(p[1]) / 255 / a, pb = Double(p[2]) / 255 / a
                let hi = max(pr, pg, pb), lo = min(pr, pg, pb)
                guard hi > 0.15 else { continue }
                let sat = (hi - lo) / hi
                let w = sat * sat * hi
                r += pr * w; g += pg * w; b += pb * w; weight += w
            }
        }
        // Too little colour across the icon to call it anything but grey.
        guard opaque > 0, weight / opaque > 0.04 else { return nil }
        let color = NSColor(srgbRed: r / weight, green: g / weight, blue: b / weight, alpha: 1)
        var h: CGFloat = 0, sat: CGFloat = 0, v: CGFloat = 0, alpha: CGFloat = 0
        color.getHue(&h, saturation: &sat, brightness: &v, alpha: &alpha)
        let bright = NSColor(hue: h, saturation: min(sat, 0.85), brightness: max(v, 0.85), alpha: 1)
        guard let c = bright.usingColorSpace(.sRGB) else { return nil }
        return Tint(red: c.redComponent, green: c.greenComponent, blue: c.blueComponent)
    }

    func icon(_ path: String) async -> NSImage {
        if let hit = cached(path) { return hit }
        return await withCheckedContinuation { (cont: CheckedContinuation<SendableImage, Never>) in
            queue.async {
                self.render(path) { cont.resume(returning: SendableImage(image: $0)) }
            }
        }.image
    }

    /// Renders icons for the given paths in the background so the overlay opens instantly.
    func prewarm(_ paths: [String]) {
        let missing = paths.filter { cached($0) == nil }
        guard !missing.isEmpty else { return }
        queue.async { self.renderBlocking(missing) }
    }

    /// Renders icons for the given paths and returns once they're all cached. The rendering
    /// and its waits stay on the icon queue, off Swift's cooperative threads.
    func renderAll(_ paths: [String]) async {
        guard !paths.isEmpty else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async {
                self.renderBlocking(paths)
                cont.resume()
            }
        }
    }

    /// Only on `queue`: blocks until every path is rendered. Paths another render already has
    /// under way are waited for once, at the end, rather than each holding a thread.
    func renderBlocking(_ paths: [String]) {
        let done = DispatchGroup()
        DispatchQueue.concurrentPerform(iterations: paths.count) { i in
            done.enter()
            self.render(paths[i]) { _ in done.leave() }
        }
        done.wait()
    }

    /// "Regenerate Icons": draws every icon again, replacing each cached one as its new one is
    /// ready, so icons on screen never fall back to placeholders. Icons of other apps go.
    func regenerate(_ paths: [String]) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async {
                let keep = Set(paths)
                let rendering = self.inFlight.withLock { Set($0.keys) }
                self.cacheState.withLock { state in
                    let invalidated = keep.union(rendering).union(state.versions.keys.filter { !keep.contains($0) })
                    for path in invalidated {
                        state.generations[path, default: 0] &+= 1
                        state.versions[path] = nil
                        self.cache.removeObject(forKey: path as NSString)
                    }
                }
                let unique = Array(keep)
                DispatchQueue.concurrentPerform(iterations: unique.count) { i in _ = self.draw(unique[i]) }
                cont.resume()
            }
        }
    }

    /// Removes cached icons whose app changed on disk since they were rendered; returns their paths.
    /// The generic icon of an app that was missing when rendered goes stale once the app appears.
    func dropStale(_ paths: [String]) -> [String] {
        var stale: [String] = []
        for path in Set(paths) {
            guard let rendered = cacheState.withLock({ $0.versions[path] }), Self.version(path) != rendered else { continue }
            // A concurrent draw may have replaced the version since the disk check. In
            // that case its new icon must remain cached.
            let removed = cacheState.withLock { state in
                guard state.versions[path] == rendered else { return false }
                state.generations[path, default: 0] &+= 1
                state.versions[path] = nil
                cache.removeObject(forKey: path as NSString)
                return true
            }
            if removed { stale.append(path) }
        }
        return stale
    }

    /// Bundle versions and the icon resource's contents. Apps can replace their icon without
    /// changing Info.plist, especially during development. A missing resource gets its own
    /// fingerprint so adding it later also invalidates the generic icon.
    static func version(_ path: String) -> String {
        guard FileManager.default.fileExists(atPath: path) else { return "missing" }
        let info = NSDictionary(contentsOfFile: path + "/Contents/Info.plist")
        var parts = ["CFBundleShortVersionString", "CFBundleVersion", "CFBundleIconFile", "CFBundleIconName"]
            .map { info?[$0] as? String ?? "" }
        let resources = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("Contents/Resources")
        if let name = info?["CFBundleIconFile"] as? String, !name.isEmpty {
            let file = (name as NSString).lastPathComponent
            let icon = resources.appendingPathComponent((file as NSString).pathExtension.isEmpty ? file + ".icns" : file)
            parts.append("icon:\(fingerprint(icon).map(String.init) ?? "none")")
        }
        if let name = info?["CFBundleIconName"] as? String, !name.isEmpty {
            parts.append("assets:\(fingerprint(resources.appendingPathComponent("Assets.car")).map(String.init) ?? "none")")
        }
        return parts.joined(separator: "|")
    }

    /// The icon resource's size and bytes, without file timestamps (which would need a reason in
    /// the privacy manifest), and not `Data.hashValue`, which covers only the first 80 bytes on
    /// macOS 14's Foundation. Every scan checks every app on the grid, and asset catalogs run to
    /// megabytes each, so a large file is sampled: its start, its end and blocks spread between,
    /// about 450 KB however large it is. A rebuilt catalog differs in all of them.
    nonisolated static func fingerprint(_ url: URL) -> Int? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let block = 16 * 1024, edge = 128 * 1024, spread = 12
        var hasher = Hasher()
        do {
            let size = try handle.seekToEnd()
            hasher.combine(size)
            var ranges: [(offset: UInt64, count: Int)] = []
            if size <= UInt64(2 * edge + spread * block) {
                ranges = [(0, Int(size))]
            } else {
                ranges.append((0, edge))
                let middle = size - UInt64(2 * edge)
                for k in 0..<spread { ranges.append((UInt64(edge) + middle * UInt64(k) / UInt64(spread), block)) }
                ranges.append((size - UInt64(edge), edge))
            }
            for (offset, count) in ranges {
                try handle.seek(toOffset: offset)
                var left = count
                while left > 0, let data = try handle.read(upToCount: min(left, 64 * 1024)), !data.isEmpty {
                    data.withUnsafeBytes { hasher.combine(bytes: $0) }
                    left -= data.count
                }
            }
            return hasher.finalize()
        } catch {
            return nil
        }
    }

    /// Calls `done` with the icon: at once from the cache, else when it's drawn, by this call or
    /// by the render already under way for that path. Never blocks a thread waiting.
    func render(_ path: String, done: @escaping @Sendable (NSImage) -> Void) {
        if let hit = cached(path) { return done(hit) }
        let isOwner = inFlight.withLock { map in
            if map[path] != nil {
                map[path]?.append(done)
                return false
            }
            map[path] = [done]
            return true
        }
        guard isOwner else { return }
        // Cached before the waiters are taken, so a request in between finds it there.
        let image = draw(path)
        let waiting = inFlight.withLock { $0.removeValue(forKey: path) ?? [] }
        for waiter in waiting { waiter(image) }
    }

    func draw(_ path: String) -> NSImage {
        let generation = cacheState.withLock { $0.generations[path, default: 0] }
        let version = Self.version(path)
        let source = self.source(path).image
        let px = Self.pixelSize
        let size = NSSize(width: px / 2, height: px / 2)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return source }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        source.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: size)
        image.addRepresentation(rep)
        // macOS hands out a dashed placeholder while it renders an icon it hasn't yet (in a newly
        // chosen icon style, say): shown for now, and drawn again until the real one comes.
        if !Self.looksDrawn(rep) { scheduleRedraw(path) }
        let tint = Self.tint(of: rep)
        beforeCaching(path)
        let cost = rep.bytesPerRow * rep.pixelsHigh
        let current = cacheState.withLock { state -> Bool in
            guard state.generations[path, default: 0] == generation else { return false }
            cache.setObject(image, forKey: path as NSString, cost: cost)
            state.versions[path] = version
            return true
        }
        if current { tints.withLock { $0[path] = tint } }
        afterDrawing(path)
        return image
    }
}

struct SendableImage: @unchecked Sendable {
    let image: NSImage
}
