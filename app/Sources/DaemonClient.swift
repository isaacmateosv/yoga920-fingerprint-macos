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
    case integrations = "Integrations & Security"
    case activity = "Activity & Diagnostics"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .overview: return "touchid"
        case .fingerprints: return "hand.raised.fingers.spread"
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
        outcome == "match" || outcome == "ok" || outcome == "enrolled" || outcome == "added" || outcome == "improved" || outcome == "renamed" || outcome == "saved"
    }

    var displayService: String {
        switch service {
        case "sudo": return "Terminal sudo"
        case "admin": return "Admin Dialog"
        case "lockscreen": return "Lock Screen"
        case "passwords", "coreauth": return "Passwords & Secure Prompts"
        case "touchfill": return "Touch Fill"
        case "verify": return "Sensor Test"
        case "password": return "Password Refresh"
        case "vault": return "Root Unlock Vault"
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
        case "saved": return "Unlock credential saved"
        case "cleared": return "Unlock credential cleared"
        case "skipped_unlocked": return "Skipped (already unlocked)"
        case "skipped_unsecure": return "Skipped (not a secure field)"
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
    private let stateLock = NSLock()
    private var fd: Int32 = -1
    private var cancelled = false

    func start(_ req: [String: Any], readTimeout: TimeInterval? = nil,
               onEvent: @escaping ([String: Any]) -> Void,
               done: @escaping ([String: Any]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = self.run(req, readTimeout: readTimeout) { ev in DispatchQueue.main.async { onEvent(ev) } }
            DispatchQueue.main.async { done(result) }
        }
    }

    func cancel() {
        stateLock.lock()
        cancelled = true
        let activeFd = fd
        stateLock.unlock()
        if activeFd >= 0 { shutdown(activeFd, SHUT_RDWR) }
    }

    private var isCancelled: Bool {
        stateLock.lock()
        let v = cancelled
        stateLock.unlock()
        return v
    }

    private func run(_ req: [String: Any], readTimeout: TimeInterval?, onEvent: ([String: Any]) -> Void) -> [String: Any] {
        let sock = socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { return ["ok": false, "error": "socket failed"] }

        var nosigpipe: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))

        if let tmo = readTimeout, tmo > 0 {
            let secs = Int(tmo)
            let usecs = Int32((tmo - Double(secs)) * 1_000_000)
            var tv = timeval(tv_sec: secs, tv_usec: usecs)
            setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        }

        stateLock.lock()
        if cancelled {
            stateLock.unlock()
            close(sock)
            return ["ok": false, "error": "cancelled"]
        }
        fd = sock
        stateLock.unlock()

        defer {
            stateLock.lock()
            fd = -1
            stateLock.unlock()
            close(sock)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            _ = socketPath.withCString { strlcpy(buf.baseAddress!.assumingMemoryBound(to: CChar.self), $0, buf.count) }
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(sock, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard ok else { return ["ok": false, "error": "daemon not running", "offline": true] }

        // Only trust a daemon running as root.
        var euid: uid_t = 1, egid: gid_t = 0
        guard getpeereid(sock, &euid, &egid) == 0, euid == 0 else {
            return ["ok": false, "error": "daemon socket is not owned by root"]
        }

        guard var data = try? JSONSerialization.data(withJSONObject: req) else { return ["ok": false] }
        data.append(0x0a)
        let wroteAll = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var off = 0
            while off < raw.count {
                let n = write(sock, base.advanced(by: off), raw.count - off)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                off += n
            }
            return true
        }
        data.resetBytes(in: 0..<data.count)
        guard wroteAll else { return ["ok": false, "error": "write failed"] }

        var pending = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while !isCancelled {
            let n = read(sock, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            pending.append(contentsOf: chunk[0..<n])
            while let nl = pending.firstIndex(of: 0x0a) {
                let line = pending.subdata(in: pending.startIndex..<nl)
                pending.removeSubrange(pending.startIndex...nl)
                guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                if obj["done"] as? Bool == true { return obj }
                onEvent(obj)
            }
        }
        return ["ok": false, "error": isCancelled ? "cancelled" : "connection closed"]
    }
}
