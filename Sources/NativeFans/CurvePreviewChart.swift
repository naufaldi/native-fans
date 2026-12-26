import SwiftUI
import SMCKit
import FanCore

/// Linear fan curve preview with a live temperature marker.
struct CurvePreviewChart: View {
    let startTemp: Double
    let fullTemp: Double
    let minRPM: Double
    let maxRPM: Double
    let liveTemp: Double?
    let sensorName: String

    private let minAxisTemp: Double = 20
    private let maxAxisTemp: Double = 105

    private var liveTargetRPM: Double? {
        guard let liveTemp else { return nil }
        return FanCurveMath.targetRPM(
            temperature: liveTemp,
            startTemp: startTemp,
            fullTemp: fullTemp,
            minRPM: minRPM,
            maxRPM: maxRPM
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Response Curve")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let liveTemp, let target = liveTargetRPM {
                    Text("\(sensorName): \(String(format: "%.1f", liveTemp)) °C → \(FanReading.safeRPMText(target)) RPM")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Theme.accent)
                }
            }

            GeometryReader { geo in
                Canvas { ctx, size in
                    let padL: CGFloat = 42
                    let padR: CGFloat = 12
                    let padT: CGFloat = 10
                    let padB: CGFloat = 22
                    let plotW = max(1, size.width - padL - padR)
                    let plotH = max(1, size.height - padT - padB)

                    func xPos(_ temp: Double) -> CGFloat {
                        let safeTemp = temp.isFinite ? temp : minAxisTemp
                        let clamped = min(max(safeTemp, minAxisTemp), maxAxisTemp)
                        let frac = (clamped - minAxisTemp) / (maxAxisTemp - minAxisTemp)
                        return padL + CGFloat(frac) * plotW
                    }

                    func yPos(_ rpm: Double) -> CGFloat {
                        let safeMin = minRPM.isFinite ? minRPM : 0
                        let safeMax = maxRPM.isFinite ? max(maxRPM, safeMin + 1) : safeMin + 1
                        let safeRPM = rpm.isFinite ? rpm : safeMin
                        let span = max(1, safeMax - safeMin)
                        let clamped = min(max(safeRPM, safeMin), safeMax)
                        let frac = (clamped - safeMin) / span
                        return padT + plotH - CGFloat(frac) * plotH
                    }

                    // Subtle grid lines
                    let gridColor = Color.secondary.opacity(0.15)
                    for t in [30.0, 50.0, 70.0, 90.0] {
                        var p = Path()
                        let x = xPos(t)
                        p.move(to: CGPoint(x: x, y: padT))
                        p.addLine(to: CGPoint(x: x, y: padT + plotH))
                        ctx.stroke(p, with: .color(gridColor), lineWidth: 1)
                    }
                    for frac in [0.0, 0.5, 1.0] {
                        var p = Path()
                        let y = padT + plotH * (1 - CGFloat(frac))
                        p.move(to: CGPoint(x: padL, y: y))
                        p.addLine(to: CGPoint(x: padL + plotW, y: y))
                        ctx.stroke(p, with: .color(gridColor), lineWidth: 1)
                    }

                    // Ramp path: (minAxis, minRPM) -> (start, minRPM) -> (full, maxRPM) -> (maxAxis, maxRPM)
                    let p0 = CGPoint(x: xPos(minAxisTemp), y: yPos(minRPM))
                    let pStart = CGPoint(x: xPos(startTemp), y: yPos(minRPM))
                    let pFull = CGPoint(x: xPos(fullTemp), y: yPos(maxRPM))
                    let pEnd = CGPoint(x: xPos(maxAxisTemp), y: yPos(maxRPM))

                    var area = Path()
                    area.move(to: CGPoint(x: p0.x, y: padT + plotH))
                    area.addLine(to: p0)
                    area.addLine(to: pStart)
                    area.addLine(to: pFull)
                    area.addLine(to: pEnd)
                    area.addLine(to: CGPoint(x: pEnd.x, y: padT + plotH))
                    area.closeSubpath()
                    ctx.fill(
                        area,
                        with: .linearGradient(
                            Gradient(colors: [Theme.accent.opacity(0.24), Theme.accent.opacity(0.02)]),
                            startPoint: CGPoint(x: 0, y: padT),
                            endPoint: CGPoint(x: 0, y: padT + plotH)
                        )
                    )

                    var line = Path()
                    line.move(to: p0)
                    line.addLine(to: pStart)
                    line.addLine(to: pFull)
                    line.addLine(to: pEnd)
                    ctx.stroke(line, with: .color(Theme.accent), style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))

                    // Anchor dots for start and full
                    for pt in [pStart, pFull] {
                        let dotRect = CGRect(x: pt.x - 4, y: pt.y - 4, width: 8, height: 8)
                        ctx.fill(Path(ellipseIn: dotRect), with: .color(Theme.accent))
                        ctx.stroke(Path(ellipseIn: dotRect), with: .color(.white.opacity(0.85)), lineWidth: 1.2)
                    }

                    // Live temperature vertical guide + dot
                    if let liveTemp, let target = liveTargetRPM {
                        let lx = xPos(liveTemp)
                        let ly = yPos(target)
                        var guide = Path()
                        guide.move(to: CGPoint(x: lx, y: padT))
                        guide.addLine(to: CGPoint(x: lx, y: padT + plotH))
                        ctx.stroke(guide, with: .color(Theme.temperatureColor(liveTemp).opacity(0.65)), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))

                        let halo = CGRect(x: lx - 7, y: ly - 7, width: 14, height: 14)
                        ctx.fill(Path(ellipseIn: halo), with: .color(Theme.temperatureColor(liveTemp).opacity(0.25)))
                        let dot = CGRect(x: lx - 4, y: ly - 4, width: 8, height: 8)
                        ctx.fill(Path(ellipseIn: dot), with: .color(Theme.temperatureColor(liveTemp)))
                    }

                    // Axis labels
                    let labelStyle = Font.system(size: 10).monospacedDigit()
                    ctx.draw(Text(FanReading.safeRPMText(maxRPM)).font(labelStyle).foregroundStyle(.secondary), at: CGPoint(x: padL - 20, y: padT + 2))
                    ctx.draw(Text(FanReading.safeRPMText(minRPM)).font(labelStyle).foregroundStyle(.secondary), at: CGPoint(x: padL - 20, y: padT + plotH - 2))

                    for t in [30.0, 50.0, 70.0, 90.0] {
                        ctx.draw(Text("\(Int(t))°").font(labelStyle).foregroundStyle(.secondary), at: CGPoint(x: xPos(t), y: padT + plotH + 11))
                    }
                }
            }
            .frame(height: 90)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Theme.subtleSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Theme.border, lineWidth: 1)
            )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Fan curve preview from \(FanReading.safeTempIntText(startTemp)) to \(FanReading.safeTempIntText(fullTemp)) degrees Celsius")
        .accessibilityValue(liveTemp.map { String(format: "Current %.1f degrees Celsius", $0) } ?? "No live reading")
    }
}
