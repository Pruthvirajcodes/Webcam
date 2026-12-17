import CoreGraphics
import Foundation

/// A transcript update from the speech engine. `volatile` replaces the previous volatile text.
/// `final` commits text and clears the volatile tail.
enum SpeechEvent: Equatable {
    case volatile(String)
    case final(String)
}

/// Text normalization and word matching shared by the teleprompter and its tests.
enum SpeechText {
    static func displayWords(_ text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    /// Canonical tokens for one written or spoken word. "Don't" becomes ["do", "not"],
    /// "real-time" becomes ["real", "time"], "2" becomes "to" and "their" becomes "there".
    static func tokens(_ word: String) -> [String] {
        let folded = word
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "&", with: " and ")
            .replacingOccurrences(of: "%", with: " percent ")
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US"))
            .lowercased()
        var out: [String] = []
        var part = ""
        func flush() {
            defer { part = "" }
            let bare = part.replacingOccurrences(of: "'", with: "")
            guard !bare.isEmpty else { return }
            let spelled = numbers[bare] ?? bare
            if let expanded = contractions[spelled] {
                out.append(contentsOf: expanded)
            } else {
                out.append(homophones[spelled] ?? spelled)
            }
        }
        for ch in folded {
            if ch.isLetter || ch.isNumber || ch == "'" { part.append(ch) } else { flush() }
        }
        flush()
        return out
    }

    static func spokenTokens(_ text: String) -> [String] {
        displayWords(text).flatMap(tokens)
    }

    static func isStopword(_ token: String) -> Bool { stopwords.contains(token) }

    /// Strong match between canonical tokens. Function words must match exactly; content
    /// words tolerate one or two edits, or a shared consonant skeleton.
    static func matches(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        if a.isEmpty || b.isEmpty || stopwords.contains(a) || stopwords.contains(b) { return false }
        let x = Array(a.unicodeScalars), y = Array(b.unicodeScalars)
        let shorter = min(x.count, y.count), longer = max(x.count, y.count)
        guard shorter >= 3, longer - shorter <= 2 else { return false }
        let distance = levenshtein(x, y)
        if longer <= 3 { return distance <= 1 && x[0] == y[0] }
        if distance <= (longer >= 7 ? 2 : 1) { return true }
        return shorter >= 4 && phonetic(a) == phonetic(b)
    }

    static func levenshtein(_ a: [Unicode.Scalar], _ b: [Unicode.Scalar]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = previous
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }

    /// A small consonant skeleton: Kaitlyn/Caitlin, Philip/Filip, Jeff/Geoff.
    static func phonetic(_ s: String) -> String {
        var t = s
        for (from, to) in [("ph", "f"), ("ck", "k"), ("gh", ""), ("dg", "j"), ("tch", "ch"), ("qu", "kw"), ("q", "k"),
                           ("x", "ks"), ("z", "s"), ("ce", "se"), ("ci", "si"), ("cy", "sy"), ("c", "k"), ("ge", "je"), ("gi", "ji")] {
            t = t.replacingOccurrences(of: from, with: to)
        }
        if t.hasPrefix("kn") || t.hasPrefix("wr") { t.removeFirst() }
        var out = ""
        var last: Character?
        for (i, ch) in t.enumerated() {
            if i > 0 && "aeiouyhw".contains(ch) { last = nil; continue }
            if ch != last { out.append(ch) }
            last = ch
        }
        if let first = out.first, "aeiouy".contains(first) { out = "a" + out.dropFirst() }
        return out
    }

    static let fillers: Set<String> = ["um", "umm", "uh", "uhh", "uhm", "er", "erm", "ah", "hmm", "mm", "mhm"]

    static let stopwords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "if", "so", "as", "at", "by", "for", "from", "in", "into", "of", "on", "onto",
        "to", "up", "with", "out", "off", "over", "than", "then", "that", "this", "these", "those", "there", "here", "i", "me",
        "my", "we", "us", "our", "you", "your", "he", "him", "his", "she", "her", "it", "its", "they", "them", "what", "which",
        "who", "whom", "when", "where", "why", "how", "is", "am", "are", "was", "were", "be", "been", "being", "do", "does",
        "did", "have", "has", "had", "will", "would", "can", "could", "should", "shall", "may", "might", "must", "not", "no",
        "yes", "all", "any", "some", "just", "very", "too", "also", "own", "same", "such", "only", "each", "both", "let", "get",
        "got", "go", "going", "want", "about", "like", "now", "well", "oh", "okay", "ok", "one", "s", "t"
    ]

    private static let numbers: [String: String] = [
        "0": "zero", "1": "one", "2": "two", "3": "three", "4": "four", "5": "five", "6": "six", "7": "seven", "8": "eight",
        "9": "nine", "10": "ten", "11": "eleven", "12": "twelve", "13": "thirteen", "14": "fourteen", "15": "fifteen",
        "16": "sixteen", "17": "seventeen", "18": "eighteen", "19": "nineteen", "20": "twenty", "30": "thirty", "40": "forty",
        "50": "fifty", "60": "sixty", "70": "seventy", "80": "eighty", "90": "ninety"
    ]

    private static let contractions: [String: [String]] = {
        var table: [String: [String]] = [
            "cannot": ["can", "not"], "cant": ["can", "not"], "wont": ["will", "not"], "im": ["i", "am"],
            "ive": ["i", "have"], "youve": ["you", "have"], "weve": ["we", "have"], "theyve": ["they", "have"],
            "youll": ["you", "will"], "theyll": ["they", "will"], "itll": ["it", "will"], "thats": ["that", "is"],
            "whats": ["what", "is"], "gonna": ["going", "to"], "wanna": ["want", "to"], "gotta": ["got", "to"]
        ]
        for verb in ["do", "does", "did", "would", "should", "could", "is", "are", "was", "were", "have", "has", "had", "must"] {
            table[verb + "nt"] = [verb, "not"]
        }
        return table
    }()

    private static let homophones: [String: String] = {
        let groups: [[String]] = [
            ["to", "too", "two"], ["for", "four", "fore"], ["there", "their", "theyre"], ["your", "youre"],
            ["right", "write", "rite"], ["no", "know"], ["new", "knew"], ["here", "hear"], ["by", "buy", "bye"],
            ["one", "won"], ["whether", "weather"], ["where", "wear"], ["whole", "hole"], ["eight", "ate"],
            ["through", "threw", "thru"], ["piece", "peace"], ["see", "sea"], ["be", "bee"], ["would", "wood"],
            ["week", "weak"], ["made", "maid"], ["meet", "meat"], ["son", "sun"], ["our", "hour"], ["aloud", "allowed"],
            ["break", "brake"], ["plain", "plane"], ["sale", "sail"], ["tale", "tail"], ["wait", "weight"],
            ["way", "weigh"], ["which", "witch"], ["whose", "whos"], ["okay", "ok"], ["alright", "allright"]
        ]
        var table: [String: String] = [:]
        for g in groups { for w in g { table[w] = g[0] } }
        return table
    }()
}

/// Follows a speaker through a script. Pure and deterministic: the same events always give
/// the same position. Positions are canonical token indexes; the UI reads display words.
struct ScriptAligner {
    struct Token: Equatable {
        let text: String
        let word: Int
    }

    let words: [String]
    /// Display word indexes that start a new paragraph in the script.
    let paragraphStarts: Set<Int>
    let tokens: [Token]

    /// How far ahead a single spoken word may jump when it skips script words.
    var maxSkip = 4
    /// How many already-spoken tokens a repeated word may match before it counts as noise.
    var backtrack = 4
    /// How far a three-word phrase may jump when the speaker leaves out a whole passage.
    var resyncWindow = 80

    private(set) var committed = 0
    private(set) var position = 0
    private var previewCount = 0
    private var ignoredPrefix = 0

    init(script: String) {
        var words: [String] = []
        var starts: Set<Int> = []
        for (i, line) in script.components(separatedBy: .newlines).enumerated() {
            let lineWords = SpeechText.displayWords(line)
            if i > 0, !words.isEmpty, !lineWords.isEmpty { starts.insert(words.count) }
            words.append(contentsOf: lineWords)
        }
        self.words = words
        paragraphStarts = starts
        tokens = words.enumerated().flatMap { i, w in SpeechText.tokens(w).map { Token(text: $0, word: i) } }
    }

    /// Index of the display word the speaker should say next. Equals `words.count` at the end.
    var nextWord: Int { position < tokens.count ? tokens[position].word : words.count }
    var isComplete: Bool { position >= tokens.count }
    var isEmpty: Bool { tokens.isEmpty }

    mutating func apply(_ event: SpeechEvent) {
        switch event {
        case .volatile(let text): preview(text)
        case .final(let text): commit(text)
        }
    }

    /// Finalized speech. Advances the committed position and clears the volatile tail.
    mutating func commit(_ text: String) {
        let spoken = SpeechText.spokenTokens(text)
        let skip = min(ignoredPrefix, spoken.count)
        ignoredPrefix -= skip
        committed = advance(from: committed, Array(spoken.dropFirst(skip)), partialLast: false)
        position = committed
        previewCount = 0
    }

    /// In-progress speech. Recomputed from the committed position on every update, so a
    /// revised hypothesis never leaves the cursor stranded ahead.
    mutating func preview(_ text: String) {
        let spoken = SpeechText.spokenTokens(text)
        previewCount = spoken.count
        position = advance(from: committed, Array(spoken.dropFirst(min(ignoredPrefix, spoken.count))), partialLast: true)
    }

    mutating func reset() { move(to: 0) }

    /// Moves the cursor one display word back or forward.
    mutating func step(_ delta: Int) {
        var p = position
        if delta < 0 {
            for _ in 0..<(-delta) where p > 0 {
                let w = tokens[p - 1].word
                p = tokens.firstIndex { $0.word == w } ?? p - 1
            }
        } else {
            for _ in 0..<delta where p < tokens.count {
                let w = tokens[p].word
                p = tokens.firstIndex { $0.word > w } ?? tokens.count
            }
        }
        move(to: p)
    }

    private mutating func move(to p: Int) {
        committed = p
        position = p
        // Speech already heard belongs to the old position. Ignore it when it is re-sent.
        ignoredPrefix = previewCount
    }

    private func advance(from start: Int, _ w: [String], partialLast: Bool) -> Int {
        let t = tokens.map(\.text)
        let n = t.count
        var p = start, i = 0
        while i < w.count, p < n {
            let word = w[i]
            let hasNext = i + 1 < w.count
            if SpeechText.matches(word, t[p]) { p += 1; i += 1; continue }
            if hasNext, word + w[i + 1] == t[p] { p += 1; i += 2; continue }
            if p + 1 < n, t[p] + t[p + 1] == word { p += 2; i += 1; continue }
            if partialLast, !hasNext, word.count >= 3, !SpeechText.isStopword(t[p]),
               t[p].count > word.count, t[p].hasPrefix(word) { p += 1; i += 1; continue }
            if SpeechText.fillers.contains(word) { i += 1; continue }
            // A stumble or restart: the word was just said. Hold position.
            if (max(0, p - backtrack)..<p).contains(where: { SpeechText.matches(word, t[$0]) }) { i += 1; continue }
            if let j = skipTarget(word, next: hasNext ? w[i + 1] : nil, from: p, t) { p = j + 1; i += 1; continue }
            if let j = resync(w, i, from: p, t) { p = j + 3; i += 3; continue }
            i += 1
        }
        return p
    }

    /// A skipped word. Distinctive words may jump up to two script words on their own.
    /// Anything else needs the following spoken word to confirm the jump.
    private func skipTarget(_ word: String, next: String?, from p: Int, _ t: [String]) -> Int? {
        let last = min(p + maxSkip, t.count - 1)
        guard p + 1 <= last else { return nil }
        let distinctive = !SpeechText.isStopword(word) && word.count >= 4
        for j in (p + 1)...last where SpeechText.matches(word, t[j]) {
            if distinctive && j - p <= 2 { return j }
            if let next, j + 1 < t.count, SpeechText.matches(next, t[j + 1]) { return j }
        }
        return nil
    }

    /// The speaker jumped further than `maxSkip`. Three exact words in a row, at least one
    /// of them a content word, re-anchor the cursor.
    private func resync(_ w: [String], _ i: Int, from p: Int, _ t: [String]) -> Int? {
        guard i + 2 < w.count else { return nil }
        let phrase = Array(w[i...(i + 2)])
        guard phrase.contains(where: { !SpeechText.isStopword($0) }) else { return nil }
        let first = p + maxSkip + 1, last = min(t.count - 3, p + resyncWindow)
        guard first <= last else { return nil }
        for j in first...last where t[j] == phrase[0] && t[j + 1] == phrase[1] && t[j + 2] == phrase[2] {
            return j
        }
        return nil
    }
}

/// Rolling caption text: finalized words followed by the current volatile hypothesis.
struct CaptionBuffer {
    private(set) var finals: [String] = []
    private(set) var volatile: [String] = []

    var words: [(text: String, isFinal: Bool)] {
        finals.map { ($0, true) } + volatile.map { ($0, false) }
    }
    var isEmpty: Bool { finals.isEmpty && volatile.isEmpty }

    mutating func apply(_ event: SpeechEvent) {
        switch event {
        case .volatile(let text):
            volatile = SpeechText.displayWords(text)
        case .final(let text):
            finals += SpeechText.displayWords(text)
            volatile = []
        }
    }

    /// Drops finalized words that scrolled out of view.
    mutating func dropFirst(_ count: Int) {
        finals.removeFirst(min(count, finals.count))
    }

    mutating func clear() {
        finals = []
        volatile = []
    }
}

enum LineWrap {
    /// Greedy word wrap. Earlier lines never change when words are appended, so rolling
    /// captions only redraw the last line.
    static func lines(widths: [CGFloat], space: CGFloat, maxWidth: CGFloat, breaks: Set<Int> = []) -> [Range<Int>] {
        var out: [Range<Int>] = []
        var start = 0
        var width: CGFloat = 0
        for (i, w) in widths.enumerated() {
            if i > start && (breaks.contains(i) || width + space + w > maxWidth) {
                out.append(start..<i)
                start = i
                width = w
            } else {
                width += (i > start ? space : 0) + w
            }
        }
        if start < widths.count { out.append(start..<widths.count) }
        return out
    }
}
