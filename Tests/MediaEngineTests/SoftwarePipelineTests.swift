import AVFoundation
import FFmpegLGPL
import Foundation
import Synchronization
import Testing
@testable import MediaEngine

private let isExtendedBuild = MediaEngine.availableProfiles.contains(.extended)

/// The software video path on its own: decode, queue, clock (extended build only: the decoders are in it).
@Suite("Software video pipeline", .serialized)
struct SoftwarePipelineTests {
    private func pipeline(_ name: String) async throws -> (SoftwareVideoPipeline, Int, MediaInfo) {
        let info = try await Fixture.probe(name)
        let reader = try PacketReader(source: FileByteSource(url: Fixture.url(name)), cancellation: CancellationFlag())
        let index = try #require(info.videoTracks.first?.id)
        let pipeline = try await MainActor.run { try SoftwareVideoPipeline(reader: reader, stream: index, frameRate: info.videoTracks.first?.video?.frameRate) }
        return (pipeline, index, info)
    }

    @Test("every software-decoded format reaches the display layer in order, at the right times, and the end is reported",
          .enabled(if: isExtendedBuild), arguments: ["fixture-avi-xvid", "fixture-flv", "fixture-wmv", "fixture-mpeg2", "fixture-realmedia", "fixture-ogm"])
    func playsToTheEnd(name: String) async throws {
        let (pipeline, _, _) = try await pipeline(name)
        let times = Mutex<[Double]>([])
        let ended = Mutex(false)
        pipeline.onFrame { frame in times.withLock { $0.append(frame.time) } }
        pipeline.onEnd { ended.withLock { $0 = true } }
        pipeline.synchronizer.setRate(1, time: .zero)
        await pipeline.start(at: 0)
        #expect(await waitUntil(15) { ended.withLock { $0 } }, "\(name) never reached its end; \(pipeline.currentStatistics)")
        let seen = times.withLock { $0 }
        #expect(zip(seen, seen.dropFirst()).allSatisfy { $1 > $0 }, "presentation times rise")
        #expect(abs((seen.first ?? 9) - 0) < 0.1, "from \(seen.first ?? -1)")
        // Late pictures are dropped, so how many arrive and when the last one does measures speed: full-speed runs only.
        if testPatience == 1 {
            #expect((70...76).contains(seen.count), "\(name): \(seen.count) pictures")
            #expect(abs((seen.last ?? 0) - 2.96) < 0.15, "to \(seen.last ?? -1)")
            #expect(pipeline.currentStatistics.dropped < 5, "\(pipeline.currentStatistics)")
        }
        #expect(pipeline.currentStatistics.decoded >= 74, "\(pipeline.currentStatistics)")
        await pipeline.close()
    }

    @Test("Enhanced Quality: every picture the scaler takes is shown larger, and the film still plays to its end",
          .enabled(if: isExtendedBuild && PictureEnhancer.scale(width: 320, height: 240) != nil))
    func enhanced() async throws {
        let (pipeline, _, _) = try await pipeline("fixture-interlaced-tff")                // 320 × 240 MPEG-2, 8-bit 4:2:0
        let ended = Mutex(false)
        pipeline.onEnd { ended.withLock { $0 = true } }
        pipeline.setEnhancing(true)
        pipeline.synchronizer.setRate(1, time: .zero)
        await pipeline.start(at: 0)
        #expect(await waitUntil(20) { ended.withLock { $0 } }, "\(pipeline.currentStatistics)")
        let stats = pipeline.currentStatistics
        #expect(stats.queued > 0 && stats.enhanced == stats.queued, "\(stats)")
        await pipeline.close()
    }
}

/// Apple's scaler on its own (the app's Jira EGA-108).
@Suite("Software video pipeline and a troubled server", .serialized)
struct SoftwarePipelineServerTests {
    private func pipeline(_ server: TroubledServer, _ name: String, retries: Int) async throws -> SoftwareVideoPipeline {
        let info = try await Fixture.probe(name)
        let reader = try PacketReader(source: server, cancellation: CancellationFlag())
        let index = try #require(info.videoTracks.first?.id)
        return try await MainActor.run {
            try SoftwareVideoPipeline(reader: reader, stream: index, frameRate: info.videoTracks.first?.video?.frameRate, readRetries: retries,
                                      retryWait: .milliseconds(100))
        }
    }

    @Test("a server that drops out for a moment: the pictures go on from where they were, without showing one twice, to the end",
          .enabled(if: isExtendedBuild))
    func dropsOut() async throws {
        let server = TroubledServer(try Fixture.data("fixture-mpeg2"))
        let pipeline = try await pipeline(server, "fixture-mpeg2", retries: 50)
        let times = Mutex<[Double]>([])
        let ended = Mutex(false), failed = Mutex(false)
        pipeline.onFrame { frame in
            if times.withLock({ $0.append(frame.time); return $0.count }) == 20 { server.set(.down) }
        }
        pipeline.onEnd { ended.withLock { $0 = true } }
        pipeline.onFailure { _ in failed.withLock { $0 = true } }
        pipeline.synchronizer.setRate(1, time: .zero)
        await pipeline.start(at: 0)
        #expect(await waitUntil(10) { server.failedReads >= 2 }, "the outage met a read: \(times.withLock { $0.count }) pictures")
        server.set(.none)
        #expect(await waitUntil(15) { ended.withLock { $0 } }, "never reached its end; \(pipeline.currentStatistics)")
        let seen = times.withLock { $0 }
        #expect(zip(seen, seen.dropFirst()).allSatisfy { $1 > $0 }, "presentation times rise: \(seen)")
        #expect((seen.last ?? 0) > 2.5, "pictures after the outage, to \(seen.last ?? -1)")
        #expect(!failed.withLock { $0 })
        await pipeline.close()
    }

    @Test("a server that stays away: after its tries the pipeline reports a failure, not an end", .enabled(if: isExtendedBuild))
    func staysAway() async throws {
        let server = TroubledServer(try Fixture.data("fixture-mpeg2"))
        let pipeline = try await pipeline(server, "fixture-mpeg2", retries: 3)
        let count = Mutex(0)
        let ended = Mutex(false), failure = Mutex<MediaError?>(nil)
        pipeline.onFrame { _ in if count.withLock({ $0 += 1; return $0 }) == 10 { server.set(.down) } }
        pipeline.onEnd { ended.withLock { $0 = true } }
        pipeline.onFailure { error in failure.withLock { $0 = error } }
        pipeline.synchronizer.setRate(1, time: .zero)
        await pipeline.start(at: 0)
        #expect(await waitUntil(10) { failure.withLock { $0 } != nil })
        #expect(failure.withLock { $0 }.map { "\($0)" }?.contains("network") == true, "the server's error: \(String(describing: failure.withLock { $0 }))")
        #expect(!ended.withLock { $0 }, "a failure is not the end of the film")
        await pipeline.close()
    }
}

@Suite("Picture enhancer")
struct PictureEnhancerTests {
    private func picture(_ format: OSType, width: Int = 320, height: Int = 240) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:], kCVPixelBufferMetalCompatibilityKey as String: true]
        CVPixelBufferCreate(nil, width, height, format, attributes as CFDictionary, &buffer)
        let made = try #require(buffer)
        CVBufferSetAttachment(made, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4, .shouldPropagate)
        return made
    }

    @Test("a 4:2:0 picture comes back larger by the scaler's factor, with its attachments; another format is left alone",
          .enabled(if: PictureEnhancer.scale(width: 320, height: 240) != nil))
    func scales() async throws {
        let factor = try #require(PictureEnhancer.scale(width: 320, height: 240))
        #expect(factor > 1 && factor <= 2)
        let enhancer = PictureEnhancer()
        defer { enhancer.end() }
        let output = try #require(await enhancer.enhance(try picture(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange), time: 0))
        #expect(CVPixelBufferGetWidth(output) == Int(320 * factor) && CVPixelBufferGetHeight(output) == Int(240 * factor))
        let matrix = CVBufferCopyAttachment(output, kCVImageBufferYCbCrMatrixKey, nil) as? String
        #expect(matrix == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String, "attachments go with the picture")
        #expect(await enhancer.enhance(try picture(kCVPixelFormatType_32BGRA), time: 0.04) == nil)
        #expect(PictureEnhancer.scale(width: 3840, height: 2160) == nil, "a 4K picture has no factor")
        #expect(PictureEnhancer.scale(width: 640, height: 360) == nil, "360 is no multiple of 16: the scaler would fail every picture")
        #expect(await enhancer.enhance(try picture(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, width: 640, height: 360), time: 0.08) == nil)
    }
}
