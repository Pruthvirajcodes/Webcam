import AppKit
import CoreMedia

/// Breaks a script into short lines at natural phrase boundaries, so each line reads in one
/// or two fixations and nothing dangles at a line end.
enum PhraseWrap {
    /// Words that belong with what follows. A line should not end on one.
    private static let binders: Set<String> = [
        "a", "an", "the", "of", "to", "in", "on", "at", "for", "with", "by", "from", "as", "and", "or", "but", "so", "if",
        "my", "your", "our", "their", "his", "her", "its", "this", "that", "these", "those", "is", "are", "was", "were",
        "be", "been", "am", "i'm", "it's", "you're", "we're", "i", "we", "you", "they", "he", "she", "it", "i'll", "we'll",
        "very", "really", "just", "not", "no", "than", "into", "onto", "over", "under", "about"
    ]
    /// Words that open a new phrase. A line may start on one.
    private static let leaders: Set<String> = [
        "and", "but", "or", "so", "because", "that", "which", "who", "when", "while", "if", "then", "than", "to", "with",
        "for", "in", "on", "at", "from", "by", "as", "into", "over", "under", "about", "without", "before", "after",
        "until", "unless", "although", "though", "since", "where"
    ]

    static func lines(words: [String], widths: [CGFloat], space: CGFloat, maxWidth: CGFloat, paragraphStarts: Set<Int> = []) -> [Range<Int>] {
        guard !words.isEmpty, words.count == widths.count else { return [] }
        var out: [Range<Int>] = []
        var start = 0
        let ends = paragraphStarts.filter { $0 > 0 && $0 < words.count }.sorted() + [words.count]
        for end in ends where end > start {
            out += paragraph(words, widths, space, maxWidth, start..<end)
            start = end
        }
        return out
    }

    /// Least-cost breaks for one paragraph: full lines, breaks after punctuation, no orphans.
    private static func paragraph(_ words: [String], _ widths: [CGFloat], _ space: CGFloat, _ maxWidth: CGFloat, _ range: Range<Int>) -> [Range<Int>] {
        let base = range.lowerBound
        let n = range.count
        let keys = range.map { key(words[$0]) }
        let stops = range.map { stop(words[$0]) }
        var best = [CGFloat](repeating: .greatestFiniteMagnitude, count: n + 1)
        var from = [Int](repeating: 0, count: n + 1)
        best[0] = 0
        for j in 1...n {
            var width: CGFloat = 0
            var i = j - 1
            while i >= 0 {
                width += widths[base + i] + (i < j - 1 ? space : 0)
                if width > maxWidth && j - i > 1 { break }
                let isLast = j == n
                let slack = max(0, maxWidth - width) / maxWidth
                var cost = isLast ? 0 : 100 * slack * slack
                if j - i == 1 && n > 1 { cost += 34 }
                if !isLast {
                    switch stops[j - 1] {
                    case 2: cost -= 30
                    case 1: cost -= 18
                    default:
                        if binders.contains(keys[j - 1]) { cost += 26 }
                        cost += leaders.contains(keys[j]) ? -8 : 6
                    }
                }
                if best[i] + cost < best[j] {
                    best[j] = best[i] + cost
                    from[j] = i
                }
                i -= 1
            }
        }
        var out: [Range<Int>] = []
        var j = n
        while j > 0 {
            out.append((base + from[j])..<(base + j))
            j = from[j]
        }
        return out.reversed()
    }

    private static func key(_ word: String) -> String {
        String(word.lowercased().replacingOccurrences(of: "’", with: "'").filter { $0.isLetter || $0.isNumber || $0 == "'" })
    }

    /// 2 after a sentence, 1 after a clause, 0 mid-phrase.
    private static func stop(_ word: String) -> Int {
        guard let last = word.trimmingCharacters(in: CharacterSet(charactersIn: "\"”’')]")).last else { return 0 }
        if ".!?".contains(last) { return 2 }
        if ",;:—–".contains(last) { return 1 }
        return 0
    }
}

/// Captions or the teleprompter. In the window it sits at the top of the preview; pinned, the
/// same view fills the panel that hangs from the top edge of the screen.
final class SpeechOverlayView: NSView {
    enum Style {
        case window
        case island
    }

    struct Run: Equatable {
        let text: String
        let alpha: CGFloat
        var cursor = false
        var isFinal = true
        var wordID = -1
    }

    struct TeleprompterState: Equatable {
        let words: [String]
        let paragraphStarts: Set<Int>
        let nextWord: Int
        let isComplete: Bool
        var isPaused = false

        var progress: CGFloat {
            guard !words.isEmpty else { return 0 }
            return min(1, max(0, CGFloat(nextWord) / CGFloat(words.count)))
        }
    }

    private enum DisplayMode {
        case none
        case captions
        case teleprompter
    }

    /// One centered row of the script.
    struct PromptLine: Equatable {
        let range: Range<Int>
        /// Word offsets from the line's left edge, already scaled.
        let xs: [CGFloat]
        let width: CGFloat
        /// Top of the row in scroll space.
        let y: CGFloat
        /// Below 1 only when a single word is wider than the column.
        let scale: CGFloat
    }

    let style: Style
    /// Lives in the scene's layer, below the buttons and this view.
    let scrim = CAGradientLayer()
    private(set) var lines: [[Run]] = []
    private(set) var status: String?
    private(set) var teleprompter: TeleprompterState?
    private(set) var isShowingListeningDot = false
    private(set) var promptLines: [PromptLine] = []

    var textSize: OverlayTextSize = .medium {
        didSet {
            guard oldValue != textSize else { return }
            widthCache.removeAll()
            mediumWidthCache.removeAll()
            cachedSize = 0
            rebuildPromptLayout(snap: true)
            layoutScrim()
            onBoundsChange()
            needsDisplay = true
        }
    }

    /// Height of a display notch above the island's first row.
    var topInset: CGFloat = 0 {
        didSet {
            guard oldValue != topInset else { return }
            needsDisplay = true
        }
    }

    /// Called when the view width changes so the controller can re-wrap captions cleanly.
    var onBoundsChange: () -> Void = {}

    private var displayMode: DisplayMode = .none
    private var widthCache: [String: CGFloat] = [:]
    private var mediumWidthCache: [String: CGFloat] = [:]
    private var cachedSize: CGFloat = 0
    private var lastLayoutWidth: CGFloat = 0

    // Teleprompter layout and critically damped spring state.
    private var wordLine: [Int] = []
    private var promptCachedWords: [String] = []
    private var promptCachedParagraphs: Set<Int> = []
    private var promptCachedFontSize: CGFloat = 0
    private var promptCachedColumn: CGFloat = 0
    private var hasPromptPosition = false
    private var currentScroll: CGFloat = 0
    private var targetScroll: CGFloat = 0
    private var scrollVelocity: CGFloat = 0
    private var markerLine = -1
    private var currentMarkerX: CGFloat = 0
    private var targetMarkerX: CGFloat = 0
    private var markerXVelocity: CGFloat = 0
    private var currentMarkerWidth: CGFloat = 0
    private var targetMarkerWidth: CGFloat = 0
    private var markerWidthVelocity: CGFloat = 0
    private var currentSpoken: CGFloat = 0
    private var targetSpoken: CGFloat = 0
    private var currentProgress: CGFloat = 0
    private var targetProgress: CGFloat = 0
    private var completionProgress: CGFloat = 0
    private var targetCompletion: CGFloat = 0
    private var currentDim: CGFloat = 0
    private var targetDim: CGFloat = 0

    // Fluid caption entrance tracking.
    private var wordBirths: [Int: CFTimeInterval] = [:]
    private var audioLevel: CGFloat = 0

    // On-demand 60fps animation timer (stops automatically when settled).
    private var animTimer: Timer?
    private var lastTick: CFTimeInterval = 0

    /// Room for three rows of script at the largest text size. Captions use the top of it.
    static let height: CGFloat = 190
    private static let captionScrimHeight: CGFloat = 152

    // Island metrics. The panel sizes itself from these.
    static let islandPadX: CGFloat = 24
    static let islandTopPad: CGFloat = 7
    static let islandBottomPad: CGFloat = 9
    /// Two full rows and the top of a third, which fades out.
    static let islandRows: CGFloat = 2.62
    /// Column width in ems: about 28 characters, a phrase the eye takes in without sweeping.
    static let columnEms: CGFloat = 15

    private static let goldAccent = NSColor(srgbRed: 1.0, green: 0.84, blue: 0.38, alpha: 1.0)

    init(style: Style) {
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        // 5-stop smooth optical scrim: strong legibility over bright scenes, zero harsh seam.
        scrim.colors = [
            NSColor.black.withAlphaComponent(0.78).cgColor,
            NSColor.black.withAlphaComponent(0.60).cgColor,
            NSColor.black.withAlphaComponent(0.34).cgColor,
            NSColor.black.withAlphaComponent(0.11).cgColor,
            NSColor.clear.cgColor
        ]
        scrim.locations = Self.captionScrimStops
        // Layer y runs up on macOS: start dark at the top edge.
        scrim.startPoint = CGPoint(x: 0.5, y: 1)
        scrim.endPoint = CGPoint(x: 0.5, y: 0)
        scrim.opacity = 0
        alphaValue = 0
    }
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        animTimer?.invalidate()
    }

    private static let captionScrimStops: [NSNumber] = [0, 0.28, 0.56, 0.82, 1.0]
    /// Three rows of script reach lower than two caption lines, so the scrim holds longer.
    private static let prompterScrimStops: [NSNumber] = [0, 0.45, 0.72, 0.90, 1.0]

    override var isFlipped: Bool { true }
    // Clicks and drags fall through to the window background or the island.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if abs(newSize.width - lastLayoutWidth) > 0.5 {
            lastLayoutWidth = newSize.width
            widthCache.removeAll()
            mediumWidthCache.removeAll()
            cachedSize = 0
            if displayMode == .teleprompter {
                rebuildPromptLayout(snap: true)
            }
            layoutScrim()
            onBoundsChange()
            needsDisplay = true
        }
    }

    /// Always clears macOS window traffic lights (which end around x = 72) across all widths.
    var sideInset: CGFloat {
        if style == .island { return Self.islandPadX }
        return max(88, min(124, (bounds.width * 0.13).rounded()))
    }

    static func islandFontSize(_ size: OverlayTextSize) -> CGFloat {
        switch size {
        case .small: return 17
        case .medium: return 20
        case .large: return 24
        }
    }

    static func rowHeight(fontSize: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        return ceil(font.ascender - font.descender) + (fontSize * 0.24).rounded()
    }

    /// Size of the island with its controls tucked away.
    static func islandSize(textSize: OverlayTextSize, topInset: CGFloat) -> NSSize {
        let size = islandFontSize(textSize)
        let rows = ceil(rowHeight(fontSize: size) * islandRows)
        return NSSize(width: (size * columnEms).rounded() + 2 * islandPadX, height: topInset + islandTopPad + rows + islandBottomPad)
    }

    var fontSize: CGFloat {
        if style == .island { return Self.islandFontSize(textSize) }
        let base = min(26, max(16, (bounds.width / 34).rounded()))
        let scaled = (base * textSize.scale).rounded()
        let maxCompact: CGFloat = bounds.width < 500 ? 22 : 34
        return min(maxCompact, max(14, scaled))
    }

    var font: NSFont { .systemFont(ofSize: fontSize, weight: .semibold) }
    var mediumFont: NSFont { .systemFont(ofSize: fontSize, weight: .medium) }
    var textWidth: CGFloat { max(160, min(800, bounds.width - 2 * sideInset)) }
    var spaceWidth: CGFloat { width(of: " ") }

    // Teleprompter geometry, in this view's flipped coordinates.
    var rowHeight: CGFloat { Self.rowHeight(fontSize: fontSize) }
    var columnWidth: CGFloat {
        max(120, min((fontSize * Self.columnEms).rounded(), bounds.width - 2 * sideInset))
    }
    var promptTop: CGFloat { style == .island ? topInset + Self.islandTopPad : 15 }
    var promptRows: CGFloat {
        if style == .island { return Self.islandRows }
        return max(2, min(3.3, (bounds.height - promptTop - 12) / rowHeight))
    }
    /// The scrim covers two caption lines, or the whole script block and a soft tail below it.
    var scrimHeight: CGFloat {
        guard displayMode == .teleprompter, !promptLines.isEmpty else { return Self.captionScrimHeight }
        return max(Self.captionScrimHeight, min(bounds.height + 30, (columnRect.maxY + 46).rounded()))
    }

    /// Keeps the scrim under this view's top edge. The scene calls it after moving the view.
    func layoutScrim() {
        guard style == .window else { return }
        let height = scrimHeight
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scrim.frame = NSRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height)
        CATransaction.commit()
    }
    /// The block the script is drawn in. Nothing is drawn outside its width.
    var columnRect: NSRect {
        let width = columnWidth
        return NSRect(x: ((bounds.width - width) * 0.5).rounded(), y: promptTop, width: width, height: promptRows * rowHeight)
    }
    /// Index into `promptLines` of the row being spoken.
    var currentLine: Int {
        guard let state = teleprompter, !wordLine.isEmpty else { return 0 }
        return wordLine[min(max(0, state.nextWord), wordLine.count - 1)]
    }

    func width(of word: String) -> CGFloat {
        width(of: word, isFinal: true)
    }

    private func width(of word: String, isFinal: Bool) -> CGFloat {
        if cachedSize != fontSize {
            widthCache.removeAll()
            mediumWidthCache.removeAll()
            cachedSize = fontSize
        }
        if isFinal {
            if let w = widthCache[word] { return w }
            let w = ceil((word as NSString).size(withAttributes: [.font: font, .kern: -0.01 * fontSize]).width)
            if widthCache.count > 4000 { widthCache.removeAll() }
            widthCache[word] = w
            return w
        } else {
            if let w = mediumWidthCache[word] { return w }
            let w = ceil((word as NSString).size(withAttributes: [.font: mediumFont, .kern: -0.01 * fontSize]).width)
            if mediumWidthCache.count > 4000 { mediumWidthCache.removeAll() }
            mediumWidthCache[word] = w
            return w
        }
    }

    func wrap(_ words: [String], breaks: Set<Int> = []) -> [Range<Int>] {
        LineWrap.lines(widths: words.map(width(of:)), space: spaceWidth, maxWidth: textWidth, breaks: breaks)
    }

    // MARK: - Public display API

    func showCaptions(_ lines: [[Run]], status: String?, listeningDot: Bool, transition: Bool) {
        let hasText = !lines.isEmpty || status != nil
        let showDot = !hasText && listeningDot
        let visible = hasText || showDot
        let sameContent = displayMode == .captions && lines == self.lines && status == self.status && showDot == isShowingListeningDot
        if sameContent && (alphaValue > 0) == visible { return }

        if displayMode != .captions { setScrimStops(Self.captionScrimStops) }
        displayMode = visible ? .captions : .none
        teleprompter = nil
        hasPromptPosition = false
        layoutScrim()
        isShowingListeningDot = showDot

        let now = CACurrentMediaTime()
        if !lines.isEmpty {
            var activeIDs = Set<Int>()
            for line in lines {
                for run in line where run.wordID >= 0 {
                    activeIDs.insert(run.wordID)
                    if wordBirths[run.wordID] == nil {
                        wordBirths[run.wordID] = now
                    }
                }
            }
            if wordBirths.count > 120 {
                wordBirths = wordBirths.filter { activeIDs.contains($0.key) }
            }
        } else {
            wordBirths.removeAll()
        }

        if transition && visible && hasText && alphaValue > 0 {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.16
            layer?.add(fade, forKey: "lines")
        }

        if visible {
            self.lines = lines
            self.status = status
            needsDisplay = true
        }

        let targetScrim: Float = hasText ? 1.0 : (showDot ? 0.34 : 0.0)
        animateVisibility(visible: visible, scrimOpacity: targetScrim, fadeOutDuration: 0.62)
        updateAnimationLoop()
    }

    func showTeleprompter(_ state: TeleprompterState, status: String?) {
        let hasScript = !state.words.isEmpty
        let visible = hasScript || status != nil
        let wasHidden = alphaValue == 0 || displayMode != .teleprompter
        let scriptChanged = state.words != promptCachedWords || state.paragraphStarts != promptCachedParagraphs

        if displayMode != .teleprompter { setScrimStops(Self.prompterScrimStops) }
        displayMode = visible ? .teleprompter : .none
        isShowingListeningDot = false
        teleprompter = state
        self.status = status

        if hasScript {
            rebuildPromptLayout(snap: wasHidden || scriptChanged || !hasPromptPosition)
        } else {
            promptLines = []
            wordLine = []
            promptCachedWords = []
            lines = []
            hasPromptPosition = false
        }
        layoutScrim()

        needsDisplay = true
        animateVisibility(visible: visible, scrimOpacity: visible ? 1.0 : 0.0, fadeOutDuration: 0.35)
        updateAnimationLoop()
    }

    func hide() {
        stopAnimationLoop()
        displayMode = .none
        lines = []
        status = nil
        teleprompter = nil
        isShowingListeningDot = false
        hasPromptPosition = false
        wordBirths.removeAll()
        alphaValue = 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scrim.opacity = 0
        CATransaction.commit()
    }

    private func setScrimStops(_ stops: [NSNumber]) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scrim.locations = stops
        CATransaction.commit()
    }

    private func animateVisibility(visible: Bool, scrimOpacity: Float, fadeOutDuration: TimeInterval) {
        let duration = visible ? 0.14 : fadeOutDuration
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = visible ? 1 : 0
        } completionHandler: { [weak self] in
            guard let self, !visible, self.alphaValue == 0 else { return }
            self.lines = []
            self.status = nil
            self.teleprompter = nil
            self.isShowingListeningDot = false
            self.stopAnimationLoop()
        }
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        scrim.opacity = scrimOpacity
        CATransaction.commit()
    }

    // MARK: - Teleprompter layout & spring physics

    private func rebuildPromptLayout(snap: Bool) {
        guard let state = teleprompter, !state.words.isEmpty else { return }
        let size = fontSize
        let column = columnWidth
        if state.words != promptCachedWords || state.paragraphStarts != promptCachedParagraphs
            || abs(size - promptCachedFontSize) > 0.1 || abs(column - promptCachedColumn) > 0.5 {
            promptCachedWords = state.words
            promptCachedParagraphs = state.paragraphStarts
            promptCachedFontSize = size
            promptCachedColumn = column

            let widths = state.words.map { width(of: $0) }
            let space = spaceWidth
            let rowH = rowHeight
            let ranges = PhraseWrap.lines(words: state.words, widths: widths, space: space, maxWidth: column, paragraphStarts: state.paragraphStarts)
            var built: [PromptLine] = []
            built.reserveCapacity(ranges.count)
            var owner = [Int](repeating: 0, count: state.words.count)
            var y: CGFloat = 0
            for (index, range) in ranges.enumerated() {
                // A paragraph break is a breath: a little air before the next row.
                if index > 0 && state.paragraphStarts.contains(range.lowerBound) { y += (rowH * 0.42).rounded() }
                var natural: CGFloat = 0
                for i in range { natural += widths[i] + (i > range.lowerBound ? space : 0) }
                let scale = natural > column ? column / natural : 1
                var xs: [CGFloat] = []
                var x: CGFloat = 0
                for i in range {
                    xs.append(x)
                    x += (widths[i] + space) * scale
                    owner[i] = index
                }
                built.append(PromptLine(range: range, xs: xs, width: min(column, natural * scale), y: y, scale: scale))
                y += rowH
            }
            promptLines = built
            wordLine = owner
        }

        guard !promptLines.isEmpty else { return }
        let lastWord = state.words.count - 1
        let index = state.isComplete ? lastWord : min(max(0, state.nextWord), lastWord)
        let lineIndex = wordLine[index]
        let line = promptLines[lineIndex]
        targetScroll = line.y
        targetSpoken = CGFloat(state.isComplete ? state.words.count : index)
        targetCompletion = state.isComplete ? 1 : 0
        targetProgress = state.progress
        targetDim = state.isPaused ? 1 : 0
        targetMarkerX = ((column - line.width) * 0.5).rounded() + line.xs[index - line.range.lowerBound]
        targetMarkerWidth = width(of: state.words[index]) * line.scale

        if snap || !hasPromptPosition {
            currentScroll = targetScroll
            scrollVelocity = 0
            currentSpoken = targetSpoken
            currentProgress = targetProgress
            completionProgress = targetCompletion
            currentDim = targetDim
            hasPromptPosition = true
            markerLine = -1
        }
        // The marker glides along its own row and jumps between rows; the scroll carries the eye.
        if markerLine != lineIndex {
            markerLine = lineIndex
            currentMarkerX = targetMarkerX
            currentMarkerWidth = targetMarkerWidth
            markerXVelocity = 0
            markerWidthVelocity = 0
        }

        // The rows on screen, for checks and accessibility.
        lines = promptLines[lineIndex..<min(promptLines.count, lineIndex + 3)].map { row in
            row.range.map { i in
                let isCursor = !state.isComplete && i == state.nextWord
                return Run(text: state.words[i], alpha: i < state.nextWord ? 0.36 : (isCursor ? 1.0 : 0.9), cursor: isCursor)
            }
        }
    }

    private func needsAnimationTick(now: CFTimeInterval) -> Bool {
        guard !isHidden, alphaValue > 0.001 || displayMode != .none else { return false }
        if isShowingListeningDot { return true }
        if displayMode == .teleprompter && hasPromptPosition {
            if abs(currentScroll - targetScroll) > 0.25 || abs(scrollVelocity) > 0.5 { return true }
            if abs(currentMarkerX - targetMarkerX) > 0.25 || abs(markerXVelocity) > 0.5 { return true }
            if abs(currentMarkerWidth - targetMarkerWidth) > 0.25 || abs(markerWidthVelocity) > 0.5 { return true }
            if abs(currentSpoken - targetSpoken) > 0.01 { return true }
            if abs(currentProgress - targetProgress) > 0.001 { return true }
            if abs(completionProgress - targetCompletion) > 0.005 { return true }
            if abs(currentDim - targetDim) > 0.005 { return true }
        }
        if displayMode == .captions {
            for birth in wordBirths.values where (now - birth) < 0.18 {
                return true
            }
        }
        return false
    }

    private func updateAnimationLoop() {
        let now = CACurrentMediaTime()
        if needsAnimationTick(now: now) {
            if animTimer == nil {
                lastTick = now
                let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                    self?.tickAnimation()
                }
                RunLoop.main.add(timer, forMode: .common)
                animTimer = timer
            }
        } else {
            stopAnimationLoop()
        }
    }

    private func stopAnimationLoop() {
        animTimer?.invalidate()
        animTimer = nil
    }

    private func tickAnimation() {
        let now = CACurrentMediaTime()
        let dt = CGFloat(min(1.0 / 20.0, max(1.0 / 120.0, now - lastTick)))
        lastTick = now

        if displayMode == .teleprompter && hasPromptPosition {
            // Critically damped: the row glides up and settles with no overshoot.
            stepCriticallyDamped(value: &currentScroll, velocity: &scrollVelocity, target: targetScroll, omega: 13, dt: dt)
            stepCriticallyDamped(value: &currentMarkerX, velocity: &markerXVelocity, target: targetMarkerX, omega: 22, dt: dt)
            stepCriticallyDamped(value: &currentMarkerWidth, velocity: &markerWidthVelocity, target: targetMarkerWidth, omega: 22, dt: dt)
            ease(&currentSpoken, to: targetSpoken, rate: 14, snap: 0.01, dt: dt)
            ease(&currentProgress, to: targetProgress, rate: 12, snap: 0.001, dt: dt)
            ease(&completionProgress, to: targetCompletion, rate: 9, snap: 0.005, dt: dt)
            ease(&currentDim, to: targetDim, rate: 10, snap: 0.005, dt: dt)
        }

        needsDisplay = true
        if !needsAnimationTick(now: now) {
            stopAnimationLoop()
        }
    }

    private func ease(_ value: inout CGFloat, to target: CGFloat, rate: CGFloat, snap: CGFloat, dt: CGFloat) {
        value += (target - value) * min(1, dt * rate)
        if abs(value - target) < snap { value = target }
    }

    private func stepCriticallyDamped(value: inout CGFloat, velocity: inout CGFloat, target: CGFloat, omega: CGFloat, dt: CGFloat) {
        let diff = value - target
        let expFactor = exp(-omega * dt)
        let newDiff = (diff + (velocity + omega * diff) * dt) * expFactor
        velocity = (velocity - omega * (velocity + omega * diff) * dt) * expFactor
        value = target + newDiff
        if abs(value - target) < 0.2 && abs(velocity) < 0.5 {
            value = target
            velocity = 0
        }
    }

    // MARK: - Drawing

    private func makeShadow(alpha: CGFloat = 0.68, blur: CGFloat = 4.0) -> NSShadow {
        let s = NSShadow()
        s.shadowColor = NSColor.black.withAlphaComponent(alpha)
        s.shadowBlurRadius = blur
        s.shadowOffset = NSSize(width: 0, height: -1)
        return s
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        switch displayMode {
        case .none:
            return
        case .teleprompter:
            drawTeleprompter(ctx: ctx)
        case .captions:
            drawCaptions(ctx: ctx)
        }
    }

    /// Brightness of unspoken text by row: the row being read is brightest, the rows after it step down.
    private func rowAlpha(_ row: CGFloat) -> CGFloat {
        if row <= 0 { return 0.97 }
        if row <= 1 { return 0.97 - 0.21 * row }
        if row <= 2 { return 0.76 - 0.24 * (row - 1) }
        return max(0.24, 0.52 - 0.2 * (row - 2))
    }

    private func drawTeleprompter(ctx: CGContext) {
        let column = columnRect
        let rowH = rowHeight
        guard let state = teleprompter, !state.words.isEmpty, !promptLines.isEmpty else {
            if let status {
                drawStatus(status, y: style == .island ? (column.minY + (column.height - 18) * 0.5).rounded() : 18)
            }
            return
        }

        let rows = promptRows
        let finishing = state.isComplete || completionProgress > 0.02
        // A status or the finish cue takes over a row; the script stops above it.
        let footerRow: CGFloat? = finishing ? 1 : (status != nil ? min(2, rows - 0.62) : nil)
        let dim = 1 - 0.5 * currentDim
        let shadow = style == .window ? makeShadow(alpha: 0.7, blur: 4.5) : nil
        let active = state.isComplete ? -1 : state.nextWord

        // Rows scroll up through a clip that reaches the top edge and feathers out at the bottom.
        let clip = CGRect(x: 0, y: 0, width: bounds.width, height: column.maxY)
        ctx.saveGState()
        ctx.clip(to: clip)
        ctx.beginTransparencyLayer(in: clip, auxiliaryInfo: nil)

        for (lineIndex, line) in promptLines.enumerated() {
            let row = (line.y - currentScroll) / rowH
            if row < -1.2 { continue }
            if row > rows + 0.3 { break }
            if let footerRow, row > footerRow - 0.55 { break }

            // A word wider than the column shrinks to fit. Scaling the context keeps its spacing exact.
            let lineFont = font
            let textH = ceil(lineFont.ascender - lineFont.descender) * line.scale
            let textY = column.minY + line.y - currentScroll + floor((rowH - textH) * 0.5)
            let left = column.minX + ((column.width - line.width) * 0.5).rounded()
            let ahead = rowAlpha(row)
            // A finished row fades as it leaves through the top.
            let leaving = row < 0 ? max(0, 1 + row * 1.6) : 1

            ctx.saveGState()
            ctx.translateBy(x: left, y: textY)
            ctx.scaleBy(x: line.scale, y: line.scale)
            for (offset, i) in line.range.enumerated() {
                let spoken = min(1, max(0, currentSpoken - CGFloat(i)))
                var alpha = i == active ? 1 : ahead + (0.36 - ahead) * spoken
                alpha *= leaving * dim
                if alpha < 0.01 { continue }
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: lineFont,
                    .foregroundColor: NSColor.white.withAlphaComponent(alpha),
                    .kern: -0.01 * fontSize
                ]
                if let shadow { attrs[.shadow] = shadow }
                (state.words[i] as NSString).draw(at: NSPoint(x: line.xs[offset] / line.scale, y: 0), withAttributes: attrs)
            }
            ctx.restoreGState()

            // A thin gold rule under the word to say: where to land when the eyes come back from the lens.
            if lineIndex == markerLine && active >= 0 && currentMarkerWidth > 2 {
                let rule = NSRect(x: column.minX + currentMarkerX, y: textY + textH - 1, width: currentMarkerWidth, height: 2)
                let color = currentDim > 0.5 ? NSColor.white.withAlphaComponent(0.4) : Self.goldAccent.withAlphaComponent(0.95)
                color.withAlphaComponent(color.alphaComponent * leaving * (1 - completionProgress)).setFill()
                NSBezierPath(roundedRect: rule, xRadius: 1, yRadius: 1).fill()
            }
        }

        ctx.setBlendMode(.destinationIn)
        let feather = rowH * (style == .island ? 0.62 : 0.5)
        let maskColors = [NSColor.white.cgColor, NSColor.clear.cgColor] as CFArray
        if let mask = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: maskColors, locations: [0, 1]) {
            ctx.drawLinearGradient(mask, start: CGPoint(x: 0, y: column.maxY - feather), end: CGPoint(x: 0, y: column.maxY),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        ctx.setBlendMode(.normal)
        ctx.endTransparencyLayer()
        ctx.restoreGState()

        if let footerRow {
            let y = (column.minY + footerRow * rowH + max(0, (min(rowH, column.maxY - column.minY - footerRow * rowH) - 17) * 0.5)).rounded()
            if finishing {
                drawCompletionCue(y: y, alpha: max(completionProgress, state.isComplete ? 1 : 0))
            } else if let status {
                drawStatus(status, y: y)
            }
        }

        // How much script is left. On the island it runs along the floor; over video it stays short so it never reads as a rule.
        let trackWidth = style == .island ? column.width : min(column.width, 112)
        let track = NSRect(x: (column.midX - trackWidth * 0.5).rounded(), y: column.maxY + (style == .island ? 3 : 5), width: trackWidth, height: 2)
        // Over video the bar bows out once "Done" says the same thing.
        let barAlpha = style == .island ? 1 : 1 - completionProgress
        NSColor.white.withAlphaComponent(0.13 * barAlpha).setFill()
        NSBezierPath(roundedRect: track, xRadius: 1, yRadius: 1).fill()
        let filled = (track.width * min(1, max(0, currentProgress))).rounded()
        if filled >= 2 {
            Self.goldAccent.withAlphaComponent(0.9 * dim * barAlpha).setFill()
            NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: filled, height: 2), xRadius: 1, yRadius: 1).fill()
        }
    }

    private func drawCompletionCue(y: CGFloat, alpha: CGFloat) {
        let shadow = style == .window ? makeShadow(alpha: 0.68, blur: 3.5) : nil
        var primaryAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13.5, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.94 * alpha)
        ]
        var secondaryAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.72 * alpha)
        ]
        if let shadow {
            primaryAttrs[.shadow] = shadow
            secondaryAttrs[.shadow] = shadow
        }
        let doneStr = "Done"
        // R only reaches the app while its window has focus, so the island leaves the hint out.
        let hintStr = style == .window ? " · R to restart" : ""
        let doneSize = (doneStr as NSString).size(withAttributes: primaryAttrs)
        let hintSize = (hintStr as NSString).size(withAttributes: secondaryAttrs)
        let dotDiameter: CGFloat = 6
        let dotGap: CGFloat = 7
        let totalW = dotDiameter + dotGap + doneSize.width + hintSize.width
        let startX = ((bounds.width - totalW) * 0.5).rounded()

        let dotRect = NSRect(x: startX, y: y + (doneSize.height - dotDiameter) * 0.5 + 0.5, width: dotDiameter, height: dotDiameter)
        Self.goldAccent.withAlphaComponent(0.95 * alpha).setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        (doneStr as NSString).draw(at: NSPoint(x: startX + dotDiameter + dotGap, y: y), withAttributes: primaryAttrs)
        (hintStr as NSString).draw(at: NSPoint(x: startX + dotDiameter + dotGap + doneSize.width, y: y + 0.5), withAttributes: secondaryAttrs)
    }

    private func drawCaptions(ctx: CGContext) {
        if isShowingListeningDot && lines.isEmpty && status == nil {
            drawListeningDot()
            return
        }

        let finalFont = font
        let volatileFont = mediumFont
        let finalShadow = makeShadow(alpha: 0.72, blur: 4.5)
        let volatileShadow = makeShadow(alpha: 0.62, blur: 3.5)
        let lineHeight = ceil(finalFont.ascender - finalFont.descender + 4)
        let space = spaceWidth
        let now = CACurrentMediaTime()
        var y: CGFloat = 15

        for line in lines {
            let total = line.reduce(0) { $0 + width(of: $1.text, isFinal: $1.isFinal) } + space * CGFloat(max(0, line.count - 1))
            var x = max(sideInset, ((bounds.width - total) * 0.5).rounded())
            for run in line {
                let w = width(of: run.text, isFinal: run.isFinal)
                var entranceAlpha: CGFloat = 1.0
                var riseY: CGFloat = 0
                if run.wordID >= 0, let birth = wordBirths[run.wordID] {
                    let t = CGFloat(min(1, max(0, (now - birth) / 0.16)))
                    let eased = 1 - pow(1 - t, 3)
                    entranceAlpha = 0.25 + 0.75 * eased
                    riseY = (1 - eased) * 3.5
                }
                (run.text as NSString).draw(at: NSPoint(x: x, y: y + riseY), withAttributes: [
                    .font: run.isFinal ? finalFont : volatileFont,
                    .foregroundColor: NSColor.white.withAlphaComponent(run.alpha * entranceAlpha),
                    .shadow: run.isFinal ? finalShadow : volatileShadow,
                    .kern: -0.01 * fontSize
                ])
                x += w + space
            }
            y += lineHeight + 3
        }

        if let status {
            drawStatus(status, y: y + (lines.isEmpty ? 3 : 2))
        }
    }

    func setAudioLevel(_ level: Float) {
        let clamped = CGFloat(min(1, max(0, level)))
        // Smooth follow so the listening halo feels organic without jitter.
        audioLevel = audioLevel * 0.55 + clamped * 0.45
        if isShowingListeningDot && lines.isEmpty && status == nil {
            needsDisplay = true
        }
    }

    private func drawListeningDot() {
        let breath = CGFloat(0.5 + 0.5 * sin(CACurrentMediaTime() * 2.6))
        let energy = min(1, max(0, audioLevel))
        let cx = bounds.midX
        let cy: CGFloat = 22
        let haloR: CGFloat = 6.5 + 2.0 * breath + 5.5 * energy
        NSColor.white.withAlphaComponent(min(0.42, 0.14 * breath + 0.24 * energy)).setFill()
        NSBezierPath(ovalIn: NSRect(x: cx - haloR, y: cy - haloR, width: haloR * 2, height: haloR * 2)).fill()

        let dotR: CGFloat = 3.0 + 1.0 * energy
        NSColor.white.withAlphaComponent(min(0.95, 0.36 + 0.44 * breath + 0.35 * energy)).setFill()
        NSBezierPath(ovalIn: NSRect(x: cx - dotR, y: cy - dotR, width: dotR * 2, height: dotR * 2)).fill()
    }

    private func drawStatus(_ text: String, y: CGFloat) {
        var attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.78)
        ]
        if style == .window { attrs[.shadow] = makeShadow(alpha: 0.65, blur: 3.5) }
        let size = (text as NSString).size(withAttributes: attrs)
        let w = min(size.width, style == .island ? columnWidth : textWidth)
        (text as NSString).draw(
            with: NSRect(x: ((bounds.width - w) * 0.5).rounded(), y: y, width: w, height: 20),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: attrs
        )
    }
}

/// Owns the speech engine while an overlay is on and turns its events into overlay lines.
final class SpeechOverlayController {
    let view = SpeechOverlayView(style: .window)
    /// The same teleprompter for the panel pinned to the top of the screen.
    let islandView = SpeechOverlayView(style: .island)
    private let recorder: Recorder
    private let settings: AppSettings
    private var engine: SpeechEngine?
    private var state: SpeechState?
    private var banner: String?
    private(set) var mode: OverlayMode
    private(set) var aligner: ScriptAligner
    private(set) var captions = CaptionBuffer()
    private(set) var isPinned: Bool
    /// Paused: the script holds its place while you talk off-script.
    private(set) var isPaused = false
    private var fade: DispatchWorkItem?
    private var shownLine = -1
    private var droppedCaptionWords = 0
    private var lastContextWord = Int.min

    /// Seconds of silence before captions fade away.
    static let captionHold: TimeInterval = 3.5

    /// Off in automated checks, which drive events directly.
    var engineEnabled = true
    /// Every engine event, for checks that need the whole transcript after captions roll up.
    var onEvent: (SpeechEvent) -> Void = { _ in }
    /// Pause changed. The app updates the island's button.
    var onPauseChange: () -> Void = {}
    var micAvailable = true {
        didSet { if oldValue != micAvailable { render() } }
    }

    /// The teleprompter is up in the island, not in the window.
    var showsIsland: Bool { mode == .teleprompter && isPinned }

    init(recorder: Recorder, settings: AppSettings) {
        self.recorder = recorder
        self.settings = settings
        mode = settings.overlayMode
        isPinned = settings.teleprompterPinned
        aligner = ScriptAligner(script: settings.script)
        view.textSize = settings.overlayTextSize
        islandView.textSize = settings.overlayTextSize
        view.isHidden = mode == .off
        view.onBoundsChange = { [weak self] in self?.render() }
    }

    func setTextSize(_ size: OverlayTextSize) {
        guard settings.overlayTextSize != size || view.textSize != size || islandView.textSize != size else { return }
        settings.overlayTextSize = size
        view.textSize = size
        islandView.textSize = size
        render()
    }

    func setMode(_ newMode: OverlayMode) {
        guard newMode != mode else { return }
        mode = newMode
        settings.overlayMode = newMode
        captions.clear()
        droppedCaptionWords = 0
        shownLine = -1
        isPaused = false
        view.hide()
        islandView.hide()
        apply()
        refreshContextualStrings(force: true)
    }

    func setPinned(_ pinned: Bool) {
        guard pinned != isPinned else { return }
        isPinned = pinned
        settings.teleprompterPinned = pinned
        render()
    }

    func setPaused(_ paused: Bool) {
        guard mode == .teleprompter, paused != isPaused else { return }
        isPaused = paused
        render()
        onPauseChange()
    }

    /// Starts or stops the engine to match the mode. Off means no engine and no audio tap.
    func apply() {
        guard mode != .off else {
            stopEngine()
            view.hide()
            islandView.hide()
            view.isHidden = true
            return
        }
        view.isHidden = false
        if engine == nil && engineEnabled { startEngine() }
        render()
    }

    func restartEngine() {
        stopEngine()
        apply()
    }

    func stop() { stopEngine() }

    private func startEngine() {
        let pref: SpeechEnginePreference = settings.speechEngine == .parakeet ? .parakeet : .lowLatency
        let e = SpeechEngine(locale: SpeechEngine.resolveLocale(settings.speechLocale), preference: pref)
        e.onEvent = { [weak self] in self?.handle($0) }
        e.onState = { [weak self] in
            self?.state = $0
            self?.render()
        }
        e.onBanner = { [weak self] text in
            self?.banner = text
            self?.render()
        }
        e.onAudioLevel = { [weak self] level in
            self?.view.setAudioLevel(level)
        }
        engine = e
        refreshContextualStrings(force: true)
        let recorder = recorder
        let tap: (CMSampleBuffer) -> Void = { [weak e] in e?.enqueue($0) }
        recorder.queue.async { recorder.audioTap = tap }
        e.start()
    }

    private func refreshContextualStrings(force: Bool = false) {
        guard let engine else { return }
        if mode == .teleprompter {
            let cur = aligner.nextWord
            guard force || abs(cur - lastContextWord) >= 12 else { return }
            lastContextWord = cur
            engine.updateContextualStrings(aligner.upcomingContextStrings())
        } else if force || lastContextWord != Int.min {
            lastContextWord = Int.min
            engine.updateContextualStrings([])
        }
    }

    private func stopEngine() {
        fade?.cancel()
        lastContextWord = Int.min
        banner = nil
        view.setAudioLevel(0)
        guard let e = engine else { return }
        engine = nil
        state = nil
        let recorder = recorder
        recorder.queue.async { recorder.audioTap = nil }
        e.stop()
    }

    var isListening: Bool {
        if case .listening? = state { return true }
        return false
    }

    func handle(_ event: SpeechEvent) {
        onEvent(event)
        switch mode {
        case .off: return
        case .captions:
            captions.apply(event)
            fade?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.captions.clear()
                self?.droppedCaptionWords = 0
                self?.render()
            }
            fade = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.captionHold, execute: work)
        case .teleprompter:
            guard !isPaused else { return }
            aligner.apply(event)
            refreshContextualStrings()
        }
        render()
    }

    // MARK: Teleprompter

    var script: String { settings.script }

    func setScript(_ text: String) {
        settings.script = text
        aligner = ScriptAligner(script: settings.script)
        shownLine = -1
        refreshContextualStrings(force: true)
        render()
    }

    /// Back to the first word, listening again.
    func resetScript() {
        aligner.reset()
        refreshContextualStrings(force: true)
        if isPaused {
            setPaused(false)
        } else {
            render()
        }
    }

    func step(_ delta: Int) {
        aligner.step(delta)
        refreshContextualStrings(force: true)
        render()
    }

    // MARK: Rendering

    private func statusText(island: Bool = false) -> String? {
        if !micAvailable { return "Microphone is off" }
        switch state {
        case .downloading(_, let detail)?: return detail
        case .unavailable(let reason)?: return reason
        case .starting? where mode == .captions && captions.isEmpty:
            return banner ?? "Starting speech…"
        default: break
        }
        if mode == .teleprompter {
            if aligner.isEmpty { return island ? "Add a script" : "Add a script to start  ·  ⌘E" }
            if isPaused && !aligner.isComplete { return island ? "Paused" : "Paused  ·  P to resume" }
        }
        if let banner, !banner.isEmpty { return banner }
        return nil
    }

    func render() {
        switch mode {
        case .off: return
        case .captions: renderCaptions()
        case .teleprompter: renderTeleprompter()
        }
    }

    private func renderCaptions() {
        var lines = view.wrap(captions.words.map(\.text))
        // Roll up: finalized lines above the last two never show again.
        var rolled = false
        if lines.count > 2 {
            let drop = min(lines[lines.count - 2].lowerBound, captions.finals.count)
            if drop > 0 {
                captions.dropFirst(drop)
                droppedCaptionWords += drop
                lines = view.wrap(captions.words.map(\.text))
                rolled = true
            }
        }
        let words = captions.words
        let runs = lines.suffix(2).map { range in
            range.map { idx in
                SpeechOverlayView.Run(
                    text: words[idx].text,
                    alpha: words[idx].isFinal ? 1.0 : 0.76,
                    cursor: false,
                    isFinal: words[idx].isFinal,
                    wordID: droppedCaptionWords + idx
                )
            }
        }
        let first = lines.suffix(2).first?.lowerBound ?? 0
        view.showCaptions(
            runs,
            status: statusText(),
            listeningDot: isListening && micAvailable,
            transition: rolled || (first != shownLine && shownLine >= 0)
        )
        shownLine = first
    }

    private func renderTeleprompter() {
        let state = SpeechOverlayView.TeleprompterState(
            words: aligner.words,
            paragraphStarts: aligner.paragraphStarts,
            nextWord: aligner.nextWord,
            isComplete: aligner.isComplete,
            isPaused: isPaused
        )
        // Pinned, the script lives in the island and the window keeps a clean preview.
        let island = showsIsland
        let shown = island ? islandView : view
        let other = island ? view : islandView
        if other.teleprompter != nil || other.status != nil { other.hide() }
        shown.showTeleprompter(state, status: statusText(island: island))
    }
}

/// Text view that supports ⌘↩ to finish editing while keeping Space and Return strictly for typing.
private final class ScriptTextView: NSTextView {
    var onCommandReturn: () -> Void = {}

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command), event.keyCode == 36 {
            onCommandReturn()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Plain-text script editor shown in a popover. Edits save as you type.
final class ScriptEditorViewController: NSViewController, NSTextViewDelegate {
    let textView: NSTextView = ScriptTextView()
    private let statsLabel = NSTextField(labelWithString: "")
    private let placeholderLabel = NSTextField(labelWithString: "Paste or type your script here…")
    private let clearButton = NSButton()
    private let restartButton = NSButton()
    private let initial: String
    private let onChange: (String) -> Void
    private let onRestart: () -> Void
    private let onPasteAndStart: (String) -> Void
    var onDone: () -> Void = {}

    init(
        text: String,
        onChange: @escaping (String) -> Void,
        onRestart: @escaping () -> Void,
        onPasteAndStart: @escaping (String) -> Void
    ) {
        initial = text
        self.onChange = onChange
        self.onRestart = onRestart
        self.onPasteAndStart = onPasteAndStart
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 292))

        let titleLabel = NSTextField(labelWithString: "Script")
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        statsLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        statsLabel.textColor = .secondaryLabelColor
        statsLabel.alignment = .right
        statsLabel.translatesAutoresizingMaskIntoConstraints = false

        let topRule = makeRule()
        let bottomRule = makeRule()

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4

        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.font = .systemFont(ofSize: 14, weight: .regular)
        textView.textColor = .labelColor
        textView.defaultParagraphStyle = paragraph
        textView.typingAttributes = [
            .font: NSFont.systemFont(ofSize: 14, weight: .regular),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph
        ]
        textView.textContainerInset = NSSize(width: 8, height: 10)
        textView.drawsBackground = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.string = initial
        textView.delegate = self
        textView.setAccessibilityLabel("Teleprompter script")
        if let stv = textView as? ScriptTextView {
            stv.onCommandReturn = { [weak self] in self?.onDone() }
        }
        scroll.documentView = textView

        placeholderLabel.font = .systemFont(ofSize: 14, weight: .regular)
        placeholderLabel.textColor = .tertiaryLabelColor
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false

        let pasteStart = NSButton(title: "Paste & Start", target: self, action: #selector(pasteAndStart))
        pasteStart.toolTip = "Replace script from clipboard, reset to word 1, and start teleprompter (⌥⌘V)"
        pasteStart.bezelColor = .controlAccentColor

        clearButton.title = "Clear"
        clearButton.target = self
        clearButton.action = #selector(clearScript)
        clearButton.toolTip = "Clear script"

        restartButton.title = "Restart"
        restartButton.target = self
        restartButton.action = #selector(restart)
        restartButton.toolTip = "Start from the first word (R)"

        let done = NSButton(title: "Done", target: self, action: #selector(done))
        done.keyEquivalent = "\u{1b}"
        done.toolTip = "Close editor (Esc or ⌘↩)"

        for b in [pasteStart, clearButton, restartButton, done] {
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(b)
        }
        for sub in [titleLabel, statsLabel, topRule, scroll, placeholderLabel, bottomRule] {
            root.addSubview(sub)
        }

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 11),
            titleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),

            statsLabel.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            statsLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            statsLabel.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 12),

            topRule.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 9),
            topRule.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topRule.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topRule.heightAnchor.constraint(equalToConstant: 1),

            scroll.topAnchor.constraint(equalTo: topRule.bottomAnchor, constant: 2),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -6),
            scroll.bottomAnchor.constraint(equalTo: bottomRule.topAnchor, constant: -2),

            placeholderLabel.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 10),
            placeholderLabel.leadingAnchor.constraint(equalTo: scroll.leadingAnchor, constant: 13),

            bottomRule.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomRule.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomRule.bottomAnchor.constraint(equalTo: pasteStart.topAnchor, constant: -10),
            bottomRule.heightAnchor.constraint(equalToConstant: 1),

            pasteStart.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            pasteStart.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),

            clearButton.leadingAnchor.constraint(equalTo: pasteStart.trailingAnchor, constant: 6),
            clearButton.centerYAnchor.constraint(equalTo: pasteStart.centerYAnchor),

            restartButton.leadingAnchor.constraint(equalTo: clearButton.trailingAnchor, constant: 6),
            restartButton.centerYAnchor.constraint(equalTo: pasteStart.centerYAnchor),

            done.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            done.centerYAnchor.constraint(equalTo: pasteStart.centerYAnchor),

            root.widthAnchor.constraint(equalToConstant: 440),
            root.heightAnchor.constraint(equalToConstant: 292)
        ])
        view = root
        refreshStats()
    }

    private func makeRule() -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(textView)
    }

    func setText(_ text: String) {
        textView.string = text
        refreshStats()
    }

    func textDidChange(_ notification: Notification) {
        refreshStats()
        onChange(textView.string)
    }

    private func refreshStats() {
        let words = SpeechText.displayWords(textView.string)
        let count = words.count
        placeholderLabel.isHidden = !textView.string.isEmpty
        clearButton.isEnabled = !textView.string.isEmpty
        restartButton.isEnabled = count > 0
        if count == 0 {
            statsLabel.stringValue = "Empty"
            return
        }
        // ~140 wpm natural on-camera speaking cadence.
        let seconds = max(1, Int((Double(count) / 140.0 * 60.0).rounded()))
        let duration: String
        if seconds < 60 {
            duration = "~\(seconds)s"
        } else {
            let mins = seconds / 60
            let rem = seconds % 60
            duration = rem == 0 ? "~\(mins)m" : "~\(mins)m \(rem)s"
        }
        statsLabel.stringValue = "\(count) \(count == 1 ? "word" : "words") · \(duration)"
    }

    @objc func pasteAndStart() {
        guard let text = NSPasteboard.general.string(forType: .string),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            NSSound.beep()
            return
        }
        textView.string = text
        refreshStats()
        onPasteAndStart(text)
    }

    @objc func clearScript() {
        textView.string = ""
        refreshStats()
        onChange("")
        view.window?.makeFirstResponder(textView)
    }

    @objc private func restart() { onRestart() }

    @objc private func done() { onDone() }
}
