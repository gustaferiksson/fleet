import SwiftUI
import VisionKit

struct EnrollView: View {
    @Environment(HostStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var lastScanned: String?
    @State private var isEnrolling = false
    @State private var deviceCode: UIImage?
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
            .navigationTitle("Enroll")
            .navigationBarTitleDisplayMode(.inline)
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
            if let deviceCode {
                Section {
                    Image(uiImage: deviceCode)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 240)
                        .frame(maxWidth: .infinity)
                } footer: {
                    Text("On your other device, tap Scan New Device and scan this code.")
                }
            } else {
                if DataScannerViewController.isSupported {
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
                    TextField("fleet://enroll?…", text: $text, axis: .vertical)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Enroll") { enroll(text) }
                        .disabled((EnrollLink(text) == nil && JoinLink(text) == nil) || isEnrolling)
                } header: {
                    Text("Enrollment Link")
                } footer: {
                    if let error {
                        Text(error)
                            .foregroundStyle(.red)
                    }
                }
            }
        }
    }

    private func summary(of enrollment: Enrollment) -> String {
        let notifications = enrollment.watcher == nil ? "" : "Notifications on."
        guard !enrollment.unreached.isEmpty else { return notifications }
        return notifications + " Not reached yet: \(enrollment.unreached.joined(separator: ", ")); open each to bring it up to date."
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
                deviceCode = nil
            }
            do {
                if let link {
                    enrollment = try await store.enroll(link)
                } else if let join {
                    deviceCode = UIImage(qrCode: try store.deviceLink().url)
                    try await store.join(join)
                    dismiss()
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct QRScanner: UIViewControllerRepresentable {
    let onScan: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        context.coordinator.onScan = onScan
        guard !scanner.isScanning else { return }
        try? scanner.startScanning()
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onScan: onScan)
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var onScan: (String) -> Void

        init(onScan: @escaping (String) -> Void) {
            self.onScan = onScan
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let code) in addedItems {
                guard let payload = code.payloadStringValue else { continue }
                onScan(payload)
            }
        }
    }
}
