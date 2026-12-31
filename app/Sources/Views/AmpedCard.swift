import LocalAuthentication
import SwiftUI

struct AmpedCard: View {
    @Environment(HostStore.self) private var store
    @Environment(\.dynamicTypeSize) private var typeSize
    let host: Host
    let amped: Amped
    @State private var wanted: Amped?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Amped")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.quiet)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 16)

            VStack(spacing: 0) {
                row("Keep Awake", symbol: "sun.max", setting: \.keepAwake)
                Divider()
                    .padding(.leading, 48)
                row("Keep Running While Locked", symbol: "laptopcomputer", setting: \.lidClosed)
            }
            .glassCard()
        }
        .alert("Amped Did Not Change", isPresented: Binding { error != nil } set: { _ in error = nil }) {} message: {
            Text(error ?? "")
        }
    }

    private func row(_ title: String, symbol: String, setting: WritableKeyPath<Amped, Bool>) -> some View {
        let isPending = wanted.map { $0[keyPath: setting] != amped[keyPath: setting] } ?? false
        let isOn = Binding {
            (wanted ?? amped)[keyPath: setting]
        } set: { isOn in
            var changed = amped
            changed[keyPath: setting] = isOn
            wanted = changed
            Task { await change(setting == \.keepAwake ? AmpedChange(keepAwake: isOn) : AmpedChange(lidClosed: isOn)) }
        }

        return HStack(spacing: 12) {
            Image(systemName: symbol)
                .opacity(isPending ? 0 : 1)
                .overlay {
                    if isPending {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                .frame(width: 20)
                .accessibilityHidden(true)
            Toggle(isOn: isOn) {
                Text(title)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .disabled(wanted != nil)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func change(_ change: AmpedChange) async {
        defer { wanted = nil }
        do {
            try await store.setAmped(change, on: host)
        } catch let error as LAError where [.userCancel, .appCancel, .systemCancel].contains(error.code) {
            return
        } catch {
            self.error = (error as? AgentError)?.message ?? error.localizedDescription
        }
    }
}
