import AppKit
import CoreMedia

/// Captions or the teleprompter line, drawn at the top of the window right under the camera.
final class SpeechOverlayView: NSView {
    struct Run: Equatable {
        let text: String
        let alpha: CGFloat
        var cursor = false
    }

    /// Lives in the scene's layer, below the buttons and this view.
    let scrim = CAGradientLayer()
    private(set) var lines: [[Run]] = []
    private(set) var status: String?
    private var widthCache: [String: CGFloat] = [:]
    private var cachedSize: CGFloat = 0

    static let height: CGFloat = 132
    /// Keeps text clear of the traffic lights on both sides so it stays centered under the lens.
    static let sideInset: CGFloat = 84

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        scrim.colors = [NSColor.black.withAlphaComponent(0.7).cgColor, NSColor.black.withAlphaComponent(0.34).cgColor, NSColor.clear.cgColor]
        scrim.locations = [0, 0.55, 1]
        // Layer y runs up on macOS: start dark at the top edge.
        scrim.startPoint = CGPoint(x: 0.5, y: 1)
        scrim.endPoint = CGPoint(x: 0.5, y: 0)
        scrim.opacity = 0
        alphaValue = 0
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    // Clicks and drags fall through to the window background.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var fontSize: CGFloat { min(26, max(17, (bounds.width / 36).rounded())) }
    var font: NSFont { .systemFont(ofSize: fontSize, weight: .semibold) }
    var textWidth: CGFloat { max(160, min(820, bounds.width - 2 * Self.sideInset)) }
    var spaceWidth: CGFloat { width(of: " ") }

    func width(of word: String) -> CGFloat {
        if cachedSize != fontSize {
            widthCache.removeAll()
            cachedSize = fontSize
        }
        if let w = widthCache[word] { return w }
        let w = ceil((word as NSString).size(withAttributes: [.font: font]).width)
        if widthCache.count > 4000 { widthCache.removeAll() }
        widthCache[word] = w
        return w
    }

    func wrap(_ words: [String], breaks: Set<Int> = []) -> [Range<Int>] {
        LineWrap.lines(widths: words.map(width(of:)), space: spaceWidth, maxWidth: textWidth, breaks: breaks)
    }

    func show(_ lines: [[Run]], status: String?, transition: Bool) {
        let visible = !lines.isEmpty || status != nil
        if lines == self.lines && status == self.status && (alphaValue > 0) == visible { return }
        if transition && visible && alphaValue > 0 {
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
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = visible ? 0.12 : 0.6
            animator().alphaValue = visible ? 1 : 0
        } completionHandler: { [weak self] in
            guard let self, !visible, self.alphaValue == 0 else { return }
            self.lines = []
            self.status = nil
        }
        CATransaction.begin()
        CATransaction.setAnimationDuration(visible ? 0.12 : 0.6)
        scrim.opacity = visible ? 1 : 0
        CATransaction.commit()
    }

    func hide() {
        lines = []
        status = nil
        alphaValue = 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scrim.opacity = 0
        CATransaction.commit()
    }

    override func draw(_ dirtyRect: NSRect) {
        let font = self.font
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.55)
        shadow.shadowBlurRadius = 4
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        let lineHeight = ceil(font.ascender - font.descender + 4)
        let space = spaceWidth
        var y: CGFloat = 12
        for line in lines {
            let total = line.reduce(0) { $0 + width(of: $1.text) } + space * CGFloat(max(0, line.count - 1))
            var x = ((bounds.width - total) / 2).rounded()
            for run in line {
                let w = width(of: run.text)
                (run.text as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [
                    .font: font, .foregroundColor: NSColor.white.withAlphaComponent(run.alpha), .shadow: shadow
                ])
                if run.cursor {
                    NSColor.white.withAlphaComponent(0.9).setFill()
                    NSBezierPath(roundedRect: NSRect(x: x, y: y + lineHeight - 1, width: w, height: 2.5), xRadius: 1.25, yRadius: 1.25).fill()
                }
                x += w + space
            }
            y += lineHeight + 2
        }
        if let status {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(0.72), .shadow: shadow
            ]
            let size = (status as NSString).size(withAttributes: attrs)
            let w = min(size.width, textWidth)
            (status as NSString).draw(with: NSRect(x: ((bounds.width - w) / 2).rounded(), y: y + (lines.isEmpty ? 4 : 2), width: w, height: 18),
                                      options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
        }
    }
}

/// Owns the speech engine while an overlay is on and turns its events into overlay lines.
final class SpeechOverlayController {
    let view = SpeechOverlayView(frame: .zero)
    private let recorder: Recorder
    private let settings: AppSettings
    private var engine: SpeechEngine?
    private var state: SpeechState?
    private(set) var mode: OverlayMode
    private(set) var aligner: ScriptAligner
    private(set) var captions = CaptionBuffer()
    private var fade: DispatchWorkItem?
    private var shownLine = -1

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
        view.isHidden = mode == .off
    }

    func setMode(_ newMode: OverlayMode) {
        guard newMode != mode else { return }
        mode = newMode
        settings.overlayMode = newMode
        captions.clear()
        shownLine = -1
        view.hide()
        apply()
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
        let e = SpeechEngine(locale: SpeechEngine.resolveLocale(settings.speechLocale))
        e.onEvent = { [weak self] in self?.handle($0) }
        e.onState = { [weak self] in
            self?.state = $0
            self?.render()
        }
        engine = e
        let recorder = recorder
        let tap: (CMSampleBuffer) -> Void = { [weak e] in e?.enqueue($0) }
        recorder.queue.async { recorder.audioTap = tap }
        e.start()
    }

    private func stopEngine() {
        fade?.cancel()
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
                self?.render()
            }
            fade = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.captionHold, execute: work)
        case .teleprompter:
            aligner.apply(event)
        }
        render()
    }

    // MARK: Teleprompter

    var script: String { settings.script }

    func setScript(_ text: String) {
        settings.script = text
        aligner = ScriptAligner(script: settings.script)
        shownLine = -1
        render()
    }

    func resetScript() {
        aligner.reset()
        render()
    }

    func step(_ delta: Int) {
        aligner.step(delta)
        render()
    }

    // MARK: Rendering

    private var statusText: String? {
        if !micAvailable { return "Microphone is off" }
        switch state {
        case .downloading?: return "Downloading English speech model…"
        case .unavailable(let reason)?: return reason
        case .starting? where mode == .captions && captions.isEmpty: return "Starting speech…"
        default: break
        }
        if mode == .teleprompter && aligner.isEmpty { return "Add a script to start" }
        if mode == .teleprompter && aligner.isComplete { return "End of script · R restarts" }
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
                lines = view.wrap(captions.words.map(\.text))
                rolled = true
            }
        }
        let words = captions.words
        let runs = lines.suffix(2).map { range in
            range.map { SpeechOverlayView.Run(text: words[$0].text, alpha: words[$0].isFinal ? 1 : 0.7) }
        }
        let first = lines.suffix(2).first?.lowerBound ?? 0
        view.show(runs, status: statusText, transition: rolled || (first != shownLine && shownLine >= 0))
        shownLine = first
    }

    private func renderTeleprompter() {
        let words = aligner.words
        guard !words.isEmpty else {
            view.show([], status: statusText, transition: false)
            return
        }
        let lines = view.wrap(words, breaks: aligner.paragraphStarts)
        let next = aligner.nextWord
        let index = lines.firstIndex { $0.contains(next) } ?? lines.count - 1
        var runs: [[SpeechOverlayView.Run]] = [lines[index].map { i in
            SpeechOverlayView.Run(text: words[i], alpha: i < next ? 0.38 : (i == next ? 1 : 0.8), cursor: i == next)
        }]
        if index + 1 < lines.count {
            runs.append(lines[index + 1].map { SpeechOverlayView.Run(text: words[$0], alpha: 0.42) })
        }
        view.show(runs, status: statusText, transition: index != shownLine && shownLine >= 0)
        shownLine = index
    }
}

/// Plain-text script editor shown in a popover. Edits save as you type.
final class ScriptEditorViewController: NSViewController, NSTextViewDelegate {
    let textView = NSTextView()
    private let initial: String
    private let onChange: (String) -> Void
    private let onRestart: () -> Void
    var onDone: () -> Void = {}

    init(text: String, onChange: @escaping (String) -> Void, onRestart: @escaping () -> Void) {
        initial = text
        self.onChange = onChange
        self.onRestart = onRestart
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 260))
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.font = .systemFont(ofSize: 14)
        textView.textContainerInset = NSSize(width: 4, height: 6)
        textView.drawsBackground = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.string = initial
        textView.delegate = self
        textView.setAccessibilityLabel("Teleprompter script")
        scroll.documentView = textView

        let paste = NSButton(title: "Paste", target: self, action: #selector(pasteScript))
        paste.toolTip = "Replace the script with the clipboard"
        let restart = NSButton(title: "Restart", target: self, action: #selector(restart))
        restart.toolTip = "Start from the first word (R)"
        let done = NSButton(title: "Done", target: self, action: #selector(done))
        done.keyEquivalent = "\u{1b}"
        for b in [paste, restart, done] {
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(b)
        }
        root.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            scroll.bottomAnchor.constraint(equalTo: paste.topAnchor, constant: -10),
            paste.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            paste.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),
            restart.leadingAnchor.constraint(equalTo: paste.trailingAnchor, constant: 6),
            restart.centerYAnchor.constraint(equalTo: paste.centerYAnchor),
            done.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            done.centerYAnchor.constraint(equalTo: paste.centerYAnchor),
            root.widthAnchor.constraint(equalToConstant: 400),
            root.heightAnchor.constraint(equalToConstant: 260)
        ])
        view = root
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(textView)
    }

    func textDidChange(_ notification: Notification) { onChange(textView.string) }

    @objc func pasteScript() {
        guard let text = NSPasteboard.general.string(forType: .string),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { NSSound.beep(); return }
        textView.string = text
        onChange(text)
    }

    @objc private func restart() { onRestart() }

    @objc private func done() { onDone() }
}
