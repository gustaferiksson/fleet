import LocalAuthentication
import SwiftUI

struct SettingsView: View {
    static let setupGuide = URL(string: "https://github.com/gustaferiksson/fleet#install")!
    private static let privacyPolicy = URL(string: "https://github.com/gustaferiksson/fleet/blob/main/PRIVACY.md")!
    #if os(iOS)
    private static let licenses = (try? String(contentsOf: Bundle.main.url(forResource: "Licenses", withExtension: "txt")!, encoding: .utf8)) ?? ""
    #endif

    @Environment(HostStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var ownKeyId: String?
    @State private var revoking: KeySet.Device?
    @State private var isAddingDevice = false
    @State private var isEnrolling = false
    @State private var message: String?
    @AppStorage("backdrop") private var backdrop = Backdrop.goldenGate
    @AppStorage("groupsByTag") private var groupsByTag = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(store.keySet?.devices ?? []) { device in
                        let isOwn = device.keys.contains { $0.id == ownKeyId }
                        LabeledContent {
                            if isOwn {
                                Text("This Device")
                            }
                        } label: {
                            Text(device.label)
                            Text(device.canAct ? "Can restart and reboot" : "Read only")
                        }
                        .swipeActions {
                            if !isOwn {
                                Button("Revoke", role: .destructive) { revoking = device }
                            }
                        }
                    }
                    Button("Add Device") { isAddingDevice = true }
                        .disabled(store.watchers.isEmpty || store.keySet == nil || store.isDemo)
                } header: {
                    Text("Devices")
                } footer: {
                    if let message {
                        Text(message)
                    } else if store.watchers.isEmpty {
                        Text("Adding a device needs a watcher.")
                    }
                }

                Section {
                    ForEach(store.watchers) { watcher in
                        let sighting = store.sightings[watcher.id]
                        LabeledContent {
                            if sighting?.isReachable == false {
                                Text("Unreachable")
                                    .foregroundStyle(.red)
                            } else if let lastSeen = sighting?.lastSeen {
                                Text(lastSeen, format: .relative(presentation: .numeric, unitsStyle: .narrow))
                            }
                        } label: {
                            if watcher.isPrimary {
                                Text("\(watcher.name)  \(Text("Primary").font(.caption).foregroundStyle(.tertiary))")
                            } else {
                                Text(watcher.name)
                            }
                            Text(watcher.address)
                        }
                    }
                    Button("Enroll Host or Watcher") { isEnrolling = true }
                        .disabled(store.isDemo)
                } header: {
                    Text("Watchers")
                } footer: {
                    Text("Watchers check your hosts around the clock and \(store.hasPush ? "notify this device when something fails" : "keep a history of what they notice").")
                }

                Section {
                    Toggle("Group by Tailscale Tag", isOn: $groupsByTag)
                } footer: {
                    if store.readings.values.contains(where: { $0.status?.tagGroup != nil }) {
                        Text("Hosts without a tag keep their own group.")
                    } else {
                        Text("No host reports a tag yet. Hosts need Fleet 0.4.0 or later and a tag in Tailscale.")
                    }
                }

                if Image(photo: Backdrop.goldenGate.rawValue) != nil {
                    Section("Appearance") {
                        Picker("Background", selection: $backdrop) {
                            ForEach(Backdrop.allCases) { backdrop in
                                Text(backdrop.title).tag(backdrop)
                            }
                        }
                    }
                }

                Section {
                    Link("Setup Guide", destination: Self.setupGuide)
                    Link("Privacy Policy", destination: Self.privacyPolicy)
                    #if os(iOS)
                    NavigationLink("Acknowledgements") {
                        ScrollView {
                            Text(Self.licenses)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .padding()
                        }
                        .navigationTitle("Acknowledgements")
                    }
                    #endif
                }
            }
            .formStyle(.grouped)
            #if os(macOS)
            .frame(minWidth: 420, idealWidth: 480, minHeight: 480, idealHeight: 640)
            #endif
            .navigationTitle("Settings")
            .toolbarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog(
                "Revoke \(revoking?.label ?? "")?",
                isPresented: .init(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
                titleVisibility: .visible,
                presenting: revoking
            ) { device in
                Button("Revoke", role: .destructive) { Task { await revoke(device) } }
            } message: { _ in
                Text("It can no longer read or control your servers.")
            }
            .sheet(isPresented: $isAddingDevice) { AddDeviceView() }
            .sheet(isPresented: $isEnrolling) { EnrollView() }
            .task {
                ownKeyId = try? store.readKey().keyId
                await store.syncKeySet()
            }
        }
    }

    private func revoke(_ device: KeySet.Device) async {
        message = nil
        do {
            let unreached = try await store.revoke(device)
            message = unreached.isEmpty ? nil : "Not reached yet: \(unreached.joined(separator: ", "))."
        } catch let error as LAError where [.userCancel, .appCancel, .systemCancel].contains(error.code) {
            return
        } catch {
            message = error.localizedDescription
        }
    }
}
