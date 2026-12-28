import Foundation
import AppKit
import simd

enum VisualizerStyle: String, Codable, CaseIterable, Identifiable {
    case bars, radial, subwoofer, off
    var id: String { rawValue }
    var label: String {
        switch self {
        case .bars: return "镜面柱状"
        case .radial: return "双环星环"
        case .subwoofer: return "低音音环"
        case .off: return "关闭"
        }
    }
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "orbit", "ferrofluid", "vortex", "djRing", "galaxy", "cymatics": self = .radial
        default: self = VisualizerStyle(rawValue: raw) ?? .bars
        }
    }
}

enum WallpaperPreset: String, Codable, CaseIterable, Identifiable {
    case alpine, amber, aurora, blackhole, prism, tunnel, meshTunnel, bokeh, hexDesk, transparent
    var id: String { rawValue }
    var label: String {
        switch self {
        case .alpine: return "星云"
        case .amber: return "极光"
        case .aurora: return "地平线"
        case .blackhole: return "黑洞"
        case .prism: return "棱镜"
        case .tunnel: return "隧道"
        case .meshTunnel: return "网格虫洞"
        case .bokeh: return "星芒散焦"
        case .hexDesk: return "六边形桌面"
        case .transparent: return "透明"
        }
    }
    var shaderIndex: Int32 {
        switch self {
        case .alpine: return 0
        case .amber: return 1
        case .aurora: return 2
        case .blackhole: return 3
        case .prism: return 4
        case .tunnel: return 5
        case .meshTunnel: return 6
        case .bokeh: return 7
        case .hexDesk: return 8
        case .transparent: return -1
        }
    }
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = WallpaperPreset(rawValue: raw) ?? .alpine
    }
}

enum ColorTheme: String, Codable, CaseIterable, Identifiable {
    case auto, cyber, sunset, emerald, ice
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "自动"
        case .cyber: return "赛博"
        case .sunset: return "落日"
        case .emerald: return "青翠"
        case .ice: return "冰川"
        }
    }
}

enum LyricStyle: String, Codable, CaseIterable, Identifiable {
    case particle, wavetext, meteor, kinetic, cinema, neon, vertical
    var id: String { rawValue }
    var label: String {
        switch self {
        case .particle: return "粒子重组"
        case .wavetext: return "声波冲浪"
        case .meteor: return "流星弹幕"
        case .kinetic: return "逐字弹跳"
        case .cinema: return "流光景深"
        case .neon: return "色散故障"
        case .vertical: return "竖排大字"
        }
    }
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = LyricStyle(rawValue: raw) ?? .particle
    }
}

struct PaletteColors {
    let c1: NSColor
    let c2: NSColor
    let c3: NSColor

    static func resolve(preset: WallpaperPreset, theme: ColorTheme) -> PaletteColors {
        switch theme {
        case .cyber:
            return PaletteColors(c1: hex(0x36F1FF), c2: hex(0x8B7DFF), c3: hex(0xFF4D9E))
        case .sunset:
            return PaletteColors(c1: hex(0xFFD166), c2: hex(0xFF7B54), c3: hex(0xF72585))
        case .emerald:
            return PaletteColors(c1: hex(0x34F5C5), c2: hex(0x06B6D4), c3: hex(0x3B82F6))
        case .ice:
            return PaletteColors(c1: hex(0xF8FAFC), c2: hex(0x7DD3FC), c3: hex(0x818CF8))
        case .auto:
            switch preset {
            case .blackhole:
                return PaletteColors(c1: hex(0xFFD166), c2: hex(0xFF7B54), c3: hex(0x38BDF8))
            case .prism:
                return PaletteColors(c1: hex(0xF472B6), c2: hex(0x38BDF8), c3: hex(0xA78BFA))
            case .tunnel:
                return PaletteColors(c1: hex(0x22F5E6), c2: hex(0xA855F7), c3: hex(0xFF3D8B))
            case .meshTunnel:
                return PaletteColors(c1: hex(0x22F5FF), c2: hex(0x2563EB), c3: hex(0x818CF8))
            case .bokeh:
                return PaletteColors(c1: hex(0x20FF8E), c2: hex(0x22B4FF), c3: hex(0x3B82F6))
            case .hexDesk:
                return PaletteColors(c1: hex(0x56D6FF), c2: hex(0x22B4FF), c3: hex(0xD0F8FF))
            default:
                return PaletteColors(c1: hex(0x36F1FF), c2: hex(0x8B7DFF), c3: hex(0xFF4D9E))
            }
        }
    }

    static func hex(_ v: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat((v >> 16) & 0xFF) / 255.0,
            green: CGFloat((v >> 8) & 0xFF) / 255.0,
            blue: CGFloat(v & 0xFF) / 255.0,
            alpha: 1.0
        )
    }
}

struct PresetAdjustments: Codable, Equatable {
    var opacity: Double = 0.0      // -1.0 ... 1.0 (0 = default)
    var sensitivity: Double = 0.0  // -1.0 ... 1.0 (0 = default)
    var bassGlow: Double = 0.0     // -1.0 ... 1.0 (0 = default)
}

struct AuraConfig: Codable, Equatable {
    var enabled: Bool = true
    var style: VisualizerStyle = .bars
    var wallpaperPreset: WallpaperPreset = .alpine {
        didSet { syncEffectiveValues() }
    }
    var colorTheme: ColorTheme = .auto
    var lyricStyle: LyricStyle = .particle
    var opacity: Double = 0.92
    var sensitivity: Double = 0.54
    var bassGlow: Double = 0.80
    var showLyrics: Bool = true
    var hexLightMode: Bool = false
    var presetAdjustments: [String: PresetAdjustments] = [:] {
        didSet { syncEffectiveValues() }
    }
    var qqCookie: String = ""

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        style = try c.decodeIfPresent(VisualizerStyle.self, forKey: .style) ?? .bars
        wallpaperPreset = try c.decodeIfPresent(WallpaperPreset.self, forKey: .wallpaperPreset) ?? .alpine
        colorTheme = try c.decodeIfPresent(ColorTheme.self, forKey: .colorTheme) ?? .auto
        lyricStyle = try c.decodeIfPresent(LyricStyle.self, forKey: .lyricStyle) ?? .particle
        opacity = try c.decodeIfPresent(Double.self, forKey: .opacity) ?? 0.92
        sensitivity = try c.decodeIfPresent(Double.self, forKey: .sensitivity) ?? 0.54
        bassGlow = try c.decodeIfPresent(Double.self, forKey: .bassGlow) ?? 0.80
        showLyrics = try c.decodeIfPresent(Bool.self, forKey: .showLyrics) ?? true
        hexLightMode = try c.decodeIfPresent(Bool.self, forKey: .hexLightMode) ?? false
        presetAdjustments = try c.decodeIfPresent([String: PresetAdjustments].self, forKey: .presetAdjustments) ?? [:]
        qqCookie = try c.decodeIfPresent(String.self, forKey: .qqCookie) ?? ""
        syncEffectiveValues()
    }

    func adjustments(for preset: WallpaperPreset) -> PresetAdjustments {
        presetAdjustments[preset.rawValue] ?? PresetAdjustments()
    }

    mutating func setAdjustment(_ adj: PresetAdjustments, for preset: WallpaperPreset) {
        presetAdjustments[preset.rawValue] = adj
    }

    private mutating func syncEffectiveValues() {
        let adj = adjustments(for: wallpaperPreset)
        let isHex = (wallpaperPreset == .hexDesk)
        opacity = Self.mapOffset(adj.opacity, min: isHex ? 0.25 : 0.20, mid: isHex ? 1.00 : 0.92, max: 1.00)
        sensitivity = Self.mapOffset(adj.sensitivity, min: 0.12, mid: isHex ? 0.55 : 0.54, max: 1.25)
        bassGlow = Self.mapOffset(adj.bassGlow, min: isHex ? 0.15 : 0.00, mid: 0.80, max: isHex ? 1.35 : 1.15)
    }

    static func mapOffset(_ v: Double, min: Double, mid: Double, max: Double) -> Double {
        let clamped = Swift.max(-1.0, Swift.min(1.0, v))
        if clamped >= 0 {
            return mid + (max - mid) * clamped
        } else {
            return mid + (mid - min) * clamped
        }
    }
}

final class ConfigStore: ObservableObject {
    static let shared = ConfigStore()

    @Published var config: AuraConfig {
        didSet { save() }
    }

    private let fileURL: URL

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("AuraEQ", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent("config.json")

        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(AuraConfig.self, from: data) {
            self.config = decoded
        } else {
            self.config = AuraConfig()
        }
    }

    func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        if let data = try? encoder.encode(config) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

enum LaunchAgentManager {
    private static let label = "com.auraeq.desktop"

    private static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static func isEnabled() -> Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    @discardableResult
    static func setEnabled(_ enable: Bool) -> Bool {
        let uid = getuid()
        let domain = "gui/\(uid)"
        let service = "\(domain)/\(label)"

        if !enable {
            runLaunchctl(["bootout", service])
            try? FileManager.default.removeItem(at: plistURL)
            return false
        }

        let dir = plistURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let installedPath = "/Applications/AuraEQ.app/Contents/MacOS/AuraEQ"
        let exePath = FileManager.default.fileExists(atPath: installedPath)
            ? installedPath
            : (Bundle.main.executablePath ?? installedPath)

        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(label)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(exePath)</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <dict>
                <key>SuccessfulExit</key>
                <false/>
            </dict>
            <key>ThrottleInterval</key>
            <integer>3</integer>
            <key>ProcessType</key>
            <string>Interactive</string>
        </dict>
        </plist>
        """
        try? plist.write(to: plistURL, atomically: true, encoding: .utf8)
        runLaunchctl(["bootout", service])
        runLaunchctl(["bootstrap", domain, plistURL.path])
        return true
    }

    private static func runLaunchctl(_ args: [String]) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = args
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        try? proc.run()
        proc.waitUntilExit()
    }
}
