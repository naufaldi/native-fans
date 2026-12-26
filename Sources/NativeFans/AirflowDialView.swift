import SwiftUI
import AppKit
import QuartzCore
import SMCKit

/// Flowing mint/seafoam air-current ribbons around a precision RPM dial.
/// Uses CoreAnimation CAShapeLayer GPU transform rotation so airflow motion runs on
/// the render server at near-zero CPU overhead, and settles cleanly into static
/// airflow traces when Reduce Motion is active or the window is hidden/occluded.
struct AirflowDialView: View {
    let rpm: Double
    let minRPM: Double
    let maxRPM: Double
    let targetFraction: Double?
    let isAnimating: Bool
    var size: CGFloat = 164

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

    private var reduceMotion: Bool {
        Motion.isReduced(systemReduceMotion)
    }

    private var normalizedSpeed: Double {
        guard rpm.isFinite, minRPM.isFinite, maxRPM.isFinite, maxRPM > minRPM else { return 0 }
        return min(max((rpm - minRPM) / (maxRPM - minRPM), 0), 1)
    }

    private var shouldFlow: Bool {
        isAnimating && !reduceMotion && rpm.isFinite && rpm > 50
    }

    /// Quantized rotation period so minor RPM telemetry jitter never restarts animations
    /// or triggers unnecessary NSViewRepresentable updates.
    private var flowRevolutionSeconds: Double {
        let raw = 16.0 - (normalizedSpeed * 11.5) // ~16s/rev at idle down to ~4.5s/rev at max
        return (raw * 2.0).rounded() / 2.0
    }

    var body: some View {
        ZStack {
            // Animated flowing seafoam/mint airflow ribbons (GPU-composited CALayer rotation)
            AirflowRibbonLayerView(
                shouldFlow: shouldFlow,
                revolutionSeconds: flowRevolutionSeconds,
                size: size
            )
            .frame(width: size, height: size)
            .accessibilityHidden(true)

            // Precision RPM arc track (260 degrees)
            Circle()
                .trim(from: 0.14, to: 0.86)
                .stroke(
                    Color.secondary.opacity(0.14),
                    style: StrokeStyle(lineWidth: 7, lineCap: .round)
                )
                .rotationEffect(.degrees(90))
                .frame(width: size - 24, height: size - 24)

            // Active RPM trace in seafoam-to-mint gradient (no per-tick SwiftUI interpolation)
            Circle()
                .trim(from: 0.14, to: 0.14 + 0.72 * max(0.03, normalizedSpeed))
                .stroke(
                    LinearGradient(
                        colors: [Theme.seafoamDeep, Theme.seafoamMid, Theme.seafoamBright],
                        startPoint: .leading,
                        endPoint: .trailing
                    ),
                    style: StrokeStyle(lineWidth: 7, lineCap: .round)
                )
                .rotationEffect(.degrees(90))
                .frame(width: size - 24, height: size - 24)

            // Target tick marker on the arc when controlled
            if let tf = targetFraction {
                let angleDeg = 140.4 + tf * 259.2
                let rad = angleDeg * .pi / 180.0
                let radius = (size - 24) / 2
                Circle()
                    .fill(Color.primary)
                    .frame(width: 7, height: 7)
                    .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                    .offset(x: cos(rad) * radius, y: sin(rad) * radius)
            }

            // Clear large live RPM number centered inside the airflow dial (no per-tick text interpolation)
            VStack(spacing: 1) {
                Text(FanReading.safeRPMText(rpm))
                    .font(.system(size: max(24, size * 0.205), weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Text("RPM")
                    .font(.caption2.weight(.semibold))
                    .tracking(1.1)
                    .foregroundStyle(Theme.accent)
                Text("\(Int((normalizedSpeed * 100).rounded()))% range")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.top, 1)
            }
        }
        .frame(width: size, height: size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Live fan speed dial")
        .accessibilityValue("\(FanReading.safeRPMText(rpm)) RPM, \(Int((normalizedSpeed * 100).rounded())) percent of range")
    }
}

private struct AirflowRibbonLayerView: NSViewRepresentable {
    let shouldFlow: Bool
    let revolutionSeconds: Double
    let size: CGFloat

    func makeNSView(context: Context) -> AirflowRibbonNSView {
        AirflowRibbonNSView(frame: NSRect(x: 0, y: 0, width: size, height: size))
    }

    func updateNSView(_ nsView: AirflowRibbonNSView, context: Context) {
        nsView.update(shouldFlow: shouldFlow, revolutionSeconds: revolutionSeconds)
    }
}

private final class AirflowRibbonNSView: NSView {
    private let outerStream = CAShapeLayer()
    private let innerStream = CAShapeLayer()
    private var isFlowing = false
    private var currentDuration: Double = 0
    private var lastSide: CGFloat = 0
    private var lastIsDark: Bool?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.addSublayer(outerStream)
        layer?.addSublayer(innerStream)
        rebuildPathsIfNeeded()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        rebuildPathsIfNeeded()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        rebuildPathsIfNeeded()
    }

    private func rebuildPathsIfNeeded() {
        let side = min(bounds.width, bounds.height)
        guard side > 8 else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if abs(side - lastSide) < 0.5 && lastIsDark == isDark {
            return
        }
        lastSide = side
        lastIsDark = isDark

        let center = CGPoint(x: bounds.midX, y: bounds.midY)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let outerR = side * 0.48
        let outerPad = outerR + 4
        outerStream.bounds = CGRect(x: -outerPad, y: -outerPad, width: outerPad * 2, height: outerPad * 2)
        outerStream.position = center
        outerStream.path = CGPath(ellipseIn: CGRect(x: -outerR, y: -outerR, width: outerR * 2, height: outerR * 2), transform: nil)
        outerStream.fillColor = nil
        outerStream.strokeColor = (isDark
            ? NSColor(red: 0.36, green: 0.92, blue: 0.79, alpha: 0.30)
            : NSColor(red: 0.05, green: 0.62, blue: 0.53, alpha: 0.24)).cgColor
        outerStream.lineWidth = 2.0
        outerStream.lineCap = .round
        outerStream.lineDashPattern = [36, 26, 16, 30]

        let innerR = side * 0.365
        let innerPad = innerR + 4
        innerStream.bounds = CGRect(x: -innerPad, y: -innerPad, width: innerPad * 2, height: innerPad * 2)
        innerStream.position = center
        innerStream.path = CGPath(ellipseIn: CGRect(x: -innerR, y: -innerR, width: innerR * 2, height: innerR * 2), transform: nil)
        innerStream.fillColor = nil
        innerStream.strokeColor = (isDark
            ? NSColor(red: 0.14, green: 0.78, blue: 0.68, alpha: 0.22)
            : NSColor(red: 0.05, green: 0.56, blue: 0.50, alpha: 0.18)).cgColor
        innerStream.lineWidth = 1.5
        innerStream.lineCap = .round
        innerStream.lineDashPattern = [22, 24, 12, 28]

        CATransaction.commit()
    }

    func update(shouldFlow: Bool, revolutionSeconds: Double) {
        if !shouldFlow {
            if isFlowing {
                outerStream.removeAnimation(forKey: "flow")
                innerStream.removeAnimation(forKey: "flow")
                isFlowing = false
            }
            return
        }

        if isFlowing && abs(currentDuration - revolutionSeconds) / max(currentDuration, 0.1) < 0.15 {
            return
        }

        let outerAnim = CABasicAnimation(keyPath: "transform.rotation.z")
        outerAnim.fromValue = 0.0
        outerAnim.toValue = -Double.pi * 2.0
        outerAnim.duration = max(4.0, revolutionSeconds)
        outerAnim.repeatCount = .infinity
        outerAnim.isRemovedOnCompletion = false
        outerStream.add(outerAnim, forKey: "flow")

        let innerAnim = CABasicAnimation(keyPath: "transform.rotation.z")
        innerAnim.fromValue = 0.0
        innerAnim.toValue = -Double.pi * 2.0
        innerAnim.duration = max(5.2, revolutionSeconds * 1.35)
        innerAnim.repeatCount = .infinity
        innerAnim.isRemovedOnCompletion = false
        innerStream.add(innerAnim, forKey: "flow")

        isFlowing = true
        currentDuration = revolutionSeconds
    }
}
