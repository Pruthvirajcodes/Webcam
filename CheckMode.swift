import AVFoundation
@main struct Mode {
    static func main() {
        guard let device = AVCaptureDevice.default(for: .video),
              let (format, interval) = Recorder.preferredMode(device) else { fatalError("No mode") }
        print(device.localizedName, format.formatDescription.dimensions, 1 / interval.seconds)
        precondition(abs(1 / interval.seconds - 30) < 0.1)
        precondition(format.videoSupportedFrameRateRanges.contains { $0.minFrameDuration <= interval && interval <= $0.maxFrameDuration })
    }
}
