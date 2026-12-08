import AppKit
import SwiftUI

/// TokenHell-style tokens: flat ink on the glass, hairline dividers, a fixed categorical
/// palette for identities and four status bands for limits.
enum Theme {
    // Ink and surfaces, as opacities of the label color so they follow light/dark, glass tint,
    // Increase Contrast, and Reduce Transparency.
    static let hair = adaptiveInk(normal: 0.09, highContrast: 0.22, opaque: 0.14)
    static let fill1 = adaptiveInk(normal: 0.05, highContrast: 0.09, opaque: 0.08)
    static let fill2 = adaptiveInk(normal: 0.10, highContrast: 0.16, opaque: 0.14)
    static let track = adaptiveInk(normal: 0.10, highContrast: 0.18, opaque: 0.14)
    static let cardBorder = adaptiveInk(normal: 0, highContrast: 0.24, opaque: 0.08)

    // Categorical palette (light, dark).
    static let s1 = dynamic(0x2A78D6, 0x3987E5)  // blue
    static let s2 = dynamic(0xEB6834, 0xD95926)  // orange
    static let s3 = dynamic(0x1BAF7A, 0x199E70)  // green

    // Status bands (deeper in light mode so text and glyphs remain legible on bright Liquid Glass).
    static let good = dynamic(0x0A8A0A, 0x0CA30C)
    static let warning = dynamic(0xB87300, 0xFAB219)
    static let serious = dynamic(0xD9612A, 0xEC835A)
    static let critical = dynamic(0xC93434, 0xE66767)

    /// Identity color per provider in a color theme, for chart stacks, the spend bar and list bars (graphite is
    /// drawn by `SpendPalette`). Each theme has a light and a dark color per provider, deeper on light glass so
    /// sparse dither cells still read, brighter on dark where they glow.
    static func color(for provider: ProviderID, in colors: SpendColors) -> Color {
        Color(nsColor: nsColor(for: provider, in: colors))
    }

    /// `color(for:in:)` for AppKit drawing, resolved by the appearance it's drawn in. Not for graphite.
    static func nsColor(for provider: ProviderID, in colors: SpendColors) -> NSColor {
        palettes[colors]![provider]!
    }

    private static let palettes: [SpendColors: [ProviderID: NSColor]] = [
        .catppuccin: palette((0xFE640B, 0xFAB387), (0x40A02B, 0xA6E3A1), (0x209FB5, 0x74C7EC)),
        .neon: palette((0xE2580F, 0xFF7A3D), (0x2563EB, 0x4C8DFF), (0x0891B2, 0x2ED3F0)),
        .pantone: palette((0xF2584A, 0xFF8478), (0x0F4C81, 0x5B95D6), (0x6E9A35, 0xA3CC5E)),
        .memphis: palette((0xE0A800, 0xFFD100), (0x3347E6, 0x6B7BFF), (0x009A92, 0x20D6CB)),
        .matisse: palette((0xE5532C, 0xFF7A55), (0xD9A400, 0xFFD54A), (0x1F3FA8, 0x5B7CF0)),
        .acid: palette((0xE04000, 0xFF5A1F), (0x6F9000, 0xC6FF00), (0x0092B0, 0x00E5FF)),
    ]

    /// (light, dark) per provider.
    private static func palette(_ claude: (UInt32, UInt32), _ codex: (UInt32, UInt32),
                                _ antigravity: (UInt32, UInt32)) -> [ProviderID: NSColor] {
        [.claude: dynamicNS(claude.0, claude.1), .codex: dynamicNS(codex.0, codex.1),
         .antigravity: dynamicNS(antigravity.0, antigravity.1)]
    }

    /// Ordered by severity, so `max` picks the worse of two.
    enum Band: Int, Comparable, CaseIterable {
        case good, warning, serious, critical

        static func < (lhs: Band, rhs: Band) -> Bool { lhs.rawValue < rhs.rawValue }

        init(percent: Double) {
            switch percent {
            case 90...: self = .critical
            case 75...: self = .serious
            case 50...: self = .warning
            default: self = .good
            }
        }

        /// The worse of how much is used and where the pace leads: close to the limit by the reset is a warning,
        /// running out before it serious, and out for over a quarter of the window critical. Because the ring's
        /// body stays anchored to raw usage and only its leading tip and pace ghost warm up to this band, pace can
        /// reach its full severity without turning a low-usage ring solid red.
        init(window: UsageWindow, now: Date) {
            let usage = Band(percent: window.percent)
            let pace: Band = switch window.pace(at: now) {
            case .onPace(let projected) where projected > 0.9: .warning
            case .runsOut(_, let lockout): lockout > 0.25 * window.duration ? .critical : .serious
            default: .good
            }
            self = max(usage, pace)
        }

        /// Ordered status bands from `self` up to `target`, inclusive, so multi-step gradients flow through
        /// intermediate bands (e.g. green → yellow → orange → red) rather than muddying across RGB.
        func ramp(to target: Band) -> [Band] {
            guard target > self else { return [self] }
            return (rawValue...target.rawValue).compactMap(Band.init(rawValue:))
        }

        /// Exponent shaping how far warmth pulls back from the leading tip (`0` at rest → `1` on hover).
        static func tipPower(warmth: Double) -> Double {
            1.75 - 0.55 * min(max(warmth, 0), 1)
        }

        /// Color along the band ramp from `start` to `end` at normalized arc position `t` (0–1).
        static func color(from start: Band, to end: Band, at t: Double, power: Double = 1.75) -> Color {
            guard end > start else { return start.color }
            let clamped = min(max(t, 0), 1)
            if clamped <= 0 { return start.color }
            if clamped >= 1 { return end.color }
            let shaped = pow(clamped, power)
            let span = Double(end.rawValue - start.rawValue)
            let pos = Double(start.rawValue) + shaped * span
            let lower = min(Int(pos.rounded(.down)), end.rawValue - 1)
            let local = pos - Double(lower)
            let a = Band(rawValue: lower)!.color
            let b = Band(rawValue: lower + 1)!.color
            if local <= 0 { return a }
            if local >= 1 { return b }
            return a.mix(with: b, by: local)
        }

        /// Stops for a solid `AngularGradient` sweeping clockwise from 12 o'clock to `fraction`, flowing from
        /// `start` into `end` at the leading tip. Holds `end` just past the rounded endcap and resets to `start`
        /// before 1.0 so the rounded start cap at 12 o'clock never picks up `end` across the wrap seam.
        static func gradientStops(from start: Band, to end: Band, fraction: Double, power: Double = 1.75) -> [Gradient.Stop] {
            guard end > start else {
                return [.init(color: start.color, location: 0), .init(color: start.color, location: 1)]
            }
            let clamped = min(max(fraction, 0.01), 0.94)
            let samples = 16
            var stops: [Gradient.Stop] = []
            stops.reserveCapacity(samples + 4)
            for step in 0...samples {
                let u = Double(step) / Double(samples)
                stops.append(.init(color: color(from: start, to: end, at: u, power: power), location: u * clamped))
            }
            let endHold = min(clamped + 0.03, 0.97)
            let seamStart = min(endHold + 0.01, 0.98)
            stops.append(.init(color: end.color, location: endHold))
            stops.append(.init(color: start.color, location: seamStart))
            stops.append(.init(color: start.color, location: 1))
            return stops
        }

        var color: Color {
            switch self {
            case .good: Theme.good
            case .warning: Theme.warning
            case .serious: Theme.serious
            case .critical: Theme.critical
            }
        }
    }

    private static func adaptiveInk(normal: CGFloat, highContrast: CGFloat, opaque: CGFloat) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isHighContrast = appearance.name == .accessibilityHighContrastAqua
                || appearance.name == .accessibilityHighContrastDarkAqua
                || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            let alpha: CGFloat = if isHighContrast {
                highContrast
            } else if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
                opaque
            } else {
                normal
            }
            guard alpha > 0 else { return .clear }
            return NSColor.labelColor.withAlphaComponent(alpha)
        })
    }

    private static func dynamic(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: dynamicNS(light, dark))
    }

    private static func dynamicNS(_ light: UInt32, _ dark: UInt32) -> NSColor {
        func nsColor(_ hex: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        let lightColor = nsColor(light)
        let darkColor = nsColor(dark)
        return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? darkColor : lightColor
        }
    }
}

struct Dot: View {
    let color: Color
    var size: CGFloat = 8

    var body: some View {
        Circle().fill(color).frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Square icon button with a hover fill. `active` marks a toggle that's on.
struct IconButton: View {
    let symbol: String
    let help: String
    var spinning = false
    var active = false
    let action: () -> Void

    @State private var hovering = false
    @Environment(\.panelRevealed) private var revealed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .symbolEffect(.rotate, options: .repeat(.continuous), isActive: spinning && !reduceMotion)
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 7).fill(active ? Theme.fill2 : hovering ? Theme.fill2 : .clear))
                .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .pointingHand()
        .foregroundStyle(active || hovering ? .primary : .secondary)
        .onHover { hovering = $0 }
        .onChange(of: revealed) { _, isRevealed in if !isRevealed { hovering = false } }
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// TokenHell's compact segmented control: a tinted track with a raised selected pill.
/// `icon` draws something in front of an option's label: an SF Symbol, a swatch.
struct PillPicker<Value: Hashable, Icon: View>: View {
    let options: [(value: Value, label: String)]
    @Binding var selection: Value
    let compact: Bool
    let icon: (Value) -> Icon

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(options: [(value: Value, label: String)], selection: Binding<Value>, compact: Bool = false,
         @ViewBuilder icon: @escaping (Value) -> Icon) {
        self.options = options
        _selection = selection
        self.compact = compact
        self.icon = icon
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.value) { option in
                let selected = option.value == selection
                Button { selection = option.value } label: {
                    HStack(spacing: compact ? 3 : 4) {
                        icon(option.value)
                        Text(option.label)
                            .lineLimit(1)
                    }
                    .font(.system(size: compact ? 11 : 11.5, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? .primary : .secondary)
                    .padding(.horizontal, compact ? 6 : 9)
                    .frame(height: 22)
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 7)
                                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.9))
                                .shadow(color: .black.opacity(0.12), radius: 1.5, y: 1)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointingHand()
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 9).fill(Theme.fill1))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: selection)
    }
}

extension PillPicker where Icon == EmptyView {
    init(options: [(value: Value, label: String)], selection: Binding<Value>, compact: Bool = false) {
        self.init(options: options, selection: selection, compact: compact) { _ in EmptyView() }
    }
}

/// The selected option between two chevrons that step back and forth through `options`, wrapping around.
/// The label keeps the width of the longest option so the arrows stay put while cycling.
struct CycleArrows<Value: Equatable>: View {
    let options: [(value: Value, label: String)]
    let selection: Value
    /// What the arrows step through, for their tooltips: "model group", "list".
    let noun: String
    let select: (Value) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            ArrowButton(symbol: "chevron.left", help: "Previous \(noun)") { step(-1) }
            ZStack {
                ForEach(options.indices, id: \.self) { Text(options[$0].label).hidden() }
                Text(options.first { $0.value == selection }?.label ?? "")
                    .foregroundStyle(.secondary)
                    .contentTransition(.opacity)
            }
            .font(.system(size: 11.5, weight: .medium))
            .lineLimit(1)
            .padding(.horizontal, 4)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: options.firstIndex { $0.value == selection })
            ArrowButton(symbol: "chevron.right", help: "Next \(noun)") { step(1) }
        }
        .accessibilityElement(children: .contain)
    }

    private func step(_ delta: Int) {
        guard !options.isEmpty else { return }
        let index = options.firstIndex { $0.value == selection } ?? 0
        select(options[(index + delta + options.count) % options.count].value)
    }
}

private struct ArrowButton: View {
    let symbol: String
    let help: String
    let action: () -> Void

    @State private var hovering = false
    @Environment(\.panelRevealed) private var revealed

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .semibold))
                .frame(width: 16, height: 18)
                .background(RoundedRectangle(cornerRadius: 5).fill(hovering ? Theme.fill2 : Theme.fill1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointingHand()
        .foregroundStyle(hovering ? .primary : .secondary)
        .onHover { hovering = $0 }
        .onChange(of: revealed) { _, isRevealed in if !isRevealed { hovering = false } }
        .help(help)
        .accessibilityLabel(help)
    }
}
