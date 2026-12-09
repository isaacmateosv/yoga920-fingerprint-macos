// YogaFPApp.swift — Regular macOS app with dynamic Dock/menu-bar companion lifecycle.
import SwiftUI
import AppKit
import Carbon.HIToolbox
import Darwin

@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    static let shared = MainWindowController()
    private var window: NSWindow?
    weak var model: AppModel?

    func open(model: AppModel) {
        self.model = model
        NSApp.setActivationPolicy(.regular)
        if window == nil {
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 860, height: 640),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            w.title = "YogaFP"
            w.titlebarAppearsTransparent = false
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.contentView = NSHostingView(rootView: MainWindowView(model: model))
            w.center()
            window = w
        }
        model.refresh(checkIntegrations: true)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        guard let model else { return }
        if model.keepInMenuBar {
            // Drop cleanly to menu-bar companion mode so sudo HUD stays available without cluttering the Dock.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                if self.window?.isVisible != true {
                    NSApp.setActivationPolicy(.accessory)
                }
            }
        } else {
            NSApp.terminate(nil)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: AppModel?
    private var didInitialLaunchOpen = false
    private var shouldOpenOnInitialAttach = false

    private func isLaunchedAsLoginItem() -> Bool {
        guard let ev = NSAppleEventManager.shared().currentAppleEvent,
              let prop = ev.paramDescriptor(forKeyword: keyAEPropData) else {
            return false
        }
        return prop.enumCodeValue == keyAELaunchedAsLogInItem
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Never die on SIGPIPE if yogafpd restarts mid-request.
        signal(SIGPIPE, SIG_IGN)
        let args = CommandLine.arguments
        let forceOpen = args.contains("--open")
        let forceBackground = args.contains("--background")
        let loginLaunch = isLaunchedAsLoginItem()
        let startSilent = UserDefaults.standard.object(forKey: "startInMenuBar") == nil
            || UserDefaults.standard.bool(forKey: "startInMenuBar")

        shouldOpenOnInitialAttach = forceOpen || (!forceBackground && !loginLaunch && !startSilent)
        if shouldOpenOnInitialAttach {
            Task { @MainActor in
                self.openInitialWindowIfNeeded()
            }
        } else {
            didInitialLaunchOpen = true
            Task { @MainActor in NSApp.setActivationPolicy(.accessory) }
        }
    }

    @MainActor func attachModel(_ m: AppModel) {
        self.model = m
        openInitialWindowIfNeeded()
    }

    @MainActor private func openInitialWindowIfNeeded() {
        guard !didInitialLaunchOpen, shouldOpenOnInitialAttach, let m = model else { return }
        didInitialLaunchOpen = true
        MainWindowController.shared.open(model: m)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Task { @MainActor in
            if let m = self.model { MainWindowController.shared.open(model: m) }
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }
}

struct CompanionMenuView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var touchFill: TouchFillController

    var body: some View {
        Text("YogaFP · \(model.statusLine)")
        Text("lock: \((model.lockScreen.enabled && model.vhidReady && model.hasUnlockCred) ? "ready" : "off") · passwords: \((model.secureAutoUnlock.enabled && model.vhidReady && model.hasUnlockCred) ? "ready" : "off") · sudo: \(model.sudoEnabled ? "on" : "off") · admin: \(model.adminEnabled ? "on" : "off") · fingers: \(model.fingers.count)/\(model.maxFingers)")
        Divider()
        Button("Open YogaFP…") {
            MainWindowController.shared.open(model: model)
        }
        Button(model.lockScreen.enabled ? "Disable Lock Screen Unlock" : "Enable Lock Screen Unlock") {
            model.lockScreen.enabled.toggle()
        }
        .disabled(!model.enrolled || !model.vhidReady || !model.hasUnlockCred)
        Button(model.secureAutoUnlock.enabled ? "Disable Passwords Auto-Unlock" : "Enable Passwords Auto-Unlock") {
            model.secureAutoUnlock.enabled.toggle()
        }
        .disabled(!model.enrolled || !model.vhidReady || !model.hasUnlockCred)
        Button("Touch Fill (\(touchFill.shortcut.label))") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                touchFill.trigger()
            }
        }
        .disabled(!touchFill.enabled || !touchFill.hasSavedPassword || !model.online || !model.sensorReady || !model.enrolled)
        Button("Test Fingerprint") {
            model.selectedSection = .overview
            MainWindowController.shared.open(model: model)
            model.runInlineTest()
        }
        .disabled(!model.online || !model.sensorReady || !model.enrolled)
        Divider()
        Button("Refresh Status") { model.refresh(checkIntegrations: true) }
        Button("Check for Updates…") { Updates.check() }
        Divider()
        Button("Quit YogaFP") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

@main
struct YogaFPApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            CompanionMenuView(model: model, touchFill: model.touchFill)
        } label: {
            Image(systemName: model.menuBarSymbol)
                .onAppear {
                    delegate.attachModel(model)
                }
        }
    }
}
