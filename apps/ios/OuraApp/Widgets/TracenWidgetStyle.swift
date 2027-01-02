import SwiftUI

/// Pure SwiftUI mirror of Tracen's semantic palette (`Theme.swift`) for the
/// WidgetKit extension and Live Activity.
enum TracenPalette {
    private static func hex(_ value: UInt32, alpha: Double = 1.0) -> Color {
        Color(
            red: Double((value >> 16) & 0xff) / 255.0,
            green: Double((value >> 8) & 0xff) / 255.0,
            blue: Double(value & 0xff) / 255.0,
            opacity: alpha
        )
    }

    static func ink(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? hex(0xf3f6f9) : hex(0x14202b)
    }

    static func ink2(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? hex(0xd3dce4) : hex(0x35444f)
    }

    static func muted(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? hex(0xaebcc9) : hex(0x4c5b68)
    }

    static func rule(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? hex(0xffffff, alpha: 0.14) : hex(0x14202b, alpha: 0.10)
    }

    static func trace(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? hex(0xffffff, alpha: 0.38) : hex(0x14202b, alpha: 0.34)
    }

    static func panel(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? hex(0xffffff, alpha: 0.08) : hex(0xffffff, alpha: 0.62)
    }

    static func good(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? hex(0x86cda6) : hex(0x1e7048)
    }

    static func caution(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? hex(0xe3ae58) : hex(0xc98518)
    }

    static func alert(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? hex(0xf09a86) : hex(0xb23a2a)
    }

    static func grade(_ letter: String?, _ scheme: ColorScheme) -> Color {
        switch letter {
        case "S": return scheme == .dark ? hex(0xe8c06a) : hex(0x8a6200)
        case "A": return scheme == .dark ? hex(0x86cda6) : hex(0x1e7048)
        case "B": return scheme == .dark ? hex(0x93bdf0) : hex(0x2a5fa8)
        default: return scheme == .dark ? hex(0xa9b5c0) : hex(0x5d6874)
        }
    }

    static func battery(_ pct: Int, _ scheme: ColorScheme) -> Color {
        if pct < 10 { return alert(scheme) }
        if pct < 20 { return caution(scheme) }
        return good(scheme)
    }

    static func batterySymbol(for pct: Int?) -> String {
        guard let pct else { return "battery.0" }
        switch max(0, min(100, pct)) {
        case 88...100: return "battery.100"
        case 63..<88: return "battery.75"
        case 38..<63: return "battery.50"
        case 13..<38: return "battery.25"
        default: return "battery.0"
        }
    }

    static func hrv(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? hex(0x86cda6) : hex(0x26704d)
    }

    static func heart(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? hex(0xf09a86) : hex(0xb23a2a)
    }

    static func temperature(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? hex(0xe8c06a) : hex(0x8a6200)
    }

    static func stage(_ code: Int, _ scheme: ColorScheme) -> Color {
        switch code {
        case 1: return scheme == .dark ? hex(0x4e83d6) : hex(0x1f4e9c) // deep
        case 2: return scheme == .dark ? hex(0xa3c6ec) : hex(0x6ba4de) // light
        case 3: return scheme == .dark ? hex(0xa995e8) : hex(0x7b62c9) // rem
        default: return scheme == .dark ? hex(0xe3ae58) : hex(0xc98518) // wake
        }
    }

    static func skyGradient(for scheme: ColorScheme) -> LinearGradient {
        LinearGradient(
            stops: scheme == .dark
                ? [
                    .init(color: hex(0x0a121e), location: 0),
                    .init(color: hex(0x101d2d), location: 0.36),
                    .init(color: hex(0x1a2b3d), location: 0.74),
                    .init(color: hex(0x22364a), location: 1)
                ]
                : [
                    .init(color: hex(0xbfd5e6), location: 0),
                    .init(color: hex(0xd9e5ed), location: 0.36),
                    .init(color: hex(0xedf1f4), location: 0.74),
                    .init(color: hex(0xf1f2f2), location: 1)
                ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    static let liveActivityBackground = Color(red: 0.06, green: 0.11, blue: 0.17, opacity: 0.90)
    static let liveActivityGood = hex(0x86cda6)
    static let liveActivityCaution = hex(0xe3ae58)
    static let liveActivityMuted = hex(0xaebcc9)
    static let liveActivityInk = hex(0xf3f6f9)
    static let liveActivityRule = hex(0xffffff, alpha: 0.14)

    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight).monospacedDigit()
    }
}

/// Compact ring battery gauge pill used inside Home Screen widgets.
struct WidgetBatteryBadge: View {
    let batteryPct: Int?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 4) {
            ZStack {
                Circle()
                    .stroke(TracenPalette.rule(colorScheme), lineWidth: 2)
                if let batteryPct {
                    let clamped = max(0, min(100, batteryPct))
                    Circle()
                        .trim(from: 0, to: CGFloat(clamped) / 100.0)
                        .stroke(
                            TracenPalette.battery(clamped, colorScheme),
                            style: StrokeStyle(lineWidth: 2, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                }
            }
            .frame(width: 12, height: 12)

            Text(batteryPct.map { "\(max(0, min(100, $0)))%" } ?? "–")
                .font(TracenPalette.mono(11, .medium))
                .foregroundStyle(
                    batteryPct.map { $0 < 20 ? TracenPalette.battery($0, colorScheme) : TracenPalette.muted(colorScheme) }
                        ?? TracenPalette.muted(colorScheme)
                )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Ring battery")
        .accessibilityValue(batteryPct.map { "\($0) percent" } ?? "unavailable")
    }
}

/// Compact stepped hypnogram matching Tracen's `HypnoCanvas` in `Reports.swift`.
struct WidgetHypnoCanvas: View {
    let stages: [Int]
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Canvas { ctx, size in
            let n = stages.count
            guard n > 0 else { return }
            let padT: CGFloat = 5
            let plotH = max(1, size.height - padT * 2)
            let level = { (code: Int) -> CGFloat in
                switch code {
                case 1: return 3 // deep
                case 2: return 2 // light
                case 3: return 1 // rem
                default: return 0 // wake
                }
            }
            let yOf = { (lvl: CGFloat) in padT + lvl / 3.0 * plotH }
            let xOf = { (index: Int) in size.width * CGFloat(index) / CGFloat(n) }

            for lvl in 0..<4 {
                let y = yOf(CGFloat(lvl))
                ctx.stroke(
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: y))
                        p.addLine(to: CGPoint(x: size.width, y: y))
                    },
                    with: .color(TracenPalette.rule(colorScheme)),
                    lineWidth: 0.5
                )
            }

            var i = 0
            var previousY: CGFloat? = nil
            while i < n {
                let code = stages[i]
                if code == 0 {
                    previousY = nil
                    i += 1
                    continue
                }
                var j = i
                while j < n, stages[j] == code { j += 1 }
                let x1 = xOf(i)
                let x2 = xOf(j)
                let y = yOf(level(code))
                if let prev = previousY {
                    ctx.stroke(
                        Path { p in
                            p.move(to: CGPoint(x: x1, y: prev))
                            p.addLine(to: CGPoint(x: x1, y: y))
                        },
                        with: .color(TracenPalette.trace(colorScheme).opacity(0.6)),
                        lineWidth: 0.75
                    )
                }
                let barWidth = max(2.0, x2 - x1)
                let bar = CGRect(x: x1, y: y - 3.0, width: barWidth, height: 6.0)
                ctx.fill(
                    Path(roundedRect: bar, cornerRadius: min(3.0, barWidth / 2.0)),
                    with: .color(TracenPalette.stage(code, colorScheme))
                )
                previousY = y
                i = j
            }
        }
        .accessibilityHidden(true)
    }
}
