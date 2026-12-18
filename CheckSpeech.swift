import AVFoundation
import CoreMedia
import Speech

// ./check.sh --speech
// Unit & adversarial checks for ScriptAligner, SpeechOverlap, and RMS level,
// then real 1x-speed on-device transcription & latency benchmarks through SpeechEngine.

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
    // Apostrophe-sensitive contractions do not clobber real words.
    a = aligner("We'll do well and I'll feel ill", [.volatile("we will do well and i will feel ill")])
    expect(a.isComplete, "apostrophe contractions vs real words", next(a))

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

func checkAdversarialAligner() {
    // 1. Spoken numbers, years, currencies, decimals, ordinals, and alphanumeric compounds.
    var a = aligner("In 2026 we ship version 3.5 for $20 today", [.volatile("in twenty twenty six we ship version three point five for twenty dollars")])
    expect(next(a) == "today", "year+decimal+currency (twenty twenty six)", next(a))

    a = aligner("In 2026 we launch", [.volatile("in two thousand twenty six we launch")])
    expect(a.isComplete, "year spoken two thousand twenty six", next(a))

    a = aligner("In 2026 we launch", [.volatile("in two thousand and twenty six we launch")])
    expect(a.isComplete, "year spoken two thousand and twenty six", next(a))

    a = aligner("It is 100x faster than before", [.volatile("it is one hundred x faster")])
    expect(next(a) == "than", "100x spoken one hundred x", next(a))

    a = aligner("It is 100x faster than before", [.volatile("it is a hundred x faster")])
    expect(next(a) == "than", "100x spoken a hundred x", next(a))

    a = aligner("It is 100x faster than before", [.volatile("it is a hundred times faster")])
    expect(next(a) == "than", "100x spoken a hundred times", next(a))

    a = aligner("Over 1,500 creators paid $3.50 for 4K 1080p video", [.volatile("over fifteen hundred creators paid three dollars and fifty cents for four k ten eighty p")])
    expect(next(a) == "video", "1,500 + $3.50 + 4K + 1080p", next(a))

    a = aligner("It costs $3.50 today", [.volatile("it costs three fifty today")])
    expect(a.isComplete, "$3.50 spoken three fifty", next(a))

    a = aligner("Our 1st, 2nd, 3rd, and 21st users grew 42% in 99 days", [.volatile("our first second third and twenty first users grew forty two percent in ninety nine days")])
    expect(a.isComplete, "ordinals + percentages + two-digit numbers", next(a))

    a = aligner("We raised $1.5M in the 90s", [.volatile("we raised one point five million dollars in the nineties")])
    expect(a.isComplete, "$1.5M + decade", next(a))

    // 2. Acronyms and technical terms (multi-token join in both directions).
    a = aligner("The API on macOS powers AI tools in C++", [.volatile("the a p i on mac o s powers a i tools in c plus plus")])
    expect(a.isComplete, "acronyms API/macOS/AI/C++ spoken spaced", next(a))

    a = aligner("Our A.P.I. and A.I. stack runs on Mac O S", [.volatile("our api and ai stack runs on macos")])
    expect(a.isComplete, "spaced script acronyms spoken joined", next(a))

    // 3. Partial prefix matching on live volatile tail.
    a = aligner("The transcriber follows teleprompter scripts", [.volatile("the transcrib")])
    expect(next(a) == "follows", "partial prefix transcrib → transcriber", next(a))

    a = aligner("The transcriber follows teleprompter scripts", [.volatile("the transcribe")])
    expect(next(a) == "follows", "partial silent-e transcribe → transcriber", next(a))

    a = aligner("The transcriber follows teleprompter scripts", [.volatile("the transcriber follows tele pro")])
    expect(next(a) == "scripts", "2-token partial prefix tele pro → teleprompter", next(a))

    // 4. Backwards retake / sentence restart detection.
    let retakeScript = "Welcome to the studio. Today we are building a super fast camera app for macOS."
    // Case A: speaker gets mid-sentence, pauses (commit), then restarts the sentence.
    a = aligner(retakeScript, [
        .final("Welcome to the studio. Today we are building a super fast"),
        .volatile("wait let me say that again today we are")
    ])
    expect(next(a) == "building", "retake snaps back after commit", next(a))
    a.preview("wait let me say that again today we are building a super fast camera")
    expect(next(a) == "app", "retake resumes smoothly", next(a))

    // Case B: fast 2-word sentence-start retake ("Welcome to..." snaps back immediately).
    a = aligner(retakeScript, [
        .final("Welcome to the studio. Today we are building"),
        .volatile("Welcome to")
    ])
    expect(next(a) == "the", "2-word sentence-start retake snaps immediately", next(a))

    // Case C: mid-utterance stumble + restart inside a single volatile string.
    a = aligner(retakeScript, [
        .volatile("welcome to the studio today we are building a super sorry today we are building")
    ])
    expect(next(a) == "a", "mid-utterance stumble retake", next(a))

    // Case D: repeated chorus must NOT snap back to verse 1 when repeating the tail of verse 2.
    let chorus = "First we set up the camera on a tripod. First we set up the lights on a stand."
    a = aligner(chorus, [
        .final("First we set up the camera on a tripod. First we set up"),
        .volatile("first we set up")
    ])
    expect(next(a) == "the" && a.nextWord == 13, "repeated chorus holds on verse 2", "\(a.nextWord) \(next(a))")

    // 5. Off-script ad-lib recovery: hold steady during ad-lib, snap back within 2 words on rejoin.
    let adlibScript = "Welcome to the demo. Today we built a fast camera app for macOS. Next we show live captions and voice tracking."
    a = aligner(adlibScript, [
        .final("Welcome to the demo."),
        .volatile("by the way before I forget don't forget to subscribe and hit like because I built something cool earlier")
    ])
    expect(next(a) == "Today", "ad-lib does not drift cursor on stray word", next(a))

    // Rejoin right where we paused:
    a.preview("by the way before I forget don't forget to subscribe and hit like because I built something cool earlier today we")
    expect(next(a) == "built", "ad-lib rejoins at pause point", next(a))

    // Ad-lib then skip ahead and rejoin within 2 distinctive words ("live captions"):
    a = aligner(adlibScript, [
        .final("Welcome to the demo."),
        .volatile("quick side note everyone thanks for watching anyway live captions")
    ])
    expect(next(a) == "and", "ad-lib rejoins ahead within 2 strong words", next(a))

    // 6. 200 WPM rapid speech simulation (60-word script fed in tiny 1-2 word volatile bursts + commits).
    let rapidScript = "Every creator knows the awkward pause when you glance away from the camera lens to read your notes. " +
        "Instead of a separate monitor, Webcam places the next word directly beneath your lens and follows your voice in real time. " +
        "Even when you speak quickly, skip filler words, or mention 2026 specs like 1080p and macOS Metal, the cursor stays locked."
    a = ScriptAligner(script: rapidScript)
    let spokenStream = [
        "every", "every creator", "every creator knows the", "every creator knows the awkward pause",
        "every creator knows the awkward pause when you glance away from the camera lens to read your notes"
    ]
    for s in spokenStream { a.preview(s) }
    a.commit(spokenStream.last!)
    expect(next(a) == "Instead", "rapid 200 WPM sentence 1", next(a))
    a.preview("instead of a separate monitor webcam places the next word directly beneath your lens")
    a.commit("instead of a separate monitor webcam places the next word directly beneath your lens and follows your voice in realtime")
    expect(next(a) == "Even", "rapid 200 WPM sentence 2", next(a))
    a.commit("even when you speak quickly skip filler words or mention twenty twenty six specs like ten eighty p and mac o s metal the cursor stays locked")
    expect(a.isComplete, "rapid 200 WPM completes 100%", next(a))

    // 7. Smart upcoming vocabulary extraction.
    let vocabScript = "Welcome to the show. Today SpeechAnalyzer and CoreMedia stream AVFoundation buffers into SwiftUI on macOS with Metal, 4K, 100x speed, and Kubernetes on a Mac mini."
    var va = ScriptAligner(script: vocabScript)
    let ctx = va.upcomingContextStrings(limit: 20)
    let ctxLower = Set(ctx.map { $0.lowercased() })
    expect(ctx.count <= 20 && ctx.count >= 8, "upcomingContextStrings respects limit", "\(ctx.count)")
    expect(ctxLower.contains("speechanalyzer"), "extracts SpeechAnalyzer", "\(ctx)")
    expect(ctxLower.contains("coremedia"), "extracts CoreMedia", "\(ctx)")
    expect(ctxLower.contains("swiftui"), "extracts SwiftUI", "\(ctx)")
    expect(ctxLower.contains("macos"), "extracts macOS", "\(ctx)")
    expect(ctxLower.contains("kubernetes"), "extracts Kubernetes", "\(ctx)")
    expect(ctxLower.contains("100x") && ctxLower.contains("4k"), "extracts alphanumeric terms", "\(ctx)")
    expect(!ctxLower.contains("the") && !ctxLower.contains("and") && !ctxLower.contains("into"), "excludes stopwords", "\(ctx)")
    // Advancing slides the window cleanly.
    va.commit("Welcome to the show. Today SpeechAnalyzer and CoreMedia stream AVFoundation buffers into SwiftUI")
    let ctxLater = Set(va.upcomingContextStrings(limit: 10).map { $0.lowercased() })
    expect(ctxLater.contains("kubernetes") && ctxLater.contains("macos"), "upcomingContextStrings tracks cursor", "\(ctxLater)")
}

func checkOverlapDedupe() {
    // Exact overlap.
    expect(SpeechOverlap.stripOverlap(committed: "testing live captions on a quiet Mac mini",
                                      incoming: "a quiet Mac mini and the teleprompter") == "and the teleprompter",
           "overlap exact")
    // Punctuation & case differences across the task boundary.
    expect(SpeechOverlap.stripOverlap(committed: "on a quiet Mac mini,",
                                      incoming: "Quiet mac mini and the teleprompter") == "and the teleprompter",
           "overlap punctuation/case")
    // 1-word ASR mismatch inside a longer overlap.
    expect(SpeechOverlap.stripOverlap(committed: "we are testing live captions on a quiet Mac mini",
                                      incoming: "testing live caption on a quiet Mac mini right now") == "right now",
           "overlap fuzzy slip")
    // Trailing single-token stutter jitter on committed tail.
    expect(SpeechOverlap.stripOverlap(committed: "on a quiet Mac mini uh",
                                      incoming: "quiet Mac mini and the rest") == "and the rest",
           "overlap trailing jitter")
    // Disjoint utterances: nothing stripped.
    expect(SpeechOverlap.stripOverlap(committed: "first sentence ends here",
                                      incoming: "completely different words now") == "completely different words now",
           "overlap disjoint")
    // Full containment: everything stripped.
    expect(SpeechOverlap.stripOverlap(committed: "hello world right now",
                                      incoming: "world right now").isEmpty,
           "overlap full containment")
}

// MARK: - Audio

func sampleBuffers(_ url: URL, frames: AVAudioFrameCount = 1024) throws -> [CMSampleBuffer] {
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

func checkConverterAndRMS(_ url: URL) throws {
    let samples = try sampleBuffers(url)
    let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    let converter = PCMConverter(outputFormat: target)
    var frames = 0
    var inFrames = 0
    var peakRMS: Float = 0
    for s in samples {
        inFrames += s.numSamples
        peakRMS = max(peakRMS, SpeechEngine.rmsLevel(of: s))
        if let out = converter.convert(s) {
            expect(out.format == target, "converter format")
            frames += Int(out.frameLength)
        }
    }
    let quiet = try silence(like: samples[0], seconds: 0.1)
    let silenceRMS = quiet.map { SpeechEngine.rmsLevel(of: $0) }.max() ?? 1
    let inputFormat = AVAudioFormat(cmAudioFormatDescription: samples[0].formatDescription!)
    let expected = Double(inFrames) * 16000 / inputFormat.sampleRate
    print(String(format: "converter %@ %.0f Hz %d ch %@ → %d frames (expected ≈ %.0f) | peakRMS %.2f silenceRMS %.2f",
                 url.lastPathComponent, inputFormat.sampleRate, inputFormat.channelCount,
                 inputFormat.isInterleaved ? "interleaved" : "planar", frames, expected, peakRMS, silenceRMS))
    expect(abs(Double(frames) - expected) < 1200, "converter frame count", "\(frames) vs \(expected)")
    expect(peakRMS > 0.25 && silenceRMS == 0, "rmsLevel speech > silence", "peak=\(peakRMS) silence=\(silenceRMS)")
}

/// Offline ground-truth word-end timestamps from the audio file so we can measure true
/// real-time word-advance lag (wall-clock arrival minus actual word end time in the audio).
func referenceWordEndTimes(_ url: URL, phrase: String) -> [Double?] {
    let words = ScriptAligner(script: phrase).words
    var out = Array(repeating: Double?.none, count: words.count)
    guard SFSpeechRecognizer.authorizationStatus() == .authorized,
          let rec = SFSpeechRecognizer(locale: Locale(identifier: "en_US")),
          rec.supportsOnDeviceRecognition else { return out }
    let req = SFSpeechURLRecognitionRequest(url: url)
    req.requiresOnDeviceRecognition = true
    req.shouldReportPartialResults = false
    var segments: [SFTranscriptionSegment] = []
    var done = false
    let task = rec.recognitionTask(with: req) { result, error in
        if let result, result.isFinal {
            segments = result.bestTranscription.segments
            done = true
        } else if error != nil {
            done = true
        }
    }
    spin(10) { done }
    task.cancel()
    // Align segments sequentially onto script words.
    var wIdx = 0
    for seg in segments where seg.duration > 0 {
        let segToks = SpeechText.tokens(seg.substring)
        guard let firstTok = segToks.first else { continue }
        for probe in wIdx..<min(words.count, wIdx + 3) {
            if let wt = SpeechText.tokens(words[probe]).first, SpeechText.matches(firstTok, wt) {
                out[probe] = seg.timestamp + seg.duration
                wIdx = probe + 1
                break
            }
        }
    }
    return out
}

struct Transcript {
    var events: [(TimeInterval, SpeechEvent)] = []
    var states: [SpeechState] = []
    var levels: [(TimeInterval, Float)] = []
}

struct BenchmarkResult {
    let label: String
    let engineName: String
    let setupMs: Double
    let ttfwMs: Double
    let burstCount: Int
    let medianCadenceMs: Double
    let meanWordLagMs: Double?
    let firstFinalMs: Double
    let recall: Double
    let reachedWords: Int
    let totalWords: Int
}

func transcribe(_ url: URL, phrase: String, label: String, preference: SpeechEnginePreference,
                contextualStrings: [String] = [],
                legacyMaxTask: TimeInterval = 55,
                wordEndTimes: [Double?] = [],
                minRecall: Double = 0.85,
                requireComplete: Bool = true) throws -> BenchmarkResult? {
    let samples = try sampleBuffers(url)
    let tail = try silence(like: samples[0], seconds: 2.5)
    let engine = SpeechEngine(locale: Locale(identifier: "en_US"), preference: preference)
    engine.legacyMaxTaskDuration = legacyMaxTask
    if !contextualStrings.isEmpty { engine.updateContextualStrings(contextualStrings) }

    var t = Transcript()
    let clock = ProcessInfo.processInfo
    var t0 = clock.systemUptime
    engine.onEvent = { t.events.append((clock.systemUptime - t0, $0)) }
    engine.onState = { t.states.append($0) }
    engine.onAudioLevel = { t.levels.append((clock.systemUptime - t0, $0)) }

    let setupStart = clock.systemUptime
    engine.start()
    spin(60) { t.states.contains { if case .listening = $0 { return true }; if case .unavailable = $0 { return true }; return false } }
    let setupMs = (clock.systemUptime - setupStart) * 1000
    print(String(format: "%@ setup %.0fms states %@", label, setupMs, "\(t.states)"))
    if case .unavailable(let reason)? = t.states.last {
        print("SKIP \(label): \(reason) (SFSpeechRecognizer authorization: \(SFSpeechRecognizer.authorizationStatus().rawValue))")
        engine.stop()
        return nil
    }
    guard case .listening(let engineName)? = t.states.last else {
        expect(false, "\(label) listening", "\(t.states)")
        return nil
    }

    // Feed at true 1x real-time speed from a background thread, like the capture queue.
    var fed = false
    t0 = clock.systemUptime
    let rate = AVAudioFormat(cmAudioFormatDescription: samples[0].formatDescription!).sampleRate
    let audioSeconds = Double(samples.count + tail.count) * 1024 / rate
    var lastSpeechAt: TimeInterval = 0
    Thread.detachNewThread {
        for (i, s) in (samples + tail).enumerated() {
            let due = t0 + Double(i) * 1024 / rate
            Thread.sleep(forTimeInterval: max(0, due - clock.systemUptime))
            engine.enqueue(s)
            if i == samples.count - 1 { lastSpeechAt = clock.systemUptime - t0 }
        }
        fed = true
    }
    spin(audioSeconds + 8) { fed && t.events.last.map { if case .final = $0.1 { return true }; return false } == true }
    spin(0.8)
    engine.stop()

    var script = ScriptAligner(script: phrase)
    var captions = CaptionBuffer()
    var wordReachedAt = Array(repeating: Double?.none, count: script.words.count)
    for (time, e) in t.events {
        let before = script.nextWord
        script.apply(e)
        captions.apply(e)
        let after = script.nextWord
        if after > before {
            for idx in before..<min(after, wordReachedAt.count) where wordReachedAt[idx] == nil {
                wordReachedAt[idx] = time
            }
        }
    }

    // Distinct update bursts (>15ms apart) measure visual streaming smoothness.
    var bursts: [Double] = []
    for (time, e) in t.events {
        if case .volatile = e {
            if let last = bursts.last, time - last < 0.015 { continue }
            bursts.append(time)
        }
    }
    var gaps: [Double] = []
    for i in 1..<bursts.count { gaps.append((bursts[i] - bursts[i - 1]) * 1000) }
    gaps.sort()
    let medianCadence = gaps.isEmpty ? 0 : gaps[gaps.count / 2]

    var meanWordLagMs: Double? = nil
    if wordEndTimes.count == script.words.count {
        var lags: [Double] = []
        for i in 0..<wordEndTimes.count {
            if let reached = wordReachedAt[i], let endTime = wordEndTimes[i] {
                lags.append((reached - endTime) * 1000)
            }
        }
        if !lags.isEmpty { meanWordLagMs = lags.reduce(0, +) / Double(lags.count) }
    }

    let firstVolatile = t.events.first { if case .volatile = $0.1 { return true }; return false }?.0
    let firstFinal = t.events.first { if case .final = $0.1 { return true }; return false }?.0
    let heard = captions.words.map(\.text).joined(separator: " ")
    let expected = Set(SpeechText.spokenTokens(phrase))
    let gotList = SpeechText.spokenTokens(heard)
    var got = Set(gotList)
    if gotList.count >= 2 {
        for i in 0..<(gotList.count - 1) {
            got.insert(gotList[i] + gotList[i + 1])
        }
    }
    let recall = expected.isEmpty ? 1.0 : Double(expected.intersection(got).count) / Double(expected.count)

    let lagStr = meanWordLagMs.map { String(format: "%.0fms", $0) } ?? "n/a"
    print(String(format: "%@ [%@]: TTFW %.0fms | bursts %d | cadence med %.0fms | wordLag %@ | final %.2fs (audio %.2fs) | recall %.0f%% | words %d/%d",
                 label, engineName, (firstVolatile ?? -1) * 1000, bursts.count, medianCadence, lagStr,
                 firstFinal ?? -1, lastSpeechAt, recall * 100, script.nextWord, script.words.count))
    print("  heard: \(heard)")

    // Verify throttled onAudioLevel fired cleanly during speech and dropped during silence.
    let speechLevels = t.levels.filter { $0.0 < lastSpeechAt }.map(\.1)
    let tailLevels = t.levels.filter { $0.0 > lastSpeechAt + 0.5 }.map(\.1)
    expect(!t.levels.isEmpty && (speechLevels.max() ?? 0) > 0.2, "\(label) audio level detects speech", "count=\(t.levels.count) max=\(speechLevels.max() ?? 0)")
    if !tailLevels.isEmpty {
        expect((tailLevels.last ?? 1) < 0.1, "\(label) audio level decays on silence", "last=\(tailLevels.last ?? -1)")
    }

    expect(firstVolatile != nil, "\(label) volatile results")
    expect(firstFinal != nil, "\(label) final results")
    expect(recall >= minRecall, "\(label) recall", String(format: "%.0f%%", recall * 100))
    if requireComplete {
        expect(script.isComplete, "\(label) teleprompter completes", "\(script.nextWord)/\(script.words.count)")
    }

    return BenchmarkResult(
        label: label,
        engineName: engineName,
        setupMs: setupMs,
        ttfwMs: (firstVolatile ?? -1) * 1000,
        burstCount: bursts.count,
        medianCadenceMs: medianCadence,
        meanWordLagMs: meanWordLagMs,
        firstFinalMs: (firstFinal ?? -1) * 1000,
        recall: recall,
        reachedWords: script.nextWord,
        totalWords: script.words.count
    )
}

func synthesizeWAV(_ phrase: String, in dir: URL, name: String) throws -> URL {
    let aiff = dir.appendingPathComponent("\(name).aiff")
    let wav = dir.appendingPathComponent("\(name).wav")
    func run(_ exe: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw SpeechFailure("\(exe) exited \(p.terminationStatus)") }
    }
    try run("/usr/bin/say", ["-o", aiff.path, phrase])
    try run("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEF32@48000", "-c", "1", aiff.path, wav.path])
    return wav
}

@main struct CheckSpeechMain {
    static func main() throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        checkAligner()
        checkAdversarialAligner()
        checkOverlapDedupe()
        print("aligner + overlap: \(passes) passed, \(failures) failed")
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count >= 2 else { exit(failures == 0 ? 0 : 1) }

        let phrase = args[0]
        let files = args.dropFirst().map { URL(fileURLWithPath: $0) }
        for f in files { try checkConverterAndRMS(f) }

        let refEnds = referenceWordEndTimes(files[0], phrase: phrase)

        var results: [BenchmarkResult] = []
        if #available(macOS 26.0, *) {
            print("SpeechTranscriber.isAvailable \(SpeechTranscriber.isAvailable)")
            if let r = try transcribe(files[0], phrase: phrase, label: "Dictation (default lowLatency)", preference: .lowLatency, wordEndTimes: refEnds) {
                results.append(r)
            }
            if let r = try transcribe(files[0], phrase: phrase, label: "SpeechTranscriber (baseline)", preference: .highAccuracy, wordEndTimes: refEnds) {
                results.append(r)
            }
        }
        let legacyFile = files.count > 1 ? files[1] : files[0]
        if let r = try transcribe(legacyFile, phrase: phrase, label: "SFSpeechRecognizer (legacy)", preference: .legacy, wordEndTimes: refEnds) {
            results.append(r)
        }
        // Real mid-sentence dual-task overlapping handoff proof (forces handoff at 2.8s on a ~5.5s clip).
        if let r = try transcribe(files[0], phrase: phrase, label: "SFSpeechRecognizer (2.8s handoff)", preference: .legacy, legacyMaxTask: 2.8, wordEndTimes: refEnds) {
            results.append(r)
        }

        // Jargon + live contextualStrings proof using upcomingContextStrings() from ScriptAligner.
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("webcam-speech-\(ProcessInfo.processInfo.processIdentifier)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let jargonPhrase = "Today SpeechAnalyzer and CoreMedia stream AVFoundation buffers into SwiftUI on macOS with Metal and Kubernetes."
        let jargonWAV = try synthesizeWAV(jargonPhrase, in: tmpDir, name: "jargon")
        let jargonAligner = ScriptAligner(script: jargonPhrase)
        let jargonCtx = jargonAligner.upcomingContextStrings()
        if #available(macOS 26.0, *) {
            if let r = try transcribe(jargonWAV, phrase: jargonPhrase, label: "Dictation jargon + ctx", preference: .lowLatency, contextualStrings: jargonCtx, minRecall: 0.90) {
                results.append(r)
            }
        }

        // Unit tests for Parakeet front-end & packaging invariants (Tracks 02, 06, 07, 08, 10)
        expect(SpeechEngine.resolveLocale("").identifier == "en_US", "resolveLocale defaults to en_US (never en_IN)")
        expect(SpeechEngine.resolveLocale("en_GB").identifier == "en_GB", "resolveLocale preserves explicit locale")

        // AudioConditioner: DC blocker removes Brio 100 -42.1 dBFS DC bias
        do {
            let cond = AudioConditioner()
            var dcBuf = [Float](repeating: 0.00782, count: 16_000) // 1.0s pure DC
            _ = dcBuf.withUnsafeMutableBufferPointer { cond.processInPlace($0) }
            let tail = dcBuf.suffix(4000)
            let mean = abs(tail.reduce(0, +) / Float(tail.count))
            expect(mean < 1e-4, "AudioConditioner removes Brio DC bias", "\(mean)")
            expect(cond.telemetry.gainDB < 0.1, "AudioConditioner keeps idle gainDB at 0", "\(cond.telemetry.gainDB)")
            expect(cond.telemetry.normalizedLevel < 0.02, "AudioConditioner DC-free idle normalizedLevel == 0", "\(cond.telemetry.normalizedLevel)")

            // Quiet speech (-42 dBFS 220 Hz sine) after 0.5s of -60 dBFS quiet room floor gets boosted without clipping
            let condQuiet = AudioConditioner()
            var roomNoise = (0..<8_000).map { i -> Float in
                0.00782 + 0.0014 * sinf(2 * .pi * 97 * Float(i) / 16_000)
            }
            _ = roomNoise.withUnsafeMutableBufferPointer { condQuiet.processInPlace($0) }
            var quietBuf = (0..<32_000).map { i -> Float in
                0.00782 + 0.011 * sinf(2 * .pi * 220 * Float(i) / 16_000)
            }
            _ = quietBuf.withUnsafeMutableBufferPointer { condQuiet.processInPlace($0) }
            expect(condQuiet.telemetry.gainDB >= 6.0 && condQuiet.telemetry.gainDB <= 14.1, "AudioConditioner boosts quiet speech", "gainDB=\(condQuiet.telemetry.gainDB)")

            // Loud speech (-14 dBFS) stays untouched (~0 dB)
            let condLoud = AudioConditioner()
            var loudBuf = (0..<16_000).map { i -> Float in
                0.28 * sinf(2 * .pi * 220 * Float(i) / 16_000)
            }
            _ = loudBuf.withUnsafeMutableBufferPointer { condLoud.processInPlace($0) }
            expect(condLoud.telemetry.gainDB < 0.5, "AudioConditioner leaves loud speech untouched", "gainDB=\(condLoud.telemetry.gainDB)")

            // Isolated 15 ms keyboard click does not trigger speech gain pumping
            let condClick = AudioConditioner()
            var clickBuf = [Float](repeating: 0, count: 16_000)
            clickBuf[8000] = 0.25
            clickBuf[8001] = -0.20
            _ = clickBuf.withUnsafeMutableBufferPointer { condClick.processInPlace($0) }
            expect(condClick.telemetry.gainDB < 0.1, "AudioConditioner rejects isolated click", "gainDB=\(condClick.telemetry.gainDB)")
        }

        // SentencePieceHotwordEncoder: strips `:` and `/` so sherpa-onnx never aborts EncodeHotwords
        do {
            let fakeTokens = "<blk> 0\n\u{2581}9 1\n\u{2581}30 2\n\u{2581}ci 3\n\u{2581}cd 4\n\u{2581}ff 5\nm 6\np 7\ne 8\ng 9\n"
            let enc = SentencePieceHotwordEncoder(tokensContent: fakeTokens)
            let encoded = enc.encode(phrases: ["9:30", "CI/CD", "ffmpeg"], scoreBoost: 1.6)
            expect(!encoded.contains("9:30"), "HotwordEncoder strips colons from phrase tokens", encoded)
            expect(encoded.contains("\u{2581}ff m p e g :1.60"), "HotwordEncoder encodes ffmpeg", encoded)
            expect(encoded.split(separator: "/").count == 3, "HotwordEncoder preserves 3 sanitized entries", encoded)
        }

        // SpeechModelManager SHA-256 verification rejects mismatch
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("webcam-sha-test-\(UUID().uuidString)")
            try! Data("hello parakeet".utf8).write(to: tmp)
            defer { try? FileManager.default.removeItem(at: tmp) }
            var threw = false
            do {
                try SpeechModelManager.verifySHA256(fileURL: tmp, expected: String(repeating: "0", count: 64))
            } catch { threw = true }
            expect(threw, "SpeechModelManager rejects corrupt SHA-256")
        }

        // Live Parakeet v2 test when models are present locally
        if SpeechModelManager.shared.isParakeetReady {
            if let r = try transcribe(files[0], phrase: phrase, label: "Parakeet v2 (sherpa-onnx)", preference: .parakeet, wordEndTimes: refEnds) {
                results.append(r)
            }
            if let r = try transcribe(jargonWAV, phrase: jargonPhrase, label: "Parakeet v2 jargon + hw", preference: .parakeet, contextualStrings: jargonCtx, minRecall: 0.90) {
                results.append(r)
            }
        } else {
            print("Parakeet v2 live check skipped (models not yet in \(SpeechModelManager.shared.rootFolder.path))")
        }

        if !results.isEmpty {
            print("\n=== 1x Real-Time Benchmark Summary ===")
            for r in results {
                let lag = r.meanWordLagMs.map { String(format: "%4.0fms", $0) } ?? "   n/a"
                print(String(format: "  %-34s | TTFW %4.0fms | cadence %4.0fms | wordLag %@ | bursts %2d | recall %3.0f%% | %d/%d",
                             (r.label as NSString).utf8String!, r.ttfwMs, r.medianCadenceMs, lag,
                             r.burstCount, r.recall * 100, r.reachedWords, r.totalWords))
            }
        }

        print("speech: \(passes) passed, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
