// Visor Companion for macOS: the native window around the shared relay.
// The relay and the status model are the Rust modules in src/, linked into this app through
// macos/runtime (see VisorRuntime.h). This file only draws what they report, like src/ui.rs
// does on Windows: same states, same wording, one process.

import AppKit

/// The website the relay connects to. Tests may point it at a local stand-in, but only at a
/// numeric loopback HTTP origin, the one plain-HTTP origin the relay itself accepts.
let websiteOrigin: String = {
    let production = "https://visor.technology"
    guard let test = ProcessInfo.processInfo.environment["VISOR_COMPANION_TEST_SERVER"] else { return production }
    let loopback = test.range(of: #"^http://127\.0\.0\.1:[0-9]{1,5}$"#, options: .regularExpression) != nil
    return loopback ? test : production
}()
let appName = "Visor Companion"
let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"

// MARK: - Relay

/// What the window shows, as reported by the shared status model (src/ui_state.rs).
struct Snapshot {
    var title = "Connecting", detail = "", code = "", expiry = "", indicator = "Not connected", phase = "waiting"
    var indicatorStyle = 0
    var showCode = true, showReconnect = false, reconnectEnabled = false, driverHelp = false
    var interruptionWarning = false, gogglesPresent = false, websiteConnected = false, paired = false
    var installing = false, finished = false

    init() {}
    init?(json: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any], object["title"] != nil else { return nil }
        func text(_ key: String) -> String { object[key] as? String ?? "" }
        func flag(_ key: String) -> Bool { object[key] as? Bool ?? false }
        title = text("title"); detail = text("detail"); code = text("code"); expiry = text("expiry")
        indicator = text("indicator"); phase = text("phase")
        indicatorStyle = (object["indicator_style"] as? NSNumber)?.intValue ?? 0
        showCode = flag("show_code"); showReconnect = flag("show_reconnect"); reconnectEnabled = flag("reconnect_enabled")
        driverHelp = flag("driver_help"); interruptionWarning = flag("interruption_warning")
        gogglesPresent = flag("goggles_present"); websiteConnected = flag("website_connected"); paired = flag("paired")
        installing = flag("installing"); finished = flag("finished")
    }
}

enum Relay {
    private static func read(_ call: (UnsafeMutablePointer<UInt8>, Int) -> Int) -> Data {
        var capacity = 4096
        while capacity <= 1 << 20 {
            var buffer = [UInt8](repeating: 0, count: capacity)
            let written = buffer.withUnsafeMutableBufferPointer { call($0.baseAddress!, capacity) }
            if written >= 0 { return Data(buffer.prefix(written)) }
            capacity = max(capacity * 2, -written)
        }
        return Data()
    }
    static func start(_ server: String) -> Bool {
        let bytes = Array(server.utf8)
        return bytes.withUnsafeBufferPointer { visor_mac_start($0.baseAddress, $0.count) } == 0
    }
    static func stop() { visor_mac_stop() }
    static func reconnect() { visor_mac_reconnect() }
    static func snapshot() -> Snapshot? { Snapshot(json: read { visor_mac_snapshot($0, $1) }) }
    static func takeLog() -> [String] {
        String(decoding: read { visor_mac_take_log($0, $1) }, as: UTF8.self).split(separator: "\n").map(String.init)
    }
    /// Read-only USB check; waits behind any USB operation in progress, so call it off the main thread.
    static func localWaiting(_ operation: Int32) -> String {
        String(decoding: read { visor_mac_local(operation, $0, $1) }, as: UTF8.self)
    }
    /// Read-only USB check for the exported log, bounded to 5 seconds: it waits behind any USB
    /// operation in progress, so it never runs on the main thread.
    static func local(_ operation: Int32) -> String {
        final class Result { let lock = NSLock(); var text: String? }
        let result = Result()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let text = String(decoding: read { visor_mac_local(operation, $0, $1) }, as: UTF8.self)
            result.lock.lock(); result.text = text; result.lock.unlock()
            done.signal()
        }
        guard done.wait(timeout: .now() + 5) == .success else { return "timed out (a USB operation is in progress)" }
        result.lock.lock(); defer { result.lock.unlock() }
        return result.text ?? ""
    }
}

/// The relay writes its per-command trace and errors to stderr (operation and outcome, never
/// payloads). An app opened from Finder has nowhere to send stderr, so the window keeps it in
/// the exportable log instead.
enum StandardErrorCapture {
    private static let pipe = Pipe()
    private static var partial = Data()
    static func install() {
        setenv("VISOR_COMPANION_TRACE", "1", 1)
        guard dup2(pipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO) >= 0 else { return }
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            DispatchQueue.main.async { consume(chunk) }
        }
    }
    private static func consume(_ chunk: Data) {
        partial.append(chunk)
        while let newline = partial.firstIndex(of: 0x0A) {
            let line = String(decoding: partial[partial.startIndex..<newline], as: UTF8.self)
            partial.removeSubrange(partial.startIndex...newline)
            if !line.isEmpty { DiagnosticLog.shared.add("relay", line.hasPrefix("TRACE ") ? String(line.dropFirst(6)) : line) }
        }
        if partial.count > 2048 { partial.removeAll() }
    }
}

// MARK: - Window

final class CompanionWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    private let titleLabel = NSTextField(labelWithString: "")
    private let bodyLabel = NSTextField(wrappingLabelWithString: "")
    private let indicatorDot = NSView()
    private let indicatorLabel = NSTextField(labelWithString: "")
    private let codeLabel = NSTextField(labelWithString: "")
    private let expiryLabel = NSTextField(labelWithString: "")
    private let usbLabel = NSTextField(labelWithString: "")
    /// Whether macOS lists the goggles on USB (read-only IORegistry scan, no device command).
    /// The relay only checks this at connection start; the Mac window keeps it current so users
    /// can see when their Mac has recognized the goggles, which can take a while.
    private var usbPresent: Bool?
    private var usbChecking = false
    private var usbCheckedAt = Date.distantPast
    private let copyButton = NSButton(title: "Copy code", target: nil, action: nil)
    private let reconnectButton = NSButton(title: "Reconnect", target: nil, action: nil)
    private let assistantButton = NSButton(title: "Download DJI Assistant 2", target: nil, action: nil)
    private let guideButton = NSButton(title: "Setup guide", target: nil, action: nil)
    private let websiteButton = NSButton(title: "Open website", target: nil, action: nil)
    private let quitButton = NSButton(title: "Quit", target: nil, action: nil)
    private let exportButton = NSButton(title: "Export log", target: nil, action: nil)
    private(set) var state = Snapshot()
    private var noGogglesSince: Date? = Date()
    private var quitting = false

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 340),
                          styleMask: [.titled, .closable, .miniaturizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = appName
        window.delegate = self
        window.isReleasedWhenClosed = false

        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        let name = NSTextField(labelWithString: appName)
        name.font = .systemFont(ofSize: 13, weight: .semibold)
        let version = NSTextField(labelWithString: "v\(appVersion) · \(websiteOrigin)")
        version.font = .systemFont(ofSize: 11)
        version.textColor = .secondaryLabelColor
        let nameStack = NSStackView(views: [name, version])
        nameStack.orientation = .vertical
        nameStack.alignment = .leading
        nameStack.spacing = 1
        indicatorDot.wantsLayer = true
        indicatorDot.layer?.cornerRadius = 4
        indicatorLabel.font = .systemFont(ofSize: 12, weight: .medium)
        let indicator = NSStackView(views: [indicatorDot, indicatorLabel])
        indicator.spacing = 6
        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [icon, nameStack, headerSpacer, indicator])
        header.spacing = 10

        titleLabel.font = .systemFont(ofSize: 20, weight: .semibold)
        bodyLabel.font = .systemFont(ofSize: 13)
        bodyLabel.textColor = .secondaryLabelColor
        bodyLabel.preferredMaxLayoutWidth = 412
        codeLabel.font = .monospacedSystemFont(ofSize: 26, weight: .semibold)
        codeLabel.isSelectable = true
        expiryLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        expiryLabel.textColor = .secondaryLabelColor

        for (button, action) in [(copyButton, #selector(copyCode)), (reconnectButton, #selector(reconnect)),
                                 (assistantButton, #selector(openAssistant)), (guideButton, #selector(showGuide)),
                                 (websiteButton, #selector(openWebsite)), (quitButton, #selector(requestQuit)),
                                 (exportButton, #selector(exportLog))] {
            button.target = self
            button.action = action
        }
        websiteButton.keyEquivalent = "\r"
        let actionRow = NSStackView(views: [copyButton, reconnectButton, assistantButton])
        actionRow.spacing = 8
        let spacer = NSView()
        let buttons = NSStackView(views: [guideButton, spacer, exportButton, quitButton, websiteButton])
        buttons.spacing = 8

        let codeStack = NSStackView(views: [codeLabel, expiryLabel])
        codeStack.orientation = .vertical
        codeStack.alignment = .leading
        codeStack.spacing = 2

        let filler = NSView()
        usbLabel.font = .systemFont(ofSize: 12, weight: .medium)
        let column = NSStackView(views: [header, titleLabel, bodyLabel, usbLabel, codeStack, actionRow, filler, buttons])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 12
        column.setCustomSpacing(18, after: header)
        column.setCustomSpacing(6, after: titleLabel)
        column.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)
        column.translatesAutoresizingMaskIntoConstraints = false
        filler.setContentHuggingPriority(.defaultLow, for: .vertical)
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let content = NSView()
        content.addSubview(column)
        window.contentView = content
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            column.topAnchor.constraint(equalTo: content.topAnchor),
            column.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            column.heightAnchor.constraint(greaterThanOrEqualToConstant: 340),
            icon.widthAnchor.constraint(equalToConstant: 36),
            icon.heightAnchor.constraint(equalToConstant: 36),
            indicatorDot.widthAnchor.constraint(equalToConstant: 8),
            indicatorDot.heightAnchor.constraint(equalToConstant: 8),
            header.widthAnchor.constraint(equalTo: column.widthAnchor, constant: -48),
            buttons.widthAnchor.constraint(equalTo: column.widthAnchor, constant: -48),
        ])
        render()
    }

    /// Called every 250 ms, like the Windows window's timer.
    func refresh() {
        for line in Relay.takeLog() { DiagnosticLog.shared.add("event", line) }
        guard let next = Relay.snapshot() else { return }
        if (next.title, next.indicator, next.detail) != (state.title, state.indicator, state.detail) {
            DiagnosticLog.shared.add("window", "\(next.title) | \(next.indicator) | \(next.detail)")
        }
        state = next
        checkUSB()
        let seen = usbPresent == true || state.gogglesPresent || state.paired
        if seen { noGogglesSince = nil } else if noGogglesSince == nil { noGogglesSince = Date() }
        render()
        if quitting && state.finished { NSApp.terminate(nil) }
    }

    private func checkUSB() {
        guard !usbChecking, Date().timeIntervalSince(usbCheckedAt) >= 2 else { return }
        usbChecking = true
        DispatchQueue.global(qos: .utility).async {
            let text = Relay.localWaiting(0)  // one at a time: the next starts after this returns
            let count = (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])?["count"] as? Int
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.usbChecking = false
                self.usbCheckedAt = Date()
                guard let count else { return }  // busy with a transfer: keep the last answer
                let present = count > 0
                if present != self.usbPresent { DiagnosticLog.shared.add("usb", present ? "goggles listed by macOS (\(count))" : "no goggles listed by macOS") }
                self.usbPresent = present
                self.render()
            }
        }
    }

    private func render() {
        switch usbPresent {
        case .some(true): usbLabel.stringValue = "● Goggles on USB: detected"; usbLabel.textColor = .systemGreen
        case .some(false): usbLabel.stringValue = "○ Goggles on USB: not detected yet"; usbLabel.textColor = .secondaryLabelColor
        case .none: usbLabel.stringValue = "○ Goggles on USB: checking…"; usbLabel.textColor = .secondaryLabelColor
        }
        titleLabel.stringValue = state.title
        bodyLabel.stringValue = state.detail
        codeLabel.stringValue = state.code.isEmpty ? "—" : state.code
        expiryLabel.stringValue = state.expiry
        codeLabel.isHidden = !state.showCode
        copyButton.isHidden = !state.showCode
        copyButton.isEnabled = !state.code.isEmpty
        reconnectButton.isHidden = !state.showReconnect
        reconnectButton.isEnabled = state.reconnectEnabled
        assistantButton.isHidden = !state.driverHelp
        indicatorLabel.stringValue = state.indicator
        // Same independent bits as Windows: 1 website paired, 2 goggles on USB, 4 Visor known.
        let style = state.indicatorStyle
        let color: NSColor = style & 4 != 0 ? .systemGreen : style & 1 != 0 ? .systemBlue : style & 2 != 0 ? .systemOrange : .systemGray
        indicatorDot.layer?.backgroundColor = color.cgColor
        // Nudge towards the guide when the Mac has not seen goggles for a while.
        let waiting = noGogglesSince.map { Date().timeIntervalSince($0) > 45 } ?? false
        guideButton.title = waiting && !state.showReconnect ? "Goggles not found? Setup guide" : "Setup guide"
        guideButton.bezelColor = waiting ? .controlAccentColor : nil
    }

    @objc func exportLog() {
        let panel = NSSavePanel()
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd-HHmm"
        panel.nameFieldStringValue = "Visor-Companion-log-\(stamp.string(from: Date())).txt"
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.message = "The log has no pairing codes, passwords or file contents. Send it to support."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let report = DiagnosticReport(state: state).text()
        do {
            try report.write(to: url, atomically: true, encoding: .utf8)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc private func copyCode() {
        guard !state.code.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(state.code, forType: .string)
    }
    @objc private func reconnect() { Relay.reconnect(); refresh() }
    @objc private func openAssistant() { NSWorkspace.shared.open(SetupGuide.assistantURL) }
    @objc func showGuide() { SetupGuide.present(on: window) }
    @objc private func openWebsite() { if let url = URL(string: websiteOrigin) { NSWorkspace.shared.open(url) } }

    @objc func requestQuit() { if confirmClose() { beginQuit() } }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if confirmClose() { beginQuit() }
        return false
    }
    /// Disconnects safely first, like Windows; quits once the relay reports it has stopped.
    private func beginQuit() {
        guard !quitting else { return }
        quitting = true
        DiagnosticLog.shared.add("app", "quit requested")
        Relay.stop()
        refresh()
        // Never hang on quit: a stuck USB transfer cannot keep the app open.
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { NSApp.terminate(nil) }
    }
    private func confirmClose() -> Bool {
        if !state.interruptionWarning || quitting { return true }
        let alert = NSAlert()
        alert.messageText = "Close companion"
        alert.informativeText = "Closing disconnects the website. If an installation is running, keep USB and power connected and wait for its result.\n\nClose the companion now?"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Close")
        return alert.runModal() == .alertSecondButtonReturn
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var companion: CompanionWindow!
    private var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        companion = CompanionWindow()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Setup Guide…", action: #selector(CompanionWindow.showGuide), keyEquivalent: "").target = companion
        appMenu.addItem(withTitle: "Export Log…", action: #selector(CompanionWindow.exportLog), keyEquivalent: "e").target = companion
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit \(appName)", action: #selector(CompanionWindow.requestQuit), keyEquivalent: "q").target = companion
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        let mainMenu = NSMenu()
        for submenu in [appMenu, editMenu] {
            let item = NSMenuItem()
            item.submenu = submenu
            mainMenu.addItem(item)
        }
        NSApp.mainMenu = mainMenu
        companion.window.center()
        companion.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        DiagnosticLog.shared.add("app", "Visor Companion \(appVersion) started, website \(websiteOrigin)")
        if !Relay.start(websiteOrigin) { DiagnosticLog.shared.add("app", "relay could not start") }
        companion.refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.companion.refresh() }
        if SetupGuide.shouldShowAtLaunch { companion.showGuide() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

func print(error text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "--help":
    print("\(appName) \(appVersion)\nRun this app to connect your goggles to \(websiteOrigin).")
    exit(0)
case "--version":
    print("\(appName) \(appVersion)")
    exit(0)
case "--events":
    // Developer mode, no window: run the relay and print each window state until it stops,
    // or for VISOR_COMPANION_TEST_SECONDS seconds, then disconnect safely.
    setvbuf(stdout, nil, _IOLBF, 0)
    let seconds = Double(ProcessInfo.processInfo.environment["VISOR_COMPANION_TEST_SECONDS"] ?? "") ?? .infinity
    guard Relay.start(websiteOrigin) else { print(error: "relay could not start"); exit(1) }
    let end = Date().addingTimeInterval(seconds)
    var last = ""
    var stopping = false
    while true {
        for line in Relay.takeLog() { print("EVENT\t\(line)") }
        guard let state = Relay.snapshot() else { exit(1) }
        let line = "STATE\t\(state.title)\t\(state.indicator)\t\(state.detail)"
        if line != last { print(line); last = line }
        if state.finished { print("EXIT"); exit(0) }
        if !stopping && Date() >= end { stopping = true; Relay.stop() }
        usleep(250_000)
    }
case .some(let other) where other.hasPrefix("-"):
    print(error: "Unsupported argument")
    exit(2)
default:
    break
}

let app = NSApplication.shared
let bundleID = Bundle.main.bundleIdentifier ?? ""
if !bundleID.isEmpty && NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).count > 1 {
    let alert = NSAlert()
    alert.messageText = appName
    alert.informativeText = "Visor Companion is already running. Check the Dock for its window."
    alert.runModal()
    exit(0)
}
StandardErrorCapture.install()
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
