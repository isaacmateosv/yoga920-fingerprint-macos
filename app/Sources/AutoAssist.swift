// AutoAssist.swift — Event-driven, zero-idle-CPU Auto-Assist for Apple Passwords & CoreAuthUI.
// Watches NSWorkspace app activation (zero background polling when idle). While a watched app
// (Passwords.app, Keychain Access, CoreAuthUI) is frontmost, detects SecureEventInput / CoreAuthUI
// lock prompts and automatically arms the fingerprint sensor with zero clicks or hotkeys.
import Foundation
import AppKit
import Carbon
import CoreGraphics

@MainActor
final class AutoAssistMonitor {
    static let watchedBundleIDs: Set<String> = [
        "com.apple.Passwords",
        "com.apple.keychainaccess",
        "com.apple.CoreAuthUI",
        "com.apple.LocalAuthentication.UIAgent"
    ]

    static let authWindowOwners: Set<String> = [
        "CoreAuthUI",
        "LocalAuthentication"
    ]

    private weak var model: AppModel?
    private var observers: [NSObjectProtocol] = []
    private var focusTimer: Timer?
    private var currentWatchedBundle: String?
    private var currentWatchedName: String?
    private var dismissedForCurrentActivation = false
    private var lastUnlockTime: Date = .distantPast
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?

    private static weak var sharedInstance: AutoAssistMonitor?

    init(model: AppModel) {
        self.model = model
        Self.sharedInstance = self
    }

    func start() {
        stop()
        let nc = NSWorkspace.shared.notificationCenter
        observers.append(nc.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor in self?.handleAppActivated(app) }
        })
        observers.append(nc.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleSessionInactive() }
        })
        observers.append(nc.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleSessionInactive() }
        })
        registerHotKey()
        handleAppActivated(NSWorkspace.shared.frontmostApplication)
    }

    func stop() {
        focusTimer?.invalidate()
        focusTimer = nil
        currentWatchedBundle = nil
        currentWatchedName = nil
        let nc = NSWorkspace.shared.notificationCenter
        for obs in observers { nc.removeObserver(obs) }
        observers.removeAll()
        unregisterHotKey()
    }

    func noteManualCancel() {
        dismissedForCurrentActivation = true
    }

    func noteUnlockSucceeded() {
        lastUnlockTime = Date()
        dismissedForCurrentActivation = true
    }

    // MARK: - App Focus Tracking (0% CPU outside watched apps)

    private func handleSessionInactive() {
        focusTimer?.invalidate()
        focusTimer = nil
        currentWatchedBundle = nil
        currentWatchedName = nil
        model?.cancelAutoAssistIfActive()
    }

    private func handleAppActivated(_ app: NSRunningApplication?) {
        let bundle = app?.bundleIdentifier ?? ""
        if Self.watchedBundleIDs.contains(bundle) {
            let isNewFocus = (bundle != currentWatchedBundle)
            currentWatchedBundle = bundle
            currentWatchedName = friendlyName(for: bundle, fallback: app?.localizedName ?? "Passwords")
            if isNewFocus {
                dismissedForCurrentActivation = false
            }
            checkWatchedAppPrompt()
            if focusTimer == nil {
                focusTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
                    Task { @MainActor in self?.checkWatchedAppPrompt() }
                }
            }
        } else {
            focusTimer?.invalidate()
            focusTimer = nil
            currentWatchedBundle = nil
            currentWatchedName = nil
            dismissedForCurrentActivation = false
            model?.cancelAutoAssistIfActive()
        }
    }

    private func friendlyName(for bundle: String, fallback: String) -> String {
        switch bundle {
        case "com.apple.Passwords": return "Passwords"
        case "com.apple.keychainaccess": return "Keychain Access"
        case "com.apple.CoreAuthUI", "com.apple.LocalAuthentication.UIAgent": return "Authentication"
        default: return fallback
        }
    }

    private func checkWatchedAppPrompt() {
        guard let model else { return }
        guard model.autoAssistEnabled, model.hasUnlockSecret,
              model.online, model.sensorReady, model.enrolled,
              !dismissedForCurrentActivation else { return }
        // Don't re-arm right after a successful unlock or while any auth/op is already active.
        if Date().timeIntervalSince(lastUnlockTime) < 15.0 { return }
        if model.authPhase == .working || model.opPhase == .working || model.testPhase == .working { return }

        if Self.isSecurePromptActive() {
            model.armAutoAssist(appName: currentWatchedName ?? "Passwords")
        }
    }

    /// Detects macOS CoreAuthUI / SecureTextField password prompts with zero TCC permissions.
    static func isSecurePromptActive() -> Bool {
        if IsSecureEventInputEnabled() {
            return true
        }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else {
            return false
        }
        for w in list {
            if let owner = w[kCGWindowOwnerName as String] as? String,
               authWindowOwners.contains(owner) {
                return true
            }
        }
        return false
    }

    // MARK: - Zero-Permission Global Hotkey (⌃⌥⌘F) via Carbon RegisterEventHotKey

    private func registerHotKey() {
        unregisterHotKey()
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, _ -> OSStatus in
                Task { @MainActor in
                    AutoAssistMonitor.sharedInstance?.handleHotKeyPressed()
                }
                return noErr
            },
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )
        guard status == noErr else { return }

        let hotKeyID = EventHotKeyID(signature: OSType(0x59465031), id: 1) // 'YFP1'
        let modifiers = UInt32(controlKey | optionKey | cmdKey)
        let keyCode = UInt32(kVK_ANSI_F)
        RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    private func unregisterHotKey() {
        if let hk = hotKeyRef {
            UnregisterEventHotKey(hk)
            hotKeyRef = nil
        }
        if let eh = eventHandlerRef {
            RemoveEventHandler(eh)
            eventHandlerRef = nil
        }
    }

    private func handleHotKeyPressed() {
        guard let model, model.hasUnlockSecret else { return }
        let appName = NSWorkspace.shared.frontmostApplication?.localizedName ?? "Unlock"
        model.armAutoAssist(appName: appName, manualTrigger: true)
    }
}
