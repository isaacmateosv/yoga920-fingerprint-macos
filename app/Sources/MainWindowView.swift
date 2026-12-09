// MainWindowView.swift — Native Touch ID–style macOS app window with 4 sections & inline sheets.
import SwiftUI
import AppKit

struct MainWindowView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        NavigationSplitView {
            List(SidebarSection.allCases, selection: $model.selectedSection) { section in
                HStack {
                    Label(section.rawValue, systemImage: section.symbol)
                    Spacer()
                    if sidebarNeedsAttention(section) {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 7, height: 7)
                    }
                }
                .tag(section)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 195, ideal: 215, max: 250)
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(model.statusColor)
                        .frame(width: 8, height: 8)
                    Text(model.statusLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.bar)
            }
        } detail: {
            Group {
                switch model.selectedSection {
                case .overview:
                    OverviewPane(model: model)
                case .fingerprints:
                    FingerprintsPane(model: model)
                case .integrations:
                    IntegrationsPane(model: model)
                case .activity:
                    ActivityPane(model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        model.refresh(checkIntegrations: true)
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .help("Refresh sensor and integration status")
                }
            }
        }
        .frame(minWidth: 780, minHeight: 540)
        .sheet(item: $model.activeSheet) { sheet in
            OperationSheetView(model: model, sheet: sheet)
        }
    }

    private func sidebarNeedsAttention(_ section: SidebarSection) -> Bool {
        guard model.online else { return false }
        switch section {
        case .fingerprints: return !model.enrolled
        case .integrations: return model.enrolled && (!model.vhidReady || !model.hasUnlockCred)
        default: return false
        }
    }
}

// MARK: - Overview Pane

struct OverviewPane: View {
    @ObservedObject var model: AppModel

    private var needsOnboarding: Bool {
        model.online && (!model.enrolled || !model.vhidReady || !model.hasUnlockCred)
    }

    private var seamlessReady: Bool {
        model.enrolled && model.vhidReady && model.hasUnlockCred
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Hero hardware card
                HStack(spacing: 16) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 64, height: 64)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text("YogaFP Fingerprint Reader")
                                .font(.title2).bold()
                            Text(model.statusLine)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(model.statusColor.opacity(0.15), in: Capsule())
                                .foregroundStyle(model.statusColor)
                        }
                        Text("Synaptics / Validity 06cb:0081 · Lenovo Yoga 920 · \(model.fingers.count) of \(model.maxFingers) fingerprints enrolled")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.online && !model.sensorReady {
                        Button("Reconnect Sensor") { model.reconnectSensor() }
                            .disabled(model.setupBusy)
                    }
                }
                .padding(18)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 14))

                if needsOnboarding {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("Getting Started", systemImage: "checklist")
                                .font(.headline)
                            Spacer()
                            Text("Finish setup for seamless macOS unlock")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        OnboardingStepRow(
                            done: model.enrolled,
                            title: "1. Enroll a fingerprint",
                            subtitle: "Guided 31-touch scan of your fingertip",
                            actionTitle: "Enroll…"
                        ) {
                            model.selectedSection = .fingerprints
                        }
                        Divider()
                        OnboardingStepRow(
                            done: model.vhidReady,
                            title: "2. Install Virtual Keyboard Driver",
                            subtitle: "Lets fingerprint unlock Secure Input & Lock Screen",
                            actionTitle: "Set Up…"
                        ) {
                            model.selectedSection = .integrations
                        }
                        Divider()
                        OnboardingStepRow(
                            done: model.hasUnlockCred,
                            title: "3. Save Mac Account Password (Root Vault)",
                            subtitle: "AES-256-GCM encrypted copy verified via OpenDirectory",
                            actionTitle: "Set Up…"
                        ) {
                            model.selectedSection = .integrations
                        }
                    }
                    .padding(16)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                }

                // Embedded live sensor test pad
                LiveTouchPad(model: model)

                // Touch ID 48-hour password window & attempt counter
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("Touch ID Security Window", systemImage: "lock.rotation")
                            .font(.headline)
                        Spacer()
                        Text("Failed attempts: \(model.failedAttempts)/\(model.failMax)")
                            .font(.caption)
                            .foregroundStyle(model.failedAttempts > 0 ? Color.orange : Color.secondary)
                    }
                    ProgressView(value: model.passwordNeeded == nil ? model.passwordWindowFraction : 0)
                        .tint(model.passwordNeeded == nil ? Color.accentColor : Color.orange)
                    Text(model.passwordRemainingText)
                        .font(.caption)
                        .foregroundStyle(model.passwordNeeded == nil ? Color.secondary : Color.orange)
                }
                .padding(16)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))

                // Quick switches
                VStack(alignment: .leading, spacing: 12) {
                    Text("Quick Controls").font(.headline)

                    if seamlessReady {
                        Toggle(isOn: Binding(
                            get: { model.lockScreen.enabled },
                            set: { model.lockScreen.enabled = $0 }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("macOS Lock Screen").font(.body)
                                Text("Unlock Lock Screen via Virtual HID (AppleKeyStore-safe)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .toggleStyle(.switch)
                    } else {
                        QuickToggleRow(
                            title: "macOS Lock Screen",
                            subtitle: "Requires enrolled finger, Virtual HID driver, and Root Vault",
                            isOn: false,
                            customLabel: "Set Up…",
                            disabled: false
                        ) {
                            model.selectedSection = .integrations
                        }
                    }

                    Divider()

                    if seamlessReady {
                        Toggle(isOn: Binding(
                            get: { model.secureAutoUnlock.enabled },
                            set: { model.secureAutoUnlock.enabled = $0 }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Apple Passwords & System Prompts").font(.body)
                                Text("Auto-unlock Passwords, Keychain Access & CoreAuthUI")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .toggleStyle(.switch)
                    } else {
                        QuickToggleRow(
                            title: "Apple Passwords & System Prompts",
                            subtitle: "Requires enrolled finger, Virtual HID driver, and Root Vault",
                            isOn: false,
                            customLabel: "Set Up…",
                            disabled: false
                        ) {
                            model.selectedSection = .integrations
                        }
                    }

                    Divider()
                    QuickToggleRow(
                        title: "macOS Admin Dialogs",
                        subtitle: model.adminEnabled ? "Active for installers, App Store & System Settings" : "Off — runs a private self-check first",
                        isOn: model.adminEnabled,
                        disabled: !model.enrolled || model.setupBusy
                    ) {
                        if model.adminEnabled { model.disableAdminDialogs() } else { model.enableAdminDialogs() }
                    }
                    Divider()
                    QuickToggleRow(
                        title: "Terminal sudo",
                        subtitle: model.sudoEnabled ? "Active via /etc/pam.d/sudo_local" : "Off — opens guided Terminal window",
                        isOn: model.sudoEnabled,
                        disabled: !model.enrolled || model.setupBusy
                    ) {
                        model.sudoInTerminal(model.sudoEnabled ? "disable-sudo" : "enable-sudo")
                    }
                    Divider()
                    Toggle(isOn: Binding(
                        get: { model.loginItemEnabled },
                        set: { _ in model.toggleLoginItem() }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Start YogaFP at Login").font(.body)
                            Text("Keeps Lock Screen, Passwords & sudo panels ready after reboot")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)
                    .disabled(model.setupBusy)
                    Divider()
                    Toggle(isOn: $model.startInMenuBar) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Start Silently in Menu Bar").font(.body)
                            Text("Runs in the menu bar tray at login without opening the window automatically")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)
                    Divider()
                    Toggle(isOn: $model.keepInMenuBar) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Keep Menu Bar Companion Running When Window Closes").font(.body)
                            Text("Runs silently in the menu bar at ~0% CPU instead of quitting")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)
                }
                .padding(16)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))

                if model.setupBusy || !model.setupLog.isEmpty {
                    SetupLogBox(model: model)
                }
            }
            .padding(24)
        }
    }
}

struct OnboardingStepRow: View {
    let done: Bool
    let title: String
    let subtitle: String
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? Color.green : Color.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.subheadline.weight(.medium))
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if done {
                Text("Done")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.green)
            } else {
                Button(actionTitle, action: action)
                    .controlSize(.small)
            }
        }
    }
}

struct QuickToggleRow: View {
    let title: String
    let subtitle: String
    let isOn: Bool
    var customLabel: String? = nil
    let disabled: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).font(.body)
                    if customLabel == nil {
                        StatusBadgePill(text: isOn ? "Active" : "Off", color: isOn ? .green : .secondary)
                    }
                }
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(customLabel ?? (isOn ? "Disable" : "Enable…"), action: action)
                .disabled(disabled)
        }
    }
}

struct StatusBadgePill: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
    }
}

// MARK: - Fingerprints Pane

struct FingerprintsPane: View {
    @ObservedObject var model: AppModel
    @State private var showingNewFingerPrompt = false
    @State private var newFingerName = ""
    @State private var renamingFinger: String? = nil
    @State private var renameDraft = ""

    private let columns = [GridItem(.adaptive(minimum: 220, maximum: 280), spacing: 14)]

    private func isValidFingerName(_ s: String) -> Bool {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...32).contains(trimmed.count) else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 _.-")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Enrolled Fingerprints").font(.title2).bold()
                        Text("Enroll up to \(model.maxFingers) fingers. Strong matches adaptively learn missed edges over time.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.enrolled {
                        Button(role: .destructive) {
                            model.activeSheet = .deleteAll
                        } label: {
                            Label("Delete All…", systemImage: "trash")
                        }
                        .disabled(!model.online)
                    }
                }

                if !model.enrolled {
                    HStack(spacing: 12) {
                        Image(systemName: "hand.point.up.left.fill")
                            .font(.title2)
                            .foregroundStyle(Color.accentColor)
                        Text("Welcome to YogaFP — enroll your first finger below, then enable Lock Screen, Passwords, and sudo in Integrations & Security.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .padding(14)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                }

                LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
                    ForEach(model.fingerDetails) { finger in
                        FingerCard(
                            detail: finger,
                            canRemove: model.fingerDetails.count > 1,
                            online: model.online,
                            onRename: {
                                renamingFinger = finger.name
                                renameDraft = finger.name
                            },
                            onImprove: {
                                model.activeSheet = .improve(fingerName: finger.name)
                            },
                            onRemove: {
                                model.activeSheet = .remove(fingerName: finger.name)
                            }
                        )
                    }

                    if model.fingerDetails.count < model.maxFingers {
                        Button {
                            newFingerName = suggestedFingerName()
                            showingNewFingerPrompt = true
                        } label: {
                            VStack(spacing: 10) {
                                Image(systemName: "plus.circle.fill")
                                    .font(.system(size: 30))
                                    .foregroundStyle(Color.accentColor)
                                Text(model.enrolled ? "Add Fingerprint" : "Enroll First Fingerprint")
                                    .font(.headline)
                                Text("Guided ~30-touch capture")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, minHeight: 158)
                            .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 14))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14)
                                    .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6]))
                                    .foregroundStyle(.secondary.opacity(0.45))
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(!model.online || !model.sensorReady)
                    }
                }

                // Inline prompt bar for naming a new finger
                if showingNewFingerPrompt {
                    let cleanNew = newFingerName.trimmingCharacters(in: .whitespacesAndNewlines)
                    let newValid = cleanNew.isEmpty || isValidFingerName(cleanNew)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 10) {
                            Text("Finger Name:").font(.headline)
                            TextField("e.g. Right index", text: $newFingerName)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 240)
                                .onSubmit {
                                    guard newValid else { return }
                                    showingNewFingerPrompt = false
                                    model.activeSheet = .enroll(fingerName: cleanNew.isEmpty ? suggestedFingerName() : cleanNew,
                                                                isAdditional: model.enrolled)
                                }
                            Button("Start Guided Enrollment") {
                                showingNewFingerPrompt = false
                                model.activeSheet = .enroll(fingerName: cleanNew.isEmpty ? suggestedFingerName() : cleanNew,
                                                            isAdditional: model.enrolled)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!newValid)
                            Button("Cancel") { showingNewFingerPrompt = false }
                        }
                        if !newValid {
                            Text("Use 1–32 letters, numbers, spaces, . _ or -")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                    .padding(14)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
                }

                // Inline prompt bar for renaming an existing finger
                if let oldName = renamingFinger {
                    let cleanRename = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    let renameValid = isValidFingerName(cleanRename) && cleanRename != oldName
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 10) {
                            Text("Rename \"\(oldName)\":").font(.headline)
                            TextField("New name", text: $renameDraft)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 220)
                                .onSubmit {
                                    guard renameValid else { return }
                                    renamingFinger = nil
                                    model.activeSheet = .rename(oldName: oldName, newName: cleanRename)
                                }
                            Button("Confirm with Finger") {
                                renamingFinger = nil
                                model.activeSheet = .rename(oldName: oldName, newName: cleanRename)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!renameValid)
                            Button("Cancel") { renamingFinger = nil }
                        }
                        if !cleanRename.isEmpty && !isValidFingerName(cleanRename) {
                            Text("Use 1–32 letters, numbers, spaces, . _ or -")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                    .padding(14)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .padding(24)
        }
    }

    private func suggestedFingerName() -> String {
        let candidates = ["Right index", "Left index", "Right thumb", "Left thumb", "Finger 1", "Finger 2", "Finger 3"]
        for c in candidates where !model.fingers.contains(c) { return c }
        return "Finger \(model.fingers.count + 1)"
    }
}

struct FingerCard: View {
    let detail: FingerDetail
    let canRemove: Bool
    let online: Bool
    let onRename: () -> Void
    let onImprove: () -> Void
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                ZStack {
                    Circle()
                        .fill(Color.accentColor.opacity(0.14))
                        .frame(width: 40, height: 40)
                    Image(systemName: "touchid")
                        .font(.system(size: 20))
                        .foregroundStyle(Color.accentColor)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(detail.name).font(.headline).lineLimit(1)
                    Text("\(detail.guided) guided · \(detail.learned) learned")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Divider()

            HStack(spacing: 8) {
                Button("Improve") { onImprove() }
                    .controlSize(.small)
                    .disabled(!online)
                Button("Rename") { onRename() }
                    .controlSize(.small)
                    .disabled(!online)
                Spacer()
                if canRemove {
                    Button(role: .destructive) { onRemove() } label: {
                        Image(systemName: "trash")
                    }
                    .controlSize(.small)
                    .disabled(!online)
                    .help("Remove \(detail.name)")
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 158, alignment: .topLeading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 14))
    }
}

// MARK: - Integrations & Security Pane

struct IntegrationsPane: View {
    @ObservedObject var model: AppModel
    @State private var draftMethod = "best"
    @State private var draftThreshold: Double = 12
    @State private var syncedConfig = false
    @State private var showAdvancedSensitivity = false

    private let coveredRights = [
        "App Store", "Installers", "Admin Prompts", "App Helpers", "System Keychain",
        "Network", "Sharing", "Date & Time", "Energy", "Printing", "Startup Disk", "Time Machine"
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Integrations & Security").font(.title2).bold()

                // Section 1: Prerequisites for seamless unlock (Virtual HID + Root Unlock Vault)
                SeamlessUnlockSetupCard(model: model)

                // Section 2: Where Fingerprint Works
                Text("Where Fingerprint Works")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)

                // 1. macOS Lock Screen Unlock (AKS/Data Protection Safe via Virtual HID)
                LockScreenCard(model: model, controller: model.lockScreen)

                // 2. Apple Passwords & CoreAuthUI Auto-Unlock (Virtual HID)
                PasswordsAutoUnlockCard(model: model, controller: model.secureAutoUnlock)

                // 3. Admin dialogs card
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Label("macOS Admin Dialogs (AuthorizationPlugin)", systemImage: "checkmark.shield")
                            .font(.headline)
                        StatusBadgePill(text: model.adminEnabled ? "Active" : "Off",
                                        color: model.adminEnabled ? .green : .secondary)
                        Spacer()
                        Button(model.adminEnabled ? "Disable" : "Test & Enable…") {
                            if model.adminEnabled { model.disableAdminDialogs() } else { model.enableAdminDialogs() }
                        }
                        .disabled(!model.enrolled || model.setupBusy)
                    }
                    Text("Replaces only the authentication dialog while keeping Apple's authorization rules, timeouts, and password fallback. Covered prompts:")
                        .font(.caption).foregroundStyle(.secondary)
                    FlowBadgeRow(items: coveredRights)
                    Text(model.hasUnlockCred
                         ? "Mac Account Password is saved above — Users & Groups and Privacy & Security can also use fingerprint when synced."
                         : "Users & Groups and Privacy & Security (FileVault) remain password-only unless you save your Mac password in the Root Vault above.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .padding(16)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))

                // 4. sudo card
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Label("Terminal sudo (PAM)", systemImage: "terminal")
                            .font(.headline)
                        StatusBadgePill(text: model.sudoEnabled ? "Active" : "Off",
                                        color: model.sudoEnabled ? .green : .secondary)
                        Spacer()
                        Button(model.sudoEnabled ? "Disable" : "Enable in Terminal…") {
                            model.sudoInTerminal(model.sudoEnabled ? "disable-sudo" : "enable-sudo")
                        }
                        .disabled(!model.enrolled || model.setupBusy)
                    }
                    Text("Uses /etc/pam.d/sudo_local (survives macOS updates). SSH sessions always require your password. macOS restricts edits to /etc/pam.d to Terminal, so enabling opens a guided Terminal window.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(16)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))

                // 5. On-demand Spotlight-style Touch Fill pill
                TouchFillCard(
                    touchFill: model.touchFill,
                    enrolled: model.enrolled,
                    online: model.online,
                    sensorReady: model.sensorReady,
                    vhidReady: model.vhidReady
                )

                // Section 3: Advanced & Security
                Text("Advanced & Security")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)

                DisclosureGroup("Recognition Sensitivity (Advanced)", isExpanded: $showAdvancedSensitivity) {
                    VStack(alignment: .leading, spacing: 12) {
                        Picker("Matching Method", selection: $draftMethod) {
                            Text("Per-touch (best)").tag("best")
                            Text("Assembled map (mosaic)").tag("mosaic")
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: draftMethod) { _, newVal in
                            let floor = Double(model.thresholdMin[newVal] ?? 12)
                            if draftThreshold < floor { draftThreshold = floor }
                        }

                        let floorVal = Double(model.thresholdMin[draftMethod] ?? 12)
                        HStack {
                            Text("Threshold: \(Int(draftThreshold)) inliers")
                                .font(.subheadline)
                                .monospacedDigit()
                            Slider(value: $draftThreshold, in: floorVal...30, step: 1)
                        }
                        HStack {
                            Text("Lower is faster to accept (safe floor: \(Int(floorVal))); higher is stricter.")
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("Apply Setting…") {
                                model.applyMatchingConfig(newMethod: draftMethod, newThreshold: Int(draftThreshold))
                            }
                            .disabled(model.setupBusy || (draftMethod == model.method && Int(draftThreshold) == model.threshold))
                        }
                    }
                    .padding(.top, 8)
                }
                .padding(16)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
                .onAppear { syncDraft() }
                .onChange(of: model.method) { _, _ in syncDraft() }
                .onChange(of: model.threshold) { _, _ in syncDraft() }

                // Security & Privacy Architecture card
                VStack(alignment: .leading, spacing: 6) {
                    Label("Security & Privacy Architecture", systemImage: "lock.shield")
                        .font(.headline)
                    Text("• Hardened Runtime & kernel csops check (`runtime,restrict` + root-only executable verification) guard unlock requests against DYLD or process tampering.")
                    Text("• Frontmost Apple Target verification confirms an Apple-signed prompt (`Passwords`, `CoreAuthUI`, `Keychain Access`, `SecurityAgent`) holds Secure Input on an unlocked screen before releasing keystrokes.")
                    Text("• Mac login credential is AES-256-GCM encrypted in a root-only vault (key in System Keychain); standard admin dialogs never decrypt it unless `Users & Groups` or `Privacy & Security` asks.")
                    Text("• Full SIP & AppleKeyStore / Data Protection stay 100% intact: `/etc/pam.d/screensaver*` is never touched, and raw fingerprint images never leave RAM.")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(16)
                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 12))

                if model.setupBusy || !model.setupLog.isEmpty {
                    SetupLogBox(model: model)
                }
            }
            .padding(24)
        }
    }

    private func syncDraft() {
        draftMethod = model.method
        draftThreshold = Double(model.threshold)
        syncedConfig = true
    }
}

struct SeamlessUnlockSetupCard: View {
    @ObservedObject var model: AppModel
    @State private var showingSheet = false
    @State private var draftPassword = ""
    @State private var busy = false
    @State private var errorMsg: String? = nil

    private var allReady: Bool {
        model.vhidReady && model.hasUnlockCred
    }

    private var driverBadge: (text: String, color: Color) {
        if model.vhidReady { return ("Active", .green) }
        if !model.vhidInstalled { return ("Install Needed", .orange) }
        if model.vhidReason == "driver_not_approved" { return ("Approve Extension", .orange) }
        return ("Not Ready", .orange)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label("Seamless Unlock Setup", systemImage: "key.shield")
                    .font(.headline)
                StatusBadgePill(text: allReady ? "Seamless Unlock Ready" : "Setup Needed",
                                color: allReady ? .green : .orange)
                Spacer()
                Button("Refresh") { model.refresh(checkIntegrations: true) }
                    .controlSize(.small)
            }

            Divider()

            // Step 1: Virtual Keyboard Driver
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("1. Virtual Keyboard Driver")
                        .font(.subheadline.weight(.semibold))
                    StatusBadgePill(text: driverBadge.text, color: driverBadge.color)
                    Spacer()
                    if !model.vhidInstalled || !model.vhidReady {
                        Button(model.vhidInstalled ? "Re-run Setup…" : "Install Driver…") {
                            model.enableVirtualHID()
                        }
                        .controlSize(.small)
                        .disabled(model.setupBusy)
                        if model.vhidReason == "driver_not_approved" {
                            Button("Open Driver Extensions…") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .controlSize(.small)
                        }
                    }
                }
                Text(model.vhidReady
                     ? "Karabiner DriverKit Virtual HID is active (protocol v7) for Secure Input & Lock Screen."
                     : "Installs the Apple-notarized DriverKit virtual keyboard driver required for Lock Screen & Apple Passwords.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()

            // Step 2: Mac Account Password (Root Vault)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("2. Mac Account Password (Root Vault)")
                        .font(.subheadline.weight(.semibold))
                    StatusBadgePill(text: model.hasUnlockCred ? "Saved" : "Not Set",
                                    color: model.hasUnlockCred ? .green : .orange)
                    Spacer()
                    if model.hasUnlockCred && model.adminEnabled {
                        Button("Sync System Settings Panes") {
                            model.syncAdminPanes()
                        }
                        .controlSize(.small)
                        .disabled(model.setupBusy)
                    }
                    Button(model.hasUnlockCred ? "Update Password…" : "Save Password…") {
                        draftPassword = ""
                        errorMsg = nil
                        showingSheet = true
                    }
                    .controlSize(.small)
                    .disabled(!model.online)
                    if model.hasUnlockCred {
                        Button("Clear", role: .destructive) {
                            model.clearUnlockCred()
                        }
                        .controlSize(.small)
                        .disabled(!model.online)
                    }
                }
                Text("Verified against OpenDirectory and encrypted in a root-only AES-256-GCM vault (/Library/Application Support/yoga-fp/creds) with its key in System Keychain.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
        .sheet(isPresented: $showingSheet) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Save macOS Login Password")
                    .font(.title3.bold())
                Text("Verified locally against OpenDirectory and encrypted by root (`yogafpd`) in `/Library/Application Support/yoga-fp/creds`. Only released after a live fingerprint match and security target check.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                SecureField("macOS Account Password", text: $draftPassword)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { submit() }
                if let errorMsg {
                    Text(errorMsg)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                HStack {
                    Spacer()
                    Button("Cancel") {
                        draftPassword = ""
                        showingSheet = false
                    }
                    .keyboardShortcut(.cancelAction)
                    Button(busy ? "Verifying…" : "Verify & Save") { submit() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(draftPassword.isEmpty || busy)
                }
            }
            .padding(22)
            .frame(width: 390)
        }
    }

    private func submit() {
        guard !draftPassword.isEmpty, !busy else { return }
        busy = true
        errorMsg = nil
        let pw = draftPassword
        model.setUnlockCred(password: pw) { ok, err in
            busy = false
            if ok {
                draftPassword = ""
                showingSheet = false
            } else {
                errorMsg = err ?? "Incorrect password"
            }
        }
    }
}

struct LockScreenCard: View {
    @ObservedObject var model: AppModel
    @ObservedObject var controller: LockScreenController

    private var badge: (text: String, color: Color) {
        if !controller.enabled { return ("Off", .secondary) }
        if model.vhidReady && model.hasUnlockCred && model.enrolled { return ("AKS Safe · Ready", .green) }
        return ("Setup Needed", .orange)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label("macOS Lock Screen", systemImage: "lock.display")
                    .font(.headline)
                StatusBadgePill(text: badge.text, color: badge.color)
                Spacer()
                Toggle("Enable Lock Screen Unlock", isOn: $controller.enabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            Text("Rest or tap your finger on the Lock Screen (`⌃⌘Q` or sleep wake) to unlock seamlessly without modifying `/etc/pam.d/screensaver*` — keeps AppleKeyStore, Data Protection, Share Sheet, Siri, and AirDrop 100% unlocked.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle("Clear stray characters before typing password (⌘A + Backspace)", isOn: $controller.clearFieldBeforeTyping)
                .font(.subheadline)
                .toggleStyle(.checkbox)

            if !model.vhidReady || !model.hasUnlockCred {
                Text("Complete Steps 1 & 2 in Seamless Unlock Setup above to activate Lock Screen unlock.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct PasswordsAutoUnlockCard: View {
    @ObservedObject var model: AppModel
    @ObservedObject var controller: SecureAutoUnlockController

    private var statusBadge: (text: String, color: Color) {
        if !controller.enabled { return ("Off", .secondary) }
        if model.vhidReady && model.hasUnlockCred && model.enrolled { return ("Ready", .green) }
        return ("Setup Needed", .orange)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label("Apple Passwords & Secure Prompts", systemImage: "key.fill")
                    .font(.headline)
                StatusBadgePill(text: statusBadge.text, color: statusBadge.color)
                Spacer()
                Toggle("Auto-Unlock Passwords", isOn: $controller.enabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            Text("Hands-free fingerprint unlock whenever Apple Passwords, Keychain Access, or a system `CoreAuthUI` prompt is frontmost and waiting in Secure Event Input (zero idle CPU, layout-aware typing).")
                .font(.caption)
                .foregroundStyle(.secondary)

            if !model.vhidReady || !model.hasUnlockCred {
                Text("Complete Steps 1 & 2 in Seamless Unlock Setup above to activate Passwords auto-unlock.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct TouchFillCard: View {
    @ObservedObject var touchFill: TouchFillController
    let enrolled: Bool
    let online: Bool
    let sensorReady: Bool
    let vhidReady: Bool

    @State private var showingPasswordSheet = false
    @State private var draftLabel = "Work VPN"
    @State private var draftPassword = ""
    @State private var saveError = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label("Touch Fill Anywhere", systemImage: "sparkles.rectangle.stack")
                    .font(.headline)
                Text(touchFill.shortcut.label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
                Spacer()
                Toggle("Enable Touch Fill", isOn: $touchFill.enabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(!touchFill.hasSavedPassword || !enrolled)
            }

            Text("Press \(touchFill.shortcut.label) in any browser, VPN, Electron, or app password field to open a Spotlight-style pill, touch the sensor, and fill — zero background polling. Uses your user Login Keychain (separate from your Mac account password in the Root Vault above). Press ↑/↓ or Tab while armed to switch entries.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if !touchFill.entries.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(touchFill.entries, id: \.self) { label in
                            let selected = (label == touchFill.selectedLabel)
                            HStack(spacing: 4) {
                                Button {
                                    touchFill.selectedLabel = label
                                } label: {
                                    Text(label)
                                        .font(.caption.weight(selected ? .semibold : .regular))
                                }
                                .buttonStyle(.plain)
                                Button {
                                    touchFill.removePassword(label: label)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("Remove \(label)")
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(selected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12), in: Capsule())
                            .overlay(
                                Capsule().strokeBorder(selected ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1)
                            )
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                Button(touchFill.hasSavedPassword ? "Add / Update Entry…" : "Save Password…") {
                    draftLabel = touchFill.hasSavedPassword ? "" : "Work VPN"
                    draftPassword = ""
                    saveError = false
                    showingPasswordSheet = true
                }
                if touchFill.hasSavedPassword {
                    Button("Try Pill") {
                        touchFill.trigger()
                    }
                    .disabled(!touchFill.enabled || !online || !sensorReady || !enrolled)
                    Button("Clear All", role: .destructive) {
                        touchFill.removePassword()
                    }
                }
                Spacer()
                Picker("Shortcut", selection: $touchFill.shortcut) {
                    ForEach(TouchFillShortcut.allCases) { s in
                        Text(s.description).tag(s)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 195)
            }

            if touchFill.hasSavedPassword {
                Divider()
                Toggle("Press Return automatically after pasting", isOn: $touchFill.autoReturn)
                    .font(.subheadline)
                    .toggleStyle(.checkbox)

                HStack(spacing: 8) {
                    let ready = touchFill.accessibilityGranted || vhidReady
                    Image(systemName: ready ? "checkmark.circle.fill" : "exclamationmark.circle")
                        .foregroundStyle(ready ? .green : .orange)
                    Text(touchFill.accessibilityGranted
                         ? "Auto-paste ready · restores your previous clipboard automatically"
                         : (vhidReady
                            ? "Auto-fill ready via Virtual HID · no Accessibility permission needed"
                            : "Copy-only mode (⌘V) · grant Accessibility to auto-paste (if already on after an update, remove − and re-add YogaFP)"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !touchFill.accessibilityGranted && !vhidReady {
                        Button("Enable Auto-Paste…") {
                            TouchFillPaster.requestAccessibility()
                        }
                        .controlSize(.small)
                        Button("Check") {
                            touchFill.refreshStatus()
                        }
                        .controlSize(.small)
                    }
                }
            }

            Text("Stored only in your encrypted macOS Login Keychain (`WhenUnlockedThisDeviceOnly`).")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
        .onAppear { touchFill.refreshStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            touchFill.refreshStatus()
        }
        .sheet(isPresented: $showingPasswordSheet) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Save Touch Fill Entry")
                    .font(.title3.bold())
                Text("Saved locally in your encrypted macOS Login Keychain (`WhenUnlockedThisDeviceOnly`). Only read after your fingerprint matches.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Label (e.g. Mac Login, Work VPN, SSH)", text: $draftLabel)
                    .textFieldStyle(.roundedBorder)
                SecureField("Password / Secret", text: $draftPassword)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { saveDraft() }
                if saveError {
                    Text("Could not save to Login Keychain. Please try again.")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                HStack {
                    Spacer()
                    Button("Cancel") {
                        draftPassword = ""
                        showingPasswordSheet = false
                    }
                    .keyboardShortcut(.cancelAction)
                    Button("Save") { saveDraft() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(draftPassword.isEmpty || draftLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(22)
            .frame(width: 380)
        }
    }

    private func saveDraft() {
        let label = draftLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, !draftPassword.isEmpty else { return }
        if touchFill.savePassword(draftPassword, label: label) {
            draftPassword = ""
            saveError = false
            showingPasswordSheet = false
        } else {
            saveError = true
        }
    }
}

struct FlowBadgeRow: View {
    let items: [String]
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(items, id: \.self) { item in
                Text(item)
                    .font(.caption2)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .frame(maxWidth: .infinity)
                    .background(.quaternary, in: Capsule())
            }
        }
    }
}

// MARK: - Activity & Diagnostics Pane

struct ActivityPane: View {
    @ObservedObject var model: AppModel
    @State private var copied = false

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .medium
        f.dateStyle = .short
        return f
    }()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text("Activity & Diagnostics").font(.title2).bold()
                    Spacer()
                    Button(copied ? "Copied ✓" : "Copy Diagnostics") {
                        model.copyDiagnostics()
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                    }
                    Button("Check for Updates…") { Updates.check() }
                }

                // System health grid
                VStack(alignment: .leading, spacing: 8) {
                    Text("System Health").font(.headline)
                    HealthRow(label: "Root Daemon (yogafpd)", ok: model.online,
                              detail: model.online ? "v\(model.daemonVersion) · /var/run/yogafpd.sock (root)" : "Offline")
                    HealthRow(label: "USB Sensor (06cb:0081)", ok: model.sensorReady,
                              detail: model.sensorReady ? "Paired & ready" : (model.sensorPresent ? "Detected, initializing" : "Not detected"))
                    HealthRow(label: "Terminal sudo PAM", ok: model.sudoEnabled, detail: model.sudoEnabled ? "Enabled" : "Disabled")
                    HealthRow(label: "Admin Dialog Plugin", ok: model.adminEnabled, detail: model.adminEnabled ? "Enabled" : "Disabled")
                    HealthRow(label: "Root Unlock Vault", ok: model.hasUnlockCred, detail: model.hasUnlockCred ? "Saved (OD-verified)" : "Not set")
                    HealthRow(label: "Virtual HID Driver", ok: model.vhidReady, detail: model.vhidReady ? "Active (protocol v7)" : model.vhidReason)
                    HealthRow(label: "Passwords Auto-Unlock", ok: model.secureAutoUnlock.enabled && model.vhidReady && model.hasUnlockCred,
                              detail: !model.secureAutoUnlock.enabled ? "Off" : ((model.vhidReady && model.hasUnlockCred) ? "Active" : "Setup needed"))
                    HealthRow(label: "Lock Screen Unlock", ok: model.lockScreen.enabled && model.vhidReady && model.hasUnlockCred,
                              detail: !model.lockScreen.enabled ? "Off" : ((model.vhidReady && model.hasUnlockCred) ? "Active (AKS-safe)" : "Setup needed"))
                    HealthRow(label: "Active Keyboard Layout", ok: true,
                              detail: KeyboardLayoutInfo.current().layoutId ?? "System Default")
                    HealthRow(label: "Security Hardening", ok: true,
                              detail: "Hardened Runtime · Apple Target Guard")
                }
                .padding(16)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))

                // Recent activity log (in memory only)
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Recent Activity (This Session)").font(.headline)
                        Spacer()
                        Text("In-memory metadata only · no images").font(.caption2).foregroundStyle(.secondary)
                    }
                    if model.history.isEmpty {
                        Text("No fingerprint activity recorded since yogafpd started.")
                            .font(.callout).foregroundStyle(.secondary)
                            .padding(.vertical, 8)
                    } else {
                        ForEach(model.history) { item in
                            HStack(spacing: 10) {
                                Image(systemName: item.isPositive ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                    .foregroundStyle(item.isPositive ? .green : .orange)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.displayService).font(.subheadline.weight(.medium))
                                    Text(item.displayOutcome).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(Self.timeFmt.string(from: item.timestamp))
                                    .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                            }
                            if item.id != model.history.last?.id { Divider() }
                        }
                    }
                }
                .padding(16)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))

                HStack {
                    Text("YogaFP \(Updates.current) · MIT License · Created by isaacmateosv")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("GitHub Repository") { NSWorkspace.shared.open(repoURL) }
                        .buttonStyle(.link)
                }
            }
            .padding(24)
        }
    }
}

struct HealthRow: View {
    let label: String
    let ok: Bool
    let detail: String

    var body: some View {
        HStack {
            Image(systemName: ok ? "checkmark.circle.fill" : "minus.circle.fill")
                .foregroundStyle(ok ? Color.green : Color.secondary)
            Text(label).font(.subheadline)
            Spacer()
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct SetupLogBox: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if model.setupBusy { ProgressView().controlSize(.small) }
                Text(model.setupBusy ? "Working…" : "Output").font(.caption.weight(.semibold))
                Spacer()
                if !model.setupBusy {
                    Button("Clear") { model.setupLog = "" }.controlSize(.mini)
                }
            }
            ScrollView {
                Text(model.setupLog)
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(height: 96)
        }
        .padding(10)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - Inline Operation Sheet (Enroll / Improve / Rename / Remove / Delete)

struct OperationSheetView: View {
    @ObservedObject var model: AppModel
    let sheet: ActiveSheet
    @Environment(\.dismiss) private var dismiss
    @State private var started = false

    private var isEnrollmentLike: Bool {
        switch sheet {
        case .enroll, .improve: return true
        default: return false
        }
    }

    var body: some View {
        VStack(spacing: 16) {
            Text(model.opTitle).font(.title3.bold())

            if isEnrollmentLike {
                FingerprintRidgeView(
                    progress: model.opProgress,
                    regionDone: model.regionDone,
                    currentRegion: model.currentRegion,
                    phase: model.opPhase
                )
                ProgressView(value: model.opProgress).frame(width: 240)
                if let p = model.pieces {
                    Text(p == 1 ? "Assembled into 1 seamless map" : "Assembled into \(p) pieces — overlap your touches slightly more")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Image(systemName: model.opPhase == .success ? "checkmark.circle.fill"
                      : model.opPhase == .failure ? "xmark.circle.fill" : "touchid")
                    .font(.system(size: 56))
                    .foregroundStyle(model.opPhase == .success ? .green : model.opPhase == .failure ? .red : .accentColor)
                    .symbolEffect(.pulse, isActive: model.opPhase == .working)
                    .padding(.vertical, 12)
            }

            Text(model.opMessage)
                .multilineTextAlignment(.center)
                .foregroundStyle(model.opPhase == .failure ? Color.red : Color.primary)
                .frame(minHeight: 38)

            HStack(spacing: 12) {
                if model.opPhase == .working {
                    Button("Cancel") {
                        model.cancelOperation()
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                } else {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(28)
        .frame(width: 390)
        .onAppear {
            guard !started else { return }
            started = true
            switch sheet {
            case .enroll(let name, let add): model.startEnrollment(fingerName: name, isAdditional: add)
            case .improve(let name): model.startImprove(fingerName: name)
            case .rename(let old, let new): model.startRename(oldName: old, newName: new)
            case .remove(let name): model.startRemove(fingerName: name)
            case .deleteAll: model.startDeleteAll()
            }
        }
        .onDisappear {
            if model.opPhase == .working { model.cancelOperation() }
        }
    }
}
