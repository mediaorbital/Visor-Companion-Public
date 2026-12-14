// First-connection guide. Shown on first launch (until "Don't show" is ticked), from the Setup guide button, and highlighted
// when no goggles have been seen for a while: most failed connections are a missing step here.

import AppKit

enum SetupGuide {
    static let assistantURL = URL(string: "https://www.dji.com/downloads/softwares/dji-assistant-2-consumer-drones-series")!
    static let seenKey = "setupGuideSeen"

    struct Step { let title: String; let body: String }
    static let steps: [Step] = [
        Step(title: "Update your goggles",
             body: "DJI Goggles 3 need firmware version 1600 or later. Update them with the DJI Fly app or DJI Assistant 2 first."),
        Step(title: "Install DJI Assistant 2",
             body: "Install DJI Assistant 2 (Consumer Drones Series) on this Mac once, so the goggles' USB drivers are in place. Quit Assistant before you connect: only one app can use the goggles at a time."),
        Step(title: "Turn on OTG mode",
             body: "Connect the goggles to this Mac with a USB-C data cable. If you do not use an OTG adapter, turn on OTG mode first: on the goggles, open the stock side menu (left), go to Settings › About, then scroll down 9 items (or up 5) to \"OTG Wired Connection to Computer\" and turn it on."),
        Step(title: "Give your Mac a moment",
             body: "After you plug in, macOS can take up to a minute to recognize the goggles. Leave the cable connected and wait until this window shows \"Goggles on USB: detected\". There is no need to unplug or restart."),
        Step(title: "Allow your browser to find Companion",
             body: "Open Live Management on visor.technology in Chrome, Brave or Edge (Safari cannot use Detect & Connect). When the browser asks to access devices on your local network, click Allow. Companion is only reachable from this Mac."),
    ]

    static var shouldShowAtLaunch: Bool { !UserDefaults.standard.bool(forKey: seenKey) }

    private static var open: NSWindow?

    /// Shows the guide in its own window, sized to its text, in front of `window`.
    static func present(on window: NSWindow) {
        if let open { open.makeKeyAndOrderFront(nil); return }
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 420), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "Setup guide"
        panel.isReleasedWhenClosed = false
        let heading = NSTextField(labelWithString: "Before you connect")
        heading.font = .systemFont(ofSize: 18, weight: .semibold)
        let intro = NSTextField(wrappingLabelWithString: "Check these steps. Most connection problems come from one of them.")
        intro.textColor = .secondaryLabelColor
        var rows: [NSView] = [heading, intro]
        for (index, step) in steps.enumerated() {
            let number = NSTextField(labelWithString: "\(index + 1)")
            number.font = .monospacedDigitSystemFont(ofSize: 15, weight: .bold)
            number.textColor = .controlAccentColor
            let title = NSTextField(labelWithString: step.title)
            title.font = .systemFont(ofSize: 13, weight: .semibold)
            let body = NSTextField(wrappingLabelWithString: step.body)
            body.font = .systemFont(ofSize: 12)
            body.textColor = .secondaryLabelColor
            body.preferredMaxLayoutWidth = 380
            let text = NSStackView(views: [title, body])
            text.orientation = .vertical; text.alignment = .leading; text.spacing = 2
            let row = NSStackView(views: [number, text])
            row.alignment = .top; row.spacing = 10
            number.widthAnchor.constraint(equalToConstant: 16).isActive = true
            rows.append(row)
        }
        let dontShow = NSButton(checkboxWithTitle: "Don't show this when Companion opens", target: nil, action: nil)
        dontShow.state = shouldShowAtLaunch ? .off : .on
        let assistant = NSButton(title: "Download DJI Assistant 2", target: nil, action: nil)
        let done = NSButton(title: "Got it", target: nil, action: nil)
        done.keyEquivalent = "\r"
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [assistant, spacer, done])
        rows += [dontShow, buttons]

        let column = NSStackView(views: rows)
        column.orientation = .vertical; column.alignment = .leading; column.spacing = 12
        column.setCustomSpacing(4, after: heading)
        column.setCustomSpacing(18, after: rows[rows.count - 3])
        column.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)
        column.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(column)
        panel.contentView = content
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            column.topAnchor.constraint(equalTo: content.topAnchor),
            column.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            column.widthAnchor.constraint(equalToConstant: 460),
            buttons.widthAnchor.constraint(equalTo: column.widthAnchor, constant: -48),
        ])

        let actions = GuideActions(panel: panel, parent: window, dontShow: dontShow)
        assistant.target = actions; assistant.action = #selector(GuideActions.openAssistant)
        done.target = actions; done.action = #selector(GuideActions.close)
        objc_setAssociatedObject(panel, &GuideActions.key, actions, .OBJC_ASSOCIATION_RETAIN)
        DiagnosticLog.shared.add("app", "setup guide shown")
        panel.layoutIfNeeded()
        panel.setContentSize(column.fittingSize)
        let frame = window.frame
        panel.setFrameTopLeftPoint(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.maxY - 20))
        open = panel
        panel.makeKeyAndOrderFront(nil)
    }
    fileprivate static func closed() { open = nil
    }
}

private final class GuideActions: NSObject {
    static var key = 0
    let panel: NSWindow, parent: NSWindow, dontShow: NSButton
    init(panel: NSWindow, parent: NSWindow, dontShow: NSButton) {
        self.panel = panel; self.parent = parent; self.dontShow = dontShow
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(windowClosed), name: NSWindow.willCloseNotification, object: panel)
    }
    @objc private func windowClosed() {
        UserDefaults.standard.set(dontShow.state == .on, forKey: SetupGuide.seenKey)
        SetupGuide.closed()
    }
    @objc func openAssistant() { NSWorkspace.shared.open(SetupGuide.assistantURL) }
    @objc func close() { panel.close() }
}
