import LocalAuthentication
import SwiftUI

struct HostEditView: View {
    @Environment(HostStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var host: Host
    @State private var notifyAfter: Int?
    @State private var delaySelection: TextSelection?
    @FocusState private var isEditingDelay: Bool
    @State private var newGroup = ""
    @State private var isNamingGroup = false
    @State private var isConfirmingRemoval = false
    @State private var isSaving = false
    @State private var error: String?

    init(host: Host) {
        _host = State(initialValue: host)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 12) {
                        DevicePhoto(model: store.model(of: host), health: .ok, scale: 1.4)
                            .frame(height: 140)
                        Text(store.model(of: host)?.title ?? store.readings[host.name]?.status?.model ?? "Unknown Device")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }

                Section {
                    LabeledContent("Name") {
                        TextField("Name", text: Binding(get: { host.label ?? "" }, set: { host.label = $0 }), prompt: Text(host.name))
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Host Name", value: host.name)
                }

                Section {
                    LabeledContent("Group") {
                        Menu {
                            Picker("Group", selection: $host.group) {
                                Text("None").tag(String?.none)
                                ForEach(groups, id: \.self) { group in
                                    Text(group).tag(Optional(group))
                                }
                            }
                            .pickerStyle(.inline)
                            Button("New Group", systemImage: "plus") {
                                newGroup = ""
                                isNamingGroup = true
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(host.group ?? "None")
                                Image(systemName: "chevron.up.chevron.down")
                                    .imageScale(.small)
                            }
                            .foregroundStyle(.secondary)
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                    }
                    Picker("Device", selection: $host.device) {
                        Text("Automatic").tag(String?.none)
                        ForEach(DeviceModel.allCases) { model in
                            Text(model.title).tag(Optional(model.rawValue))
                        }
                    }
                }

                Section {
                    Toggle(store.hasPush ? "Notify When Unreachable" : "Always On", isOn: Binding(get: { host.quiet != true }, set: { host.quiet = !$0 }))
                } footer: {
                    Text(store.hasPush
                        ? "Turn off for a laptop. It shows as asleep when it goes away, and failing services still notify you."
                        : "Turn off for a laptop. It shows as asleep when it goes away.")
                }

                if !store.watchers.isEmpty, !addresses.isEmpty {
                    Section {
                        Toggle("Unlock After a Restart", isOn: Binding { host.unlock != nil } set: { host.unlock = $0 ? Host.Unlock(address: addresses[0]) : nil })
                        if host.unlock != nil, addresses.count > 1 {
                            Picker("Address", selection: $host.unlock) {
                                ForEach(addresses, id: \.self) { address in
                                    Text(address.prefix { $0 != "/" }).tag(Optional(Host.Unlock(address: address)))
                                }
                            }
                        }
                    } footer: {
                        Text("Notifies you when this Mac waits for its FileVault password, so you can unlock it and log in from here. It needs Remote Login, Screen Sharing, an address that stays the same and a watcher on its network.")
                    }
                }

                if let current = store.approvals[host.id]?.notifyAfter {
                    Section {
                        LabeledContent("Notify About Dialogs After") {
                            HStack(spacing: 4) {
                                TextField("Seconds", text: Binding(get: { String(notifyAfter ?? current) }, set: { notifyAfter = min(Int($0) ?? 0, 3600) }), selection: $delaySelection)
                                    .focused($isEditingDelay)
                                    .frame(width: 48)
                                    .labelsHidden()
                                    .multilineTextAlignment(.trailing)
                                    .monospacedDigit()
                                    #if os(iOS)
                                    .keyboardType(.numberPad)
                                    #endif
                                Text((notifyAfter ?? current) == 1 ? "second" : "seconds")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(.rect)
                        .onTapGesture { isEditingDelay = true }
                        .onChange(of: isEditingDelay) {
                            let text = String(notifyAfter ?? current)
                            delaySelection = isEditingDelay ? TextSelection(range: text.startIndex..<text.endIndex) : nil
                        }
                    } footer: {
                        Text("Using the Mac restarts the wait. With 0 you are notified right away, even while you use it.")
                    }
                }

                Section {
                    Button("Remove Host", role: .destructive) { isConfirmingRemoval = true }
                        .confirmationDialog("Remove \(host.displayName)?", isPresented: $isConfirmingRemoval, titleVisibility: .visible) {
                            Button("Remove", role: .destructive) { Task { await submit { try await store.remove(host) } } }
                        } message: {
                            Text("Your watchers stop checking it. Run fleet enroll on it to add it again.")
                        }
                } footer: {
                    if let error {
                        Text(error)
                            .foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(isSaving)
            #if os(macOS)
            .frame(minWidth: 420, idealWidth: 480, minHeight: 480, idealHeight: 560)
            #endif
            .navigationTitle(host.displayName)
            .toolbarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("Save", systemImage: "checkmark") { Task { await submit { try await store.update(host, notifyAfter: notifyAfter) } } }
                    }
                }
            }
            .alert("New Group", isPresented: $isNamingGroup) {
                TextField("Name", text: $newGroup)
                Button("Cancel", role: .cancel) {}
                Button("Add") {
                    let name = newGroup.trimmingCharacters(in: .whitespacesAndNewlines)
                    host.group = name.isEmpty ? host.group : name
                }
            }
        }
    }

    private var addresses: [String] {
        let status = store.readings[host.name]?.status
        let current = status?.os.hasPrefix("macOS") == true ? status?.networks?.map(\.address) ?? [] : []
        return current + [host.unlock?.address].compactMap(\.self).filter { !current.contains($0) }
    }

    private var groups: [String] {
        Set((store.hosts + [host]).compactMap(\.group)).sorted()
    }

    private func submit(_ change: () async throws -> Void) async {
        isSaving = true
        error = nil
        defer { isSaving = false }

        do {
            try await change()
            dismiss()
        } catch let error as LAError where [.userCancel, .appCancel, .systemCancel].contains(error.code) {
            return
        } catch {
            self.error = error.localizedDescription
        }
    }
}
