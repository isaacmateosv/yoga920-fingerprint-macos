// AppModel.swift — Event-driven state & daemon actions for YogaFP (zero background polling).
import SwiftUI
import AppKit
import ServiceManagement
import Carbon.HIToolbox

enum ActiveSheet: Identifiable, Equatable {
    case enroll(fingerName: String, isAdditional: Bool)
    case improve(fingerName: String)
    case remove(fingerName: String)
    case rename(oldName: String, newName: String)
    case deleteAll

    var id: String {
        switch self {
        case .enroll(let n, let add): return "enroll-\(add)-\(n)"
        case .improve(let n): return "improve-\(n)"
        case .remove(let n): return "remove-\(n)"
        case .rename(let o, let n): return "rename-\(o)-\(n)"
        case .deleteAll: return "deleteAll"
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    // Daemon & sensor state
    @Published var online = false
    @Published var daemonVersion = ""
    @Published var sensorPresent = false
    @Published var sensorReady = false
    @Published var enrolled = false
    @Published var fingers: [String] = []
    @Published var fingerDetails: [FingerDetail] = []
    @Published var maxFingers = 3
    @Published var threshold = 12
    @Published var method = "best"
    @Published var thresholdMin: [String: Int] = ["best": 12, "mosaic": 7]
    @Published var passwordNeeded: String? = nil
    @Published var passwordAgeSeconds: Int? = nil
    @Published var passwordMaxAgeSeconds = 48 * 3600
    @Published var failedAttempts = 0
    @Published var failMax = 5
    @Published var lockoutRemaining = 0
    @Published var history: [HistoryItem] = []

    // System integration state
    @Published var sudoEnabled = false
    @Published var adminEnabled = false
    @Published var hasUnlockCred = false
    @Published var vhidInstalled = false
    @Published var vhidReady = false
    @Published var vhidReason = "not_installed"
    @Published var loginItemEnabled = false
    @Published var startInMenuBar: Bool {
        didSet { UserDefaults.standard.set(startInMenuBar, forKey: "startInMenuBar") }
    }
    @Published var keepInMenuBar: Bool {
        didSet { UserDefaults.standard.set(keepInMenuBar, forKey: "keepInMenuBar") }
    }
    @Published var setupBusy = false
    @Published var setupLog = ""

    // Navigation & active sheets
    @Published var selectedSection: SidebarSection = .overview
    @Published var activeSheet: ActiveSheet? = nil

    // Inline test pad state (Overview tab)
    @Published var testPhase: Phase = .idle
    @Published var testMessage = "Touch the sensor anytime to verify your fingerprint"
    @Published var testMatchedFinger: String? = nil

    // Sheet operation progress state (Enroll / Improve / Rename / Remove / Delete)
    @Published var opTitle = ""
    @Published var opMessage = ""
    @Published var opProgress: Double = 0
    @Published var regionDone: [String: Int] = [:]
    @Published var currentRegion: String? = nil
    @Published var opPhase: Phase = .idle
    @Published var pieces: Int? = nil

    // Live PAM authentication HUD (sudo)
    @Published var authService: String? = nil
    @Published var authMessage = ""
    @Published var authMatchedFinger: String? = nil
    @Published var authPhase: Phase = .idle

    // On-demand Spotlight-style Touch Fill pill, Passwords Auto-Unlock, & Lock Screen Unlock
    let touchFill = TouchFillController()
    let secureAutoUnlock = SecureAutoUnlockController()
    let lockScreen = LockScreenController()

    private var activeCall: DaemonCall?
    private var watcher: DaemonCall?
    private var watchReconnectWork: DispatchWorkItem?
    private var wakeObserver: NSObjectProtocol?
    private var authGeneration: UInt64 = 0
    private var authId: Int? = nil
    private var authStartedAt: Date? = nil
    private var authHideWork: DispatchWorkItem?
    private var authWatchdogTimer: DispatchSourceTimer?
    private var authActivity: NSObjectProtocol?

    init() {
        if UserDefaults.standard.object(forKey: "startInMenuBar") == nil {
            UserDefaults.standard.set(true, forKey: "startInMenuBar")
        }
        self.startInMenuBar = UserDefaults.standard.bool(forKey: "startInMenuBar")
        if UserDefaults.standard.object(forKey: "keepInMenuBar") == nil {
            UserDefaults.standard.set(true, forKey: "keepInMenuBar")
        }
        self.keepInMenuBar = UserDefaults.standard.bool(forKey: "keepInMenuBar")
        touchFill.appModel = self
        secureAutoUnlock.appModel = self
        lockScreen.appModel = self
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.dismissAuthHUD()
                self.secureAutoUnlock.cancel(markDismissed: false)
                self.refresh(checkIntegrations: false)
                self.startWatching()
            }
        }
        refresh(checkIntegrations: true)
        startWatching()
    }

    var statusLine: String {
        if !online { return "Service Offline" }
        if !sensorReady { return sensorPresent ? "Sensor Initializing" : "Sensor Not Found" }
        if !enrolled { return "No Fingerprint Enrolled" }
        if lockoutRemaining > 0 { return "Locked (\(lockoutRemaining)s)" }
        return passwordNeeded == nil ? "Ready" : "Password Refresh Needed"
    }

    var statusColor: Color {
        if !online || !sensorReady { return .orange }
        if !enrolled { return .secondary }
        if lockoutRemaining > 0 || passwordNeeded != nil { return .orange }
        return .green
    }

    var menuBarSymbol: String {
        if authPhase == .working || testPhase == .working || opPhase == .working { return "touchid" }
        if authPhase == .success || testPhase == .success { return "checkmark.circle" }
        if !online || !sensorReady { return "exclamationmark.triangle" }
        return "touchid"
    }

    var passwordWindowFraction: Double {
        guard let age = passwordAgeSeconds, passwordMaxAgeSeconds > 0 else { return 0 }
        return max(0, min(1, 1.0 - Double(age) / Double(passwordMaxAgeSeconds)))
    }

    var passwordRemainingText: String {
        if let reason = passwordNeeded { return reason }
        guard let age = passwordAgeSeconds else { return "Active" }
        let rem = max(0, passwordMaxAgeSeconds - age)
        let hrs = rem / 3600
        let mins = (rem % 3600) / 60
        if hrs >= 1 { return "\(hrs)h \(mins)m remaining before password refresh" }
        return "\(mins)m remaining before password refresh"
    }

    // MARK: - Refresh (event-driven, zero polling)

    func refresh(checkIntegrations: Bool = false) {
        sudoEnabled = (try? String(contentsOfFile: "/etc/pam.d/sudo_local", encoding: .utf8))?
            .contains("pam_yogafp.so") ?? false
        loginItemEnabled = SMAppService.mainApp.status == .enabled
        touchFill.refreshStatus()

        if checkIntegrations {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let on = AppModel.shell("/usr/bin/security", ["authorizationdb", "read", "system.privilege.admin"])
                    .contains("YogaFPAuth:")
                DispatchQueue.main.async { self?.adminEnabled = on }
            }
        }

        DaemonCall().start(["op": "status"], readTimeout: 5.0, onEvent: { _ in }) { [weak self] r in
            guard let self else { return }
            self.online = r["offline"] as? Bool != true && r["ok"] as? Bool == true
            self.daemonVersion = r["version"] as? String ?? ""
            self.sensorPresent = r["sensor_present"] as? Bool ?? false
            self.sensorReady = r["sensor_ready"] as? Bool ?? false
            self.enrolled = r["enrolled"] as? Bool ?? false
            self.fingers = r["fingers"] as? [String] ?? []
            self.maxFingers = r["max_fingers"] as? Int ?? 3
            self.threshold = r["threshold"] as? Int ?? 12
            self.method = r["method"] as? String ?? "best"
            if let tmin = r["threshold_min"] as? [String: Int] { self.thresholdMin = tmin }
            self.passwordNeeded = r["password_needed"] as? String
            self.passwordAgeSeconds = r["password_age_s"] as? Int
            self.passwordMaxAgeSeconds = r["password_max_age_s"] as? Int ?? (48 * 3600)
            self.failedAttempts = r["failed_attempts"] as? Int ?? 0
            self.failMax = r["fail_max"] as? Int ?? 5
            self.lockoutRemaining = r["lockout_remaining_s"] as? Int ?? 0
            self.hasUnlockCred = r["has_unlock_cred"] as? Bool ?? false
            self.vhidInstalled = r["vhid_installed"] as? Bool ?? false
            self.vhidReady = r["vhid_ready"] as? Bool ?? false
            self.vhidReason = r["vhid_reason"] as? String ?? "not_installed"
            self.secureAutoUnlock.evaluateCurrentIfNeeded()

            if let rawDetails = r["finger_details"] as? [[String: Any]] {
                self.fingerDetails = rawDetails.compactMap { d in
                    guard let name = d["name"] as? String else { return nil }
                    return FingerDetail(name: name, guided: d["guided"] as? Int ?? 0, learned: d["learned"] as? Int ?? 0)
                }
            } else {
                self.fingerDetails = self.fingers.map { FingerDetail(name: $0, guided: 0, learned: 0) }
            }

            if let rawHist = r["history"] as? [[String: Any]] {
                self.history = rawHist.enumerated().compactMap { idx, h in
                    guard let ts = h["ts"] as? Int,
                          let svc = h["service"] as? String,
                          let out = h["outcome"] as? String else { return nil }
                    return HistoryItem(
                        id: "\(ts)-\(idx)-\(svc)-\(out)",
                        timestamp: Date(timeIntervalSince1970: TimeInterval(ts)),
                        service: svc,
                        outcome: out,
                        finger: h["finger"] as? String
                    )
                }
            }
        }
    }

    // MARK: - Daemon event stream

    func startWatching() {
        watchReconnectWork?.cancel()
        watchReconnectWork = nil
        watcher?.cancel()
        let w = DaemonCall()
        watcher = w
        w.start(["op": "watch"], onEvent: { [weak self] ev in
            guard let self, self.watcher === w else { return }
            self.handleWatchEvent(ev)
        }) { [weak self] _ in
            guard let self, self.watcher === w else { return }
            // Daemon stopped or stream dropped: never leave a stale HUD on screen.
            self.dismissAuthHUD()
            let retry = DispatchWorkItem { [weak self] in self?.startWatching() }
            self.watchReconnectWork = retry
            DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: retry)
        }
    }

    private func beginAuthActivity() {
        if authActivity == nil {
            authActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "Active Touch ID authentication HUD"
            )
        }
    }

    private func endAuthActivity() {
        if let act = authActivity {
            ProcessInfo.processInfo.endActivity(act)
            authActivity = nil
        }
    }

    private func stopAuthWatchdog() {
        authWatchdogTimer?.cancel()
        authWatchdogTimer = nil
    }

    /// Lightweight self-healing watchdog: runs ONLY while the sudo HUD is actively visible (zero idle polling).
    /// Guarantees the HUD can never stay frozen on screen if a stream event is missed or the daemon restarts.
    private func startAuthWatchdog(generation: UInt64, expectedId: Int?) {
        stopAuthWatchdog()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1.5, repeating: 1.5, leeway: .milliseconds(150))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard self.authGeneration == generation,
                  self.authPhase == .working,
                  AuthPanel.isVisible else {
                self.stopAuthWatchdog()
                return
            }
            if let started = self.authStartedAt, Date().timeIntervalSince(started) > 45.0 {
                self.dismissAuthHUD()
                return
            }
            DaemonCall().start(["op": "status"], readTimeout: 2.0, onEvent: { _ in }) { [weak self] r in
                guard let self,
                      self.authGeneration == generation,
                      self.authPhase == .working else { return }
                let ok = r["offline"] as? Bool != true && r["ok"] as? Bool == true
                let active = r["auth_active"] as? Bool ?? false
                let liveId = r["auth_id"] as? Int
                let idMismatch = expectedId != nil && liveId != expectedId
                if !ok || !active || idMismatch {
                    self.dismissAuthHUD()
                    self.refresh(checkIntegrations: false)
                }
            }
        }
        authWatchdogTimer = timer
        timer.resume()
    }

    private func scheduleAuthHide(after delay: TimeInterval, generation: UInt64) {
        authHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.authGeneration == generation else { return }
            self.dismissAuthHUD()
        }
        authHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func dismissAuthHUD() {
        authHideWork?.cancel()
        authHideWork = nil
        stopAuthWatchdog()
        endAuthActivity()
        AuthPanel.hide()
        authService = nil
        authMatchedFinger = nil
        authId = nil
        authStartedAt = nil
        authPhase = .idle
    }

    private func handleWatchEvent(_ ev: [String: Any]) {
        let kind = ev["event"] as? String ?? ""
        if kind == "status_changed" {
            refresh(checkIntegrations: false)
            return
        }
        guard let svc = ev["auth"] as? String else { return }
        let evId = ev["auth_id"] as? Int
        if kind != "auth_start", let curId = authId, let evId, evId != curId {
            return
        }
        switch kind {
        case "auth_start":
            authHideWork?.cancel()
            authHideWork = nil
            authGeneration &+= 1
            let gen = authGeneration
            authId = evId
            authStartedAt = Date()
            if touchFill.phase != .idle { touchFill.cancel() }
            if secureAutoUnlock.isArmed { secureAutoUnlock.cancel(markDismissed: false) }
            lockScreen.cancel()
            beginAuthActivity()
            authService = svc
            authMatchedFinger = nil
            authPhase = .working
            authMessage = "Touch the fingerprint sensor"
            if !lockScreen.isScreenLocked {
                AuthPanel.show(self)
            }
            startAuthWatchdog(generation: gen, expectedId: evId)
        case "lift":
            authMessage = (ev["msg"] as? String) ?? "Lift your finger"
            AuthPanel.update(self)
        case "place":
            authMessage = "Touch the fingerprint sensor"
            AuthPanel.update(self)
        case "nomatch", "partial":
            authMessage = (ev["msg"] as? String) ?? "Try again"
            AuthPanel.update(self)
        case "matched":
            stopAuthWatchdog()
            authPhase = .success
            authMatchedFinger = ev["finger"] as? String
            authMessage = authMatchedFinger.map { "Recognized · \($0)" } ?? "Recognized"
            AuthPanel.update(self)
        case "auth_end":
            stopAuthWatchdog()
            let r = ev["result"] as? String ?? ""
            if r == "match" {
                authPhase = .success
                let f = (ev["finger"] as? String) ?? authMatchedFinger
                authMessage = f.map { "Recognized · \($0)" } ?? "Recognized"
            } else if r == "cancelled" {
                authPhase = .idle
                authMessage = "Using password"
            } else {
                authPhase = .failure
                authMessage = r == "timeout" ? "Timed out — use your password" : "Not recognized — use your password"
            }
            AuthPanel.update(self)
            refresh(checkIntegrations: false)
            let delay: TimeInterval = (r == "match") ? 0.65 : (r == "cancelled" ? 0.18 : 1.4)
            scheduleAuthHide(after: delay, generation: authGeneration)
        default:
            break
        }
    }

    func usePassword() {
        let gen = authGeneration
        authMessage = "Using password"
        AuthPanel.update(self)
        DaemonCall().start(["op": "cancel_auth"], readTimeout: 2.0, onEvent: { _ in }) { [weak self] r in
            guard let self, self.authGeneration == gen else { return }
            if r["cancelled"] as? Bool != true {
                self.dismissAuthHUD()
            } else {
                self.scheduleAuthHide(after: 1.5, generation: gen)
            }
        }
    }

    // MARK: - Inline Touch Test (Overview)

    func runInlineTest() {
        guard online && sensorReady && enrolled else { return }
        if touchFill.phase != .idle { touchFill.cancel() }
        if secureAutoUnlock.isArmed { secureAutoUnlock.cancel(markDismissed: false) }
        lockScreen.cancel()
        cancelOperation()
        testPhase = .working
        testMatchedFinger = nil
        testMessage = "Touch the fingerprint sensor…"
        let c = DaemonCall()
        activeCall = c
        c.start(["op": "verify", "tries": 3], onEvent: { [weak self] ev in
            guard let self else { return }
            switch ev["event"] as? String {
            case "place": self.testMessage = "Touch the fingerprint sensor…"
            case "lift": self.testMessage = (ev["msg"] as? String) ?? "Lift your finger"
            case "nomatch", "partial": self.testMessage = (ev["msg"] as? String) ?? "Not recognized — try again"
            case "matched":
                self.testPhase = .success
                self.testMatchedFinger = ev["finger"] as? String
                self.testMessage = self.testMatchedFinger.map { "Matched · \($0)" } ?? "Fingerprint recognized"
            default: break
            }
        }) { [weak self] r in
            guard let self else { return }
            self.activeCall = nil
            if r["ok"] as? Bool == true, r["match"] as? Bool == true {
                self.testPhase = .success
                let f = (r["finger"] as? String) ?? self.testMatchedFinger
                self.testMatchedFinger = f
                self.testMessage = f.map { "Matched · \($0)" } ?? "Fingerprint recognized"
            } else {
                self.testPhase = .failure
                self.testMessage = (r["error"] as? String)
                    ?? (r["reason"] as? String).map { $0 == "timeout" ? "Timed out — click to test again" : "Not recognized (\($0))" }
                    ?? "Test failed"
            }
            self.refresh(checkIntegrations: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                if self?.testPhase != .working {
                    self?.testPhase = .idle
                    self?.testMessage = "Touch the sensor anytime to verify your fingerprint"
                }
            }
        }
    }

    // MARK: - Sheet Fingerprint Management

    private func beginOp(_ title: String, initialMessage: String = "Keep your finger off the sensor") {
        if touchFill.phase != .idle { touchFill.cancel() }
        if secureAutoUnlock.isArmed { secureAutoUnlock.cancel(markDismissed: false) }
        lockScreen.cancel()
        cancelOperation()
        opTitle = title
        opMessage = initialMessage
        opProgress = 0
        regionDone = [:]
        currentRegion = nil
        opPhase = .working
        pieces = nil
    }

    private func handleOpEvent(_ ev: [String: Any]) {
        if let m = ev["msg"] as? String { opMessage = m }
        if let p = ev["progress"] as? Double { opProgress = p }
        switch ev["event"] as? String {
        case "place":
            currentRegion = ev["region"] as? String
        case "accepted":
            if let r = ev["region"] as? String { regionDone[r, default: 0] += 1 }
            pieces = ev["pieces"] as? Int
            opMessage = "Good — lift your finger"
        case "matched":
            opMessage = "Confirmed — keep going"
        default:
            break
        }
    }

    private func finishOp(_ r: [String: Any], success: String) {
        activeCall = nil
        if r["ok"] as? Bool == true {
            opPhase = .success
            opMessage = success
            opProgress = 1
        } else {
            opPhase = .failure
            opMessage = (r["error"] as? String) ?? "Operation failed"
        }
        refresh(checkIntegrations: false)
    }

    func startEnrollment(fingerName: String, isAdditional: Bool) {
        let clean = fingerName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = clean.isEmpty ? "Finger 1" : clean
        beginOp(isAdditional ? "Add Fingerprint: \(name)" : "Enroll Fingerprint: \(name)")

        if !enrolled {
            let uid = getuid()
            let script = "do shell script \"\(cliPath) grant-enroll --uid \(uid)\" with administrator privileges " +
                         "with prompt \"YogaFP needs an administrator to enroll your first fingerprint.\""
            var err: NSDictionary?
            NSAppleScript(source: script)?.executeAndReturnError(&err)
            if err != nil {
                opPhase = .failure
                opMessage = "Administrator approval was cancelled"
                return
            }
        } else {
            opMessage = "Confirm with an already-enrolled finger first"
        }

        let c = DaemonCall()
        activeCall = c
        let req: [String: Any] = isAdditional
            ? ["op": "add_finger", "finger": name]
            : ["op": "enroll", "finger": name]
        c.start(req, onEvent: handleOpEvent) { [weak self] r in
            self?.finishOp(r, success: "\(name) is ready to use")
        }
    }

    func startImprove(fingerName: String) {
        beginOp("Improve Recognition: \(fingerName)",
                initialMessage: "Confirm with an enrolled finger, then touch the missed area 5 times")
        let c = DaemonCall()
        activeCall = c
        c.start(["op": "add", "finger": fingerName, "count": 5], onEvent: handleOpEvent) { [weak self] r in
            self?.finishOp(r, success: "Added 5 extra touches to \(fingerName)")
        }
    }

    func startRename(oldName: String, newName: String) {
        let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        beginOp("Rename \"\(oldName)\" → \"\(clean)\"",
                initialMessage: "Confirm with an enrolled finger")
        let c = DaemonCall()
        activeCall = c
        c.start(["op": "rename_finger", "finger": oldName, "new_name": clean], onEvent: handleOpEvent) { [weak self] r in
            self?.finishOp(r, success: "Renamed to \(clean)")
        }
    }

    func startRemove(fingerName: String) {
        beginOp("Remove \"\(fingerName)\"", initialMessage: "Confirm with an enrolled finger")
        let c = DaemonCall()
        activeCall = c
        c.start(["op": "remove_finger", "finger": fingerName], onEvent: handleOpEvent) { [weak self] r in
            self?.finishOp(r, success: "Removed \(fingerName)")
        }
    }

    func startDeleteAll() {
        beginOp("Delete All Fingerprint Data", initialMessage: "Confirm with an enrolled finger")
        let c = DaemonCall()
        activeCall = c
        c.start(["op": "delete"], onEvent: handleOpEvent) { [weak self] r in
            self?.finishOp(r, success: "All enrolled fingerprint data deleted")
        }
    }

    func cancelOperation() {
        activeCall?.cancel()
        activeCall = nil
        if opPhase == .working { opPhase = .idle; opMessage = "Cancelled" }
        if testPhase == .working { testPhase = .idle; testMessage = "Touch the sensor anytime to verify your fingerprint" }
    }

    // MARK: - Admin & System Integrations

    nonisolated static func shell(_ path: String, _ args: [String]) -> String { run(path, args).out }

    nonisolated static func run(_ path: String, _ args: [String]) -> (out: String, ok: Bool) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { return ("", false) }
        let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        return (String(data: d, encoding: .utf8) ?? "", p.terminationStatus == 0)
    }

    func runRootCommand(_ command: String, prompt: String, then: ((Bool) -> Void)? = nil) {
        guard !setupBusy else { return }
        let args = ["-e", "on run argv", "-e",
                    "do shell script (item 1 of argv) with administrator privileges with prompt (item 2 of argv)",
                    "-e", "end run", command, "YogaFP: \(prompt)"]
        setupBusy = true
        setupLog += "\n\(prompt)…\n"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = AppModel.run("/usr/bin/osascript", args)
            DispatchQueue.main.async {
                guard let self else { return }
                self.setupBusy = false
                let clean = r.out.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
                self.setupLog += clean.isEmpty ? (r.ok ? "done\n" : "cancelled\n") : clean
                self.refresh(checkIntegrations: true)
                then?(r.ok)
            }
        }
    }

    func runAdminHelper(_ steps: [String], title: String, then: ((Bool) -> Void)? = nil) {
        let helper = "/usr/local/libexec/yoga-fp/yogafp-admin.sh"
        let user = NSUserName().filter { $0.isLetter || $0.isNumber || "._-".contains($0) }
        let cmd = steps.map { "\(helper) \($0) --user \(user)" }.joined(separator: " && ") + " 2>&1"
        runRootCommand(cmd, prompt: title, then: then)
    }

    func reconnectSensor() {
        runRootCommand("\(cliPath) setup 2>&1", prompt: "Reconnecting fingerprint sensor")
    }

    func applyMatchingConfig(newMethod: String, newThreshold: Int) {
        guard newMethod == "best" || newMethod == "mosaic" else { return }
        let minVal = thresholdMin[newMethod] ?? 12
        let clamped = max(minVal, min(60, newThreshold))
        runRootCommand("\(cliPath) set-method \(newMethod) \(clamped) 2>&1",
                       prompt: "Updating recognition settings (\(newMethod), threshold \(clamped))")
    }

    func sudoInTerminal(_ action: String) {
        guard ["enable-sudo", "disable-sudo", "enable-vhid"].contains(action) else { return }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("YogaFP")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = dir.appendingPathComponent("\(action).command")
        let headline: String
        let hint: String
        switch action {
        case "enable-sudo":
            headline = "turn on fingerprint for sudo"
            hint = "Type your password below. Then touch the sensor twice when asked."
        case "enable-vhid":
            headline = "install & activate Virtual HID keyboard driver"
            hint = "Type your password below. You may need to approve the Driver Extension once in System Settings."
        default:
            headline = "turn off fingerprint for sudo"
            hint = "Type your password below."
        }
        let script = """
        #!/bin/bash
        clear
        echo "YogaFP: \(headline)"
        echo "\(hint)"
        echo
        sudo /usr/local/libexec/yoga-fp/yogafp-admin.sh \(action)
        echo
        echo "Done. Return to YogaFP to check status."
        read -r -p "Press Return to close this window... " _
        rm -f "$0"

        """
        do {
            try script.write(to: f, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.path)
            NSWorkspace.shared.open([f], withApplicationAt: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"),
                                    configuration: NSWorkspace.OpenConfiguration())
            setupLog = "Opened Terminal for \(action). YogaFP will refresh automatically once finished.\n"
            for delay in [8.0, 20.0, 40.0, 75.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.refresh(checkIntegrations: true) }
            }
        } catch {
            setupLog = "Could not open Terminal: \(error.localizedDescription)\n"
        }
    }

    func enableAdminDialogs() {
        setupLog = "Step 1 of 3: preparing private test right…\n"
        runAdminHelper(["admin-test-define"], title: "Preparing admin-dialog self-test") { [weak self] ok in
            guard let self, ok else { self?.setupLog += "Nothing was changed.\n"; return }
            self.setupBusy = true
            self.setupLog += "Step 2 of 3: Test 1 — touch the fingerprint sensor in the dialog.\n"
            let check = "/usr/local/libexec/yoga-fp/YogaFP Self-Check"
            DispatchQueue.global(qos: .userInitiated).async {
                let t1 = AppModel.run(check, ["com.yogafp.test"]).out.contains("granted")
                DispatchQueue.main.async {
                    self.setupLog += t1 ? "  fingerprint: granted ✓\n" : "  fingerprint: not granted ✗\n"
                    self.setupLog += "Test 2 — type your password in the next dialog (do not touch).\n"
                }
                let t2 = t1 && AppModel.run(check, ["com.yogafp.test"]).out.contains("granted")
                DispatchQueue.main.async {
                    self.setupBusy = false
                    if t1 { self.setupLog += t2 ? "  password: granted ✓\n" : "  password: not granted ✗\n" }
                    if t1 && t2 {
                        self.setupLog += "Step 3 of 3: enabling for macOS admin dialogs…\n"
                        self.runAdminHelper(["admin-test-remove", "enable-admin --app-tested"],
                                            title: "Enabling fingerprint for admin dialogs")
                    } else {
                        self.setupLog += "Self-test did not pass; admin dialogs stay unchanged.\n"
                        self.runAdminHelper(["admin-test-remove"], title: "Cleaning up test right")
                    }
                }
            }
        }
    }

    func disableAdminDialogs() {
        setupLog = ""
        runAdminHelper(["disable-admin"], title: "Turning off fingerprint for admin dialogs")
    }

    func syncAdminPanes() {
        runAdminHelper(["sync-admin-panes"], title: "Updating password-backed admin panes")
    }

    func enableVirtualHID() {
        sudoInTerminal("enable-vhid")
    }

    func setUnlockCred(password: String, completion: @escaping (Bool, String?) -> Void) {
        DaemonCall().start(["op": "set_cred", "password": password], readTimeout: 8.0, onEvent: { _ in }) { [weak self] r in
            guard let self else { return }
            if r["ok"] as? Bool == true {
                self.hasUnlockCred = true
                self.refresh(checkIntegrations: true)
                completion(true, nil)
            } else {
                completion(false, (r["error"] as? String) ?? "Could not save unlock credential")
            }
        }
    }

    func clearUnlockCred(completion: ((Bool, String?) -> Void)? = nil) {
        DaemonCall().start(["op": "clear_cred"], readTimeout: 5.0, onEvent: { _ in }) { [weak self] r in
            guard let self else { return }
            if r["ok"] as? Bool == true {
                self.hasUnlockCred = false
                self.refresh(checkIntegrations: true)
                completion?(true, nil)
            } else {
                completion?(false, (r["error"] as? String) ?? "Could not clear unlock credential")
            }
        }
    }

    func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
                setupLog = "YogaFP will no longer start at login.\n"
            } else {
                try SMAppService.mainApp.register()
                setupLog = "YogaFP will start at login (System Settings → General → Login Items).\n"
            }
        } catch {
            setupLog = "Login item error: \(error.localizedDescription)\n"
        }
        refresh(checkIntegrations: false)
    }

    func copyDiagnostics() {
        let report = """
        YogaFP App Version: \(Updates.current)
        Daemon Version: \(daemonVersion.isEmpty ? "offline" : daemonVersion)
        Daemon Online: \(online)
        Sensor Present (USB 06cb:0081): \(sensorPresent)
        Sensor Ready: \(sensorReady)
        Enrolled Fingers (\(fingers.count)/\(maxFingers)): \(fingerDetails.map { "\($0.name) (\($0.guided)g+\($0.learned)l)" }.joined(separator: ", "))
        Matching: \(method) (threshold \(threshold))
        Password Policy: \(passwordRemainingText)
        sudo PAM: \(sudoEnabled ? "enabled" : "disabled")
        Admin Dialogs: \(adminEnabled ? "enabled" : "disabled")
        Root Unlock Vault: \(hasUnlockCred ? "saved" : "not saved")
        Virtual HID Driver: installed=\(vhidInstalled) ready=\(vhidReady) (\(vhidReason))
        Passwords Auto-Unlock: \(secureAutoUnlock.enabled ? "enabled" : "disabled")
        Lock Screen Unlock: \(lockScreen.enabled ? "enabled" : "disabled")
        Touch Fill: \(touchFill.enabled ? "enabled" : "disabled") (entries: \(touchFill.entries.count), accessibility: \(touchFill.accessibilityGranted))
        Keyboard Layout: \(KeyboardLayoutInfo.current().layoutId ?? "System Default")
        Security Guards: Hardened Runtime + Apple Target Verification
        Login Item: \(loginItemEnabled ? "enabled" : "disabled")
        """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
    }
}

enum Updates {
    static var current: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.9.2" }

    static func newer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    @MainActor static func check() {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/isaacmateosv/yoga920-fingerprint-macos/releases/latest")!)
        req.setValue("YogaFP/\(current)", forHTTPHeaderField: "User-Agent")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 15
        URLSession.shared.dataTask(with: req) { data, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                let a = NSAlert()
                if let err {
                    a.messageText = "Could not check for updates"
                    a.informativeText = err.localizedDescription
                } else if code == 404 {
                    a.messageText = "No releases published yet"
                    a.informativeText = "You have YogaFP \(current)."
                } else if let tag = json?["tag_name"] as? String {
                    let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
                    if newer(latest, than: current) {
                        a.messageText = "YogaFP \(latest) is available"
                        let notes = (json?["body"] as? String ?? "").prefix(600)
                        a.informativeText = "You have \(current).\n\n\(notes)"
                        a.addButton(withTitle: "Open Download Page")
                        a.addButton(withTitle: "Later")
                        NSApp.activate(ignoringOtherApps: true)
                        if a.runModal() == .alertFirstButtonReturn,
                           let page = (json?["html_url"] as? String).flatMap(URL.init(string:)) {
                            NSWorkspace.shared.open(page)
                        }
                        return
                    }
                    a.messageText = "YogaFP is up to date"
                    a.informativeText = "Version \(current) is the latest."
                } else {
                    a.messageText = "Could not check for updates"
                    a.informativeText = "Unexpected reply from GitHub (HTTP \(code))."
                }
                NSApp.activate(ignoringOtherApps: true)
                a.runModal()
            }
        }.resume()
    }
}

enum KeyboardLayoutInfo {
    static func current() -> (layoutId: String?, capsOn: Bool) {
        let capsOn = CGEventSource.flagsState(.hidSystemState).contains(.maskAlphaShift)
        var src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()
        if let s = src, TISGetInputSourceProperty(s, kTISPropertyUnicodeKeyLayoutData) == nil {
            src = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
        } else if src == nil {
            src = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
        }
        var layoutId: String? = nil
        if let s = src, let raw = TISGetInputSourceProperty(s, kTISPropertyInputSourceID) {
            layoutId = Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
        }
        return (layoutId, capsOn)
    }
}
