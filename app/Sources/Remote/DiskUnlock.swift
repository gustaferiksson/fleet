#if os(iOS)
import Foundation
import LocalAuthentication
import Network
import NIOCore
import NIOPosix
import NIOSSH
import Security

enum UnlockFailure: Error {
    case needsSignIn, notLoggedIn(String)
}

extension HostStore {
    func unlock(_ host: Host, username: String) async throws {
        guard !username.isEmpty else { throw UnlockFailure.needsSignIn }

        let context = LAContext()
        let key = try await actionKey(reason: "Unlock \(host.displayName).", context: context)
        guard let password = MacPassword.load(for: host, use: .remote, context: context) ?? MacPassword.load(for: host, context: context) else {
            throw UnlockFailure.needsSignIn
        }
        guard unlocking[host.id] == nil else { return }
        unlocking[host.id] = .unlocking
        defer { unlocking[host.id] = nil }

        try await openDisk(of: host, with: SignIn(username: username, password: password, key: nil), signedBy: key)

        guard try await hasAnswered(host, within: .seconds(180)) else { throw StoreError("\(host.displayName) took the password, but did not come back.") }

        unlocking[host.id] = .loggingIn
        do {
            try await AgentClient(address: host.address, spkiId: host.spkiId).logIn(username: username, password: password, signedBy: key)
        } catch {
            let reason = (error as? AgentError)?.message ?? ""
            throw UnlockFailure.notLoggedIn(reason.isEmpty ? error.localizedDescription : reason)
        }
        _ = try await hasAnswered(host, within: .seconds(30))
    }

    private func openDisk(of host: Host, with signIn: SignIn, signedBy key: any SigningKey) async throws {
        let hostKeys = readings[host.name]?.status?.sshHostKeys ?? []
        guard !hostKeys.isEmpty else { throw StoreError("Fleet has not seen the SSH key of \(host.displayName) yet, so it cannot tell whether the right Mac answers.") }

        var refusals: Set<Int> = []
        for watcher in watchers where sightings[watcher.id]?.isReachable != false {
            do {
                return try await DiskUnlock.send(signIn, to: host, hostKeys: hostKeys, through: watcher, signedBy: key)
            } catch let error as AgentError {
                refusals.insert(error.status)
            } catch is NWError {}
        }
        guard !refusals.contains(429) else { throw StoreError("Another device is unlocking \(host.displayName).") }
        throw StoreError(refusals.contains(504) ? "\(host.displayName) did not answer." : "No watcher on the network of \(host.displayName) answered.")
    }
}

private enum DiskUnlock {
    static func send(_ signIn: SignIn, to host: Host, hostKeys: [String], through watcher: Watcher, signedBy key: any SigningKey) async throws {
        let request = try AgentClient(address: watcher.address, spkiId: watcher.spkiId).request(method: "POST", path: "/ssh", body: JSONEncoder().encode(["spki": host.spkiId]), key: key)
        guard let url = request.url, let name = url.host(percentEncoded: false), let port = NWEndpoint.Port(rawValue: UInt16(url.port ?? 443)) else { throw URLError(.badURL) }

        let headers = (request.allHTTPHeaderFields ?? [:]).map { "\($0): \($1)\r\n" }.joined()
        let body = request.httpBody ?? Data()
        let opening = Data("POST /ssh HTTP/1.1\r\nHost: \(watcher.address)\r\nConnection: Upgrade\r\nUpgrade: ssh\r\nContent-Length: \(body.count)\r\n\(headers)\r\n".utf8) + body
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(name), port: port)

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await carry(signIn, hostKeys: hostKeys, to: endpoint, pin: watcher.spkiId, opening: opening) }
            group.addTask {
                try await Task.sleep(for: .seconds(60))
                throw SSHFailure.closed
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    // SSH runs inside the watcher's TLS connection, so the watcher only passes on what it cannot read.
    private nonisolated static func carry(_ signIn: SignIn, hostKeys: [String], to endpoint: NWEndpoint, pin: String, opening: Data) async throws {
        let tunnel = NetworkConnection(to: endpoint) {
            TLS { TCP().connectionTimeout(10) }.certificateValidator { _, trust in PinnedSessionDelegate.accepts(sec_trust_copy_ref(trust).takeRetainedValue(), pin: pin) }
        }
        try await tunnel.send(opening)

        var answer = Data()
        while answer.firstRange(of: Data("\r\n\r\n".utf8)) == nil {
            let message = try await tunnel.receive(atMost: 4_096)
            guard !message.metadata.endOfStream else { throw NWError.posix(.ECONNRESET) }
            answer += message.content
        }
        guard let end = answer.firstRange(of: Data("\r\n\r\n".utf8))?.upperBound else { return }
        let status = String(decoding: answer.prefix(12), as: UTF8.self).split(separator: " ").last.flatMap { Int($0) } ?? 0
        guard status == 101 else { throw AgentError(status: status, message: "") }

        var sockets: [CInt] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw POSIXError(.EMFILE) }
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let near = try await ClientBootstrap(group: loop).withConnectedSocket(sockets[1]) { channel in
            channel.eventLoop.makeCompletedFuture { try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel) }
        }

        let early = answer[end...]
        let passing = Task {
            try await near.executeThenClose { inbound, outbound in
                try await outbound.write(ByteBuffer(bytes: early))
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { for try await bytes in inbound { try await tunnel.send(Data(bytes.readableBytesView)) } }
                    group.addTask {
                        while true {
                            let message = try await tunnel.receive(atMost: 65_536)
                            try await outbound.write(ByteBuffer(bytes: message.content))
                            guard !message.metadata.endOfStream else { return }
                        }
                    }
                    defer { group.cancelAll() }
                    try await group.next()
                }
            }
        }
        defer { passing.cancel() }
        try await enter(signIn, hostKeys: hostKeys, through: sockets[0], on: loop)
    }

    // A Mac that accepts the password closes the connection without another word.
    private nonisolated static func enter(_ signIn: SignIn, hostKeys: [String], through socket: CInt, on loop: any EventLoop) async throws {
        let trusted = Set(hostKeys.compactMap { try? NIOSSHPublicKey(openSSHPublicKey: $0) })
        let ended = loop.makePromise(of: Void.self)
        do {
            let channel = try await ClientBootstrap(group: loop)
                .channelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        let authentication = UserAuthentication(username: signIn.username, key: nil, password: signIn.password)
                        let configuration = SSHClientConfiguration(userAuthDelegate: authentication, serverAuthDelegate: HostAuthentication(trusted: trusted))
                        try channel.pipeline.syncOperations.addHandlers([
                            NIOSSHHandler(role: .client(configuration), allocator: channel.allocator, inboundChildChannelInitializer: nil),
                            UnlockHandler(authentication: authentication, ended: ended),
                        ])
                    }
                }
                .withConnectedSocket(socket)
                .get()
            try await withTaskCancellationHandler { try await ended.futureResult.get() } onCancel: { channel.close(promise: nil) }
        } catch {
            ended.fail(error)
            throw error
        }
    }
}

nonisolated private final class UnlockHandler: ChannelInboundHandler {
    typealias InboundIn = Any
    private let authentication: UserAuthentication
    private let ended: EventLoopPromise<Void>

    init(authentication: UserAuthentication, ended: EventLoopPromise<Void>) {
        self.authentication = authentication
        self.ended = ended
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        guard event is UserAuthSuccessEvent else { return }
        ended.succeed()
        context.close(promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        ended.fail(error)
        context.close(promise: nil)
    }

    // NIOSSHHandler does not pass on that the channel went inactive.
    func handlerRemoved(context: ChannelHandlerContext) {
        if authentication.hasOffered { ended.succeed() } else { ended.fail(SSHFailure.closed) }
    }
}
#endif
