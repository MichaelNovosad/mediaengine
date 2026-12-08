import Foundation
import Synchronization
import Testing
@testable import MediaEngine

/// A film in memory behind a server that can drop out or stall, and come back (also used by the software player's tests).
final class TroubledServer: ByteSource, @unchecked Sendable {
    enum Trouble { case none, down, stalling }
    static let stall: TimeInterval = 1.5
    private let data: Data
    private let trouble = Mutex(Trouble.none)
    private let failed = Mutex(0)
    init(_ data: Data) { self.data = data }
    func set(_ new: Trouble) { trouble.withLock { $0 = new } }
    /// Reads refused so far.
    var failedReads: Int { failed.withLock { $0 } }
    var length: Int64? { Int64(data.count) }
    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        switch trouble.withLock({ $0 }) {
        case .none: break
        case .down:
            failed.withLock { $0 += 1 }
            throw MediaError.network(detail: "connection lost")
        case .stalling: Thread.sleep(forTimeInterval: Self.stall)
        }
        return try DataByteSource(data).read(at: offset, into: buffer)
    }
}

/// The remuxer in front of a server that fails or stalls in the middle of a piece: it answers with a named error or the piece,
/// never hangs, and a failure leaves nothing behind that stops the same piece from being built once the server is back.
@Suite("Troubled server")
struct TroubledServerTests {
    private func open(_ server: TroubledServer) async throws -> RemuxSession {
        let info = try await MediaSource(byteSource: server).probe()
        return try RemuxSession(source: server, info: info, cancellation: CancellationFlag())
    }

    @Test("a piece asked for while the server is down fails with a named error; asked again once it is back, it comes")
    func downThenBack() async throws {
        let server = TroubledServer(try Fixture.data("fixture-opus-vorbis"))
        let session = try await open(server)
        defer { session.close() }
        let last = session.plan.segments.count - 1
        server.set(.down)
        #expect(throws: MediaError.self) { _ = try session.resource(path: "video-\(last).m4s") }
        server.set(.none)
        let piece = try #require(try session.resource(path: "video-\(last).m4s"), "the same piece once the server is back")
        #expect(!piece.data.isEmpty)
    }

    @Test("a stalled server that cannot cut a read short: closing the session ends the waiting request after the reads under way, and close returns")
    func stalled() async throws {
        let server = TroubledServer(try Fixture.data("fixture-opus-vorbis"))
        let session = try await open(server)
        let last = session.plan.segments.count - 1
        server.set(.stalling)
        let began = ContinuousClock.now
        let request = Task.detached { try session.resource(path: "video-\(last).m4s") }
        try await Task.sleep(for: .milliseconds(300))
        await Task.detached { session.close() }.value
        let closed = ContinuousClock.now - began
        let result = await request.result
        let ended = ContinuousClock.now - began
        // The reads already under way (the request's and the read-ahead's) run out first: a few stalls, never a hang. A real network
        // source cuts them short (`cancelPendingReads`); this one cannot.
        let limit = Duration.seconds((0.3 + 8 * TroubledServer.stall + 1) * testPatience)
        #expect(throws: MediaError.self) { _ = try result.get() }
        #expect(closed < limit, "close took \(closed)")
        #expect(ended < limit, "the request ended after \(ended)")
    }
}
