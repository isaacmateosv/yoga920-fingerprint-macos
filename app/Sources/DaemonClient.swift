// DaemonClient.swift — UNIX-socket JSON-lines client and data types for yogafpd.
import Foundation
import Darwin

let socketPath = "/var/run/yogafpd.sock"
let cliPath = "/usr/local/bin/yogafp"
let repoURL = URL(string: "https://github.com/isaacmateosv/yoga920-fingerprint-macos")!

enum Phase: Equatable {
    case idle, working, success, failure
}

enum SidebarSection: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case fingerprints = "Fingerprints"
    case vault = "Quick Vault"
    case integrations = "Integrations & Security"
    case activity = "Activity & Diagnostics"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .overview: return "touchid"
        case .fingerprints: return "hand.raised.fingers.spread"
        case .vault: return "key.fill"
        case .integrations: return "lock.shield"
        case .activity: return "clock.arrow.circlepath"
        }
    }
}

struct FingerDetail: Identifiable, Equatable {
    let name: String
    let guided: Int
    let learned: Int

    var id: String { name }
    var total: Int { guided + learned }
}

struct HistoryItem: Identifiable, Equatable {
    let id: String
    let timestamp: Date
    let service: String
    let outcome: String
    let finger: String?

    var isPositive: Bool {
        outcome == "match" || outcome == "ok" || outcome == "enrolled" || outcome == "added" || outcome == "improved" || outcome == "renamed"
    }

    var displayService: String {
        switch service {
        case "sudo": return "Terminal sudo"
        case "admin": return "Admin Dialog"
        case "verify": return "Sensor Test"
        case "password": return "Password Refresh"
        case "manage": return "YogaFP"
        default: return service
        }
    }

    var displayOutcome: String {
        switch outcome {
        case "match": return finger.map { "Matched · \($0)" } ?? "Matched"
        case "ok": return "Password verified"
        case "nomatch": return "Not recognized"
        case "timeout": return "Timed out"
        case "cancelled": return "Used password"
        case "locked": return "Locked (password required)"
        case "enrolled": return finger.map { "Enrolled \($0)" } ?? "Enrolled"
        case "added": return finger.map { "Added \($0)" } ?? "Added finger"
        case "improved": return finger.map { "Improved \($0)" } ?? "Added touches"
        case "renamed": return finger.map { "Renamed to \($0)" } ?? "Renamed"
        case "removed": return finger.map { "Removed \($0)" } ?? "Removed finger"
        case "deleted": return "Deleted all templates"
        default: return outcome
        }
    }
}

let regionOrder = ["center", "tip", "upper_right", "upper_left", "right", "left", "lower", "rot_cw", "rot_ccw"]
let regionTargets: [String: Int] = [
    "center": 4, "tip": 4, "upper_right": 5, "upper_left": 3,
    "right": 3, "left": 3, "lower": 3, "rot_cw": 3, "rot_ccw": 3
]

final class DaemonCall {
    private var fd: Int32 = -1
    private var cancelled = false

    func start(_ req: [String: Any], onEvent: @escaping ([String: Any]) -> Void,
               done: @escaping ([String: Any]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = self.run(req) { ev in DispatchQueue.main.async { onEvent(ev) } }
            DispatchQueue.main.async { done(result) }
        }
    }

    func cancel() {
        cancelled = true
        if fd >= 0 { shutdown(fd, SHUT_RDWR) }
    }

    private func run(_ req: [String: Any], onEvent: ([String: Any]) -> Void) -> [String: Any] {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return ["ok": false, "error": "socket failed"] }
        defer { close(fd); fd = -1 }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            _ = socketPath.withCString { strlcpy(buf.baseAddress!.assumingMemoryBound(to: CChar.self), $0, buf.count) }
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard ok else { return ["ok": false, "error": "daemon not running", "offline": true] }

        // Only trust a daemon running as root.
        var euid: uid_t = 1, egid: gid_t = 0
        guard getpeereid(fd, &euid, &egid) == 0, euid == 0 else {
            return ["ok": false, "error": "daemon socket is not owned by root"]
        }

        guard var data = try? JSONSerialization.data(withJSONObject: req) else { return ["ok": false] }
        data.append(0x0a)
        _ = data.withUnsafeBytes { write(fd, $0.baseAddress, data.count) }

        var pending = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while !cancelled {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            pending.append(contentsOf: chunk[0..<n])
            while let nl = pending.firstIndex(of: 0x0a) {
                let line = pending.subdata(in: pending.startIndex..<nl)
                pending.removeSubrange(pending.startIndex...nl)
                guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                if obj["done"] as? Bool == true { return obj }
                onEvent(obj)
            }
        }
        return ["ok": false, "error": cancelled ? "cancelled" : "connection closed"]
    }
}
