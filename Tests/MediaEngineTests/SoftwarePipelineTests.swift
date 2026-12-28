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
    /// `budget`: what the device would say; the tests do not depend on the heat or the power mode of the machine they run on.
    private func pipeline(_ name: String, budget: WorkBudget = .full) async throws -> (SoftwareVideoPipeline, Int, MediaInfo) {
        let info = try await Fixture.probe(name)
        let reader = try PacketReader(source: FileByteSource(url: Fixture.url(name)), cancellation: CancellationFlag())
        let index = try #require(info.videoTracks.first?.id)
        let pipeline = try await MainActor.run {
            try SoftwareVideoPipeline(reader: reader, stream: index, frameRate: info.videoTracks.first?.video?.frameRate, gauge: WorkBudgetGauge { budget })
        }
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

    @Test("the picture on the screen: the one at the place while paused, the running one while playing, none after the end of the pipeline",
          .enabled(if: isExtendedBuild))
    func pictureOnTheScreen() async throws {
        let (pipeline, _, info) = try await pipeline("fixture-avi-xvid")                    // key pictures at 0, 1 and 2 s
        let frame = 1 / (info.videoTracks.first?.video?.frameRate ?? 25)
        #expect(pipeline.displayedFrame() == nil, "nothing yet")
        for place in [1.6, 0.4] {
            pipeline.synchronizer.setRate(0, time: CMTime(seconds: place, preferredTimescale: 90_000))
            await pipeline.start(at: place)
            #expect(await waitUntil(15) { pipeline.displayedFrame() != nil })
            #expect(await waitUntil(5) { pipeline.currentStatistics.queued > 3 }, "more are waiting behind it")
            let shown = try #require(pipeline.displayedFrame())
            #expect(abs(shown.time - place) < frame, "asked for \(place), shown \(shown.time)")
        }
        pipeline.synchronizer.setRate(1, time: CMTime(seconds: 0.4, preferredTimescale: 90_000))
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(150))
            let before = pipeline.synchronizer.currentTime().seconds
            let shown = try #require(pipeline.displayedFrame())
            let after = pipeline.synchronizer.currentTime().seconds
            #expect(shown.time <= after, "never one that is still to come: \(shown.time) at \(after)")
            if testPatience == 1 { #expect(shown.time > before - 3 * frame, "\(shown.time) at \(before)") }
        }
        await pipeline.close()
        #expect(pipeline.displayedFrame() == nil)
    }

    @Test("a jump shows the picture asked for, also between two key pictures of an MPEG stream (the app's EGA-265)",
          .enabled(if: isExtendedBuild), arguments: ["fixture-mpeg2", "fixture-interlaced-tff", "fixture-avi-xvid"])
    func jumpsToThePicture(name: String) async throws {
        let (pipeline, _, info) = try await pipeline(name)
        let frame = 1 / (info.videoTracks.first?.video?.frameRate ?? 25)
        let length = try #require(info.duration)
        // Forwards, then backwards: what was read on the way there is known to the reader on the way back.
        let places = Array(stride(from: 0.1, to: length - 0.2, by: 0.23))
        for place in places + places.reversed() {
            pipeline.synchronizer.setRate(0, time: CMTime(seconds: place, preferredTimescale: 90_000))
            await pipeline.start(at: place)
            #expect(await waitUntil(15) { pipeline.displayedFrame() != nil })
            let shown = try #require(pipeline.displayedFrame())
            #expect(abs(shown.time - place) < frame, "asked for \(place), shown \(shown.time)")
        }
        await pipeline.close()
    }

    @Test("jumps quicker than one takes, and a stop among them: one after the other, and the pictures come from the last place (the app's EGA-261)",
          .enabled(if: isExtendedBuild), arguments: ["fixture-mpeg2", "fixture-avi-xvid"])
    func quickJumps(name: String) async throws {
        let (pipeline, _, _) = try await pipeline(name)
        // Where one jump alone gets to.
        var alone: [Double: Double] = [:]
        for place in [1.6, 0.4] {
            pipeline.synchronizer.setRate(0, time: CMTime(seconds: place, preferredTimescale: 90_000))
            await pipeline.start(at: place)
            #expect(await waitUntil(15) { pipeline.displayedFrame() != nil })
            alone[place] = try #require(pipeline.displayedFrame()).time
        }
        for round in 0..<12 {
            let last = round.isMultiple(of: 2) ? 1.6 : 0.4
            pipeline.synchronizer.setRate(0, time: CMTime(seconds: last, preferredTimescale: 90_000))
            await withTaskGroup { group in
                // Each asked for before the one before it is done; the pause between them moves from round to round.
                for place in [2.2, 0.1, 1.1, nil, last] {
                    group.addTask { if let place { await pipeline.start(at: place) } else { await pipeline.stop() } }
                    try? await Task.sleep(for: .microseconds(300 * round + 100))
                }
            }
            #expect(await waitUntil(15) { pipeline.displayedFrame() != nil })
            let shown = try #require(pipeline.displayedFrame())
            #expect(shown.time == alone[last], "round \(round): asked for \(last), shown \(shown.time)")
        }
        await pipeline.close()
        #expect(pipeline.displayedFrame() == nil)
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

    @Test("a hot or power-saving device: Enhanced Quality rests first, deinterlacing only when it is very hot; every picture still comes",
          .enabled(if: isExtendedBuild), arguments: [WorkBudget.full, .eased, .least])
    func extrasRest(budget: WorkBudget) async throws {
        let (pipeline, _, _) = try await pipeline("fixture-interlaced-tff", budget: budget)
        let ended = Mutex(false)
        let shown = Mutex<[Bool]>([])
        pipeline.onFrame { frame in shown.withLock { $0.append(frame.wasDeinterlaced) } }
        pipeline.onEnd { ended.withLock { $0 = true } }
        pipeline.setEnhancing(true)
        // Without a running clock no picture is late, so nothing but the budget decides.
        await pipeline.start(at: 0)
        pipeline.synchronizer.setRate(1, time: .zero)
        #expect(await waitUntil(20) { ended.withLock { $0 } }, "\(pipeline.currentStatistics)")
        let stats = pipeline.currentStatistics, deinterlaced = shown.withLock { $0 }
        #expect(!deinterlaced.isEmpty && stats.queued == deinterlaced.count)
        if budget > .full { #expect(stats.enhanced == 0, "\(stats)") }
        if budget == .least { #expect(!deinterlaced.contains(true)) } else { #expect(deinterlaced.contains(true)) }
        await pipeline.close()
    }
}

@Suite("Extra work on a hot or power-saving device")
struct WorkBudgetTests {
    @Test("heat and Low Power Mode decide", arguments: [
        (ProcessInfo.ThermalState.nominal, false, WorkBudget.full), (.fair, false, .full), (.nominal, true, .eased), (.fair, true, .eased),
        (.serious, false, .eased), (.serious, true, .eased), (.critical, false, .least), (.critical, true, .least),
    ])
    func rules(heat: ProcessInfo.ThermalState, savesPower: Bool, budget: WorkBudget) {
        #expect(WorkBudget(heat: heat, savesPower: savesPower) == budget)
    }

    @Test("the device is looked at once in a while, and a change is told once")
    func gauge() {
        let device = Mutex(WorkBudget.full), looks = Mutex(0)
        let gauge = WorkBudgetGauge(every: .seconds(2)) { looks.withLock { $0 += 1 }; return device.withLock { $0 } }
        let start = ContinuousClock.now
        #expect(gauge.now(start) == (.full, false))
        device.withLock { $0 = .eased }
        #expect(gauge.now(start + .seconds(1)) == (.full, false) && looks.withLock { $0 } == 1)
        #expect(gauge.now(start + .seconds(3)) == (.eased, true))
        #expect(gauge.now(start + .seconds(6)) == (.eased, false) && looks.withLock { $0 } == 3)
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
