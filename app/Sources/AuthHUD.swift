// AuthHUD.swift — Pure AppKit + CoreAnimation non-activating floating Touch ID HUD.
// Uses NSVisualEffectView(state: .active) + direct CALayer animations + explicit CATransaction/event-loop
// flush so every transition ("Touch sensor" -> green check -> dismiss) animates smoothly in WindowServer
// while Terminal (or any other app) stays frontmost and untouched.
import AppKit
import QuartzCore

@MainActor
enum HUDRenderFlush {
    static func commit(_ panel: NSPanel?) {
        if let panel {
            panel.contentView?.needsLayout = true
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.contentView?.needsDisplay = true
            panel.displayIfNeeded()
        }
        CATransaction.flush()
        // Wake NSApplication's event loop so WindowServer commits immediately even while inactive.
        if let wake = NSEvent.otherEvent(
            with: .applicationDefined,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            subtype: 0,
            data1: 0,
            data2: 0
        ) {
            NSApp.postEvent(wake, atStart: false)
        }
    }
}

@MainActor
private final class AuthHUDContentView: NSView {
    private let bg = NSVisualEffectView()
    private let iconBadge = NSView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let cancelButton = NSButton(title: "Use Password", target: nil, action: nil)

    private var onUsePassword: (() -> Void)?
    private var lastPhase: Phase?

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
        bg.layer?.cornerRadius = 16
        bg.layer?.masksToBounds = true
        bg.layer?.borderWidth = 1
        bg.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor
        addSubview(bg)

        iconBadge.translatesAutoresizingMaskIntoConstraints = false
        iconBadge.wantsLayer = true
        iconBadge.layer?.cornerRadius = 22
        bg.addSubview(iconBadge)

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.wantsLayer = true
        iconView.imageScaling = .scaleProportionallyDown
        iconBadge.addSubview(iconView)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.font = .systemFont(ofSize: 12, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.maximumNumberOfLines = 1
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textStack = NSStackView(views: [titleLabel, subtitleLabel])
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        bg.addSubview(textStack)

        cancelButton.translatesAutoresizingMaskIntoConstraints = false
        cancelButton.bezelStyle = .rounded
        cancelButton.controlSize = .regular
        cancelButton.target = self
        cancelButton.action = #selector(handleCancelClick)
        cancelButton.setContentHuggingPriority(.required, for: .horizontal)
        cancelButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        bg.addSubview(cancelButton)

        NSLayoutConstraint.activate([
            bg.leadingAnchor.constraint(equalTo: leadingAnchor),
            bg.trailingAnchor.constraint(equalTo: trailingAnchor),
            bg.topAnchor.constraint(equalTo: topAnchor),
            bg.bottomAnchor.constraint(equalTo: bottomAnchor),

            iconBadge.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 16),
            iconBadge.centerYAnchor.constraint(equalTo: bg.centerYAnchor),
            iconBadge.widthAnchor.constraint(equalToConstant: 44),
            iconBadge.heightAnchor.constraint(equalToConstant: 44),

            iconView.centerXAnchor.constraint(equalTo: iconBadge.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: iconBadge.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 32),
            iconView.heightAnchor.constraint(equalToConstant: 32),

            textStack.leadingAnchor.constraint(equalTo: iconBadge.trailingAnchor, constant: 14),
            textStack.centerYAnchor.constraint(equalTo: bg.centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: cancelButton.leadingAnchor, constant: -12),

            cancelButton.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -16),
            cancelButton.centerYAnchor.constraint(equalTo: bg.centerYAnchor),
        ])
    }

    @objc private func handleCancelClick() {
        onUsePassword?()
    }

    func apply(service: String?, message: String, phase: Phase, onUsePassword: @escaping () -> Void) {
        self.onUsePassword = onUsePassword
        titleLabel.stringValue = (service == "admin")
            ? "Administrator Authentication"
            : "\(service ?? "sudo") requires your fingerprint"
        subtitleLabel.stringValue = message
        cancelButton.isHidden = (phase != .working)

        let symbolName: String
        let tint: NSColor
        switch phase {
        case .success:
            symbolName = "checkmark.circle.fill"
            tint = .systemGreen
        case .failure:
            symbolName = "xmark.circle.fill"
            tint = .systemRed
        default:
            symbolName = "touchid"
            tint = .controlAccentColor
        }

        let cfg = NSImage.SymbolConfiguration(pointSize: 28, weight: .medium)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
        iconView.contentTintColor = tint
        iconBadge.layer?.backgroundColor = tint.withAlphaComponent(0.15).cgColor
        bg.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor

        if lastPhase != phase {
            lastPhase = phase
            animateIcon(for: phase)
        }
    }

    private func animateIcon(for phase: Phase) {
        layoutSubtreeIfNeeded()
        guard let layer = iconView.layer else { return }
        layer.removeAllAnimations()
        layer.opacity = 1.0
        layer.transform = CATransform3DIdentity

        switch phase {
        case .working:
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1.0
            pulse.toValue = 0.42
            pulse.duration = 0.85
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(pulse, forKey: "yogafp.pulse")
        case .success:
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
            layer.add(pop, forKey: "yogafp.pop")
        case .failure:
            let shake = CAKeyframeAnimation(keyPath: "transform.translation.x")
            shake.values = [0, -6, 6, -4, 4, 0]
            shake.duration = 0.30
            shake.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(shake, forKey: "yogafp.shake")
        case .idle:
            break
        }
    }

    func stopAnimations() {
        iconView.layer?.removeAllAnimations()
        lastPhase = nil
    }
}

final class AuthPanel {
    private static var panel: NSPanel?
    private static var content: AuthHUDContentView?

    @MainActor static var isVisible: Bool { panel != nil }

    @MainActor static func show(_ model: AppModel) {
        let size = NSSize(width: 500, height: 76)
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
            let cv = AuthHUDContentView(frame: NSRect(origin: .zero, size: size))
            p.contentView = cv
            panel = p
            content = cv
        }
        guard let p = panel, let cv = content else { return }
        cv.apply(service: model.authService, message: model.authMessage, phase: model.authPhase) { [weak model] in
            model?.usePassword()
        }
        let mouseLoc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) })
            ?? NSScreen.main ?? NSScreen.screens.first
        if let f = screen?.visibleFrame {
            p.setContentSize(size)
            p.setFrameOrigin(NSPoint(x: f.midX - size.width / 2, y: f.maxY - size.height - 28))
        }
        p.orderFrontRegardless()
        HUDRenderFlush.commit(p)
    }

    @MainActor static func update(_ model: AppModel) {
        guard let p = panel, let cv = content else {
            show(model)
            return
        }
        cv.apply(service: model.authService, message: model.authMessage, phase: model.authPhase) { [weak model] in
            model?.usePassword()
        }
        HUDRenderFlush.commit(p)
    }

    @MainActor static func hide() {
        guard let p = panel else { return }
        content?.stopAnimations()
        panel = nil
        content = nil
        p.orderOut(nil)
        p.contentView = nil
        p.close()
        HUDRenderFlush.commit(nil)
    }
}
