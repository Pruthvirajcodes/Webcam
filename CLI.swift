import AVFoundation
import Foundation

enum WebcamCLI {
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"

    static func shouldRun(arguments: [String]) -> Bool {
        guard arguments.count >= 2 else { return false }
        let cmd = arguments[1]
        return ["devices", "photo", "record", "help", "--help", "-h", "--version", "-v"].contains(cmd)
    }

    static func run(arguments: [String]) -> Never {
        let cmd = arguments[1]
        let rest = Array(arguments.dropFirst(2))
        switch cmd {
        case "help", "--help", "-h":
            printHelp()
            exit(0)
        case "--version", "-v":
            print("webcam \(version)")
            exit(0)
        case "devices":
            runDevices(rest)
        case "photo":
            runPhoto(rest)
        case "record":
            runRecord(rest)
        default:
            fputs("Unknown command: \(cmd)\n", stderr)
            printHelp()
            exit(2)
        }
    }

    private static func printHelp() {
        let shrinker = Shrinker(detectSynchronously: true)
        let av1Note = shrinker.isAV1Available ? "|av1" : ""
        print("""
        webcam \(version) — minimal macOS camera & video recorder CLI

        USAGE:
          webcam --help | --version
          webcam devices [--json]
          webcam photo [--camera <name|id>] [--warmup <sec>] [--out <path>] [--json]
          webcam record [--duration <sec>] [--quality small|balanced|high|original\(av1Note)]
                        [--camera <name|id>] [--mic <name|id>] [--no-audio]
                        [--warmup <sec>] [--out <path>] [--json]

        EXAMPLES:
          webcam devices --json
          webcam photo --out ~/Desktop/shot.jpg
          webcam record --duration 10 --quality balanced --json
          webcam record --no-audio           # stop cleanly with Ctrl+C / SIGINT
        """)
    }

    private static func parseFlags(_ args: [String]) -> (values: [String: String], bools: Set<String>) {
        var values: [String: String] = [:]
        var bools: Set<String> = []
        var i = 0
        while i < args.count {
            let a = args[i]
            if a.hasPrefix("--") {
                if let eq = a.firstIndex(of: "=") {
                    let key = String(a[..<eq])
                    let val = String(a[a.index(after: eq)...])
                    values[key] = val
                } else if ["--json", "--no-audio", "--help"].contains(a) {
                    bools.insert(a)
                } else if i + 1 < args.count {
                    values[a] = args[i + 1]
                    i += 1
                } else {
                    bools.insert(a)
                }
            } else if a == "-h" {
                bools.insert("--help")
            }
            i += 1
        }
        return (values, bools)
    }

    private static func fail(_ message: String, code: Int32 = 1) -> Never {
        fputs("webcam: \(message)\n", stderr)
        exit(code)
    }

    private static func requestAccessSync(_ type: AVMediaType) -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: type)
        if status == .authorized { return true }
        if status == .denied || status == .restricted { return false }
        let sem = DispatchSemaphore(value: 0)
        var allowed = false
        AVCaptureDevice.requestAccess(for: type) { ok in
            allowed = ok
            sem.signal()
        }
        sem.wait()
        return allowed
    }

    private static func printJSON(_ obj: Any) {
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            print(str)
        }
    }

    private static func runDevices(_ args: [String]) -> Never {
        let (_, bools) = parseFlags(args)
        let defCam = AVCaptureDevice.default(for: .video)?.uniqueID
        let defMic = AVCaptureDevice.default(for: .audio)?.uniqueID
        let cams = Recorder.videoDevices().map {
            ["id": $0.uniqueID, "name": $0.localizedName, "default": $0.uniqueID == defCam] as [String: Any]
        }
        let mics = Recorder.audioDevices().map {
            ["id": $0.uniqueID, "name": $0.localizedName, "default": $0.uniqueID == defMic] as [String: Any]
        }
        if bools.contains("--json") {
            printJSON(["cameras": cams, "microphones": mics])
        } else {
            print("Cameras:")
            for c in cams {
                let star = (c["default"] as? Bool == true) ? " (default)" : ""
                print("  - \(c["name"] ?? "")\(star)  [\(c["id"] ?? "")]")
            }
            print("Microphones:")
            for m in mics {
                let star = (m["default"] as? Bool == true) ? " (default)" : ""
                print("  - \(m["name"] ?? "")\(star)  [\(m["id"] ?? "")]")
            }
        }
        exit(0)
    }

    private static func runPhoto(_ args: [String]) -> Never {
        let (values, bools) = parseFlags(args)
        if bools.contains("--help") { printHelp(); exit(0) }
        guard requestAccessSync(.video) else {
            fail("Camera access denied. Grant access in System Settings → Privacy & Security → Camera.", code: 2)
        }
        let settings = AppSettings()
        let camQuery = values["--camera"] ?? (settings.cameraID.isEmpty ? nil : settings.cameraID)
        let warmup = Double(values["--warmup"] ?? "0.6") ?? 0.6
        let outURL = values["--out"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }

        let recorder = Recorder()
        let readySem = DispatchSemaphore(value: 0)
        var readyErr: String?
        var signaled = false

        recorder.onReady = { _ in
            guard !signaled else { return }
            signaled = true
            readySem.signal()
        }
        recorder.onUnavailable = { reason in
            guard !signaled else { return }
            signaled = true
            readyErr = reason
            readySem.signal()
        }

        recorder.queue.async {
            recorder.configure(microphone: false, cameraID: camQuery, micID: "off")
        }

        if readySem.wait(timeout: .now() + 10) != .success {
            recorder.queue.sync { recorder.shutdown() }
            fail("Timed out waiting for camera.")
        }
        if let err = readyErr {
            recorder.queue.sync { recorder.shutdown() }
            fail(err)
        }

        if warmup > 0 { Thread.sleep(forTimeInterval: min(warmup, 5.0)) }

        let photoSem = DispatchSemaphore(value: 0)
        var photoResult: Result<(url: URL, width: Int, height: Int), Error>?
        recorder.queue.async {
            recorder.capturePhoto(in: settings.saveFolder, outputURL: outURL) { res in
                photoResult = res
                photoSem.signal()
            }
        }

        let waitOk = photoSem.wait(timeout: .now() + 5) == .success
        recorder.queue.sync { recorder.shutdown() }
        guard waitOk, let res = photoResult else { fail("Timed out capturing photo.") }

        switch res {
        case .success(let info):
            let bytes = ((try? FileManager.default.attributesOfItem(atPath: info.url.path)[.size]) as? NSNumber)?.int64Value ?? 0
            if bools.contains("--json") {
                printJSON([
                    "path": info.url.path,
                    "bytes": bytes,
                    "width": info.width,
                    "height": info.height,
                    "camera": recorder.activeCameraName
                ])
            } else {
                print(info.url.path)
            }
            exit(0)
        case .failure(let err):
            fail(err.localizedDescription)
        }
    }

    private static func runRecord(_ args: [String]) -> Never {
        let (values, bools) = parseFlags(args)
        if bools.contains("--help") { printHelp(); exit(0) }
        guard requestAccessSync(.video) else {
            fail("Camera access denied. Grant access in System Settings → Privacy & Security → Camera.", code: 2)
        }

        let settings = AppSettings()
        let noAudio = bools.contains("--no-audio") || values["--mic"] == "off"
        let wantMic = !noAudio && requestAccessSync(.audio)
        let camQuery = values["--camera"] ?? (settings.cameraID.isEmpty ? nil : settings.cameraID)
        let micQuery = noAudio ? "off" : (values["--mic"] ?? (settings.micID.isEmpty ? nil : settings.micID))
        let warmup = Double(values["--warmup"] ?? "0.3") ?? 0.3
        let duration = values["--duration"].flatMap { Double($0) }
        if values["--duration"] != nil && (duration == nil || (duration ?? 0) <= 0) {
            fail("Invalid --duration value.", code: 2)
        }
        let quality: QualityPreset
        if let qStr = values["--quality"] {
            guard let parsed = QualityPreset.parse(qStr) else {
                fail("Unknown quality '\(qStr)'. Use small, balanced, high, original, or av1.", code: 2)
            }
            quality = parsed
        } else {
            quality = settings.quality
        }

        let shrinker = quality.usesFFmpegShrink ? Shrinker(detectSynchronously: true) : nil
        if quality.usesFFmpegShrink, shrinker?.isAV1Available != true {
            fail("Quality 'av1' requires ffmpeg with libsvtav1 and libopus installed.", code: 2)
        }

        let outURL = values["--out"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }

        let recorder = Recorder()
        let readySem = DispatchSemaphore(value: 0)
        let finishSem = DispatchSemaphore(value: 0)
        var readyErr: String?
        var signaled = false
        var finishResult: Result<URL, Error>?
        var missingAudio = false
        var hasMicActual = false

        recorder.onReady = { mic in
            guard !signaled else { return }
            signaled = true
            hasMicActual = mic
            readySem.signal()
        }
        recorder.onUnavailable = { reason in
            guard !signaled else { return }
            signaled = true
            readyErr = reason
            readySem.signal()
        }
        recorder.onFinish = { res, noAud in
            finishResult = res
            missingAudio = noAud
            finishSem.signal()
        }

        recorder.queue.async {
            recorder.configure(microphone: wantMic, cameraID: camQuery, micID: micQuery)
        }

        if readySem.wait(timeout: .now() + 10) != .success {
            recorder.queue.sync { recorder.shutdown() }
            fail("Timed out waiting for camera.")
        }
        if let err = readyErr {
            recorder.queue.sync { recorder.shutdown() }
            fail(err)
        }

        if warmup > 0 { Thread.sleep(forTimeInterval: min(warmup, 5.0)) }

        let startUptime = ProcessInfo.processInfo.systemUptime
        recorder.queue.async {
            recorder.begin(in: settings.saveFolder, quality: quality, outputURL: outURL)
        }

        // Clean stop on SIGINT / SIGTERM so Ctrl+C or an agent stopping a recording saves a valid MP4.
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let stopSem = DispatchSemaphore(value: 0)
        let stopOnce = NSLock()
        var stopSignaled = false
        let triggerStop = {
            stopOnce.lock()
            let should = !stopSignaled
            stopSignaled = true
            stopOnce.unlock()
            if should { stopSem.signal() }
        }

        let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global(qos: .userInitiated))
        sigInt.setEventHandler { triggerStop() }
        sigInt.resume()
        let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .userInitiated))
        sigTerm.setEventHandler { triggerStop() }
        sigTerm.resume()

        if let dur = duration {
            _ = stopSem.wait(timeout: .now() + dur)
        } else {
            fputs("Recording… press Ctrl+C to stop.\n", stderr)
            stopSem.wait()
        }

        sigInt.cancel()
        sigTerm.cancel()

        let elapsed = ProcessInfo.processInfo.systemUptime - startUptime
        recorder.queue.async { recorder.stop() }

        let doneOk = finishSem.wait(timeout: .now() + 20) == .success
        recorder.queue.sync { recorder.shutdown() }
        guard doneOk, let res = finishResult else { fail("Timed out saving video.") }

        switch res {
        case .success(let url):
            if let shrinker, quality.usesFFmpegShrink {
                do { _ = try shrinker.shrinkSync(url) }
                catch { fputs("webcam: AV1 shrink failed (\(error.localizedDescription)); kept HEVC file.\n", stderr) }
            }
            let bytes = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
            if bools.contains("--json") {
                printJSON([
                    "path": url.path,
                    "bytes": bytes,
                    "duration": round(elapsed * 100) / 100,
                    "quality": quality.shortName,
                    "audio": hasMicActual && !missingAudio,
                    "camera": recorder.activeCameraName
                ])
            } else {
                print(url.path)
            }
            exit(0)
        case .failure(let err):
            fail(err.localizedDescription)
        }
    }
}
