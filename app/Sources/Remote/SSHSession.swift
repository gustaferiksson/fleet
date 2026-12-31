#if os(iOS)
import CryptoKit
import NIOCore
import NIOPosix
import NIOSSH

nonisolated enum SSHFailure: Error {
    case signInRejected, unknownHost, closed
}

nonisolated struct SSHSession: Sendable {
    let output: AsyncThrowingStream<[UInt8], any Error>
    private let channel: any Channel

    static func open(address: String, hostKeys: [String], signIn: SignIn) async throws -> SSHSession {
        let trusted = Set(hostKeys.compactMap { try? NIOSSHPublicKey(openSSHPublicKey: $0) })
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let opened = loop.makePromise(of: (any Channel).self)
        let (output, continuation) = AsyncThrowingStream.makeStream(of: [UInt8].self, throwing: (any Error).self)

        do {
            let connection = try await ClientBootstrap(group: loop)
                .connectTimeout(.seconds(10))
                .channelOption(.tcpOption(.tcp_nodelay), value: 1)
                .channelInitializer { channel in
                    opened.futureResult.whenFailure { _ in channel.close(promise: nil) }
                    return channel.eventLoop.makeCompletedFuture {
                        let configuration = SSHClientConfiguration(
                            userAuthDelegate: UserAuthentication(username: signIn.username, key: signIn.key, password: signIn.password),
                            serverAuthDelegate: HostAuthentication(trusted: trusted)
                        )
                        try channel.pipeline.syncOperations.addHandlers([
                            NIOSSHHandler(role: .client(configuration), allocator: channel.allocator, inboundChildChannelInitializer: nil),
                            ConnectionHandler(opened: opened),
                        ])
                    }
                }
                .connect(host: address, port: 22)
                .get()

            try await loop.submit {
                try connection.pipeline.syncOperations.handler(type: NIOSSHHandler.self).createChannel(opened, channelType: .session) { channel, _ in
                    channel.eventLoop.makeCompletedFuture {
                        try channel.syncOptions?.setOption(.autoRead, value: false)
                        try channel.pipeline.syncOperations.addHandler(ShellHandler(output: continuation))
                    }
                }
            }.get()
        } catch {
            opened.fail(error)
        }

        let deadline = loop.scheduleTask(in: .seconds(15)) { opened.fail(ChannelError.connectTimeout(.seconds(15))) }
        defer { deadline.cancel() }
        return try await withTaskCancellationHandler {
            try await SSHSession(output: output, channel: opened.futureResult.get())
        } onCancel: {
            opened.fail(CancellationError())
        }
    }

    // Nil from a host whose Fleet has only one shell for each user.
    func terminals() async throws -> [Int]? {
        try await run("/usr/local/bin/fleet shell --list")?.split(separator: "\n").compactMap { Int($0) }
    }

    func closeTerminal(_ number: Int) async throws -> Bool {
        try await run("/usr/local/bin/fleet shell --close \(number)") != nil
    }

    private func run(_ command: String) async throws -> String? {
        guard let connection = channel.parent else { throw SSHFailure.closed }

        let opened = connection.eventLoop.makePromise(of: (any Channel).self)
        let (output, continuation) = AsyncThrowingStream.makeStream(of: [UInt8].self, throwing: (any Error).self)
        try await connection.eventLoop.submit {
            try connection.pipeline.syncOperations.handler(type: NIOSSHHandler.self).createChannel(opened, channelType: .session) { channel, _ in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(ShellHandler(output: continuation)) }
            }
        }.get()
        let done = "fleet-done"
        try await opened.futureResult.get().triggerUserOutboundEvent(SSHChannelRequestEvent.ExecRequest(command: "\(command) 2>/dev/null && echo \(done)", wantReply: false))

        let bytes = try await output.reduce(into: [UInt8]()) { $0 += $1 }
        let text = String(decoding: bytes, as: UTF8.self)
        return text.contains(done) ? text : nil
    }

    func startShell(_ number: Int, columns: Int, rows: Int) async throws {
        try await channel.triggerUserOutboundEvent(SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: false, term: "xterm-256color",
            terminalCharacterWidth: columns, terminalRowHeight: rows, terminalPixelWidth: 0, terminalPixelHeight: 0,
            terminalModes: SSHTerminalModes([:])
        ))
        // A Mac starts the shell without a character set of its own.
        try await channel.triggerUserOutboundEvent(SSHChannelRequestEvent.EnvironmentRequest(wantReply: false, name: "LC_CTYPE", value: "C.UTF-8"))
        // A host whose Fleet has no `shell` yet, or no Fleet there, gives a plain shell.
        let command = #"/usr/local/bin/fleet shell \#(number == 1 ? "" : "\(number)") 2>/dev/null || exec "$SHELL" -l"#
        try await channel.triggerUserOutboundEvent(SSHChannelRequestEvent.ExecRequest(command: command, wantReply: false))
        readMore()
    }

    func readMore() {
        channel.read()
    }

    func send(_ bytes: [UInt8]) {
        channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(bytes: bytes))), promise: nil)
    }

    func resize(columns: Int, rows: Int) {
        let size = SSHChannelRequestEvent.WindowChangeRequest(terminalCharacterWidth: columns, terminalRowHeight: rows, terminalPixelWidth: 0, terminalPixelHeight: 0)
        channel.triggerUserOutboundEvent(size, promise: nil)
    }

    func close() {
        channel.parent?.close(promise: nil)
    }
}

extension NIOSSHPrivateKey {
    init?(_ key: any SigningKey) {
        switch key {
        case let key as SecureEnclave.P256.Signing.PrivateKey: self.init(secureEnclaveP256Key: key)
        case let key as P256.Signing.PrivateKey: self.init(p256Key: key)
        default: return nil
        }
    }
}

nonisolated final class UserAuthentication: NIOSSHClientUserAuthenticationDelegate {
    private let username: String
    private var offers: [(method: NIOSSHAvailableUserAuthenticationMethods, offer: NIOSSHUserAuthenticationOffer.Offer)]
    private(set) var hasOffered = false

    init(username: String, key: NIOSSHPrivateKey?, password: String?) {
        self.username = username
        offers = [
            key.map { (.publicKey, .privateKey(.init(privateKey: $0))) },
            password.map { (.password, .password(.init(password: $0))) },
        ].compactMap(\.self)
    }

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods, nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        guard let index = offers.firstIndex(where: { availableMethods.contains($0.method) }) else {
            nextChallengePromise.fail(SSHFailure.signInRejected)
            return
        }
        hasOffered = true
        nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(username: username, serviceName: "", offer: offers.remove(at: index).offer))
    }
}

nonisolated struct HostAuthentication: NIOSSHClientServerAuthenticationDelegate {
    let trusted: Set<NIOSSHPublicKey>

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        guard trusted.contains(hostKey) else {
            validationCompletePromise.fail(SSHFailure.unknownHost)
            return
        }
        validationCompletePromise.succeed()
    }
}

nonisolated private final class ConnectionHandler: ChannelInboundHandler {
    typealias InboundIn = Any
    private let opened: EventLoopPromise<any Channel>

    init(opened: EventLoopPromise<any Channel>) {
        self.opened = opened
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        opened.fail(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        opened.fail(SSHFailure.closed)
        context.fireChannelInactive()
    }
}

nonisolated private final class ShellHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData
    private let output: AsyncThrowingStream<[UInt8], any Error>.Continuation
    private var hasExited = false

    init(output: AsyncThrowingStream<[UInt8], any Error>.Continuation) {
        self.output = output
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .byteBuffer(let buffer) = unwrapInboundIn(data).data else { return }
        output.yield(Array(buffer.readableBytesView))
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is SSHChannelRequestEvent.ExitStatus || event is SSHChannelRequestEvent.ExitSignal { hasExited = true }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        output.finish(throwing: hasExited ? nil : SSHFailure.closed)
        context.fireChannelInactive()
    }
}
#endif
