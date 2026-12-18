import AppKit
import AVFoundation

final class RecordButton: NSButton {
    var mode: CaptureMode = .video { didSet { needsDisplay = true } }
    var recording = false { didSet { needsDisplay = true } }

    // Space belongs to whatever text view has focus, like the script editor.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let window, window.isKeyWindow, !(NSApp.keyWindow?.firstResponder is NSText),
              !(window.firstResponder is NSText) else { return false }
        return super.performKeyEquivalent(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        let outer = NSBezierPath(ovalIn: bounds.insetBy(dx: 3, dy: 3))
        NSColor.black.withAlphaComponent(0.32).setFill()
        outer.fill()
        NSColor.white.setStroke()
        outer.lineWidth = 3
        outer.stroke()
        let pad: CGFloat = (mode == .video && recording) ? 17 : 8
        let rect = bounds.insetBy(dx: pad, dy: pad)
        let alpha: CGFloat = isHighlighted ? 0.65 : 1
        if mode == .photo {
            NSColor.white.withAlphaComponent(alpha).setFill()
            NSBezierPath(ovalIn: rect).fill()
        } else {
            NSColor(srgbRed: 1, green: 0.23, blue: 0.20, alpha: alpha).setFill()
            let r: CGFloat = recording ? 4 : 24
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
        }
    }
}

final class Scene: NSView {
    let shade = CAGradientLayer()
    let flashLayer = CALayer()
    let shutter = RecordButton()
    let videoModeButton = NSButton()
    let photoModeButton = NSButton()
    let folder = NSButton()
    let settingsButton = NSButton()
    let overlayButton = NSButton()
    let scriptButton = NSButton()
    let pinButton = NSButton()
    let overlayDot = CALayer()
    private(set) var overlay: SpeechOverlayView?
    /// Teleprompter keys (R, ← and →). Returns false to pass the key on.
    var onKey: (NSEvent) -> Bool = { _ in false }
    /// Command shortcuts not bound directly by menu equivalents (e.g. ⌘= for larger overlay text).
    var onCommandKey: (NSEvent) -> Bool = { _ in false }
    let clock = NSTextField(labelWithString: "00:00")
    let message = NSTextField(wrappingLabelWithString: "Starting camera…")
    let muted = NSTextField(labelWithString: "No mic")
    let preview: AVCaptureVideoPreviewLayer

    init(session: AVCaptureSession) {
        preview = AVCaptureVideoPreviewLayer(session: session)
        super.init(frame: NSRect(x: 0, y: 0, width: 720, height: 405))
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.07, alpha: 1).cgColor
        preview.videoGravity = .resizeAspect
        layer?.addSublayer(preview)
        shade.colors = [NSColor.black.withAlphaComponent(0.72).cgColor, NSColor.clear.cgColor]
        layer?.addSublayer(shade)
        flashLayer.backgroundColor = NSColor.white.cgColor
        flashLayer.opacity = 0
        layer?.addSublayer(flashLayer)

        for field in [clock, message, muted] {
            field.alignment = .center
            field.textColor = .white
            field.font = .systemFont(ofSize: 14, weight: .medium)
            addSubview(field)
        }
        muted.isHidden = true
        muted.font = .systemFont(ofSize: 12, weight: .medium)
        muted.textColor = NSColor.white.withAlphaComponent(0.7)
        clock.alignment = .right
        clock.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)

        configureSymbolButton(folder, symbol: "folder", size: 18, tip: "Show recordings in Finder", a11y: "Show recordings")
        configureSymbolButton(settingsButton, symbol: "gearshape", size: 18, tip: "Settings (⌘,)", a11y: "Settings")
        configureSymbolButton(videoModeButton, symbol: "video.fill", size: 16, tip: "Video mode (⌘1)", a11y: "Video mode")
        configureSymbolButton(photoModeButton, symbol: "camera.fill", size: 16, tip: "Photo mode (⌘2)", a11y: "Photo mode")
        configureSymbolButton(overlayButton, symbol: "captions.bubble", size: 17, tip: "Live captions and teleprompter", a11y: "Speech overlay")
        configureSymbolButton(scriptButton, symbol: "doc.text", size: 16, tip: "Edit script (⌘E)", a11y: "Edit script")
        scriptButton.isHidden = true
        configureSymbolButton(pinButton, symbol: "pin", size: 15, tip: "Pin to top of screen (⇧⌘P)", a11y: "Pin teleprompter to top of screen")
        pinButton.isHidden = true
        overlayDot.cornerRadius = 1.75
        overlayDot.isHidden = true
        layer?.addSublayer(overlayDot)

        shutter.isBordered = false
        shutter.title = ""
        shutter.focusRingType = .none
        shutter.isHidden = true
        shutter.keyEquivalent = " "
        shutter.keyEquivalentModifierMask = []
        addSubview(shutter)
    }

    private func configureSymbolButton(_ button: NSButton, symbol: String, size: CGFloat, tip: String, a11y: String) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: a11y)?
            .withSymbolConfiguration(.init(pointSize: size, weight: .medium))
        button.contentTintColor = .white
        button.isBordered = false
        button.title = ""
        button.focusRingType = .none
        button.toolTip = tip
        button.setAccessibilityLabel(a11y)
        addSubview(button)
    }

    func install(overlay view: SpeechOverlayView) {
        overlay = view
        layer?.insertSublayer(view.scrim, above: shade)
        addSubview(view)
        needsLayout = true
    }

    func updateOverlayButtons(mode: OverlayMode, pinned: Bool) {
        let teleprompterTint = NSColor(srgbRed: 1.0, green: 0.84, blue: 0.38, alpha: 1.0)
        let symbol: String
        let tint: NSColor
        switch mode {
        case .off:
            symbol = "captions.bubble"
            tint = NSColor.white.withAlphaComponent(0.42)
            overlayButton.toolTip = "Live captions (⌘3) or Teleprompter (⌘4)"
            overlayDot.isHidden = true
        case .captions:
            symbol = "captions.bubble.fill"
            tint = .white
            overlayButton.toolTip = "Live Captions on (⌘3) · ⌘+/⌘− text size"
            overlayDot.isHidden = false
            overlayDot.backgroundColor = NSColor.white.withAlphaComponent(0.9).cgColor
        case .teleprompter:
            symbol = "text.line.first.and.arrowtriangle.forward"
            tint = teleprompterTint
            overlayButton.toolTip = "Teleprompter on (⌘4) · R restart · P pause · ←/→ nudge"
            overlayDot.isHidden = false
            overlayDot.backgroundColor = teleprompterTint.withAlphaComponent(0.95).cgColor
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Speech overlay")
            ?? NSImage(systemSymbolName: "captions.bubble", accessibilityDescription: "Speech overlay")
            ?? NSImage(systemSymbolName: "text.alignleft", accessibilityDescription: "Speech overlay")
        overlayButton.image = image?.withSymbolConfiguration(.init(pointSize: 17, weight: .medium))
        overlayButton.contentTintColor = tint
        overlayButton.setAccessibilityValue(mode == .off ? "Off" : (mode == .captions ? "Live captions" : "Teleprompter"))
        scriptButton.isHidden = mode != .teleprompter
        scriptButton.toolTip = "Edit script (⌘E) · R to restart · ←/→ nudge"
        pinButton.isHidden = mode != .teleprompter
        pinButton.image = NSImage(systemSymbolName: pinned ? "pin.fill" : "pin", accessibilityDescription: "Pin teleprompter to top of screen")?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
        pinButton.contentTintColor = pinned ? teleprompterTint : .white
        pinButton.toolTip = pinned ? "Unpin from top of screen (⇧⌘P)" : "Pin to top of screen (⇧⌘P)"
        pinButton.setAccessibilityValue(pinned ? "Pinned" : "In window")
        needsLayout = true
    }

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if !onKey(event) { super.keyDown(with: event) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if onCommandKey(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    func updateModeButtons(mode: CaptureMode, enabled: Bool) {
        videoModeButton.contentTintColor = mode == .video ? .white : NSColor.white.withAlphaComponent(0.4)
        photoModeButton.contentTintColor = mode == .photo ? .white : NSColor.white.withAlphaComponent(0.4)
        videoModeButton.isEnabled = enabled
        photoModeButton.isEnabled = enabled
    }

    func triggerPhotoFlash() {
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = 0.7
        anim.toValue = 0.0
        anim.duration = 0.22
        anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        flashLayer.add(anim, forKey: "flash")
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        preview.frame = bounds
        flashLayer.frame = bounds
        shade.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 110)
        overlay?.frame = NSRect(x: 0, y: bounds.maxY - SpeechOverlayView.height, width: bounds.width, height: SpeechOverlayView.height)
        overlay?.layoutScrim()
        CATransaction.commit()

        shutter.frame = NSRect(x: bounds.midX - 28, y: 17, width: 56, height: 56)
        videoModeButton.frame = NSRect(x: bounds.midX - 78, y: 27, width: 34, height: 36)
        photoModeButton.frame = NSRect(x: bounds.midX + 44, y: 27, width: 34, height: 36)

        // Four buttons only fit left of the mode switch in a small window if they close up a little.
        let tight = !pinButton.isHidden && bounds.width < 470
        let left: CGFloat = tight ? 8 : 14
        let pitch: CGFloat = tight ? 31 : 34
        let first = left + (tight ? 35 : 38)
        folder.frame = NSRect(x: left, y: 25, width: 38, height: 40)
        overlayButton.frame = NSRect(x: first, y: 27, width: 34, height: 36)
        overlayDot.frame = NSRect(x: overlayButton.frame.midX - 1.75, y: 25, width: 3.5, height: 3.5)
        scriptButton.frame = NSRect(x: first + pitch, y: 27, width: 34, height: 36)
        pinButton.frame = NSRect(x: first + 2 * pitch, y: 27, width: 34, height: 36)
        muted.frame = NSRect(x: first + (scriptButton.isHidden ? 36 : 3 * pitch + 2), y: 36, width: 56, height: 18)
        if muted.frame.maxX > videoModeButton.frame.minX - 4 {
            muted.frame = NSRect(x: 14, y: 72, width: 56, height: 18)
        }

        settingsButton.frame = NSRect(x: bounds.maxX - 52, y: 25, width: 38, height: 40)
        clock.frame = NSRect(x: bounds.maxX - 210, y: 35, width: 152, height: 20)
        message.frame = NSRect(x: 24, y: bounds.midY - 38, width: bounds.width - 48, height: 52)
    }
}

final class SettingsViewController: NSViewController {
    private let settings: AppSettings
    private let shrinker: Shrinker
    private let onDeviceChange: () -> Void
    private let onFolderChange: () -> Void
    private let onSpeechChange: () -> Void
    private let onTextSizeChange: () -> Void

    private let cameraPopup = NSPopUpButton()
    private let micPopup = NSPopUpButton()
    private let qualityPopup = NSPopUpButton()
    private let enginePopup = NSPopUpButton()
    private let speechPopup = NSPopUpButton()
    private let modelButton = NSButton()
    private let textSizeControl = NSSegmentedControl(labels: OverlayTextSize.allCases.map(\.label), trackingMode: .selectOne, target: nil, action: nil)
    private let folderButton = NSButton()
    private let cliButton = NSButton()
    private var speechRow: NSGridRow?
    private var modelRow: NSGridRow?

    private var cameraIDs: [String] = []
    private var micIDs: [String] = []
    private var qualityPresets: [QualityPreset] = []

    init(settings: AppSettings, shrinker: Shrinker, onDeviceChange: @escaping () -> Void, onFolderChange: @escaping () -> Void,
         onSpeechChange: @escaping () -> Void, onTextSizeChange: @escaping () -> Void) {
        self.settings = settings
        self.shrinker = shrinker
        self.onDeviceChange = onDeviceChange
        self.onFolderChange = onFolderChange
        self.onSpeechChange = onSpeechChange
        self.onTextSizeChange = onTextSizeChange
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView()

        func makeLabel(_ text: String) -> NSTextField {
            let l = NSTextField(labelWithString: text)
            l.alignment = .right
            l.font = .systemFont(ofSize: 12, weight: .medium)
            l.textColor = .secondaryLabelColor
            return l
        }

        cameraPopup.target = self
        cameraPopup.action = #selector(cameraChanged)
        micPopup.target = self
        micPopup.action = #selector(micChanged)
        qualityPopup.target = self
        qualityPopup.action = #selector(qualityChanged)
        enginePopup.target = self
        enginePopup.action = #selector(engineChanged)
        speechPopup.target = self
        speechPopup.action = #selector(speechChanged)
        modelButton.bezelStyle = .rounded
        modelButton.target = self
        modelButton.action = #selector(modelAction)
        textSizeControl.target = self
        textSizeControl.action = #selector(textSizeChanged)
        textSizeControl.segmentStyle = .rounded

        folderButton.bezelStyle = .rounded
        folderButton.target = self
        folderButton.action = #selector(chooseFolder)

        cliButton.bezelStyle = .rounded
        cliButton.target = self
        cliButton.action = #selector(installCLI)

        let grid = NSGridView(views: [
            [makeLabel("Camera"), cameraPopup],
            [makeLabel("Microphone"), micPopup],
            [makeLabel("Quality"), qualityPopup],
            [makeLabel("Engine"), enginePopup],
            [makeLabel("Model"), modelButton],
            [makeLabel("Language"), speechPopup],
            [makeLabel("Text Size"), textSizeControl],
            [makeLabel("Save to"), folderButton],
            [makeLabel("CLI Tool"), cliButton]
        ])
        modelRow = grid.row(at: 4)
        speechRow = grid.row(at: 5)
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.rowSpacing = 10
        grid.columnSpacing = 10
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
        grid.rowAlignment = .firstBaseline

        root.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            grid.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            grid.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            grid.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            cameraPopup.widthAnchor.constraint(equalToConstant: 210)
        ])

        self.view = root
        refresh()
    }

    func refresh() {
        cameraPopup.removeAllItems()
        cameraIDs = [""]
        cameraPopup.addItem(withTitle: "Automatic")
        for dev in Recorder.videoDevices() {
            cameraIDs.append(dev.uniqueID)
            cameraPopup.addItem(withTitle: dev.localizedName)
        }
        if let idx = cameraIDs.firstIndex(of: settings.cameraID) {
            cameraPopup.selectItem(at: idx)
        } else {
            cameraPopup.selectItem(at: 0)
        }

        micPopup.removeAllItems()
        micIDs = ["", "off"]
        micPopup.addItem(withTitle: "Automatic")
        micPopup.addItem(withTitle: "Off (Silent)")
        for dev in Recorder.audioDevices() {
            micIDs.append(dev.uniqueID)
            micPopup.addItem(withTitle: dev.localizedName)
        }
        if let idx = micIDs.firstIndex(of: settings.micID) {
            micPopup.selectItem(at: idx)
        } else {
            micPopup.selectItem(at: 0)
        }

        qualityPopup.removeAllItems()
        qualityPresets = QualityPreset.available(av1Supported: shrinker.isAV1Available)
        for p in qualityPresets {
            qualityPopup.addItem(withTitle: p.label)
        }
        if let idx = qualityPresets.firstIndex(of: settings.quality) {
            qualityPopup.selectItem(at: idx)
        } else {
            settings.quality = .balanced
            qualityPopup.selectItem(at: qualityPresets.firstIndex(of: .balanced) ?? 0)
        }

        enginePopup.removeAllItems()
        for kind in SpeechEngineKind.allCases { enginePopup.addItem(withTitle: kind.label) }
        if let idx = SpeechEngineKind.allCases.firstIndex(of: settings.speechEngine) {
            enginePopup.selectItem(at: idx)
        }

        let useParakeet = settings.speechEngine == .parakeet
        modelRow?.isHidden = !useParakeet
        speechRow?.isHidden = useParakeet
        refreshModelButton()

        speechPopup.removeAllItems()
        for locale in AppSettings.speechLocales { speechPopup.addItem(withTitle: locale.name) }
        speechPopup.selectItem(at: AppSettings.speechLocales.firstIndex { $0.id == settings.speechLocale } ?? 0)

        if let idx = OverlayTextSize.allCases.firstIndex(of: settings.overlayTextSize) {
            textSizeControl.selectedSegment = idx
        }

        let folderPath = (settings.saveFolder.path as NSString).abbreviatingWithTildeInPath
        folderButton.title = folderPath

        if AppSettings.isCLIInstalled {
            cliButton.title = "Installed (~/.local/bin/webcam)"
            cliButton.isEnabled = false
        } else {
            cliButton.title = "Install webcam CLI…"
            cliButton.isEnabled = true
        }
    }

    @objc private func cameraChanged() {
        let idx = cameraPopup.indexOfSelectedItem
        guard idx >= 0 && idx < cameraIDs.count else { return }
        settings.cameraID = cameraIDs[idx]
        onDeviceChange()
    }

    @objc private func micChanged() {
        let idx = micPopup.indexOfSelectedItem
        guard idx >= 0 && idx < micIDs.count else { return }
        settings.micID = micIDs[idx]
        onDeviceChange()
    }

    @objc private func qualityChanged() {
        let idx = qualityPopup.indexOfSelectedItem
        guard idx >= 0 && idx < qualityPresets.count else { return }
        settings.quality = qualityPresets[idx]
    }

    private func refreshModelButton(progress: String? = nil) {
        let mgr = SpeechModelManager.shared
        if let progress {
            modelButton.title = "\(progress) (Cancel)"
        } else if mgr.isDownloading {
            modelButton.title = "Downloading… (Cancel)"
        } else if mgr.isParakeetReady {
            let mb = max(1, Int((Double(mgr.installedSizeBytes()) / 1_048_576.0).rounded()))
            modelButton.title = "Installed (\(mb) MB) · Remove…"
        } else {
            modelButton.title = "Download Parakeet v2 (460 MB)…"
        }
    }

    @objc private func engineChanged() {
        let idx = enginePopup.indexOfSelectedItem
        guard SpeechEngineKind.allCases.indices.contains(idx) else { return }
        settings.speechEngine = SpeechEngineKind.allCases[idx]
        refresh()
        onSpeechChange()
    }

    @objc private func modelAction() {
        let mgr = SpeechModelManager.shared
        if mgr.isDownloading {
            mgr.cancelDownload()
            refreshModelButton()
            return
        }
        if mgr.isParakeetReady {
            let alert = NSAlert()
            alert.messageText = "Remove Parakeet v2 Model?"
            alert.informativeText = "Frees ~635 MB from ~/Library/Application Support/Webcam/Models. You can re-download anytime."
            alert.addButton(withTitle: "Remove")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn {
                try? mgr.deleteParakeetModels()
                refreshModelButton()
                onSpeechChange()
            }
            return
        }
        refreshModelButton(progress: "Starting…")
        mgr.ensureParakeetReady(
            onProgress: { [weak self] _, detail in
                DispatchQueue.main.async { self?.refreshModelButton(progress: detail) }
            },
            completion: { [weak self] result in
                DispatchQueue.main.async {
                    self?.refreshModelButton()
                    switch result {
                    case .success:
                        self?.onSpeechChange()
                    case .failure(let error):
                        let alert = NSAlert()
                        alert.messageText = "Webcam"
                        alert.informativeText = error.localizedDescription
                        alert.runModal()
                    }
                }
            }
        )
    }

    @objc private func speechChanged() {
        let idx = speechPopup.indexOfSelectedItem
        guard AppSettings.speechLocales.indices.contains(idx) else { return }
        settings.speechLocale = AppSettings.speechLocales[idx].id
        onSpeechChange()
    }

    @objc private func textSizeChanged() {
        let idx = textSizeControl.selectedSegment
        guard OverlayTextSize.allCases.indices.contains(idx) else { return }
        settings.overlayTextSize = OverlayTextSize.allCases[idx]
        onTextSizeChange()
    }

    @objc private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = settings.saveFolder
        if panel.runModal() == .OK, let url = panel.url {
            settings.saveFolder = url
            refresh()
            onFolderChange()
        }
    }

    @objc private func installCLI() {
        do {
            let link = try AppSettings.installCLI()
            refresh()
            let alert = NSAlert()
            alert.messageText = "CLI Installed"
            alert.informativeText = "Linked \(link.path)\n\nTry: webcam devices --json  or  webcam photo"
            alert.runModal()
        } catch {
            let alert = NSAlert()
            alert.messageText = "Webcam"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
}

final class App: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation, NSPopoverDelegate {
    let settings = AppSettings()
    let recorder = Recorder()
    let shrinker = Shrinker(detectSynchronously: false)
    lazy var scene = Scene(session: recorder.session)
    lazy var speech = SpeechOverlayController(recorder: recorder, settings: settings)
    lazy var prompter: PrompterPanelController = {
        let p = PrompterPanelController(textView: self.speech.islandView)
        let island = p.island
        for (button, action) in [(island.pauseButton, #selector(togglePause)), (island.restartButton, #selector(restartScript)),
                                 (island.editButton, #selector(editScriptFromIsland)), (island.unpinButton, #selector(unpinFromIsland))] {
            button.target = self
            button.action = action
        }
        p.onOffsetChange = { [weak self] in self?.settings.pinOffsetX = Double($0) }
        p.holdsExpanded = { [weak self] in self?.scriptPopoverOnIsland == true && self?.scriptPopover?.isShown == true }
        return p
    }()
    private(set) var scriptPopover: NSPopover?
    private var scriptPopoverOnIsland = false
    var window: NSWindow!
    var folder: URL = AppSettings.defaultFolder
    var mode: CaptureMode = .video
    var started: TimeInterval?
    private var activity: NSObjectProtocol?
    private var shrinkActivity: NSObjectProtocol?
    private var popover: NSPopover?
    private var settingsVC: SettingsViewController?
    private var micAuthorized = false
    var timer: Timer?
    var saving = false
    var shrinking = 0
    var quitting = false
    var unavailable = false
    var reset: DispatchWorkItem?
    private var activeRecordingQuality: QualityPreset = .balanced

    func applicationDidFinishLaunching(_ note: Notification) {
        folder = settings.saveFolder
        mode = settings.mode
        NSApp.appearance = NSAppearance(named: .darkAqua)

        let menu = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Settings…", action: #selector(toggleSettings), keyEquivalent: ",")
        appMenu.addItem(withTitle: "Install Command Line Tool…", action: #selector(installCLIFromMenu), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Webcam", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = appMenu

        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Show Recordings in Finder", action: #selector(reveal), keyEquivalent: "o")
        fileMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        menu.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = fileMenu

        let modeMenu = NSMenu(title: "Mode")
        modeMenu.addItem(withTitle: "Video", action: #selector(selectVideoMode), keyEquivalent: "1")
        modeMenu.addItem(withTitle: "Photo", action: #selector(selectPhotoMode), keyEquivalent: "2")
        menu.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = modeMenu

        let speechMenu = NSMenu(title: "Speech")
        speechMenu.addItem(withTitle: "Off", action: #selector(selectOverlayOff), keyEquivalent: "0")
        speechMenu.addItem(withTitle: "Live Captions", action: #selector(selectCaptions), keyEquivalent: "3")
        speechMenu.addItem(withTitle: "Teleprompter", action: #selector(selectTeleprompter), keyEquivalent: "4")
        speechMenu.addItem(.separator())
        speechMenu.addItem(withTitle: "Edit Script…", action: #selector(editScript), keyEquivalent: "e")
        let paste = speechMenu.addItem(withTitle: "Paste Script", action: #selector(pasteScript), keyEquivalent: "v")
        paste.keyEquivalentModifierMask = [.command, .option]
        speechMenu.addItem(withTitle: "Pin to Top of Screen", action: #selector(togglePin), keyEquivalent: "P")
        speechMenu.addItem(withTitle: "Pause Following", action: #selector(togglePause), keyEquivalent: "")
        speechMenu.addItem(withTitle: "Restart Script", action: #selector(restartScript), keyEquivalent: "r")
        speechMenu.addItem(withTitle: "Previous Word", action: #selector(previousWord), keyEquivalent: "[")
        speechMenu.addItem(withTitle: "Next Word", action: #selector(nextWord), keyEquivalent: "]")
        speechMenu.addItem(.separator())
        speechMenu.addItem(withTitle: "Larger Text", action: #selector(increaseTextSize), keyEquivalent: "+")
        speechMenu.addItem(withTitle: "Smaller Text", action: #selector(decreaseTextSize), keyEquivalent: "-")
        menu.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = speechMenu

        // Text editing shortcuts for the script editor.
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        menu.insertItem(withTitle: "", action: nil, keyEquivalent: "", at: 2).submenu = editMenu
        NSApp.mainMenu = menu

        window = NSWindow(contentRect: scene.bounds, styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Webcam"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = scene
        window.contentMinSize = NSSize(width: 420, height: 236)
        window.contentAspectRatio = scene.bounds.size
        window.center()

        scene.shutter.target = self
        scene.shutter.action = #selector(toggle)
        scene.folder.target = self
        scene.folder.action = #selector(reveal)
        scene.settingsButton.target = self
        scene.settingsButton.action = #selector(toggleSettings)
        scene.videoModeButton.target = self
        scene.videoModeButton.action = #selector(selectVideoMode)
        scene.photoModeButton.target = self
        scene.photoModeButton.action = #selector(selectPhotoMode)
        scene.overlayButton.target = self
        scene.overlayButton.action = #selector(showOverlayMenu)
        scene.scriptButton.target = self
        scene.scriptButton.action = #selector(editScript)
        scene.pinButton.target = self
        scene.pinButton.action = #selector(togglePin)
        scene.install(overlay: speech.view)
        speech.onPauseChange = { [weak self] in self?.applyOverlayUI() }
        scene.onKey = { [weak self] event in self?.teleprompterKey(event) ?? false }
        scene.onCommandKey = { [weak self] event in self?.overlayCommandKey(event) ?? false }
        applyModeUI()
        applyOverlayUI()

        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(scene)
        NSApp.activate(ignoringOtherApps: true)

        recorder.onReady = { mic in DispatchQueue.main.async {
            self.unavailable = false
            self.scene.message.isHidden = true
            self.scene.muted.isHidden = mic
            self.speech.micAvailable = mic
            self.updateButton()
        } }
        recorder.onUnavailable = { reason in DispatchQueue.main.async {
            self.unavailable = true
            self.scene.message.stringValue = reason
            self.scene.message.isHidden = false
            self.updateButton()
        } }
        recorder.onFinish = { result, noAudio in RunLoop.main.perform(inModes: [.default, .modalPanel, .eventTracking]) {
            self.finished(result, noAudio)
        } }
        #if CHECK
        speech.engineEnabled = false
        runCheck(self)
        #else
        authorize(.video) { allowed in
            guard allowed else {
                self.recorder.onUnavailable("Allow camera access in System Settings → Privacy & Security → Camera, then reopen Webcam.")
                return
            }
            self.authorize(.audio) { mic in
                self.micAuthorized = mic
                self.configureDevices()
                self.speech.apply()
            }
        }
        #endif
    }

    func configureDevices() {
        let cam = settings.cameraID
        let mic = settings.micID
        let allowMic = micAuthorized && mic != "off"
        recorder.queue.async {
            self.recorder.configure(microphone: allowMic, cameraID: cam.isEmpty ? nil : cam, micID: mic.isEmpty ? nil : mic)
        }
    }

    func authorize(_ type: AVMediaType, completion: @escaping (Bool) -> Void) {
        if AVCaptureDevice.authorizationStatus(for: type) == .notDetermined {
            AVCaptureDevice.requestAccess(for: type) { allowed in DispatchQueue.main.async { completion(allowed) } }
        } else { completion(AVCaptureDevice.authorizationStatus(for: type) == .authorized) }
    }

    @objc func selectVideoMode() {
        guard started == nil, !saving else { return }
        mode = .video
        settings.mode = .video
        applyModeUI()
    }

    @objc func selectPhotoMode() {
        guard started == nil, !saving else { return }
        mode = .photo
        settings.mode = .photo
        applyModeUI()
    }

    // MARK: Speech overlay

    /// Buttons and the pinned panel follow the overlay mode, the pin and the pause.
    func applyOverlayUI() {
        scene.updateOverlayButtons(mode: speech.mode, pinned: speech.isPinned)
        if speech.showsIsland {
            prompter.setPaused(speech.isPaused)
            if prompter.isVisible {
                prompter.relayout()
            } else {
                prompter.show(on: window.screen ?? NSScreen.main, offsetX: CGFloat(settings.pinOffsetX))
            }
        } else if prompter.isVisible {
            if scriptPopoverOnIsland { scriptPopover?.performClose(nil) }
            prompter.hide()
        }
    }

    /// Moves the teleprompter between the window and the top of the screen.
    @objc func togglePin() {
        if speech.mode != .teleprompter {
            speech.setPinned(true)
            setOverlay(.teleprompter)
        } else {
            speech.setPinned(!speech.isPinned)
            applyOverlayUI()
        }
    }

    /// The Webcam window may be buried under a call. Bring it up so the script has somewhere to land.
    @objc func unpinFromIsland() {
        speech.setPinned(false)
        applyOverlayUI()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc func togglePause() {
        speech.setPaused(!speech.isPaused)
    }

    func setOverlay(_ mode: OverlayMode) {
        speech.setMode(mode)
        if mode != .teleprompter { scriptPopover?.performClose(nil) }
        applyOverlayUI()
    }

    @objc func selectOverlayOff() { setOverlay(.off) }
    @objc func selectCaptions() { setOverlay(speech.mode == .captions ? .off : .captions) }
    @objc func selectTeleprompter() { setOverlay(speech.mode == .teleprompter ? .off : .teleprompter) }

    @objc func showOverlayMenu() {
        let menu = NSMenu()
        for (title, mode, key) in [("Off", OverlayMode.off, "0"), ("Live Captions", .captions, "3"), ("Teleprompter", .teleprompter, "4")] {
            let item = menu.addItem(withTitle: title, action: #selector(pickOverlay(_:)), keyEquivalent: key)
            item.target = self
            item.representedObject = mode.rawValue
            item.state = speech.mode == mode ? .on : .off
        }
        menu.addItem(.separator())
        let edit = menu.addItem(withTitle: "Edit Script…", action: #selector(editScript), keyEquivalent: "e")
        edit.target = self
        let sizeItem = menu.addItem(withTitle: "Text Size", action: nil, keyEquivalent: "")
        let sizeSubmenu = NSMenu()
        for size in OverlayTextSize.allCases {
            let item = sizeSubmenu.addItem(withTitle: size.label, action: #selector(pickTextSize(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = size.rawValue
            item.state = settings.overlayTextSize == size ? .on : .off
        }
        sizeItem.submenu = sizeSubmenu
        let button = scene.overlayButton
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY + 6), in: button)
    }

    @objc private func pickOverlay(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let mode = OverlayMode(rawValue: raw) else { return }
        setOverlay(mode)
    }

    @objc private func pickTextSize(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let size = OverlayTextSize(rawValue: raw) else { return }
        applyTextSize(size)
    }

    func applyTextSize(_ size: OverlayTextSize) {
        speech.setTextSize(size)
        settingsVC?.refresh()
        if prompter.isVisible { prompter.relayout() }
    }

    @objc func increaseTextSize() {
        guard speech.mode != .off else { return }
        applyTextSize(settings.overlayTextSize.larger)
    }

    @objc func decreaseTextSize() {
        guard speech.mode != .off else { return }
        applyTextSize(settings.overlayTextSize.smaller)
    }

    @objc func editScript() { showScriptEditor(onIsland: false) }

    /// The island's Edit button. Typing needs the app in front, so this is the one control that activates it.
    @objc func editScriptFromIsland() { showScriptEditor(onIsland: true) }

    private func showScriptEditor(onIsland: Bool) {
        if let pop = scriptPopover, pop.isShown {
            pop.performClose(nil)
            return
        }
        if speech.mode != .teleprompter { setOverlay(.teleprompter) }
        popover?.performClose(nil)
        let editor = ScriptEditorViewController(
            text: speech.script,
            onChange: { [weak self] text in self?.speech.setScript(text) },
            onRestart: { [weak self] in self?.speech.resetScript() },
            onPasteAndStart: { [weak self] text in
                guard let self else { return }
                if self.speech.mode != .teleprompter { self.setOverlay(.teleprompter) }
                self.speech.setScript(text)
                self.speech.resetScript()
                self.scriptPopover?.performClose(nil)
                self.window.makeFirstResponder(self.scene)
            }
        )
        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentViewController = editor
        pop.delegate = self
        editor.onDone = { [weak pop, weak self] in
            pop?.performClose(nil)
            if let self { self.window.makeFirstResponder(self.scene) }
        }
        scriptPopover = pop
        if onIsland && prompter.isVisible {
            scriptPopoverOnIsland = true
            NSApp.activate(ignoringOtherApps: true)
            prompter.setExpanded(true)
            prompter.island.layoutSubtreeIfNeeded()
            let anchor = prompter.island.editButton
            pop.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
            // The script is as private as the island it hangs from.
            editor.view.window?.sharingType = .none
            return
        }
        scriptPopoverOnIsland = false
        scene.layoutSubtreeIfNeeded()
        let anchor = scene.scriptButton.isHidden ? scene.overlayButton : scene.scriptButton
        pop.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
    }

    func popoverDidClose(_ notification: Notification) {
        guard (notification.object as? NSPopover) === scriptPopover, scriptPopoverOnIsland else { return }
        scriptPopoverOnIsland = false
        prompter.scheduleCollapse()
    }

    @objc func pasteScript() {
        guard let text = NSPasteboard.general.string(forType: .string),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { NSSound.beep(); return }
        if speech.mode != .teleprompter { setOverlay(.teleprompter) }
        if let editor = scriptPopover?.contentViewController as? ScriptEditorViewController, scriptPopover?.isShown == true {
            editor.setText(text)
        }
        speech.setScript(text)
        speech.resetScript()
    }

    @objc func restartScript() { speech.resetScript() }
    @objc func previousWord() { speech.step(-1) }
    @objc func nextWord() { speech.step(1) }

    func teleprompterKey(_ event: NSEvent) -> Bool {
        guard speech.mode == .teleprompter,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        switch event.keyCode {
        case 15: speech.resetScript()           // R
        case 35: togglePause()                  // P
        case 123: speech.step(-1)               // ←
        case 124: speech.step(1)                // →
        default: return false
        }
        return true
    }

    func overlayCommandKey(_ event: NSEvent) -> Bool {
        guard speech.mode != .off,
              !(NSApp.keyWindow?.firstResponder is NSText),
              !(window.firstResponder is NSText),
              event.modifierFlags.intersection([.command, .control, .option]) == .command else { return false }
        switch event.charactersIgnoringModifiers {
        case "=", "+":
            increaseTextSize()
            return true
        case "-":
            decreaseTextSize()
            return true
        default:
            return false
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(selectOverlayOff)?: item.state = speech.mode == .off ? .on : .off
        case #selector(selectCaptions)?: item.state = speech.mode == .captions ? .on : .off
        case #selector(selectTeleprompter)?: item.state = speech.mode == .teleprompter ? .on : .off
        case #selector(restartScript)?, #selector(previousWord)?, #selector(nextWord)?: return speech.mode == .teleprompter
        case #selector(togglePin)?: item.state = speech.showsIsland ? .on : .off
        case #selector(togglePause)?:
            item.title = speech.isPaused ? "Resume Following" : "Pause Following"
            return speech.mode == .teleprompter
        case #selector(increaseTextSize)?: return speech.mode != .off && settings.overlayTextSize != .large
        case #selector(decreaseTextSize)?: return speech.mode != .off && settings.overlayTextSize != .small
        default: break
        }
        return true
    }

    func applyModeUI() {
        scene.shutter.mode = mode
        scene.updateModeButtons(mode: mode, enabled: started == nil && !saving)
        if started == nil && !saving && shrinking == 0 {
            scene.clock.stringValue = mode == .photo ? "Photo" : "00:00"
        }
        updateButton()
    }

    func updateButton() {
        let recording = started != nil
        scene.shutter.isHidden = unavailable || saving || quitting
        scene.shutter.recording = recording
        scene.shutter.mode = mode
        scene.updateModeButtons(mode: mode, enabled: !recording && !saving)
        scene.settingsButton.isEnabled = !recording && !saving
        let label = mode == .photo ? "Take Photo" : (recording ? "Stop" : "Record")
        scene.shutter.setAccessibilityLabel(label)
        scene.shutter.toolTip = label + " (Space)"
    }

    @objc func toggleSettings() {
        guard started == nil, !saving else { return }
        scriptPopover?.performClose(nil)
        if let pop = popover, pop.isShown {
            pop.performClose(nil)
            return
        }
        let vc = settingsVC ?? SettingsViewController(
            settings: settings,
            shrinker: shrinker,
            onDeviceChange: { [weak self] in self?.configureDevices() },
            onFolderChange: { [weak self] in
                guard let self else { return }
                self.folder = self.settings.saveFolder
            },
            onSpeechChange: { [weak self] in self?.speech.restartEngine() },
            onTextSizeChange: { [weak self] in
                guard let self else { return }
                self.applyTextSize(self.settings.overlayTextSize)
            }
        )
        settingsVC = vc
        if vc.isViewLoaded { vc.refresh() }
        let pop = popover ?? {
            let p = NSPopover()
            p.behavior = .transient
            p.contentViewController = vc
            return p
        }()
        popover = pop
        pop.show(relativeTo: scene.settingsButton.bounds, of: scene.settingsButton, preferredEdge: .maxY)
    }

    @objc func installCLIFromMenu() {
        do {
            let link = try AppSettings.installCLI()
            settingsVC?.refresh()
            let alert = NSAlert()
            alert.messageText = "CLI Installed"
            alert.informativeText = "Linked \(link.path)\n\nMake sure ~/.local/bin is in your PATH, then run:\nwebcam --help"
            alert.runModal()
        } catch {
            showError(error)
        }
    }

    @objc func reveal() {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(folder)
        } catch { showError(error) }
    }

    @objc func toggle() {
        guard !saving, !unavailable, !quitting, !scene.shutter.isHidden else { return }
        popover?.performClose(nil)
        reset?.cancel()

        if mode == .photo {
            saving = true
            updateButton()
            scene.triggerPhotoFlash()
            let targetFolder = folder
            recorder.queue.async {
                self.recorder.capturePhoto(in: targetFolder) { result in
                    DispatchQueue.main.async {
                        self.saving = false
                        self.updateButton()
                        switch result {
                        case .success:
                            self.showSavedStatus("Photo saved")
                        case .failure(let error):
                            self.showError(error)
                        }
                    }
                }
            }
            return
        }

        if started == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Recording webcam")
            started = ProcessInfo.processInfo.systemUptime
            let quality = settings.quality
            activeRecordingQuality = (quality.usesFFmpegShrink && !shrinker.isAV1Available) ? .balanced : quality
            scene.clock.stringValue = "00:00"
            timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                guard let self, let start = self.started else { return }
                let seconds = Int(ProcessInfo.processInfo.systemUptime - start)
                self.scene.clock.stringValue = String(format: "%02d:%02d", seconds / 60, seconds % 60)
            }
            let q = activeRecordingQuality
            recorder.queue.async { [folder] in self.recorder.begin(in: folder, quality: q) }
        } else {
            saving = true
            timer?.invalidate()
            scene.clock.stringValue = "Saving…"
            recorder.queue.async { self.recorder.stop() }
        }
        updateButton()
    }

    func finished(_ result: Result<URL, Error>, _ missingAudio: Bool) {
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
        timer?.invalidate()
        started = nil
        saving = false
        updateButton()
        switch result {
        case .success(let url):
            if missingAudio { showError(CaptureError("Video saved without sound. The microphone sent no audio.")) }
            if activeRecordingQuality.usesFFmpegShrink && shrinker.isAV1Available {
                startShrink(url)
            } else {
                showSavedStatus("Saved")
            }
        case .failure(let error):
            scene.clock.stringValue = shrinking > 0 ? "Shrinking…" : (mode == .photo ? "Photo" : "00:00")
            showError(error)
        }
        if quitting && shrinking == 0 { NSApp.reply(toApplicationShouldTerminate: true) }
    }

    private func startShrink(_ url: URL) {
        shrinking += 1
        if shrinkActivity == nil {
            shrinkActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Compressing webcam recording")
        }
        if started == nil && !saving {
            reset?.cancel()
            scene.clock.stringValue = "Shrinking…"
        }
        shrinker.enqueue(url) { [weak self] shrinkResult in
            guard let self else { return }
            self.shrinking = max(0, self.shrinking - 1)
            if self.shrinking == 0, let sa = self.shrinkActivity {
                ProcessInfo.processInfo.endActivity(sa)
                self.shrinkActivity = nil
            }
            if self.started == nil && !self.saving {
                if self.shrinking > 0 {
                    self.scene.clock.stringValue = "Shrinking…"
                } else {
                    switch shrinkResult {
                    case .success(let s) where s.percentSaved > 0:
                        self.showSavedStatus("Saved (−\(s.percentSaved)%)")
                    default:
                        self.showSavedStatus("Saved")
                    }
                }
            }
            if self.quitting && self.shrinking == 0 {
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
    }

    private func showSavedStatus(_ text: String) {
        reset?.cancel()
        scene.clock.stringValue = text
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.started == nil, !self.saving, self.shrinking == 0 else { return }
            self.scene.clock.stringValue = self.mode == .photo ? "Photo" : "00:00"
        }
        reset = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    func showError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Webcam"
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        NSApp.terminate(nil)
        return false
    }

    func applicationWillTerminate(_ note: Notification) {
        speech.stop()
        // The decoder is freed on its own queue. Leaving before that finishes crashes on the way out.
        _ = SpeechEngine.teardown.wait(timeout: .now() + 4)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if quitting && started == nil && !saving && shrinking > 0 {
            shrinker.cancelAll()
            return .terminateNow
        }
        guard started != nil || saving || shrinking > 0 else { return .terminateNow }
        quitting = true
        timer?.invalidate()
        if started != nil {
            saving = true
            scene.clock.stringValue = "Saving…"
            updateButton()
            recorder.queue.async { self.recorder.stop() }
        } else if saving {
            scene.clock.stringValue = "Saving…"
            updateButton()
        } else {
            scene.clock.stringValue = "Shrinking…"
            updateButton()
        }
        return .terminateLater
    }
}

#if !CHECK
if WebcamCLI.shouldRun(arguments: CommandLine.arguments) {
    WebcamCLI.run(arguments: CommandLine.arguments)
}
#endif

let app = NSApplication.shared
let delegate = App()
app.setActivationPolicy(.regular)
app.delegate = delegate
app.run()
