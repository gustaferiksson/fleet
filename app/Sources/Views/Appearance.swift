import SwiftUI

enum Backdrop: String, CaseIterable, Identifiable {
    case none
    case goldenGate = "golden-gate"

    var id: Self { self }
    var title: String { self == .goldenGate ? "Golden Gate" : "None" }
}

private struct BackdropModifier: ViewModifier {
    @AppStorage("backdrop") private var backdrop = Backdrop.goldenGate
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.backdropSize) private var size

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .background {
                Color.canvas
                    .overlay {
                        if backdrop != .none, !reduceTransparency, contrast == .standard {
                            GeometryReader { proxy in
                                let origin = size == nil ? .zero : proxy.frame(in: .global).origin
                                let area = size ?? proxy.size
                                let isDark = colorScheme == .dark
                                let isWide = area.width > area.height
                                let width = area.width * (isWide ? (isDark ? 1 : 1.34) : (isDark ? 1.56 : 1.64))
                                let shift = isWide ? 0 : (isDark ? 0.48 : 0.37) * (area.width - width)
                                Image(photo: backdrop.rawValue)?
                                    .resizable()
                                    .frame(width: width, height: area.height * (isWide ? 1.54 : 1))
                                    .saturation(isDark ? 1 : 0.7)
                                    .contrast(isDark ? 1 : 1.3)
                                    .colorMultiply(Color(white: isDark ? 0.8 : 0.88))
                                    .offset(x: shift - origin.x, y: -origin.y)
                            }
                        }
                    }
                    .clipped()
                    .ignoresSafeArea()
                    .accessibilityHidden(true)
            }
    }
}

private struct GlassCardModifier: ViewModifier {
    @AppStorage("backdrop") private var backdrop = Backdrop.goldenGate
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    let isDimmed: Bool
    let isFrosted: Bool
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius)

        if backdrop == .none || reduceTransparency || contrast == .increased {
            content.background(Color.card, in: shape)
        } else if isFrosted {
            content.glassEffect(in: shape)
        } else {
            content.glassEffect(colorScheme == .dark ? .clear.tint(.black.opacity(isDimmed ? 0.45 : 0.3)) : .clear, in: shape)
        }
    }
}

extension EnvironmentValues {
    @Entry var backdropSize: CGSize?
}

extension View {
    func backdrop() -> some View {
        modifier(BackdropModifier())
    }

    func glassCard(isDimmed: Bool = false, isFrosted: Bool = false, cornerRadius: CGFloat = 24) -> some View {
        modifier(GlassCardModifier(isDimmed: isDimmed, isFrosted: isFrosted, cornerRadius: cornerRadius))
    }
}

extension Color {
    #if os(macOS)
    static let canvas = Color(nsColor: .windowBackgroundColor)
    static let card = Color(nsColor: .windowBackgroundColor).mix(with: .primary, by: 0.04)
    #else
    static let canvas = Color(uiColor: .systemGroupedBackground)
    static let card = Color(uiColor: .secondarySystemGroupedBackground)
    #endif

    static let quiet = Color.primary.opacity(0.65)

    static func usage(_ fraction: Double) -> Color {
        if fraction > 0.9 { return Color(.alarm) }
        if fraction > 0.8 { return Color(.caution) }
        return .accentColor
    }
}

extension Image {
    init?(photo name: String) {
        #if os(macOS)
        guard NSImage(named: name) != nil else { return nil }
        #else
        guard UIImage(named: name) != nil else { return nil }
        #endif
        self.init(name)
    }
}

struct DevicePhoto: View {
    let model: DeviceModel?
    let health: HostHealth
    let scale: CGFloat

    var body: some View {
        Group {
            if let photo {
                photo
                    .resizable()
                    .scaledToFit()
            } else {
                Image("server-rack")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: (model?.pictureWidth ?? 56) * scale)
        .saturation(health == .ok || health.needsAttention && health != .unreachable ? 1 : 0.25)
        .opacity(health == .unreachable ? 0.62 : 1)
        .shadow(color: .black.opacity(0.35), radius: 4, y: 5)
        .accessibilityHidden(true)
    }

    private var photo: Image? {
        model.flatMap { Image(photo: $0.photo(health: health)) }
    }
}

struct ArcGaugeStyle: GaugeStyle {
    let diameter: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        let stroke = StrokeStyle(lineWidth: 7, lineCap: .round)

        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .trim(from: 0, to: 0.75)
                    .stroke(.quaternary, style: stroke)
                Circle()
                    .trim(from: 0, to: 0.75 * configuration.value)
                    .stroke(.tint, style: stroke)
            }
            .rotationEffect(.degrees(135))
            .frame(width: diameter, height: diameter)
            .overlay { configuration.currentValueLabel }

            configuration.label
        }
    }
}

extension DeviceModel {
    var pictureWidth: CGFloat {
        switch self {
        case .piZero2W: 82
        case .pi4: 92
        case .macMini: 103
        case .thinkCentreM720q: 124
        case .macBookPro14: 134
        }
    }

    func photo(health: HostHealth) -> String {
        self == .macBookPro14 && [.asleep, .waking].contains(health) ? "\(rawValue)-asleep" : rawValue
    }
}

extension HostHealth {
    var needsAttention: Bool {
        switch self {
        case .failing, .needsApproval, .unreachable, .locked: true
        case .ok, .unlocking, .loggingIn, .asleep, .waking, .rebooting, .offline, .unknown: false
        }
    }

    var title: String {
        switch self {
        case .ok: "OK"
        case .failing(let count): "\(count) failing"
        case .needsApproval: "Needs approval"
        case .unreachable: "Unreachable"
        case .asleep: "Asleep"
        case .waking: "Waking"
        case .locked: "Locked"
        case .unlocking: "Unlocking"
        case .loggingIn: "Logging in"
        case .rebooting: "Rebooting"
        case .offline: "Not Connected"
        case .unknown: "Checking"
        }
    }

    var symbol: String {
        switch self {
        case .ok: "checkmark.circle.fill"
        case .failing: "exclamationmark.triangle.fill"
        case .needsApproval: "questionmark.circle.fill"
        case .unreachable: "exclamationmark.circle.fill"
        case .asleep: "moon.fill"
        case .waking: "sun.max.fill"
        case .locked: "lock.fill"
        case .unlocking, .loggingIn: "lock.open.fill"
        case .rebooting: "arrow.clockwise"
        case .offline: "wifi.slash"
        case .unknown: "clock"
        }
    }

    var color: Color {
        switch self {
        case .ok: .green
        case .failing, .needsApproval, .locked: Color(.caution)
        case .unreachable: Color(.alarm)
        case .unlocking, .loggingIn, .asleep, .waking, .rebooting, .offline, .unknown: .gray
        }
    }
}
