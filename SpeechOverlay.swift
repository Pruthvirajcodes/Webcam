import AppKit
import CoreMedia

/// Captions or the eye-line magnetic teleprompter, drawn at the top of the window right under the camera.
final class SpeechOverlayView: NSView {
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

    private struct TapeWord {
        let x: CGFloat
        let width: CGFloat
        let center: CGFloat
        let paragraphBreak: Bool
    }

    /// Lives in the scene's layer, below the buttons and this view.
    let scrim = CAGradientLayer()
    private(set) var lines: [[Run]] = []
    private(set) var status: String?
    private(set) var teleprompter: TeleprompterState?
    private(set) var isShowingListeningDot = false

    var textSize: OverlayTextSize = .medium {
        didSet {
            guard oldValue != textSize else { return }
            widthCache.removeAll()
            mediumWidthCache.removeAll()
            cachedSize = 0
            rebuildTapeLayout(snap: true)
            onBoundsChange()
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

    // Magnetic tape layout and critically-damped spring state.
    private var tapeWords: [TapeWord] = []
    private var tapeCachedWords: [String] = []
    private var tapeCachedParagraphs: Set<Int> = []
    private var tapeCachedFontSize: CGFloat = 0
    private var hasTapePosition = false
    private var currentTapeOffset: CGFloat = 0
    private var targetTapeOffset: CGFloat = 0
    private var tapeVelocity: CGFloat = 0
    private var currentCapsuleWidth: CGFloat = 0
    private var targetCapsuleWidth: CGFloat = 0
    private var capsuleVelocity: CGFloat = 0
    private var currentProgress: CGFloat = 0
    private var targetProgress: CGFloat = 0
    private var completionProgress: CGFloat = 0
    private var targetCompletion: CGFloat = 0

    // Fluid caption entrance tracking.
    private var wordBirths: [Int: CFTimeInterval] = [:]
    private var audioLevel: CGFloat = 0

    // On-demand 60fps animation timer (stops automatically when settled).
    private var animTimer: Timer?
    private var lastTick: CFTimeInterval = 0

    static let height: CGFloat = 152

    private static let goldAccent = NSColor(srgbRed: 1.0, green: 0.84, blue: 0.38, alpha: 1.0)
    private static let goldWarmLight = NSColor(srgbRed: 1.0, green: 0.93, blue: 0.72, alpha: 1.0)

    override init(frame: NSRect) {
        super.init(frame: frame)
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
        scrim.locations = [0, 0.28, 0.56, 0.82, 1.0]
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

    override var isFlipped: Bool { true }
    // Clicks and drags fall through to the window background.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if abs(newSize.width - lastLayoutWidth) > 0.5 {
            lastLayoutWidth = newSize.width
            widthCache.removeAll()
            mediumWidthCache.removeAll()
            cachedSize = 0
            if displayMode == .teleprompter {
                rebuildTapeLayout(snap: true)
            }
            onBoundsChange()
            needsDisplay = true
        }
    }

    /// Always clears macOS window traffic lights (which end around x = 72) across all widths.
    var sideInset: CGFloat {
        max(88, min(124, (bounds.width * 0.13).rounded()))
    }

    var fontSize: CGFloat {
        let base = min(26, max(16, (bounds.width / 34).rounded()))
        let scaled = (base * textSize.scale).rounded()
        let maxCompact: CGFloat = bounds.width < 500 ? 22 : 34
        return min(maxCompact, max(14, scaled))
    }

    var font: NSFont { .systemFont(ofSize: fontSize, weight: .semibold) }
    var mediumFont: NSFont { .systemFont(ofSize: fontSize, weight: .medium) }
    var activeWordFont: NSFont { .systemFont(ofSize: fontSize + 0.5, weight: .bold) }
    var whisperFont: NSFont { .systemFont(ofSize: max(12, (fontSize * 0.60).rounded()), weight: .medium) }
    var textWidth: CGFloat { max(160, min(800, bounds.width - 2 * sideInset)) }
    var spaceWidth: CGFloat { width(of: " ") }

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

    private func width(of word: String, with customFont: NSFont) -> CGFloat {
        ceil((word as NSString).size(withAttributes: [.font: customFont, .kern: -0.01 * fontSize]).width)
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

        displayMode = visible ? .captions : .none
        teleprompter = nil
        hasTapePosition = false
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

    func showTeleprompter(_ state: TeleprompterState, visibleRuns: [[Run]], status: String?) {
        let hasScript = !state.words.isEmpty
        let visible = hasScript || status != nil
        let wasHidden = alphaValue == 0 || displayMode != .teleprompter
        let scriptChanged = state.words != tapeCachedWords || state.paragraphStarts != tapeCachedParagraphs

        displayMode = visible ? .teleprompter : .none
        isShowingListeningDot = false
        teleprompter = state
        lines = visibleRuns
        self.status = status

        if hasScript {
            let snap = wasHidden || scriptChanged || !hasTapePosition
            rebuildTapeLayout(snap: snap)
        } else {
            tapeWords = []
            tapeCachedWords = []
            hasTapePosition = false
        }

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
        hasTapePosition = false
        wordBirths.removeAll()
        alphaValue = 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scrim.opacity = 0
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

    // MARK: - Magnetic tape layout & spring physics

    private func rebuildTapeLayout(snap: Bool) {
        guard let state = teleprompter, !state.words.isEmpty else { return }
        let fSize = fontSize
        if state.words != tapeCachedWords || state.paragraphStarts != tapeCachedParagraphs || abs(fSize - tapeCachedFontSize) > 0.1 {
            tapeCachedWords = state.words
            tapeCachedParagraphs = state.paragraphStarts
            tapeCachedFontSize = fSize

            let gap = max(10, (spaceWidth * 1.75).rounded())
            let paraGap = max(22, (spaceWidth * 3.4).rounded())
            var built: [TapeWord] = []
            built.reserveCapacity(state.words.count)
            var cursorX: CGFloat = 0
            for (i, word) in state.words.enumerated() {
                let isPara = i > 0 && state.paragraphStarts.contains(i)
                if i > 0 {
                    cursorX += isPara ? paraGap : gap
                }
                let w = width(of: word, isFinal: false)
                built.append(TapeWord(x: cursorX, width: w, center: cursorX + w * 0.5, paragraphBreak: isPara))
                cursorX += w
            }
            tapeWords = built
        }

        guard !tapeWords.isEmpty else { return }
        if state.isComplete {
            let last = tapeWords[tapeWords.count - 1]
            targetTapeOffset = last.center + 54
            targetCapsuleWidth = 0
            targetCompletion = 1
        } else {
            let idx = min(max(0, state.nextWord), tapeWords.count - 1)
            let active = tapeWords[idx]
            targetTapeOffset = active.center
            let activeW = width(of: state.words[idx], with: activeWordFont)
            let maxCap = max(40, bounds.width - 2 * sideInset - 12)
            targetCapsuleWidth = min(maxCap, activeW + 14)
            targetCompletion = 0
        }
        targetProgress = state.progress

        if snap || !hasTapePosition {
            currentTapeOffset = targetTapeOffset
            tapeVelocity = 0
            currentCapsuleWidth = targetCapsuleWidth
            capsuleVelocity = 0
            currentProgress = targetProgress
            completionProgress = targetCompletion
            hasTapePosition = true
        }
    }

    private func needsAnimationTick(now: CFTimeInterval) -> Bool {
        guard !isHidden, alphaValue > 0.001 || displayMode != .none else { return false }
        if isShowingListeningDot { return true }
        if displayMode == .teleprompter && hasTapePosition {
            if abs(currentTapeOffset - targetTapeOffset) > 0.25 || abs(tapeVelocity) > 0.5 { return true }
            if abs(currentCapsuleWidth - targetCapsuleWidth) > 0.25 || abs(capsuleVelocity) > 0.5 { return true }
            if abs(currentProgress - targetProgress) > 0.001 { return true }
            if abs(completionProgress - targetCompletion) > 0.005 { return true }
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

        if displayMode == .teleprompter && hasTapePosition {
            // Critically damped spring: rapid magnetic lock, zero overshoot.
            let omega: CGFloat = 16.5
            stepCriticallyDamped(value: &currentTapeOffset, velocity: &tapeVelocity, target: targetTapeOffset, omega: omega, dt: dt)
            stepCriticallyDamped(value: &currentCapsuleWidth, velocity: &capsuleVelocity, target: targetCapsuleWidth, omega: 18.0, dt: dt)

            let progLerp = min(1, dt * 12)
            currentProgress += (targetProgress - currentProgress) * progLerp
            if abs(currentProgress - targetProgress) < 0.001 { currentProgress = targetProgress }

            let compLerp = min(1, dt * 9)
            completionProgress += (targetCompletion - completionProgress) * compLerp
            if abs(completionProgress - targetCompletion) < 0.005 { completionProgress = targetCompletion }
        }

        needsDisplay = true
        if !needsAnimationTick(now: now) {
            stopAnimationLoop()
        }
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

    private func drawTeleprompter(ctx: CGContext) {
        guard let state = teleprompter else {
            if let status { drawStatus(status, y: 18) }
            return
        }

        // 1. Ultra-thin 2pt progress hairline pinned along the top edge.
        if !state.words.isEmpty {
            let trackRect = CGRect(x: 0, y: 0, width: bounds.width, height: 2)
            NSColor.white.withAlphaComponent(0.11).setFill()
            NSBezierPath(rect: trackRect).fill()

            let fillW = max(0, min(bounds.width, bounds.width * currentProgress))
            if fillW > 0.5 {
                ctx.saveGState()
                let fillPath = CGPath(roundedRect: CGRect(x: 0, y: 0, width: fillW, height: 2), cornerWidth: 1, cornerHeight: 1, transform: nil)
                ctx.addPath(fillPath)
                ctx.clip()
                let colors = [
                    Self.goldAccent.withAlphaComponent(0.78).cgColor,
                    Self.goldWarmLight.withAlphaComponent(0.96).cgColor
                ] as CFArray
                if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                    ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: fillW, y: 0), options: [])
                }
                ctx.restoreGState()
            }
        }

        if state.words.isEmpty {
            if let status { drawStatus(status, y: 18) }
            return
        }

        let safeLeft = sideInset
        let safeRight = bounds.width - sideInset
        let stageWidth = max(120, safeRight - safeLeft)
        let midX = bounds.midX
        let f = activeWordFont
        let lineHeight = ceil(f.ascender - f.descender + 2)
        let tapeY: CGFloat = 17
        let capsuleAlpha = max(0, 1 - completionProgress)

        // 2. Luminous magnetic spotlight capsule anchored dead-center beneath the lens.
        if capsuleAlpha > 0.01 && currentCapsuleWidth > 6 {
            let capW = min(stageWidth - 8, currentCapsuleWidth)
            let capH = lineHeight + 6
            let capRect = NSRect(x: (midX - capW * 0.5).rounded(), y: tapeY - 2.5, width: capW.rounded(), height: capH)
            let capPath = NSBezierPath(roundedRect: capRect, xRadius: 6.5, yRadius: 6.5)

            // Soft dark contrast cushion so active word pops even over sunlit white or bright yellow.
            NSColor.black.withAlphaComponent(0.24 * capsuleAlpha).setFill()
            capPath.fill()

            // Subtle warm luminous wash (ethereal studio glow, never a loud pill).
            Self.goldWarmLight.withAlphaComponent(0.14 * capsuleAlpha).setFill()
            capPath.fill()

            // Whisper-thin translucent rim.
            Self.goldWarmLight.withAlphaComponent(0.16 * capsuleAlpha).setStroke()
            capPath.lineWidth = 0.5
            capPath.stroke()

            // Crisp warm-gold focal bar beneath the centered active word.
            let barW = max(14, capW - 12)
            let barRect = NSRect(x: (midX - barW * 0.5).rounded(), y: capRect.maxY - 2, width: barW.rounded(), height: 2.25)
            Self.goldAccent.withAlphaComponent(0.96 * capsuleAlpha).setFill()
            NSBezierPath(roundedRect: barRect, xRadius: 1.125, yRadius: 1.125).fill()
        }

        // 3. Feathered magnetic horizontal tape (clipped strictly inside [safeLeft, safeRight]).
        let featherW = min(64, stageWidth * 0.21)
        let layerRect = CGRect(x: safeLeft, y: tapeY - 8, width: stageWidth, height: lineHeight + 22)

        ctx.saveGState()
        ctx.clip(to: layerRect)
        ctx.beginTransparencyLayer(in: layerRect, auxiliaryInfo: nil)

        let regularShadow = makeShadow(alpha: 0.66, blur: 4.0)
        let activeShadow = makeShadow(alpha: 0.78, blur: 4.5)
        let baseFont = mediumFont
        let activeFont = activeWordFont
        let activeBaselineOffset = (baseFont.ascender - activeFont.ascender) * 0.5

        for (i, item) in tapeWords.enumerated() {
            let screenX = midX + item.x - currentTapeOffset
            let screenMaxX = screenX + item.width
            if screenMaxX < safeLeft - 24 { continue }
            if screenX > safeRight + 24 { break }

            // Subtle paragraph break cue in the breathing gap before a new paragraph.
            if item.paragraphBreak {
                let dotX = screenX - max(10, spaceWidth * 1.5)
                if dotX > safeLeft && dotX < safeRight {
                    let dotRect = NSRect(x: dotX - 1.5, y: tapeY + lineHeight * 0.44, width: 3, height: 3)
                    NSColor.white.withAlphaComponent(0.32).setFill()
                    NSBezierPath(ovalIn: dotRect).fill()
                }
            }

            let isActive = !state.isComplete && i == state.nextWord
            let wordAlpha: CGFloat
            let drawFont: NSFont
            let drawShadow: NSShadow
            let drawX: CGFloat
            let drawY: CGFloat

            if isActive {
                wordAlpha = 1.0
                drawFont = activeFont
                drawShadow = activeShadow
                let activeW = width(of: state.words[i], with: activeFont)
                // Keep active word optically centered on its slot.
                drawX = (midX + item.center - currentTapeOffset - activeW * 0.5)
                drawY = tapeY + activeBaselineOffset
            } else if i < state.nextWord {
                wordAlpha = state.isComplete ? 0.30 : 0.36
                drawFont = baseFont
                drawShadow = regularShadow
                drawX = screenX
                drawY = tapeY
            } else {
                let ahead = i - state.nextWord
                wordAlpha = ahead == 1 ? 0.88 : (ahead == 2 ? 0.80 : 0.70)
                drawFont = baseFont
                drawShadow = regularShadow
                drawX = screenX
                drawY = tapeY
            }

            (state.words[i] as NSString).draw(at: NSPoint(x: drawX, y: drawY), withAttributes: [
                .font: drawFont,
                .foregroundColor: NSColor.white.withAlphaComponent(wordAlpha),
                .shadow: drawShadow,
                .kern: -0.01 * fontSize
            ])
        }

        // Smooth horizontal edge feather so words dissolve cleanly into the video and never collide with traffic lights.
        ctx.setBlendMode(.destinationIn)
        let ratio = min(0.28, max(0.14, featherW / stageWidth))
        let maskLocations: [CGFloat] = [0, ratio, 1 - ratio, 1]
        let maskColors = [
            NSColor.clear.cgColor,
            NSColor.white.cgColor,
            NSColor.white.cgColor,
            NSColor.clear.cgColor
        ] as CFArray
        if let maskGrad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: maskColors, locations: maskLocations) {
            ctx.drawLinearGradient(maskGrad, start: CGPoint(x: safeLeft, y: 0), end: CGPoint(x: safeRight, y: 0), options: [])
        }
        ctx.setBlendMode(.normal)
        ctx.endTransparencyLayer()
        ctx.restoreGState()

        // 4. Below the magnetic tape: completion flourish OR quiet whisper-preview of the next phrase.
        let subY = tapeY + lineHeight + 13
        if let status, !state.isComplete {
            drawStatus(status, y: subY)
        } else if state.isComplete || completionProgress > 0.02 {
            drawCompletionCue(y: subY, alpha: max(completionProgress, state.isComplete ? 1 : 0))
        } else if let preview = whisperPreviewText(state: state, midX: midX, safeRight: safeRight, featherW: featherW, maxWidth: min(stageWidth * 0.88, 520)) {
            let shadow = makeShadow(alpha: 0.62, blur: 3.0)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: whisperFont,
                .foregroundColor: NSColor.white.withAlphaComponent(0.60),
                .shadow: shadow
            ]
            let size = (preview as NSString).size(withAttributes: attrs)
            let w = min(size.width, stageWidth)
            (preview as NSString).draw(
                with: NSRect(x: ((bounds.width - w) * 0.5).rounded(), y: subY, width: w, height: ceil(whisperFont.ascender - whisperFont.descender + 4)),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: attrs
            )
        }
    }

    /// Computes a short, non-redundant upcoming phrase preview starting just beyond the clearly visible tape edge.
    private func whisperPreviewText(state: TeleprompterState, midX: CGFloat, safeRight: CGFloat, featherW: CGFloat, maxWidth: CGFloat) -> String? {
        guard !state.isComplete, state.nextWord + 1 < tapeWords.count else { return nil }
        let clearRight = safeRight - featherW * 0.35
        var startIdx: Int?
        for i in (state.nextWord + 1)..<tapeWords.count {
            let wordCenter = midX + tapeWords[i].center - currentTapeOffset
            if wordCenter > clearRight {
                startIdx = i
                break
            }
        }
        guard let first = startIdx, first < state.words.count else { return nil }
        let attrs: [NSAttributedString.Key: Any] = [.font: whisperFont]
        let ellipsisW = ceil(("…" as NSString).size(withAttributes: attrs).width)
        var picked: [String] = []
        var usedW: CGFloat = 0
        let sp = ceil((" " as NSString).size(withAttributes: attrs).width)
        var i = first
        while i < state.words.count && picked.count < 10 {
            // Stop cleanly before a second paragraph jump inside the whisper line.
            if i > first && state.paragraphStarts.contains(i) { break }
            let word = state.words[i]
            let w = ceil((word as NSString).size(withAttributes: attrs).width)
            let nextW = usedW + (picked.isEmpty ? 0 : sp) + w
            let hasMore = i + 1 < state.words.count
            if !picked.isEmpty && nextW + (hasMore ? ellipsisW : 0) > maxWidth { break }
            picked.append(word)
            usedW = nextW
            i += 1
        }
        guard !picked.isEmpty else { return nil }
        let suffix = i < state.words.count ? " …" : ""
        return picked.joined(separator: " ") + suffix
    }

    private func drawCompletionCue(y: CGFloat, alpha: CGFloat) {
        let shadow = makeShadow(alpha: 0.68, blur: 3.5)
        let primaryAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13.5, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.94 * alpha),
            .shadow: shadow
        ]
        let secondaryAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.72 * alpha),
            .shadow: shadow
        ]
        let doneStr = "Done"
        let hintStr = " · R to restart"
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
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.78),
            .shadow: makeShadow(alpha: 0.65, blur: 3.5)
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let w = min(size.width, textWidth)
        (text as NSString).draw(
            with: NSRect(x: ((bounds.width - w) * 0.5).rounded(), y: y, width: w, height: 20),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: attrs
        )
    }
}

/// Owns the speech engine while an overlay is on and turns its events into overlay lines.
final class SpeechOverlayController {
    let view = SpeechOverlayView(frame: .zero)
    private let recorder: Recorder
    private let settings: AppSettings
    private var engine: SpeechEngine?
    private var state: SpeechState?
    private var banner: String?
    private(set) var mode: OverlayMode
    private(set) var aligner: ScriptAligner
    private(set) var captions = CaptionBuffer()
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
    var micAvailable = true {
        didSet { if oldValue != micAvailable { render() } }
    }

    init(recorder: Recorder, settings: AppSettings) {
        self.recorder = recorder
        self.settings = settings
        mode = settings.overlayMode
        aligner = ScriptAligner(script: settings.script)
        view.textSize = settings.overlayTextSize
        view.isHidden = mode == .off
        view.onBoundsChange = { [weak self] in self?.render() }
    }

    func setTextSize(_ size: OverlayTextSize) {
        guard settings.overlayTextSize != size || view.textSize != size else { return }
        settings.overlayTextSize = size
        view.textSize = size
        render()
    }

    func setMode(_ newMode: OverlayMode) {
        guard newMode != mode else { return }
        mode = newMode
        settings.overlayMode = newMode
        captions.clear()
        droppedCaptionWords = 0
        shownLine = -1
        view.hide()
        apply()
        refreshContextualStrings(force: true)
    }

    /// Starts or stops the engine to match the mode. Off means no engine and no audio tap.
    func apply() {
        guard mode != .off else {
            stopEngine()
            view.hide()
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

    func resetScript() {
        aligner.reset()
        refreshContextualStrings(force: true)
        render()
    }

    func step(_ delta: Int) {
        aligner.step(delta)
        refreshContextualStrings(force: true)
        render()
    }

    // MARK: Rendering

    private var statusText: String? {
        if !micAvailable { return "Microphone is off" }
        switch state {
        case .downloading(_, let detail)?: return detail
        case .unavailable(let reason)?: return reason
        case .starting? where mode == .captions && captions.isEmpty:
            return banner ?? "Starting speech…"
        default: break
        }
        if mode == .teleprompter && aligner.isEmpty { return "Add a script to start  ·  ⌘E" }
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
            status: statusText,
            listeningDot: isListening && micAvailable,
            transition: rolled || (first != shownLine && shownLine >= 0)
        )
        shownLine = first
    }

    private func renderTeleprompter() {
        let words = aligner.words
        let state = SpeechOverlayView.TeleprompterState(
            words: words,
            paragraphStarts: aligner.paragraphStarts,
            nextWord: aligner.nextWord,
            isComplete: aligner.isComplete
        )
        guard !words.isEmpty else {
            view.showTeleprompter(state, visibleRuns: [], status: statusText)
            return
        }
        // Populate semantic runs around the active word for inspection and accessibility.
        let next = aligner.nextWord
        let start = max(0, min(next, words.count - 1) - 4)
        let end = min(words.count, min(next, words.count - 1) + 7)
        let runs: [[SpeechOverlayView.Run]] = [(start..<end).map { i in
            let isCursor = !aligner.isComplete && i == next
            return SpeechOverlayView.Run(
                text: words[i],
                alpha: i < next ? 0.36 : (isCursor ? 1.0 : 0.80),
                cursor: isCursor
            )
        }]
        view.showTeleprompter(state, visibleRuns: runs, status: statusText)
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
