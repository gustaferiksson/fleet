#if os(iOS)
import LocalAuthentication
import NIOSSH
import SwiftUI

nonisolated struct SignIn: Sendable {
    let username: String
    let password: String?
    let key: NIOSSHPrivateKey?
}

enum RemoteSession: Hashable {
    case screen
    case terminal(hostKeys: [String]?, isMac: Bool)

    var symbol: String { self == .screen ? "display" : "apple.terminal" }
}

struct RemoteView: View {
    static let remoteLoginIsOff = "Turn on Remote Login on this Mac in System Settings > General > Sharing."

    @Environment(HostStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let host: Host
    let session: RemoteSession
    @AppStorage private var username: String
    @State private var signIn: SignIn?
    @State private var context = LAContext()
    @State private var attempt = 0
    @State private var isAsking = false
    @State private var wasRejected = false
    @State private var isSubmitted = false
    @State private var error: String?
    @State private var clipboardKey: (any SigningKey)?

    init(host: Host, session: RemoteSession) {
        self.host = host
        self.session = session
        _username = AppStorage(wrappedValue: "", "username.\(host.spkiId)")
    }

    var body: some View {
        let address = URLComponents(string: "https://\(host.address)")?.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) ?? host.address

        Group {
            if let error = error ?? obstacle {
                ContentUnavailableView("Not Connected", systemImage: session.symbol, description: Text(error))
            } else if let signIn {
                switch session {
                case .screen:
                    ScreenView(host: host, address: address, signIn: signIn, context: context, clipboardKey: clipboardKey, signInRejected: reject)
                        .id(attempt)
                case .terminal(let hostKeys, let isMac):
                    TerminalScreen(
                        title: host.displayName, address: address, hostKeys: hostKeys ?? [], isMac: isMac, signIn: signIn,
                        signInRejected: reject, tryAgain: { self.signIn = nil }
                    )
                    .id(attempt)
                }
            } else {
                Color.clear
                    .task { await unlock() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { Color.black.ignoresSafeArea() }
        .environment(\.colorScheme, .dark)
        .navigationTitle(host.displayName)
        .toolbarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .task(id: attempt) { await followClipboard() }
        .sheet(isPresented: $isAsking, onDismiss: finishAsking) {
            SignInForm(host: host, offersKey: session != .screen, wasRejected: wasRejected, username: username, submit: submit)
        }
    }

    private var obstacle: String? {
        if store.isDemo { return "The demo\u{2019}s hosts are made up, so there is nothing to connect to." }
        guard case .terminal(let hostKeys, let isMac) = session else { return nil }
        guard let hostKeys else { return "\(host.displayName) needs Fleet 0.8.7 or later for SSH. Hosts update themselves within two days." }
        guard hostKeys.isEmpty else { return nil }
        return isMac ? Self.remoteLoginIsOff : "SSH is not running on \(host.displayName)."
    }

    private func followClipboard() async {
        if case .terminal(_, isMac: false) = session { return }
        guard signIn != nil, let key = try? await store.actionKey(reason: "Share the clipboard with \(host.displayName).", context: context) else { return }

        while !Task.isCancelled {
            do {
                for try await clipboard in try await AgentClient(address: host.address, spkiId: host.spkiId).clipboard(signedBy: key) {
                    clipboardKey = key
                    if !clipboard.text.isEmpty { UIPasteboard.general.string = clipboard.text }
                }
            } catch is URLError {
            } catch {
                return
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func reject() {
        wasRejected = true
        signIn = nil
    }

    private func submit(username: String, password: String) throws {
        if !password.isEmpty { try MacPassword.save(password, for: host, use: .remote) }
        self.username = username
        wasRejected = false
        isSubmitted = true
    }

    private func finishAsking() {
        guard isSubmitted else {
            dismiss()
            return
        }
        isSubmitted = false
        Task { await unlock() }
    }

    private func unlock() async {
        guard !username.isEmpty, !wasRejected else {
            isAsking = true
            return
        }

        context = LAContext()
        do {
            let key = try await NIOSSHPrivateKey(DeviceKeys.sshKey(reason: "Sign in to \(host.displayName).", context: context))
            let password = MacPassword.load(for: host, use: .remote, context: context) ?? MacPassword.load(for: host, context: context)
            guard session != .screen || password != nil else {
                isAsking = true
                return
            }
            attempt += 1
            signIn = SignIn(username: username, password: password, key: key)
        } catch let error as LAError where [.userCancel, .appCancel, .systemCancel].contains(error.code) {
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
#endif
