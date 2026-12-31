#if os(iOS)
import SwiftUI

enum RemoteKey {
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

    @ViewBuilder var face: some View {
        switch self {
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

struct KeyBar: View {
    let keys: [RemoteKey]
    let held: Set<RemoteKey>
    let press: (RemoteKey) -> Void
    var paste: ((String) -> Void)?

    var body: some View {
        HStack(spacing: 0) {
            ForEach(keys, id: \.self) { key in
                Button {
                    press(key)
                } label: {
                    key.face.keyCap(isHeld: held.contains(key))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(key.title)
                .accessibilityAddTraits(held.contains(key) ? .isSelected : [])
            }
            ArrowKey(press: press)
            if let paste {
                // iOS asks before each paste when this button is part of a glass toolbar.
                PasteButton(payloadType: String.self) { paste($0.joined(separator: "\n")) }
                    .labelStyle(.iconOnly)
                    .tint(Color(white: 0.13))
            }
        }
        .frame(maxWidth: 560)
        .background { Color.clear.glassEffect(.regular, in: .rect(cornerRadius: 14)) }
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
    }
}

private struct ArrowKey: View {
    let press: (RemoteKey) -> Void
    @GestureState private var pull = CGSize.zero
    @State private var held: RemoteKey?

    var body: some View {
        ZStack {
            if let held {
                held.face
            } else {
                Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
            }
        }
        .keyCap(isHeld: held != nil)
        .gesture(
            DragGesture(minimumDistance: 0)
                .updating($pull) { drag, pull, _ in pull = drag.translation }
                .onChanged { hold(arrow(towards: $0.translation)) }
                .onEnded { _ in hold(nil) }
        )
        // A drag that the system interrupts has no end.
        .onChange(of: pull) { if pull == .zero { hold(nil) } }
        .task(id: held) {
            guard let held else { return }
            try? await Task.sleep(for: .milliseconds(400))
            while !Task.isCancelled {
                press(held)
                try? await Task.sleep(for: .milliseconds(max(abs(pull.width), abs(pull.height)) > 60 ? 35 : 100))
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: held) { _, held in held != nil }
        .accessibilityElement()
        .accessibilityLabel("Arrows")
        .accessibilityActions {
            ForEach([RemoteKey.up, .down, .left, .right], id: \.self) { key in
                Button(key.title) { press(key) }
            }
        }
    }

    private func arrow(towards pull: CGSize) -> RemoteKey? {
        guard max(abs(pull.width), abs(pull.height)) > 12 else { return nil }
        if abs(pull.width) > abs(pull.height) { return pull.width < 0 ? .left : .right }
        return pull.height < 0 ? .up : .down
    }

    private func hold(_ arrow: RemoteKey?) {
        guard arrow != held else { return }
        held = arrow
        if let arrow { press(arrow) }
    }
}

private extension View {
    func keyCap(isHeld: Bool) -> some View {
        frame(maxWidth: .infinity, minHeight: 44)
            .foregroundStyle(isHeld ? Color(.systemBackground) : .primary)
            .background(isHeld ? Color.primary : .clear, in: .rect(cornerRadius: 10).inset(by: 4))
            .contentShape(.rect)
    }
}
#endif
