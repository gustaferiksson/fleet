import SwiftUI

struct EnrollView: View {
    @Environment(HostStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var lastScanned: String?
    @State private var isEnrolling = false
    @State private var device: DeviceLink?
    @State private var deviceCode: Image?
    @State private var enrollment: Enrollment?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Group {
                if let enrollment {
                    ContentUnavailableView {
                        Label("\(enrollment.host ?? enrollment.watcher ?? "Server") added", systemImage: "checkmark.circle.fill")
                    } description: {
                        Text(summary(of: enrollment))
                    }
                } else {
                    form
                }
            }
            #if os(macOS)
            .frame(minWidth: 420, idealWidth: 480, minHeight: 480, idealHeight: 640)
            #endif
            .navigationTitle("Enroll")
            .toolbarTitleDisplayMode(.inline)
            .toolbar {
                if enrollment != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                } else {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", role: .cancel) { dismiss() }
                    }
                }
                if isEnrolling {
                    ToolbarItem(placement: .confirmationAction) {
                        ProgressView()
                    }
                }
            }
        }
    }

    private var form: some View {
        Form {
            if let device, let deviceCode {
                Section {
                    deviceCode
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 240)
                        .frame(maxWidth: .infinity)
                    ShareLink("Share Link", item: device.url)
                } footer: {
                    Text("On your other device, tap Scan New Device and scan this code.")
                }
            } else {
                if QRScanner.isSupported {
                    Section {
                        QRScanner { payload in
                            guard payload != lastScanned else { return }
                            lastScanned = payload
                            enroll(payload)
                        }
                        .frame(height: 320)
                        .listRowInsets(EdgeInsets())
                    } footer: {
                        Text("Scan the code printed by fleet install or fleet enroll, or shown by Add Device on another device.")
                    }
                }

                Section {
                    #if os(macOS)
                    PasteButton(payloadType: String.self) { strings in
                        Task { enroll(strings.first ?? "") }
                    }
                    #endif
                    TextField("Enrollment Link", text: $text, prompt: Text("fleet://enroll?…"), axis: .vertical)
                        .labelsHidden()
                        .font(.body.monospaced())
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                    Button("Enroll") { enroll(text) }
                        .disabled((EnrollLink(text) == nil && JoinLink(text) == nil) || isEnrolling)
                } header: {
                    Text("Enrollment Link")
                } footer: {
                    if let error {
                        Text(error)
                            .foregroundStyle(.red)
                    } else {
                        #if os(macOS)
                        Text("Or copy the link printed by fleet install or fleet enroll, or shared by Add Device on your iPhone, and paste it here.")
                        #endif
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func summary(of enrollment: Enrollment) -> String {
        let watching = enrollment.watcher == nil ? "" : store.hasPush ? "Notifications on." : "Your hosts are now being watched."
        guard !enrollment.unreached.isEmpty else { return watching }
        return watching + " Not reached yet: \(enrollment.unreached.joined(separator: ", ")); open each to bring it up to date."
    }

    private func enroll(_ text: String) {
        guard !isEnrolling else { return }
        let link = EnrollLink(text)
        let join = JoinLink(text)
        guard link != nil || join != nil else {
            error = "This is not a fleet enrollment link."
            return
        }

        isEnrolling = true
        error = nil
        Task {
            defer {
                isEnrolling = false
                device = nil
                deviceCode = nil
            }
            do {
                if let link {
                    enrollment = try await store.enroll(link)
                } else if let join {
                    let device = try store.deviceLink()
                    self.device = device
                    deviceCode = Image(qrCode: device.url)
                    try await store.join(join)
                    dismiss()
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
