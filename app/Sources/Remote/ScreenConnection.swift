#if os(iOS)
import Foundation
import Network
@preconcurrency import RoyalVNCKit
import UIKit

nonisolated final class ScreenConnection: VNCConnectionDelegate, @unchecked Sendable {
    enum Event {
        case resized(CGSize)
        case cursorChanged(ScreenCursor?)
        case opened
        case closed(Error?)
    }

    let events: AsyncStream<Event>
    private let report: AsyncStream<Event>.Continuation
    private let username: String
    private let password: String
    private let picture: ScreenPicture
    private let connection: VNCConnection
    private var socket: NWConnection?

    init(address: String, username: String, password: String, picture: ScreenPicture) {
        (events, report) = AsyncStream.makeStream()
        self.username = username
        self.password = password
        self.picture = picture
        connection = VNCConnection(
            settings: .init(
                isDebugLoggingEnabled: false, hostname: address, port: 5900, isShared: true, isScalingEnabled: true, useDisplayLink: false,
                inputMode: .none, isClipboardRedirectionEnabled: false, colorDepth: .depth24Bit, frameEncodings: .default
            ),
            logger: VNCCustomLogger(logDebugHandler: { _ in }, logInfoHandler: { _ in }, logWarningHandler: { _ in }, logErrorHandler: { _ in }),
            framebufferAllocator: picture,
            context: nil
        )
        connection.delegate = self
        connection.connect()
    }

    func close() {
        connection.disconnect()
    }

    func send(buttons: UInt8, x: UInt16, y: UInt16) {
        send([5, buttons, UInt8(x >> 8), UInt8(truncatingIfNeeded: x), UInt8(y >> 8), UInt8(truncatingIfNeeded: y)])
    }

    func send(_ key: VNCKeyCode, isDown: Bool) {
        send([4, isDown ? 1 : 0, 0, 0] + withUnsafeBytes(of: key.rawValue(forAppleRemoteDesktop: true).bigEndian, Array.init))
    }

    private func send(_ message: [UInt8]) {
        socket?.send(content: Data(message), completion: .idempotent)
    }

    func connection(_ connection: VNCConnection, stateDidChange state: VNCConnection.ConnectionState) {
        switch state.status {
        case .connected: report.yield(.opened)
        case .disconnected:
            report.yield(.closed(state.error))
            report.finish()
        case .connecting, .disconnecting: break
        }
    }

    func connection(_ connection: VNCConnection, credentialFor type: VNCAuthenticationType, completion: @escaping (VNCCredential?) -> Void) {
        // The other logins would send the Mac's password with weak encryption, and RoyalVNCKit writes past its buffer above 63 bytes.
        let isAllowed = type == .appleRemoteDesktop && max(username.utf8.count, password.utf8.count) <= 63
        completion(isAllowed ? VNCUsernamePasswordCredential(username: username, password: password) : nil)
    }

    func connection(_ connection: VNCConnection, didCreateFramebuffer framebuffer: VNCFramebuffer) {
        // RoyalVNCKit's own input queue is not thread-safe and loses events, so input is written straight to its socket.
        socket = Mirror(reflecting: connection).children.lazy.compactMap { $0.value as? NWConnection }.first
        self.connection(connection, didResizeFramebuffer: framebuffer)
    }

    func connection(_ connection: VNCConnection, didResizeFramebuffer framebuffer: VNCFramebuffer) {
        picture.show(framebuffer)
        report.yield(.resized(framebuffer.cgSize))
    }

    func connection(_ connection: VNCConnection, didUpdateFramebuffer framebuffer: VNCFramebuffer, x: UInt16, y: UInt16, width: UInt16, height: UInt16) {
        picture.update(CGRect(x: Int(x), y: Int(y), width: Int(width), height: Int(height)))
    }

    func connection(_ connection: VNCConnection, didUpdateCursor cursor: VNCCursor) {
        report.yield(.cursorChanged(cursor.cgImage.map { ScreenCursor(image: UIImage(cgImage: $0), hotspot: cursor.cgHotspot) }))
    }
}
#endif
