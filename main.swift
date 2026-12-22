import AppKit
import AVFoundation

// ===== EINSTELLUNGEN =====
let hotkeyCode: UInt16 = 61          // rechte Option-Taste
let hotkeyMask: UInt = 0x40          // passendes Bit zur rechten Option-Taste
let holdSeconds = 0.4                // länger gehalten = Loslassen beendet
let language = "de"
let autoEnter = true
let enterDelay = 10                  // Sekunden bis Enter
// =========================

final class App: NSObject, NSApplicationDelegate {
    enum State { case idle, recording, busy }

    var state = State.idle
    var pressed = Date()
    var recorder: AVAudioRecorder?
    var countdown: Timer?
    var target: (pid: pid_t, window: AXUIElement?)?
    var monitor: Any?
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let wav = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("diktat.wav")

    func show(_ text: String) { item.button?.title = text }

    func applicationDidFinishLaunching(_ note: Notification) {
        let menu = NSMenu()
        menu.addItem(withTitle: "Diktat beenden", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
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
        guard event.keyCode == hotkeyCode else { return }
        if event.modifierFlags.rawValue & hotkeyMask != 0 {       // gedrückt
            if state == .idle { start() } else if state == .recording { stop() }
        } else if state == .recording && Date().timeIntervalSince(pressed) >= holdSeconds {
            stop()                                                // losgelassen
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
            if autoEnter { self.startCountdown() }
        }
    }

    func startCountdown() {
        var left = enterDelay
        show("⏎ \(left)")
        countdown = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            left -= 1
            self.show("⏎ \(left)")
            if left > 0 { return }
            if self.sameWindow() { self.press(36) }               // Enter
            self.cancelEnter()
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
