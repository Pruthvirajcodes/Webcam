import AVFoundation
import CoreMedia
import Speech

enum SpeechState: Equatable {
    case starting
    case downloading(progress: Double?, detail: String)
    case listening(engine: String)
    case unavailable(String)
}

/// Engine selection strategy for `SpeechEngine`.
enum SpeechEnginePreference: Equatable {
    /// On-device NVIDIA Parakeet TDT 0.6B v2 INT8 + Silero VAD v5 + AudioConditioner (sherpa-onnx).
    /// Starts Apple Speech (en_US) immediately on first launch while Parakeet downloads, then hot-swaps.
    case parakeet
    /// Apple SpeechAnalyzer with DictationTranscriber (~250ms cadence, ~570ms TTFW, live biasing).
    /// Falls back to SpeechTranscriber, then SFSpeechRecognizer.
    case lowLatency
    /// SpeechAnalyzer with SpeechTranscriber (richer formatting, ~960ms chunk cadence).
    case highAccuracy
    /// SFSpeechRecognizer on-device with contextualStrings and overlapping dual-task handoff.
    case legacy
}

/// On-device English speech recognition fed by capture audio.
/// Uses SpeechAnalyzer (`DictationTranscriber` by default on macOS 26+ for ~250ms streaming
/// latency and live vocabulary biasing), falling back to `SpeechTranscriber` or `SFSpeechRecognizer`.
final class SpeechEngine: @unchecked Sendable {
    let locale: Locale
    let preference: SpeechEnginePreference
    let modelManager: SpeechModelManager
    var onEvent: (SpeechEvent) -> Void = { _ in }
    var onState: (SpeechState) -> Void = { _ in }
    /// Optional secondary status banner (e.g. background Parakeet download progress while Apple Speech bridges live).
    var onBanner: ((String?) -> Void)?
    /// Optional normalized voice level in `0...1`, throttled to ~18 Hz on `callbackQueue`.
    var onAudioLevel: ((Float) -> Void)?

    /// Overrides the legacy `SFSpeechRecognizer` rolling task duration (defaults to 55s).
    /// Useful for testing seamless dual-task handoffs on short clips.
    var legacyMaxTaskDuration: TimeInterval = LegacyBackend.defaultMaxTask

    private let callbackQueue: DispatchQueue
    private let queue = DispatchQueue(label: "Webcam.speech", qos: .userInitiated)
    private let lock = NSLock()
    private var pending = 0
    private var stopped = false
    private var backend: SpeechBackend?
    private var usingParakeetBackend = false
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var contextualStrings: [String] = []
    private var lastLevelReport: TimeInterval = 0
    private var smoothedLevel: Float = 0

    /// Buffers waiting for the speech queue. Past this, speech drops audio instead of
    /// holding capture buffers. Recording never waits on speech.
    static let maxPending = 48
    /// Maximum contextual phrases accepted by Apple's on-device decoders.
    static let maxContextualStrings = 100
    /// Minimum interval between `onAudioLevel` callbacks (~18 Hz).
    private static let levelReportInterval: TimeInterval = 0.055

    convenience init(locale: Locale, preferLegacy: Bool = false, callbackQueue: DispatchQueue = .main) {
        self.init(locale: locale, preference: preferLegacy ? .legacy : .lowLatency, callbackQueue: callbackQueue)
    }

    init(
        locale: Locale,
        preference: SpeechEnginePreference,
        modelManager: SpeechModelManager = .shared,
        callbackQueue: DispatchQueue = .main
    ) {
        self.locale = locale
        self.preference = preference
        self.modelManager = modelManager
        self.callbackQueue = callbackQueue
    }

    static func resolveLocale(_ identifier: String) -> Locale {
        if !identifier.isEmpty { return Locale(identifier: identifier) }
        // Always default Apple Speech fallback to en_US: en_IN deletes 42–72% of words on real Brio audio.
        return Locale(identifier: "en_US")
    }

    /// Updates on-device vocabulary biasing phrases (e.g. upcoming teleprompter jargon, names,
    /// acronyms). Safe to call before `start()` or live mid-stream; no-op when unchanged.
    func updateContextualStrings(_ phrases: [String]) {
        let sanitized = Self.sanitizeContextStrings(phrases)
        queue.async {
            guard !self.isStopped, sanitized != self.contextualStrings else { return }
            self.contextualStrings = sanitized
            self.backend?.updateContextualStrings(sanitized)
        }
    }

    func start() {
        report(.starting)
        queue.async {
            self.installMemoryPressureGuard()
            switch self.preference {
            case .parakeet:
                self.startParakeetOrBridge()
            case .lowLatency:
                if #available(macOS 26.0, *) {
                    self.startDictationAnalyzer()
                } else {
                    self.startLegacy()
                }
            case .highAccuracy:
                if #available(macOS 26.0, *) {
                    self.startSpeechTranscriberAnalyzer()
                } else {
                    self.startLegacy()
                }
            case .legacy:
                self.startLegacy()
            }
        }
    }

    /// Native teardown still in flight on background queues. Quitting waits on it, because
    /// `exit` runs onnxruntime's static destructors and a decoder still being freed aborts.
    static let teardown = DispatchGroup()

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        Self.teardown.enter()
        queue.async {
            self.memoryPressureSource?.cancel()
            self.memoryPressureSource = nil
            self.usingParakeetBackend = false
            self.backend?.stop()
            self.backend = nil
            Self.teardown.leave()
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
            guard !self.isStopped else { return }
            if !self.usingParakeetBackend {
                self.updateAudioLevel(sample)
            }
            self.backend?.append(sample)
        }
    }

    /// Computes a perceptual normalized RMS audio level (`0...1`) directly from a Linear PCM
    /// `CMSampleBuffer` (float32 or int16, mono or multi-channel, interleaved or planar).
    static func rmsLevel(of sample: CMSampleBuffer) -> Float {
        guard let desc = sample.formatDescription,
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(desc) else { return 0 }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return 0 }
        let frames = sample.numSamples
        guard frames > 0 else { return 0 }

        var blockBuffer: CMBlockBuffer?
        var listSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sample,
            bufferListSizeNeededOut: &listSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard listSize > 0 else { return 0 }
        let rawList = UnsafeMutableRawPointer.allocate(byteCount: listSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawList.deallocate() }
        let listPtr = rawList.bindMemory(to: AudioBufferList.self, capacity: 1)
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sample,
            bufferListSizeNeededOut: nil,
            bufferListOut: listPtr,
            bufferListSize: listSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return 0 }
        let buffers = UnsafeMutableAudioBufferListPointer(listPtr)
        guard let firstBuf = buffers.first, let data = firstBuf.mData, firstBuf.mDataByteSize > 0 else { return 0 }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSignedInt = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        let bits = asbd.mBitsPerChannel

        var sum: Double = 0
        var sumSq: Double = 0
        var count = 0

        if isFloat && bits == 32 {
            let total = Int(firstBuf.mDataByteSize) / MemoryLayout<Float>.size
            let stride = max(1, total / 256)
            let ptr = data.assumingMemoryBound(to: Float.self)
            var idx = 0
            while idx < total {
                let v = Double(ptr[idx])
                sum += v
                sumSq += v * v
                count += 1
                idx += stride
            }
        } else if isSignedInt && bits == 16 {
            let total = Int(firstBuf.mDataByteSize) / MemoryLayout<Int16>.size
            let stride = max(1, total / 256)
            let ptr = data.assumingMemoryBound(to: Int16.self)
            let scale = 1.0 / 32768.0
            var idx = 0
            while idx < total {
                let v = Double(ptr[idx]) * scale
                sum += v
                sumSq += v * v
                count += 1
                idx += stride
            }
        } else {
            return 0
        }

        guard count > 0 else { return 0 }
        // Remove per-buffer DC offset so hardware bias (e.g. Brio 100's -42.1 dBFS DC) never lights up idle silence.
        let mean = sum / Double(count)
        let variance = max(0.0, (sumSq / Double(count)) - mean * mean)
        let rms = sqrt(variance)
        if rms <= 1e-6 { return 0 }
        // Map -52 dBFS → 0.0 and -6 dBFS → 1.0 for natural visual voice-activity dynamics.
        let db = 20.0 * log10(rms)
        let normalized = (db + 52.0) / 46.0
        return Float(min(1.0, max(0.0, normalized)))
    }

    private func updateAudioLevel(_ sample: CMSampleBuffer) {
        guard onAudioLevel != nil else { return }
        let raw = Self.rmsLevel(of: sample)
        // Fast attack on speech onset, smooth release on silence.
        smoothedLevel = raw >= smoothedLevel ? (0.65 * raw + 0.35 * smoothedLevel) : (0.25 * raw + 0.75 * smoothedLevel)
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastLevelReport >= Self.levelReportInterval else { return }
        lastLevelReport = now
        let level = smoothedLevel < 0.01 ? 0 : smoothedLevel
        callbackQueue.async {
            if !self.isStopped { self.onAudioLevel?(level) }
        }
    }

    private static func sanitizeContextStrings(_ phrases: [String]) -> [String] {
        var out: [String] = []
        var seen: Set<String> = []
        for raw in phrases {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            out.append(trimmed)
            if out.count >= maxContextualStrings { break }
        }
        return out
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func report(_ state: SpeechState) {
        callbackQueue.async { if !self.isStopped { self.onState(state) } }
    }

    private func reportBanner(_ text: String?) {
        callbackQueue.async { if !self.isStopped { self.onBanner?(text) } }
    }

    private func reportConditionedLevel(_ raw: Float) {
        guard onAudioLevel != nil else { return }
        smoothedLevel = raw >= smoothedLevel ? (0.65 * raw + 0.35 * smoothedLevel) : (0.25 * raw + 0.75 * smoothedLevel)
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastLevelReport >= Self.levelReportInterval else { return }
        lastLevelReport = now
        let level = smoothedLevel < 0.01 ? 0 : smoothedLevel
        callbackQueue.async {
            if !self.isStopped { self.onAudioLevel?(level) }
        }
    }

    private func emit(_ event: SpeechEvent) {
        callbackQueue.async { if !self.isStopped { self.onEvent(event) } }
    }

    private func installMemoryPressureGuard() {
        guard memoryPressureSource == nil else { return }
        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.critical], queue: queue)
        src.setEventHandler { [weak self] in
            guard let self, !self.isStopped, self.usingParakeetBackend else { return }
            NSLog("Webcam speech: critical memory pressure — falling back from Parakeet v2 to Apple Speech (en_US)")
            self.usingParakeetBackend = false
            self.backend?.stop()
            self.backend = nil
            self.reportBanner("Low memory · switched to Apple Speech")
            if #available(macOS 26.0, *) {
                self.startDictationAnalyzer()
            } else {
                self.startLegacy()
            }
        }
        memoryPressureSource = src
        src.resume()
    }

    private func startParakeetOrBridge() {
        if let paths = modelManager.resolvedParakeetPaths() {
            loadParakeetBackend(paths: paths, hotSwapBanner: false)
            return
        }
        // Instant-start usability: start Apple Speech (en_US) right away while downloading Parakeet v2 in background.
        reportBanner("Downloading Parakeet v2…")
        if #available(macOS 26.0, *) {
            startDictationAnalyzer()
        } else {
            startLegacy()
        }
        modelManager.ensureParakeetReady(
            onProgress: { [weak self] _, detail in
                self?.reportBanner(detail)
            },
            completion: { [weak self] result in
                guard let self else { return }
                self.queue.async {
                    guard !self.isStopped else { return }
                    switch result {
                    case .success(let paths):
                        self.loadParakeetBackend(paths: paths, hotSwapBanner: true)
                    case .failure(let error):
                        NSLog("Webcam speech: Parakeet download failed (%@); staying on Apple Speech", "\(error)")
                        self.reportBanner("Using Apple Speech · \(error.localizedDescription)")
                        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak engine = self] in
                            engine?.reportBanner(nil)
                        }
                    }
                }
            }
        )
    }

    private func loadParakeetBackend(paths: ParakeetModelPaths, hotSwapBanner: Bool) {
        let initialContext = contextualStrings
        let speechQ = queue
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self, !self.isStopped else { return }
            do {
                let b = try SherpaParakeetBackend(
                    paths: paths,
                    speechQueue: speechQ,
                    contextualStrings: initialContext,
                    onLevel: { [weak self] lvl in self?.reportConditionedLevel(lvl) },
                    emit: { [weak self] ev in self?.emit(ev) }
                )
                speechQ.async {
                    if self.isStopped { b.stop(); return }
                    let old = self.backend
                    self.backend = b
                    self.usingParakeetBackend = true
                    old?.stop()
                    if self.contextualStrings != initialContext {
                        b.updateContextualStrings(self.contextualStrings)
                    }
                    self.report(.listening(engine: "Parakeet v2"))
                    if hotSwapBanner {
                        self.reportBanner("Parakeet v2 ready")
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak engine = self] in
                            engine?.reportBanner(nil)
                        }
                    } else {
                        self.reportBanner(nil)
                    }
                }
            } catch {
                NSLog("Webcam speech: Parakeet init failed (%@); falling back to Apple Speech", "\(error)")
                speechQ.async {
                    guard !self.isStopped else { return }
                    self.usingParakeetBackend = false
                    self.reportBanner(nil)
                    if self.backend == nil {
                        if #available(macOS 26.0, *) {
                            self.startDictationAnalyzer()
                        } else {
                            self.startLegacy()
                        }
                    }
                }
            }
        }
    }

    @available(macOS 26.0, *)
    private func startDictationAnalyzer() {
        let locale = locale
        let initialContext = contextualStrings
        Task { [self] in
            do {
                let b = try await DictationBackend.make(
                    locale: locale,
                    contextualStrings: initialContext,
                    emit: { [weak self] in self?.emit($0) },
                    downloading: { [weak self] in self?.report(.downloading(progress: nil, detail: "Downloading Apple speech model…")) }
                )
                queue.async {
                    if self.isStopped || self.usingParakeetBackend { b.stop(); return }
                    self.backend = b
                    if self.contextualStrings != initialContext {
                        b.updateContextualStrings(self.contextualStrings)
                    }
                    self.report(.listening(engine: "SpeechAnalyzer (Dictation)"))
                }
            } catch {
                NSLog("Webcam speech: DictationTranscriber unavailable (%@); trying SpeechTranscriber", "\(error)")
                queue.async {
                    if !self.isStopped && !self.usingParakeetBackend { self.startSpeechTranscriberAnalyzer() }
                }
            }
        }
    }

    @available(macOS 26.0, *)
    private func startSpeechTranscriberAnalyzer() {
        let locale = locale
        let initialContext = contextualStrings
        Task { [self] in
            do {
                let b = try await AnalyzerBackend.make(
                    locale: locale,
                    contextualStrings: initialContext,
                    emit: { [weak self] in self?.emit($0) },
                    downloading: { [weak self] in self?.report(.downloading(progress: nil, detail: "Downloading Apple speech model…")) }
                )
                queue.async {
                    if self.isStopped || self.usingParakeetBackend { b.stop(); return }
                    self.backend = b
                    if self.contextualStrings != initialContext {
                        b.updateContextualStrings(self.contextualStrings)
                    }
                    self.report(.listening(engine: "SpeechAnalyzer"))
                }
            } catch {
                NSLog("Webcam speech: SpeechAnalyzer unavailable (%@); using SFSpeechRecognizer", "\(error)")
                queue.async { if !self.isStopped && !self.usingParakeetBackend { self.startLegacy() } }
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
        let b = LegacyBackend(
            recognizer: recognizer,
            queue: queue,
            contextualStrings: contextualStrings,
            maxTask: legacyMaxTaskDuration,
            emit: { [weak self] in self?.emit($0) },
            fail: { [weak self] in self?.report(.unavailable($0)) }
        )
        backend = b
        report(.listening(engine: "SFSpeechRecognizer"))
    }

    static let deniedMessage = "Allow Speech Recognition in System Settings → Privacy & Security."
}

struct SpeechFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Pure, deterministic suffix-prefix deduplication for overlapping speech recognition tasks.
enum SpeechOverlap {
    /// Strips the longest suffix of `committedTailTokens` that matches the prefix of `incoming`'s
    /// display words (using canonical token matching so punctuation/casing/minor ASR slips still dedupe).
    /// Returns the remaining text and how many leading display words were stripped.
    static func stripOverlap(committedTailTokens: [String], incoming: String) -> (text: String, strippedWords: Int) {
        let display = SpeechText.displayWords(incoming)
        guard !committedTailTokens.isEmpty, !display.isEmpty else { return (incoming, 0) }

        // Flatten incoming display words into canonical tokens with back-references to display word index.
        var inTokens: [(tok: String, wordIdx: Int)] = []
        for (wi, w) in display.enumerated() {
            for t in SpeechText.tokens(w) { inTokens.append((t, wi)) }
        }
        guard !inTokens.isEmpty else { return ("", display.count) }

        let maxMatch = min(committedTailTokens.count, inTokens.count)
        var bestLen = 0
        var bestWordEnd = 0

        // Search longest suffix of committedTailTokens matching prefix of inTokens.
        // Endpoints (k == 0 and k == len - 1) must match cleanly so we never swallow the first new word;
        // longer overlaps (≥ 4 tokens) tolerate at most 1 interior fuzzy mismatch.
        for len in stride(from: maxMatch, through: 1, by: -1) {
            let tailStart = committedTailTokens.count - len
            var exactOrFuzzy = true
            var mismatches = 0
            let maxMismatches = len >= 4 ? 1 : 0
            for k in 0..<len {
                let a = committedTailTokens[tailStart + k]
                let b = inTokens[k].tok
                if !SpeechText.matches(a, b) {
                    if k == 0 || k == len - 1 { exactOrFuzzy = false; break }
                    mismatches += 1
                    if mismatches > maxMismatches { exactOrFuzzy = false; break }
                }
            }
            if exactOrFuzzy {
                let lastWord = inTokens[len - 1].wordIdx
                bestLen = len
                bestWordEnd = lastWord + 1
                break
            }
        }

        // Also tolerate a 1-token jitter at the very end of committedTailTokens (e.g., task A had one
        // trailing partial syllable that task B replaced).
        if bestLen == 0, committedTailTokens.count >= 3, inTokens.count >= 2 {
            let trimmedTail = Array(committedTailTokens.dropLast())
            let retry = stripOverlap(committedTailTokens: trimmedTail, incoming: incoming)
            if retry.strippedWords >= 2 { return retry }
        }

        guard bestWordEnd > 0 else { return (incoming, 0) }
        let remaining = display.dropFirst(min(bestWordEnd, display.count)).joined(separator: " ")
        return (remaining, min(bestWordEnd, display.count))
    }

    static func stripOverlap(committed: String, incoming: String) -> String {
        let tailWords = SpeechText.displayWords(committed).suffix(16).joined(separator: " ")
        let tailTokens = SpeechText.spokenTokens(tailWords)
        return stripOverlap(committedTailTokens: tailTokens, incoming: incoming).text
    }
}

protocol SpeechBackend: AnyObject {
    /// Called on the speech queue.
    func append(_ sample: CMSampleBuffer)
    func updateContextualStrings(_ phrases: [String])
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

/// Low-latency macOS 26+ backend powered by `SpeechAnalyzer` + `DictationTranscriber`.
/// Delivers ~250ms streaming word updates (~570ms TTFW), automatic pause finalization,
/// unlimited session duration, and live mid-stream `AnalysisContext` vocabulary biasing.
@available(macOS 26.0, *)
private final class DictationBackend: SpeechBackend, @unchecked Sendable {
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

    static func make(locale: Locale, contextualStrings: [String],
                     emit: @escaping (SpeechEvent) -> Void,
                     downloading: @escaping () -> Void) async throws -> DictationBackend {
        guard let supported = await DictationTranscriber.supportedLocale(equivalentTo: locale) else {
            throw SpeechFailure("DictationTranscriber doesn’t support \(locale.identifier).")
        }
        let transcriber = DictationTranscriber(
            locale: supported,
            contentHints: [],
            transcriptionOptions: [.punctuation],
            reportingOptions: [.volatileResults, .frequentFinalization],
            attributeOptions: []
        )
        let installed = await DictationTranscriber.installedLocales
        if !installed.contains(where: { $0.identifier(.bcp47) == supported.identifier(.bcp47) }) {
            downloading()
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw SpeechFailure("No audio format for DictationTranscriber.")
        }
        let ctx = AnalysisContext()
        if !contextualStrings.isEmpty {
            ctx.contextualStrings[.general] = contextualStrings
        }
        let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .bufferingNewest(128))
        let analyzer = SpeechAnalyzer(
            inputSequence: stream,
            modules: [transcriber],
            options: .init(priority: .userInitiated, modelRetention: .lingering),
            analysisContext: ctx
        )
        try await analyzer.prepareToAnalyze(in: format)
        let results = Task {
            var lastVolatile = ""
            do {
                for try await result in transcriber.results {
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    if result.isFinal {
                        lastVolatile = ""
                        if !text.isEmpty { emit(.final(text)) }
                    } else if !text.isEmpty && text != lastVolatile {
                        lastVolatile = text
                        emit(.volatile(text))
                    }
                }
            } catch where !(error is CancellationError) {
                NSLog("Webcam speech: dictation results ended: %@", "\(error)")
            } catch {}
        }
        return DictationBackend(
            analyzer: analyzer,
            continuation: continuation,
            converter: PCMConverter(outputFormat: format),
            results: results
        )
    }

    func append(_ sample: CMSampleBuffer) {
        guard let buffer = converter.convert(sample) else { return }
        continuation.yield(AnalyzerInput(buffer: buffer))
    }

    func updateContextualStrings(_ phrases: [String]) {
        let analyzer = analyzer
        Task {
            let ctx = AnalysisContext()
            ctx.contextualStrings[.general] = phrases
            try? await analyzer.setContext(ctx)
        }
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

/// Fallback / high-accuracy macOS 26+ backend powered by `SpeechAnalyzer` + `SpeechTranscriber`.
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

    static func make(locale: Locale, contextualStrings: [String],
                     emit: @escaping (SpeechEvent) -> Void,
                     downloading: @escaping () -> Void) async throws -> AnalyzerBackend {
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
        if !contextualStrings.isEmpty {
            let ctx = AnalysisContext()
            ctx.contextualStrings[.general] = contextualStrings
            try? await analyzer.setContext(ctx)
        }
        try await analyzer.prepareToAnalyze(in: format)
        let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .bufferingNewest(128))
        try await analyzer.start(inputSequence: stream)
        let results = Task {
            var lastVolatile = ""
            do {
                for try await result in transcriber.results {
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    if result.isFinal {
                        lastVolatile = ""
                        if !text.isEmpty { emit(.final(text)) }
                    } else if !text.isEmpty && text != lastVolatile {
                        lastVolatile = text
                        emit(.volatile(text))
                    }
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

    func updateContextualStrings(_ phrases: [String]) {
        let analyzer = analyzer
        Task {
            let ctx = AnalysisContext()
            ctx.contextualStrings[.general] = phrases
            try? await analyzer.setContext(ctx)
        }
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

/// On-device `SFSpeechRecognizer` with `contextualStrings` biasing and seamless rolling handoff
/// before Apple's ~60s task limit. Keeps a ~1.5s rolling audio ring buffer so when a task rolls
/// mid-sentence, the fresh task replays the last ~1.5s of audio instantly for acoustic continuity
/// while `SpeechOverlap` deduplicates the boundary words cleanly (never drops or doubles words,
/// and never violates Apple's single-task-per-recognizer limit).
private final class LegacyBackend: SpeechBackend {
    private let recognizer: SFSpeechRecognizer
    private let queue: DispatchQueue
    private let emit: (SpeechEvent) -> Void
    private let fail: (String) -> Void
    private var contextualStrings: [String]
    private let maxTask: TimeInterval
    private let overlapSeconds: TimeInterval

    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var taskSerial = 0
    private var primaryID = 0
    private var rawText = ""
    private var emittedText = ""
    private var lastChange: TimeInterval = 0
    private var started: TimeInterval = 0
    private var overlapAnchor: [String] = []
    private var lockedStripWords: Int?

    // Rolling ring buffer of recent capture audio (~1.5s) for seamless mid-sentence handoff replay.
    private var recentAudio: [(sample: CMSampleBuffer, duration: Double)] = []
    private var recentDuration: Double = 0

    private var failures = 0
    private var retryAfter: TimeInterval = 0
    private var stopped = false

    static let pause: TimeInterval = 1.2
    static let defaultMaxTask: TimeInterval = 55
    static let defaultOverlapSeconds: TimeInterval = 1.5

    init(recognizer: SFSpeechRecognizer, queue: DispatchQueue,
         contextualStrings: [String] = [],
         maxTask: TimeInterval = LegacyBackend.defaultMaxTask,
         emit: @escaping (SpeechEvent) -> Void,
         fail: @escaping (String) -> Void) {
        self.recognizer = recognizer
        self.queue = queue
        self.contextualStrings = contextualStrings
        self.maxTask = max(2.0, maxTask)
        self.overlapSeconds = min(Self.defaultOverlapSeconds, self.maxTask * 0.45)
        self.emit = emit
        self.fail = fail
        let callbacks = OperationQueue()
        callbacks.underlyingQueue = queue
        callbacks.maxConcurrentOperationCount = 1
        recognizer.queue = callbacks
        recognizer.defaultTaskHint = .dictation
    }

    private func makeRequest() -> SFSpeechAudioBufferRecognitionRequest {
        let r = SFSpeechAudioBufferRecognitionRequest()
        r.requiresOnDeviceRecognition = true
        r.shouldReportPartialResults = true
        r.addsPunctuation = true
        r.taskHint = .dictation
        if !contextualStrings.isEmpty { r.contextualStrings = contextualStrings }
        return r
    }

    private func beginTask(now: TimeInterval, anchor: [String], replayBuffers: [CMSampleBuffer]) {
        taskSerial += 1
        let id = taskSerial
        primaryID = id
        let r = makeRequest()
        request = r
        rawText = ""
        emittedText = ""
        overlapAnchor = anchor
        lockedStripWords = nil
        started = now
        lastChange = now
        task = recognizer.recognitionTask(with: r) { [weak self] result, error in
            self?.handlePrimary(id, result, error)
        }
        for buf in replayBuffers {
            r.appendAudioSampleBuffer(buf)
        }
    }

    func updateContextualStrings(_ phrases: [String]) {
        contextualStrings = phrases
        if rawText.isEmpty && request != nil {
            cancelPrimary()
        }
    }

    private func recordRecent(_ sample: CMSampleBuffer) {
        let rate = sample.formatDescription?.audioStreamBasicDescription?.mSampleRate ?? 48000
        let dur = rate > 0 ? Double(sample.numSamples) / rate : 0.021
        recentAudio.append((sample, dur))
        recentDuration += dur
        while recentDuration > overlapSeconds && recentAudio.count > 1 {
            recentDuration -= recentAudio.removeFirst().duration
        }
    }

    func append(_ sample: CMSampleBuffer) {
        guard !stopped else { return }
        let now = ProcessInfo.processInfo.systemUptime
        recordRecent(sample)

        if request == nil {
            guard now >= retryAfter else { return }
            beginTask(now: now, anchor: [], replayBuffers: [])
        }
        request?.appendAudioSampleBuffer(sample)

        // Approaching Apple's ~60s task limit during active speech: seamless overlap handoff!
        if !emittedText.isEmpty && now - started >= maxTask {
            rollWithOverlap(now: now)
            return
        }

        // Natural silence pause: commit cleanly without overlap.
        if !emittedText.isEmpty && now - lastChange > Self.pause {
            rollClean()
        }
    }

    private func stripPrefix(from incoming: String) -> String {
        if let locked = lockedStripWords {
            let words = SpeechText.displayWords(incoming)
            return words.dropFirst(min(locked, words.count)).joined(separator: " ")
        }
        guard !overlapAnchor.isEmpty else { return incoming }
        let (stripped, count) = SpeechOverlap.stripOverlap(committedTailTokens: overlapAnchor, incoming: incoming)
        let incomingCount = SpeechText.displayWords(incoming).count
        if count > 0 && incomingCount >= count + 4 {
            lockedStripWords = count
        }
        return stripped
    }

    /// Commits current speech, ends the old task, and immediately starts a fresh task seeded
    /// with the last ~1.5s of audio so syllables right across the boundary decode seamlessly.
    private func rollWithOverlap(now: TimeInterval) {
        let committed = emittedText
        if !committed.isEmpty { emit(.final(committed)) }
        let tailDisplay = SpeechText.displayWords(committed).suffix(16).joined(separator: " ")
        let anchor = SpeechText.spokenTokens(tailDisplay)
        let replay = recentAudio.map(\.sample)
        cancelPrimary()
        beginTask(now: now, anchor: anchor, replayBuffers: replay)
    }

    /// Commits the current hypothesis on silence/final and starts fresh on the next buffer.
    private func rollClean() {
        if !emittedText.isEmpty { emit(.final(emittedText)) }
        recentAudio.removeAll(keepingCapacity: true)
        recentDuration = 0
        cancelPrimary()
    }

    private func cancelPrimary() {
        rawText = ""
        emittedText = ""
        overlapAnchor = []
        lockedStripWords = nil
        primaryID = 0
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
    }

    private func handlePrimary(_ id: Int, _ result: SFSpeechRecognitionResult?, _ error: Error?) {
        guard id == primaryID, !stopped else { return }
        if let result {
            failures = 0
            let latestRaw = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !latestRaw.isEmpty && latestRaw != rawText {
                rawText = latestRaw
                let stripped = stripPrefix(from: latestRaw)
                if stripped != emittedText {
                    emittedText = stripped
                    lastChange = ProcessInfo.processInfo.systemUptime
                    if !result.isFinal && !stripped.isEmpty { emit(.volatile(stripped)) }
                }
            }
            if result.isFinal { rollClean() }
        } else if error != nil {
            // "No speech detected" and similar end the task. Restart quietly, back off on repeats.
            rollClean()
            failures += 1
            retryAfter = ProcessInfo.processInfo.systemUptime + min(5, 0.25 * Double(failures))
            if failures == 8 { fail("Speech recognition keeps failing. Check Dictation in System Settings.") }
        }
    }

    func stop() {
        stopped = true
        recentAudio.removeAll()
        recentDuration = 0
        cancelPrimary()
    }
}
