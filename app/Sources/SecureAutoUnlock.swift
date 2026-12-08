// SecureAutoUnlock.swift — Hands-free Virtual HID unlock for Apple Passwords, CoreAuthUI & Keychain Access.
// Zero background polling outside watched apps; yields immediately to sudo/admin/TouchFill.
import SwiftUI
import AppKit
import Carbon.HIToolbox

@MainActor
final class SecureAutoUnlockController: ObservableObject {
    private static let watchedBundles: [String: String] = [
        "com.apple.Passwords": "Passwords",
        "com.apple.CoreAuthUI": "Authentication",
        "com.apple.LocalAuthentication.UIAgent": "Authentication",
        "com.apple.keychainaccess": "Keychain Access",
    ]

    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "secureAutoUnlockEnabled")
            if !enabled { cancel(markDismissed: false) }
            else { evaluateFrontmost(NSWorkspace.shared.frontmostApplication) }
        }
    }
    @Published var isArmed: Bool = false

    weak var appModel: AppModel?

    private var observers: [NSObjectProtocol] = []
    private var watchTimer: Timer?
    private var currentWatchedBundle: String?
    private var currentWatchedName: String = "Passwords"
    private var dismissedForActivation = false
    private var lastSuccessAt: Date = .distantPast

    private var activeCall: DaemonCall?
    private var panel: NSPanel?
    private var pillContent: TouchFillPillContentView?
    private var dismissWork: DispatchWorkItem?
    private var escGlobalMonitor: Any?
    private var escLocalMonitor: Any?
    private var clickOutsideMonitor: Any?

    init() {
        if UserDefaults.standard.object(forKey: "secureAutoUnlockEnabled") == nil {
            UserDefaults.standard.set(true, forKey: "secureAutoUnlockEnabled")
        }
        self.enabled = UserDefaults.standard.bool(forKey: "secureAutoUnlockEnabled")
        installWorkspaceObservers()
    }

    private func installWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        observers.append(nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor in self?.evaluateFrontmost(app) }
        })
        observers.append(nc.addObserver(forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                // Keep monitoring if switching between watched apps; evaluated on next activate.
                self?.stopWatchTimer()
            }
        })
        observers.append(nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleInactiveSession() }
        })
        observers.append(nc.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleInactiveSession() }
        })
    }

    private func handleInactiveSession() {
        stopWatchTimer()
        currentWatchedBundle = nil
        dismissedForActivation = false
        cancel(markDismissed: false)
    }

    private func stopWatchTimer() {
        watchTimer?.invalidate()
        watchTimer = nil
    }

    func evaluateCurrentIfNeeded() {
        evaluateFrontmost(NSWorkspace.shared.frontmostApplication)
    }

    private func evaluateFrontmost(_ app: NSRunningApplication?) {
        let bundle = app?.bundleIdentifier ?? ""
        guard let friendly = Self.watchedBundles[bundle] else {
            stopWatchTimer()
            if currentWatchedBundle != nil {
                currentWatchedBundle = nil
                dismissedForActivation = false
                if isArmed { cancel(markDismissed: false) }
            }
            return
        }

        if bundle != currentWatchedBundle {
            currentWatchedBundle = bundle
            currentWatchedName = friendly
            dismissedForActivation = false
        }

        startWatchTimer()
        tryArmIfEligible()
    }

    private func startWatchTimer() {
        guard watchTimer == nil else { return }
        watchTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tryArmIfEligible() }
        }
    }

    private func tryArmIfEligible() {
        guard enabled, currentWatchedBundle != nil, !dismissedForActivation, !isArmed else { return }
        guard let appModel else { return }
        guard appModel.online, appModel.sensorReady, appModel.enrolled,
              appModel.vhidReady, appModel.hasUnlockCred,
              appModel.passwordNeeded == nil, appModel.lockoutRemaining == 0 else { return }
        guard appModel.authPhase == .idle, appModel.opPhase != .working,
              appModel.testPhase != .working, appModel.touchFill.phase == .idle else { return }
        guard Date().timeIntervalSince(lastSuccessAt) > 2.5 else { return }
        guard IsSecureEventInputEnabled() else { return }

        arm(appName: currentWatchedName)
    }

    private func arm(appName: String) {
        dismissWork?.cancel()
        activeCall?.cancel()
        isArmed = true

        showPill(phase: .armed,
                 title: "Touch sensor to unlock \(appName)",
                 subtitle: "Virtual HID · Esc to type password")
        installDismissMonitors()

        let call = DaemonCall()
        activeCall = call
        let kbd = KeyboardLayoutInfo.current()
        var req: [String: Any] = [
            "op": "unlock_type",
            "service": "passwords",
            "tries": 3,
            "timeout": 20,
            "press_enter": true,
            "caps": kbd.capsOn ? 1 : 0,
        ]
        if let lid = kbd.layoutId, !lid.isEmpty {
            req["layout_id"] = lid
        }
        call.start(req, onEvent: { [weak self] ev in
            guard let self, self.isArmed else { return }
            switch ev["event"] as? String {
            case "place":
                self.updatePill(phase: .armed,
                                title: "Touch sensor to unlock \(appName)",
                                subtitle: "Virtual HID · Esc to type password")
            case "lift":
                self.updatePill(phase: .armed,
                                title: (ev["msg"] as? String) ?? "Lift your finger",
                                subtitle: appName)
            case "nomatch", "partial":
                self.updatePill(phase: .armed,
                                title: (ev["msg"] as? String) ?? "Try again",
                                subtitle: appName)
            case "matched":
                self.updatePill(phase: .filled, title: "Unlocking \(appName)…", subtitle: "")
            default:
                break
            }
        }) { [weak self] r in
            guard let self else { return }
            self.activeCall = nil
            guard self.isArmed else { return }
            self.removeDismissMonitors()
            self.isArmed = false
            self.dismissedForActivation = true

            if r["ok"] as? Bool == true, r["match"] as? Bool == true {
                self.lastSuccessAt = Date()
                if let snd = NSSound(named: NSSound.Name("Pop")) {
                    snd.volume = 0.35
                    snd.play()
                }
                let finger = r["finger"] as? String
                self.showTransient(.filled,
                                   title: finger.map { "Unlocked · \($0)" } ?? "Unlocked",
                                   subtitle: appName,
                                   delay: 0.65)
                self.appModel?.refresh(checkIntegrations: false)
            } else {
                let reason = r["reason"] as? String
                let msg = (r["error"] as? String) ?? (reason == "timeout" ? "Timed out" : "Not recognized")
                self.showTransient(.failed, title: msg, subtitle: "Type password to unlock \(appName)", delay: 1.3)
            }
        }
    }

    func cancel(markDismissed: Bool = false) {
        if markDismissed { dismissedForActivation = true }
        dismissWork?.cancel()
        dismissWork = nil
        activeCall?.cancel()
        activeCall = nil
        removeDismissMonitors()
        isArmed = false
        hidePill()
    }

    private func showTransient(_ phase: TouchFillPhase, title: String, subtitle: String, delay: TimeInterval) {
        dismissWork?.cancel()
        showPill(phase: phase, title: title, subtitle: subtitle)
        let work = DispatchWorkItem { [weak self] in
            self?.hidePill()
        }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func installDismissMonitors() {
        removeDismissMonitors()
        escGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            if ev.keyCode == 53 { Task { @MainActor in self?.cancel(markDismissed: true) } }
        }
        escLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            if ev.keyCode == 53 {
                Task { @MainActor in self?.cancel(markDismissed: true) }
                return nil
            }
            return ev
        }
        clickOutsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isArmed else { return }
                self.cancel(markDismissed: true)
            }
        }
    }

    private func removeDismissMonitors() {
        if let m = escGlobalMonitor { NSEvent.removeMonitor(m); escGlobalMonitor = nil }
        if let m = escLocalMonitor { NSEvent.removeMonitor(m); escLocalMonitor = nil }
        if let m = clickOutsideMonitor { NSEvent.removeMonitor(m); clickOutsideMonitor = nil }
    }

    private func showPill(phase: TouchFillPhase, title: String, subtitle: String) {
        let size = NSSize(width: 376, height: 64)
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered,
                            defer: false)
            p.isFloatingPanel = true
            p.level = .statusBar
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.hidesOnDeactivate = false
            p.isReleasedWhenClosed = false
            let cv = TouchFillPillContentView(frame: NSRect(origin: .zero, size: size))
            p.contentView = cv
            panel = p
            pillContent = cv
        }
        guard let p = panel, let cv = pillContent else { return }
        cv.apply(phase: phase, title: title, subtitle: subtitle) { [weak self] in
            self?.cancel(markDismissed: true)
        }
        let mouseLoc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) })
            ?? NSScreen.main ?? NSScreen.screens.first
        if let f = screen?.visibleFrame {
            p.setContentSize(size)
            let x = f.midX - size.width / 2
            let y = f.minY + f.height * 0.66
            p.setFrameOrigin(NSPoint(x: x, y: y))
        }
        p.orderFrontRegardless()
        HUDRenderFlush.commit(p)
    }

    private func updatePill(phase: TouchFillPhase, title: String, subtitle: String) {
        guard let p = panel, let cv = pillContent else { return }
        cv.apply(phase: phase, title: title, subtitle: subtitle) { [weak self] in
            self?.cancel(markDismissed: true)
        }
        HUDRenderFlush.commit(p)
    }

    private func hidePill() {
        guard let p = panel else { return }
        pillContent?.stopAnimations()
        panel = nil
        pillContent = nil
        p.orderOut(nil)
        p.contentView = nil
        p.close()
        HUDRenderFlush.commit(nil)
    }
}
