#if os(iOS)
import SwiftUI

struct ScreenView: View {
    private struct Attempt: Equatable {
        var number = 0
        var isInBackground = false
    }

    let title: String
    let address: String
    let username: String
    let password: String
    let signInRejected: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var session = ScreenSession()
    @State private var attempt = Attempt()
    @State private var failure: String?
    @State private var isTyping = false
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
                        .allowsHitTesting(session.isOpen)
                        .opacity(session.isOpen ? 1 : 0.4)
                        .accessibilityElement()
                        .accessibilityLabel("Screen of \(title)")
                        .accessibilityDirectTouch()
                }
                if !session.isOpen { ProgressView().controlSize(.large) }
            }
        }
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Toggle("Trackpad", systemImage: "cursorarrow", isOn: $isTrackpad)
                Toggle("Keyboard", systemImage: "keyboard", isOn: $isTyping)
                    .disabled(!session.isOpen)
            }
        }
        .navigationTitle(title)
        .toolbarTitleDisplayMode(.inline)
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .persistentSystemOverlays(.hidden)
        .onChange(of: scenePhase) { attempt.isInBackground = scenePhase == .background }
        .task(id: attempt) { await connect() }
    }

    private func connect() async {
        guard !attempt.isInBackground else { return }

        failure = nil
        let ending = await session.run(address: address, username: username, password: password)
        guard !Task.isCancelled else { return }

        isTyping = false
        switch ending {
        case .switchedOff: failure = "Turn on Screen Sharing on this Mac in System Settings > General > Sharing."
        case .unreachable: failure = "\(title) does not answer."
        case .refused: failure = "\(title) refused the connection."
        case .lost: failure = "The connection to \(title) was lost."
        case .rejected: signInRejected()
        }
    }
}
#endif
