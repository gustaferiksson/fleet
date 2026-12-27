import SwiftUI

enum Backdrop: String, CaseIterable, Identifiable {
    case none
    case goldenGate = "golden-gate"

    var id: Self { self }
    var title: String { self == .goldenGate ? "Golden Gate" : "None" }
}

private struct BackdropModifier: ViewModifier {
    @AppStorage("backdrop") private var backdrop = Backdrop.none
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.backdropSize) private var size

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .background {
                Color.canvas
                    .overlay {
                        if backdrop != .none {
                            GeometryReader { proxy in
                                let origin = size == nil ? .zero : proxy.frame(in: .global).origin
                                Image(photo: backdrop.rawValue)?
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: (size ?? proxy.size).width, height: (size ?? proxy.size).height)
                                    .offset(x: -origin.x, y: -origin.y)
                                    .opacity(colorScheme == .dark ? 0.7 : 0.4)
                            }
                        }
                    }
                    .clipped()
                    .ignoresSafeArea()
                    .accessibilityHidden(true)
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
}

extension Color {
    #if os(macOS)
    static let canvas = Color(nsColor: .windowBackgroundColor)
    static let card = Color(nsColor: .windowBackgroundColor).mix(with: .primary, by: 0.04)
    #else
    static let canvas = Color(uiColor: .systemGroupedBackground)
    static let card = Color(uiColor: .secondarySystemGroupedBackground)
    #endif

    static func usage(_ fraction: Double) -> Color {
        if fraction > 0.9 { return .red }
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
    @Environment(\.colorScheme) private var colorScheme
    let model: DeviceModel?
    let health: HostHealth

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
                    .padding(12)
            }
        }
        .brightness(health == .asleep && colorScheme == .dark ? 0.08 : 0)
        .grayscale(health == .unreachable ? 1 : 0)
        .opacity(health == .unreachable ? 0.55 : 1)
        .background {
            if colorScheme == .dark, photo != nil {
                EllipticalGradient(colors: [.white.opacity(0.16), .clear])
                    .padding(-14)
            }
        }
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
    func photo(health: HostHealth) -> String {
        self == .macBookPro14 && health == .asleep ? "\(rawValue)-asleep" : rawValue
    }
}

extension HostHealth {
    var needsAttention: Bool {
        switch self {
        case .failing, .unreachable: true
        case .ok, .asleep, .rebooting, .unknown: false
        }
    }

    var title: String {
        switch self {
        case .ok: "OK"
        case .failing(let count): "\(count) failing"
        case .unreachable: "Unreachable"
        case .asleep: "Asleep"
        case .rebooting: "Rebooting"
        case .unknown: "Unknown"
        }
    }

    var symbol: String {
        switch self {
        case .ok: "checkmark.circle.fill"
        case .failing: "exclamationmark.triangle.fill"
        case .unreachable: "xmark.octagon.fill"
        case .asleep: "moon.circle.fill"
        case .rebooting: "arrow.clockwise"
        case .unknown: "questionmark.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .ok: .green
        case .failing: Color(.caution)
        case .unreachable: .red
        case .asleep, .rebooting, .unknown: .gray
        }
    }
}
