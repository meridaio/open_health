import SwiftUI
import UIKit

// Tracen's look: a plain day or night sky behind translucent panels, system type, and
// native Liquid Glass for the controls. The light values are the day palette and the dark
// ones the night palette; `Sky` decides which is showing, not the phone's dark mode.
// Color is semantic, not decorative: letter grades, sleep stages, vitals and real problems.

enum Obs {
    private static func color(_ hex: UInt32, _ alpha: Double) -> UIColor {
        UIColor(
            red: CGFloat((hex >> 16) & 0xff) / 255,
            green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255,
            alpha: alpha)
    }
    private static func adaptive(light: UInt32, dark: UInt32,
                                 lightAlpha: Double = 1, darkAlpha: Double = 1) -> Color {
        Color(uiColor: UIColor { trait in
            trait.userInterfaceStyle == .dark ? color(dark, darkAlpha) : color(light, lightAlpha)
        })
    }

    /// The opposite of `ink`: text on an ink-filled button or badge.
    static let paper = adaptive(light: 0xffffff, dark: 0x0c1522)
    static let ink = adaptive(light: 0x14202b, dark: 0xf3f6f9)
    static let ink2 = adaptive(light: 0x35444f, dark: 0xd3dce4)
    static let muted = adaptive(light: 0x4c5b68, dark: 0xaebcc9)
    static let rule = adaptive(light: 0x14202b, dark: 0xffffff, lightAlpha: 0.10, darkAlpha: 0.12)
    /// Chevrons and chart reference lines, which have to stay visible on a panel.
    static let trace = adaptive(light: 0x14202b, dark: 0xffffff, lightAlpha: 0.34, darkAlpha: 0.38)
    /// Content panels. Glass is for controls, so these are plain translucency.
    static let panel = adaptive(light: 0xffffff, dark: 0xffffff, lightAlpha: 0.66, darkAlpha: 0.07)

    // Diagrams sit in the same ink family.
    static let chart = adaptive(light: 0x4c5b68, dark: 0xaebcc9)
    static let good = adaptive(light: 0x1e7048, dark: 0x86cda6)
    static let bad = adaptive(light: 0xa5520f, dark: 0xefa56b)
    static let alert = adaptive(light: 0xb23a2a, dark: 0xf09a86)

    // Letter grades, in the app and on the web dashboard.
    static func grade(_ letter: String?) -> Color {
        switch letter {
        case "S": return adaptive(light: 0x8a6200, dark: 0xe8c06a)
        case "A": return adaptive(light: 0x1e7048, dark: 0x86cda6)
        case "B": return adaptive(light: 0x2a5fa8, dark: 0x93bdf0)
        default: return adaptive(light: 0x5d6874, dark: 0xa9b5c0)
        }
    }

    static let heart = adaptive(light: 0xb23a2a, dark: 0xf09a86)
    static let hrv = adaptive(light: 0x26704d, dark: 0x86cda6)
    static let oxygen = adaptive(light: 0x1b66b5, dark: 0x8fc0f2)
    static let temperature = adaptive(light: 0x8a6200, dark: 0xe8c06a)

    // Ring battery: green while it is fine, yellow when low, red when nearly empty.
    // The web dashboard marks the battery low at the same 20 %.
    static let caution = adaptive(light: 0xc98518, dark: 0xe3ae58)
    static let batteryLow = 20
    static let batteryCritical = 10
    static func battery(_ pct: Int) -> Color {
        pct < batteryCritical ? alert : (pct < batteryLow ? caution : good)
    }

    /// The sky behind every screen.
    static var canvas: some View {
        LinearGradient(stops: [
            .init(color: adaptive(light: 0xbfd5e6, dark: 0x0a121e), location: 0),
            .init(color: adaptive(light: 0xd9e5ed, dark: 0x101d2d), location: 0.36),
            .init(color: adaptive(light: 0xedf1f4, dark: 0x1a2b3d), location: 0.74),
            .init(color: adaptive(light: 0xf1f2f2, dark: 0x22364a), location: 1),
        ], startPoint: .top, endPoint: .bottom)
        .ignoresSafeArea()
    }

    static let deep = adaptive(light: 0x1f4e9c, dark: 0x4e83d6)
    static let light = adaptive(light: 0x6ba4de, dark: 0xa3c6ec)
    static let rem = adaptive(light: 0x7b62c9, dark: 0xa995e8)
    static let wake = adaptive(light: 0xc98518, dark: 0xe3ae58)
    static func stage(_ s: Int) -> Color {
        switch s { case 1: return deep; case 2: return light; case 3: return rem; default: return wake }
    }

    // Daytime stress zones: calm green (restored) through sky blue and warm amber to terracotta (stressed).
    static let stressRestored = good
    static let stressRelaxed = adaptive(light: 0x2a5fa8, dark: 0x93bdf0)
    static let stressEngaged = caution
    static let stressStressed = alert
    static func stressZone(_ zone: Int) -> Color {
        switch zone {
        case 0: return stressRestored
        case 1: return stressRelaxed
        case 2: return stressEngaged
        default: return stressStressed
        }
    }

    /// Color a delta only when it is large enough to be worth noticing.
    static func tone(delta: Double?, goodWhenPositive: Bool = true, threshold: Double = 8) -> Color {
        guard let d = delta else { return chart }
        let isGood = d >= 0 ? goodWhenPositive : !goodWhenPositive
        if abs(d) < threshold { return chart }
        return isGood ? good : bad
    }

    static func debt(_ state: String) -> Color {
        switch state {
        case "none": return good
        case "low": return chart
        case "moderate": return bad
        case "high": return alert
        default: return chart
        }
    }

    // The system face throughout. The names say what each is for: headings, readings
    // (digits that line up) and running text.
    static func serif(_ size: CGFloat, _ weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight)
    }
    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight).monospacedDigit()
    }
    static func prose(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }

    /// Labels are written in lowercase around the app; show them in sentence case.
    static func sentence(_ text: String) -> String {
        text.prefix(1).uppercased() + text.dropFirst()
    }
}

struct ObsTag: View {
    let text: String
    var icon: String? = nil
    init(_ text: String, icon: String? = nil) { self.text = text; self.icon = icon }
    var body: some View {
        HStack(spacing: 7) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Obs.muted)
                    .accessibilityHidden(true)
            }
            Text(Obs.sentence(text))
                .font(Obs.prose(16, .semibold))
                .foregroundStyle(Obs.ink)
        }
    }
}

/// Hairline between two sections that share a panel.
struct ObsRule: View {
    var body: some View {
        Rectangle().fill(Obs.rule).frame(height: 1)
            .padding(.top, 6).padding(.bottom, 2)
    }
}

struct ObsCard: ViewModifier {
    var padding: CGFloat = 18
    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(Obs.panel, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }
}

extension View {
    /// A capsule button: Liquid Glass on iOS 26, the bordered style before it. `prominent` is the one main action.
    @ViewBuilder func glassButton(prominent: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            if prominent {
                buttonStyle(.glassProminent).tint(Obs.ink).buttonBorderShape(.capsule)
            } else {
                buttonStyle(.glass).buttonBorderShape(.capsule)
            }
        } else if prominent {
            buttonStyle(.borderedProminent).tint(Obs.ink).buttonBorderShape(.capsule)
        } else {
            buttonStyle(.bordered).buttonBorderShape(.capsule)
        }
    }

    func obsCard(padding: CGFloat = 18) -> some View {
        modifier(ObsCard(padding: padding))
    }
}

/// The label of a full-width `glassButton`.
struct ActionLabel: View {
    let title: String
    var icon: String? = nil
    var prominent = false
    var minHeight: CGFloat = 40
    @Environment(\.isEnabled) private var isEnabled
    var body: some View {
        HStack(spacing: 8) {
            if let icon { Image(systemName: icon).accessibilityHidden(true) }
            Text(title)
        }
        .font(.body.weight(.semibold))
        .lineLimit(1).minimumScaleFactor(0.8)
        .foregroundStyle(!isEnabled ? Obs.muted : (prominent ? Obs.paper : Obs.ink))
        .frame(maxWidth: .infinity, minHeight: minHeight)
    }
}

struct ObsStat: View {
    let label: String
    let value: String
    var accent: Color = Obs.ink
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(Obs.sentence(label)).font(Obs.prose(15)).foregroundStyle(Obs.ink2)
            Spacer(minLength: 16)
            Text(value).font(Obs.mono(15, .medium)).foregroundStyle(accent)
                .multilineTextAlignment(.trailing)
        }
    }
}

// MARK: - Units

/// The app-wide metric/imperial preference (set in the profile sheet). Everything is
/// stored in SI — meters, °C, cm, kg — and converted only for display, so switching
/// never rewrites data. Views read it with
/// `@AppStorage(UnitSystem.storageKey) var units: UnitSystem = .deviceDefault`
/// so they re-render the moment it changes.
enum UnitSystem: String, CaseIterable, Identifiable {
    case metric, imperial

    static let storageKey = "unitSystem"

    /// Until the user picks, follow the device region (US → imperial).
    static var deviceDefault: UnitSystem {
        Locale.current.measurementSystem == .us ? .imperial : .metric
    }

    /// For non-view code (formatters) that can't hold an `@AppStorage`.
    static var current: UnitSystem {
        UserDefaults.standard.string(forKey: storageKey).flatMap(UnitSystem.init(rawValue:)) ?? deviceDefault
    }

    var id: String { rawValue }
    var label: String { self == .metric ? "Metric" : "Imperial" }
    var isMetric: Bool { self == .metric }

    // MARK: Distance (runs, daily distance)

    static let metersPerMile = 1609.344
    var distanceUnit: String { isMetric ? "km" : "mi" }
    var metersPerDistanceUnit: Double { isMetric ? 1000 : Self.metersPerMile }
    func distance(_ meters: Double) -> Double { meters / metersPerDistanceUnit }

    // MARK: Short lengths (elevation, open-water swims)

    static let metersPerFoot = 0.3048
    static let metersPerYard = 0.9144
    var elevationUnit: String { isMetric ? "m" : "ft" }
    func elevation(_ meters: Double) -> Double { isMetric ? meters : meters / Self.metersPerFoot }
    func formatElevation(_ meters: Double) -> String {
        "\(Int(elevation(meters).rounded())) \(elevationUnit)"
    }

    // MARK: Temperature

    var temperatureUnit: String { isMetric ? "°C" : "°F" }
    func temperature(_ celsius: Double) -> Double { isMetric ? celsius : celsius * 9 / 5 + 32 }
    /// A temperature *difference* (deviation from baseline): scale only, no offset.
    func temperatureDelta(_ celsius: Double) -> Double { isMetric ? celsius : celsius * 9 / 5 }

    // MARK: Body (profile)

    static let kgPerPound = 0.45359237
    static let cmPerInch = 2.54
}
