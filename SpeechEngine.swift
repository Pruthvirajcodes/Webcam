import AVFoundation
import CoreMedia
import Speech

enum SpeechState: Equatable {
    case starting
    case downloading
    case listening(engine: String)
    case unavailable(String)
}

/// On-device English speech recognition fed by capture audio.
/// SpeechAnalyzer on macOS 26 and later, SFSpeechRecognizer before that or if it fails.
final class SpeechEngine: @unchecked Sendable {
    let locale: Locale
    var onEvent: (SpeechEvent) -> Void = { _ in }
    var onState: (SpeechState) -> Void = { _ in }

    private let callbackQueue: DispatchQueue
    private let queue = DispatchQueue(label: "Webcam.speech", qos: .userInitiated)
    private let lock = NSLock()
    private var pending = 0
    private var stopped = false
    private var backend: SpeechBackend?
    private let preferLegacy: Bool

    /// Buffers waiting for the speech queue. Past this, speech drops audio instead of
    /// holding capture buffers. Recording never waits on speech.
    static let maxPending = 48

    init(locale: Locale, preferLegacy: Bool = false, callbackQueue: DispatchQueue = .main) {
        self.locale = locale
        self.preferLegacy = preferLegacy
        self.callbackQueue = callbackQueue
    }

    static func resolveLocale(_ identifier: String) -> Locale {
        if !identifier.isEmpty { return Locale(identifier: identifier) }
        let current = Locale.current
        if current.language.languageCode?.identifier == "en", current.region != nil {
            return Locale(identifier: "en_" + (current.region?.identifier ?? "US"))
        }
        return Locale(identifier: "en_US")
    }

    func start() {
        report(.starting)
        queue.async {
            if !self.preferLegacy, #available(macOS 26.0, *) {
                self.startAnalyzer()
            } else {
                self.startLegacy()
            }
        }
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        queue.async {
            self.backend?.stop()
            self.backend = nil
        }
    }

    /// Called on the capture queue. Never blocks; only retains the buffer and hops queues.
    func enqueue(_ sample: CMSampleBuffer) {
        lock.lock()
        guard !stopped, pending < Self.maxPending else { lock.unlock(); return }
        pending += 1
        lock.unlock()
        queue.async {
            self.lock.lock()
            self.pending -= 1
            self.lock.unlock()
            self.backend?.append(sample)
        }
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func report(_ state: SpeechState) {
        callbackQueue.async { if !self.isStopped { self.onState(state) } }
    }

    private func emit(_ event: SpeechEvent) {
        callbackQueue.async { if !self.isStopped { self.onEvent(event) } }
    }

    @available(macOS 26.0, *)
    private func startAnalyzer() {
        let locale = locale
        Task { [self] in
            do {
                let b = try await AnalyzerBackend.make(locale: locale,
                                                       emit: { [weak self] in self?.emit($0) },
                                                       downloading: { [weak self] in self?.report(.downloading) })
                queue.async {
                    if self.isStopped { b.stop(); return }
                    self.backend = b
                    self.report(.listening(engine: "SpeechAnalyzer"))
                }
            } catch {
                NSLog("Webcam speech: SpeechAnalyzer unavailable (%@); using SFSpeechRecognizer", "\(error)")
                queue.async { if !self.isStopped { self.startLegacy() } }
            }
        }
    }

    private func startLegacy() {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            break
        case .notDetermined:
            SFSpeechRecognizer.requestAuthorization { status in
                self.queue.async {
                    guard !self.isStopped else { return }
                    if status == .authorized { self.startLegacy() } else { self.report(.unavailable(Self.deniedMessage)) }
                }
            }
            return
        default:
            report(.unavailable(Self.deniedMessage))
            return
        }
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.supportsOnDeviceRecognition else {
            report(.unavailable("On-device English speech isn’t installed. Turn on Dictation in System Settings → Keyboard."))
            return
        }
        let b = LegacyBackend(recognizer: recognizer, queue: queue,
                              emit: { [weak self] in self?.emit($0) },
                              fail: { [weak self] in self?.report(.unavailable($0)) })
        backend = b
        report(.listening(engine: "SFSpeechRecognizer"))
    }

    static let deniedMessage = "Allow Speech Recognition in System Settings → Privacy & Security."
}

struct SpeechFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private protocol SpeechBackend: AnyObject {
    /// Called on the speech queue.
    func append(_ sample: CMSampleBuffer)
    func stop()
}

/// Copies capture audio out of a CMSampleBuffer and resamples it to the analyzer's format.
final class PCMConverter {
    let outputFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?

    init(outputFormat: AVAudioFormat) { self.outputFormat = outputFormat }

    static func pcmBuffer(from sample: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let description = sample.formatDescription,
              description.audioStreamBasicDescription?.mFormatID == kAudioFormatLinearPCM else { return nil }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        let frames = AVAudioFrameCount(sample.numSamples)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList)
        return status == noErr ? buffer : nil
    }

    func convert(_ sample: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let input = Self.pcmBuffer(from: sample) else { return nil }
        return convert(input)
    }

    func convert(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if input.format == outputFormat { return input }
        if converter == nil || inputFormat != input.format {
            converter = AVAudioConverter(from: input.format, to: outputFormat)
            inputFormat = input.format
        }
        guard let converter else { return nil }
        let ratio = outputFormat.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount((Double(input.frameLength) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0 else { return nil }
        return output
    }
}

@available(macOS 26.0, *)
private final class AnalyzerBackend: SpeechBackend, @unchecked Sendable {
    private let analyzer: SpeechAnalyzer
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let converter: PCMConverter
    private let results: Task<Void, Never>

    private init(analyzer: SpeechAnalyzer, continuation: AsyncStream<AnalyzerInput>.Continuation,
                 converter: PCMConverter, results: Task<Void, Never>) {
        self.analyzer = analyzer
        self.continuation = continuation
        self.converter = converter
        self.results = results
    }

    static func make(locale: Locale, emit: @escaping (SpeechEvent) -> Void, downloading: @escaping () -> Void) async throws -> AnalyzerBackend {
        guard SpeechTranscriber.isAvailable else { throw SpeechFailure("SpeechTranscriber is unavailable on this Mac.") }
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw SpeechFailure("SpeechTranscriber doesn’t support \(locale.identifier).")
        }
        // .fastResults matters: without it the first words arrive about 3 seconds later.
        let transcriber = SpeechTranscriber(locale: supported, transcriptionOptions: [],
                                            reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
        let installed = await SpeechTranscriber.installedLocales
        if !installed.contains(where: { $0.identifier(.bcp47) == supported.identifier(.bcp47) }) {
            downloading()
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw SpeechFailure("No audio format for SpeechAnalyzer.")
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber],
                                      options: .init(priority: .userInitiated, modelRetention: .lingering))
        try await analyzer.prepareToAnalyze(in: format)
        let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .bufferingNewest(128))
        try await analyzer.start(inputSequence: stream)
        let results = Task {
            do {
                for try await result in transcriber.results {
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    emit(result.isFinal ? .final(text) : .volatile(text))
                }
            } catch where !(error is CancellationError) {
                NSLog("Webcam speech: results ended: %@", "\(error)")
            } catch {}
        }
        return AnalyzerBackend(analyzer: analyzer, continuation: continuation,
                               converter: PCMConverter(outputFormat: format), results: results)
    }

    func append(_ sample: CMSampleBuffer) {
        guard let buffer = converter.convert(sample) else { return }
        continuation.yield(AnalyzerInput(buffer: buffer))
    }

    func stop() {
        continuation.finish()
        let analyzer = analyzer
        let results = results
        Task {
            await analyzer.cancelAndFinishNow()
            results.cancel()
        }
    }
}

/// SFSpeechRecognizer with on-device recognition. Each task is short: it rolls over after
/// a pause or 55 seconds and reports what it heard as final text.
private final class LegacyBackend: SpeechBackend {
    private let recognizer: SFSpeechRecognizer
    private let queue: DispatchQueue
    private let emit: (SpeechEvent) -> Void
    private let fail: (String) -> Void
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var generation = 0
    private var text = ""
    private var lastChange: TimeInterval = 0
    private var started: TimeInterval = 0
    private var failures = 0
    private var retryAfter: TimeInterval = 0
    private var stopped = false

    static let pause: TimeInterval = 1.2
    static let maxTask: TimeInterval = 55

    init(recognizer: SFSpeechRecognizer, queue: DispatchQueue, emit: @escaping (SpeechEvent) -> Void, fail: @escaping (String) -> Void) {
        self.recognizer = recognizer
        self.queue = queue
        self.emit = emit
        self.fail = fail
        let callbacks = OperationQueue()
        callbacks.underlyingQueue = queue
        callbacks.maxConcurrentOperationCount = 1
        recognizer.queue = callbacks
        recognizer.defaultTaskHint = .dictation
    }

    private func begin() {
        generation += 1
        let g = generation
        let r = SFSpeechAudioBufferRecognitionRequest()
        r.requiresOnDeviceRecognition = true
        r.shouldReportPartialResults = true
        r.addsPunctuation = true
        r.taskHint = .dictation
        request = r
        text = ""
        started = ProcessInfo.processInfo.systemUptime
        lastChange = started
        task = recognizer.recognitionTask(with: r) { [weak self] result, error in
            self?.handle(g, result, error)
        }
    }

    func append(_ sample: CMSampleBuffer) {
        guard !stopped else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if request == nil {
            guard now >= retryAfter else { return }
            begin()
        }
        request?.appendAudioSampleBuffer(sample)
        if !text.isEmpty && (now - lastChange > Self.pause || now - started > Self.maxTask) { roll() }
    }

    /// Commits the current hypothesis and starts fresh on the next buffer.
    private func roll() {
        if !text.isEmpty { emit(.final(text)) }
        text = ""
        generation += 1
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
    }

    private func handle(_ g: Int, _ result: SFSpeechRecognitionResult?, _ error: Error?) {
        guard g == generation, !stopped else { return }
        if let result {
            failures = 0
            let latest = result.bestTranscription.formattedString
            if latest != text {
                text = latest
                lastChange = ProcessInfo.processInfo.systemUptime
                if !result.isFinal { emit(.volatile(latest)) }
            }
            if result.isFinal { roll() }
        } else if error != nil {
            // "No speech detected" and similar end the task. Restart quietly, back off on repeats.
            roll()
            failures += 1
            retryAfter = ProcessInfo.processInfo.systemUptime + min(5, 0.25 * Double(failures))
            if failures == 8 { fail("Speech recognition keeps failing. Check Dictation in System Settings.") }
        }
    }

    func stop() {
        stopped = true
        generation += 1
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
    }
}
