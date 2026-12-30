import AppKit
import AVFoundation

// ===== EINSTELLUNGEN =====
// Taste und Countdown wählst du im Menü, hier stehen Auswahl und Startwerte
let hotkeys: [(name: String, code: Int, mask: UInt)] = [
    ("Rechte Option ⌥", 61, 0x40),
    ("Linke Option ⌥",  58, 0x20),
    ("Rechte Command ⌘", 54, 0x10),
    ("Rechte Control ⌃", 62, 0x2000),
    ("Linke Control ⌃",  59, 0x1),
    ("Rechte Shift ⇧",   60, 0x4),
    ("fn",               63, 0x800000)
]
let delays = [0, 3, 5, 10, 15, 30]   // Sekunden bis Enter, 0 = kein Enter
let defaultHotkey = 61
let spots = ["Mikrofon Start", "Mikrofon Stopp", "Textfeld"]   // für freebuff
let defaultDelay = 10
let defaultWebHotkey = 54              // rechte Command: Diktat von freebuff
let holdSeconds = 0.4                // länger gehalten = Loslassen beendet
let language = "de"
// =========================

final class App: NSObject, NSApplicationDelegate {
    enum State { case idle, recording, web, busy }

    var state = State.idle
    var pressed = Date()
    var recorder: AVAudioRecorder?
    var countdown: Timer?
    var target: (pid: pid_t, window: AXUIElement?)?
    var monitor: Any?
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let wav = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("diktat.wav")

    let store = UserDefaults.standard
    var hotkeyCode: Int { store.integer(forKey: "hotkey") }
    var webHotkey: Int { store.integer(forKey: "webHotkey") }
    var enterDelay: Int { store.integer(forKey: "delay") }

    func show(_ text: String) { item.button?.title = text }

    func submenu(_ title: String, _ entries: [(String, Int)], _ selected: Int, _ action: Selector) -> NSMenuItem {
        let sub = NSMenu()
        for (name, value) in entries {
            let entry = NSMenuItem(title: name, action: action, keyEquivalent: "")
            entry.target = self
            entry.tag = value
            entry.state = value == selected ? .on : .off
            sub.addItem(entry)
        }
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        parent.submenu = sub
        return parent
    }

    func buildMenu() {
        let menu = NSMenu()
        let keys = hotkeys.map { ($0.name, $0.code) }
        menu.addItem(submenu("Taste lokales Diktat", keys, hotkeyCode, #selector(chooseHotkey(_:))))
        menu.addItem(submenu("Taste freebuff-Diktat", keys, webHotkey, #selector(chooseWebHotkey(_:))))
        menu.addItem(submenu("Countdown", delays.map { ($0 == 0 ? "Aus (kein Enter)" : "\($0) Sekunden", $0) },
                             enterDelay, #selector(chooseDelay(_:))))
        menu.addItem(.separator())
        for (index, spot) in spots.enumerated() {
            let entry = NSMenuItem(title: "Position merken: \(spot)", action: #selector(learn(_:)), keyEquivalent: "")
            entry.target = self
            entry.tag = index
            entry.state = store.array(forKey: spot) == nil ? .off : .on
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Diktat beenden", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
    }

    @objc func chooseHotkey(_ sender: NSMenuItem) {
        setKey("hotkey", sender.tag, other: "webHotkey")
    }

    @objc func chooseWebHotkey(_ sender: NSMenuItem) {
        setKey("webHotkey", sender.tag, other: "hotkey")
    }

    // Ist die Taste schon vergeben, werden die beiden getauscht
    func setKey(_ name: String, _ code: Int, other: String) {
        if store.integer(forKey: other) == code { store.set(store.integer(forKey: name), forKey: other) }
        store.set(code, forKey: name)
        buildMenu()
    }

    @objc func chooseDelay(_ sender: NSMenuItem) {
        store.set(sender.tag, forKey: "delay")
        buildMenu()
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        store.register(defaults: ["hotkey": defaultHotkey, "webHotkey": defaultWebHotkey, "delay": defaultDelay])
        buildMenu()
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        waitForPermission()
    }

    // Tasten erst abhören, wenn die Bedienungshilfen erlaubt sind
    func waitForPermission() {
        guard AXIsProcessTrusted() else {
            show("🎙 ⚠️")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.waitForPermission() }
            return
        }
        show("🎙")
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .keyDown, .leftMouseDown]) {
            self.handle($0)
        }
    }

    func handle(_ event: NSEvent) {
        if event.type != .flagsChanged {
            cancelEnter()
            if event.type == .keyDown && state == .recording { discard() }
            return
        }
        let code = Int(event.keyCode)
        guard code == hotkeyCode || code == webHotkey,
              let key = hotkeys.first(where: { $0.code == code }) else { return }
        let down = event.modifierFlags.rawValue & key.mask != 0
        let active: State = code == hotkeyCode ? .recording : .web
        if down && state == .idle {
            if active == .recording { start() } else { startWeb() }
        } else if state == active && (down || Date().timeIntervalSince(pressed) >= holdSeconds) {
            if active == .recording { stop() } else { stopWeb() }
        }
    }

    func windowFrame() -> CGRect? {
        guard let window = currentTarget()?.window else { return nil }
        var position: CFTypeRef?
        var size: CFTypeRef?
        AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &position)
        AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &size)
        guard let p = position, let s = size else { return nil }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &origin)
        AXValueGetValue(s as! AXValue, .cgSize, &extent)
        return CGRect(origin: origin, size: extent)
    }

    // Maus auf die Stelle halten, nach 5 Sekunden wird sie gespeichert
    @objc func learn(_ sender: NSMenuItem) {
        let spot = spots[sender.tag]
        var left = 5
        show("🎯 \(left)")
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { timer in
            left -= 1
            self.show("🎯 \(left)")
            if left > 0 { return }
            timer.invalidate()
            guard let frame = self.windowFrame(), let mouse = CGEvent(source: nil)?.location
            else { return self.show("🎙 ❌") }
            // gemessen von Fenstermitte und Unterkante
            self.store.set([Double(mouse.x - frame.midX), Double(frame.maxY - mouse.y)], forKey: spot)
            self.show("🎙 ✅")
            self.buildMenu()
        }
    }

    @discardableResult
    func click(_ spot: String) -> Bool {
        guard let offset = store.array(forKey: spot) as? [Double], let frame = windowFrame(),
              let mouse = CGEvent(source: nil)?.location else { return false }
        let point = CGPoint(x: frame.midX + CGFloat(offset[0]), y: frame.maxY - CGFloat(offset[1]))
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
            event?.flags = []
            event?.post(tap: .cghidEventTap)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { CGWarpMouseCursorPosition(mouse) }
        return true
    }

    func startWeb() {
        cancelEnter()
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.hasPrefix("com.operasoftware") == true
        else { return }
        target = currentTarget()
        pressed = Date()
        guard click(spots[0]) else { return show("🎙 🎯?") }
        state = .web
        show("🌐")
    }

    func stopWeb() {
        state = .busy
        if sameWindow() && !click(spots[1]) { click(spots[0]) }
        // kurz warten, damit der eigene Klick den Countdown nicht abbricht
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            self.finish("🎙")
            if self.enterDelay > 0 { self.startCountdown(focusField: true) }
        }
    }

    func currentTarget() -> (pid: pid_t, window: AXUIElement?)? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(app.processIdentifier),
                                      kAXFocusedWindowAttribute as CFString, &value)
        return (app.processIdentifier, value.map { $0 as! AXUIElement })
    }

    func sameWindow() -> Bool {
        guard let old = target, let now = currentTarget(), old.pid == now.pid else { return false }
        if let a = old.window, let b = now.window { return CFEqual(a, b) }
        return true
    }

    func start() {
        cancelEnter()
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false
        ]
        target = currentTarget()
        pressed = Date()
        recorder = try? AVAudioRecorder(url: wav, settings: settings)
        guard recorder?.record() == true else { return finish("🎙 ❌") }
        state = .recording
        show("🔴")
    }

    func discard() {
        recorder?.stop()
        finish("🎙")
    }

    func finish(_ title: String) {
        state = .idle
        show(title)
    }

    func stop() {
        recorder?.stop()
        state = .busy
        show("⏳")
        let res = Bundle.main.resourceURL!
        let process = Process()
        let pipe = Pipe()
        process.executableURL = res.appendingPathComponent("whisper-cli")
        process.arguments = ["-m", res.appendingPathComponent("model.bin").path,
                             "-f", wav.path, "-l", language, "-nt", "-np"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        DispatchQueue.global().async {
            do { try process.run() } catch {
                DispatchQueue.main.async { self.finish("🎙 ❌") }
                return
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let text = String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: "\\[.*?\\]|^\\s*\\(.*\\)\\s*$", with: "", options: .regularExpression)
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
            DispatchQueue.main.async {
                if process.terminationStatus != 0 { self.finish("🎙 ❌") }
                else if text.isEmpty { self.finish("🎙") }
                else { self.paste(text) }
            }
        }
    }

    func press(_ key: CGKeyCode, _ flags: CGEventFlags = []) {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
        }
    }

    func paste(_ text: String) {
        let board = NSPasteboard.general
        let old = board.string(forType: .string)
        board.clearContents()
        board.setString(text, forType: .string)
        // Fenster gewechselt: Text bleibt in der Zwischenablage
        guard sameWindow() else { return finish("🎙 📋") }
        press(9, .maskCommand)                                    // Cmd+V
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if let old = old {
                board.clearContents()
                board.setString(old, forType: .string)
            }
            self.finish("🎙")
            if self.enterDelay > 0 { self.startCountdown() }
        }
    }

    func startCountdown(focusField: Bool = false) {
        var left = enterDelay
        show("⏎ \(left)")
        countdown = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            left -= 1
            self.show("⏎ \(left)")
            if left > 0 { return }
            self.cancelEnter()
            guard self.sameWindow() else { return }
            if focusField { self.click(spots[2]) }                // Cursor zurück ins Feld
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.press(36) }   // Enter
        }
    }

    func cancelEnter() {
        guard countdown != nil else { return }
        countdown?.invalidate()
        countdown = nil
        show("🎙")
    }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
