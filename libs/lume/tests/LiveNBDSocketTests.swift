import ArgumentParser
import Foundation
import NIOCore
import NIOPosix
import Testing

@testable import lume

@MainActor
struct LiveNBDSocketTests {
    private func temporaryDirectory() throws -> String {
        let root = "/private/tmp/lume-\(UUID().uuidString)"
        try FileManager.default.createDirectory(
            atPath: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return root
    }

    @Test func optInOnly() throws {
        guard #available(macOS 15, *) else { return }
        let normal = try #require(try Lume.parseAsRoot(["run", "vm"]) as? Run)
        #expect(normal.warpdriveSocket == nil)
        let path = "/private/tmp/run/control.sock"
        let command = try #require(
            try Lume.parseAsRoot(["run", "--warpdrive-socket", path, "vm"]) as? Run)
        #expect(command.warpdriveSocket == path)
        let config = try NBDDisks(root: nil, extra: [], timeout: 120, liveSocket: path)
        #expect(config.extra.isEmpty)
        #expect(config.root == nil)
        #expect(config.liveSocket?.exportURL.absoluteString == "nbd+unix:///disk?socket=/private/tmp/run/disk.sock")
        #expect(throws: ValidationError.self) {
            try NBDDisks(root: nil, extra: ["nbd://localhost/disk"], timeout: 120, liveSocket: path)
        }
    }

    @Test(arguments: ["", "relative", "/tmp/../wd.sock", "/tmp/disk.sock", "/tmp/disk.SOCK", "/tmp/a&b/wd.sock",
                      "/tmp/" + String(repeating: "x", count: 94) + "/wd"])
    func rejectsUnsafeSocketPaths(path: String) {
        #expect(throws: ValidationError.self) { try LiveNBDSocket(path: path) }
    }

    @Test func privateEndpoint() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let socket = try LiveNBDSocket(path: dir + "/control")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir)
        await #expect(throws: ValidationError.self) { try await socket.start {} }

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
        let share = SharedDirectory(hostPath: dir, tag: "share", readOnly: false)
        await #expect(throws: ValidationError.self) { try await socket.start(excluding: [share]) {} }

        let existing = URL(fileURLWithPath: socket.path)
        try Data("existing".utf8).write(to: existing)
        await #expect(throws: IOError.self) { try await socket.start {} }
        #expect(try Data(contentsOf: existing) == Data("existing".utf8))
    }

    @Test(arguments: [false, true])
    func attachOnce(fail: Bool) async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let socket = try LiveNBDSocket(path: dir + "/control")
        var count = 0
        try await socket.start {
            count += 1
            try await Task.sleep(for: .milliseconds(30))
            if fail { throw ValidationError("attach failed") }
        }
        defer { socket.stop() }
        let attrs = try FileManager.default.attributesOfItem(atPath: socket.path)
        #expect(attrs[.posixPermissions] as? Int == 0o600)
        let invalid = try await request(socket.path, ["attach /another/path\n"])
        #expect(invalid == "error invalid request\n")
        #expect(count == 0)

        async let first = request(socket.path, ["att", "ach\n"])
        async let second = request(socket.path, ["attach\n"])
        let responses = try await [first, second]
        let expected = fail ? "error attach failed\n" : "ok\n"
        #expect(responses == [expected, expected])
        let retry = try await request(socket.path, ["attach\n"])
        #expect(retry == expected)
        #expect(count == 1)
    }
}

private func request(_ path: String, _ parts: [String]) async throws -> String {
    let client: NIOAsyncChannel<ByteBuffer, ByteBuffer> = try await ClientBootstrap(
        group: MultiThreadedEventLoopGroup.singleton
    ).connect(unixDomainSocketPath: path) { channel in
        channel.eventLoop.makeCompletedFuture {
            try NIOAsyncChannel(wrappingChannelSynchronously: channel)
        }
    }
    return try await client.executeThenClose { inbound, outbound in
        for part in parts { try await outbound.write(ByteBuffer(string: part)) }
        var reply = ""
        for try await part in inbound { reply += String(buffer: part) }
        return reply
    }
}
