import ArgumentParser
import Darwin
import Foundation
import NIOCore
import NIOPosix
import Virtualization

/// A private host socket for attaching one NBD export to a running VM. The
/// peer can request the attachment but cannot supply a path or server URL.
@MainActor
final class LiveNBDSocket {
    let path: String
    let exportURL: URL
    private var listener: Channel?
    private var attachment: Task<String, Never>?

    nonisolated init(path: String) throws {
        let parent = (path as NSString).deletingLastPathComponent
        let disk = (parent as NSString).appendingPathComponent("disk.sock")
        guard path.hasPrefix("/"), !path.hasSuffix("/"),
            path.utf8.count <= 103, disk.utf8.count <= 103,
            (path as NSString).lastPathComponent.caseInsensitiveCompare("disk.sock") != .orderedSame,
            !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
            path.range(of: #"[^A-Za-z0-9_./-]"#, options: .regularExpression) == nil,
            let url = URL(string: "nbd+unix:///disk?socket=" + disk)
        else {
            throw ValidationError("Invalid control socket path for --warpdrive-socket.")
        }
        try VZNetworkBlockDeviceStorageDeviceAttachment.validate(url)
        self.path = path
        self.exportURL = url
    }

    func start(
        excluding shares: [SharedDirectory] = [],
        attach: @escaping @MainActor () async throws -> Void
    ) async throws {
        // bind(2) creates a socket before chmod(2) can restrict it.
        let directory = (path as NSString).deletingLastPathComponent
        var info = stat()
        guard lstat(directory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
            info.st_uid == geteuid(), info.st_mode & 0o077 == 0
        else {
            throw ValidationError("--warpdrive-socket requires a private directory owned by this user.")
        }

        let parent = URL(fileURLWithPath: directory).resolvingSymlinksInPath()
        for share in shares {
            let base = URL(fileURLWithPath: share.hostPath).resolvingSymlinksInPath()
            var relationship = FileManager.URLRelationship.other
            try FileManager.default.getRelationship(&relationship, ofDirectoryAt: base, toItemAt: parent)
            guard relationship == .other else {
                throw ValidationError("--warpdrive-socket must be outside the guest's shared directories.")
            }
        }

        let channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(ChannelOptions.backlog, value: 4)
            .childChannelInitializer { [weak self] channel in
                channel.pipeline.addHandler(AttachRequest { [weak self] in
                    guard let self else { return "error unavailable\n" }
                    return await self.attachOnce(attach)
                })
            }
            .bind(unixDomainSocketPath: path).get()
        guard chmod(path, 0o600) == 0 else {
            channel.close(promise: nil)
            throw ValidationError("Cannot restrict access to --warpdrive-socket.")
        }
        listener = channel
    }

    // A lost reply or concurrent requests must never add a second device.
    // Keep failures too. The guest may already have seen the device.
    private func attachOnce(_ attach: @escaping @MainActor () async throws -> Void) async -> String {
        guard listener != nil else { return "error unavailable\n" }
        let task = attachment ?? Task {
            do {
                try await attach()
                return "ok\n"
            } catch {
                Logger.error("USB disk attachment failed", metadata: ["error": "\(error)"])
                return "error attach failed\n"
            }
        }
        attachment = task
        let result = await task.value
        return listener != nil ? result : "error unavailable\n"
    }

    func stop() {
        // NIO unlinks the bound socket on close.
        listener?.close(promise: nil)
        listener = nil
    }
}

/// One line per connection. Bound both the request size and the time a
/// partially written request can hold a connection open.
private final class AttachRequest: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let respond: @MainActor @Sendable () async -> String
    private var received: [UInt8] = []
    private var deadline: Scheduled<Void>?

    init(respond: @escaping @MainActor @Sendable () async -> String) {
        self.respond = respond
    }

    func channelActive(context: ChannelHandlerContext) {
        let channel = context.channel
        deadline = channel.eventLoop.scheduleTask(in: .seconds(5)) { channel.close(promise: nil) }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard let deadline else { return }
        let expected = "attach\n".utf8
        let bytes = unwrapInboundIn(data).readableBytesView
        received.append(contentsOf: bytes.prefix(expected.count + 1))
        let valid = expected.starts(with: received)
        if valid && received.count < expected.count { return }
        deadline.cancel()
        self.deadline = nil
        let channel = context.channel
        Task { @MainActor [respond] in
            let reply = valid ? await respond() : "error invalid request\n"
            channel.writeAndFlush(ByteBuffer(string: reply)).whenComplete { _ in
                channel.close(promise: nil)
            }
        }
    }
}
