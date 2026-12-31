#if os(iOS)
import LocalAuthentication
import SwiftUI

struct ScreenView: View {
    private struct Attempt: Equatable {
        var number = 0
        var isInBackground = false
    }

    let host: Host
    let address: String
    let signIn: SignIn
    let context: LAContext
    let clipboardKey: (any SigningKey)?
    let signInRejected: () -> Void
    @Environment(HostStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @State private var session = ScreenSession()
    @State private var attempt = Attempt()
    @State private var failure: String?
    @State private var isTyping = false
    @State private var display: Display?
    @State private var isResizing = false
    @State private var resizedAt = Date.distantPast
    @State private var resizeFailure: String?
    @State private var pasteFailure: String?
    @AppStorage("screenTrackpad") private var isTrackpad = false

    var body: some View {
        ZStack {
            Color.black
            if let failure {
                ContentUnavailableView {
                    Label("Not Connected", systemImage: "display")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Try Again") { attempt.number += 1 }
                }
            } else {
                if session.size != .zero {
                    ScreenCanvas(session: session, isTrackpad: isTrackpad, isTyping: $isTyping)
                        .allowsHitTesting(session.isOpen && !isResizing)
                        .opacity(session.isOpen && !isResizing ? 1 : 0.4)
                        .accessibilityElement()
                        .accessibilityLabel("Screen of \(host.displayName)")
                        .accessibilityDirectTouch()
                }
                if !session.isOpen || isResizing { ProgressView().controlSize(.large) }
            }
        }
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if let display { sizeMenu(display) }
                Toggle("Trackpad", systemImage: "cursorarrow", isOn: $isTrackpad)
                Toggle("Keyboard", systemImage: "keyboard", isOn: $isTyping)
                    .disabled(!session.isOpen)
            }
        }
        .alert("Couldn\u{2019}t Change the Screen Size", isPresented: Binding(get: { resizeFailure != nil }, set: { if !$0 { resizeFailure = nil } })) {
        } message: {
            Text(resizeFailure ?? "")
        }
        .alert("Couldn\u{2019}t Paste", isPresented: Binding(get: { pasteFailure != nil }, set: { if !$0 { pasteFailure = nil } })) {
        } message: {
            Text(pasteFailure ?? "")
        }
        .navigationTitle(host.displayName)
        .toolbarTitleDisplayMode(.inline)
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .persistentSystemOverlays(.hidden)
        .task(id: scenePhase) { await followScene() }
        .task(id: attempt) { await connect() }
        .onChange(of: clipboardKey != nil, initial: true) {
            session.paste = clipboardKey.map { key in { paste($0, key: key) } }
        }
        .task(id: session.isOpen) {
            guard session.isOpen else { return }
            display = try? await store.display(of: host)
        }
    }

    private func sizeMenu(_ display: Display) -> some View {
        Menu("Screen Size", systemImage: "display") {
            if display.virtual {
                Button("Fit This \(UIDevice.current.model)") {
                    // A Mac's windows need about 800 points in both directions.
                    let scale = max(1, 800 / min(session.room.width, session.room.height))
                    resize(to: Display.Size(width: Int(session.room.width * scale), height: Int(session.room.height * scale), retina: true))
                }
            }
            Picker("Screen Size", selection: Binding(get: { display.size }, set: resize)) {
                ForEach(display.sizes, id: \.self) { size in
                    Text(verbatim: "\(size.width) × \(size.height)")
                }
            }
            .pickerStyle(.inline)
        }
        .disabled(!session.isOpen || isResizing)
    }

    private func resize(to size: Display.Size) {
        isResizing = true
        Task {
            do {
                display = try await store.setDisplay(size, on: host, context: context)
            } catch {
                resizeFailure = error.localizedDescription
            }
            resizedAt = .now
            isResizing = false
        }
    }

    private func paste(_ text: String, key: any SigningKey) {
        Task {
            do {
                try await AgentClient(address: host.address, spkiId: host.spkiId).setClipboard(Clipboard(text: text), signedBy: key)
                session.pressPaste()
            } catch {
                pasteFailure = error.localizedDescription
            }
        }
    }

    // iOS lets an app run for about 30 s after it is left.
    private func followScene() async {
        session.picture.setVisible(scenePhase != .background)
        guard scenePhase == .background else {
            attempt.isInBackground = false
            return
        }

        let time = UIApplication.shared.beginBackgroundTask()
        defer { UIApplication.shared.endBackgroundTask(time) }
        try? await Task.sleep(for: .seconds(20))
        guard !Task.isCancelled else { return }
        attempt.isInBackground = true
        try? await Task.sleep(for: .seconds(1))
    }

    private func connect() async {
        guard !attempt.isInBackground else { return }

        failure = nil
        let ending = await session.run(address: address, username: signIn.username, password: signIn.password ?? "")
        guard !Task.isCancelled else { return }
        if ending != .rejected, isResizing || resizedAt.timeIntervalSinceNow > -20 {
            try? await Task.sleep(for: .seconds(1))
            attempt.number += 1
            return
        }

        isTyping = false
        switch ending {
        case .switchedOff: failure = "Turn on Screen Sharing on this Mac in System Settings > General > Sharing."
        case .unreachable: failure = "\(host.displayName) does not answer."
        case .refused: failure = "\(host.displayName) refused the connection."
        case .lost: failure = "The connection to \(host.displayName) was lost."
        case .rejected: signInRejected()
        }
    }
}
#endif
