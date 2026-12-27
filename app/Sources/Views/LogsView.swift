import SwiftUI

struct LogsView: View {
    @Environment(HostStore.self) private var store
    let host: Host
    let service: String
    @State private var lines: [LogLine] = []
    @State private var isFollowing = false
    @State private var isLoading = true
    @State private var error: String?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(lines) { line in
                    Text("\(Text(line.time, format: .dateTime.hour().minute().second()).foregroundStyle(.secondary)) \(line.message)")
                        .font(.caption.monospaced())
                        .foregroundStyle(line.priority <= 3 ? .red : line.priority == 4 ? .orange : .primary)
                        .textSelection(.enabled)
                }
            }
            .padding(16)
        }
        .defaultScrollAnchor(.bottom)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .overlay {
            if lines.isEmpty {
                if let error {
                    ContentUnavailableView("Logs Unavailable", systemImage: "network.slash", description: Text(error))
                } else if isLoading {
                    ProgressView()
                } else {
                    ContentUnavailableView("No Logs", systemImage: "text.alignleft")
                }
            }
        }
        .navigationTitle("Logs")
        .toolbarTitleDisplayMode(.inline)
        .toolbar {
            Toggle("Follow", systemImage: "dot.radiowaves.left.and.right", isOn: $isFollowing)
        }
        .task(id: isFollowing) { await load() }
    }

    private func load() async {
        isLoading = true
        error = nil
        defer { isLoading = false }

        do {
            let stream = try await AgentClient(address: host.address, spkiId: host.spkiId)
                .logs(service: service, lines: 200, follow: isFollowing, signedBy: store.readKey())
            lines = []
            for try await line in stream {
                lines.append(line)
                if lines.count > 2000 { lines.removeFirst(lines.count - 2000) }
            }
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }

        if isFollowing && !Task.isCancelled { isFollowing = false }
    }
}
