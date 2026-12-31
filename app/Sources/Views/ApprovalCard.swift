import LocalAuthentication
import SwiftUI

struct ApprovalCard: View {
    @Environment(HostStore.self) private var store
    let host: Host
    let dialog: Approvals.Dialog
    let showsHost: Bool

    var body: some View {
        Button { store.closedDialogs.remove(dialog.id) } label: {
            HStack(spacing: 12) {
                Image(systemName: dialog.isReport == true ? "info.circle" : HostHealth.needsApproval.symbol)
                    .font(.title2)
                    .foregroundStyle(dialog.isReport == true ? Color.quiet : HostHealth.needsApproval.color)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    let source = [showsHost ? host.displayName : nil, dialog.app].compactMap(\.self)
                    if !source.isEmpty {
                        Text(source.joined(separator: " · "))
                            .font(.subheadline)
                            .foregroundStyle(Color.quiet)
                    }
                    Text(dialog.text.first ?? "")
                        .font(.headline)
                        .lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .imageScale(.small)
                    .opacity(0.6)
                    .accessibilityHidden(true)
            }
            .padding(16)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .glassCard(isFrosted: true)
    }
}

struct ApprovalSheet: View {
    @Environment(HostStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    #if os(macOS)
    @Environment(\.appearsActive) private var appearsActive
    #else
    private let appearsActive = true
    #endif
    let host: Host
    let dialog: Approvals.Dialog
    @State private var isAnswering = false
    @State private var isSettled = false
    @State private var error: String?
    @State private var buttonNeedingPassword: String?
    @State private var password = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                ScrollView {
                    VStack(spacing: 12) {
                        if dialog.buttons.count < 3 {
                            DevicePhoto(model: store.model(of: host), health: .ok, scale: 1)
                                .padding(.bottom, 8)
                        }
                        if let app = dialog.app {
                            Text(app)
                                .font(.subheadline)
                                .foregroundStyle(Color.quiet)
                        }
                        if let question = dialog.text.first {
                            Text(question)
                                .font(.title3.weight(.semibold))
                                .accessibilityAddTraits(.isHeader)
                        }
                        ForEach(dialog.text.dropFirst(), id: \.self) { Text($0) }
                    }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicatorsFlash(onAppear: true)
                VStack(spacing: 12) {
                    if let error {
                        Text(error)
                            .font(.subheadline)
                            .foregroundStyle(Color(.alarm))
                    }
                    let layout = dialog.buttons.count > 2 ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
                    layout { buttons }
                        .controlSize(.large)
                        .tint(.primary)
                        .disabled(isAnswering)
                        .allowsHitTesting(isSettled)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
            }
            #if os(macOS)
            .frame(width: 420, height: 320)
            #endif
            .navigationTitle(host.displayName)
            .toolbarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
        // A dialog that opens as you tap must not take the tap.
        .task {
            try? await Task.sleep(for: .milliseconds(700))
            isSettled = true
        }
        .alert("Password for \(host.displayName)", isPresented: Binding(get: { buttonNeedingPassword != nil }, set: { if !$0 { buttonNeedingPassword = nil } }), presenting: buttonNeedingPassword) { button in
            SecureField("Password", text: $password)
            Button(button) { Task { await answer(button, typed: password) } }
                .disabled(password.isEmpty)
            Button("Cancel", role: .cancel) { password = "" }
        } message: { _ in
            Text("Kept on this device behind Face ID, and sent only when you approve.")
        }
    }

    private var buttons: some View {
        ForEach(dialog.buttons, id: \.self) { button in
            let label = Text(button)
                .fontWeight(.semibold)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity)

            if button == dialog.buttons.last(where: { !Approvals.refuses($0) }) {
                Button { Task { await answer(button) } } label: { label.foregroundStyle(appearsActive ? Color.canvas : .primary) }
                    .buttonStyle(.borderedProminent)
            } else {
                Button { Task { await answer(button) } } label: { label }
                    .buttonStyle(.bordered)
            }
        }
    }

    private func answer(_ button: String, typed: String? = nil) async {
        isAnswering = true
        error = nil
        password = ""
        defer { isAnswering = false }

        do {
            guard try await store.answer(button, to: dialog, on: host, typed: typed) else {
                buttonNeedingPassword = button
                return
            }
        } catch let error as LAError where [.userCancel, .appCancel, .systemCancel].contains(error.code) {
            return
        } catch {
            self.error = error.localizedDescription
        }
        await store.refreshApprovals()
    }
}
