// TouchFill.swift — On-demand Spotlight-style Touch Fill pill (⌃⌥Space).
// Zero background window polling; 100% isolated from native sudo PAM & Admin Dialogs.
import SwiftUI
import AppKit
import QuartzCore
import Carbon.HIToolbox
import Security
import ApplicationServices

// MARK: - Encrypted Login Keychain Vault

enum TouchFillVault {
    private static let service = "com.yogafp.touchfill"
    private static let labelsKey = "touchFillEntryLabels"
    private static let legacyLabel = "Mac Login"

    private static func accountKey(for label: String) -> String {
        "\(NSUserName()):\(label)"
    }

    private static func itemExists(account: String) -> Bool {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true,
        ]
        var out: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess
    }

    private static func loadAccount(_ account: String) -> String? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func saveAccount(_ password: String, account: String, label: String) -> Bool {
        guard !password.isEmpty, let data = password.data(using: .utf8) else { return false }
        _ = deleteAccount(account)
        let attrs: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrLabel as String: "YogaFP Touch Fill: \(label)",
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: data,
        ]
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    private static func deleteAccount(_ account: String) -> Bool {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let st = SecItemDelete(q as CFDictionary)
        return st == errSecSuccess || st == errSecItemNotFound
    }

    private static func migrateLegacyIfNeeded() {
        let stored = UserDefaults.standard.stringArray(forKey: labelsKey) ?? []
        guard stored.isEmpty else { return }
        let legacyAcct = NSUserName()
        if let legacySecret = loadAccount(legacyAcct), !legacySecret.isEmpty {
            if saveAccount(legacySecret, account: accountKey(for: legacyLabel), label: legacyLabel) {
                UserDefaults.standard.set([legacyLabel], forKey: labelsKey)
                deleteAccount(legacyAcct)
            }
        }
    }

    static func entries() -> [String] {
        migrateLegacyIfNeeded()
        let raw = UserDefaults.standard.stringArray(forKey: labelsKey) ?? []
        let present = raw.filter { itemExists(account: accountKey(for: $0)) }
        if present != raw {
            UserDefaults.standard.set(present, forKey: labelsKey)
        }
        return present
    }

    static var hasPassword: Bool { !entries().isEmpty }

    static func save(_ password: String, label: String = legacyLabel) -> Bool {
        let clean = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !password.isEmpty else { return false }
        migrateLegacyIfNeeded()
        guard saveAccount(password, account: accountKey(for: clean), label: clean) else { return false }
        var cur = UserDefaults.standard.stringArray(forKey: labelsKey) ?? []
        if !cur.contains(clean) {
            cur.append(clean)
            UserDefaults.standard.set(cur, forKey: labelsKey)
        }
        return true
    }

    static func load(label: String? = nil) -> String? {
        let list = entries()
        let target = label.flatMap { list.contains($0) ? $0 : nil } ?? list.first
        guard let target else { return nil }
        return loadAccount(accountKey(for: target))
    }

    @discardableResult
    static func remove(label: String? = nil) -> Bool {
        migrateLegacyIfNeeded()
        if let label {
            let ok = deleteAccount(accountKey(for: label))
            var cur = UserDefaults.standard.stringArray(forKey: labelsKey) ?? []
            cur.removeAll { $0 == label }
            UserDefaults.standard.set(cur, forKey: labelsKey)
            return ok
        }
        let cur = UserDefaults.standard.stringArray(forKey: labelsKey) ?? []
        for l in cur { deleteAccount(accountKey(for: l)) }
        deleteAccount(NSUserName())
        UserDefaults.standard.removeObject(forKey: labelsKey)
        return true
    }
}

// MARK: - Smart Auto-Paste with Clipboard Preservation & Concealed Types

enum TouchFillPaster {
    private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    private static let autoGenType   = NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")

    static var accessibilityGranted: Bool { AXIsProcessTrusted() }

    static func requestAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    static var isSecureInputActive: Bool { IsSecureEventInputEnabled() }

    enum PasteOutcome {
        case autoPasted
        case copiedOnly
        case blockedBySecureInput
    }

    /// Inserts `secret` into the currently focused field via concealed clipboard + ⌘V when
    /// Accessibility is granted and Secure Event Input is not blocking synthetic keys.
    /// Always restores the user's previous clipboard after auto-paste, or auto-wipes after 10 s.
    static func deliver(_ secret: String, autoReturn: Bool) -> PasteOutcome {
        let pb = NSPasteboard.general

        // If Secure Event Input is active (e.g. Apple Passwords lock screen), tell the user honestly
        // rather than silently pasting into a field that refuses both ⌘V and CGEvent.
        if isSecureInputActive {
            return .blockedBySecureInput
        }

        if accessibilityGranted {
            let saved = snapshot(pb)
            let stamp = writeConcealed(secret, to: pb)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                postKey(keyCode: 9, flags: .maskCommand) // ⌘V
                if autoReturn {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        postKey(keyCode: 36, flags: []) // Return
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                if pb.changeCount == stamp {
                    restore(saved, to: pb)
                }
            }
            return .autoPasted
        } else {
            let stamp = writeConcealed(secret, to: pb)
            DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) {
                if pb.changeCount == stamp {
                    pb.clearContents()
                }
            }
            return .copiedOnly
        }
    }

    private static func writeConcealed(_ secret: String, to pb: NSPasteboard) -> Int {
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setString(secret, forType: .string)
        item.setData(Data(), forType: concealedType)
        item.setData(Data(), forType: transientType)
        item.setData(Data(), forType: autoGenType)
        pb.writeObjects([item])
        return pb.changeCount
    }

    private static func snapshot(_ pb: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        guard let items = pb.pasteboardItems else { return [] }
        return items.map { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for t in item.types {
                if let d = item.data(forType: t) { dict[t] = d }
            }
            return dict
        }
    }

    private static func restore(_ saved: [[NSPasteboard.PasteboardType: Data]], to pb: NSPasteboard) {
        pb.clearContents()
        guard !saved.isEmpty else { return }
        let items: [NSPasteboardItem] = saved.map { dict in
            let item = NSPasteboardItem()
            for (t, d) in dict { item.setData(d, forType: t) }
            return item
        }
        pb.writeObjects(items)
    }

    private static func postKey(keyCode: CGKeyCode, flags: CGEventFlags) {
        guard let src = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
              let up   = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else { return }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cgAnnotatedSessionEventTap)
        up.post(tap: .cgAnnotatedSessionEventTap)
    }
}

// MARK: - Global Hotkey (⌃⌥Space via Carbon RegisterEventHotKey — no Input Monitoring needed)

final class GlobalHotKey {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let callback: () -> Void

    init(keyCode: UInt32 = UInt32(kVK_Space),
         modifiers: UInt32 = UInt32(controlKey | optionKey),
         onTrigger: @escaping () -> Void) {
        self.callback = onTrigger
        var eventSpec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return noErr }
            let hk = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async { hk.callback() }
            return noErr
        }, 1, &eventSpec, selfPtr, &handlerRef)

        let hkID = EventHotKeyID(signature: 0x59465031, id: 1) // 'YFP1'
        RegisterEventHotKey(keyCode, modifiers, hkID, GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    deinit {
        if let hk = hotKeyRef { UnregisterEventHotKey(hk) }
        if let h = handlerRef { RemoveEventHandler(h) }
    }
}

// MARK: - Touch Fill State & Spotlight-Style Floating Glass Pill

enum TouchFillShortcut: String, CaseIterable, Identifiable {
    case optionSpace = "opt_space"
    case cmdBackslash = "cmd_backslash"
    case ctrlOptionSpace = "ctrl_opt_space"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .optionSpace:     return "⌥Space"
        case .cmdBackslash:    return "⌘\\"
        case .ctrlOptionSpace: return "⌃⌥Space"
        }
    }

    var description: String {
        switch self {
        case .optionSpace:     return "⌥Space (Alt + Space)"
        case .cmdBackslash:    return "⌘\\ (Win + \\, near sensor)"
        case .ctrlOptionSpace: return "⌃⌥Space (Ctrl + Alt + Space)"
        }
    }

    var keyCode: UInt32 {
        switch self {
        case .cmdBackslash: return UInt32(kVK_ANSI_Backslash)
        default:            return UInt32(kVK_Space)
        }
    }

    var modifiers: UInt32 {
        switch self {
        case .optionSpace:     return UInt32(optionKey)
        case .cmdBackslash:    return UInt32(cmdKey)
        case .ctrlOptionSpace: return UInt32(controlKey | optionKey)
        }
    }
}

enum TouchFillPhase: Equatable {
    case idle
    case armed
    case filled
    case copied
    case blocked
    case failed
}

@MainActor
final class TouchFillController: ObservableObject {
    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "touchFillEnabled")
            syncHotKey()
        }
    }
    @Published var autoReturn: Bool {
        didSet { UserDefaults.standard.set(autoReturn, forKey: "touchFillAutoReturn") }
    }
    @Published var shortcut: TouchFillShortcut {
        didSet {
            UserDefaults.standard.set(shortcut.rawValue, forKey: "touchFillShortcut")
            hotKey = nil
            syncHotKey()
        }
    }
    @Published var entries: [String] = []
    @Published var selectedLabel: String {
        didSet { UserDefaults.standard.set(selectedLabel, forKey: "touchFillSelectedLabel") }
    }
    @Published var hasSavedPassword: Bool = false
    @Published var accessibilityGranted: Bool = false

    @Published var phase: TouchFillPhase = .idle
    @Published var targetAppName: String = ""
    @Published var titleText: String = "Touch sensor"
    @Published var subtitleText: String = ""

    weak var appModel: AppModel?
    private var hotKey: GlobalHotKey?
    private var panel: NSPanel?
    private var pillContent: TouchFillPillContentView?
    private var activeCall: DaemonCall?
    private var dismissWork: DispatchWorkItem?
    private var escGlobalMonitor: Any?
    private var escLocalMonitor: Any?
    private var clickOutsideMonitor: Any?

    init() {
        self.enabled = UserDefaults.standard.bool(forKey: "touchFillEnabled")
        self.autoReturn = UserDefaults.standard.bool(forKey: "touchFillAutoReturn")
        let savedShortcut = UserDefaults.standard.string(forKey: "touchFillShortcut")
            .flatMap(TouchFillShortcut.init(rawValue:)) ?? .optionSpace
        self.shortcut = savedShortcut
        self.selectedLabel = UserDefaults.standard.string(forKey: "touchFillSelectedLabel") ?? "Mac Login"
        refreshStatus()
        syncHotKey()
    }

    func refreshStatus() {
        entries = TouchFillVault.entries()
        hasSavedPassword = !entries.isEmpty
        if let first = entries.first, !entries.contains(selectedLabel) {
            selectedLabel = first
        }
        accessibilityGranted = TouchFillPaster.accessibilityGranted
        if !hasSavedPassword && enabled {
            enabled = false
        }
        syncHotKey()
    }

    func savePassword(_ password: String, label: String = "Mac Login") -> Bool {
        let ok = TouchFillVault.save(password, label: label)
        if ok {
            selectedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        refreshStatus()
        if ok && !enabled { enabled = true }
        return ok
    }

    func removePassword(label: String? = nil) {
        TouchFillVault.remove(label: label)
        if label == nil || TouchFillVault.entries().isEmpty {
            enabled = false
        }
        refreshStatus()
    }

    func cycleEntry(step: Int) {
        guard phase == .armed, entries.count > 1 else { return }
        let idx = entries.firstIndex(of: selectedLabel) ?? 0
        let next = (idx + step % entries.count + entries.count) % entries.count
        selectedLabel = entries[next]
        let prevUseVirtualHID = useVirtualHID
        updateUseVirtualHID()
        titleText = armedTitle()
        subtitleText = armedSubtitle()
        updatePill()
        if prevUseVirtualHID || useVirtualHID {
            activeCall?.cancel()
            activeCall = nil
            startArmedDaemonCall()
        }
    }

    private var useVirtualHID = false
    private var armedSecureInput = false

    private static func isVirtualHIDCapable(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 1024
    }

    private func updateUseVirtualHID() {
        guard let appModel, appModel.vhidReady else {
            useVirtualHID = false
            return
        }
        let selectedSecret = TouchFillVault.load(label: selectedLabel)
        useVirtualHID = armedSecureInput || (!accessibilityGranted && selectedSecret.map(Self.isVirtualHIDCapable) == true)
    }

    private func armedTitle() -> String {
        entries.count > 1 ? "Touch sensor · \(selectedLabel)" : "Touch sensor to fill"
    }

    private func armedSubtitle() -> String {
        let base = useVirtualHID
            ? "Virtual HID → \(targetAppName)"
            : (accessibilityGranted ? "Auto-paste into \(targetAppName)" : "Copy for \(targetAppName) · ⌘V")
        return entries.count > 1 ? "↑↓ switch (\(entries.count)) · \(base)" : base
    }

    private func syncHotKey() {
        if enabled && hasSavedPassword {
            if hotKey == nil {
                hotKey = GlobalHotKey(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers) { [weak self] in
                    Task { @MainActor in self?.toggle() }
                }
            }
        } else {
            hotKey = nil
        }
    }

    func toggle() {
        if phase != .idle {
            cancel()
        } else {
            trigger()
        }
    }

    func trigger() {
        refreshStatus()
        guard enabled && hasSavedPassword else { return }
        guard let appModel else { return }

        // Never compete with a live sudo/PAM or Admin Dialog Touch ID prompt.
        if appModel.authPhase != .idle || appModel.opPhase == .working || appModel.testPhase == .working {
            return
        }
        guard appModel.online && appModel.sensorReady && appModel.enrolled else {
            showTransient(.failed, title: "Sensor not ready", subtitle: appModel.statusLine, delay: 1.4)
            return
        }

        let frontApp = NSWorkspace.shared.frontmostApplication
        let appName = frontApp?.localizedName ?? "current app"
        targetAppName = appName

        let secureInput = TouchFillPaster.isSecureInputActive
        if secureInput && !appModel.vhidReady {
            showTransient(.blocked,
                          title: "\(appName) blocks paste",
                          subtitle: "Enable Virtual HID in Settings to fill here",
                          delay: 2.1)
            return
        }
        armedSecureInput = secureInput
        updateUseVirtualHID()

        dismissWork?.cancel()
        activeCall?.cancel()
        phase = .armed
        titleText = armedTitle()
        subtitleText = armedSubtitle()
        showPill()
        installDismissMonitors()
        startArmedDaemonCall()
    }

    private func startArmedDaemonCall() {
        let call = DaemonCall()
        activeCall = call
        let req: [String: Any]
        if useVirtualHID {
            guard let secret = TouchFillVault.load(label: selectedLabel), !secret.isEmpty else {
                showTransient(.failed, title: "No saved password", subtitle: "Save one in YogaFP Settings", delay: 1.6)
                return
            }
            let kbd = KeyboardLayoutInfo.current()
            var d: [String: Any] = [
                "op": "unlock_type",
                "service": "touchfill",
                "tries": 3,
                "timeout": 15,
                "press_enter": autoReturn,
                "secret_override": secret,
                "caps": kbd.capsOn ? 1 : 0,
            ]
            if let lid = kbd.layoutId, !lid.isEmpty {
                d["layout_id"] = lid
            }
            req = d
        } else {
            req = ["op": "verify", "tries": 3]
        }
        call.start(req, onEvent: { [weak self] ev in
            guard let self, self.phase == .armed else { return }
            switch ev["event"] as? String {
            case "place":
                self.titleText = self.armedTitle()
            case "lift":
                self.titleText = (ev["msg"] as? String) ?? "Lift your finger"
            case "nomatch", "partial":
                self.titleText = (ev["msg"] as? String) ?? "Try again"
            case "matched":
                self.titleText = "Verified"
            default:
                break
            }
            self.updatePill()
        }) { [weak self] r in
            guard let self else { return }
            self.activeCall = nil
            guard self.phase == .armed else { return }
            self.removeDismissMonitors()

            if r["ok"] as? Bool == true, r["match"] as? Bool == true {
                let finger = r["finger"] as? String
                let label = self.selectedLabel
                if self.useVirtualHID {
                    self.playSubtleChime(success: true)
                    self.showTransient(.filled,
                                       title: finger.map { "Filled · \($0)" } ?? "Filled",
                                       subtitle: "\(label) → \(self.targetAppName) (Virtual HID)",
                                       delay: 0.70)
                    self.appModel?.refresh(checkIntegrations: false)
                    return
                }
                guard let secret = TouchFillVault.load(label: label), !secret.isEmpty else {
                    self.showTransient(.failed, title: "No saved password", subtitle: "Save one in YogaFP Settings", delay: 1.6)
                    return
                }
                let outcome = TouchFillPaster.deliver(secret, autoReturn: self.autoReturn)
                self.playSubtleChime(success: outcome != .blockedBySecureInput)
                switch outcome {
                case .autoPasted:
                    self.showTransient(.filled,
                                       title: finger.map { "Filled · \($0)" } ?? "Filled",
                                       subtitle: "\(label) → \(self.targetAppName)",
                                       delay: 0.70)
                case .copiedOnly:
                    self.showTransient(.copied,
                                       title: "Copied · Press ⌘V",
                                       subtitle: "Auto-clears in 10s (grant Accessibility to auto-paste)",
                                       delay: 1.6)
                case .blockedBySecureInput:
                    self.showTransient(.blocked,
                                       title: "\(self.targetAppName) blocks paste",
                                       subtitle: "macOS Secure Input is active",
                                       delay: 1.9)
                }
                self.appModel?.refresh(checkIntegrations: false)
            } else {
                let reason = r["reason"] as? String
                let msg = (r["error"] as? String) ?? (reason == "timeout" ? "Timed out" : "Not recognized")
                self.showTransient(.failed, title: msg, subtitle: "Press \(self.shortcut.label) to retry", delay: 1.2)
            }
        }
    }

    func cancel() {
        dismissWork?.cancel()
        dismissWork = nil
        activeCall?.cancel()
        activeCall = nil
        removeDismissMonitors()
        phase = .idle
        hidePill()
    }

    private func showTransient(_ newPhase: TouchFillPhase, title: String, subtitle: String, delay: TimeInterval) {
        dismissWork?.cancel()
        phase = newPhase
        titleText = title
        subtitleText = subtitle
        showPill()
        let work = DispatchWorkItem { [weak self] in
            self?.cancel()
        }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func playSubtleChime(success: Bool) {
        if let snd = NSSound(named: NSSound.Name(success ? "Pop" : "Basso")) {
            snd.volume = 0.35
            snd.play()
        }
    }

    private func installDismissMonitors() {
        removeDismissMonitors()
        escGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            if ev.keyCode == 53 { // Esc
                Task { @MainActor in self?.cancel() }
            } else if ev.keyCode == 126 { // Up arrow
                Task { @MainActor in self?.cycleEntry(step: -1) }
            } else if ev.keyCode == 125 || ev.keyCode == 48 { // Down arrow or Tab
                Task { @MainActor in self?.cycleEntry(step: 1) }
            }
        }
        escLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            if ev.keyCode == 53 {
                Task { @MainActor in self?.cancel() }
                return nil
            } else if ev.keyCode == 126 {
                Task { @MainActor in self?.cycleEntry(step: -1) }
                return nil
            } else if ev.keyCode == 125 || ev.keyCode == 48 {
                Task { @MainActor in self?.cycleEntry(step: 1) }
                return nil
            }
            return ev
        }
        clickOutsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.phase == .armed else { return }
                self.cancel()
            }
        }
    }

    private func removeDismissMonitors() {
        if let m = escGlobalMonitor { NSEvent.removeMonitor(m); escGlobalMonitor = nil }
        if let m = escLocalMonitor { NSEvent.removeMonitor(m); escLocalMonitor = nil }
        if let m = clickOutsideMonitor { NSEvent.removeMonitor(m); clickOutsideMonitor = nil }
    }

    private func showPill() {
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
        cv.apply(phase: phase, title: titleText, subtitle: subtitleText) { [weak self] in
            self?.cancel()
        }
        let mouseLoc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) })
            ?? NSScreen.main ?? NSScreen.screens.first
        if let f = screen?.visibleFrame {
            p.setContentSize(size)
            // Spotlight-style upper-center placement: impossible to miss, never covers the menu bar.
            let x = f.midX - size.width / 2
            let y = f.minY + f.height * 0.66
            p.setFrameOrigin(NSPoint(x: x, y: y))
        }
        p.orderFrontRegardless()
        HUDRenderFlush.commit(p)
    }

    private func updatePill() {
        guard let p = panel, let cv = pillContent else { return }
        cv.apply(phase: phase, title: titleText, subtitle: subtitleText) { [weak self] in
            self?.cancel()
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

// MARK: - Pure AppKit + CoreAnimation Spotlight-Style Liquid Glass Pill

@MainActor
final class TouchFillPillContentView: NSView {
    private let bg = NSVisualEffectView()
    private let iconBadge = NSView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let escButton = NSButton(title: "esc", target: nil, action: nil)

    private var onCancel: (() -> Void)?
    private var lastPhase: TouchFillPhase?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setupViews()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setupViews() {
        bg.translatesAutoresizingMaskIntoConstraints = false
        bg.material = .hudWindow
        bg.blendingMode = .behindWindow
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 32
        bg.layer?.masksToBounds = true
        bg.layer?.borderWidth = 1
        bg.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
        addSubview(bg)

        iconBadge.translatesAutoresizingMaskIntoConstraints = false
        iconBadge.wantsLayer = true
        iconBadge.layer?.cornerRadius = 21
        bg.addSubview(iconBadge)

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.wantsLayer = true
        iconView.imageScaling = .scaleProportionallyDown
        iconBadge.addSubview(iconView)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.maximumNumberOfLines = 1
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textStack = NSStackView(views: [titleLabel, subtitleLabel])
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1.5
        bg.addSubview(textStack)

        escButton.translatesAutoresizingMaskIntoConstraints = false
        escButton.isBordered = false
        escButton.wantsLayer = true
        escButton.layer?.cornerRadius = 6
        escButton.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
        escButton.font = .monospacedSystemFont(ofSize: 10.5, weight: .medium)
        escButton.contentTintColor = .secondaryLabelColor
        escButton.target = self
        escButton.action = #selector(handleEscClick)
        escButton.toolTip = "Cancel (Esc)"
        bg.addSubview(escButton)

        NSLayoutConstraint.activate([
            bg.leadingAnchor.constraint(equalTo: leadingAnchor),
            bg.trailingAnchor.constraint(equalTo: trailingAnchor),
            bg.topAnchor.constraint(equalTo: topAnchor),
            bg.bottomAnchor.constraint(equalTo: bottomAnchor),

            iconBadge.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 12),
            iconBadge.centerYAnchor.constraint(equalTo: bg.centerYAnchor),
            iconBadge.widthAnchor.constraint(equalToConstant: 42),
            iconBadge.heightAnchor.constraint(equalToConstant: 42),

            iconView.centerXAnchor.constraint(equalTo: iconBadge.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: iconBadge.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 24),
            iconView.heightAnchor.constraint(equalToConstant: 24),

            textStack.leadingAnchor.constraint(equalTo: iconBadge.trailingAnchor, constant: 13),
            textStack.centerYAnchor.constraint(equalTo: bg.centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: escButton.leadingAnchor, constant: -10),

            escButton.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -16),
            escButton.centerYAnchor.constraint(equalTo: bg.centerYAnchor),
            escButton.widthAnchor.constraint(equalToConstant: 34),
            escButton.heightAnchor.constraint(equalToConstant: 21),
        ])
    }

    @objc private func handleEscClick() {
        onCancel?()
    }

    func apply(phase: TouchFillPhase, title: String, subtitle: String, onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
        titleLabel.stringValue = title
        subtitleLabel.stringValue = subtitle
        subtitleLabel.isHidden = subtitle.isEmpty
        escButton.isHidden = (phase != .armed)

        let symbolName: String
        let tint: NSColor
        switch phase {
        case .filled, .copied:
            symbolName = "checkmark.circle.fill"
            tint = .systemGreen
        case .blocked:
            symbolName = "lock.shield.fill"
            tint = .systemOrange
        case .failed:
            symbolName = "xmark.circle.fill"
            tint = .systemRed
        default:
            symbolName = "touchid"
            tint = .controlAccentColor
        }

        let cfg = NSImage.SymbolConfiguration(pointSize: 21, weight: .medium)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
        iconView.contentTintColor = tint
        iconBadge.layer?.backgroundColor = tint.withAlphaComponent(0.16).cgColor

        if lastPhase != phase {
            lastPhase = phase
            animateIcon(for: phase)
        }
    }

    private func animateIcon(for phase: TouchFillPhase) {
        layoutSubtreeIfNeeded()
        guard let layer = iconView.layer else { return }
        layer.removeAllAnimations()
        layer.opacity = 1.0
        layer.transform = CATransform3DIdentity
        switch phase {
        case .armed:
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1.0
            pulse.toValue = 0.42
            pulse.duration = 0.85
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(pulse, forKey: "yogafp.pill.pulse")
        case .filled, .copied:
            let cx = layer.bounds.midX, cy = layer.bounds.midY
            let fromT = CATransform3DTranslate(
                CATransform3DScale(CATransform3DMakeTranslation(cx, cy, 0), 0.62, 0.62, 1),
                -cx, -cy, 0
            )
            let pop = CASpringAnimation(keyPath: "transform")
            pop.fromValue = NSValue(caTransform3D: fromT)
            pop.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            pop.damping = 11
            pop.stiffness = 280
            pop.mass = 0.8
            pop.duration = pop.settlingDuration
            layer.add(pop, forKey: "yogafp.pill.pop")
        case .blocked, .failed:
            let shake = CAKeyframeAnimation(keyPath: "transform.translation.x")
            shake.values = [0, -5, 5, -3, 3, 0]
            shake.duration = 0.28
            layer.add(shake, forKey: "yogafp.pill.shake")
        case .idle:
            break
        }
    }

    func stopAnimations() {
        iconView.layer?.removeAllAnimations()
        lastPhase = nil
    }
}
