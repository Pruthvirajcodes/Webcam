import AppKit
import AVFoundation
import Foundation

final class Shrinker {
    struct Summary {
        let beforeBytes: Int64
        let afterBytes: Int64
        var percentSaved: Int {
            guard beforeBytes > 0, afterBytes < beforeBytes else { return 0 }
            return Int(round(Double(beforeBytes - afterBytes) * 100.0 / Double(beforeBytes)))
        }
    }

    private let queue = DispatchQueue(label: "Webcam.shrink", qos: .utility)
    private let lock = NSLock()
    private var activeProcess: Process?
    private var activeTempURL: URL?
    private var cancelled = false

    let ffmpegURL: URL?
    let ffprobeURL: URL?
    private(set) var hasAV1Support: Bool = false

    init(detectSynchronously: Bool = false) {
        self.ffmpegURL = Self.findExecutable("ffmpeg")
        self.ffprobeURL = Self.findExecutable("ffprobe")
        if let ffmpeg = ffmpegURL {
            if detectSynchronously {
                self.hasAV1Support = Self.probeAV1Support(ffmpeg: ffmpeg)
            } else {
                queue.async { [weak self] in
                    let ok = Self.probeAV1Support(ffmpeg: ffmpeg)
                    self?.lock.lock()
                    self?.hasAV1Support = ok
                    self?.lock.unlock()
                }
            }
        }
    }

    var isAV1Available: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ffmpegURL != nil && hasAV1Support
    }

    private static func findExecutable(_ name: String) -> URL? {
        let candidates = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)"
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for dir in envPath.split(separator: ":") {
                let path = String(dir) + "/" + name
                if FileManager.default.isExecutableFile(atPath: path) {
                    return URL(fileURLWithPath: path)
                }
            }
        }
        return nil
    }

    private static func probeAV1Support(ffmpeg: URL) -> Bool {
        let proc = Process()
        proc.executableURL = ffmpeg
        proc.arguments = ["-hide_banner", "-encoders"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return false }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return false }
        return text.contains("libsvtav1") && text.contains("libopus")
    }

    private func deliverOnMain(_ work: @escaping () -> Void) {
        RunLoop.main.perform(inModes: [.common, .default, .modalPanel, .eventTracking]) {
            work()
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    func enqueue(_ url: URL, completion: @escaping (Result<Summary, Error>) -> Void) {
        guard let ffmpeg = ffmpegURL, isAV1Available else {
            deliverOnMain {
                let size = (try? Self.fileSize(url)) ?? 0
                completion(.success(Summary(beforeBytes: size, afterBytes: size)))
            }
            return
        }
        lock.lock()
        cancelled = false
        lock.unlock()

        queue.async {
            let result = self.shrink(url, ffmpeg: ffmpeg)
            self.deliverOnMain { completion(result) }
        }
    }

    func shrinkSync(_ url: URL) throws -> Summary {
        guard let ffmpeg = ffmpegURL, isAV1Available else {
            throw CaptureError("ffmpeg with libsvtav1 and libopus is not installed.")
        }
        return try shrink(url, ffmpeg: ffmpeg).get()
    }

    func cancelAll() {
        lock.lock()
        cancelled = true
        let proc = activeProcess
        let tmp = activeTempURL
        lock.unlock()
        if let proc, proc.isRunning {
            proc.terminate()
            let deadline = ProcessInfo.processInfo.systemUptime + 0.5
            while proc.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        if let tmp {
            try? FileManager.default.removeItem(at: tmp)
        }
    }

    private func isCancelled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    private func probeInput(_ url: URL) -> (hasAudio: Bool, duration: Double) {
        if let ffprobe = ffprobeURL {
            let proc = Process()
            proc.executableURL = ffprobe
            proc.arguments = [
                "-v", "error",
                "-show_entries", "stream=codec_type:format=duration",
                "-of", "json",
                url.path
            ]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice
            if (try? proc.run()) != nil {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                if proc.terminationStatus == 0,
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let streams = obj["streams"] as? [[String: Any]],
                   let fmt = obj["format"] as? [String: Any] {
                    let hasAudio = streams.contains { ($0["codec_type"] as? String) == "audio" }
                    let dur = Double(fmt["duration"] as? String ?? "") ?? 0
                    return (hasAudio, dur)
                }
            }
        }
        return (true, 0)
    }

    private func shrink(_ original: URL, ffmpeg: URL) -> Result<Summary, Error> {
        do {
            if isCancelled() {
                let size = (try? Self.fileSize(original)) ?? 0
                return .success(Summary(beforeBytes: size, afterBytes: size))
            }
            let beforeBytes = try Self.fileSize(original)
            let (hasAudio, origDuration) = probeInput(original)

            let tmp = original
                .deletingLastPathComponent()
                .appendingPathComponent(".\(original.lastPathComponent).stage2.mp4")
            try? FileManager.default.removeItem(at: tmp)
            lock.lock()
            activeTempURL = tmp
            lock.unlock()
            defer {
                lock.lock()
                if activeTempURL == tmp { activeTempURL = nil }
                lock.unlock()
                try? FileManager.default.removeItem(at: tmp)
            }

            var args: [String] = [
                "-y", "-nostdin", "-v", "error", "-threads", "2",
                "-i", original.path,
                "-c:v", "libsvtav1", "-pix_fmt", "yuv420p10le",
                "-preset", "8", "-crf", "56",
                "-svtav1-params", "lp=2:keyint=900:enable-tf=1:tune=0:sharpness=2:enable-overlays=1"
            ]
            if hasAudio {
                args += [
                    "-af", "highpass=f=80,afftdn=nf=-25:tn=1",
                    "-c:a", "libopus", "-ac", "1", "-ar", "48000",
                    "-application", "voip", "-vbr", "on", "-dtx", "1", "-b:a", "16k"
                ]
            } else {
                args += ["-an"]
            }
            args += ["-movflags", "+faststart", tmp.path]

            let status = try runProcess(executable: ffmpeg, arguments: args)
            if isCancelled() {
                return .success(Summary(beforeBytes: beforeBytes, afterBytes: beforeBytes))
            }
            guard status == 0 else {
                throw CaptureError("AV1 compression exited with status \(status).")
            }

            let afterBytes = try Self.fileSize(tmp)
            guard afterBytes > 0 else {
                throw CaptureError("AV1 compression produced an empty file.")
            }

            try verifyCandidate(tmp, expectedDuration: origDuration, expectAudio: hasAudio)

            guard afterBytes < beforeBytes else {
                return .success(Summary(beforeBytes: beforeBytes, afterBytes: beforeBytes))
            }

            _ = try FileManager.default.replaceItemAt(original, withItemAt: tmp)
            return .success(Summary(beforeBytes: beforeBytes, afterBytes: afterBytes))
        } catch {
            return .failure(error)
        }
    }

    private func runProcess(executable: URL, arguments: [String]) throws -> Int32 {
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = arguments
        proc.qualityOfService = .utility
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        lock.lock()
        if cancelled {
            lock.unlock()
            return 0
        }
        activeProcess = proc
        lock.unlock()

        defer {
            lock.lock()
            if activeProcess === proc { activeProcess = nil }
            lock.unlock()
        }

        try proc.run()
        proc.waitUntilExit()
        return proc.terminationStatus
    }

    private func verifyCandidate(_ candidate: URL, expectedDuration: Double, expectAudio: Bool) throws {
        guard let ffprobe = ffprobeURL else { return }
        let proc = Process()
        proc.executableURL = ffprobe
        proc.arguments = [
            "-v", "error",
            "-show_entries", "stream=codec_type:format=duration",
            "-of", "json",
            candidate.path
        ]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let streams = obj["streams"] as? [[String: Any]],
              let fmt = obj["format"] as? [String: Any] else {
            throw CaptureError("Compressed file verification failed.")
        }
        let hasVideo = streams.contains { ($0["codec_type"] as? String) == "video" }
        let hasAudio = streams.contains { ($0["codec_type"] as? String) == "audio" }
        guard hasVideo && (!expectAudio || hasAudio) else {
            throw CaptureError("Compressed file missing expected track.")
        }
        if expectedDuration.isFinite, expectedDuration > 0,
           let durStr = fmt["duration"] as? String, let dur = Double(durStr),
           abs(dur - expectedDuration) > 0.75 {
            throw CaptureError("Compressed file duration mismatch.")
        }
    }

    private static func fileSize(_ url: URL) throws -> Int64 {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs[.size] as? NSNumber)?.int64Value ?? 0
    }
}
