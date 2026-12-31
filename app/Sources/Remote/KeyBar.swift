#if os(iOS)
import SwiftUI

enum RemoteKey: CaseIterable {
    case escape, tab, control, option, command, left, down, up, right

    var title: String {
        switch self {
        case .escape: "Escape"
        case .tab: "Tab"
        case .control: "Control"
        case .option: "Option"
        case .command: "Command"
        case .left: "Left Arrow"
        case .down: "Down Arrow"
        case .up: "Up Arrow"
        case .right: "Right Arrow"
        }
    }
}

struct KeyBar: View {
    let keys: [RemoteKey]
    let held: Set<RemoteKey>
    let press: (RemoteKey) -> Void
    var paste: ((String) -> Void)?
    @GestureState private var repeating: RemoteKey?
    @State private var repeatedAt = Date.distantPast

    var body: some View {
        HStack(spacing: 0) {
            ForEach(keys, id: \.self) { key in
                Button {
                    // Letting go of a repeating key also counts as a tap.
                    if repeatedAt.timeIntervalSinceNow < -0.15 { press(key) }
                } label: {
                    face(of: key)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(held.contains(key) ? Color(.systemBackground) : .primary)
                        .background(held.contains(key) ? Color.primary : .clear, in: .rect(cornerRadius: 10).inset(by: 4))
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.4).sequenced(before: DragGesture(minimumDistance: 0)).updating($repeating) { value, repeating, _ in
                        if case .second = value { repeating = key }
                    },
                    isEnabled: [.left, .down, .up, .right].contains(key)
                )
                .accessibilityLabel(key.title)
                .accessibilityAddTraits(held.contains(key) ? .isSelected : [])
            }
            if let paste {
                // iOS asks before each paste when this button is part of a glass toolbar.
                PasteButton(payloadType: String.self) { paste($0.joined(separator: "\n")) }
                    .labelStyle(.iconOnly)
                    .tint(Color(white: 0.13))
            }
        }
        .task(id: repeating) {
            while let repeating, !Task.isCancelled {
                press(repeating)
                repeatedAt = .now
                try? await Task.sleep(for: .milliseconds(80))
            }
        }
        .frame(maxWidth: 560)
        .background { Color.clear.glassEffect(.regular, in: .rect(cornerRadius: 14)) }
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
    }

    @ViewBuilder private func face(of key: RemoteKey) -> some View {
        switch key {
        case .escape: Text("esc")
        case .tab: Text("tab")
        case .control: Image(systemName: "control")
        case .option: Image(systemName: "option")
        case .command: Image(systemName: "command")
        case .left: Image(systemName: "arrow.left")
        case .down: Image(systemName: "arrow.down")
        case .up: Image(systemName: "arrow.up")
        case .right: Image(systemName: "arrow.right")
        }
    }
}
#endif
