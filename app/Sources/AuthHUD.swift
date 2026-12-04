// AuthHUD.swift — Non-activating floating Touch ID HUD during live sudo/PAM prompts.
import SwiftUI
import AppKit

struct AuthPanelView: View {
    @ObservedObject var model: AppModel

    private var iconName: String {
        switch model.authPhase {
        case .success: return "checkmark.circle.fill"
        case .failure: return "xmark.circle.fill"
        default:       return "touchid"
        }
    }

    private var iconColor: Color {
        switch model.authPhase {
        case .success: return .green
        case .failure: return .red
        default:       return .accentColor
        }
    }

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: iconName)
                .font(.system(size: 34))
                .foregroundStyle(iconColor)
                .symbolEffect(.pulse, isActive: model.authPhase == .working)
                .contentTransition(.symbolEffect(.replace))

            VStack(alignment: .leading, spacing: 3) {
                Text(model.authService == "admin" ? "Administrator Authentication" : "\(model.authService ?? "sudo") requires your fingerprint")
                    .font(.headline)
                    .lineLimit(1)
                Text(model.authMessage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 10)

            if model.authPhase == .working {
                Button("Use Password") { model.usePassword() }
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
        .animation(.easeOut(duration: 0.16), value: model.authPhase)
    }
}

final class AuthPanel {
    static var panel: NSPanel?

    @MainActor static var isVisible: Bool { panel != nil }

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
            p.isReleasedWhenClosed = false
            p.contentView = NSHostingView(rootView: AuthPanelView(model: model))
            panel = p
        }
        if let p = panel {
            let mouseLoc = NSEvent.mouseLocation
            let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) }) ?? NSScreen.main ?? NSScreen.screens.first
            if let f = screen?.visibleFrame {
                if let hv = p.contentView { p.setContentSize(hv.fittingSize) }
                p.setFrameOrigin(NSPoint(x: f.midX - p.frame.width / 2, y: f.maxY - p.frame.height - 30))
            }
            p.orderFrontRegardless()
            p.displayIfNeeded()
        }
    }

    @MainActor static func refreshDisplay() {
        guard let p = panel else { return }
        p.contentView?.needsLayout = true
        p.contentView?.needsDisplay = true
        p.displayIfNeeded()
    }

    @MainActor static func hide() {
        guard let p = panel else { return }
        panel = nil
        p.orderOut(nil)
        p.contentView = nil
        p.close()
    }
}
