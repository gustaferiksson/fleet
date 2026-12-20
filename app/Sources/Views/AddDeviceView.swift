import CoreImage.CIFilterBuiltins
import LocalAuthentication
import SwiftUI
import VisionKit

struct AddDeviceView: View {
    @Environment(HostStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var code: UIImage?
    @State private var isScanning = false
    @State private var isApproving = false
    @State private var lastScanned: String?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                if isScanning {
                    Section {
                        QRScanner { payload in
                            guard payload != lastScanned else { return }
                            lastScanned = payload
                            Task { await approve(payload) }
                        }
                        .frame(height: 320)
                        .listRowInsets(EdgeInsets())
                    } footer: {
                        Text("Scan the code the new device shows.")
                    }
                } else {
                    Section {
                        if let code {
                            Image(uiImage: code)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: 240)
                                .frame(maxWidth: .infinity)
                        }
                        Button("Scan New Device") { isScanning = true }
                            .disabled(code == nil || !DataScannerViewController.isSupported)
                    } footer: {
                        Text("In Fleet on the new device, tap Enroll Host and scan this code. Then scan the code it shows.")
                    }
                }

                if let error {
                    Section {
                        Text(error)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Add Device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
                if isApproving {
                    ToolbarItem(placement: .confirmationAction) {
                        ProgressView()
                    }
                }
            }
            .task {
                do {
                    code = UIImage(qrCode: try store.joinLink().url)
                } catch {
                    self.error = error.localizedDescription
                }
            }
        }
    }

    private func approve(_ payload: String) async {
        guard !isApproving else { return }
        guard let device = DeviceLink(payload) else {
            error = "This is not a code from Fleet on a new device."
            return
        }

        isApproving = true
        error = nil
        defer { isApproving = false }

        do {
            let unreached = try await store.approve(device)
            guard unreached.isEmpty else {
                error = "Approved. Not reached yet: \(unreached.joined(separator: ", "))."
                return
            }
            dismiss()
        } catch let error as LAError where [.userCancel, .appCancel, .systemCancel].contains(error.code) {
            lastScanned = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

extension UIImage {
    convenience init?(qrCode text: String) {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let image = CIContext().createCGImage(output, from: output.extent)
        else { return nil }
        self.init(cgImage: image)
    }
}
