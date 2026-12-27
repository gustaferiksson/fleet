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

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .background {
                Color.canvas
                    .overlay {
                        if backdrop != .none {
                            Image(photo: backdrop.rawValue)?
                                .resizable()
                                .scaledToFill()
                                .opacity(colorScheme == .dark ? 0.7 : 0.4)
                        }
                    }
                    .clipped()
                    .ignoresSafeArea()
                    .accessibilityHidden(true)
            }
    }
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
                Image(systemName: "server.rack")
                    .resizable()
                    .scaledToFit()
                    .fontWeight(.light)
                    .foregroundStyle(.secondary)
                    .padding(12)
            }
        }
        .brightness(health == .asleep && colorScheme == .dark ? 0.08 : 0)
        .grayscale(health == .unreachable ? 1 : 0)
        .opacity(health == .unreachable ? 0.55 : 1)
        .background {
            if colorScheme == .dark {
                EllipticalGradient(colors: [.white.opacity(0.16), .clear])
                    .padding(-14)
            }
        }
        .accessibilityHidden(true)
    }

    private var photo: Image? {
        guard let model else { return nil }
        return health == .asleep && model == .macBookPro14 ? Image(photo: "\(model.rawValue)-asleep") : Image(photo: model.rawValue)
    }
}
