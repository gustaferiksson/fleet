#if os(iOS)
import NIOSSH
import SwiftUI

struct SignInForm: View {
    @Environment(\.dismiss) private var dismiss
    let host: Host
    let offersKey: Bool
    let wasRejected: Bool
    @State var username: String
    let submit: (_ username: String, _ password: String) throws -> Void
    @State private var password = ""
    @State private var hasCopied = false
    @State private var error: String?
    @FocusState private var isEnteringPassword: Bool

    private var isComplete: Bool { !username.isEmpty && (offersKey || !password.isEmpty) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Username", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.next)
                        .onSubmit { isEnteringPassword = true }
                    SecureField("Password", text: $password)
                        .focused($isEnteringPassword)
                        .submitLabel(.go)
                        .onSubmit { if isComplete { signIn() } }
                } footer: {
                    if let error {
                        Text(error)
                            .foregroundStyle(.red)
                    } else if wasRejected {
                        Text("\(host.displayName) did not accept this sign-in.")
                            .foregroundStyle(.red)
                    } else {
                        Text("Kept on this device behind Face ID.")
                    }
                }

                if offersKey {
                    Section {
                        Button(hasCopied ? "Copied" : "Copy Public Key", systemImage: hasCopied ? "checkmark" : "document.on.document", action: copyKey)
                    } footer: {
                        Text("With this key in ~/.ssh/authorized_keys on \(host.displayName) you can leave the password empty.")
                    }
                }
            }
            .navigationTitle("Sign In to \(host.displayName)")
            .toolbarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Sign In", systemImage: "checkmark", action: signIn)
                        .disabled(!isComplete)
                }
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
        .preferredColorScheme(.dark)
    }

    private func signIn() {
        let typed = password
        // iOS offers to save a password that is still in the field when the form closes.
        password = ""
        do {
            try submit(username.trimmingCharacters(in: .whitespaces), typed)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func copyKey() {
        do {
            guard let key = try NIOSSHPrivateKey(DeviceKeys.lockedSSHKey()) else { return }
            UIPasteboard.general.string = "\(String(openSSHPublicKey: key.publicKey)) Fleet"
            hasCopied = true
        } catch {
            self.error = error.localizedDescription
        }
    }
}
#endif
