import CoreImage.CIFilterBuiltins
import LocalAuthentication
import SwiftUI

struct AddDeviceView: View {
    @Environment(HostStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var link: JoinLink?
    @State private var code: Image?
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
                        if let link, let code {
                            code
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: 240)
                                .frame(maxWidth: .infinity)
                            ShareLink("Share Link", item: link.url)
                        }
                        Button("Scan New Device") { isScanning = true }
                            .disabled(link == nil || !QRScanner.isSupported)
                    } footer: {
                        Text("In Fleet on the new device, tap Enroll Host and scan this code or paste its link. Then scan the code it shows.")
                    }

                    #if os(macOS)
                    Section {
                        PasteButton(payloadType: String.self) { strings in
                            Task { await approve(strings.first ?? "") }
                        }
                        .disabled(isApproving)
                    } footer: {
                        Text("Or paste the link the new device shares.")
                    }
                    #endif
                }

                if let error {
                    Section {
                        Text(error)
                            .foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            #if os(macOS)
            .frame(minWidth: 420, idealWidth: 480, minHeight: 480, idealHeight: 640)
            #endif
            .navigationTitle("Add Device")
            .toolbarTitleDisplayMode(.inline)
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
                    let link = try store.joinLink()
                    self.link = link
                    code = Image(qrCode: link.url)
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

extension Image {
    init?(qrCode text: String) {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let image = CIContext().createCGImage(output, from: output.extent)
        else { return nil }
        self.init(decorative: image, scale: 1)
    }
}
