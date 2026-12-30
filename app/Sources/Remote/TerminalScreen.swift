#if os(iOS)
import NIOCore
import NIOPosix
import SwiftTerm
import SwiftUI

struct TerminalScreen: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let address: String
    let hostKeys: [String]
    let isMac: Bool
    let signIn: SignIn
    let signInRejected: () -> Void
    let tryAgain: () -> Void
    @State private var terminal = RemoteTerminal()
    @State private var failure: String?

    var body: some View {
        if let failure {
            ContentUnavailableView {
                Label("Not Connected", systemImage: "apple.terminal")
            } description: {
                Text(failure)
            } actions: {
                Button("Try Again", action: tryAgain)
            }
        } else {
            TerminalSurface(view: terminal.view)
                .padding(.horizontal, 8)
                .overlay {
                    if !terminal.isConnected { ProgressView() }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if terminal.isConnected {
                        KeyBar(keys: [.escape, .tab, .control, .left, .down, .up, .right], held: terminal.isControlHeld ? [.control] : [], press: terminal.press)
                    }
                }
                .task { await run() }
        }
    }

    private func run() async {
        do {
            try await terminal.run(address: address, hostKeys: hostKeys, signIn: signIn)
            dismiss()
        } catch is CancellationError {
            return
        } catch SSHFailure.signInRejected {
            signInRejected()
        } catch SSHFailure.unknownHost {
            failure = "Something else answered at \(title)\u{2019}s address, so Fleet did not sign in."
        } catch let error as NIOConnectionError where error.connectionErrors.contains(where: { ($0.error as? IOError)?.errnoCode == ECONNREFUSED }) {
            failure = isMac ? RemoteView.remoteLoginIsOff : "SSH is not running on \(title)."
        } catch SSHFailure.closed {
            failure = "\(title) closed the connection."
        } catch {
            failure = "\(title) did not answer."
        }
    }
}

private struct TerminalSurface: UIViewRepresentable {
    let view: TerminalView

    func makeUIView(context: Context) -> TerminalView { view }
    func updateUIView(_ view: TerminalView, context: Context) {}
}

@Observable
final class RemoteTerminal: TerminalViewDelegate {
    @ObservationIgnored let view = TerminalView(frame: .zero, font: UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: 13, weight: .regular)))
    private(set) var isConnected = false
    private(set) var isControlHeld = false
    @ObservationIgnored private var session: SSHSession?

    init() {
        view.inputAccessoryView = nil
        view.nativeBackgroundColor = .black
        view.nativeForegroundColor = .white
        view.caretColor = .white
        view.keyboardAppearance = .dark
        view.terminalDelegate = self
    }

    isolated deinit {
        view.updateUiClosed()
    }

    func run(address: String, hostKeys: [String], signIn: SignIn) async throws {
        while true {
            let session = try await SSHSession.open(address: address, hostKeys: hostKeys, signIn: signIn)
            let connectedAt = ContinuousClock.now
            self.session = session
            isConnected = true
            _ = view.becomeFirstResponder()
            defer {
                session.close()
                self.session = nil
                isConnected = false
            }

            let hasExited: Bool
            do {
                let size = view.getTerminal()
                try await session.startShell(columns: size.cols, rows: size.rows)
                for try await bytes in session.output {
                    view.feed(byteArray: bytes[...])
                    session.readMore()
                }
                hasExited = true
            } catch SSHFailure.closed {
                hasExited = false
            }

            try Task.checkCancellation()
            guard connectedAt.duration(to: .now) > .seconds(3) else { throw SSHFailure.closed }
            if hasExited { return }
            // What the lost shell switched on must not reach the new one: the second screen, mouse and focus reports, bracketed paste.
            view.feed(text: "\u{1B}[?1047l\u{1B}[?1000l\u{1B}[?1004l\u{1B}[?1006l\u{1B}[?2004l\u{1B}[!p\r\n")
        }
    }

    func press(_ key: RemoteKey) {
        let arrow = view.getTerminal().applicationCursor ? "\u{1B}O" : "\u{1B}["
        switch key {
        case .control:
            isControlHeld.toggle()
            view.controlModifier = isControlHeld
        case .escape: view.send(txt: "\u{1B}")
        case .tab: view.send(txt: "\t")
        case .up: view.send(txt: arrow + "A")
        case .down: view.send(txt: arrow + "B")
        case .right: view.send(txt: arrow + "C")
        case .left: view.send(txt: arrow + "D")
        case .option, .command: return
        }
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        isControlHeld = false
        view.controlModifier = false
        session?.send(Array(data))
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        session?.resize(columns: newCols, rows: newRows)
    }

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = URL(string: link), ["http", "https"].contains(url.scheme) else { return }
        UIApplication.shared.open(url)
    }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func clipboardCopy(source: TerminalView, content: Data) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
#endif
