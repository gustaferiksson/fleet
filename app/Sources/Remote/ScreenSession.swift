#if os(iOS)
import Network
import RoyalVNCKit
import SwiftUI

@Observable
final class ScreenSession {
    enum Ending {
        case switchedOff, unreachable, refused, lost, rejected
    }

    enum Button: UInt8 {
        case left = 1, right = 4
    }

    private(set) var size = CGSize.zero
    private(set) var isOpen = false
    private(set) var cursor: ScreenCursor?
    private(set) var held: Set<RemoteKey> = []
    var paste: ((String) -> Void)?
    @ObservationIgnored var room = CGSize.zero
    @ObservationIgnored lazy var picture = ScreenPicture()
    @ObservationIgnored private var connection: ScreenConnection?

    func run(address: String, username: String, password: String) async -> Ending {
        let ending = await open(address: address, username: username, password: password)
        guard ending == .rejected, !Task.isCancelled else { return ending }

        // RoyalVNCKit gets about 1 in 100 correct Apple logins wrong, when a random key starts with a zero byte.
        return await open(address: address, username: username, password: password)
    }

    private func open(address: String, username: String, password: String) async -> Ending {
        let connection = ScreenConnection(address: address, username: username, password: password, picture: picture)
        self.connection = connection
        let deadline = Task {
            try await Task.sleep(for: .seconds(20))
            if !isOpen { connection.close() }
        }
        defer {
            deadline.cancel()
            release()
            connection.close()
            self.connection = nil
            isOpen = false
            cursor = nil
            held = []
        }

        for await event in connection.events {
            switch event {
            case .resized(let size): self.size = size
            case .cursorChanged(let cursor): self.cursor = cursor
            case .opened: isOpen = true
            case .closed(VNCError.authentication(.securityHandshakingFailed)?): return .rejected
            case .closed(VNCError.authentication?): return .refused
            case .closed(VNCError.connection(.failed(NWError.posix(.ECONNREFUSED)?))?): return .switchedOff
            case .closed: return isOpen ? .lost : .unreachable
            }
        }
        return .lost
    }

    func point(at place: CGPoint, holding button: Button? = nil) {
        send(button?.rawValue ?? 0, at: place)
    }

    func click(_ button: Button, at place: CGPoint) {
        send(button.rawValue, at: place)
        send(0, at: place)
    }

    func scroll(rows: Int, columns: Int, at place: CGPoint) {
        let turns = Array(repeating: UInt8(rows > 0 ? 16 : 8), count: abs(rows)) + Array(repeating: UInt8(columns > 0 ? 64 : 32), count: abs(columns))
        for wheel in turns {
            send(wheel, at: place)
            send(0, at: place)
        }
    }

    private func send(_ buttons: UInt8, at place: CGPoint) {
        guard isOpen else { return }
        connection?.send(buttons: buttons, x: UInt16(min(max(place.x, 0), size.width - 1)), y: UInt16(min(max(place.y, 0), size.height - 1)))
    }

    func press(_ key: RemoteKey) {
        switch key {
        case .control, .option, .command:
            let isDown = held.insert(key).inserted
            if !isDown { held.remove(key) }
            send(key.code, isDown: isDown)
        case .escape, .tab, .left, .down, .up, .right:
            strike(key.code)
        }
    }

    func type(_ text: String) {
        for character in text {
            guard !character.isNewline else {
                strike(.return)
                continue
            }

            if character.isUppercase { send(.shift, isDown: true) }
            VNCKeyCode.withCharacter(character).forEach(strike)
            if character.isUppercase { send(.shift, isDown: false) }
        }
    }

    func strike(_ key: VNCKeyCode) {
        send(key, isDown: true)
        send(key, isDown: false)
        release()
    }

    func send(_ key: VNCKeyCode, isDown: Bool) {
        guard isOpen else { return }
        connection?.send(key, isDown: isDown)
    }

    func pressPaste() {
        release()
        press(.command)
        VNCKeyCode.withCharacter("v").forEach(strike)
    }

    func release() {
        held.forEach { send($0.code, isDown: false) }
        held = []
    }
}

private extension RemoteKey {
    var code: VNCKeyCode {
        switch self {
        case .escape: .escape
        case .tab: .tab
        case .control: .control
        case .option: .option
        case .command: .command
        case .left: .leftArrow
        case .down: .downArrow
        case .up: .upArrow
        case .right: .rightArrow
        }
    }
}
#endif
