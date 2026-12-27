import LocalAuthentication
import SwiftUI

struct ServiceDetailView: View {
    @Environment(HostStore.self) private var store
    let host: Host
    @State private var service: Service
    @State private var isConfirmingRestart = false
    @State private var isRestarting = false
    @State private var error: String?

    init(host: Host, service: Service) {
        self.host = host
        _service = State(initialValue: service)
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("State") {
                    ServiceStateLabel(state: service.state)
                }
                if let since = service.since {
                    LabeledContent("Since") {
                        Text(since, format: .relative(presentation: .named))
                    }
                }
                LabeledContent("Restarts", value: service.restarts, format: .number)
                LabeledContent("Kind", value: service.kind.rawValue)
                if let image = service.image {
                    LabeledContent("Image") {
                        Text(image)
                            .textSelection(.enabled)
                    }
                }
            }

            Section {
                NavigationLink("Logs") {
                    LogsView(host: host, service: service.id)
                }
            }

            Section {
                Button("Restart", role: .destructive) { isConfirmingRestart = true }
                    .disabled(isRestarting)
                    .confirmationDialog("Restart \(service.id) on \(host.name)?", isPresented: $isConfirmingRestart, titleVisibility: .visible) {
                        Button("Restart", role: .destructive) { Task { await restart() } }
                    }
            } footer: {
                if let error {
                    Text(error)
                        .foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(service.id)
        .toolbarTitleDisplayMode(.inline)
        .backdrop()
        .refreshable { await refresh() }
    }

    private func restart() async {
        isRestarting = true
        error = nil
        defer { isRestarting = false }

        do {
            let key = try await store.actionKey(reason: "Restart \(service.id) on \(host.name).")
            try await AgentClient(address: host.address, spkiId: host.spkiId).restart(service: service.id, signedBy: key)
        } catch let error as LAError where [.userCancel, .appCancel, .systemCancel].contains(error.code) {
            return
        } catch {
            self.error = error.localizedDescription
            return
        }

        await refresh()
        await store.refresh()
    }

    private func refresh() async {
        do {
            let status = try await AgentClient(address: host.address, spkiId: host.spkiId).status(signedBy: store.readKey())
            guard let current = status.services.first(where: { $0.id == service.id }) else {
                error = "\(host.name) no longer reports \(service.id)."
                return
            }
            service = current
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }
}

struct ServiceStateLabel: View {
    let state: Service.State

    var body: some View {
        Label(state.rawValue.capitalized, systemImage: state.symbol)
            .labelStyle(.titleAndIcon)
            .foregroundStyle(state.color)
    }
}

extension Service.State {
    var symbol: String {
        switch self {
        case .running: "checkmark.circle.fill"
        case .starting, .stopping: "arrow.trianglehead.2.clockwise"
        case .stopped: "stop.circle"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    var color: Color {
        switch self {
        case .running: .green
        case .starting, .stopping: .orange
        case .stopped: .secondary
        case .failed: .red
        }
    }
}
