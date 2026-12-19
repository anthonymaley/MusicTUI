// tools/music/Sources/TUI/TUITheme.swift
import Foundation
import CoreGraphics
import ImageIO
#if canImport(Darwin)
import Darwin
#endif

/// 24-bit RGB color with strict 6-hex-digit parsing (`#RRGGBB` or `RRGGBB`).
struct ThemeRGB: Equatable {
    let r: UInt8
    let g: UInt8
    let b: UInt8

    init(r: UInt8, g: UInt8, b: UInt8) {
        self.r = r
        self.g = g
        self.b = b
    }

    init?(hex: String) {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard raw.count == 6,
              raw.unicodeScalars.allSatisfy({
                  ($0.value >= 0x30 && $0.value <= 0x39)
                      || ($0.value >= 0x41 && $0.value <= 0x46)
                      || ($0.value >= 0x61 && $0.value <= 0x66)
              }),
              let value = UInt32(raw, radix: 16) else { return nil }
        self.r = UInt8((value >> 16) & 0xFF)
        self.g = UInt8((value >> 8) & 0xFF)
        self.b = UInt8(value & 0xFF)
    }

    var hexString: String {
        String(format: "#%02X%02X%02X", r, g, b)
    }

    var ansiForeground: String {
        "\u{1B}[38;2;\(r);\(g);\(b)m"
    }
}

/// Built-in TUI color presets. `.default` preserves MusicTUI's exact original
/// ANSI codes on truecolor terminals (and ANSI-16 elsewhere); `.auto` derives
/// the accent dynamically from the playing cover art.
enum ThemePreset: String, CaseIterable, Equatable {
    case `default` = "default"
    case auto = "auto"
    case catppuccin = "catppuccin"
    case gruvbox = "gruvbox"
    case nord = "nord"
    case tokyoNight = "tokyo-night"

    var displayName: String {
        switch self {
        case .default:    return "Default"
        case .auto:       return "Auto (Artwork)"
        case .catppuccin: return "Catppuccin"
        case .gruvbox:    return "Gruvbox"
        case .nord:       return "Nord"
        case .tokyoNight: return "Tokyo Night"
        }
    }

    var next: ThemePreset {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .default }
        return all[(idx + 1) % all.count]
    }
}

/// Optional per-role hex color overrides from `~/.config/music/theme.json`.
struct ThemeOverrides: Equatable {
    var accent: ThemeRGB?
    var playing: ThemeRGB?
    var green: ThemeRGB?
    var warning: ThemeRGB?
    var error: ThemeRGB?
    var primary: ThemeRGB?

    static let none = ThemeOverrides()
}

/// User theme configuration stored in `~/.config/music/theme.json`.
struct ThemeConfig: Equatable {
    var preset: ThemePreset
    var overrides: ThemeOverrides

    static let `default` = ThemeConfig(preset: .default, overrides: .none)

    /// Strict-envelope JSON parser: returns nil if the bytes are not a JSON
    /// object so callers can distinguish malformed user files from missing ones
    /// and avoid overwriting corrupt config on Shift-T. Inside a valid object,
    /// unknown presets fall back to `.default` and malformed hex values are
    /// ignored individually.
    static func parseStrict(data: Data) -> ThemeConfig? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let presetName = (obj["preset"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let preset = presetName.flatMap(ThemePreset.init(rawValue:)) ?? .default

        func parseHex(_ key: String) -> ThemeRGB? {
            guard let s = obj[key] as? String else { return nil }
            return ThemeRGB(hex: s)
        }
        let overrides = ThemeOverrides(
            accent: parseHex("accent"),
            playing: parseHex("playing"),
            green: parseHex("green"),
            warning: parseHex("warning"),
            error: parseHex("error"),
            primary: parseHex("primary")
        )
        return ThemeConfig(preset: preset, overrides: overrides)
    }

    /// Lenient convenience parser that falls back to `.default` on corrupt JSON.
    static func parse(data: Data) -> ThemeConfig {
        parseStrict(data: data) ?? .default
    }

    func encodedJSON() -> Data? {
        var obj: [String: String] = ["preset": preset.rawValue]
        if let v = overrides.accent { obj["accent"] = v.hexString }
        if let v = overrides.playing { obj["playing"] = v.hexString }
        if let v = overrides.green { obj["green"] = v.hexString }
        if let v = overrides.warning { obj["warning"] = v.hexString }
        if let v = overrides.error { obj["error"] = v.hexString }
        if let v = overrides.primary { obj["primary"] = v.hexString }
        return try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
    }
}

/// Outcome of loading `theme.json` from disk. Distinguishing `.missing` from
/// `.malformed` ensures cycling themes with `T` never overwrites an unreadable
/// or corrupted user file on disk.
enum ThemeLoadResult: Equatable {
    case loaded(ThemeConfig)
    case missing
    case malformed

    var config: ThemeConfig {
        switch self {
        case .loaded(let cfg): return cfg
        case .missing, .malformed: return .default
        }
    }

    var canSafelyOverwrite: Bool {
        switch self {
        case .loaded, .missing: return true
        case .malformed: return false
        }
    }
}

/// Pure coordinator for Shift-T theme cycling: re-reads on-disk state so an
/// external edit that broke `theme.json` mid-session is never overwritten,
/// while newer external overrides on disk are preserved across the preset cycle.
func cycleThemeConfig(current: ThemeConfig, diskLoad: () -> ThemeLoadResult, trueColor: Bool,
                      save: (ThemeConfig) -> Bool) -> (next: ThemeConfig, toast: String, isError: Bool) {
    let onDisk = diskLoad()
    let overridesToKeep: ThemeOverrides
    switch onDisk {
    case .loaded(let diskCfg): overridesToKeep = diskCfg.overrides
    case .missing, .malformed: overridesToKeep = current.overrides
    }
    let next = ThemeConfig(preset: current.preset.next, overrides: overridesToKeep)
    let fallbackNote = (!trueColor && next.preset != .default) ? " (ANSI-16)" : ""
    guard onDisk.canSafelyOverwrite else {
        return (next, "Theme: \(next.preset.displayName)\(fallbackNote) (theme.json unreadable — not overwritten)", false)
    }
    let saved = save(next)
    let saveNote = saved ? "" : " (not saved)"
    return (next, "Theme: \(next.preset.displayName)\(fallbackNote)\(saveNote)", !saved)
}

/// Resolved ANSI escape sequences for each semantic color role in the TUI.
struct ThemePalette: Equatable {
    let accent: String     // mapped to ANSICode.cyan (tabs, borders, headers, DJ focus)
    let playing: String    // mapped to ANSICode.lime (playing marker, active pills)
    let green: String      // mapped to ANSICode.green (progress/volume bars, ok)
    let warning: String    // mapped to ANSICode.amber (non-error toasts, notices)
    let error: String      // mapped to ANSICode.red (error toasts, refusals)
    let primary: String    // mapped to ANSICode.brightWhite (primary list text)

    /// Exact historical ANSI constants used before themes existed (for truecolor terminals).
    static let `default` = ThemePalette(
        accent: "\u{1B}[36m",
        playing: "\u{1B}[92m",
        green: "\u{1B}[32m",
        warning: "\u{1B}[38;2;255;176;0m",
        error: "\u{1B}[31m",
        primary: "\u{1B}[97m"
    )
}

/// Detect whether the terminal supports 24-bit truecolor ANSI escapes (`\e[38;2;R;G;Bm`).
func supportsTrueColor(env: [String: String]) -> Bool {
    if let ct = env["COLORTERM"]?.lowercased(),
       ct.contains("truecolor") || ct.contains("24bit") {
        return true
    }
    if env["KITTY_WINDOW_ID"] != nil { return true }
    if let term = env["TERM"]?.lowercased(),
       term.contains("kitty") || term.contains("ghostty") || term.contains("direct") || term.contains("truecolor") {
        return true
    }
    if let prog = env["TERM_PROGRAM"] {
        let supported: Set<String> = ["iTerm.app", "WezTerm", "ghostty", "Alacritty", "Hyper", "vscode"]
        if supported.contains(prog) { return true }
    }
    return false
}

/// Resolve a `ThemeConfig` + optional artwork accent into concrete ANSI escapes.
/// Terminal capability (`trueColor`) is checked first so every preset — including
/// `.default` (whose historical amber is 24-bit) — emits strictly ANSI-16 codes
/// on non-truecolor terminals.
func resolveThemePalette(config: ThemeConfig, artworkAccent: ThemeRGB? = nil,
                         trueColor: Bool = true) -> ThemePalette {
    if !trueColor {
        switch config.preset {
        case .default, .auto:
            return ThemePalette(
                accent: "\u{1B}[36m",
                playing: "\u{1B}[92m",
                green: "\u{1B}[32m",
                warning: "\u{1B}[33m",
                error: "\u{1B}[31m",
                primary: "\u{1B}[97m"
            )
        case .catppuccin:
            return ThemePalette(
                accent: "\u{1B}[95m",
                playing: "\u{1B}[92m",
                green: "\u{1B}[32m",
                warning: "\u{1B}[33m",
                error: "\u{1B}[91m",
                primary: "\u{1B}[97m"
            )
        case .gruvbox:
            return ThemePalette(
                accent: "\u{1B}[33m",
                playing: "\u{1B}[92m",
                green: "\u{1B}[32m",
                warning: "\u{1B}[93m",
                error: "\u{1B}[91m",
                primary: "\u{1B}[37m"
            )
        case .nord:
            return ThemePalette(
                accent: "\u{1B}[96m",
                playing: "\u{1B}[32m",
                green: "\u{1B}[32m",
                warning: "\u{1B}[33m",
                error: "\u{1B}[31m",
                primary: "\u{1B}[97m"
            )
        case .tokyoNight:
            return ThemePalette(
                accent: "\u{1B}[94m",
                playing: "\u{1B}[92m",
                green: "\u{1B}[32m",
                warning: "\u{1B}[33m",
                error: "\u{1B}[91m",
                primary: "\u{1B}[97m"
            )
        }
    }

    var base: ThemePalette
    switch config.preset {
    case .default:
        base = .default
    case .auto:
        let accentCode = artworkAccent?.ansiForeground ?? ThemePalette.default.accent
        base = ThemePalette(
            accent: accentCode,
            playing: ThemePalette.default.playing,
            green: ThemePalette.default.green,
            warning: ThemePalette.default.warning,
            error: ThemePalette.default.error,
            primary: ThemePalette.default.primary
        )
    case .catppuccin: // Catppuccin Mocha
        base = ThemePalette(
            accent: ThemeRGB(r: 203, g: 166, b: 247).ansiForeground,   // #CBA6F7 Mauve
            playing: ThemeRGB(r: 166, g: 227, b: 161).ansiForeground,  // #A6E3A1 Green
            green: ThemeRGB(r: 148, g: 226, b: 213).ansiForeground,    // #94E2D5 Teal
            warning: ThemeRGB(r: 250, g: 179, b: 135).ansiForeground,  // #FAB387 Peach
            error: ThemeRGB(r: 243, g: 139, b: 168).ansiForeground,    // #F38BA8 Red
            primary: ThemeRGB(r: 205, g: 214, b: 244).ansiForeground   // #CDD6F4 Text
        )
    case .gruvbox: // Gruvbox Dark
        base = ThemePalette(
            accent: ThemeRGB(r: 131, g: 165, b: 152).ansiForeground,   // #83A598 Aqua
            playing: ThemeRGB(r: 184, g: 187, b: 38).ansiForeground,   // #B8BB26 Bright Green
            green: ThemeRGB(r: 152, g: 151, b: 26).ansiForeground,     // #98971A Green
            warning: ThemeRGB(r: 254, g: 128, b: 25).ansiForeground,   // #FE8019 Orange
            error: ThemeRGB(r: 251, g: 73, b: 52).ansiForeground,      // #FB4934 Red
            primary: ThemeRGB(r: 235, g: 219, b: 178).ansiForeground   // #EBDBB2 Fg
        )
    case .nord: // Nord
        base = ThemePalette(
            accent: ThemeRGB(r: 136, g: 192, b: 208).ansiForeground,   // #88C0D0 Frost
            playing: ThemeRGB(r: 163, g: 190, b: 140).ansiForeground,  // #A3BE8C Aurora Green
            green: ThemeRGB(r: 143, g: 188, b: 187).ansiForeground,    // #8FBCBB Frost Teal
            warning: ThemeRGB(r: 235, g: 203, b: 139).ansiForeground,  // #EBCB8B Yellow
            error: ThemeRGB(r: 191, g: 97, b: 106).ansiForeground,     // #BF616A Red
            primary: ThemeRGB(r: 236, g: 239, b: 244).ansiForeground   // #ECEFF4 Snow Storm
        )
    case .tokyoNight: // Tokyo Night
        base = ThemePalette(
            accent: ThemeRGB(r: 122, g: 162, b: 247).ansiForeground,   // #7AA2F7 Blue
            playing: ThemeRGB(r: 158, g: 206, b: 106).ansiForeground,  // #9ECE6A Green
            green: ThemeRGB(r: 115, g: 218, b: 202).ansiForeground,    // #73DACA Teal
            warning: ThemeRGB(r: 224, g: 175, b: 104).ansiForeground,  // #E0AF68 Amber
            error: ThemeRGB(r: 247, g: 118, b: 142).ansiForeground,    // #F7768E Red
            primary: ThemeRGB(r: 192, g: 202, b: 245).ansiForeground   // #C0CAF5 Fg
        )
    }

    let o = config.overrides
    return ThemePalette(
        accent: o.accent?.ansiForeground ?? base.accent,
        playing: o.playing?.ansiForeground ?? base.playing,
        green: o.green?.ansiForeground ?? base.green,
        warning: o.warning?.ansiForeground ?? base.warning,
        error: o.error?.ansiForeground ?? base.error,
        primary: o.primary?.ansiForeground ?? base.primary
    )
}

/// Thread-safe holder for the live TUI palette read by `ANSICode`.
/// Defaults to `.default` so all tests and non-TUI code observe the exact
/// original ANSI constants unless a theme is explicitly applied.
final class ActiveThemePalette: @unchecked Sendable {
    static let shared = ActiveThemePalette()
    private let lock = NSLock()
    private var palette: ThemePalette = .default

    var current: ThemePalette {
        lock.lock(); defer { lock.unlock() }
        return palette
    }

    func set(_ next: ThemePalette) {
        lock.lock(); defer { lock.unlock() }
        palette = next
    }

    func reset() {
        set(.default)
    }
}

/// Disk store for `~/.config/music/theme.json` (strictly mode `0600` in `0700` dir).
struct ThemeStore {
    let path: String

    static var defaultPath: String {
        NSHomeDirectory() + "/.config/music/theme.json"
    }

    static let live = ThemeStore(path: defaultPath)

    func loadResult() -> ThemeLoadResult {
        guard FileManager.default.fileExists(atPath: path) else { return .missing }
        guard let data = FileManager.default.contents(atPath: path),
              let parsed = ThemeConfig.parseStrict(data: data) else {
            return .malformed
        }
        return .loaded(parsed)
    }

    func load() -> ThemeConfig {
        loadResult().config
    }

    /// Atomically write `theme.json` created with mode `0600` from the outset,
    /// enforcing `0600` on the final destination even when replacing a permissive
    /// (`0644`) file. Returns `false` if writing or permission enforcement fails.
    @discardableResult
    func save(_ config: ThemeConfig) -> Bool {
        guard let data = config.encodedJSON() else { return false }
        let url = URL(fileURLWithPath: path)
        let dir = url.deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".theme-\(UUID().uuidString).tmp")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else { return false }
            let wroteAll: Bool = data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return true }
                var remaining = raw.count
                var offset = 0
                while remaining > 0 {
                    let n = Darwin.write(fd, base.advanced(by: offset), remaining)
                    if n <= 0 { return false }
                    offset += n
                    remaining -= n
                }
                return true
            }
            let chmodTmpOK = fchmod(fd, 0o600) == 0
            let closeOK = Darwin.close(fd) == 0
            guard wroteAll, chmodTmpOK, closeOK else {
                try? FileManager.default.removeItem(at: tmp)
                return false
            }
            // Atomic POSIX rename replaces an existing destination without
            // inheriting permissive metadata from the old file (already 0600
            // from O_CREAT + checked fchmod).
            guard Darwin.rename(tmp.path, url.path) == 0 else {
                try? FileManager.default.removeItem(at: tmp)
                return false
            }
            return true
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            return false
        }
    }
}

// MARK: - Dynamic Album-Art Accent Extraction (CoreGraphics + ImageIO)

/// Extract a vibrant, WCAG-readable accent color from encoded image bytes
/// (JPEG, PNG, etc.). Uses ImageIO bounded thumbnail decoding (max 64 px) so
/// large album covers never decode at full resolution on the render thread.
/// Returns nil on invalid data or purely grayscale/monochrome/transparent covers.
func extractArtworkAccentRGB(fromImageData data: Data) -> ThemeRGB? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    let thumbOpts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 64,
    ]
    // Strictly bounded thumbnail decode (never falls back to full-res decode).
    guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
        return nil
    }
    return extractArtworkAccentRGB(from: cgImage)
}

func extractArtworkAccentRGB(from cgImage: CGImage) -> ThemeRGB? {
    let size = 24
    let bytesPerPixel = 4
    let bytesPerRow = size * bytesPerPixel
    // Allocate a context-owned RGBA8 buffer (explicit big-endian byte order:
    // byte 0 = R, byte 1 = G, byte 2 = B, byte 3 = A) and extend `ctx` lifetime
    // explicitly across the entire pixel scan.
    let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(data: nil, width: size, height: size,
                              bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                              space: colorSpace, bitmapInfo: bitmapInfo),
          let rawPtr = ctx.data else {
        return nil
    }
    ctx.interpolationQuality = .low
    ctx.clear(CGRect(x: 0, y: 0, width: size, height: size))
    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))

    let pixelCount = size * size
    let bucketCount = 24
    var weightSum = [Double](repeating: 0, count: bucketCount)
    var rSum = [Double](repeating: 0, count: bucketCount)
    var gSum = [Double](repeating: 0, count: bucketCount)
    var bSum = [Double](repeating: 0, count: bucketCount)

    withExtendedLifetime(ctx) {
        let bytes = rawPtr.assumingMemoryBound(to: UInt8.self)
        for idx in 0..<pixelCount {
            let base = idx * 4
            let a = bytes[base + 3]
            guard a >= 128 else { continue }
            let alpha = Double(a) / 255.0
            let r = min(1.0, (Double(bytes[base]) / 255.0) / alpha)
            let g = min(1.0, (Double(bytes[base + 1]) / 255.0) / alpha)
            let b = min(1.0, (Double(bytes[base + 2]) / 255.0) / alpha)
            let (h, s, l) = rgbToHSL(r: r, g: g, b: b)
            // Skip near-gray, near-black, and near-white pixels.
            guard s >= 0.18, l >= 0.08, l <= 0.94 else { continue }
            let vibrancy = s * (1.0 - abs(2.0 * l - 1.0))
            let w = max(0.05, vibrancy)
            let bucket = min(bucketCount - 1, max(0, Int(h * Double(bucketCount))))
            weightSum[bucket] += w
            rSum[bucket] += r * w
            gSum[bucket] += g * w
            bSum[bucket] += b * w
        }
    }

    // Score each bucket across a circular 3-bucket neighborhood (b-1, b, b+1 mod 24)
    // so reds straddling the 0°/360° boundary reinforce each other instead of splitting.
    var bestBucket = -1
    var bestNeighborhoodWeight = 0.0
    for b in 0..<bucketCount {
        let prev = (b + bucketCount - 1) % bucketCount
        let next = (b + 1) % bucketCount
        let combined = weightSum[prev] * 0.5 + weightSum[b] + weightSum[next] * 0.5
        if combined > bestNeighborhoodWeight {
            bestNeighborhoodWeight = combined
            bestBucket = b
        }
    }
    guard bestBucket >= 0, bestNeighborhoodWeight > 0 else { return nil }

    let prev = (bestBucket + bucketCount - 1) % bucketCount
    let next = (bestBucket + 1) % bucketCount
    let totalW = weightSum[prev] + weightSum[bestBucket] + weightSum[next]
    guard totalW > 0 else { return nil }
    let avgR = (rSum[prev] + rSum[bestBucket] + rSum[next]) / totalW
    let avgG = (gSum[prev] + gSum[bestBucket] + gSum[next]) / totalW
    let avgB = (bSum[prev] + bSum[bestBucket] + bSum[next]) / totalW
    return clampAccentForDarkTerminal(r: avgR, g: avgG, b: avgB)
}

/// WCAG 2.1 relative luminance for normalized sRGB channels `[0, 1]`.
func relativeLuminance(r: Double, g: Double, b: Double) -> Double {
    func linearize(_ c: Double) -> Double {
        c <= 0.04045 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
}

/// WCAG 2.1 contrast ratio against a dark terminal reference background (`#1E1E1E`).
func darkTerminalContrastRatio(for rgb: ThemeRGB) -> Double {
    let fgL = relativeLuminance(r: Double(rgb.r) / 255.0,
                                g: Double(rgb.g) / 255.0,
                                b: Double(rgb.b) / 255.0)
    let bgL = relativeLuminance(r: 30.0 / 255.0, g: 30.0 / 255.0, b: 30.0 / 255.0)
    return (max(fgL, bgL) + 0.05) / (min(fgL, bgL) + 0.05)
}

/// Clamp a chromatic RGB color into a saturation/lightness band AND lift
/// lightness if needed until WCAG contrast against `#1E1E1E` reaches at least
/// `4.5:1` (handling deep saturated blues/purples that look dark at L=0.58).
func clampAccentForDarkTerminal(r: Double, g: Double, b: Double) -> ThemeRGB {
    let (h, s, l) = rgbToHSL(r: r, g: g, b: b)
    let clampedS = min(max(s, 0.48), 0.88)
    var candidateL = min(max(l, 0.58), 0.78)

    func toRGB(_ lVal: Double) -> ThemeRGB {
        let (outR, outG, outB) = hslToRGB(h: h, s: clampedS, l: lVal)
        return ThemeRGB(
            r: UInt8(round(min(max(outR, 0), 1) * 255)),
            g: UInt8(round(min(max(outG, 0), 1) * 255)),
            b: UInt8(round(min(max(outB, 0), 1) * 255))
        )
    }

    var candidate = toRGB(candidateL)
    while darkTerminalContrastRatio(for: candidate) < 4.5 && candidateL < 0.90 {
        candidateL = min(0.90, candidateL + 0.02)
        candidate = toRGB(candidateL)
    }
    return candidate
}

func rgbToHSL(r: Double, g: Double, b: Double) -> (h: Double, s: Double, l: Double) {
    let maxV = max(r, max(g, b))
    let minV = min(r, min(g, b))
    let l = (maxV + minV) / 2.0
    let delta = maxV - minV
    guard delta > 1e-6 else { return (0, 0, l) }
    let s = delta / (1.0 - abs(2.0 * l - 1.0))
    var h: Double
    if maxV == r {
        h = ((g - b) / delta).truncatingRemainder(dividingBy: 6.0)
    } else if maxV == g {
        h = (b - r) / delta + 2.0
    } else {
        h = (r - g) / delta + 4.0
    }
    h /= 6.0
    if h < 0 { h += 1.0 }
    return (h, min(max(s, 0), 1), l)
}

func hslToRGB(h: Double, s: Double, l: Double) -> (r: Double, g: Double, b: Double) {
    let c = (1.0 - abs(2.0 * l - 1.0)) * s
    let hp = h * 6.0
    let x = c * (1.0 - abs(hp.truncatingRemainder(dividingBy: 2.0) - 1.0))
    let (r1, g1, b1): (Double, Double, Double)
    switch hp {
    case 0..<1: (r1, g1, b1) = (c, x, 0)
    case 1..<2: (r1, g1, b1) = (x, c, 0)
    case 2..<3: (r1, g1, b1) = (0, c, x)
    case 3..<4: (r1, g1, b1) = (0, x, c)
    case 4..<5: (r1, g1, b1) = (x, 0, c)
    default:    (r1, g1, b1) = (c, 0, x)
    }
    let m = l - c / 2.0
    return (r1 + m, g1 + m, b1 + m)
}

/// Caches the extracted artwork accent keyed by content hash (`kittyImageID`)
/// so equal-size, same-mtime overwrites at the same path always invalidate
/// immediately and transient read failures are never cached.
/// Thread-confined to the shell render loop.
final class ArtworkAccentCache {
    private var lastPath: String?
    private var lastHash: UInt32?
    private var lastAccent: ThemeRGB?

    func accent(forPath path: String?) -> ThemeRGB? {
        guard let path, !path.isEmpty else {
            lastPath = nil; lastHash = nil; lastAccent = nil
            return nil
        }
        // Transient read failures return nil without poisoning the cache.
        guard let data = FileManager.default.contents(atPath: path), !data.isEmpty else {
            return nil
        }
        let hash = kittyImageID(forBytes: data)
        if path == lastPath && hash == lastHash {
            return lastAccent
        }
        let extracted = extractArtworkAccentRGB(fromImageData: data)
        lastPath = path
        lastHash = hash
        lastAccent = extracted
        return extracted
    }
}
