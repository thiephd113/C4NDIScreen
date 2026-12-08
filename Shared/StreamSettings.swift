import Foundation

/// App Group dùng chung giữa app chính và Broadcast Extension.
/// Nếu đổi bundle ID, nhớ đổi cả chuỗi này và trong 2 file .entitlements / project.yml.
///
/// Khi sideload bằng Apple ID miễn phí, công cụ ký (Sideloadly, Sideloader, AltStore…) thường
/// đổi tên App Group (vd: group.vn.c4studio.ndiscreen.ABCDE12345). Vì vậy ta đọc tên thật
/// từ embedded.mobileprovision nằm trong bundle sau khi ký.
enum AppGroup {
    static let fallbackID = "group.vn.c4studio.ndiscreen"

    static let id: String = groupFromProvision() ?? fallbackID

    static var defaults: UserDefaults { UserDefaults(suiteName: id) ?? .standard }

    /// true nếu App Group thực sự dùng được (app và extension chia sẻ được cài đặt)
    static var isAvailable: Bool {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id) != nil
    }

    private static func groupFromProvision() -> String? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex)
        else { return nil }
        let plistData = data.subdata(in: start.lowerBound..<end.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let ents = plist["Entitlements"] as? [String: Any],
              let groups = ents["com.apple.security.application-groups"] as? [String],
              !groups.isEmpty
        else { return nil }
        return groups.first(where: { $0.lowercased().contains("ndiscreen") }) ?? groups.first
    }
}

enum SettingKey {
    static let sourceName = "ndi.sourceName"
    static let resolution = "ndi.resolution"
    static let frameRate  = "ndi.frameRate"
    static let audio      = "ndi.audio"
    static let rotation   = "ndi.rotation"
    static let flipRotation = "ndi.flipRotation"
    static let ndiEnabled  = "ndi.enabled"
    static let rtmpEnabled = "rtmp.enabled"
    static let rtmpServer  = "rtmp.server"
    static let rtmpKey     = "rtmp.key"
    static let rtmpCanvas  = "rtmp.canvas"
    static let rtmpBitrate = "rtmp.bitrate"
}

enum StatusKey {
    static let isLive      = "status.isLive"
    static let connections = "status.connections"
    static let width       = "status.width"
    static let height      = "status.height"
    static let fps         = "status.fps"
    static let updatedAt   = "status.updatedAt"
    static let lastError   = "status.lastError"
    static let rtmpState   = "status.rtmpState"
    static let rtmpKbps    = "status.rtmpKbps"
}

/// Khung hình gửi RTMP (cố định, màn hình được đặt vừa vào giữa, viền đen)
enum RTMPCanvas: Int, CaseIterable, Identifiable {
    case landscape720 = 0, landscape1080 = 1, portrait720 = 2, portrait1080 = 3
    var id: Int { rawValue }
    var size: (w: Int, h: Int) {
        switch self {
        case .landscape720: return (1280, 720)
        case .landscape1080: return (1920, 1080)
        case .portrait720: return (720, 1280)
        case .portrait1080: return (1080, 1920)
        }
    }
    var label: String {
        switch self {
        case .landscape720: return "Ngang 1280×720"
        case .landscape1080: return "Ngang 1920×1080"
        case .portrait720: return "Dọc 720×1280"
        case .portrait1080: return "Dọc 1080×1920"
        }
    }
}

/// Cạnh dài của khung hình gửi đi. 0 = giữ nguyên độ phân giải màn hình.
enum OutputResolution: Int, CaseIterable, Identifiable {
    case hd720 = 1280
    case fhd1080 = 1920
    case native = 0
    var id: Int { rawValue }
    var label: String {
        switch self {
        case .hd720: return "720p (cạnh dài 1280)"
        case .fhd1080: return "1080p (cạnh dài 1920)"
        case .native: return "Gốc của màn hình"
        }
    }
}

enum FrameRate: Int, CaseIterable, Identifiable {
    case fps25 = 25, fps2997 = 2997, fps30 = 30, fps50 = 50, fps5994 = 5994, fps60 = 60
    var id: Int { rawValue }
    var label: String {
        switch self {
        case .fps25: return "25"
        case .fps2997: return "29.97"
        case .fps30: return "30"
        case .fps50: return "50"
        case .fps5994: return "59.94"
        case .fps60: return "60"
        }
    }
    /// Tử số / mẫu số theo chuẩn NDI
    var ratio: (n: Int32, d: Int32) {
        switch self {
        case .fps2997: return (30000, 1001)
        case .fps5994: return (60000, 1001)
        default: return (Int32(rawValue) * 1000, 1000)
        }
    }
    var interval: Double { Double(ratio.d) / Double(ratio.n) }
}

enum AudioSource: Int, CaseIterable, Identifiable {
    case none = 0, app = 1, mic = 2
    var id: Int { rawValue }
    var label: String {
        switch self {
        case .none: return "Tắt"
        case .app: return "Âm thanh ứng dụng"
        case .mic: return "Micro"
        }
    }
}

enum RotationMode: Int, CaseIterable, Identifiable {
    case auto = 0, keepPortrait = 1
    var id: Int { rawValue }
    var label: String {
        switch self {
        case .auto: return "Tự xoay theo máy"
        case .keepPortrait: return "Luôn giữ dọc"
        }
    }
}

struct StreamSettings {
    var sourceName: String
    var resolution: OutputResolution
    var frameRate: FrameRate
    var audio: AudioSource
    var rotation: RotationMode
    var flipRotation: Bool
    var ndiEnabled: Bool
    var rtmpEnabled: Bool
    var rtmpServer: String
    var rtmpKey: String
    var rtmpCanvas: RTMPCanvas
    var rtmpBitrate: Int   // kbps

    static let bitrateOptions = [1500, 2500, 4000, 6000, 8000]

    static var defaultName: String { "iPhone Screen" }

    static func load() -> StreamSettings {
        let d = AppGroup.defaults
        let name = (d.string(forKey: SettingKey.sourceName) ?? "").trimmingCharacters(in: .whitespaces)
        return StreamSettings(
            sourceName: name.isEmpty ? defaultName : name,
            resolution: OutputResolution(rawValue: d.object(forKey: SettingKey.resolution) as? Int ?? 1920) ?? .fhd1080,
            frameRate: FrameRate(rawValue: d.object(forKey: SettingKey.frameRate) as? Int ?? 30) ?? .fps30,
            audio: AudioSource(rawValue: d.object(forKey: SettingKey.audio) as? Int ?? 1) ?? .app,
            rotation: RotationMode(rawValue: d.integer(forKey: SettingKey.rotation)) ?? .auto,
            flipRotation: d.bool(forKey: SettingKey.flipRotation),
            ndiEnabled: d.object(forKey: SettingKey.ndiEnabled) as? Bool ?? true,
            rtmpEnabled: d.bool(forKey: SettingKey.rtmpEnabled),
            rtmpServer: d.string(forKey: SettingKey.rtmpServer) ?? "",
            rtmpKey: d.string(forKey: SettingKey.rtmpKey) ?? "",
            rtmpCanvas: RTMPCanvas(rawValue: d.integer(forKey: SettingKey.rtmpCanvas)) ?? .landscape720,
            rtmpBitrate: d.object(forKey: SettingKey.rtmpBitrate) as? Int ?? 4000
        )
    }
}
