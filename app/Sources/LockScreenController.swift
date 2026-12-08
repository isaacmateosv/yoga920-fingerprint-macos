// LockScreenController.swift — Seamless macOS Lock Screen fingerprint unlock via DriverKit Virtual HID.
// Zero /etc/pam.d/screensaver* edits: preserves AppleKeyStore / Data Protection (Share Sheet, Siri, AirDrop).
import Foundation
import AppKit
import CoreGraphics

@MainActor
final class LockScreenController: ObservableObject {
    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "lockScreenEnabled")
            if !enabled { cancel() }
            else if isScreenLocked && isDisplayAwake { scheduleArm(delay: 0.25) }
        }
    }
    @Published var clearFieldBeforeTyping: Bool {
        didSet { UserDefaults.standard.set(clearFieldBeforeTyping, forKey: "lockScreenClearFirst") }
    }
    @Published var isScreenLocked: Bool = false
    @Published var isDisplayAwake: Bool = true

    weak var appModel: AppModel?

    private var distObservers: [NSObjectProtocol] = []
    private var wsObservers: [NSObjectProtocol] = []
    private var activeCall: DaemonCall?
    private var armWork: DispatchWorkItem?

    init() {
        if UserDefaults.standard.object(forKey: "lockScreenEnabled") == nil {
            UserDefaults.standard.set(true, forKey: "lockScreenEnabled")
        }
        if UserDefaults.standard.object(forKey: "lockScreenClearFirst") == nil {
            UserDefaults.standard.set(true, forKey: "lockScreenClearFirst")
        }
        self.enabled = UserDefaults.standard.bool(forKey: "lockScreenEnabled")
        self.clearFieldBeforeTyping = UserDefaults.standard.bool(forKey: "lockScreenClearFirst")
        self.isScreenLocked = Self.querySessionLocked()
        installObservers()
    }

    static func querySessionLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    private func installObservers() {
        let dnc = DistributedNotificationCenter.default()
        distObservers.append(dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"),
                                             object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleScreenLocked() }
        })
        distObservers.append(dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"),
                                             object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleScreenUnlocked() }
        })

        let nc = NSWorkspace.shared.notificationCenter
        wsObservers.append(nc.addObserver(forName: NSWorkspace.screensDidSleepNotification,
                                          object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isDisplayAwake = false
                self.cancel()
            }
        })
        wsObservers.append(nc.addObserver(forName: NSWorkspace.screensDidWakeNotification,
                                          object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleDisplayWake() }
        })
        wsObservers.append(nc.addObserver(forName: NSWorkspace.didWakeNotification,
                                          object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleDisplayWake() }
        })
    }

    private func handleScreenLocked() {
        isScreenLocked = true
        appModel?.touchFill.cancel()
        appModel?.secureAutoUnlock.cancel(markDismissed: false)
        if isDisplayAwake {
            scheduleArm(delay: 0.40)
        }
    }

    private func handleScreenUnlocked() {
        isScreenLocked = false
        cancel()
        appModel?.refresh(checkIntegrations: false)
    }

    private func handleDisplayWake() {
        isDisplayAwake = true
        isScreenLocked = Self.querySessionLocked()
        if isScreenLocked {
            scheduleArm(delay: 0.35)
        }
    }

    func cancel() {
        armWork?.cancel()
        armWork = nil
        activeCall?.cancel()
        activeCall = nil
    }

    private func scheduleArm(delay: TimeInterval) {
        armWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.armIfEligible()
        }
        armWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func armIfEligible() {
        guard enabled, isScreenLocked, isDisplayAwake, activeCall == nil else { return }
        guard Self.querySessionLocked() else {
            isScreenLocked = false
            return
        }
        guard let appModel else { return }
        guard appModel.online, appModel.sensorReady, appModel.enrolled,
              appModel.vhidReady, appModel.hasUnlockCred,
              appModel.passwordNeeded == nil, appModel.lockoutRemaining == 0 else { return }
        guard appModel.authPhase == .idle, appModel.opPhase != .working, appModel.testPhase != .working else { return }

        let call = DaemonCall()
        activeCall = call
        let kbd = KeyboardLayoutInfo.current()
        var req: [String: Any] = [
            "op": "unlock_type",
            "service": "lockscreen",
            "instant": true,
            "tries": 3,
            "timeout": 20,
            "press_enter": true,
            "clear_first": clearFieldBeforeTyping,
            "caps": kbd.capsOn ? 1 : 0,
        ]
        if let lid = kbd.layoutId, !lid.isEmpty {
            req["layout_id"] = lid
        }
        call.start(req, onEvent: { [weak self] ev in
            guard let self else { return }
            if ev["event"] as? String == "matched", !Self.querySessionLocked() {
                self.cancel()
            }
        }) { [weak self] r in
            guard let self else { return }
            self.activeCall = nil
            let reason = r["reason"] as? String ?? ""
            let matched = r["match"] as? Bool ?? false
            if !matched && self.enabled && self.isScreenLocked && self.isDisplayAwake && Self.querySessionLocked() {
                // On an unrecognized touch, re-arm after a brief pause; on timeout/lockout/error, wait for next wake.
                if reason == "nomatch" {
                    self.scheduleArm(delay: 0.6)
                }
            }
            self.appModel?.refresh(checkIntegrations: false)
        }
    }
}
