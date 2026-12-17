import AVFoundation
import Foundation

enum CaptureMode: String {
    case video
    case photo
}

enum QualityPreset: String, CaseIterable {
    case small
    case balanced
    case high
    case original
    case av1

    var label: String {
        switch self {
        case .small: return "Small (~4 MB/min)"
        case .balanced: return "Balanced (~8 MB/min)"
        case .high: return "High (~19 MB/min)"
        case .original: return "Original (~45 MB/min)"
        case .av1: return "Ultra Small · AV1 (~2 MB/min)"
        }
    }

    var shortName: String { rawValue }

    var videoBitrate1080p: Int {
        switch self {
        case .small: return 500_000
        case .balanced: return 1_100_000
        case .high: return 2_500_000
        case .original: return 6_000_000
        case .av1: return 2_000_000 // Clean 10-bit mezzanine for optional ffmpeg AV1 pass
        }
    }

    var minFrameQP: Int {
        switch self {
        case .small: return 26
        case .balanced: return 24
        case .high: return 20
        case .original: return 16
        case .av1: return 20
        }
    }

    var audioFormat: AudioFormatID {
        switch self {
        case .small, .balanced: return kAudioFormatMPEG4AAC_HE
        case .high, .original, .av1: return kAudioFormatMPEG4AAC
        }
    }

    var audioBitrate: Int {
        switch self {
        case .small: return 24_000
        case .balanced: return 32_000
        case .high: return 96_000
        case .original, .av1: return 128_000
        }
    }

    var usesFFmpegShrink: Bool { self == .av1 }

    static func available(av1Supported: Bool) -> [QualityPreset] {
        av1Supported ? allCases : allCases.filter { $0 != .av1 }
    }

    static func parse(_ raw: String) -> QualityPreset? {
        switch raw.lowercased() {
        case "small", "low", "compact": return .small
        case "balanced", "medium", "default": return .balanced
        case "high": return .high
        case "original", "max", "best": return .original
        case "av1", "ultra", "ultrasmall": return .av1
        default: return nil
        }
    }
}

final class AppSettings {
    static let defaultFolder: URL = FileManager.default
        .urls(for: .moviesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Webcam", isDirectory: true)

    private let defaults = UserDefaults.standard

    var mode: CaptureMode {
        get { CaptureMode(rawValue: defaults.string(forKey: "captureMode") ?? "") ?? .video }
        set { defaults.set(newValue.rawValue, forKey: "captureMode") }
    }

    var quality: QualityPreset {
        get { QualityPreset(rawValue: defaults.string(forKey: "qualityPreset") ?? "") ?? .balanced }
        set { defaults.set(newValue.rawValue, forKey: "qualityPreset") }
    }

    /// Empty string means system default camera.
    var cameraID: String {
        get { defaults.string(forKey: "cameraID") ?? "" }
        set { defaults.set(newValue, forKey: "cameraID") }
    }

    /// Empty string means system default mic; "off" disables microphone audio.
    var micID: String {
        get { defaults.string(forKey: "micID") ?? "" }
        set { defaults.set(newValue, forKey: "micID") }
    }

    var saveFolder: URL {
        get {
            if let path = defaults.string(forKey: "saveFolder"), !path.isEmpty {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
            return Self.defaultFolder
        }
        set { defaults.set(newValue.path, forKey: "saveFolder") }
    }

    static let cliSymlinkURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".local/bin/webcam")

    static var isCLIInstalled: Bool {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: cliSymlinkURL.path),
              let exe = Bundle.main.executablePath else { return false }
        return URL(fileURLWithPath: target).standardizedFileURL == URL(fileURLWithPath: exe).standardizedFileURL
    }

    static func installCLI() throws -> URL {
        guard let exe = Bundle.main.executablePath else {
            throw CaptureError("Couldn’t locate the Webcam executable.")
        }
        let dir = cliSymlinkURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: cliSymlinkURL.path) ||
           (try? FileManager.default.attributesOfItem(atPath: cliSymlinkURL.path)) != nil {
            try FileManager.default.removeItem(at: cliSymlinkURL)
        }
        try FileManager.default.createSymbolicLink(atPath: cliSymlinkURL.path, withDestinationPath: exe)
        return cliSymlinkURL
    }
}
