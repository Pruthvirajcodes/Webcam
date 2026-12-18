import AVFoundation
import CoreMedia
import CryptoKit
import Foundation

// MARK: - Model Paths & Manager

struct ParakeetModelPaths: Sendable, Equatable {
    let encoderInt8: String
    let decoderInt8: String
    let joinerInt8: String
    let tokensTxt: String
    let sileroVadV5Onnx: String
}

/// Manages on-demand downloading, streaming SHA-256 verification, and atomic installation
/// of Parakeet TDT 0.6B v2 INT8 (~460 MiB) + Silero VAD v5 (2.2 MiB) into
/// `~/Library/Application Support/Webcam/Models/`.
final class SpeechModelManager: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = SpeechModelManager()

    struct ModelSpec {
        let name: String
        let url: URL
        let expectedBytes: Int64
        let sha256: String
    }

    static let parakeetSpec = ModelSpec(
        name: "sherpa-onnx-nemo-parakeet-tdt-0.6b-v2-int8",
        url: URL(string: "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-nemo-parakeet-tdt-0.6b-v2-int8.tar.bz2")!,
        expectedBytes: 482_440_461,
        sha256: "6fc4426b54aa549a0019b8a75b8dea59164e71790a37ac56a045ad57f915f714"
    )

    static let sileroVadV5Spec = ModelSpec(
        name: "silero_vad_v5.onnx",
        url: URL(string: "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad_v5.onnx")!,
        expectedBytes: 2_313_101,
        sha256: "6b99cbfd39246b6706f98ec13c7c50c6b299181f2474fa05cbc8046acc274396"
    )

    static let requiredParakeetFiles = [
        "encoder.int8.onnx",
        "decoder.int8.onnx",
        "joiner.int8.onnx",
        "tokens.txt"
    ]

    let rootFolder: URL
    private let lock = NSLock()
    private var activeTask: URLSessionDownloadTask?
    private var activeSession: URLSession?
    private var downloadContinuations: [(Result<ParakeetModelPaths, Error>) -> Void] = []
    private var progressHandlers: [(Double, String) -> Void] = []
    private var downloadContinuation: CheckedContinuation<URL, Error>?
    private var currentProgressBase: Double = 0
    private var currentProgressSpan: Double = 1
    private var currentLabel: String = "Downloading Parakeet v2…"
    private var isDownloadingFlag = false
    private var cancelled = false

    static let defaultModelsFolder: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Webcam/Models", isDirectory: true)

    init(rootFolder: URL? = nil) {
        if let explicit = rootFolder {
            self.rootFolder = explicit
        } else if let envDir = ProcessInfo.processInfo.environment["WEBCAM_MODELS_DIR"], !envDir.isEmpty {
            self.rootFolder = URL(fileURLWithPath: (envDir as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            self.rootFolder = Self.defaultModelsFolder
        }
        super.init()
    }

    var parakeetDir: URL {
        rootFolder.appendingPathComponent(Self.parakeetSpec.name, isDirectory: true)
    }

    var sileroVadURL: URL {
        rootFolder.appendingPathComponent(Self.sileroVadV5Spec.name, isDirectory: false)
    }

    var isDownloading: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isDownloadingFlag
    }

    var isParakeetReady: Bool {
        resolvedParakeetPaths() != nil
    }

    func resolvedParakeetPaths() -> ParakeetModelPaths? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sileroVadURL.path) else { return nil }
        for f in Self.requiredParakeetFiles {
            guard fm.fileExists(atPath: parakeetDir.appendingPathComponent(f).path) else { return nil }
        }
        return ParakeetModelPaths(
            encoderInt8: parakeetDir.appendingPathComponent("encoder.int8.onnx").path,
            decoderInt8: parakeetDir.appendingPathComponent("decoder.int8.onnx").path,
            joinerInt8: parakeetDir.appendingPathComponent("joiner.int8.onnx").path,
            tokensTxt: parakeetDir.appendingPathComponent("tokens.txt").path,
            sileroVadV5Onnx: sileroVadURL.path
        )
    }

    func installedSizeBytes() -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        if let attrs = try? fm.attributesOfItem(atPath: sileroVadURL.path),
           let sz = attrs[.size] as? NSNumber {
            total += sz.int64Value
        }
        if let e = fm.enumerator(at: parakeetDir, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let url as URL in e {
                if let vals = try? url.resourceValues(forKeys: [.fileSizeKey]), let sz = vals.fileSize {
                    total += Int64(sz)
                }
            }
        }
        return total
    }

    func cleanStaleStaging() {
        let staging = rootFolder.appendingPathComponent(".staging", isDirectory: true)
        try? FileManager.default.removeItem(at: staging)
    }

    func deleteParakeetModels() throws {
        cancelDownload()
        let fm = FileManager.default
        if fm.fileExists(atPath: parakeetDir.path) {
            try fm.removeItem(at: parakeetDir)
        }
        if fm.fileExists(atPath: sileroVadURL.path) {
            try fm.removeItem(at: sileroVadURL)
        }
        cleanStaleStaging()
    }

    func cancelDownload() {
        lock.lock()
        cancelled = true
        let task = activeTask
        activeTask = nil
        lock.unlock()
        task?.cancel()
    }

    /// Ensures both Silero VAD v5 and Parakeet TDT v2 INT8 are installed locally.
    /// Deduplicates concurrent callers cleanly.
    func ensureParakeetReady(
        onProgress: @escaping (Double, String) -> Void,
        completion: @escaping (Result<ParakeetModelPaths, Error>) -> Void
    ) {
        if let existing = resolvedParakeetPaths() {
            completion(.success(existing))
            return
        }

        lock.lock()
        progressHandlers.append(onProgress)
        downloadContinuations.append(completion)
        if isDownloadingFlag {
            lock.unlock()
            return
        }
        isDownloadingFlag = true
        cancelled = false
        lock.unlock()

        Task.detached(priority: .userInitiated) {
            do {
                let paths = try await self.performDownloadAndInstall()
                self.finishAll(.success(paths))
            } catch {
                self.finishAll(.failure(error))
            }
        }
    }

    private func finishAll(_ result: Result<ParakeetModelPaths, Error>) {
        lock.lock()
        isDownloadingFlag = false
        activeTask = nil
        let session = activeSession
        activeSession = nil
        let waiters = downloadContinuations
        downloadContinuations.removeAll()
        progressHandlers.removeAll()
        lock.unlock()
        session?.finishTasksAndInvalidate()
        for cb in waiters { cb(result) }
    }

    private func emitProgress(_ progress: Double, _ detail: String) {
        lock.lock()
        let handlers = progressHandlers
        lock.unlock()
        let clamped = min(1.0, max(0.0, progress))
        for h in handlers { h(clamped, detail) }
    }

    private func performDownloadAndInstall() async throws -> ParakeetModelPaths {
        let fm = FileManager.default
        try fm.createDirectory(at: rootFolder, withIntermediateDirectories: true)

        // Check free disk space (~1.5 GB headroom for archive + extracted weights).
        if let vals = try? rootFolder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let free = vals.volumeAvailableCapacityForImportantUsage,
           free < 1_500_000_000 {
            throw SpeechFailure("Not enough free disk space (need ~1.5 GB for Parakeet v2).")
        }

        cleanStaleStaging()
        let staging = rootFolder.appendingPathComponent(".staging", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        // 1. Silero VAD v5 (2.31 MB)
        if !fm.fileExists(atPath: sileroVadURL.path) {
            emitProgress(0.01, "Downloading Silero VAD v5…")
            let tmpVad = try await downloadFile(spec: Self.sileroVadV5Spec, progressBase: 0.0, progressSpan: 0.04, label: "Downloading Silero VAD v5…")
            let stagedVad = staging.appendingPathComponent(Self.sileroVadV5Spec.name)
            try? fm.removeItem(at: stagedVad)
            try fm.moveItem(at: tmpVad, to: stagedVad)
            try Self.verifySHA256(fileURL: stagedVad, expected: Self.sileroVadV5Spec.sha256)
            try? fm.removeItem(at: sileroVadURL)
            try fm.moveItem(at: stagedVad, to: sileroVadURL)
        }

        // 2. Parakeet TDT 0.6B v2 INT8 (482 MB tar.bz2)
        if resolvedParakeetPaths() == nil {
            emitProgress(0.05, "Downloading Parakeet v2…")
            let tmpArchive = try await downloadFile(spec: Self.parakeetSpec, progressBase: 0.05, progressSpan: 0.80, label: "Downloading Parakeet v2…")
            let stagedArchive = staging.appendingPathComponent("parakeet.tar.bz2")
            try? fm.removeItem(at: stagedArchive)
            try fm.moveItem(at: tmpArchive, to: stagedArchive)

            emitProgress(0.87, "Verifying Parakeet v2…")
            try Self.verifySHA256(fileURL: stagedArchive, expected: Self.parakeetSpec.sha256)

            emitProgress(0.92, "Extracting Parakeet v2…")
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            proc.arguments = ["-xjf", stagedArchive.path, "-C", staging.path]
            let errPipe = Pipe()
            proc.standardError = errPipe
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else {
                let msg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "tar failed"
                throw SpeechFailure("Could not extract Parakeet model: \(msg.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
            try? fm.removeItem(at: stagedArchive)

            let extractedDir = staging.appendingPathComponent(Self.parakeetSpec.name, isDirectory: true)
            for f in Self.requiredParakeetFiles {
                guard fm.fileExists(atPath: extractedDir.appendingPathComponent(f).path) else {
                    throw SpeechFailure("Extracted Parakeet archive is missing \(f).")
                }
            }
            if fm.fileExists(atPath: parakeetDir.path) {
                try fm.removeItem(at: parakeetDir)
            }
            try fm.moveItem(at: extractedDir, to: parakeetDir)
        }

        emitProgress(1.0, "Parakeet v2 ready")
        guard let paths = resolvedParakeetPaths() else {
            throw SpeechFailure("Parakeet model files could not be verified after installation.")
        }
        return paths
    }

    private func beginDownloadSession(progressBase: Double, progressSpan: Double, label: String) throws -> URLSession {
        try lock.withLock {
            if cancelled { throw SpeechFailure("Model download cancelled.") }
            currentProgressBase = progressBase
            currentProgressSpan = progressSpan
            currentLabel = label
            let session = activeSession ?? URLSession(configuration: .default, delegate: self, delegateQueue: nil)
            activeSession = session
            return session
        }
    }

    private func downloadFile(spec: ModelSpec, progressBase: Double, progressSpan: Double, label: String) async throws -> URL {
        let session = try beginDownloadSession(progressBase: progressBase, progressSpan: progressSpan, label: label)
        return try await withCheckedThrowingContinuation { cont in
            let task: URLSessionDownloadTask? = self.lock.withLock {
                if self.cancelled { return nil }
                self.downloadContinuation = cont
                let t = session.downloadTask(with: spec.url)
                self.activeTask = t
                return t
            }
            if let task {
                task.resume()
            } else {
                cont.resume(throwing: SpeechFailure("Model download cancelled."))
            }
        }
    }

    /// Streaming 1 MiB chunk SHA-256 verification (constant ~1 MiB RAM on 482 MB archives).
    static func verifySHA256(fileURL: URL, expected: String) throws {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try autoreleasepool { try handle.read(upToCount: 1_048_576) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == expected.lowercased() else {
            throw SpeechFailure("Model checksum mismatch (expected \(expected.prefix(12))…, got \(digest.prefix(12))…).")
        }
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let denom = totalBytesExpectedToWrite > 0 ? Double(totalBytesExpectedToWrite) : Double(Self.parakeetSpec.expectedBytes)
        let frac = min(1.0, max(0.0, Double(totalBytesWritten) / max(1.0, denom)))
        lock.lock()
        let base = currentProgressBase
        let span = currentProgressSpan
        let label = currentLabel
        lock.unlock()
        let pct = Int((frac * 100).rounded())
        emitProgress(base + frac * span, "\(label) \(pct)%")
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let fm = FileManager.default
        let copyURL = fm.temporaryDirectory.appendingPathComponent("webcam-dl-\(UUID().uuidString)")
        do {
            try fm.moveItem(at: location, to: copyURL)
            lock.lock()
            let cont = downloadContinuation
            downloadContinuation = nil
            activeTask = nil
            lock.unlock()
            cont?.resume(returning: copyURL)
        } catch {
            lock.lock()
            let cont = downloadContinuation
            downloadContinuation = nil
            activeTask = nil
            lock.unlock()
            cont?.resume(throwing: error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        lock.lock()
        let cont = downloadContinuation
        downloadContinuation = nil
        activeTask = nil
        lock.unlock()
        cont?.resume(throwing: error)
    }
}

// MARK: - Word Span & Token Normalization

struct ParakeetWordSpan {
    let text: String
    let norm: String
    let alnum: String
    let startAbs: Double
    let endAbs: Double
}

@inline(__always)
private func pkNormalizeWord(_ s: String) -> String {
    let lowered = s.lowercased()
        .replacingOccurrences(of: "\u{2019}", with: "'")
        .replacingOccurrences(of: "\u{2018}", with: "'")
    let filtered = lowered.unicodeScalars.filter {
        CharacterSet.alphanumerics.contains($0) || $0 == "'"
    }
    return String(String.UnicodeScalarView(filtered)).trimmingCharacters(in: CharacterSet(charactersIn: "'"))
}

@inline(__always)
private func pkNormalizeAlnum(_ s: String) -> String {
    let filtered = s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
    return String(String.UnicodeScalarView(filtered))
}

@inline(__always)
private func pkIsPunctuationOnly(_ s: String) -> Bool {
    !s.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
}

// MARK: - Growing / Left-Trimmable PCM Ring Buffer

final class MonotonicPCMBuffer {
    private var storage: [Float] = []
    private var head: Int = 0
    private(set) var startSample: Int64 = 0

    var count: Int { storage.count - head }
    var endSample: Int64 { startSample + Int64(count) }

    init(initialCapacity: Int = 16_000 * 8) {
        storage.reserveCapacity(initialCapacity)
    }

    func reset(atSample sampleClock: Int64) {
        storage.removeAll(keepingCapacity: true)
        head = 0
        startSample = sampleClock
    }

    func append(_ samples: UnsafeBufferPointer<Float>) {
        storage.append(contentsOf: samples)
    }

    func append(_ samples: [Float]) {
        storage.append(contentsOf: samples)
    }

    func keepLast(_ maxSamples: Int) {
        let excess = count - maxSamples
        if excess > 0 { dropFirst(excess) }
    }

    func dropFirst(_ n: Int) {
        let clamped = min(max(0, n), count)
        guard clamped > 0 else { return }
        head += clamped
        startSample += Int64(clamped)
        if head >= 32_768 && head * 2 >= storage.count {
            storage.removeFirst(head)
            head = 0
        }
    }

    func snapshot() -> [Float] {
        guard count > 0 else { return [] }
        return Array(storage[head..<storage.count])
    }

    func withContiguousSamples<R>(_ body: (UnsafePointer<Float>, Int) -> R) -> R {
        storage.withUnsafeBufferPointer { buf in
            let base = buf.baseAddress!.advanced(by: head)
            return body(base, count)
        }
    }
}

// MARK: - Sanitized Zero-`bpe.vocab` Greedy SentencePiece Hotword Encoder

/// Pre-tokenizes upcoming script/jargon phrases into `tokens.txt` SentencePiece units (`▁`-prefixed).
/// Explicitly strips `:` and `/` (which otherwise cause sherpa-onnx C++ `EncodeHotwords` to abort
/// and silently drop ALL hotwords on that stream).
final class SentencePieceHotwordEncoder {
    private enum VocabCase { case upper, lower, mixed }

    private let vocab: Set<String>
    private let vocabCase: VocabCase

    convenience init(tokensFilePath: String) throws {
        let content = try String(contentsOfFile: tokensFilePath, encoding: .utf8)
        self.init(tokensContent: content)
    }

    init(tokensContent: String) {
        var set = Set<String>(minimumCapacity: 2048)
        for line in tokensContent.split(whereSeparator: \.isNewline) {
            if let first = line.split(whereSeparator: \.isWhitespace).first {
                set.insert(String(first))
            }
        }
        self.vocab = set

        let spWords = set.compactMap { tok -> String? in
            guard tok.hasPrefix("\u{2581}"), tok.count > 1 else { return nil }
            let rest = String(tok.dropFirst())
            return rest.allSatisfy(\.isLetter) ? rest : nil
        }
        if spWords.isEmpty {
            self.vocabCase = .mixed
        } else {
            let uppers = spWords.filter { $0 == $0.uppercased() }.count
            let lowers = spWords.filter { $0 == $0.lowercased() }.count
            if Double(uppers) > 0.85 * Double(spWords.count) {
                self.vocabCase = .upper
            } else if Double(lowers) > 0.85 * Double(spWords.count) {
                self.vocabCase = .lower
            } else {
                self.vocabCase = .mixed
            }
        }
    }

    static func sanitizePhrase(_ raw: String) -> String {
        // sherpa-onnx uses `/` as phrase delimiter and `:` for score suffix; strip both!
        let cleaned = raw
            .replacingOccurrences(of: ":", with: " ")
            .replacingOccurrences(of: "/", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        return cleaned
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    func encode(phrases: [String], scoreBoost: Float = 1.6) -> String {
        var seen = Set<String>()
        var lines: [String] = []
        lines.reserveCapacity(phrases.count * 2)

        for raw in phrases.prefix(80) {
            let phrase = Self.sanitizePhrase(raw)
            guard !phrase.isEmpty else { continue }
            var variants = [phrase]
            if vocabCase == .mixed {
                let low = phrase.lowercased()
                if low != phrase { variants.append(low) }
            }
            for v in variants {
                if let tokenized = greedyTokenize(v), !seen.contains(tokenized) {
                    seen.insert(tokenized)
                    lines.append(String(format: "%@ :%.2f", tokenized, scoreBoost))
                }
            }
        }
        return lines.joined(separator: "/")
    }

    private func greedyTokenize(_ raw: String) -> String? {
        let phrase: String
        switch vocabCase {
        case .upper: phrase = raw.uppercased()
        case .lower: phrase = raw.lowercased()
        case .mixed: phrase = raw
        }
        var outPieces: [String] = []
        for word in phrase.split(whereSeparator: \.isWhitespace) {
            let chars = Array("\u{2581}" + word)
            var i = 0
            while i < chars.count {
                var matched: String?
                var j = chars.count
                while j > i {
                    let cand = String(chars[i..<j])
                    if vocab.contains(cand) {
                        matched = cand
                        break
                    }
                    j -= 1
                }
                if let m = matched {
                    outPieces.append(m)
                    i = j
                } else {
                    let ch = String(chars[i])
                    if vocab.contains(ch.lowercased()) {
                        outPieces.append(ch.lowercased())
                    } else if vocab.contains(ch.uppercased()) {
                        outPieces.append(ch.uppercased())
                    } else {
                        return nil
                    }
                    i += 1
                }
            }
        }
        return outPieces.isEmpty ? nil : outPieces.joined(separator: " ")
    }
}

// MARK: - Streaming Parakeet TDT v2 Backend (Two-Plane VAD + Conditioner + LocalAgreement-2)

struct StreamingParakeetConfig: Sendable {
    var sampleRate: Int32 = 16_000
    var hopSeconds: Double = 0.320
    var minPostOnsetSeconds: Double = 0.320
    var preRollSeconds: Double = 0.360
    var commitLagSeconds: Double = 0.950
    var localAgreementK: Int = 2
    var volatileFrontierGuardSeconds: Double = 0.160
    var enableVolatileHysteresis: Bool = true
    var maxWindowSeconds: Double = 5.50
    var hardMaxWindowSeconds: Double = 6.00
    var leftContextSeconds: Double = 1.05
    var vadThreshold: Float = 0.50
    var vadMinSilenceSeconds: Float = 0.52
    var vadMinSpeechSeconds: Float = 0.06
    /// ORT intra-op threads for Parakeet (MUST be 2 on M2; 4 causes 2.65x spin contention!).
    var asrNumThreads: Int32 = 2
    var maxActivePaths: Int32 = 4
    var hotwordsScore: Float = 1.6
    var blankPenalty: Float = 0.0
}

/// Native on-device Parakeet TDT 0.6B v2 INT8 streaming backend backed by `sherpa-onnx` C API.
///
/// Threading:
/// - `append(_:)` runs on `Webcam.speech` serial queue (<0.2 ms: PCM convert, DC-blocked Silero VAD v5,
///   `AudioConditioner` macro-AGC, and ring buffer append).
/// - Heavy `SherpaOnnxDecodeOfflineStream` runs asynchronously on `Webcam.sherpa.decode` so incoming
///   capture buffers are never dropped and the audio meter stays smooth at 18 Hz.
/// - `stop()` drains `Webcam.sherpa.decode` before destroying C pointers (zero use-after-free).
final class SherpaParakeetBackend: SpeechBackend {
    private enum State { case idle, active }

    private let config: StreamingParakeetConfig
    private let speechQueue: DispatchQueue
    private let decodeQueue = DispatchQueue(label: "Webcam.sherpa.decode", qos: .userInitiated)
    private let emit: (SpeechEvent) -> Void
    private let onLevel: ((Float) -> Void)?

    private var recognizer: OpaquePointer?
    private var vad: OpaquePointer?
    private let hotwordEncoder: SentencePieceHotwordEncoder
    private let converter: PCMConverter
    private let conditioner: AudioConditioner

    // Control plane: strictly causal 20 Hz DC blocker -> Pre-AGC Silero VAD v5
    private let dcPoleR: Float
    private var dcPrevX: Float = 0
    private var dcPrevY: Float = 0
    private var vadPendingDC: [Float] = []
    private let vadWindowSize = 512
    private var wasInSpeech = false

    // Data plane: conditioned PCM buffers
    private var state: State = .idle
    private var totalSamples: Int64 = 0
    private let preRollBuffer = MonotonicPCMBuffer(initialCapacity: 16_000)
    private let activeBuffer = MonotonicPCMBuffer(initialCapacity: 16_000 * 8)

    // Utterance tracking & LocalAgreement-2 state (mutated ONLY on `speechQueue`)
    private var utteranceSerial = 0
    private var onsetAbsSeconds: Double = 0
    private var hasDecodedInUtterance = false
    private var lastDecodeAbsSeconds: Double = 0
    private var trimmedInUtterance = false
    private var uttCommitted: [ParakeetWordSpan] = []
    private var commitFrontierSeconds: Double = 0
    private var uncommHistory: [[ParakeetWordSpan]] = []
    private var displayedVolatile: [ParakeetWordSpan] = []
    private var pendingRewriteNorms: [String]? = nil
    private var lastEmittedVolatileText: String = ""

    private var encodedHotwords: String = ""
    private var decodeInFlight = false
    private struct FlushJob {
        let samples: [Float]
        let bufStartS: Double
        let bufEndS: Double
        let hotwords: String
        let priorCommitted: [ParakeetWordSpan]
        let priorFrontier: Double
        let priorTrimmed: Bool
    }
    private var pendingFlushes: [FlushJob] = []
    private var stopped = false

    init(
        paths: ParakeetModelPaths,
        speechQueue: DispatchQueue,
        contextualStrings: [String] = [],
        config: StreamingParakeetConfig = StreamingParakeetConfig(),
        onLevel: ((Float) -> Void)? = nil,
        emit: @escaping (SpeechEvent) -> Void
    ) throws {
        self.config = config
        self.speechQueue = speechQueue
        self.onLevel = onLevel
        self.emit = emit
        self.dcPoleR = Float(exp(-2.0 * Double.pi * 20.0 / Double(config.sampleRate)))
        self.hotwordEncoder = try SentencePieceHotwordEncoder(tokensFilePath: paths.tokensTxt)
        self.encodedHotwords = hotwordEncoder.encode(phrases: contextualStrings, scoreBoost: config.hotwordsScore)

        guard let targetFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(config.sampleRate), channels: 1, interleaved: false) else {
            throw SpeechFailure("Could not create 16 kHz mono PCM format.")
        }
        self.converter = PCMConverter(outputFormat: targetFmt)
        self.conditioner = AudioConditioner()

        var recCfg = SherpaOnnxOfflineRecognizerConfig()
        recCfg.feat_config.sample_rate = config.sampleRate
        recCfg.feat_config.feature_dim = 80
        recCfg.model_config.num_threads = config.asrNumThreads
        recCfg.model_config.debug = 0
        recCfg.max_active_paths = config.maxActivePaths
        recCfg.hotwords_score = config.hotwordsScore
        recCfg.blank_penalty = config.blankPenalty

        let createdRec: OpaquePointer? = paths.encoderInt8.withCString { enc in
            paths.decoderInt8.withCString { dec in
                paths.joinerInt8.withCString { join in
                    paths.tokensTxt.withCString { tok in
                        "cpu".withCString { prov in
                            "nemo_transducer".withCString { mtype in
                                "modified_beam_search".withCString { method in
                                    recCfg.model_config.transducer.encoder = enc
                                    recCfg.model_config.transducer.decoder = dec
                                    recCfg.model_config.transducer.joiner = join
                                    recCfg.model_config.tokens = tok
                                    recCfg.model_config.provider = prov
                                    recCfg.model_config.model_type = mtype
                                    recCfg.decoding_method = method
                                    return SherpaOnnxCreateOfflineRecognizer(&recCfg)
                                }
                            }
                        }
                    }
                }
            }
        }
        guard let rec = createdRec else {
            throw SpeechFailure("Failed to initialize Parakeet TDT v2 recognizer.")
        }

        var vadCfg = SherpaOnnxVadModelConfig()
        vadCfg.sample_rate = config.sampleRate
        vadCfg.num_threads = 1
        vadCfg.debug = 0
        vadCfg.silero_vad.threshold = config.vadThreshold
        vadCfg.silero_vad.min_silence_duration = config.vadMinSilenceSeconds
        vadCfg.silero_vad.min_speech_duration = config.vadMinSpeechSeconds
        vadCfg.silero_vad.window_size = Int32(vadWindowSize)
        vadCfg.silero_vad.max_speech_duration = 60.0

        let createdVad: OpaquePointer? = paths.sileroVadV5Onnx.withCString { vadModel in
            "cpu".withCString { prov in
                vadCfg.silero_vad.model = vadModel
                vadCfg.provider = prov
                return SherpaOnnxCreateVoiceActivityDetector(&vadCfg, 60.0)
            }
        }
        guard let v = createdVad else {
            SherpaOnnxDestroyOfflineRecognizer(rec)
            throw SpeechFailure("Failed to initialize Silero VAD v5.")
        }

        self.recognizer = rec
        self.vad = v
    }

    deinit {
        if let v = vad { SherpaOnnxDestroyVoiceActivityDetector(v) }
        if let r = recognizer { SherpaOnnxDestroyOfflineRecognizer(r) }
    }

    func updateContextualStrings(_ phrases: [String]) {
        guard !stopped else { return }
        encodedHotwords = hotwordEncoder.encode(phrases: phrases, scoreBoost: config.hotwordsScore)
    }

    func append(_ sample: CMSampleBuffer) {
        guard !stopped, let pcm = converter.convert(sample),
              let ch = pcm.floatChannelData, pcm.frameLength > 0 else { return }
        let count = Int(pcm.frameLength)
        let rawCopy = Array(UnsafeBufferPointer(start: ch[0], count: count))
        let tel = conditioner.processInPlace(pcm)
        onLevel?(tel.normalizedLevel)
        rawCopy.withUnsafeBufferPointer { rawBuf in
            let condBuf = UnsafeBufferPointer(start: ch[0], count: count)
            ingest(rawPCM: rawBuf, conditionedPCM: condBuf)
        }
    }

    /// Directly ingests isolated 16 kHz mono Float32 samples (used by tests & benchmarks).
    func appendFloat16k(_ samples: UnsafeBufferPointer<Float>) {
        guard !stopped, samples.count > 0 else { return }
        var conditioned = Array(samples)
        let tel = conditioned.withUnsafeMutableBufferPointer { buf in
            conditioner.processInPlace(buf)
        }
        onLevel?(tel.normalizedLevel)
        conditioned.withUnsafeBufferPointer { condBuf in
            ingest(rawPCM: samples, conditionedPCM: condBuf)
        }
    }

    /// Flushes any active utterance synchronously on `decodeQueue` (used at end of offline/benchmark clips).
    func flushSync() {
        guard !stopped, state == .active, activeBuffer.count > 0 else { return }
        let sr = Double(config.sampleRate)
        let bufStartS = Double(activeBuffer.startSample) / sr
        let bufEndS = Double(activeBuffer.endSample) / sr
        let curAbsS = Double(totalSamples) / sr
        let snap = activeBuffer.snapshot()
        let hw = encodedHotwords
        let uttID = utteranceSerial
        var hyp: [ParakeetWordSpan] = []
        decodeQueue.sync {
            if let rec = self.recognizer {
                hyp = Self.decodeWindow(recognizer: rec, samples: snap, bufStartSeconds: bufStartS, bufEndSeconds: bufEndS, sampleRate: self.config.sampleRate, hotwords: hw, padFlush: true)
            }
        }
        applyHypothesis(hyp, bufStartS: bufStartS, bufEndS: bufEndS, curAbsS: curAbsS, isFlush: true, uttID: uttID)
        state = .idle
        activeBuffer.reset(atSample: totalSamples)
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        pendingFlushes.removeAll()
        let rec = recognizer
        let v = vad
        recognizer = nil
        vad = nil
        SpeechEngine.teardown.enter()
        decodeQueue.async {
            if let v { SherpaOnnxDestroyVoiceActivityDetector(v) }
            if let rec { SherpaOnnxDestroyOfflineRecognizer(rec) }
            SpeechEngine.teardown.leave()
        }
    }

    // MARK: - Causal Control + Data Plane State Machine (runs on `speechQueue`)

    private func ingest(rawPCM: UnsafeBufferPointer<Float>, conditionedPCM: UnsafeBufferPointer<Float>) {
        guard let vad else { return }
        let dcBlock = applyDCBlocker(rawPCM)
        vadPendingDC.append(contentsOf: dcBlock)
        var speechStarted = false
        var speechEnded = false

        var offset = 0
        while vadPendingDC.count - offset >= vadWindowSize {
            vadPendingDC.withUnsafeBufferPointer { buf in
                SherpaOnnxVoiceActivityDetectorAcceptWaveform(vad, buf.baseAddress!.advanced(by: offset), Int32(vadWindowSize))
            }
            offset += vadWindowSize

            let nowInSpeech = SherpaOnnxVoiceActivityDetectorDetected(vad) != 0
            while SherpaOnnxVoiceActivityDetectorEmpty(vad) == 0 {
                SherpaOnnxVoiceActivityDetectorPop(vad)
                if wasInSpeech { speechEnded = true }
            }
            if !wasInSpeech && nowInSpeech {
                speechStarted = true
            } else if wasInSpeech && !nowInSpeech {
                speechEnded = true
            }
            wasInSpeech = nowInSpeech
        }
        if offset > 0 { vadPendingDC.removeFirst(offset) }

        totalSamples += Int64(conditionedPCM.count)
        let sr = Double(config.sampleRate)
        let curAbsSeconds = Double(totalSamples) / sr
        let preRollCap = Int(round(config.preRollSeconds * sr))

        switch state {
        case .idle:
            if speechStarted || wasInSpeech {
                state = .active
                utteranceSerial += 1
                onsetAbsSeconds = curAbsSeconds
                activeBuffer.reset(atSample: preRollBuffer.count > 0 ? preRollBuffer.startSample : (totalSamples - Int64(conditionedPCM.count)))
                preRollBuffer.withContiguousSamples { ptr, cnt in
                    if cnt > 0 { activeBuffer.append(UnsafeBufferPointer(start: ptr, count: cnt)) }
                }
                activeBuffer.append(conditionedPCM)
                preRollBuffer.reset(atSample: totalSamples)

                hasDecodedInUtterance = false
                lastDecodeAbsSeconds = Double(activeBuffer.startSample) / sr
                trimmedInUtterance = false
                uttCommitted.removeAll(keepingCapacity: true)
                commitFrontierSeconds = lastDecodeAbsSeconds
                uncommHistory.removeAll(keepingCapacity: true)
                displayedVolatile.removeAll(keepingCapacity: true)
                pendingRewriteNorms = nil
                lastEmittedVolatileText = ""
            } else {
                if preRollBuffer.count == 0 {
                    preRollBuffer.reset(atSample: totalSamples - Int64(conditionedPCM.count))
                }
                preRollBuffer.append(conditionedPCM)
                preRollBuffer.keepLast(preRollCap)
            }

        case .active:
            activeBuffer.append(conditionedPCM)
            if speechEnded {
                let bufStartS = Double(activeBuffer.startSample) / sr
                let bufEndS = Double(activeBuffer.endSample) / sr
                let snap = activeBuffer.snapshot()
                let hw = encodedHotwords
                let job = FlushJob(
                    samples: snap,
                    bufStartS: bufStartS,
                    bufEndS: bufEndS,
                    hotwords: hw,
                    priorCommitted: uttCommitted,
                    priorFrontier: commitFrontierSeconds,
                    priorTrimmed: trimmedInUtterance
                )
                // Invalidate any in-flight non-flush hop from this utterance so its stale commits cannot race with FlushJob.
                utteranceSerial += 1
                scheduleFlush(job)

                state = .idle
                SherpaOnnxVoiceActivityDetectorClear(vad)
                activeBuffer.reset(atSample: totalSamples)
                preRollBuffer.reset(atSample: totalSamples - Int64(conditionedPCM.count))
                preRollBuffer.append(conditionedPCM)
                preRollBuffer.keepLast(preRollCap)
            } else {
                let postOnset = curAbsSeconds - onsetAbsSeconds
                let dueFirst = !hasDecodedInUtterance && postOnset >= config.minPostOnsetSeconds
                let dueHop = hasDecodedInUtterance && (curAbsSeconds - lastDecodeAbsSeconds) >= config.hopSeconds
                if (dueFirst || dueHop) && !decodeInFlight && pendingFlushes.isEmpty {
                    let bufStartS = Double(activeBuffer.startSample) / sr
                    let bufEndS = Double(activeBuffer.endSample) / sr
                    let snap = activeBuffer.snapshot()
                    let hw = encodedHotwords
                    let uttID = utteranceSerial
                    hasDecodedInUtterance = true
                    lastDecodeAbsSeconds = curAbsSeconds
                    scheduleHop(samples: snap, bufStartS: bufStartS, bufEndS: bufEndS, curAbsS: curAbsSeconds, hotwords: hw, uttID: uttID)
                }
            }
        }
    }

    private func scheduleFlush(_ job: FlushJob) {
        guard !stopped, let rec = recognizer else { return }
        if decodeInFlight {
            pendingFlushes.append(job)
            return
        }
        decodeInFlight = true
        let sr = config.sampleRate
        decodeQueue.async { [weak self] in
            let hyp = Self.decodeWindow(
                recognizer: rec,
                samples: job.samples,
                bufStartSeconds: job.bufStartS,
                bufEndSeconds: job.bufEndS,
                sampleRate: sr,
                hotwords: job.hotwords,
                padFlush: true
            )
            self?.speechQueue.async { [weak self] in
                guard let self else { return }
                self.decodeInFlight = false
                guard !self.stopped else { return }
                let uncommitted = Self.stripCommittedPrefix(
                    hyp: hyp,
                    committed: job.priorCommitted,
                    commitFrontierSeconds: job.priorFrontier,
                    trimmed: job.priorTrimmed
                )
                if !uncommitted.isEmpty {
                    let text = uncommitted.map(\.text).joined(separator: " ")
                    self.lastEmittedVolatileText = ""
                    self.displayedVolatile.removeAll(keepingCapacity: true)
                    self.pendingRewriteNorms = nil
                    self.emit(.final(text))
                } else if !self.lastEmittedVolatileText.isEmpty && self.state == .idle {
                    self.emitVolatile([])
                }
                if !self.pendingFlushes.isEmpty {
                    let next = self.pendingFlushes.removeFirst()
                    self.scheduleFlush(next)
                }
            }
        }
    }

    private func scheduleHop(
        samples: [Float],
        bufStartS: Double,
        bufEndS: Double,
        curAbsS: Double,
        hotwords: String,
        uttID: Int
    ) {
        guard !stopped, let rec = recognizer, !decodeInFlight else { return }
        decodeInFlight = true
        let sr = config.sampleRate
        decodeQueue.async { [weak self] in
            let hyp = Self.decodeWindow(
                recognizer: rec,
                samples: samples,
                bufStartSeconds: bufStartS,
                bufEndSeconds: bufEndS,
                sampleRate: sr,
                hotwords: hotwords,
                padFlush: false
            )
            self?.speechQueue.async { [weak self] in
                guard let self else { return }
                self.decodeInFlight = false
                guard !self.stopped else { return }
                self.applyHypothesis(hyp, bufStartS: bufStartS, bufEndS: bufEndS, curAbsS: curAbsS, isFlush: false, uttID: uttID)
                if !self.pendingFlushes.isEmpty {
                    let next = self.pendingFlushes.removeFirst()
                    self.scheduleFlush(next)
                }
            }
        }
    }

    private func applyHypothesis(
        _ hyp: [ParakeetWordSpan],
        bufStartS: Double,
        bufEndS: Double,
        curAbsS: Double,
        isFlush: Bool,
        uttID: Int
    ) {
        // Ignore stale non-flush hops if a new utterance already started.
        guard uttID == utteranceSerial else { return }
        let sr = Double(config.sampleRate)
        let winS = bufEndS - bufStartS

        // Anti-Dropout Guard: cures modified_beam_search blank-collapse on quiet trimmed hops.
        if !isFlush && hyp.isEmpty && (!lastEmittedVolatileText.isEmpty || !uttCommitted.isEmpty) {
            return
        }

        let uncommitted = Self.stripCommittedPrefix(
            hyp: hyp,
            committed: uttCommitted,
            commitFrontierSeconds: commitFrontierSeconds,
            trimmed: trimmedInUtterance
        )

        if isFlush {
            if !uncommitted.isEmpty {
                commitWords(uncommitted)
            } else if !lastEmittedVolatileText.isEmpty {
                emitVolatile([])
            }
            uncommHistory.removeAll(keepingCapacity: true)
            displayedVolatile.removeAll(keepingCapacity: true)
            pendingRewriteNorms = nil
            return
        }

        if uncommitted.isEmpty && !lastEmittedVolatileText.isEmpty { return }

        uncommHistory.append(uncommitted)
        if uncommHistory.count > config.localAgreementK {
            uncommHistory.removeFirst(uncommHistory.count - config.localAgreementK)
        }

        var lcp = 0
        if uncommHistory.count >= config.localAgreementK {
            let minLen = uncommHistory.map(\.count).min() ?? 0
            while lcp < minLen && uncommHistory.allSatisfy({ $0[lcp].norm == uncommitted[lcp].norm }) {
                lcp += 1
            }
        }

        let effectiveLag = winS >= config.hardMaxWindowSeconds
            ? min(config.commitLagSeconds, 0.45)
            : config.commitLagSeconds

        var commitCount = 0
        for i in 0..<lcp {
            if (bufEndS - uncommitted[i].endAbs) >= effectiveLag {
                commitCount = i + 1
            } else {
                break
            }
        }

        if commitCount == 0 && winS >= config.hardMaxWindowSeconds {
            for i in 0..<uncommitted.count {
                if (bufEndS - uncommitted[i].endAbs) >= 1.50 {
                    commitCount = i + 1
                } else {
                    break
                }
            }
        }

        let remaining: [ParakeetWordSpan]
        if commitCount > 0 {
            let newlyCommitted = Array(uncommitted[0..<commitCount])
            commitWords(newlyCommitted)
            remaining = Array(uncommitted[commitCount...])
            uncommHistory = uncommHistory.compactMap { hist in
                hist.count >= commitCount ? Array(hist[commitCount...]) : nil
            }
        } else {
            remaining = uncommitted
        }

        let frontierFiltered: [ParakeetWordSpan]
        if config.volatileFrontierGuardSeconds > 0 && !remaining.isEmpty {
            frontierFiltered = remaining.filter { (bufEndS - $0.endAbs) >= config.volatileFrontierGuardSeconds }
        } else {
            frontierFiltered = remaining
        }
        let stabilized = stabilizeVolatile(candidate: frontierFiltered)
        if !stabilized.isEmpty || lastEmittedVolatileText.isEmpty {
            emitVolatile(stabilized)
        }

        // Hysteretic batch left-trim snapped 120 ms before an intact committed anchor word.
        if state == .active, winS >= config.maxWindowSeconds, !uttCommitted.isEmpty {
            let curBufStartS = Double(activeBuffer.startSample) / sr
            let curBufEndS = Double(activeBuffer.endSample) / sr
            let desiredStart = commitFrontierSeconds - config.leftContextSeconds
            var anchorStart = desiredStart
            for cw in uttCommitted {
                if cw.startAbs >= desiredStart {
                    anchorStart = max(curBufStartS, cw.startAbs - 0.12)
                    break
                }
            }
            let newStart = min(anchorStart, commitFrontierSeconds - 0.40, curBufEndS - 1.50)
            if newStart - curBufStartS >= 0.45 {
                let dropSamples = Int(((newStart - curBufStartS) * sr).rounded())
                if dropSamples > 0 && dropSamples < activeBuffer.count - Int(sr) {
                    activeBuffer.dropFirst(dropSamples)
                    trimmedInUtterance = true
                }
            }
        }
    }

    private static func decodeWindow(
        recognizer: OpaquePointer,
        samples: [Float],
        bufStartSeconds: Double,
        bufEndSeconds: Double,
        sampleRate: Int32,
        hotwords: String,
        padFlush: Bool
    ) -> [ParakeetWordSpan] {
        let stream: OpaquePointer?
        if !hotwords.isEmpty {
            stream = hotwords.withCString { SherpaOnnxCreateOfflineStreamWithHotwords(recognizer, $0) }
        } else {
            stream = SherpaOnnxCreateOfflineStream(recognizer)
        }
        guard let s = stream else { return [] }
        defer { SherpaOnnxDestroyOfflineStream(s) }

        if padFlush {
            let padCount = Int(Double(sampleRate) * 0.20)
            var padded = samples
            padded.append(contentsOf: repeatElement(Float(0), count: padCount))
            padded.withUnsafeBufferPointer { buf in
                SherpaOnnxAcceptWaveformOffline(s, sampleRate, buf.baseAddress, Int32(buf.count))
            }
        } else {
            samples.withUnsafeBufferPointer { buf in
                SherpaOnnxAcceptWaveformOffline(s, sampleRate, buf.baseAddress, Int32(buf.count))
            }
        }

        SherpaOnnxDecodeOfflineStream(recognizer, s)
        guard let resPtr = SherpaOnnxGetOfflineStreamResult(s) else { return [] }
        defer { SherpaOnnxDestroyOfflineRecognizerResult(resPtr) }

        let res = resPtr.pointee
        let count = Int(res.count)
        guard count > 0, let tokArr = res.tokens_arr else { return [] }

        var words: [ParakeetWordSpan] = []
        words.reserveCapacity(count / 2 + 1)

        var pieces: [String] = []
        var curStart: Double? = nil
        var curEndContent: Double? = nil
        var curEndAny: Double = bufStartSeconds

        func flushWord() {
            guard !pieces.isEmpty else { return }
            let raw = pieces.joined().trimmingCharacters(in: .whitespaces)
            if !raw.isEmpty {
                let norm = pkNormalizeWord(raw)
                let alnum = pkNormalizeAlnum(raw)
                if !norm.isEmpty {
                    let st = curStart ?? bufStartSeconds
                    let en = max(st, min(curEndContent ?? curEndAny, bufEndSeconds))
                    words.append(ParakeetWordSpan(text: raw, norm: norm, alnum: alnum, startAbs: st, endAbs: en))
                }
            }
            pieces.removeAll(keepingCapacity: true)
            curStart = nil
            curEndContent = nil
            curEndAny = bufStartSeconds
        }

        for i in 0..<count {
            guard let cStr = tokArr[i] else { continue }
            let tok = String(cString: cStr)
            let tRel = res.timestamps != nil ? Double(res.timestamps[i]) : 0.0
            let dRel = res.durations != nil ? max(0.0, Double(res.durations[i])) : 0.08
            let tAbs = bufStartSeconds + tRel
            let eAbs = min(bufEndSeconds, tAbs + (dRel > 0 ? dRel : 0.08))

            let startsWord = tok.hasPrefix(" ") || tok.hasPrefix("\u{2581}")
            var piece = tok.replacingOccurrences(of: "\u{2581}", with: " ")
            if startsWord && !pieces.isEmpty { flushWord() }
            if pieces.isEmpty {
                piece = String(piece.drop(while: { $0 == " " }))
                if piece.isEmpty { continue }
                curStart = tAbs
            }
            pieces.append(piece)
            curEndAny = max(curEndAny, eAbs)
            if !pkIsPunctuationOnly(piece) {
                curEndContent = max(curEndContent ?? tAbs, eAbs)
            }
        }
        flushWord()
        return words
    }

    private static func stripCommittedPrefix(
        hyp: [ParakeetWordSpan],
        committed uttCommitted: [ParakeetWordSpan],
        commitFrontierSeconds: Double,
        trimmed trimmedInUtterance: Bool
    ) -> [ParakeetWordSpan] {
        guard !uttCommitted.isEmpty, !hyp.isEmpty else { return hyp }
        let tail = Array(uttCommitted.suffix(8))

        if !trimmedInUtterance && uttCommitted.count <= hyp.count {
            let k = uttCommitted.count
            let check = min(3, k)
            let matches = (0..<check).allSatisfy { j in
                hyp[k - check + j].alnum == tail[tail.count - check + j].alnum
            }
            if matches { return Array(hyp[k...]) }
        }

        var bestK: Int? = nil
        var bestScore: Double = -1e9

        for k in 1...hyp.count {
            let prevEnd = hyp[k - 1].endAbs
            let nextStart = k < hyp.count ? hyp[k].startAbs : prevEnd + 0.05
            if prevEnd > commitFrontierSeconds + 0.60 { break }
            if nextStart < commitFrontierSeconds - 0.65 && prevEnd < commitFrontierSeconds - 0.55 { continue }

            var hi = k - 1
            var ti = tail.count - 1
            var matchedWords: Double = 0
            var matchedChars: Double = 0
            var mismatches: Double = 0
            var steps = 0

            while hi >= 0 && ti >= 0 && steps < 6 {
                steps += 1
                let hn = hyp[hi].alnum
                let tn = tail[ti].alnum
                if !hn.isEmpty && hn == tn {
                    matchedWords += 1.0
                    matchedChars += Double(hn.count)
                    hi -= 1; ti -= 1
                } else if hi >= 1 && (hyp[hi - 1].alnum + hn) == tn {
                    matchedWords += 1.0
                    matchedChars += Double(tn.count)
                    hi -= 2; ti -= 1
                } else if ti >= 1 && hn == (tail[ti - 1].alnum + tn) {
                    matchedWords += 1.0
                    matchedChars += Double(hn.count)
                    hi -= 1; ti -= 2
                } else if !hn.isEmpty && !tn.isEmpty && min(hn.count, tn.count) >= 4 &&
                            (hn.hasPrefix(tn) || tn.hasPrefix(hn)) {
                    matchedWords += 0.7
                    matchedChars += Double(min(hn.count, tn.count))
                    hi -= 1; ti -= 1
                } else {
                    mismatches += 1.0
                    if steps == 1 { break }
                    hi -= 1; ti -= 1
                }
            }

            guard matchedWords > 0 else { continue }
            let dtEnd = abs(prevEnd - commitFrontierSeconds)
            let score = matchedWords * 10.0 + matchedChars * 0.25 - dtEnd * 8.0 - mismatches * 3.0
            if score > bestScore {
                bestScore = score
                bestK = k
            }
        }

        if let k = bestK, bestScore >= 5.0 { return Array(hyp[k...]) }

        if tail.count >= 2 {
            let tPrev = tail[tail.count - 2]
            for k in 1..<hyp.count {
                if hyp[k - 1].alnum == tPrev.alnum && abs(hyp[k - 1].endAbs - tPrev.endAbs) <= 0.40 {
                    if hyp[k].startAbs <= commitFrontierSeconds + 0.15 {
                        return Array(hyp[(k + 1)...])
                    }
                    return Array(hyp[k...])
                }
            }
        }

        return hyp.filter { 0.5 * ($0.startAbs + $0.endAbs) > commitFrontierSeconds + 0.04 }
    }

    private func stabilizeVolatile(candidate: [ParakeetWordSpan]) -> [ParakeetWordSpan] {
        guard config.enableVolatileHysteresis, !displayedVolatile.isEmpty else {
            pendingRewriteNorms = nil
            return candidate
        }
        let dispNorms = displayedVolatile.map(\.norm)
        let candNorms = candidate.map(\.norm)

        if candNorms.count >= dispNorms.count && Array(candNorms.prefix(dispNorms.count)) == dispNorms {
            pendingRewriteNorms = nil
            return candidate
        }
        if let pending = pendingRewriteNorms {
            let m = min(pending.count, candNorms.count)
            if m > 0 && Array(pending.prefix(m)) == Array(candNorms.prefix(m)) {
                pendingRewriteNorms = nil
                return candidate
            }
        }
        pendingRewriteNorms = candNorms
        return displayedVolatile
    }

    private func commitWords(_ words: [ParakeetWordSpan]) {
        guard !words.isEmpty else { return }
        uttCommitted.append(contentsOf: words)
        if let last = uttCommitted.last { commitFrontierSeconds = last.endAbs }
        let text = words.map(\.text).joined(separator: " ")
        lastEmittedVolatileText = ""
        if displayedVolatile.count >= words.count {
            displayedVolatile.removeFirst(words.count)
        } else {
            displayedVolatile.removeAll(keepingCapacity: true)
        }
        pendingRewriteNorms = nil
        emit(.final(text))
    }

    private func emitVolatile(_ words: [ParakeetWordSpan]) {
        displayedVolatile = words
        let text = words.map(\.text).joined(separator: " ")
        guard text != lastEmittedVolatileText else { return }
        lastEmittedVolatileText = text
        emit(.volatile(text))
    }

    private func applyDCBlocker(_ raw: UnsafeBufferPointer<Float>) -> [Float] {
        var out = [Float](repeating: 0, count: raw.count)
        var xPrev = dcPrevX
        var yPrev = dcPrevY
        let r = dcPoleR
        for i in 0..<raw.count {
            let x = raw[i]
            let y = x - xPrev + r * yPrev
            xPrev = x
            yPrev = y
            out[i] = y
        }
        dcPrevX = xPrev
        dcPrevY = yPrev
        return out
    }
}
