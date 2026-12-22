import Citadel
import DeckShellCore
import Foundation
import NIO
import NIOSSH

/// Answers the server's authentication challenge with whatever the host is configured for.
/// Tries the private key first, then the password, and gives up when neither is offered.
struct HostAuthenticationDelegate: NIOSSHClientUserAuthenticationDelegate {
    let username: String
    let password: String?
    let privateKey: NIOSSHPrivateKey?

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        let offer: NIOSSHUserAuthenticationOffer.Offer
        if availableMethods.contains(.publicKey), let privateKey {
            offer = .privateKey(.init(privateKey: privateKey))
        } else if availableMethods.contains(.password), let password {
            offer = .password(.init(password: password))
        } else {
            nextChallengePromise.succeed(nil)
            return
        }
        nextChallengePromise.succeed(
            NIOSSHUserAuthenticationOffer(username: username, serviceName: "ssh-connection", offer: offer)
        )
    }
}

/// An authenticated SSH connection. One connection can carry several shells and SFTP sessions.
public final class SSHConnection: @unchecked Sendable {
    public let client: SSHClient
    public let host: String
    public let port: Int
    private var onCloseHandlers: [@Sendable () -> Void] = []
    private let lock = NSLock()

    private init(client: SSHClient, host: String, port: Int) {
        self.client = client
        self.host = host
        self.port = port
    }

    public var isConnected: Bool { client.isConnected }

    /// Registers a callback fired when the transport goes away.
    public func onDisconnect(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        let isFirst = onCloseHandlers.isEmpty
        onCloseHandlers.append(handler)
        lock.unlock()
        guard isFirst else { return }
        // Citadel keeps a single handler, so the first registration fans out to all of them.
        client.onDisconnect { [weak self] in
            guard let self else { return }
            self.lock.lock(); let handlers = self.onCloseHandlers; self.lock.unlock()
            handlers.forEach { $0() }
        }
    }

    /// Opens a connection and authenticates.
    /// - Parameters:
    ///   - host: saved host configuration (address, port, user, auth type, key path).
    ///   - password: looked up from the Keychain by the caller.
    ///   - passphrase: passphrase of the private key, if it has one.
    ///   - hostKeyDelegate: decides whether the server's host key is acceptable.
    public static func connect(
        host: HostConfig,
        password: String?,
        passphrase: String?,
        hostKeyDelegate: NIOSSHClientServerAuthenticationDelegate
    ) async throws -> SSHConnection {
        var key: NIOSSHPrivateKey?
        if host.authType == .privateKey {
            key = try PrivateKeyLoader.load(path: host.privateKeyPath, passphrase: passphrase ?? "")
        }

        var algorithms = SSHAlgorithms()
        // Two additions on top of the NIOSSH defaults so older servers negotiate too:
        // diffie-hellman-group14-sha256 for key exchange and aes128-ctr for the cipher.
        algorithms.keyExchangeAlgorithms = .add([DiffieHellmanGroup14Sha256.self])
        algorithms.transportProtectionSchemes = .add([AES128CTR.self])

        let auth = HostAuthenticationDelegate(username: host.username, password: password, privateKey: key)
        let client: SSHClient
        do {
            client = try await SSHClient.connect(
                host: host.address,
                port: host.port,
                authenticationMethod: .custom(auth),
                hostKeyValidator: .custom(hostKeyDelegate),
                reconnect: .never,
                algorithms: algorithms,
                connectTimeout: .seconds(15)
            )
        } catch {
            throw SSHError.from(error)
        }
        return SSHConnection(client: client, host: host.address, port: host.port)
    }

    /// Starts an interactive shell with a pseudo-terminal of the given size.
    public func openShell(cols: Int, rows: Int, pixelWidth: Int, pixelHeight: Int,
                          onOutput: @escaping @Sendable (Data) -> Void,
                          onEnd: @escaping @Sendable (Error?) -> Void) async throws -> SSHShell {
        do {
            return try await SSHShell.open(on: self, cols: cols, rows: rows, pixelWidth: pixelWidth, pixelHeight: pixelHeight,
                                           onOutput: onOutput, onEnd: onEnd)
        } catch {
            throw SSHError.from(error)
        }
    }

    /// Opens the `sftp` subsystem.
    public func openSFTP() async throws -> SFTPClient {
        do {
            return try await client.openSFTP()
        } catch {
            throw SSHError.from(error)
        }
    }

    public func close() async {
        try? await client.close()
    }
}

/// A single interactive shell channel. Output is pushed through `onOutput`; input goes in via `write`.
public final class SSHShell: @unchecked Sendable {
    private let channel: Channel
    private let relay: ShellDataRelay
    private init(channel: Channel, relay: ShellDataRelay) {
        self.channel = channel
        self.relay = relay
    }

    fileprivate static func open(on connection: SSHConnection, cols: Int, rows: Int, pixelWidth: Int, pixelHeight: Int,
                                 onOutput: @escaping @Sendable (Data) -> Void,
                                 onEnd: @escaping @Sendable (Error?) -> Void) async throws -> SSHShell {
        let eventLoop = connection.client.eventLoop
        let relay = ShellDataRelay(onOutput: onOutput, onEnd: onEnd)

        let channel: Channel = try await eventLoop.flatSubmit { [client = connection.client] in
            let created = eventLoop.makePromise(of: Channel.self)
            client.transportChannel.pipeline.handler(type: NIOSSHHandler.self).whenSuccess { sshHandler in
                sshHandler.createChannel(created) { childChannel, _ in
                    childChannel.pipeline.addHandler(relay)
                }
            }
            eventLoop.scheduleTask(in: .seconds(15)) {
                created.fail(DeckShellError("The server did not answer the shell request"))
            }
            return created.futureResult
        }.get()

        let shell = SSHShell(channel: channel, relay: relay)

        let pty = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true,
            term: "xterm-256color",
            terminalCharacterWidth: cols,
            terminalRowHeight: rows,
            terminalPixelWidth: pixelWidth,
            terminalPixelHeight: pixelHeight,
            terminalModes: Self.terminalModes
        )
        let shellRequest = SSHChannelRequestEvent.ShellRequest(wantReply: true)

        do {
            try await channel.triggerUserOutboundEvent(pty)
            try await channel.triggerUserOutboundEvent(shellRequest)
        } catch {
            try? await channel.close()
            throw error
        }
        return shell
    }

    /// Terminal modes matching what OpenSSH's client sends by default.
    private static let terminalModes = SSHTerminalModes([
        .ICRNL: 1, .ISIG: 1, .ICANON: 1, .IEXTEN: 1,
        .ECHO: 1, .ECHOE: 1, .ECHOK: 1, .ECHOCTL: 1, .ECHOKE: 1,
    ])

    /// Sends typed bytes to the remote program.
    public func write(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        var buffer = ByteBufferAllocator().buffer(capacity: data.count)
        buffer.writeBytes(data)
        try await channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buffer)))
    }

    /// Tells the remote side the terminal got resized (the SSH level `SIGWINCH`).
    public func resize(cols: Int, rows: Int, pixelWidth: Int, pixelHeight: Int) async {
        guard cols > 0, rows > 0 else { return }
        let request = SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: cols,
            terminalRowHeight: rows,
            terminalPixelWidth: pixelWidth,
            terminalPixelHeight: pixelHeight
        )
        try? await channel.triggerUserOutboundEvent(request)
    }

    public func close() async {
        try? await channel.close()
    }
}

/// Pushes bytes read from the SSH channel to the terminal, and reports when the channel ends.
final class ShellDataRelay: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData

    private let onOutput: @Sendable (Data) -> Void
    private let onEnd: @Sendable (Error?) -> Void
    private var finished = false
    private let lock = NSLock()

    init(onOutput: @escaping @Sendable (Data) -> Void, onEnd: @escaping @Sendable (Error?) -> Void) {
        self.onOutput = onOutput
        self.onEnd = onEnd
    }

    func handlerAdded(context: ChannelHandlerContext) {
        context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { _ in }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let packet = unwrapInboundIn(data)
        guard case .byteBuffer(var buffer) = packet.data, buffer.readableBytes > 0 else { return }
        let bytes = buffer.readData(length: buffer.readableBytes) ?? Data()
        if !bytes.isEmpty { onOutput(bytes) }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish(nil)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        finish(error)
        context.close(promise: nil)
    }

    /// Reports the end of the session exactly once, whichever signal arrives first.
    private func finish(_ error: Error?) {
        lock.lock()
        let first = !finished
        finished = true
        lock.unlock()
        guard first else { return }
        onEnd(error.map { SSHError.from($0) })
    }
}

/// DeckShell level errors, already phrased for display.
public struct SSHError: LocalizedError {
    public let message: String

    public init(_ message: String) { self.message = message }

    public var errorDescription: String? { message }

    /// Translates low level failures into something a person can act on.
    public static func from(_ error: Error) -> SSHError {
        if let error = error as? SSHError { return error }
        if error is PrivateKeyLoader.LoaderError { return SSHError(error.localizedDescription) }

        let text = String(describing: error).lowercased()

        if error is InvalidHostKey { return SSHError("The server's host key differs from the recorded one, so the connection was refused") }
        if text.contains("authenticat") || text.contains("unable to") {
            return SSHError("Authentication failed. Check the user name, password or private key.")
        }
        if text.contains("connection refused") { return SSHError("Connection refused. Check the address and port, and that the SSH service is running.") }
        if text.contains("connection reset") { return SSHError("The connection was reset by the server") }
        if text.contains("timed out") || text.contains("timeout") { return SSHError("Connection timed out. Check the network or firewall.") }
        if text.contains("errno: 61") { return SSHError("Connection refused: nothing is listening on that port") }
        if text.contains("nodename nor servname") || text.contains("could not resolve") {
            return SSHError("Could not resolve the server name. Check the address.")
        }
        if text.contains("no supported") || text.contains("unsupported") {
            return SSHError("No encryption algorithm could be agreed with the server (it may be very old or unusually configured)")
        }
        if text.contains("sftp") { return SSHError("Could not open the SFTP subsystem. Check that the server has SFTP enabled.") }
        return SSHError("SSH connection failed: \(String(describing: error))")
    }
}
