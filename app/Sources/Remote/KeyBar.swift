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
        case .left: "Left"
        case .down: "Down"
        case .up: "Up"
        case .right: "Right"
        }
    }

    var symbol: String {
        switch self {
        case .escape: "escape"
        case .tab: "arrow.right.to.line"
        case .control: "control"
        case .option: "option"
        case .command: "command"
        case .left: "arrow.left"
        case .down: "arrow.down"
        case .up: "arrow.up"
        case .right: "arrow.right"
        }
    }
}

struct KeyBar: View {
    let keys: [RemoteKey]
    let held: Set<RemoteKey>
    let press: (RemoteKey) -> Void

    var body: some View {
        HStack(spacing: 0) {
            ForEach(keys, id: \.self) { key in
                Button { press(key) } label: {
                    Label(key.title, systemImage: key.symbol)
                        .labelStyle(.iconOnly)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(held.contains(key) ? .white.opacity(0.25) : .clear, in: .rect(cornerRadius: 12).inset(by: 4))
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .buttonRepeatBehavior([.left, .down, .up, .right].contains(key) ? .enabled : .disabled)
                .accessibilityAddTraits(held.contains(key) ? .isSelected : [])
            }
        }
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}
#endif
