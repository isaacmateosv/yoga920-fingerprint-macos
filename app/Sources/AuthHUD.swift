// AuthHUD.swift — Non-activating floating Touch ID HUD for sudo/PAM and hands-free Passwords Auto-Assist.
import SwiftUI
import AppKit

struct AuthPanelView: View {
    @ObservedObject var model: AppModel

    private var titleText: String {
        if model.authIsAutoAssist {
            return "Unlock \(model.authService ?? "Passwords")"
        }
        if model.authService == "admin" {
            return "Administrator Authentication"
        }
        return "\(model.authService ?? "sudo") requires your fingerprint"
    }

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: model.authPhase == .success ? "checkmark.circle.fill"
                  : model.authPhase == .failure ? "xmark.circle.fill" : "touchid")
                .font(.system(size: 34))
                .foregroundStyle(model.authPhase == .success ? .green : model.authPhase == .failure ? .red : .accentColor)
                .symbolEffect(.pulse, isActive: model.authPhase == .working)

            VStack(alignment: .leading, spacing: 3) {
                Text(titleText)
                    .font(.headline)
                    .lineLimit(1)
                Text(model.authMessage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 10)

            if model.authPhase == .working {
                Button(model.authIsAutoAssist ? "Cancel" : "Use Password") {
                    model.cancelCurrentHUD()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 500)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 1)
        )
    }
}

final class AuthPanel {
    static var panel: NSPanel?

    @MainActor static func show(_ model: AppModel) {
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 500, height: 86),
                            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
            p.isFloatingPanel = true
            p.level = .statusBar
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.hidesOnDeactivate = false
            p.contentView = NSHostingView(rootView: AuthPanelView(model: model))
            panel = p
        }
        if let screen = NSScreen.main, let p = panel {
            let f = screen.visibleFrame
            if let hv = p.contentView { p.setContentSize(hv.fittingSize) }
            p.setFrameOrigin(NSPoint(x: f.midX - p.frame.width / 2, y: f.maxY - p.frame.height - 30))
        }
        panel?.orderFrontRegardless()
    }

    @MainActor static func hide() {
        panel?.orderOut(nil)
    }
}
