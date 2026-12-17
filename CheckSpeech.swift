import AVFoundation
import CoreMedia
import Speech

// ./check.sh --speech
// Unit checks for ScriptAligner, then real on-device transcription of `say` audio fed as
// capture-style CMSampleBuffers through SpeechEngine.

var failures = 0
var passes = 0

func expect(_ condition: @autoclosure () -> Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    if condition() {
        passes += 1
    } else {
        failures += 1
        print("FAIL \(name) \(detail())")
    }
}

func aligner(_ script: String, _ events: [SpeechEvent]) -> ScriptAligner {
    var a = ScriptAligner(script: script)
    for e in events { a.apply(e) }
    return a
}

/// The display word the cursor rests on, or "<end>".
func next(_ a: ScriptAligner) -> String { a.isComplete ? "<end>" : a.words[a.nextWord] }

func checkAligner() {
    let s = "The quick brown fox jumps over the lazy dog."

    // Exact progression, word by word, through volatile updates.
    var a = ScriptAligner(script: s)
    expect(next(a) == "The", "start", next(a))
    a.preview("the")
    expect(next(a) == "quick", "volatile 1", next(a))
    a.preview("the quick brown")
    expect(next(a) == "fox", "volatile 3", next(a))
    a.preview("the quick")  // revised hypothesis moves the cursor back
    expect(next(a) == "brown", "volatile revised back", next(a))
    a.commit("The quick brown fox.")
    expect(next(a) == "jumps", "commit", next(a))
    a.preview("jumps over")
    expect(next(a) == "the", "volatile after commit", next(a))
    a.commit("Jumps over the lazy dog.")
    expect(a.isComplete && next(a) == "<end>", "complete", next(a))
    a.preview("and then some more words")
    expect(a.isComplete, "stays complete")

    // Punctuation, case and curly apostrophes.
    a = aligner("Don’t stop — it's GREAT, really!", [.volatile("dont stop its great")])
    expect(next(a) == "really!", "punctuation/case", next(a))
    // Contractions: spoken expanded vs script contracted, and the reverse.
    a = aligner("I don't think we can't win", [.volatile("I do not think we cannot")])
    expect(next(a) == "win", "contraction expand", next(a))
    a = aligner("I am sure we do not know", [.volatile("I'm sure we don't")])
    expect(next(a) == "know", "contraction collapse", next(a))
    // Mid-word: after "do" the cursor still rests on "don't".
    a = aligner("I don't know", [.volatile("I do")])
    expect(next(a) == "don't", "inside contraction", next(a))

    // ASR slips: typos, homophones, numbers, split and joined words.
    a = aligner("Their new camera records beautiful footage", [.volatile("there knew camara records beautifull")])
    expect(next(a) == "footage", "typos + homophones", next(a))
    a = aligner("We shipped two features for four teams", [.volatile("we shipped 2 features 4 4 teams")])
    expect(next(a) == "<end>", "digits", next(a))
    a = aligner("Today we launch everywhere", [.volatile("to day we launch every where")])
    expect(next(a) == "<end>", "split words", next(a))
    a = aligner("Every day we test real-time captions", [.volatile("everyday we test realtime captions")])
    expect(next(a) == "<end>", "joined words", next(a))
    a = aligner("Hello Caitlin and Philip", [.volatile("hello kaitlyn and filip")])
    expect(next(a) == "<end>", "phonetic names", next(a))
    a = aligner("um so the uh plan is simple", [.volatile("um so uh the uh plan um is simple")])
    expect(next(a) == "<end>", "fillers", next(a))

    // Skips: a missed content word, a missed function word, and two missed words.
    a = aligner("It was a really good day", [.volatile("it was a good day")])
    expect(next(a) == "<end>", "skip one word", next(a))
    a = aligner("The cat sat on the mat", [.volatile("the cat on the mat")])
    expect(next(a) == "<end>", "skip before stopword (confirmed)", next(a))
    a = aligner("The cat sat on the mat", [.volatile("the cat on")])
    expect(next(a) == "sat", "unconfirmed stopword skip waits", next(a))
    a = aligner("We built a very fast camera app", [.volatile("we built fast camera app")])
    expect(next(a) == "<end>", "skip two words", next(a))

    // Common words must not drag the cursor ahead.
    a = aligner("Open the app and then press the big red button to record", [.volatile("open the app and")])
    expect(next(a) == "then", "baseline", next(a))
    a.preview("open the app and the")
    expect(next(a) == "then", "stray 'the' holds", next(a))
    a.preview("open the app and to the and")
    expect(next(a) == "then", "stray stopwords hold", next(a))
    a = aligner("one two three four five six seven eight nine ten red", [.volatile("red")])
    expect(next(a) == "one", "far content word does not jump", next(a))
    a = aligner("Press the big red record button now", [.volatile("press the uh button")])
    expect(next(a) == "big", "distant skip needs confirmation", next(a))
    a.preview("press the uh button now")
    expect(a.isComplete, "distant skip confirmed", next(a))

    // Stumbles and restarts.
    a = aligner("We went to the store to buy milk", [.volatile("we went to the the store")])
    expect(next(a) == "to", "repeated the", next(a))
    a = aligner("We went to the store to buy milk", [.volatile("we went to we went to the store to buy")])
    expect(next(a) == "milk", "restart phrase", next(a))
    a = aligner("And the dog and the cat and the bird", [.volatile("and the dog and the")])
    expect(next(a) == "cat", "repeating pattern", next(a))
    a.preview("and the dog and the and the")
    expect(next(a) == "cat", "repeating pattern stumble", next(a))

    // A whole skipped passage re-anchors on three words in a row.
    let long = "First we set up the camera on a tripod. Then we check the light and the sound. " +
        "Finally we press record and smile at the lens."
    a = aligner(long, [.volatile("first we set up"), .volatile("first we set up finally we press record")])
    expect(next(a) == "and", "resync after skipped passage", next(a))
    let far = "Alpha bravo charlie delta echo foxtrot golf hotel india juliet and it is the end"
    a = aligner(far, [.volatile("and it is")])
    expect(next(a) == "Alpha", "stopword phrase does not resync", next(a))
    a = aligner(far, [.volatile("juliet and it")])
    expect(next(a) == "is", "content phrase resyncs", next(a))
    a = aligner(long + " " + long, [.volatile("first we set up the camera")])
    expect(a.nextWord == 6, "repeated script progresses in order", "\(a.nextWord)")

    // Manual controls.
    a = aligner(s, [.volatile("the quick brown")])
    a.reset()
    expect(next(a) == "The", "reset", next(a))
    a.preview("the quick brown fox")  // the old utterance grows: only "fox" is new
    expect(next(a) == "The", "reset ignores old speech", next(a))
    a.commit("the quick brown fox")
    expect(next(a) == "The", "reset ignores old final", next(a))
    a.preview("quick brown")
    expect(next(a) == "fox", "after reset", next(a))
    a = aligner("I don't know why", [])
    a.step(1)
    expect(next(a) == "don't", "step forward", next(a))
    a.step(1)
    expect(next(a) == "know", "step over contraction", next(a))
    a.step(-1)
    expect(next(a) == "don't", "step back", next(a))
    a.step(-5)
    expect(next(a) == "I", "step clamps start", next(a))
    a.step(9)
    expect(a.isComplete, "step clamps end")

    // Paragraphs and empty scripts.
    a = ScriptAligner(script: "One line\n\nSecond — line")
    expect(a.paragraphStarts == [2], "paragraphs", "\(a.paragraphStarts)")
    a.commit("one line second line")
    expect(a.isComplete, "dash has no token")
    a = ScriptAligner(script: "  \n ")
    expect(a.isEmpty && a.isComplete, "empty script")
    a.preview("hello")
    expect(a.isComplete, "empty script ignores speech")

    // Captions and wrapping.
    var c = CaptionBuffer()
    c.apply(.volatile("hello there"))
    c.apply(.volatile("hello there friend"))
    expect(c.words.map(\.text) == ["hello", "there", "friend"] && c.words.allSatisfy { !$0.isFinal }, "caption volatile")
    c.apply(.final("Hello there, friend."))
    c.apply(.volatile("how are"))
    expect(c.words.map(\.isFinal) == [true, true, true, false, false], "caption final + volatile")
    c.dropFirst(2)
    expect(c.words.first?.text == "friend.", "caption trim")
    let lines = LineWrap.lines(widths: [30, 30, 30, 30, 30], space: 5, maxWidth: 70, breaks: [4])
    expect(lines == [0..<2, 2..<4, 4..<5], "wrap", "\(lines)")
    expect(LineWrap.lines(widths: [200, 10], space: 5, maxWidth: 70) == [0..<1, 1..<2], "wrap long word")

    // Pure and deterministic: replaying the same events gives the same result.
    let events: [SpeechEvent] = [.volatile("the quick"), .volatile("the quick brown fax"), .final("the quick brown fox"), .volatile("jumped over")]
    expect(aligner(s, events).position == aligner(s, events).position, "deterministic")
}

// MARK: - Audio

func sampleBuffers(_ url: URL, frames: AVAudioFrameCount = 1024) throws -> [CMSampleBuffer] {
    // Read in the file's own sample layout so the converter sees varied capture-like formats.
    let format = try AVAudioFile(forReading: url).fileFormat
    let reader = try AVAudioFile(forReading: url, commonFormat: format.commonFormat, interleaved: format.isInterleaved)
    var out: [CMSampleBuffer] = []
    var pts: Int64 = 0
    while reader.framePosition < reader.length {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: frames) else { break }
        try reader.read(into: buffer, frameCount: min(frames, AVAudioFrameCount(reader.length - reader.framePosition)))
        if buffer.frameLength == 0 { break }
        out.append(try makeSample(buffer, pts: pts))
        pts += Int64(buffer.frameLength)
    }
    return out
}

func makeSample(_ buffer: AVAudioPCMBuffer, pts: Int64) throws -> CMSampleBuffer {
    let format = buffer.format
    let description = try CMAudioFormatDescription(audioStreamBasicDescription: format.streamDescription.pointee)
    var sample: CMSampleBuffer?
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: Int32(format.sampleRate)),
                                    presentationTimeStamp: CMTime(value: pts, timescale: Int32(format.sampleRate)),
                                    decodeTimeStamp: .invalid)
    var status = CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil,
                                      refcon: nil, formatDescription: description, sampleCount: CMItemCount(buffer.frameLength),
                                      sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0,
                                      sampleSizeArray: nil, sampleBufferOut: &sample)
    guard status == noErr, let sample else { throw SpeechFailure("CMSampleBufferCreate \(status)") }
    status = CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                            flags: 0, bufferList: buffer.audioBufferList)
    guard status == noErr else { throw SpeechFailure("SetDataBuffer \(status)") }
    return sample
}

func silence(like sample: CMSampleBuffer, seconds: Double) throws -> [CMSampleBuffer] {
    let format = AVAudioFormat(cmAudioFormatDescription: sample.formatDescription!)
    let frames = AVAudioFrameCount(1024)
    let count = Int(seconds * format.sampleRate / Double(frames))
    return try (0..<count).map { i in
        let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        b.frameLength = frames
        let list = UnsafeMutableAudioBufferListPointer(b.mutableAudioBufferList)
        for buf in list { memset(buf.mData, 0, Int(buf.mDataByteSize)) }
        return try makeSample(b, pts: Int64(i) * Int64(frames))
    }
}

func spin(_ seconds: Double, until done: () -> Bool = { false }) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end && !done() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
}

func checkConverter(_ url: URL) throws {
    let samples = try sampleBuffers(url)
    let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    let converter = PCMConverter(outputFormat: target)
    var frames = 0
    var inFrames = 0
    for s in samples {
        inFrames += s.numSamples
        if let out = converter.convert(s) {
            expect(out.format == target, "converter format")
            frames += Int(out.frameLength)
        }
    }
    let inputFormat = AVAudioFormat(cmAudioFormatDescription: samples[0].formatDescription!)
    let expected = Double(inFrames) * 16000 / inputFormat.sampleRate
    print(String(format: "converter %@ %.0f Hz %d ch %@ → %d frames (expected ≈ %.0f)", url.lastPathComponent,
                 inputFormat.sampleRate, inputFormat.channelCount, inputFormat.isInterleaved ? "interleaved" : "planar", frames, expected))
    expect(abs(Double(frames) - expected) < 1200, "converter frame count", "\(frames) vs \(expected)")
}

struct Transcript {
    var events: [(TimeInterval, SpeechEvent)] = []
    var states: [SpeechState] = []
}

func transcribe(_ url: URL, phrase: String, legacy: Bool) throws {
    let name = legacy ? "SFSpeechRecognizer" : "SpeechAnalyzer"
    let samples = try sampleBuffers(url)
    let tail = try silence(like: samples[0], seconds: 2.5)
    let engine = SpeechEngine(locale: Locale(identifier: "en_US"), preferLegacy: legacy)
    var t = Transcript()
    let clock = ProcessInfo.processInfo
    var t0 = clock.systemUptime
    engine.onEvent = { t.events.append((clock.systemUptime - t0, $0)) }
    engine.onState = { t.states.append($0) }
    let setup = clock.systemUptime
    engine.start()
    spin(60) { t.states.contains { if case .listening = $0 { return true }; if case .unavailable = $0 { return true }; return false } }
    print(String(format: "%@ setup %.2fs states %@", name, clock.systemUptime - setup, "\(t.states)"))
    if case .unavailable(let reason)? = t.states.last {
        print("SKIP \(name): \(reason) (SFSpeechRecognizer authorization: \(SFSpeechRecognizer.authorizationStatus().rawValue))")
        engine.stop()
        return
    }
    guard case .listening(let engineName)? = t.states.last else {
        expect(false, "\(name) listening", "\(t.states)")
        return
    }
    expect(engineName == name, "\(name) engine", engineName)

    // Feed at real time from a background thread, like the capture queue.
    var fed = false
    t0 = clock.systemUptime
    let audioSeconds = Double(samples.count + tail.count) * 1024 / AVAudioFormat(cmAudioFormatDescription: samples[0].formatDescription!).sampleRate
    var lastSpeechAt: TimeInterval = 0
    Thread.detachNewThread {
        let rate = AVAudioFormat(cmAudioFormatDescription: samples[0].formatDescription!).sampleRate
        for (i, s) in (samples + tail).enumerated() {
            let due = t0 + Double(i) * 1024 / rate
            Thread.sleep(forTimeInterval: max(0, due - clock.systemUptime))
            engine.enqueue(s)
            if i == samples.count - 1 { lastSpeechAt = clock.systemUptime - t0 }
        }
        fed = true
    }
    spin(audioSeconds + 10) { fed && t.events.last.map { if case .final = $0.1 { return true }; return false } == true }
    spin(1.0)
    engine.stop()

    var script = ScriptAligner(script: phrase)
    var captions = CaptionBuffer()
    for (_, e) in t.events {
        script.apply(e)
        captions.apply(e)
    }
    let firstVolatile = t.events.first { if case .volatile = $0.1 { return true }; return false }?.0
    let firstFinal = t.events.first { if case .final = $0.1 { return true }; return false }?.0
    for (time, e) in t.events.prefix(40) { print(String(format: "  %5.2fs %@", time, "\(e)")) }
    let heard = captions.words.map(\.text).joined(separator: " ")
    print(String(format: "%@: %d events, first volatile %.2fs, first final %.2fs, speech audio ends %.2fs",
                 name, t.events.count, firstVolatile ?? -1, firstFinal ?? -1, lastSpeechAt))
    print("\(name) heard: \(heard)")
    print("\(name) teleprompter reached word \(script.nextWord)/\(script.words.count)")
    expect(firstVolatile != nil, "\(name) volatile results")
    expect(firstFinal != nil, "\(name) final results")
    let expected = Set(SpeechText.spokenTokens(phrase))
    let got = Set(SpeechText.spokenTokens(heard))
    let recall = Double(expected.intersection(got).count) / Double(expected.count)
    print(String(format: "%@ word recall %.0f%%", name, recall * 100))
    expect(recall >= 0.8, "\(name) recall", "\(recall)")
    expect(script.isComplete, "\(name) teleprompter completes", "\(script.nextWord)/\(script.words.count)")
}

@main struct CheckSpeechMain {
    static func main() throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        checkAligner()
        print("aligner: \(passes) passed, \(failures) failed")
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count >= 2 else { exit(failures == 0 ? 0 : 1) }
        let phrase = args[0]
        let files = args.dropFirst().map { URL(fileURLWithPath: $0) }
        for f in files { try checkConverter(f) }
        if #available(macOS 26.0, *) {
            print("SpeechTranscriber.isAvailable \(SpeechTranscriber.isAvailable)")
            try transcribe(files[0], phrase: phrase, legacy: false)
        }
        try transcribe(files.count > 1 ? files[1] : files[0], phrase: phrase, legacy: true)
        print("speech: \(passes) passed, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
