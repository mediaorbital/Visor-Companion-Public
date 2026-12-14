// Diagnostic log for support: a bounded in-memory timeline plus checks taken at export time.
// Never records pairing codes, relay tokens, file contents or the list of running programs.
// Nothing is written to disk or sent anywhere unless the user exports it.

import AppKit
import Darwin

final class DiagnosticLog {
    static let shared = DiagnosticLog()
    private let limit = 4000
    private let lineLimit = 400
    private var lines: [String] = []
    private let queue = DispatchQueue(label: "visor.companion.log")
    private let clock: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return format
    }()

    func add(_ source: String, _ text: String) {
        let stamp = clock.string(from: Date())
        let clean = String(text.prefix(lineLimit)).replacingOccurrences(of: "\n", with: " ")
        queue.sync {
            lines.append("\(stamp)  \(source.padding(toLength: 7, withPad: " ", startingAt: 0)) \(clean)")
            if lines.count > limit { lines.removeFirst(lines.count - limit) }
        }
    }

    func timeline() -> [String] { queue.sync { lines } }
}

/// Checks taken when the log is exported. All of them only read: nothing is sent to the goggles.
enum DiagnosticChecks {
    static func systemString(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var value = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return "unknown" }
        return String(cString: value)
    }

    static func runningUnderRosetta() -> Bool {
        var translated: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0 && translated == 1
    }

    /// Whether the website's Detect & Connect can reach the companion: a TCP connect only.
    static func discoveryPortOpen() -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(17843).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    /// Known apps that also open the goggles' USB. Only these names are checked, only when the
    /// user exports the log, and only matches are reported.
    static func conflictingApps() -> [String] {
        let known = ["SP DroneFeed", "DJI Assistant", "Visor PC Sim", "DJI Fly"]
        let names = NSWorkspace.shared.runningApplications.compactMap(\.localizedName)
        return known.filter { name in names.contains { $0.localizedCaseInsensitiveContains(name) } }
    }
}

struct DiagnosticReport {
    let state: Snapshot

    func text() -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info["CFBundleVersion"] as? String ?? "?"
        let apps = DiagnosticChecks.conflictingApps()
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime])
        var out: [String] = [
            "Visor Companion for Mac - diagnostic log",
            "Generated:  \(stamp)",
            "App:        \(version) (build \(build))",
            "macOS:      \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "Mac:        \(DiagnosticChecks.systemString("hw.machine"))"
                + (DiagnosticChecks.runningUnderRosetta() ? ", running under Rosetta" : ""),
            "Website:    \(websiteOrigin)",
            "",
            "-- Checks at export time (read-only; nothing is sent to the goggles)",
            "Goggles on USB:           \(Relay.local(0))",
            "USB diagnostics:          \(Relay.local(1))",
            "Detect & Connect port:    \(DiagnosticChecks.discoveryPortOpen() ? "open" : "closed") (127.0.0.1:17843)",
            "Apps using goggles' USB:  \(apps.isEmpty ? "none of the known ones" : apps.joined(separator: ", "))",
            "Window:                   \(state.title) | \(state.indicator) | \(state.detail)",
            "",
            "-- Timeline (window states, relay events, relay commands and errors)",
        ]
        out += DiagnosticLog.shared.timeline()
        return out.joined(separator: "\n") + "\n"
    }
}
