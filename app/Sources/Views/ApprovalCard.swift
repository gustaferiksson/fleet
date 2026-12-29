import LocalAuthentication
import SwiftUI

struct ApprovalCard: View {
    @Environment(HostStore.self) private var store
    let host: Host
    let dialog: Approvals.Dialog
    let showsHost: Bool
    @State private var isAnswering = false
    @State private var isSettled = false
    @State private var error: String?
    @State private var buttonNeedingPassword: String?
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            let source = [showsHost ? host.displayName : nil, dialog.app].compactMap(\.self)
            if !source.isEmpty {
                Text(source.joined(separator: " · "))
                    .font(.subheadline)
                    .opacity(0.85)
            }
            if let question = dialog.text.first {
                Text(question)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
            }
            ForEach(dialog.text.dropFirst(), id: \.self) { line in
                Text(line)
                    .font(.subheadline)
                    .opacity(0.85)
            }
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
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .glassCard()
        // A dialog that opens as you tap must not take the tap.
        .task(id: store.approvals.values.flatMap(\.dialogs).map(\.id).sorted()) {
            isSettled = false
            try? await Task.sleep(for: .milliseconds(700))
            isSettled = !Task.isCancelled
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

            if Approvals.refuses(button) {
                Button { Task { await answer(button) } } label: { label }
                    .buttonStyle(.bordered)
            } else {
                Button { Task { await answer(button) } } label: { label.foregroundStyle(Color.canvas) }
                    .buttonStyle(.borderedProminent)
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
