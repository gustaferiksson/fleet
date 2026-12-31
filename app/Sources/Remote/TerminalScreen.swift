#if os(iOS)
import NIOCore
import NIOPosix
import SwiftTerm
import SwiftUI

struct TerminalScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let title: String
    let address: String
    let hostKeys: [String]
    let isMac: Bool
    let signIn: SignIn
    let signInRejected: () -> Void
    let tryAgain: () -> Void
    @State private var terminal = RemoteTerminal()
    @State private var attempt = 0
    @State private var failure: String?
    @State private var isClosing = false
    @State private var closeFailed = false

    var body: some View {
        ZStack {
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
                        if terminal.hasConnected {
                            KeyBar(keys: [.escape, .tab, .control], held: terminal.isControlHeld ? [.control] : [], press: terminal.press, paste: terminal.view.paste(text:))
                        }
                    }
            }
        }
        .navigationSubtitle(terminal.numbers.count > 1 ? "Terminal \(terminal.number)" : "")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if !terminal.numbers.isEmpty {
                    Menu("Terminals", systemImage: "square.on.square") {
                        Picker("Terminals", selection: Binding { terminal.number } set: { show($0) }) {
                            ForEach(terminal.numbers, id: \.self) { Text("Terminal \($0)").tag($0) }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                        if let unused = (1...99).first(where: { !terminal.numbers.contains($0) }) {
                            Button("New Terminal", systemImage: "plus") { show(unused) }
                        }
                        Button("Close Terminal \(terminal.number)", systemImage: "xmark", role: .destructive) { isClosing = true }
                    }
                    .disabled(!terminal.isConnected)
                    .confirmationDialog("Close Terminal \(terminal.number) on \(title)?", isPresented: $isClosing, titleVisibility: .visible) {
                        Button("Close Terminal", role: .destructive) {
                            Task { closeFailed = await !terminal.close() }
                        }
                    } message: {
                        Text("What runs in it stops.")
                    }
                }
                Button(terminal.isTyping ? "Hide Keyboard" : "Show Keyboard", systemImage: terminal.isTyping ? "keyboard.chevron.compact.down" : "keyboard") {
                    terminal.isTyping.toggle()
                }
                .disabled(!terminal.isConnected)
            }
        }
        .alert("Terminal \(terminal.number) Did Not Close", isPresented: $closeFailed) {} message: {
            Text("Type exit in it instead.")
        }
        .onChange(of: scenePhase) { previous, _ in
            guard previous == .background, !terminal.isPlainShell else { return }
            failure = nil
            attempt += 1
        }
        .task(id: attempt) { await run() }
    }

    private func show(_ number: Int) {
        guard number != terminal.number else { return }
        terminal.number = number
        attempt += 1
    }

    private func run() async {
        do {
            try await terminal.run(address: address, hostKeys: hostKeys, signIn: signIn)
            dismiss()
        } catch _ where Task.isCancelled {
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
    private enum Replay: Equatable {
        case expected, running(marker: [UInt8]), finished
    }

    @ObservationIgnored let view = RemoteTerminalView(font: UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: 13, weight: .regular)))
    private(set) var isConnected = false
    private(set) var hasConnected = false
    private(set) var isControlHeld = false
    private(set) var numbers: [Int] = []
    var number = 1
    var isTyping = true {
        didSet {
            guard isTyping != oldValue else { return }
            // Still the first responder, so that a hold can select text and a hardware keyboard types.
            view.inputView = isTyping ? nil : UIView()
            view.reloadInputViews()
        }
    }
    @ObservationIgnored private(set) var isPlainShell = false
    @ObservationIgnored private var session: SSHSession?
    @ObservationIgnored private var replay = Replay.expected
    @ObservationIgnored private var isFeeding = false

    private var isReplaying: Bool {
        if case .running = replay { isFeeding } else { false }
    }

    init() {
        view.inputAccessoryView = nil
        view.nativeBackgroundColor = .black
        view.nativeForegroundColor = .white
        view.caretColor = .white
        view.selectedTextBackgroundColor = UIColor(red: 0.1, green: 0.35, blue: 0.7, alpha: 1)
        view.keyboardAppearance = .dark
        view.terminalDelegate = self
        view.typingChanged = { [weak self] in self?.isTyping = $0 }
        view.getTerminal().registerOscHandler(code: 35338) { [weak self] marker in
            guard let self else { return }
            switch replay {
            case .expected: replay = .running(marker: Array(marker))
            case .running(marker: Array(marker)): replay = .finished
            case .running, .finished: return
            }
        }
    }

    isolated deinit {
        view.updateUiClosed()
    }

    func run(address: String, hostKeys: [String], signIn: SignIn) async throws {
        while true {
            let session = try await SSHSession.open(address: address, hostKeys: hostKeys, signIn: signIn)
            let connectedAt = ContinuousClock.now
            self.session = session
            replay = .expected
            defer {
                session.close()
                self.session = nil
                isConnected = false
                isPlainShell = false
            }

            let hasExited: Bool
            do {
                if let running = try? await session.terminals() {
                    if !hasConnected, let first = running.first, !running.contains(number) { number = first }
                    numbers = Set(running + [number]).sorted()
                }
                try Task.checkCancellation()
                isConnected = true
                hasConnected = true
                _ = view.becomeFirstResponder()
                try await session.startShell(number, columns: view.getTerminal().cols, rows: view.getTerminal().rows)
                for try await bytes in session.output {
                    isFeeding = true
                    view.receive(bytes)
                    isFeeding = false
                    isPlainShell = replay == .expected
                    session.readMore()
                }
                hasExited = true
            } catch SSHFailure.closed {
                hasExited = false
            }

            try Task.checkCancellation()
            if hasExited, replay == .finished {
                guard let running = try? await session.terminals(), let next = running.last(where: { $0 < number }) ?? running.first else { return }
                number = next
                continue
            }
            guard connectedAt.duration(to: .now) > .seconds(3) else { throw SSHFailure.closed }
            if hasExited { return }
            guard isPlainShell else { continue }
            // What the lost shell switched on must not reach the new one: the second screen, mouse and focus reports, bracketed paste.
            view.feed(text: "\u{1B}[?1047l\u{1B}[?1000l\u{1B}[?1004l\u{1B}[?1006l\u{1B}[?2004l\u{1B}[!p\r\n")
        }
    }

    func close() async -> Bool {
        guard let session else { return false }
        return (try? await session.closeTerminal(number)) == true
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
        // Whoever asked for these answers got them the first time.
        guard !isReplaying else { return }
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

    func bell(source: TerminalView) {
        guard !isReplaying else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}

    func clipboardCopy(source: TerminalView, content: Data) {
        guard !isReplaying else { return }
        UIPasteboard.general.string = String(decoding: content, as: UTF8.self)
    }

    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
#endif
