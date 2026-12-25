import SwiftUI
#if os(iOS)
import VisionKit

struct QRScanner: UIViewControllerRepresentable {
    static var isSupported: Bool { DataScannerViewController.isSupported }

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
#else
import AVFoundation
import Vision

struct QRScanner: NSViewRepresentable {
    static var isSupported: Bool { AVCaptureDevice.default(for: .video) != nil }

    let onScan: (String) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let preview = AVCaptureVideoPreviewLayer(session: context.coordinator.session)
        preview.videoGravity = .resizeAspectFill
        view.layer = preview
        view.wantsLayer = true
        context.coordinator.start()
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.onScan = onScan
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.stop()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onScan: onScan)
    }

    final class Coordinator: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
        // AVCaptureSession is safe to start and stop from a serial queue other than the main thread.
        nonisolated(unsafe) let session = AVCaptureSession()
        var onScan: (String) -> Void
        private var isStopped = false
        private let queue = DispatchQueue(label: "dev.gustaf.fleet.scanner")

        init(onScan: @escaping (String) -> Void) {
            self.onScan = onScan
        }

        func start() {
            Task {
                guard await AVCaptureDevice.requestAccess(for: .video), !isStopped,
                      let device = AVCaptureDevice.default(for: .video),
                      let input = try? AVCaptureDeviceInput(device: device)
                else { return }

                let output = AVCaptureVideoDataOutput()
                output.alwaysDiscardsLateVideoFrames = true
                output.setSampleBufferDelegate(self, queue: queue)
                session.beginConfiguration()
                if session.canAddInput(input) { session.addInput(input) }
                if session.canAddOutput(output) { session.addOutput(output) }
                session.commitConfiguration()
                queue.async { self.session.startRunning() }
            }
        }

        func stop() {
            isStopped = true
            queue.async { self.session.stopRunning() }
        }

        nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
            guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

            let request = VNDetectBarcodesRequest()
            request.symbologies = [.qr]
            try? VNImageRequestHandler(cvPixelBuffer: pixels).perform([request])
            guard let payload = request.results?.first?.payloadStringValue else { return }

            Task { @MainActor in onScan(payload) }
        }
    }
}
#endif
