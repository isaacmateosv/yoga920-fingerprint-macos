// FingerprintVisuals.swift — Touch ID–style ridge animations and live test pad.
import SwiftUI

struct FingerprintRidgeView: View {
    let progress: Double
    let regionDone: [String: Int]
    let currentRegion: String?
    let phase: Phase

    private let spots: [String: CGPoint] = [
        "tip": CGPoint(x: 0.50, y: 0.16),
        "upper_left": CGPoint(x: 0.30, y: 0.30),
        "upper_right": CGPoint(x: 0.70, y: 0.30),
        "center": CGPoint(x: 0.50, y: 0.49),
        "left": CGPoint(x: 0.27, y: 0.58),
        "right": CGPoint(x: 0.73, y: 0.58),
        "lower": CGPoint(x: 0.50, y: 0.78),
        "rot_ccw": CGPoint(x: 0.16, y: 0.90),
        "rot_cw": CGPoint(x: 0.84, y: 0.90),
    ]

    var body: some View {
        ZStack {
            // Touch ID concentric ridge ring base
            ForEach(0..<6, id: \.self) { ring in
                let lit = phase == .success || progress >= (Double(ring) / 6.0)
                Capsule()
                    .trim(from: 0, to: phase == .success ? 1.0 : min(1.0, max(0.08, (progress * 6.0) - Double(ring))))
                    .stroke(
                        phase == .success ? Color.green : (phase == .failure ? Color.red : Color.accentColor),
                        style: StrokeStyle(lineWidth: 2.5, lineCap: .round)
                    )
                    .opacity(lit ? 0.85 : 0.14)
                    .frame(width: 44 + CGFloat(ring) * 18, height: 64 + CGFloat(ring) * 22)
                    .animation(.easeOut(duration: 0.3), value: progress)
            }

            // Subtle unlit ridge guide
            ForEach(0..<6, id: \.self) { ring in
                Capsule()
                    .stroke(.secondary.opacity(0.16), lineWidth: 1.5)
                    .frame(width: 44 + CGFloat(ring) * 18, height: 64 + CGFloat(ring) * 22)
            }

            // Region hotspot overlay during guided enrollment
            if !regionDone.isEmpty || currentRegion != nil {
                GeometryReader { g in
                    let w = g.size.width, h = g.size.height
                    ForEach(regionOrder, id: \.self) { r in
                        if let p = spots[r] {
                            let target = Double(regionTargets[r] ?? 1)
                            let done = Double(regionDone[r] ?? 0)
                            let frac = min(1.0, done / target)
                            let active = currentRegion == r
                            if r.hasPrefix("rot") {
                                Image(systemName: r == "rot_cw" ? "arrow.clockwise.circle.fill" : "arrow.counterclockwise.circle.fill")
                                    .font(.system(size: 16))
                                    .foregroundStyle(frac >= 1 ? Color.green : (active ? Color.accentColor : Color.secondary.opacity(0.4)))
                                    .scaleEffect(active ? 1.2 : 1.0)
                                    .position(x: p.x * w, y: p.y * h)
                            } else {
                                Circle()
                                    .fill((frac >= 1 ? Color.green : Color.accentColor).opacity(active ? 0.45 : 0.12 + 0.38 * frac))
                                    .overlay(Circle().stroke(active ? Color.accentColor : .clear, lineWidth: 2))
                                    .frame(width: active ? 22 : 16, height: active ? 22 : 16)
                                    .position(x: p.x * w, y: p.y * h)
                                    .animation(.easeInOut(duration: 0.25), value: active)
                            }
                        }
                    }
                }
                .frame(width: 150, height: 196)
            }
        }
        .frame(width: 160, height: 204)
        .accessibilityLabel("Fingerprint enrollment progress")
    }
}

struct LiveTouchPad: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(ringColor.opacity(0.12))
                    .frame(width: 64, height: 64)
                Circle()
                    .stroke(ringColor.opacity(model.testPhase == .working ? 0.9 : 0.35), lineWidth: 2.5)
                    .frame(width: 64, height: 64)
                Image(systemName: iconName)
                    .font(.system(size: 30, weight: .regular))
                    .foregroundStyle(ringColor)
                    .symbolEffect(.pulse, isActive: model.testPhase == .working)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Live Sensor Test")
                    .font(.headline)
                Text(model.testMessage)
                    .font(.subheadline)
                    .foregroundStyle(model.testPhase == .failure ? Color.red : Color.secondary)
                    .lineLimit(2)
            }

            Spacer()

            if model.testPhase == .working {
                Button {
                    model.cancelOperation()
                } label: {
                    Text("Stop").frame(minWidth: 88)
                }
            } else {
                Button {
                    model.runInlineTest()
                } label: {
                    Text("Test Sensor").frame(minWidth: 88)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.online || !model.sensorReady || !model.enrolled)
            }
        }
        .settingsCard()
    }

    private var ringColor: Color {
        switch model.testPhase {
        case .working: return .accentColor
        case .success: return .green
        case .failure: return .red
        case .idle: return model.enrolled && model.sensorReady ? .accentColor : .secondary
        }
    }

    private var iconName: String {
        switch model.testPhase {
        case .success: return "checkmark.circle.fill"
        case .failure: return "xmark.circle.fill"
        default: return "touchid"
        }
    }
}
