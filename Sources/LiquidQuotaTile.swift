import SwiftUI

enum IslandPalette {
    static func tint(_ red: Double, _ green: Double, _ blue: Double, saturation: Double) -> Color {
        let neutral = red * 0.2126 + green * 0.7152 + blue * 0.0722
        func channel(_ value: Double) -> Double {
            min(1, max(0, neutral + (value - neutral) * saturation))
        }
        return Color(red: channel(red), green: channel(green), blue: channel(blue))
    }
}

struct LiquidQuotaTile: View {
    let provider: QuotaProvider
    let remaining: Int?
    let saturation: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var accent: Color {
        provider == .codex ? IslandPalette.tint(0.23, 0.59, 0.97, saturation: saturation)
            : IslandPalette.tint(0.59, 0.35, 0.98, saturation: saturation)
    }

    var body: some View {
        let tile = RoundedRectangle(cornerRadius: 17)
        ZStack(alignment: .bottomLeading) {
            tile.fill(LinearGradient(colors: [.white, Color(white: 0.79)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
            AgentIcon(provider: provider, size: 68, saturation: saturation, fillsTile: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let remaining {
                let fraction = Double(remaining) / 100
                TimelineView(.animation(minimumInterval: 1.0 / 20,
                                        paused: reduceMotion || remaining == 0)) { timeline in
                    LiquidLevel(fraction: fraction, tint: accent,
                                time: reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate)
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.65), value: fraction)
            }
            Text(remaining.map { "\($0)%" } ?? "—")
                .font(.system(size: 13, weight: .heavy, design: .rounded)).monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(IslandPalette.tint(0.065, 0.11, 0.19, saturation: saturation), in: Capsule())
                .padding(5)
        }
        .frame(width: 68, height: 68)
        .clipShape(tile)
        .overlay { tile.strokeBorder(.white.opacity(0.54), lineWidth: 1) }
        .accessibilityHidden(true)
    }
}

private struct LiquidLevel: View, Animatable {
    var fraction: Double
    let tint: Color
    let time: TimeInterval

    var animatableData: Double {
        get { fraction }
        set { fraction = newValue }
    }

    var body: some View {
        Canvas { context, size in
            guard fraction > 0 else { return }
            let edge = size.height * (1 - fraction)
            let amplitude = min(2.8, fraction * 16, (1 - fraction) * 26)
            let timePhase = time.truncatingRemainder(dividingBy: 120) * .pi
            let back = surface(width: size.width, edge: edge - amplitude * 0.65,
                               amplitude: amplitude * 0.8, phase: -timePhase * (2.0 / 3.0))
            let front = surface(width: size.width, edge: edge,
                                amplitude: amplitude, phase: timePhase * (2.0 / 5.0))
            let backWater = fillPath(from: back, size: size)
            let frontWater = fillPath(from: front, size: size)
            context.fill(backWater, with: .color(tint.opacity(0.23)))
            context.fill(frontWater, with: .linearGradient(
                Gradient(colors: [tint.opacity(0.30), tint.opacity(0.67)]),
                startPoint: CGPoint(x: 0, y: edge),
                endPoint: CGPoint(x: size.width * 0.65, y: max(edge + 1, size.height))))
            if amplitude > 0.1 {
                context.stroke(back, with: .color(.white.opacity(0.25)), lineWidth: 0.6)
                context.stroke(front, with: .color(.white.opacity(0.72)), lineWidth: 0.8)
            }

            var bubbles = context
            bubbles.clip(to: frontWater)
            let depth = size.height - edge
            guard depth >= 6 else { return }
            for (index, column) in [0.17, 0.35, 0.51, 0.68, 0.76, 0.88].enumerated() {
                let period = 6.0 + Double(index) * 0.75
                let offset = Double(index) * 0.29
                let rise = (time / period + offset).truncatingRemainder(dividingBy: 1)
                let diameter = 2.5 + Double(index % 3) * 0.7
                let x = size.width * column + sin(timePhase * (2.0 / 3.0) + Double(index)) * 1.75
                let rect = CGRect(x: x, y: size.height - rise * depth, width: diameter, height: diameter)
                let alpha = min(1, rise * 5, (1 - rise) * 5) * 0.58
                bubbles.stroke(Path(ellipseIn: rect), with: .color(.white.opacity(alpha)), lineWidth: 0.65)
            }
        }
    }

    private func surface(width: CGFloat, edge: CGFloat, amplitude: CGFloat, phase: Double) -> Path {
        Path { path in
            for step in 0...24 {
                let position = Double(step) / 24
                let offset = sin(position * 2 * .pi + phase) * amplitude
                let point = CGPoint(x: width * position, y: max(0, edge + offset))
                if step == 0 { path.move(to: point) }
                else { path.addLine(to: point) }
            }
        }
    }

    private func fillPath(from surface: Path, size: CGSize) -> Path {
        var result = surface
        result.addLine(to: CGPoint(x: size.width, y: size.height))
        result.addLine(to: CGPoint(x: 0, y: size.height))
        result.closeSubpath()
        return result
    }
}
