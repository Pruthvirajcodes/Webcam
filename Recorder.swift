import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

struct CaptureError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct MediaDeviceInfo: Codable {
    let id: String
    let name: String
    let isDefault: Bool
}

// All sample delivery, writer access and session configuration share one serial queue.
final class Recorder: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    let queue = DispatchQueue(label: "Webcam.capture", qos: .userInitiated)
    private let video = AVCaptureVideoDataOutput()
    private let audio = AVCaptureAudioDataOutput()
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var writer: AVAssetWriter?
    private var picture: AVAssetWriterInput?
    private var sound: AVAssetWriterInput?
    private var startTime: CMTime?
    private var gotSound = false
    private enum Signal { case starting, live, lost }
    private var signal = Signal.starting
    private var watchdogToken = 0
    private var lastFrame = ProcessInfo.processInfo.systemUptime
    private var pending: (url: URL, quality: QualityPreset)?
    private var pendingPhoto: (url: URL, completion: (Result<(url: URL, width: Int, height: Int), Error>) -> Void)?
    private var lastPixelBuffer: CVPixelBuffer?
    private var hasMic = false
    private(set) var activeCameraName: String = ""

    var onReady: (Bool) -> Void = { _ in }
    var onFinish: (Result<URL, Error>, Bool) -> Void = { _, _ in }
    var onUnavailable: (String) -> Void = { _ in }
    /// Sees every microphone buffer on `queue`, before the writer. Must return at once.
    /// Set and clear it on `queue`.
    var audioTap: ((CMSampleBuffer) -> Void)?

    static func videoDevices() -> [AVCaptureDevice] {
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external]
        if #available(macOS 14.0, *) {
            types.append(.continuityCamera)
        }
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified).devices
    }

    static func audioDevices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices
    }

    static func resolveVideoDevice(matching query: String?) -> AVCaptureDevice? {
        let all = videoDevices()
        guard let q = query, !q.isEmpty else {
            return AVCaptureDevice.default(for: .video) ?? all.first
        }
        if let exact = all.first(where: { $0.uniqueID == q }) { return exact }
        let lower = q.lowercased()
        if let byName = all.first(where: { $0.localizedName.lowercased().contains(lower) }) { return byName }
        return nil
    }

    static func resolveAudioDevice(matching query: String?) -> AVCaptureDevice? {
        let all = audioDevices()
        guard let q = query, !q.isEmpty else {
            return AVCaptureDevice.default(for: .audio) ?? all.first
        }
        if q == "off" { return nil }
        if let exact = all.first(where: { $0.uniqueID == q }) { return exact }
        let lower = q.lowercased()
        if let byName = all.first(where: { $0.localizedName.lowercased().contains(lower) }) { return byName }
        return nil
    }

    static func preferredMode(_ camera: AVCaptureDevice) -> (AVCaptureDevice.Format, CMTime)? {
        // UVC frame intervals are rounded. The Brio advertises 30.000030, not exactly 30.
        for format in camera.formats {
            let size = format.formatDescription.dimensions
            guard size.width == 1920, size.height == 1080 else { continue }
            for range in format.videoSupportedFrameRateRanges {
                if abs(range.maxFrameRate - 30) < 0.1 { return (format, range.minFrameDuration) }
                if range.minFrameRate <= 30 && range.maxFrameRate >= 30 {
                    return (format, CMTime(value: 1, timescale: 30))
                }
            }
        }
        return nil
    }

    func configure(microphone: Bool, cameraID: String? = nil, micID: String? = nil) {
        do {
            if session.isRunning { session.stopRunning() }
            watchdogToken &+= 1
            let token = watchdogToken
            signal = .starting
            hasMic = false
            lastPixelBuffer = nil

            let camera: AVCaptureDevice
            if let q = cameraID, !q.isEmpty {
                if let matched = Self.resolveVideoDevice(matching: q) {
                    camera = matched
                } else if let fallback = AVCaptureDevice.default(for: .video) {
                    camera = fallback
                } else {
                    throw CaptureError("Connect a camera and reopen Webcam.")
                }
            } else if let def = AVCaptureDevice.default(for: .video) ?? Self.videoDevices().first {
                camera = def
            } else {
                throw CaptureError("Connect a camera and reopen Webcam.")
            }
            activeCameraName = camera.localizedName

            let input = try AVCaptureDeviceInput(device: camera)
            session.beginConfiguration()
            for oldIn in session.inputs { session.removeInput(oldIn) }
            for oldOut in session.outputs { session.removeOutput(oldOut) }

            guard session.canAddInput(input) else {
                session.commitConfiguration()
                throw CaptureError("Couldn’t open \(camera.localizedName).")
            }
            session.addInput(input)
            if session.canSetSessionPreset(.hd1920x1080) { session.sessionPreset = .hd1920x1080 }
            else if session.canSetSessionPreset(.high) { session.sessionPreset = .high }
            guard session.canAddOutput(video) else {
                session.commitConfiguration()
                throw CaptureError("Camera preview unavailable.")
            }
            session.addOutput(video)
            let yuv = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            let layout = video.availableVideoPixelFormatTypes.contains(yuv) ? yuv : kCVPixelFormatType_32BGRA
            video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: layout]
            // Let AVFoundation queue frames during the brief HEVC writer startup.
            video.alwaysDiscardsLateVideoFrames = false
            video.setSampleBufferDelegate(self, queue: queue)

            if microphone, micID != "off",
               let mic = Self.resolveAudioDevice(matching: micID),
               let source = try? AVCaptureDeviceInput(device: mic), session.canAddInput(source) {
                session.addInput(source)
                if session.canAddOutput(audio) {
                    session.addOutput(audio)
                    audio.setSampleBufferDelegate(self, queue: queue)
                    hasMic = true
                } else { session.removeInput(source) }
            }
            session.commitConfiguration()

            // UVC cameras (like Brio) may renegotiate format on startup. Hold the lock until then.
            if let (format, interval) = Self.preferredMode(camera),
               (try? camera.lockForConfiguration()) != nil {
                defer { camera.unlockForConfiguration() }
                camera.activeFormat = format
                camera.activeVideoMinFrameDuration = interval
                camera.activeVideoMaxFrameDuration = interval
                session.startRunning()
            } else { session.startRunning() }
            guard session.isRunning else { throw CaptureError("Camera unavailable. Reopen Webcam to retry.") }
            lastFrame = ProcessInfo.processInfo.systemUptime
            checkSignal(token: token)
        } catch { onUnavailable(error.localizedDescription) }
    }

    func shutdown() {
        watchdogToken &+= 1
        if session.isRunning { session.stopRunning() }
    }

    private func checkSignal(token: Int) {
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.watchdogToken == token else { return }
            let gap = ProcessInfo.processInfo.systemUptime - self.lastFrame
            if gap >= (self.signal == .live ? 3 : 8) {
                self.signal = .lost
                self.stop()
                self.onUnavailable("Camera signal lost. Reconnect the camera and reopen Webcam.")
                return
            }
            self.checkSignal(token: token)
        }
    }

    static func uniqueURL(in folder: URL, ext: String) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.timeZone = TimeZone.current
        stamp.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let name = stamp.string(from: Date())
        var url = folder.appendingPathComponent("\(name).\(ext)")
        var i = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(name) (\(i)).\(ext)")
            i += 1
        }
        return url
    }

    func begin(in folder: URL, quality: QualityPreset = .balanced, outputURL: URL? = nil) {
        do {
            let url: URL
            if let explicit = outputURL {
                try FileManager.default.createDirectory(at: explicit.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? FileManager.default.removeItem(at: explicit)
                url = explicit
            } else {
                url = try Self.uniqueURL(in: folder, ext: "mp4")
            }
            pending = (url, quality)
        } catch { onFinish(.failure(error), false) }
    }

    func capturePhoto(in folder: URL, outputURL: URL? = nil, completion: @escaping (Result<(url: URL, width: Int, height: Int), Error>) -> Void) {
        do {
            let url: URL
            if let explicit = outputURL {
                try FileManager.default.createDirectory(at: explicit.deletingLastPathComponent(), withIntermediateDirectories: true)
                url = explicit
            } else {
                url = try Self.uniqueURL(in: folder, ext: "jpg")
            }
            if let buffer = lastPixelBuffer {
                writePhoto(buffer: buffer, to: url, completion: completion)
            } else {
                pendingPhoto = (url, completion)
            }
        } catch {
            completion(.failure(error))
        }
    }

    private func writePhoto(buffer: CVPixelBuffer, to url: URL, completion: @escaping (Result<(url: URL, width: Int, height: Int), Error>) -> Void) {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let ciImage = CIImage(cvPixelBuffer: buffer)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent, format: .RGBA8, colorSpace: colorSpace) else {
            completion(.failure(CaptureError("Couldn’t render photo frame.")))
            return
        }
        let ext = url.pathExtension.lowercased()
        let uti: CFString = (ext == "heic" || ext == "heif") ? UTType.heic.identifier as CFString :
                            (ext == "png") ? UTType.png.identifier as CFString :
                            UTType.jpeg.identifier as CFString
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, uti, 1, nil) else {
            completion(.failure(CaptureError("Couldn’t create photo file at \(url.path).")))
            return
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.92]
        CGImageDestinationAddImage(dest, cgImage, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            completion(.failure(CaptureError("Couldn’t save photo to \(url.path).")))
            return
        }
        completion(.success((url, width, height)))
    }

    private func start(_ url: URL, quality: QualityPreset, frame: CMSampleBuffer) throws {
        guard let buffer = frame.imageBuffer else { throw CaptureError("Camera frame unavailable.") }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let output = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let scaledBitrate = max(300_000, width * height * quality.videoBitrate1080p / (1920 * 1080))
        var compression: [String: Any] = [
            AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel,
            AVVideoAverageBitRateKey: scaledBitrate,
            AVVideoMaxKeyFrameIntervalDurationKey: 10,
            AVVideoExpectedSourceFrameRateKey: 30,
            kVTCompressionPropertyKey_OutputBitDepth as String: 10,
            kVTCompressionPropertyKey_MinAllowedFrameQP as String: quality.minFrameQP,
            kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality as String: false
        ]
        if #available(macOS 15, *) {
            compression[kVTCompressionPropertyKey_SuggestedLookAheadFrameCount as String] = 16
        }
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoEncoderSpecificationKey: [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true
            ],
            AVVideoCompressionPropertiesKey: compression
        ]
        let v = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        v.expectsMediaDataInRealTime = true
        guard output.canAdd(v) else { throw CaptureError("HEVC recording unavailable.") }
        output.add(v)
        if hasMic {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: quality.audioFormat,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: quality.audioBitrate
            ])
            a.expectsMediaDataInRealTime = true
            guard output.canAdd(a) else { throw CaptureError("Couldn’t prepare microphone audio.") }
            output.add(a)
            sound = a
        }
        output.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
        guard output.startWriting() else { throw output.error ?? CaptureError("Couldn’t start recording.") }
        let pts = frame.presentationTimeStamp
        output.startSession(atSourceTime: pts)
        writer = output
        picture = v
        startTime = pts
        gotSound = false
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        accept(sampleBuffer, videoFrame: output === video)
    }

    func accept(_ frame: CMSampleBuffer, videoFrame: Bool) {
        guard frame.dataReadiness == .ready, frame.presentationTimeStamp.isNumeric else { return }
        if videoFrame {
            lastFrame = ProcessInfo.processInfo.systemUptime
            if let buf = frame.imageBuffer {
                lastPixelBuffer = buf
                if let job = pendingPhoto {
                    pendingPhoto = nil
                    writePhoto(buffer: buf, to: job.url, completion: job.completion)
                }
            }
            if signal != .live {
                if signal == .lost { checkSignal(token: watchdogToken) }
                signal = .live
                onReady(hasMic)
            }
        }
        if !videoFrame { audioTap?(frame) }
        if videoFrame, let job = pending {
            pending = nil
            do { try start(job.url, quality: job.quality, frame: frame) }
            catch { sound = nil; onFinish(.failure(error), false); return }
        }
        guard let writer, let startTime, frame.presentationTimeStamp >= startTime,
              let track = videoFrame ? picture : sound else { return }
        if writer.status == .failed { stop(); return }
        // Absorb brief encoder stalls without indefinitely blocking the other track or Stop.
        if !track.isReadyForMoreMediaData {
            let deadline = ProcessInfo.processInfo.systemUptime + (videoFrame ? 0.20 : 0.05)
            while !track.isReadyForMoreMediaData && ProcessInfo.processInfo.systemUptime < deadline {
                Thread.sleep(forTimeInterval: 0.002)
            }
        }
        guard track.isReadyForMoreMediaData else { return }
        if !track.append(frame) { stop(); return }
        if !videoFrame { gotSound = true }
    }

    func stop() {
        if pending != nil {
            pending = nil
            onFinish(.failure(CaptureError("No video received. Try a longer recording.")), false)
            return
        }
        guard let output = writer else { return }
        let missingSound = hasMic && !gotSound
        writer = nil
        startTime = nil
        if output.status == .writing {
            picture?.markAsFinished()
            sound?.markAsFinished()
        }
        picture = nil
        sound = nil
        let completed = {
            if output.status == .completed {
                self.onFinish(.success(output.outputURL), missingSound)
            } else {
                var reason = output.error?.localizedDescription ?? "Recording could not be saved."
                if FileManager.default.fileExists(atPath: output.outputURL.path) {
                    reason += "\nA partial recording may be available at " + output.outputURL.path
                }
                self.onFinish(.failure(CaptureError(reason)), false)
            }
        }
        if output.status == .writing { output.finishWriting(completionHandler: completed) }
        else { completed() }
    }

    #if CHECK
    func simulateMic(_ enabled: Bool) { hasMic = enabled }
    #endif
}
