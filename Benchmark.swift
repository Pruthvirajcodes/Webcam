import AVFoundation

// Replay the same decoded samples through Recorder without opening capture devices.
// Each run writes one MP4 to an empty scratch directory.
@main
struct Benchmark {
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 3 || args.count == 4 else {
            throw CaptureError("Usage: replay INPUT.mp4 EMPTY_DIRECTORY [SECONDS]")
        }
        let folder = URL(fileURLWithPath: args[2], isDirectory: true)
        let source = AVURLAsset(url: URL(fileURLWithPath: args[1]))
        let reader = try AVAssetReader(asset: source)
        if args.count == 4, let seconds = Double(args[3]), seconds > 0 {
            reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: seconds, preferredTimescale: 600))
        }
        guard let track = source.tracks(withMediaType: .video).first else { throw CaptureError("Missing video") }
        let video = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        reader.add(video)
        let audio = source.tracks(withMediaType: .audio).first.map {
            AVAssetReaderTrackOutput(track: $0, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
        }
        if let audio { reader.add(audio) }
        guard reader.startReading() else { throw reader.error ?? CaptureError("Cannot read input") }

        let recorder = Recorder()
        recorder.simulateMic(audio != nil)
        let done = DispatchSemaphore(value: 0)
        var result: Result<URL, Error>?
        recorder.onFinish = { status, missing in
            result = missing ? .failure(CaptureError("Missing audio")) : status
            done.signal()
        }
        recorder.begin(in: folder)
        var sound = audio?.copyNextSampleBuffer()
        var count = 0
        let start = ProcessInfo.processInfo.systemUptime
        while let frame = video.copyNextSampleBuffer() {
            autoreleasepool {
                // Pace input like a camera so replay cannot saturate the real-time writer.
                let delay = start + Double(count) / 30 - ProcessInfo.processInfo.systemUptime
                if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                recorder.accept(frame, videoFrame: true)
                count += 1
                while let next = sound, next.presentationTimeStamp <= frame.presentationTimeStamp {
                    recorder.accept(next, videoFrame: false)
                    sound = audio?.copyNextSampleBuffer()
                }
            }
        }
        while let next = sound {
            recorder.accept(next, videoFrame: false)
            sound = audio?.copyNextSampleBuffer()
        }
        if let error = reader.error { throw error }
        guard count > 0 else { throw CaptureError("No frames") }
        recorder.stop()
        guard done.wait(timeout: .now() + 20) == .success, let result else { throw CaptureError("Save timed out") }
        let output = try result.get()
        print("Replayed \(count) frames into \(output.lastPathComponent)")
    }
}
