import AVFoundation
import VideoToolbox

struct CaptureError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// All sample delivery, writer access and session configuration share one serial queue.
final class Recorder: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    let queue = DispatchQueue(label: "Webcam.capture", qos: .userInitiated)
    private let video = AVCaptureVideoDataOutput()
    private let audio = AVCaptureAudioDataOutput()
    private var writer: AVAssetWriter?
    private var picture: AVAssetWriterInput?
    private var sound: AVAssetWriterInput?
    private var startTime: CMTime?
    private var gotSound = false
    private enum Signal { case starting, live, lost }
    private var signal = Signal.starting
    private var lastFrame = ProcessInfo.processInfo.systemUptime
    private var pending: URL?
    private var hasMic = false

    var onReady: (Bool) -> Void = { _ in }
    var onFinish: (Result<URL, Error>, Bool) -> Void = { _,_ in }
    var onUnavailable: (String) -> Void = { _ in }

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

    func configure(microphone: Bool) {
        do {
            guard let camera = AVCaptureDevice.default(for: .video) else {
                throw CaptureError("Connect a camera and reopen Webcam.")
            }
            let input = try AVCaptureDeviceInput(device: camera)
            session.beginConfiguration()
            guard session.canAddInput(input) else {
                session.commitConfiguration()
                throw CaptureError("Couldn’t open the camera.")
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
            if microphone, let mic = AVCaptureDevice.default(for: .audio),
               let source = try? AVCaptureDeviceInput(device: mic), session.canAddInput(source) {
                session.addInput(source)
                if session.canAddOutput(audio) {
                    session.addOutput(audio)
                    audio.setSampleBufferDelegate(self, queue: queue)
                    hasMic = true
                } else { session.removeInput(source) }
            }
            session.commitConfiguration()

            // The Brio may renegotiate its format on startup. Hold the lock until then.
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
            checkSignal()
        } catch { onUnavailable(error.localizedDescription) }
    }

    private func checkSignal() {
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            let gap = ProcessInfo.processInfo.systemUptime - self.lastFrame
            if gap >= (self.signal == .live ? 3 : 8) {
                self.signal = .lost
                self.stop()
                self.onUnavailable("Camera signal lost. Reconnect the camera and reopen Webcam.")
                return
            }
            self.checkSignal()
        }
    }

    func begin(in folder: URL) {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let stamp = DateFormatter()
            stamp.locale = Locale(identifier: "en_US_POSIX")
            stamp.timeZone = TimeZone(identifier: "Asia/Kolkata")
            stamp.dateFormat = "yyyy-MM-dd HH.mm.ss"
            let name = stamp.string(from: Date())
            var url = folder.appendingPathComponent(name + ".mp4")
            var i = 2
            while FileManager.default.fileExists(atPath: url.path) {
                url = folder.appendingPathComponent("\(name) (\(i)).mp4")
                i += 1
            }
            pending = url
        } catch { onFinish(.failure(error), false) }
    }

    private func start(_ url: URL, frame: CMSampleBuffer) throws {
        guard let buffer = frame.imageBuffer else { throw CaptureError("Camera frame unavailable.") }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let output = try AVAssetWriter(outputURL: url, fileType: .mp4)
        // Limit how much detail the encoder spends bits on in simple scenes.
        // Keep a separate average bitrate target for noise and motion.
        var compression: [String: Any] = [
            AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel,
            AVVideoAverageBitRateKey: max(500_000, width * height * 1_100_000 / (1920 * 1080)),
            AVVideoMaxKeyFrameIntervalDurationKey: 10,
            AVVideoExpectedSourceFrameRateKey: 30,
            kVTCompressionPropertyKey_OutputBitDepth as String: 10,
            kVTCompressionPropertyKey_MinAllowedFrameQP as String: 24,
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
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96000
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
            if signal != .live {
                if signal == .lost { checkSignal() }
                signal = .live
                onReady(hasMic)
            }
        }
        if videoFrame, let url = pending {
            pending = nil
            do { try start(url, frame: frame) }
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
