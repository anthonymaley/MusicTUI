// tools/music/Tests/MusicTests/TUIThemeTests.swift
import XCTest
import CoreGraphics
import ImageIO
#if canImport(Darwin)
import Darwin
#endif
@testable import music

final class TUIThemeTests: XCTestCase {

    private var savedPalette: ThemePalette = .default

    override func setUp() {
        super.setUp()
        savedPalette = ActiveThemePalette.shared.current
    }

    override func tearDown() {
        ActiveThemePalette.shared.set(savedPalette)
        super.tearDown()
    }

    // MARK: - Memory-safe PNG test fixtures (context-owned buffer + independent channel fixtures)

    /// Build a PNG using a context-owned RGBA buffer (no implicitly scoped Swift array pointer).
    private func makePNG(size: Int = 16, fill: (_ x: Int, _ y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8)) -> Data {
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(data: nil, width: size, height: size,
                            bitsPerComponent: 8, bytesPerRow: size * 4,
                            space: cs, bitmapInfo: bitmapInfo)!
        let img: CGImage = withExtendedLifetime(ctx) {
            let bytes = ctx.data!.assumingMemoryBound(to: UInt8.self)
            for y in 0..<size {
                for x in 0..<size {
                    let p = fill(x, y)
                    let i = (y * size + x) * 4
                    let af = Double(p.a) / 255.0
                    bytes[i] = UInt8(round(Double(p.r) * af))
                    bytes[i + 1] = UInt8(round(Double(p.g) * af))
                    bytes[i + 2] = UInt8(round(Double(p.b) * af))
                    bytes[i + 3] = p.a
                }
            }
            return ctx.makeImage()!
        }
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, img, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    private func makeSolidPNG(r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255, size: Int = 16) -> Data {
        makePNG(size: size) { _, _ in (r, g, b, a) }
    }

    /// Independently encoded PNG using CoreGraphics fillColor (RGB space, noneSkipLast)
    /// rather than raw byte writes, verifying channel order end-to-end.
    private func makeIndependentColorPNG(r: CGFloat, g: CGFloat, b: CGFloat, size: Int = 16) -> Data {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(data: nil, width: size, height: size,
                            bitsPerComponent: 8, bytesPerRow: size * 4,
                            space: cs,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(colorSpace: cs, components: [r, g, b, 1.0])!)
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        let img = ctx.makeImage()!
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, img, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    /// Grayscale-colorspace PNG (1 byte per pixel).
    private func makeGrayscalePNG(gray: UInt8, size: Int = 16) -> Data {
        let cs = CGColorSpaceCreateDeviceGray()
        let ctx = CGContext(data: nil, width: size, height: size,
                            bitsPerComponent: 8, bytesPerRow: size,
                            space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        let img: CGImage = withExtendedLifetime(ctx) {
            memset(ctx.data!, Int32(gray), size * size)
            return ctx.makeImage()!
        }
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, img, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    // MARK: - Hex parsing & ThemeConfig

    func testThemeRGBStrictHexParsingRejectsSignAndMalformedInputs() {
        XCTAssertEqual(ThemeRGB(hex: "#CBA6F7"), ThemeRGB(r: 203, g: 166, b: 247))
        XCTAssertEqual(ThemeRGB(hex: "7aa2f7"), ThemeRGB(r: 122, g: 162, b: 247))
        XCTAssertEqual(ThemeRGB(hex: "  #00ff88 \n"), ThemeRGB(r: 0, g: 255, b: 136))
        XCTAssertEqual(ThemeRGB(r: 10, g: 20, b: 255).hexString, "#0A14FF")
        XCTAssertEqual(ThemeRGB(r: 10, g: 20, b: 255).ansiForeground, "\u{1B}[38;2;10;20;255m")

        for bad in ["", "#", "#FFF", "+12345", "#+12345", "-12345", "#12345", "#1234567", "#GGGGGG", "not-a-color"] {
            XCTAssertNil(ThemeRGB(hex: bad), "expected nil for '\(bad)'")
        }
    }

    func testThemeConfigParsingDistinguishesMalformedFromValid() {
        let valid = Data(##"{"preset":"catppuccin","accent":"#FF8800","error":"badhex"}"##.utf8)
        let parsed = ThemeConfig.parseStrict(data: valid)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.preset, .catppuccin)
        XCTAssertEqual(parsed?.overrides.accent, ThemeRGB(r: 255, g: 136, b: 0))
        XCTAssertNil(parsed?.overrides.error)

        let unknown = Data(##"{"preset":"solarized-bogus","primary":"#EEEEEE"}"##.utf8)
        let parsedUnknown = ThemeConfig.parseStrict(data: unknown)
        XCTAssertEqual(parsedUnknown?.preset, .default)
        XCTAssertEqual(parsedUnknown?.overrides.primary, ThemeRGB(r: 238, g: 238, b: 238))

        XCTAssertNil(ThemeConfig.parseStrict(data: Data("{broken".utf8)))
        XCTAssertNil(ThemeConfig.parseStrict(data: Data("[]".utf8)))
        XCTAssertEqual(ThemeConfig.parse(data: Data("{broken".utf8)), .default)
    }

    func testPresetCyclingPreservesCustomOverridesAndProtectsMalformedFile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("musictui-cycle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let filePath = dir.appendingPathComponent("theme.json").path
        let store = ThemeStore(path: filePath)

        // 1) Cycling through EVERY preset preserves custom overrides across saves and reloads.
        let custom = ThemeOverrides(accent: ThemeRGB(r: 255, g: 120, b: 40),
                                    error: ThemeRGB(r: 240, g: 80, b: 90))
        var config = ThemeConfig(preset: .default, overrides: custom)
        XCTAssertTrue(store.save(config))
        for _ in 0..<ThemePreset.allCases.count {
            let res = cycleThemeConfig(current: config, diskLoad: { store.loadResult() },
                                       trueColor: true, save: { store.save($0) })
            XCTAssertFalse(res.isError)
            config = res.next
            XCTAssertEqual(config.overrides, custom)
            XCTAssertEqual(store.load(), config)
        }
        XCTAssertEqual(config.preset, .default)
        XCTAssertEqual(config.overrides, custom)

        // 2) External edit corrupts theme.json mid-session -> Shift-T re-reads disk and refuses to overwrite!
        let corrupt = "{not valid json"
        try corrupt.write(toFile: filePath, atomically: true, encoding: .utf8)
        XCTAssertEqual(store.loadResult(), .malformed)

        var saveCalled = false
        let cycled = cycleThemeConfig(current: config, diskLoad: { store.loadResult() },
                                      trueColor: true, save: { _ in saveCalled = true; return true })
        XCTAssertFalse(saveCalled, "must not overwrite malformed user theme.json even if valid at startup")
        XCTAssertEqual(cycled.next.preset, .auto)
        XCTAssertTrue(cycled.toast.contains("not overwritten"))
        XCTAssertEqual(try String(contentsOfFile: filePath, encoding: .utf8), corrupt)

        // 3) External edit repairs theme.json with a new override -> Shift-T picks up and preserves it!
        let repaired = ThemeConfig(preset: .default, overrides: ThemeOverrides(green: ThemeRGB(r: 10, g: 220, b: 120)))
        XCTAssertTrue(store.save(repaired))
        let afterRepair = cycleThemeConfig(current: config, diskLoad: { store.loadResult() },
                                           trueColor: true, save: { store.save($0) })
        XCTAssertFalse(afterRepair.isError)
        XCTAssertEqual(afterRepair.next.overrides.green, ThemeRGB(r: 10, g: 220, b: 120))
        XCTAssertEqual(store.load().overrides.green, ThemeRGB(r: 10, g: 220, b: 120))
    }

    func testThemeStoreEnforces0600WhenReplacingPermissive0644File() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("musictui-perms-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let filePath = dir.appendingPathComponent("theme.json").path
        try "{}".write(toFile: filePath, atomically: true, encoding: .utf8)
        XCTAssertEqual(Darwin.chmod(filePath, 0o644), 0)

        let store = ThemeStore(path: filePath)
        XCTAssertTrue(store.save(ThemeConfig(preset: .nord, overrides: .none)))
        let attrs = try FileManager.default.attributesOfItem(atPath: filePath)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600, "overwriting a 0644 file must result in 0600 permissions")
    }

    // MARK: - Truecolor detection & ANSI-16 fallback (ALL presets including .default)

    func testSupportsTrueColorDetection() {
        XCTAssertTrue(supportsTrueColor(env: ["COLORTERM": "truecolor"]))
        XCTAssertTrue(supportsTrueColor(env: ["COLORTERM": "24bit"]))
        XCTAssertTrue(supportsTrueColor(env: ["KITTY_WINDOW_ID": "1"]))
        XCTAssertTrue(supportsTrueColor(env: ["TERM": "xterm-ghostty"]))
        XCTAssertTrue(supportsTrueColor(env: ["TERM_PROGRAM": "iTerm.app"]))
        XCTAssertTrue(supportsTrueColor(env: ["TERM_PROGRAM": "WezTerm"]))
        XCTAssertFalse(supportsTrueColor(env: ["TERM_PROGRAM": "Apple_Terminal", "TERM": "xterm-256color"]))
        XCTAssertFalse(supportsTrueColor(env: [:]))
    }

    func testDefaultPaletteTrueColorPreservesHistoricalConstants() {
        let p = resolveThemePalette(config: .default, trueColor: true)
        XCTAssertEqual(p.accent, "\u{1B}[36m")
        XCTAssertEqual(p.playing, "\u{1B}[92m")
        XCTAssertEqual(p.green, "\u{1B}[32m")
        XCTAssertEqual(p.warning, "\u{1B}[38;2;255;176;0m")
        XCTAssertEqual(p.error, "\u{1B}[31m")
        XCTAssertEqual(p.primary, "\u{1B}[97m")
    }

    func testNonTrueColorFallbackNeverEmits24BitEscapesForAnyPresetIncludingDefaultAndOverrides() {
        let override = ThemeOverrides(accent: ThemeRGB(r: 255, g: 12, b: 99),
                                      warning: ThemeRGB(r: 255, g: 200, b: 0))
        for preset in ThemePreset.allCases {
            for ov in [ThemeOverrides.none, override] {
                let p = resolveThemePalette(config: ThemeConfig(preset: preset, overrides: ov),
                                            artworkAccent: ThemeRGB(r: 200, g: 80, b: 240),
                                            trueColor: false)
                for code in [p.accent, p.playing, p.green, p.warning, p.error, p.primary] {
                    XCTAssertFalse(code.contains("38;2;"),
                                   "24-bit escape leaked on ANSI-16 fallback for \(preset) overrides=\(ov): \(code)")
                }
            }
        }
    }

    // MARK: - Artwork accent extraction, WCAG contrast & hue wraparound

    func testIndependentChannelOrderAndWCAGContrastForBluePurpleDarkAndLightCovers() {
        let samples: [(name: String, r: CGFloat, g: CGFloat, b: CGFloat, check: (ThemeRGB) -> Bool)] = [
            ("pure saturated blue", 0.05, 0.08, 0.95, { $0.b > $0.r && $0.b > $0.g }),
            ("deep purple",         0.38, 0.05, 0.58, { $0.b >= $0.g && $0.r > $0.g }),
            ("dark navy",           0.04, 0.08, 0.22, { $0.b > $0.r }),
            ("vibrant red",         0.86, 0.14, 0.16, { $0.r > $0.g && $0.r > $0.b }),
            ("light pastel green",  0.72, 0.92, 0.74, { $0.g > $0.r && $0.g > $0.b }),
        ]
        for s in samples {
            let png = makeIndependentColorPNG(r: s.r, g: s.g, b: s.b)
            guard let rgb = extractArtworkAccentRGB(fromImageData: png) else {
                XCTFail("expected accent for \(s.name)")
                continue
            }
            let ratio = darkTerminalContrastRatio(for: rgb)
            XCTAssertGreaterThanOrEqual(ratio, 4.5,
                                        "\(s.name) produced \(rgb.hexString) with low contrast \(ratio):1")
            XCTAssertTrue(s.check(rgb), "\(s.name) lost dominant hue: got \(rgb.hexString)")
        }
    }

    func testRedBoundaryWraparoundCombines355And5DegreeHues() {
        // 30% crimson (~355°, S=1, L=0.5) + 30% vermilion (~5°, S=1, L=0.5) = 60% red total,
        // vs 40% equally saturated teal (180°, S=1, L=0.5). Without circular bucket smoothing
        // across bucket 23 and bucket 0, teal (40%) beats each red half (30%) individually.
        let png = makePNG(size: 20) { x, y in
            let idx = y * 20 + x
            if idx < 120 { return (255, 0, 21, 255) }        // 30%: 355° crimson, S=1, L=0.5
            if idx < 240 { return (255, 21, 0, 255) }        // 30%: 5° vermilion, S=1, L=0.5
            return (0, 255, 255, 255)                        // 40%: 180° cyan/teal, S=1, L=0.5
        }
        guard let rgb = extractArtworkAccentRGB(fromImageData: png) else {
            XCTFail("expected red-dominant accent")
            return
        }
        XCTAssertGreaterThan(rgb.r, rgb.g, "expected red to beat teal across 0°/360° boundary, got \(rgb.hexString)")
        XCTAssertGreaterThan(rgb.r, rgb.b, "expected red to beat teal across 0°/360° boundary, got \(rgb.hexString)")
    }

    func testTransparentPartialAlphaGrayscaleAndTruncatedImageEdgeCases() {
        // Fully transparent PNG -> nil.
        XCTAssertNil(extractArtworkAccentRGB(fromImageData: makeSolidPNG(r: 255, g: 0, b: 0, a: 0)))
        // Partially transparent (alpha=180) saturated green -> unpremultiplies cleanly to green.
        if let rgb = extractArtworkAccentRGB(fromImageData: makeSolidPNG(r: 30, g: 210, b: 60, a: 180)) {
            XCTAssertGreaterThan(rgb.g, rgb.r)
            XCTAssertGreaterThan(rgb.g, rgb.b)
            XCTAssertGreaterThanOrEqual(darkTerminalContrastRatio(for: rgb), 4.5)
        } else {
            XCTFail("expected accent from alpha=180 green PNG")
        }
        // Grayscale-source PNG (1-channel device gray) -> nil.
        XCTAssertNil(extractArtworkAccentRGB(fromImageData: makeGrayscalePNG(gray: 128)))
        // Truncated JPEG header -> nil (never crashes).
        XCTAssertNil(extractArtworkAccentRGB(fromImageData: Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])))
        // Monochrome sRGB & corrupt -> nil.
        XCTAssertNil(extractArtworkAccentRGB(fromImageData: makeSolidPNG(r: 0, g: 0, b: 0)))
        XCTAssertNil(extractArtworkAccentRGB(fromImageData: makeSolidPNG(r: 255, g: 255, b: 255)))
        XCTAssertNil(extractArtworkAccentRGB(fromImageData: Data("not an image".utf8)))
    }

    func testArtworkAccentCacheInvalidatesOnSameSizeSameMtimeOverwrite() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("musictui-same-meta-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let artPath = dir.appendingPathComponent("cover.png").path
        let cache = ArtworkAccentCache()

        // Make two different-colored PNGs padded to IDENTICAL byte length and IDENTICAL mtime.
        let redRaw = makeSolidPNG(r: 230, g: 30, b: 30, size: 16)
        let blueRaw = makeSolidPNG(r: 30, g: 80, b: 240, size: 16)
        let targetLen = max(redRaw.count, blueRaw.count)
        let redPadded = redRaw + Data(repeating: 0, count: targetLen - redRaw.count)
        let bluePadded = blueRaw + Data(repeating: 0, count: targetLen - blueRaw.count)
        let fixedMtime = Date(timeIntervalSince1970: 1_700_000_000)

        try redPadded.write(to: URL(fileURLWithPath: artPath))
        try FileManager.default.setAttributes([.modificationDate: fixedMtime], ofItemAtPath: artPath)
        let first = cache.accent(forPath: artPath)
        XCTAssertNotNil(first)
        XCTAssertGreaterThan(first!.r, first!.b)

        try bluePadded.write(to: URL(fileURLWithPath: artPath))
        try FileManager.default.setAttributes([.modificationDate: fixedMtime], ofItemAtPath: artPath)
        let second = cache.accent(forPath: artPath)
        XCTAssertNotNil(second)
        XCTAssertGreaterThan(second!.b, second!.r, "same-size, same-mtime overwrite must invalidate content cache")
        XCTAssertNotEqual(first, second)
    }

    // MARK: - Shell integration: Shift-T in Help overlay, Bridge artwork & stopped playback

    func testShiftTIsConsumedWhileHelpOverlayIsOpen() {
        var state = HelpOverlayState()
        state.open()
        XCTAssertEqual(stepHelpOverlay(&state, key: .char("T"), sceneCapturing: false, maxScroll: 5),
                       .handled(needsRender: false))
        XCTAssertTrue(state.isOpen)
    }

    func testNowPlayingSceneActiveArtworkPathSupportsBridgeRemoteCacheAndClearsWhenStopped() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("musictui-bridge-art-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let artworkURL = "https://example.com/art/{w}x{h}bb.jpg"
        let pngData = makeSolidPNG(r: 200, g: 60, b: 220)
        let modePath = dir.appendingPathComponent("mode.json").path
        let status = StatusStore()
        let routing = RoutingCoordinator(store: PlaybackModeStore(path: modePath), surface: .tui,
                                         makeSource: { SourceAppClient() })
        let fetched = XCTestExpectation(description: "ArtworkStore wrote cover to disk")
        var storeRef: ArtworkStore?
        let scene = NowPlayingScene(
            backend: AppleScriptBackend(executable: "/usr/bin/true"),
            appQueue: AppQueueStore(),
            status: status,
            actions: ActionRunner(status: status),
            routing: routing,
            kittyEnabled: false,
            makeArtworkStore: {
                let s = ArtworkStore(cacheDir: dir.path, fetch: { _ in pngData }, render: { _, _, _ in ["art"] })
                if storeRef == nil { storeRef = s }
                return s
            }
        )

        // Populate the cache through the REAL ArtworkStore fetch/disk-write path
        // (proving `cachedFilePath` matches `ArtworkStore.cacheKey` normalization).
        let rawKey = scene.bridgeRemoteCoverKey(artworkURL)
        _ = storeRef?.block(key: rawKey, url: artworkURL, width: 10, height: 5, kitty: false, onReady: {
            fetched.fulfill()
        })
        wait(for: [fetched], timeout: 5.0)

        let bridge = BridgeNow(
            link: .answering, playback: "playing",
            title: "Idioteque", artist: "Radiohead",
            queue: .none, index: nil,
            artworkURL: artworkURL
        )
        var playingSnap = NowPlayingSnapshot(
            outcome: .active(NowPlayingState(track: "Idioteque", artist: "Radiohead",
                                             album: "Kid A", duration: 309, position: 12, state: "playing")),
            history: [], surrounding: []
        )
        playingSnap.bridge = bridge
        let resolvedPath = scene.activeArtworkPath(for: playingSnap)
        XCTAssertNotNil(resolvedPath, "expected ArtworkStore.cachedFilePath to find normalized remote cover key")
        XCTAssertEqual(resolvedPath, dir.appendingPathComponent(ArtworkStore.cacheKey(rawKey)).path)

        // Verify the resolved cover actually extracts a magenta/purple accent.
        let accent = ArtworkAccentCache().accent(forPath: resolvedPath)
        XCTAssertNotNil(accent)
        XCTAssertGreaterThan(accent!.b, accent!.g)

        // When playback stops, activeArtworkPath returns nil so Auto theme reverts to default accent.
        let stoppedSnap = NowPlayingSnapshot(outcome: .stopped, history: [], surrounding: [], artPath: resolvedPath)
        XCTAssertNil(scene.activeArtworkPath(for: stoppedSnap))
    }

    func testActiveThemePaletteDrivesANSICodeAndRestoresCleanly() {
        let catppuccin = resolveThemePalette(config: ThemeConfig(preset: .catppuccin, overrides: .none),
                                             trueColor: true)
        ActiveThemePalette.shared.set(catppuccin)
        XCTAssertEqual(ANSICode.cyan, catppuccin.accent)
        XCTAssertEqual(ANSICode.lime, catppuccin.playing)
        XCTAssertEqual(ANSICode.red, catppuccin.error)

        ActiveThemePalette.shared.reset()
        XCTAssertEqual(ANSICode.cyan, ThemePalette.default.accent)
    }

    func testShiftTResolvesToCycleThemeAndIsListedInHelp() {
        XCTAssertEqual(resolveGlobalKey(.char("T")), .cycleTheme)
        XCTAssertNil(resolveGlobalKey(.char("t")))
        XCTAssertEqual(shellRoute(for: .char("T"), sceneCapturing: true), .scene)
        XCTAssertEqual(shellRoute(for: .char("T"), sceneCapturing: false), .globals)

        let globals = helpSections(for: .nowPlaying, mode: .musicApp)[1].entries
        XCTAssertTrue(globals.contains { $0.key == "T" && $0.action.lowercased().contains("theme") })
    }
}
