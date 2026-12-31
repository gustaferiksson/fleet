#if os(iOS)
import Metal
import MetalPerformanceShaders
import os
import QuartzCore
import RoyalVNCKit

nonisolated final class ScreenPicture: VNCFramebufferAllocator, @unchecked Sendable {
    private struct Pending {
        var memory: [UnsafeMutableRawPointer: MTLBuffer] = [:]
        var changed = CGRect.null
        var isDrawing = false
        var isVisible = true
        var nextDrawing = DispatchTime.now()
    }

    let layer = CAMetalLayer()
    private let device = MTLCreateSystemDefaultDevice()!
    private let commands: MTLCommandQueue
    private let scaler: MPSImageLanczosScale
    private let queue = DispatchQueue(label: "dev.gustaf.fleet.screen", qos: .userInteractive)
    private let pixels = NSLock()
    private let pending = OSAllocatedUnfairLock(uncheckedState: Pending())
    private var source: MTLBuffer?
    private var texture: MTLTexture?
    private var sharpness = CGSize.zero

    init() {
        commands = device.makeCommandQueue()!
        scaler = MPSImageLanczosScale(device: device)
        scaler.edgeMode = .clamp
        layer.device = device
        layer.framebufferOnly = false
        layer.isOpaque = true
        layer.maximumDrawableCount = 2
    }

    func show(_ framebuffer: VNCFramebuffer) {
        nonisolated(unsafe) let source = pending.withLockUnchecked { $0.memory[framebuffer.surfaceAddress] }
        let size = framebuffer.cgSize
        queue.async { [self] in
            self.source = source
            texture = device.makeTexture(descriptor: .texture2DDescriptor(pixelFormat: .bgra8Unorm, width: Int(size.width), height: Int(size.height), mipmapped: false))
        }
    }

    func update(_ region: CGRect) {
        let start: DispatchTime? = pending.withLockUnchecked {
            $0.changed = $0.changed.union(region)
            guard $0.isVisible, !$0.isDrawing else { return nil }
            $0.isDrawing = true
            return $0.nextDrawing
        }
        guard let start else { return }
        queue.asyncAfter(deadline: start, execute: draw)
    }

    // iOS refuses to draw for an app in the background.
    func setVisible(_ isVisible: Bool) {
        pending.withLockUnchecked { $0.isVisible = isVisible }
        if isVisible { update(.infinite) }
    }

    func sharpen(to size: CGSize) {
        queue.async { [self] in
            guard size != sharpness else { return }
            sharpness = size
            draw()
        }
    }

    private func draw() {
        guard let source, let texture, sharpness != .zero else { return pending.withLockUnchecked { $0.isDrawing = false } }

        layer.drawableSize = CGSize(width: min(sharpness.width, CGFloat(texture.width)), height: min(sharpness.height, CGFloat(texture.height)))
        let drawable = layer.nextDrawable()
        let changed = pending.withLockUnchecked {
            defer { ($0.changed, $0.isDrawing, $0.nextDrawing) = (.null, false, .now() + 1 / 60) }
            return $0.changed.intersection(CGRect(x: 0, y: 0, width: texture.width, height: texture.height))
        }

        if !changed.isEmpty, let copying = commands.makeCommandBuffer(), let blit = copying.makeBlitCommandEncoder() {
            let (x, y, rowBytes) = (Int(changed.minX), Int(changed.minY), texture.width * 4)
            blit.copy(
                from: source, sourceOffset: y * rowBytes + x * 4, sourceBytesPerRow: rowBytes, sourceBytesPerImage: 0,
                sourceSize: MTLSize(width: Int(changed.width), height: Int(changed.height), depth: 1),
                to: texture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: x, y: y, z: 0)
            )
            blit.endEncoding()
            pixels.withLock {
                copying.commit()
                copying.waitUntilCompleted()
            }
        }

        guard let drawable, let scaling = commands.makeCommandBuffer() else { return }
        scaler.encode(commandBuffer: scaling, sourceTexture: texture, destinationTexture: drawable.texture)
        scaling.present(drawable)
        scaling.commit()
    }

    func allocate(size: Int) throws -> UnsafeMutableRawPointer {
        guard let buffer = device.makeBuffer(length: size, options: .storageModeShared) else { throw CocoaError(.coderInvalidValue) }
        pending.withLockUnchecked { $0.memory[buffer.contents()] = buffer }
        return buffer.contents()
    }

    func deallocate(buffer: UnsafeMutableRawPointer) {
        pending.withLockUnchecked { $0.memory[buffer] = nil }
    }

    func lockReadOnly() { pixels.lock() }
    func unlockReadOnly() { pixels.unlock() }
    func lockReadWrite() { pixels.lock() }
    func unlockReadWrite() { pixels.unlock() }
}
#endif
