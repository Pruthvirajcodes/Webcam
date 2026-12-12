import AppKit
import AVFoundation

final class RecordButton: NSButton {
    var recording = false { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        let outer = NSBezierPath(ovalIn: bounds.insetBy(dx: 3, dy: 3))
        NSColor.black.withAlphaComponent(0.32).setFill()
        outer.fill()
        NSColor.white.setStroke()
        outer.lineWidth = 3
        outer.stroke()
        let pad: CGFloat = recording ? 17 : 8
        let rect = bounds.insetBy(dx: pad, dy: pad)
        NSColor(srgbRed: 1, green: 0.23, blue: 0.20, alpha: isHighlighted ? 0.65 : 1).setFill()
        NSBezierPath(roundedRect: rect, xRadius: recording ? 4 : 24, yRadius: recording ? 4 : 24).fill()
    }
}

final class Scene: NSView {
    let shade = CAGradientLayer()
    let shutter = RecordButton()
    let folder = NSButton()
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
        shade.colors = [NSColor.black.withAlphaComponent(0.7).cgColor, NSColor.clear.cgColor]
        layer?.addSublayer(shade)
        for field in [clock, message, muted] {
            field.alignment = .center
            field.textColor = .white
            field.font = .systemFont(ofSize: 14, weight: .medium)
            addSubview(field)
        }
        muted.isHidden = true
        clock.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        folder.image = NSImage(systemSymbolName: "folder", accessibilityDescription: "Show recordings")?
            .withSymbolConfiguration(.init(pointSize: 19, weight: .medium))
        folder.contentTintColor = .white
        folder.toolTip = "Show recordings in Finder"
        folder.setAccessibilityLabel("Show recordings")
        for button in [folder, shutter] {
            button.isBordered = false
            button.title = ""
            button.focusRingType = .none
            addSubview(button)
        }
        shutter.isHidden = true
        shutter.keyEquivalent = " "
        shutter.keyEquivalentModifierMask = []
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        preview.frame = bounds
        shade.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 110)
        CATransaction.commit()
        shutter.frame = NSRect(x: bounds.midX - 28, y: 17, width: 56, height: 56)
        folder.frame = NSRect(x: 14, y: 25, width: 40, height: 40)
        muted.frame = NSRect(x: 56, y: 35, width: 58, height: 20)
        clock.frame = NSRect(x: bounds.maxX - 106, y: 35, width: 94, height: 20)
        message.frame = NSRect(x: 24, y: bounds.midY - 38, width: bounds.width - 48, height: 52)
    }
}

final class App: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let recorder = Recorder()
    lazy var scene = Scene(session: recorder.session)
    var window: NSWindow!
    var folder = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Webcam", isDirectory: true)
    var started: TimeInterval?
    private var activity: NSObjectProtocol?
    var timer: Timer?
    var saving = false
    var quitting = false
    var unavailable = false
    var reset: DispatchWorkItem?

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        let menu = NSMenu()
        let app = NSMenu()
        app.addItem(withTitle: "Quit Webcam", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = app
        let file = NSMenu(title: "File")
        file.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        menu.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = file
        NSApp.mainMenu = menu
        window = NSWindow(contentRect: scene.bounds, styleMask: [.titled,.closable,.miniaturizable,.resizable,.fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Webcam"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = scene
        window.contentMinSize = NSSize(width: 384, height: 216)
        window.contentAspectRatio = scene.bounds.size
        window.center()
        scene.shutter.target = self
        scene.shutter.action = #selector(toggle)
        scene.folder.target = self
        scene.folder.action = #selector(reveal)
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
                self.recorder.queue.async { self.recorder.configure(microphone: mic) }
            }
        }
        #endif
    }

    func authorize(_ type: AVMediaType, completion: @escaping (Bool) -> Void) {
        if AVCaptureDevice.authorizationStatus(for: type) == .notDetermined {
            AVCaptureDevice.requestAccess(for: type) { allowed in DispatchQueue.main.async { completion(allowed) } }
        } else { completion(AVCaptureDevice.authorizationStatus(for: type) == .authorized) }
    }

    func updateButton() {
        let recording = started != nil
        scene.shutter.isHidden = unavailable || saving
        scene.shutter.recording = recording
        let label = recording ? "Stop" : "Record"
        scene.shutter.setAccessibilityLabel(label)
        scene.shutter.toolTip = label + " (Space)"
    }

    @objc func reveal() {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(folder)
        } catch { showError(error) }
    }

    @objc func toggle() {
        guard !saving, !unavailable, !scene.shutter.isHidden else { return }
        reset?.cancel()
        if started == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Recording webcam")
            started = ProcessInfo.processInfo.systemUptime
            scene.clock.stringValue = "00:00"
            timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                guard let self, let start = self.started else { return }
                let seconds = Int(ProcessInfo.processInfo.systemUptime - start)
                self.scene.clock.stringValue = String(format: "%02d:%02d", seconds / 60, seconds % 60)
            }
            recorder.queue.async { [folder] in self.recorder.begin(in: folder) }
        } else {
            saving = true
            timer?.invalidate()
            scene.clock.stringValue = "Saving…"
            recorder.queue.async { self.recorder.stop() }
        }
        updateButton()
    }

    func finished(_ result: Result<URL,Error>, _ missingAudio: Bool) {
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
        timer?.invalidate()
        started = nil
        saving = false
        updateButton()
        switch result {
        case .success:
            scene.clock.stringValue = "Saved"
            let work = DispatchWorkItem { self.scene.clock.stringValue = "00:00" }
            reset = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
            if missingAudio { showError(CaptureError("Video saved without sound. The microphone sent no audio.")) }
        case .failure(let error):
            scene.clock.stringValue = "00:00"
            showError(error)
        }
        if quitting { NSApp.reply(toApplicationShouldTerminate: true) }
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
        guard started != nil || saving else { return .terminateNow }
        quitting = true
        timer?.invalidate()
        scene.clock.stringValue = "Saving…"
        if !saving {
            saving = true
            scene.shutter.isHidden = true
            recorder.queue.async { self.recorder.stop() }
        }
        return .terminateLater
    }
}

let app = NSApplication.shared
let delegate = App()
app.setActivationPolicy(.regular)
app.delegate = delegate
app.run()
