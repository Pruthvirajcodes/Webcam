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

    /// Canonical tokens for one written or spoken word.
    /// Handles contractions ("Don't" → ["do", "not"]), compounds ("real-time" → ["real", "time"]),
    /// currencies ("$20" → ["twenty", "dollars"]), decimals ("3.5" → ["three", "point", "five"]),
    /// multi-digit numbers and years ("2026" → ["twenty", "twenty", "six"]), ordinals ("1st" → ["first"]),
    /// alphanumeric suffixes ("100x" → ["one", "hundred", "x"]), and homophones ("2" → "to").
    static func tokens(_ word: String) -> [String] {
        let normalized = word
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US"))
            .lowercased()

        // Strip outer punctuation while preserving currency symbols, %, +, &, and internal ./,'
        let trimmed = trimOuterPunctuation(normalized)
        guard !trimmed.isEmpty else { return [] }

        // Handle leading currency symbols like "$20", "$3.50", "$1.5m", "€50", "£10", "₹500".
        if let first = trimmed.first, let currency = currencies[first] {
            let rest = String(trimmed.dropFirst())
            if !rest.isEmpty, rest.first?.isNumber == true {
                return expandCurrency(rest, singular: currency.singular, plural: currency.plural)
            }
        }

        // Expand inline symbols (&, %, +) that separate or decorate words.
        let expandedSymbols = trimmed
            .replacingOccurrences(of: "&", with: " and ")
            .replacingOccurrences(of: "%", with: " percent ")
            .replacingOccurrences(of: "+", with: " plus ")

        var out: [String] = []
        for piece in expandedSymbols.split(whereSeparator: { $0.isWhitespace }) {
            appendNormalizedPiece(String(piece), into: &out)
        }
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

    /// Parses a multi-token spoken English number starting at `index` (e.g. "twenty twenty six" → 2026,
    /// "two thousand and twenty six" → 2026, "a hundred" → 100, "fifteen hundred" → 1500).
    /// Returns `(value, tokenCount)` only for structured multi-token numbers (never collapses bare
    /// sequences like "one two three").
    static func parseSpokenNumber(_ tokens: [String], at index: Int) -> (value: Int, count: Int)? {
        let n = tokens.count
        guard index < n else { return nil }

        // Helper for small values in canonical token form ("to" = 2, "for" = 4).
        func smallValue(_ tok: String) -> Int? { numberWordValues[tok] }
        func tensValue(_ tok: String) -> Int? { tensWordValues[tok] }
        func onesValue(_ tok: String) -> Int? { onesWordValues[tok] }

        // 1. Year-style pairs: "twenty twenty six" (2026), "nineteen ninety nine" (1999),
        //    "twenty oh five" (2005), "ten eighty" (1080).
        if let hi = smallValue(tokens[index]), hi >= 10, hi <= 20, index + 1 < n {
            let next = tokens[index + 1]
            if next == "oh" || next == "o" || next == "zero", index + 2 < n,
               let ones = onesValue(tokens[index + 2]), ones >= 1, ones <= 9 {
                return (hi * 100 + ones, 3)
            }
            if let t = tensValue(next) {
                if index + 2 < n, let ones = onesValue(tokens[index + 2]), ones >= 1, ones <= 9 {
                    return (hi * 100 + t + ones, 3)
                }
                return (hi * 100 + t, 2)
            }
            if let teen = smallValue(next), teen >= 10, teen <= 19 {
                return (hi * 100 + teen, 2)
            }
        }

        // 2. Standard magnitude grammar: "[a|one..99] [hundred|thousand|million|billion] [and] ..."
        var i = index
        var total = 0
        var current = 0
        var hasScale = false
        var hasTensOnes = false
        var consumed = 0

        while i < n {
            let tok = tokens[i]
            if tok == "and" {
                // Allow "and" only inside an active large number (e.g., "two thousand and twenty six").
                if hasScale, i + 1 < n,
                   (smallValue(tokens[i + 1]) != nil || tensValue(tokens[i + 1]) != nil) {
                    i += 1
                    continue
                }
                break
            }
            if tok == "a" {
                // "a hundred", "a thousand", "a million", "a billion"
                if current == 0, i + 1 < n, scaleWordValues[tokens[i + 1]] != nil {
                    current = 1
                    i += 1
                    consumed = i - index
                    continue
                }
                break
            }
            if let scale = scaleWordValues[tok] {
                if scale == 100 {
                    if current == 0 { current = 1 }
                    // Prevent "100 100"
                    else if current >= 100 { break }
                    current *= 100
                } else {
                    if current == 0 { current = 1 }
                    total += current * scale
                    current = 0
                }
                hasScale = true
                i += 1
                consumed = i - index
                continue
            }
            if let t = tensValue(tok) {
                if current % 100 != 0 { break }
                current += t
                i += 1
                consumed = i - index
                if i < n, let o = onesValue(tokens[i]), o >= 1, o <= 9 {
                    current += o
                    i += 1
                    consumed = i - index
                    hasTensOnes = true
                }
                continue
            }
            if let v = smallValue(tok) {
                // Don't merge adjacent bare single digits like "one two three".
                if current % 100 != 0 { break }
                if v < 10 && !hasScale && (i + 1 >= n || scaleWordValues[tokens[i + 1]] == nil) {
                    break
                }
                if v >= 10 && v <= 19 && !hasScale && (i + 1 >= n || scaleWordValues[tokens[i + 1]] == nil) {
                    break
                }
                current += v
                i += 1
                consumed = i - index
                continue
            }
            break
        }

        let value = total + current
        if consumed >= 2 && (hasScale || hasTensOnes) {
            return (value, consumed)
        }
        if consumed == 1 && hasScale {
            // Bare "hundred" / "thousand" → 100 / 1000 so "hundred x" matches "one hundred x".
            return (value, 1)
        }
        return nil
    }

    // MARK: - Internal tokenization helpers

    private static func trimOuterPunctuation(_ s: String) -> String {
        let keep: Set<Character> = ["$", "€", "£", "₹", "%", "+", "&"]
        var start = s.startIndex
        var end = s.endIndex
        while start < end {
            let c = s[start]
            if c.isLetter || c.isNumber || keep.contains(c) { break }
            start = s.index(after: start)
        }
        while end > start {
            let prev = s.index(before: end)
            let c = s[prev]
            if c.isLetter || c.isNumber || keep.contains(c) { break }
            end = prev
        }
        return String(s[start..<end])
    }

    private static func expandCurrency(_ rest: String, singular: String, plural: String) -> [String] {
        // Handle shorthand magnitudes like "$1.5m", "$2b", "$10k".
        var body = rest
        var magnitude: String?
        if let last = body.last, body.count > 1 {
            switch last {
            case "k": magnitude = "thousand"; body.removeLast()
            case "m": magnitude = "million"; body.removeLast()
            case "b": magnitude = "billion"; body.removeLast()
            default: break
            }
        }
        let cleaned = body.replacingOccurrences(of: ",", with: "")
        if let mag = magnitude {
            var out: [String] = []
            appendDecimalOrInteger(cleaned, into: &out)
            out.append(mag)
            out.append(plural)
            return out
        }
        let parts = cleaned.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 2, let whole = Int(parts[0]), let fracInt = Int(parts[1]), parts[1].count <= 2 {
            var out: [String] = []
            appendInteger(whole, into: &out)
            out.append(whole == 1 ? singular : plural)
            if fracInt > 0 {
                let cents = parts[1].count == 1 ? fracInt * 10 : fracInt
                appendInteger(cents, into: &out)
                out.append(cents == 1 ? "cent" : "cents")
            }
            return out
        }
        if let whole = Int(cleaned) {
            var out: [String] = []
            appendInteger(whole, into: &out)
            out.append(whole == 1 ? singular : plural)
            return out
        }
        var out: [String] = []
        appendNormalizedPiece(rest, into: &out)
        out.append(plural)
        return out
    }

    private static func appendNormalizedPiece(_ piece: String, into out: inout [String]) {
        // Keep internal commas/periods inside numbers (1,500 or 3.5 or 2.0.1), split other punctuation.
        let chars = Array(piece)
        var part = ""
        func flushPart() {
            defer { part = "" }
            guard !part.isEmpty else { return }
            appendAtom(part, into: &out)
        }
        for (idx, ch) in chars.enumerated() {
            if ch.isLetter || ch.isNumber || ch == "'" {
                part.append(ch)
            } else if (ch == "." || ch == ","),
                      idx > 0, idx + 1 < chars.count,
                      chars[idx - 1].isNumber, chars[idx + 1].isNumber {
                part.append(ch)
            } else {
                flushPart()
            }
        }
        flushPart()
    }

    private static func appendAtom(_ atom: String, into out: inout [String]) {
        // 1. Apostrophe-sensitive contractions first ("we'll" ≠ "well", "i'll" ≠ "ill", "we're" ≠ "were").
        if let expanded = apostropheContractions[atom] {
            out.append(contentsOf: expanded)
            return
        }
        let bare = atom.replacingOccurrences(of: "'", with: "")
        guard !bare.isEmpty else { return }

        // 2. Pure decimal or comma-formatted integer ("3.5", "1,500", "2026", "42").
        if bare.allSatisfy({ $0.isNumber || $0 == "." || $0 == "," }) {
            let cleaned = bare.replacingOccurrences(of: ",", with: "")
            appendDecimalOrInteger(cleaned, into: &out)
            return
        }

        // 3. Ordinals ("1st", "2nd", "3rd", "4th", "21st", "100th") and decades ("90s", "1990s").
        if let ord = expandOrdinal(bare) {
            out.append(contentsOf: ord)
            return
        }
        if let decade = expandDecade(bare) {
            out.append(contentsOf: decade)
            return
        }

        // 4. Contractions without apostrophes ("dont", "cant", "gonna", etc.).
        if let expanded = contractions[bare] {
            out.append(contentsOf: expanded)
            return
        }

        // 5. Alphanumeric compounds ("100x", "4k", "1080p", "60fps", "m2", "v2.5").
        if bare.contains(where: \.isNumber) && bare.contains(where: \.isLetter) {
            var seg = ""
            var inNum = false
            func flushSeg() {
                defer { seg = "" }
                guard !seg.isEmpty else { return }
                if inNum {
                    appendDecimalOrInteger(seg.replacingOccurrences(of: ",", with: ""), into: &out)
                } else {
                    out.append(homophones[seg] ?? seg)
                }
            }
            for ch in bare {
                let isNumChar = ch.isNumber || ch == "." || ch == ","
                if seg.isEmpty {
                    inNum = isNumChar
                    seg.append(ch)
                } else if isNumChar == inNum {
                    seg.append(ch)
                } else {
                    flushSeg()
                    inNum = isNumChar
                    seg.append(ch)
                }
            }
            flushSeg()
            return
        }

        // 6. Regular word.
        out.append(homophones[bare] ?? bare)
    }

    private static func appendDecimalOrInteger(_ cleaned: String, into out: inout [String]) {
        if cleaned.contains(".") {
            let parts = cleaned.split(separator: ".", omittingEmptySubsequences: false)
            for (idx, part) in parts.enumerated() {
                if idx > 0 { out.append("point") }
                let s = String(part)
                if idx == 0, let whole = Int(s) {
                    appendInteger(whole, into: &out)
                } else {
                    // Digits after decimal point: "3.5" → "five", "3.14" → "one four".
                    if s.count == 1, let d = Int(s) {
                        appendInteger(d, into: &out)
                    } else {
                        for ch in s {
                            if let d = Int(String(ch)) { appendInteger(d, into: &out) }
                        }
                    }
                }
            }
            return
        }
        if let value = Int(cleaned) {
            appendInteger(value, into: &out)
        } else {
            out.append(cleaned)
        }
    }

    private static func appendInteger(_ value: Int, into out: inout [String]) {
        if value < 0 { out.append("minus"); appendInteger(-value, into: &out); return }
        if let direct = smallSpelled[value] {
            out.append(homophones[direct] ?? direct)
            return
        }
        // Natural spoken form for 4-digit years (1900–2099) and common resolutions (1080).
        if value >= 2010 && value <= 2099 {
            appendInteger(20, into: &out)
            appendInteger(value - 2000, into: &out)
            return
        }
        if value >= 1900 && value <= 1999 {
            appendInteger(19, into: &out)
            let rem = value - 1900
            if rem == 0 { out.append("hundred") }
            else if rem < 10 { out.append("oh"); appendInteger(rem, into: &out) }
            else { appendInteger(rem, into: &out) }
            return
        }
        if value == 1080 {
            appendInteger(10, into: &out)
            appendInteger(80, into: &out)
            return
        }
        if value < 100 {
            let tens = (value / 10) * 10
            let ones = value % 10
            if let t = smallSpelled[tens] { out.append(t) }
            if ones > 0 { appendInteger(ones, into: &out) }
            return
        }
        if value < 1000 {
            appendInteger(value / 100, into: &out)
            out.append("hundred")
            let rem = value % 100
            if rem > 0 { appendInteger(rem, into: &out) }
            return
        }
        if value < 1_000_000 {
            appendInteger(value / 1000, into: &out)
            out.append("thousand")
            let rem = value % 1000
            if rem > 0 { appendInteger(rem, into: &out) }
            return
        }
        if value < 1_000_000_000 {
            appendInteger(value / 1_000_000, into: &out)
            out.append("million")
            let rem = value % 1_000_000
            if rem > 0 { appendInteger(rem, into: &out) }
            return
        }
        out.append(String(value))
    }

    private static func expandOrdinal(_ bare: String) -> [String]? {
        guard bare.count >= 3 else { return nil }
        let suffix = String(bare.suffix(2))
        guard suffix == "st" || suffix == "nd" || suffix == "rd" || suffix == "th" else { return nil }
        let prefix = String(bare.dropLast(2))
        guard let n = Int(prefix), n >= 1, n <= 1000 else { return nil }
        if let direct = ordinalSmall[n] { return [direct] }
        if n < 100 {
            let tens = (n / 10) * 10
            let ones = n % 10
            if ones == 0, let t = ordinalTens[tens] { return [t] }
            if let t = smallSpelled[tens], let o = ordinalSmall[ones] { return [t, o] }
        }
        if n == 100 { return ["one", "hundredth"] }
        if n == 1000 { return ["one", "thousandth"] }
        return nil
    }

    private static func expandDecade(_ bare: String) -> [String]? {
        guard bare.hasSuffix("s") else { return nil }
        let prefix = String(bare.dropLast())
        guard let n = Int(prefix), n % 10 == 0 else { return nil }
        let decadeNames: [Int: String] = [
            20: "twenties", 30: "thirties", 40: "forties", 50: "fifties",
            60: "sixties", 70: "seventies", 80: "eighties", 90: "nineties"
        ]
        if let name = decadeNames[n] { return [name] }
        if n >= 1920 && n <= 1990, let name = decadeNames[n - 1900] { return ["nineteen", name] }
        return nil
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

    private static let currencies: [Character: (singular: String, plural: String)] = [
        "$": ("dollar", "dollars"),
        "€": ("euro", "euros"),
        "£": ("pound", "pounds"),
        "₹": ("rupee", "rupees")
    ]

    private static let smallSpelled: [Int: String] = [
        0: "zero", 1: "one", 2: "two", 3: "three", 4: "four", 5: "five", 6: "six", 7: "seven", 8: "eight",
        9: "nine", 10: "ten", 11: "eleven", 12: "twelve", 13: "thirteen", 14: "fourteen", 15: "fifteen",
        16: "sixteen", 17: "seventeen", 18: "eighteen", 19: "nineteen", 20: "twenty", 30: "thirty", 40: "forty",
        50: "fifty", 60: "sixty", 70: "seventy", 80: "eighty", 90: "ninety"
    ]

    private static let ordinalSmall: [Int: String] = [
        1: "first", 2: "second", 3: "third", 4: "fourth", 5: "fifth", 6: "sixth", 7: "seventh", 8: "eighth",
        9: "ninth", 10: "tenth", 11: "eleventh", 12: "twelfth", 13: "thirteenth", 14: "fourteenth", 15: "fifteenth",
        16: "sixteenth", 17: "seventeenth", 18: "eighteenth", 19: "nineteenth"
    ]

    private static let ordinalTens: [Int: String] = [
        20: "twentieth", 30: "thirtieth", 40: "fortieth", 50: "fiftieth",
        60: "sixtieth", 70: "seventieth", 80: "eightieth", 90: "ninetieth"
    ]

    private static let onesWordValues: [String: Int] = [
        "zero": 0, "oh": 0, "o": 0, "one": 1, "two": 2, "to": 2, "three": 3, "four": 4, "for": 4,
        "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9
    ]

    private static let numberWordValues: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "to": 2, "three": 3, "four": 4, "for": 4, "five": 5, "six": 6,
        "seven": 7, "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13,
        "fourteen": 14, "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19,
        "twenty": 20
    ]

    private static let tensWordValues: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90
    ]

    private static let scaleWordValues: [String: Int] = [
        "hundred": 100, "thousand": 1_000, "million": 1_000_000, "billion": 1_000_000_000
    ]

    private static let apostropheContractions: [String: [String]] = [
        "i'll": ["i", "will"], "we'll": ["we", "will"], "he'll": ["he", "will"], "she'll": ["she", "will"],
        "i'd": ["i", "would"], "you'd": ["you", "would"], "we'd": ["we", "would"], "they'd": ["they", "would"],
        "he's": ["he", "is"], "she's": ["she", "is"], "we're": ["we", "are"], "let's": ["let", "us"],
        "here's": ["here", "is"], "there's": ["there", "is"]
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
            ["way", "weigh"], ["which", "witch"], ["whose", "whos"], ["okay", "ok"], ["alright", "allright"],
            ["cent", "sent", "scent"], ["cents", "sense", "scents"], ["role", "roll"], ["site", "sight", "cite"]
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
    /// Token indexes that begin a sentence or paragraph (used for fast retake detection).
    let sentenceStarts: Set<Int>

    /// How far ahead a single spoken word may jump when it skips script words.
    var maxSkip = 4
    /// How many already-spoken tokens a repeated word may match before it counts as noise.
    var backtrack = 4
    /// How far a three-word phrase may jump when the speaker leaves out a whole passage.
    var resyncWindow = 80
    /// How many tokens behind the cursor to search for an intentional sentence restart / retake.
    var retakeWindow = 28

    private(set) var committed = 0
    private(set) var position = 0
    private var previewCount = 0
    private var ignoredPrefix = 0
    /// Unmatched trailing tokens carried across incremental `.final` chunk boundaries
    /// (so multi-word compounds like "speech" | "analyzer" or "Mac" | "OS" match seamlessly).
    private var pendingTail: [String] = []
    private let tokenTexts: [String]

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

        var builtTokens: [Token] = []
        var sentStarts: Set<Int> = []
        var nextIsSentenceStart = true
        for (i, w) in words.enumerated() {
            if starts.contains(i) { nextIsSentenceStart = true }
            let wordTokens = SpeechText.tokens(w)
            if !wordTokens.isEmpty && nextIsSentenceStart {
                sentStarts.insert(builtTokens.count)
                nextIsSentenceStart = false
            }
            for tok in wordTokens { builtTokens.append(Token(text: tok, word: i)) }
            if let last = w.trimmingCharacters(in: CharacterSet(charactersIn: "\"”’') ]")).last,
               last == "." || last == "!" || last == "?" {
                nextIsSentenceStart = true
            }
        }
        tokens = builtTokens
        tokenTexts = builtTokens.map(\.text)
        sentenceStarts = sentStarts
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
        let combined = pendingTail + spoken.dropFirst(skip)
        let (newPos, matchedEnd) = advance(from: committed, combined, partialLast: false)
        committed = newPos
        position = committed
        pendingTail = Array(combined.dropFirst(matchedEnd).suffix(4))
        previewCount = 0
    }

    /// In-progress speech. Recomputed from the committed position on every update, so a
    /// revised hypothesis never leaves the cursor stranded ahead.
    mutating func preview(_ text: String) {
        let spoken = SpeechText.spokenTokens(text)
        previewCount = spoken.count
        let combined = pendingTail + spoken.dropFirst(min(ignoredPrefix, spoken.count))
        position = advance(from: committed, combined, partialLast: true).pos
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

    /// Extracts high-value upcoming vocabulary (technical terms, acronyms, proper nouns,
    /// distinctive content words, and short phrases) to bias on-device speech recognition.
    func upcomingContextStrings(limit: Int = 60) -> [String] {
        guard !words.isEmpty, limit > 0 else { return [] }
        let start = max(0, min(nextWord, words.count - 1) - 4)
        let end = min(words.count, start + 140)
        let windowRange = start..<end

        var tier1: [String] = [] // CamelCase, ALLCAPS acronyms, alphanumeric/symbols, mid-sentence proper nouns
        var tier2: [String] = [] // Distinctive long words & high-value bigrams
        var tier3: [String] = [] // Other upcoming content words

        var seen: Set<String> = []
        func consider(_ phrase: String, tier: Int) {
            let clean = phrase
                .replacingOccurrences(of: ":", with: " ")
                .replacingOccurrences(of: "/", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard clean.count >= 2 else { return }
            let key = clean.lowercased()
            guard !seen.contains(key) else { return }
            seen.insert(key)
            switch tier {
            case 1: tier1.append(clean)
            case 2: tier2.append(clean)
            default: tier3.append(clean)
            }
        }

        func cleanSurface(_ raw: String) -> String {
            let keep: Set<Character> = ["$", "€", "£", "₹", "%", "+", "#"]
            var s = raw.startIndex
            var e = raw.endIndex
            while s < e {
                let c = raw[s]
                if c.isLetter || c.isNumber || keep.contains(c) { break }
                s = raw.index(after: s)
            }
            while e > s {
                let prev = raw.index(before: e)
                let c = raw[prev]
                if c.isLetter || c.isNumber || keep.contains(c) { break }
                e = prev
            }
            return String(raw[s..<e])
        }

        func isSentenceBoundaryBefore(_ wordIdx: Int) -> Bool {
            if wordIdx == 0 || paragraphStarts.contains(wordIdx) { return true }
            let prev = words[wordIdx - 1].trimmingCharacters(in: CharacterSet(charactersIn: "\"”’')]"))
            guard let last = prev.last else { return false }
            return last == "." || last == "!" || last == "?"
        }

        var prevClean: String?
        var prevIsHighValue = false
        var bigramBudget = max(4, limit / 4)

        for idx in windowRange {
            let surface = cleanSurface(words[idx])
            let lower = surface.lowercased()
            guard surface.count >= 2 else { prevClean = nil; prevIsHighValue = false; continue }

            let hasUpperAfterFirst = surface.dropFirst().contains(where: \.isUppercase)
            let letters = surface.filter(\.isLetter)
            let isAllCapsAcronym = letters.count >= 2 && letters.allSatisfy(\.isUppercase)
            let isMixedAlphaNum = surface.contains(where: \.isNumber) && surface.contains(where: \.isLetter)
            let isMidSentenceProper = surface.first?.isUppercase == true && !isSentenceBoundaryBefore(idx) && !SpeechText.isStopword(lower)
            let isStop = SpeechText.isStopword(lower)

            let isHighValue = hasUpperAfterFirst || isAllCapsAcronym || isMixedAlphaNum || isMidSentenceProper
            if isHighValue {
                consider(surface, tier: 1)
            } else if !isStop && surface.count >= 6 {
                consider(surface, tier: 2)
            } else if !isStop && surface.count >= 3 {
                consider(surface, tier: 3)
            }

            // Capture 2-word proper noun / technical bigrams (e.g., "Mac mini", "live captions").
            if bigramBudget > 0, let prev = prevClean, !isSentenceBoundaryBefore(idx),
               (isHighValue && prevIsHighValue) || (isMidSentenceProper && prevIsHighValue) {
                let bigram = "\(prev) \(surface)"
                if !seen.contains(bigram.lowercased()) {
                    consider(bigram, tier: 2)
                    bigramBudget -= 1
                }
            }

            prevClean = isStop ? nil : surface
            prevIsHighValue = isHighValue
        }

        var result: [String] = []
        result.reserveCapacity(limit)
        for bucket in [tier1, tier2, tier3] {
            for item in bucket {
                if result.count >= limit { return result }
                result.append(item)
            }
        }
        return result
    }

    private mutating func move(to p: Int) {
        committed = p
        position = p
        pendingTail = []
        // Speech already heard belongs to the old position. Ignore it when it is re-sent.
        ignoredPrefix = previewCount
    }

    private func advance(from start: Int, _ w: [String], partialLast: Bool) -> (pos: Int, matchedEnd: Int) {
        let t = tokenTexts
        let n = t.count
        var p = start, i = 0
        var matchedEnd = 0
        var unmatchedRun = 0
        while i < w.count, p < n {
            let word = w[i]
            let hasNext = i + 1 < w.count

            // 1. Direct token match.
            if SpeechText.matches(word, t[p]) {
                p += 1; i += 1; matchedEnd = i; unmatchedRun = 0; continue
            }

            // 2. Spoken multiplier/unit aliases right after a number ("100 times" ↔ "100 x", "10 thousand" ↔ "10 k").
            if p > 0, isMultiplierAlias(spoken: word, script: t[p], prevScript: t[p - 1]) {
                p += 1; i += 1; matchedEnd = i; unmatchedRun = 0; continue
            }

            // 3. Multi-token number equivalence ("two thousand and twenty six" ↔ "2026", "a hundred" ↔ "one hundred", "fifteen hundred" ↔ "1,500").
            if let (sVal, sLen) = SpeechText.parseSpokenNumber(t, at: p),
               let (wVal, wLen) = SpeechText.parseSpokenNumber(w, at: i),
               sVal == wVal {
                p += sLen; i += wLen; matchedEnd = i; unmatchedRun = 0; continue
            }

            // 4. Multi-token joins in both directions (2..5 tokens: "a p i" ↔ "api", "mac o s" ↔ "macos", "open a i" ↔ "openai", "to day" ↔ "today").
            if let joinedCount = matchJoinedSpoken(w, at: i, against: t[p]) {
                p += 1; i += joinedCount; matchedEnd = i; unmatchedRun = 0; continue
            }
            if let joinedCount = matchJoinedScript(t, at: p, against: word) {
                p += joinedCount; i += 1; matchedEnd = i; unmatchedRun = 0; continue
            }

            // 5. Partial prefix matching on the live volatile tail ("transcrib"/"transcribe" → "transcriber", "tele pro" → "teleprompter").
            if partialLast {
                if !hasNext, matchesPartialPrefix(spoken: word, script: t[p]) {
                    p += 1; i += 1; matchedEnd = i; unmatchedRun = 0; continue
                }
                if i + 1 == w.count - 1 {
                    let combined = word + w[i + 1]
                    if combined.count >= 4, !SpeechText.isStopword(t[p]), t[p].count > combined.count, t[p].hasPrefix(combined) {
                        p += 1; i += 2; matchedEnd = i; unmatchedRun = 0; continue
                    }
                }
            }

            // 6. Spoken fillers ("um", "uh", ...).
            if SpeechText.fillers.contains(word) { i += 1; matchedEnd = max(matchedEnd, i); continue }

            // 7. Intentional backwards retake / sentence restart (checked before single-word backtrack!).
            if let retake = retakeTarget(w, i, from: p, t) {
                p = retake.scriptPos
                i += retake.consumed
                matchedEnd = i
                unmatchedRun = 0
                continue
            }

            // 8. Single-word stumble or repeat of something just said: hold position.
            if (max(0, p - backtrack)..<p).contains(where: { SpeechText.matches(word, t[$0]) }) {
                i += 1; matchedEnd = max(matchedEnd, i); continue
            }

            // 9. Immediate short skip (1–2 words ahead). During an off-script ad-lib (unmatchedRun >= 3),
            //    require two-word confirmation so stray words in an ad-lib don't drift the cursor forward.
            if let j = skipTarget(word, next: hasNext ? w[i + 1] : nil, from: p, t, allowUnconfirmed: unmatchedRun < 3) {
                p = j + 1; i += 1; matchedEnd = i; unmatchedRun = 0; continue
            }

            // 10. Longer forward resync (skipped passage or rejoin after ad-lib).
            if let sync = resync(w, i, from: p, t) {
                p = sync.scriptPos
                i += sync.consumed
                matchedEnd = i
                unmatchedRun = 0
                continue
            }

            i += 1
            unmatchedRun += 1
        }
        return (p, matchedEnd)
    }

    private func isMultiplierAlias(spoken: String, script: String, prevScript: String) -> Bool {
        let isNumericPrev = prevScript == "hundred" || prevScript == "thousand" || prevScript == "million" ||
            prevScript == "ten" || prevScript == "twenty" || prevScript == "thirty" || prevScript == "forty" ||
            prevScript == "fifty" || prevScript == "sixty" || prevScript == "seventy" || prevScript == "eighty" ||
            prevScript == "ninety" || SpeechText.parseSpokenNumber([prevScript], at: 0) != nil ||
            ["one", "to", "three", "for", "five", "six", "seven", "eight", "nine"].contains(prevScript)
        guard isNumericPrev else { return false }
        if (script == "x" && spoken == "times") || (script == "times" && spoken == "x") { return true }
        if (script == "k" && spoken == "thousand") || (script == "thousand" && spoken == "k") { return true }
        return false
    }

    private func matchJoinedSpoken(_ w: [String], at i: Int, against scriptToken: String) -> Int? {
        let maxK = min(5, w.count - i)
        guard maxK >= 2 else { return nil }
        var combined = w[i]
        for k in 2...maxK {
            combined += w[i + k - 1]
            if combined == scriptToken { return k }
            if combined.count >= 6 && SpeechText.matches(combined, scriptToken) { return k }
            if combined.count > scriptToken.count + 2 { break }
        }
        return nil
    }

    private func matchJoinedScript(_ t: [String], at p: Int, against spokenToken: String) -> Int? {
        let maxK = min(5, t.count - p)
        guard maxK >= 2 else { return nil }
        var combined = t[p]
        for k in 2...maxK {
            combined += t[p + k - 1]
            if combined == spokenToken { return k }
            if combined.count >= 6 && SpeechText.matches(combined, spokenToken) { return k }
            if combined.count > spokenToken.count + 2 { break }
        }
        return nil
    }

    private func matchesPartialPrefix(spoken: String, script: String) -> Bool {
        guard spoken.count >= 3, !SpeechText.isStopword(script), script.count > spoken.count else { return false }
        if script.hasPrefix(spoken) { return true }
        // Tolerate trailing silent 'e' while decoding inflection ("transcribe" → "transcriber", "configure" → "configuring").
        if spoken.count >= 5, spoken.hasSuffix("e"), script.hasPrefix(spoken.dropLast()) { return true }
        return false
    }

    /// A skipped word. Distinctive words may jump up to two script words on their own (unless
    /// currently in an off-script ad-lib). Anything else needs the following spoken word to confirm.
    private func skipTarget(_ word: String, next: String?, from p: Int, _ t: [String], allowUnconfirmed: Bool) -> Int? {
        let last = min(p + maxSkip, t.count - 1)
        guard p + 1 <= last else { return nil }
        let distinctive = !SpeechText.isStopword(word) && word.count >= 4
        for j in (p + 1)...last where SpeechText.matches(word, t[j]) {
            if allowUnconfirmed && distinctive && j - p <= 2 { return j }
            if let next, j + 1 < t.count, SpeechText.matches(next, t[j + 1]) { return j }
        }
        return nil
    }

    /// Detects an intentional backwards retake / sentence restart (e.g. speaker stumbles mid-sentence
    /// and restarts from the beginning of the sentence or 3–28 tokens earlier).
    /// Searches closest-to-`p` first so repeated choruses never jump back to an earlier verse.
    private func retakeTarget(_ w: [String], _ i: Int, from p: Int, _ t: [String]) -> (scriptPos: Int, consumed: Int)? {
        guard p >= 2, i + 1 < w.count else { return nil }
        let low = max(0, p - retakeWindow)

        // Check 3-token phrase retake first (strongest signal: 3 matching tokens with ≥1 content word).
        if i + 2 < w.count {
            let p0 = w[i], p1 = w[i + 1], p2 = w[i + 2]
            let hasContent = !SpeechText.isStopword(p0) || !SpeechText.isStopword(p1) || !SpeechText.isStopword(p2)
            if hasContent, p >= 3 {
                var j = p - 3
                while j >= low {
                    if SpeechText.matches(p0, t[j]) && SpeechText.matches(p1, t[j + 1]) && SpeechText.matches(p2, t[j + 2]) {
                        // Closest match is at or right against `p`: repeating the immediate tail, not a retake.
                        if j + 3 >= p { return nil }
                        return (j + 3, 3)
                    }
                    j -= 1
                }
            }
        }

        // Check 2-token sentence-start retake (fast lock-on when speaker restarts the current/previous sentence).
        let p0 = w[i], p1 = w[i + 1]
        let hasStrongContent = (!SpeechText.isStopword(p0) && p0.count >= 4) || (!SpeechText.isStopword(p1) && p1.count >= 4)
        if hasStrongContent {
            var j = p - 2
            while j >= low {
                if sentenceStarts.contains(j),
                   SpeechText.matches(p0, t[j]) && SpeechText.matches(p1, t[j + 1]) {
                    if j + 2 >= p { return nil }
                    return (j + 2, 2)
                }
                j -= 1
            }
        }
        return nil
    }

    /// The speaker jumped further than `maxSkip` (skipped passage or rejoined after ad-lib).
    /// Matches 3 consecutive words (≥1 content word, fuzzy-tolerant) up to `resyncWindow`,
    /// or 2 consecutive strong content words (both ≥4 chars, non-stopwords) within a tighter 40-token window.
    private func resync(_ w: [String], _ i: Int, from p: Int, _ t: [String]) -> (scriptPos: Int, consumed: Int)? {
        let first = p + maxSkip + 1

        // 1. 3-word phrase resync up to resyncWindow.
        if i + 2 < w.count {
            let p0 = w[i], p1 = w[i + 1], p2 = w[i + 2]
            let hasContent = !SpeechText.isStopword(p0) || !SpeechText.isStopword(p1) || !SpeechText.isStopword(p2)
            let last = min(t.count - 3, p + resyncWindow)
            if hasContent, first <= last {
                for j in first...last {
                    if SpeechText.matches(p0, t[j]) && SpeechText.matches(p1, t[j + 1]) && SpeechText.matches(p2, t[j + 2]) {
                        return (j + 3, 3)
                    }
                }
            }
        }

        // 2. Fast 2-word rejoin on two consecutive strong content words within a closer window.
        if i + 1 < w.count {
            let p0 = w[i], p1 = w[i + 1]
            let strong0 = !SpeechText.isStopword(p0) && p0.count >= 4
            let strong1 = !SpeechText.isStopword(p1) && p1.count >= 4
            let last = min(t.count - 2, p + min(resyncWindow, 40))
            if strong0 && strong1, first <= last {
                for j in first...last {
                    if SpeechText.matches(p0, t[j]) && SpeechText.matches(p1, t[j + 1]) && (p0 == t[j] || p1 == t[j + 1]) {
                        return (j + 2, 2)
                    }
                }
            }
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
