import LocalAuthentication
import SwiftUI

struct ProcessesView: View {
    @Environment(HostStore.self) private var store
    let host: Host
    let isMac: Bool
    @State private var running: RunningProcesses?
    @State private var error: String?
    @State private var showsApps: Bool
    @State private var sortsByMemory = false
    @State private var isScrolling = false
    @State private var shown: HostProcess?
    @ScaledMetric private var cpuWidth = 72
    @ScaledMetric private var memoryWidth = 88

    init(host: Host, isMac: Bool) {
        self.host = host
        self.isMac = isMac
        _showsApps = State(initialValue: isMac)
    }

    var body: some View {
        let rows = ((showsApps ? running?.apps : running?.processes) ?? [])
            .sorted { sortsByMemory ? $0.memoryBytes > $1.memoryBytes : ($0.cpu, $0.memoryBytes) > ($1.cpu, $1.memoryBytes) }

        ScrollView {
            VStack(spacing: 14) {
                if isMac {
                    Picker("Show", selection: $showsApps) {
                        Text("Apps").tag(true)
                        Text("Processes").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                if running == nil, let error {
                    ContentUnavailableView {
                        Label("No Processes", systemImage: "square.grid.2x2")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Try Again") { Task { await load() } }
                    }
                } else if running != nil, rows.isEmpty {
                    ContentUnavailableView("No Open Apps", systemImage: "square.grid.2x2", description: running?.apps == nil ? Text("Apps can only be listed while someone is logged in.") : nil)
                } else {
                    if let error {
                        Text(error)
                            .font(.subheadline)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(Color.quiet)
                    }
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            Spacer()
                            heading("CPU", isSorted: !sortsByMemory) { sortsByMemory = false }
                                .frame(width: cpuWidth, alignment: .trailing)
                            heading("Memory", isSorted: sortsByMemory) { sortsByMemory = true }
                                .frame(width: memoryWidth, alignment: .trailing)
                        }
                        .padding(.horizontal, 16)

                        if running == nil { placeholders } else { list(of: rows) }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 32)
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
        }
        .onScrollPhaseChange { _, phase in isScrolling = phase != .idle }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .backdrop()
        .navigationTitle(isMac ? "Apps and Processes" : "Processes")
        .navigationSubtitle(host.displayName)
        .toolbarTitleDisplayMode(.inline)
        .sheet(item: $shown) { process in
            ProcessSheet(host: host, process: process) { Task { await load() } }
        }
        .task {
            while !Task.isCancelled {
                // A row must not move away from under the finger.
                if !isScrolling, shown == nil { await load() }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
        .refreshable { await load() }
    }

    private func heading(_ title: String, isSorted: Bool, sort: @escaping () -> Void) -> some View {
        Button(action: sort) {
            HStack(spacing: 4) {
                if isSorted {
                    Image(systemName: "chevron.down")
                        .imageScale(.small)
                }
                Text(title)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(isSorted ? .primary : Color.quiet)
            .fixedSize()
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSorted ? .isSelected : [])
    }

    private func list(of rows: [HostProcess]) -> some View {
        VStack(spacing: 0) {
            ForEach(rows) { process in
                Button { shown = process } label: { row(process) }
                    .buttonStyle(.plain)
                    .overlay(alignment: .top) {
                        if process.id != rows.first?.id {
                            Divider()
                                .padding(.leading, 16)
                        }
                    }
            }
        }
        .glassCard()
    }

    private var placeholders: some View {
        VStack(spacing: 0) {
            ForEach(0..<10) { index in
                row(HostProcess(pid: index, start: .now, name: "Process name", user: "", cpu: 10, memoryBytes: 500_000_000, service: nil, protected: true))
            }
        }
        .redacted(reason: .placeholder)
        .glassCard()
        .accessibilityElement()
        .accessibilityLabel("Loading")
    }

    private func row(_ process: HostProcess) -> some View {
        HStack(spacing: 0) {
            Text(process.name)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Text(process.cpu / 100, format: .percent.precision(.fractionLength(0)))
                .foregroundStyle(sortsByMemory ? Color.quiet : .primary)
            Text(process.memory)
                .foregroundStyle(sortsByMemory ? .primary : Color.quiet)
                .lineLimit(1)
                .frame(width: memoryWidth, alignment: .trailing)
        }
        .monospacedDigit()
        .padding(.horizontal, 16)
        .frame(minHeight: 48)
        .contentShape(.rect)
    }

    private func load() async {
        do {
            let current = try await AgentClient(address: host.address, spkiId: host.spkiId).processes(signedBy: store.readKey())
            guard running == nil || !isScrolling else { return }
            withAnimation(running == nil ? nil : .default) { running = current }
            error = nil
        } catch {
            guard !Task.isCancelled else { return }
            let failure = error as? AgentError
            self.error = failure?.status == 404 ? "Update Fleet on \(host.displayName) to see what runs on it." : failure?.message ?? error.localizedDescription
        }
    }
}

private struct ProcessSheet: View {
    @Environment(HostStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let host: Host
    let process: HostProcess
    let onEnd: () -> Void
    @State private var isBusy = false
    @State private var refusedToQuit = false
    @State private var isConfirming = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                ScrollView {
                    ForEach(details, id: \.title) { title, value in
                        LabeledContent(title) {
                            Text(value)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .frame(minHeight: 44)
                        .overlay(alignment: .bottom) {
                            if title != details.last?.title { Divider() }
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .monospacedDigit()
                .foregroundStyle(.primary, Color.quiet)
                action
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
            .navigationTitle(process.name)
            .navigationSubtitle(host.displayName)
            .toolbarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark", role: .close) { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(width: 380, height: 380)
        #else
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
        #endif
    }

    private var details: [(title: String, value: String)] {
        [
            ("CPU", (process.cpu / 100).formatted(.percent.precision(.fractionLength(0)))),
            ("Memory", process.memory),
            ("Running For", Duration.seconds(max(Date.now.timeIntervalSince(process.start), 1)).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))),
            ("User", process.user),
        ] + (process.service.map { [("Service", Service.displayName(of: $0))] } ?? [])
    }

    @ViewBuilder
    private var action: some View {
        let title = process.service != nil ? "Restart" : refusedToQuit ? "Force Quit" : "Quit"

        if process.protected {
            Text("Protected, so it can\u{2019}t be quit here.")
                .font(.subheadline)
                .foregroundStyle(Color.quiet)
                .frame(minHeight: 50)
        } else {
            VStack(spacing: 12) {
                if let message = error ?? (refusedToQuit ? "\(process.name) is still running. It may be asking to save." : nil) {
                    Text(message)
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(Color.quiet)
                }
                Button(role: .destructive) {
                    if title == "Quit" { Task { await end() } } else { isConfirming = true }
                } label: {
                    Text(title)
                        .fontWeight(.semibold)
                        .opacity(isBusy ? 0 : 1)
                        .overlay {
                            if isBusy {
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(isBusy)
                .confirmationDialog("\(title) \(process.service.map(Service.displayName) ?? process.name) on \(host.displayName)?", isPresented: $isConfirming, titleVisibility: .visible) {
                    Button(title, role: .destructive) { Task { await end() } }
                } message: {
                    if process.service == nil { Text("Changes that are not saved are lost.") }
                }
            }
        }
    }

    private func end() async {
        isBusy = true
        error = nil
        defer { isBusy = false }

        let client = AgentClient(address: host.address, spkiId: host.spkiId)
        do {
            if let service = process.service {
                let key = try await store.actionKey(reason: "Restart \(service) on \(host.displayName).")
                try await client.restart(service: service, signedBy: key)
            } else {
                let key = try await store.actionKey(reason: "Quit \(process.name) on \(host.displayName).")
                guard try await client.quit(process, force: refusedToQuit, signedBy: key) else {
                    refusedToQuit = true
                    return
                }
            }
        } catch let error as LAError where [.userCancel, .appCancel, .systemCancel].contains(error.code) {
            return
        } catch let error as AgentError where error.status == 404 && process.service == nil {
            // It ended by itself in the meantime.
        } catch {
            self.error = (error as? AgentError)?.message ?? error.localizedDescription
            return
        }

        onEnd()
        dismiss()
    }
}
