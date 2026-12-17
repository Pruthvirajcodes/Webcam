import AppKit
import AVFoundation

final class RecordButton: NSButton {
    var mode: CaptureMode = .video { didSet { needsDisplay = true } }
    var recording = false { didSet { needsDisplay = true } }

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
        CATransaction.commit()

        shutter.frame = NSRect(x: bounds.midX - 28, y: 17, width: 56, height: 56)
        videoModeButton.frame = NSRect(x: bounds.midX - 78, y: 27, width: 34, height: 36)
        photoModeButton.frame = NSRect(x: bounds.midX + 44, y: 27, width: 34, height: 36)

        folder.frame = NSRect(x: 14, y: 25, width: 38, height: 40)
        muted.frame = NSRect(x: 54, y: 36, width: 56, height: 18)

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

    private let cameraPopup = NSPopUpButton()
    private let micPopup = NSPopUpButton()
    private let qualityPopup = NSPopUpButton()
    private let folderButton = NSButton()
    private let cliButton = NSButton()

    private var cameraIDs: [String] = []
    private var micIDs: [String] = []
    private var qualityPresets: [QualityPreset] = []

    init(settings: AppSettings, shrinker: Shrinker, onDeviceChange: @escaping () -> Void, onFolderChange: @escaping () -> Void) {
        self.settings = settings
        self.shrinker = shrinker
        self.onDeviceChange = onDeviceChange
        self.onFolderChange = onFolderChange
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
            [makeLabel("Save to"), folderButton],
            [makeLabel("CLI Tool"), cliButton]
        ])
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

final class App: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let settings = AppSettings()
    let recorder = Recorder()
    let shrinker = Shrinker(detectSynchronously: false)
    lazy var scene = Scene(session: recorder.session)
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
        applyModeUI()

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        recorder.onReady = { mic in DispatchQueue.main.async {
            self.unavailable = false
            self.scene.message.isHidden = true
            self.scene.muted.isHidden = mic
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
