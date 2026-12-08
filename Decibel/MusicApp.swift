import AppKit

/// The app a click on "Not playing" opens: Spotify if it's there, otherwise Music, or the user's pick.
@MainActor
enum MusicApp {
    static let key = "musicApp"
    /// Offered in Settings when installed; any other app can be picked with Other….
    static let known = ["com.spotify.client", "com.apple.Music", "com.tidal.desktop", "com.amazon.music",
                        "com.deezer.deezer-desktop", "com.apple.podcasts"]

    static func url(_ id: String) -> URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) }

    /// The saved pick while it's still installed; otherwise Spotify, then Music.
    static func resolve(_ saved: String?) -> String {
        if let saved, url(saved) != nil { return saved }
        return url("com.spotify.client") != nil ? "com.spotify.client" : "com.apple.Music"
    }

    static func name(_ id: String) -> String {
        guard let url = url(id) else { return id == "com.spotify.client" ? "Spotify" : "Music" }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    static func icon(_ id: String, size: CGFloat) -> NSImage? {
        guard let url = url(id) else { return nil }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        image.size = NSSize(width: size, height: size)
        return image
    }

    private static var monoCache: [String: NSImage] = [:]

    /// The app's logo in white on clear, to tint like a symbol: what stands out from the icon's background
    /// is kept (Spotify's green circle, Music's red note), the background drops away.
    static func monoIcon(_ id: String) -> NSImage? {
        if let cached = monoCache[id] { return cached }
        guard let url = url(id) else { return nil }
        let side = 128
        let source = NSWorkspace.shared.icon(forFile: url.path)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: side * 4, bitsPerPixel: 32),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        source.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        guard let px = rep.bitmapData else { return nil }
        func colour(_ i: Int) -> (Double, Double, Double, Double) {
            let p = px + i * 4
            let alpha = Double(p[3]) / 255
            guard alpha > 0 else { return (0, 0, 0, 0) }
            // Premultiplied: back to the colour.
            return (Double(p[0]) / 255 / alpha, Double(p[1]) / 255 / alpha, Double(p[2]) / 255 / alpha, alpha)
        }
        // The icon's background, from just inside its four corners.
        let corners = [(0.22, 0.22), (0.78, 0.22), (0.22, 0.78), (0.78, 0.78)].map {
            colour(Int($0.1 * Double(side)) * side + Int($0.0 * Double(side)))
        }
        let bg = corners.reduce((0.0, 0.0, 0.0)) { ($0.0 + $1.0 / 4, $0.1 + $1.1 / 4, $0.2 + $1.2 / 4) }
        var out = [UInt8](repeating: 0, count: side * side)
        // The tile's own edge (its rim and shine) is background too: only the middle holds the logo.
        let inset = Int(Double(side) * 0.17)
        for i in 0..<(side * side) {
            let x = i % side, y = i / side
            guard x >= inset, x < side - inset, y >= inset, y < side - inset else { continue }
            let (r, g, b, alpha) = colour(i)
            // Kept as much as it stands out from the background: the logo, not the tile it sits on.
            let distance = ((r - bg.0) * (r - bg.0) + (g - bg.1) * (g - bg.1) + (b - bg.2) * (b - bg.2)).squareRoot() / 3.0.squareRoot()
            out[i] = UInt8(min(1, max(0, (distance - 0.18) / 0.17)) * alpha * 255)
        }
        for i in 0..<(side * side) {
            let p = px + i * 4
            p[0] = out[i]; p[1] = out[i]; p[2] = out[i]; p[3] = out[i]
        }
        // Cropped to the logo itself (square), so it fills its spot like a symbol does.
        var minX = side, minY = side, maxX = -1, maxY = -1
        for y in 0..<side { for x in 0..<side where out[y * side + x] > 40 {
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
        } }
        guard maxX >= minX, let full = rep.cgImage else { return nil }
        let length = max(maxX - minX, maxY - minY) + 1
        let crop = CGRect(x: max(0, (minX + maxX + 1 - length) / 2), y: max(0, (minY + maxY + 1 - length) / 2),
                          width: length, height: length).intersection(CGRect(x: 0, y: 0, width: side, height: side))
        guard let logo = full.cropping(to: crop) else { return nil }
        let image = NSImage(cgImage: logo, size: NSSize(width: crop.width, height: crop.height))
        image.isTemplate = true
        monoCache[id] = image
        return image
    }

    static func open(_ id: String) {
        guard let url = url(id) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }
}
