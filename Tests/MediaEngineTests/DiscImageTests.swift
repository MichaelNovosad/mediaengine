#if os(macOS)
import Foundation
import Testing
@testable import MediaEngine

/// Disc images (`.iso`, the app's Jira EGA-146): their files listed and read in place, from images made here by the system's `hdiutil` in
/// ISO 9660, UDF 1.02 and 1.50, and both together (the way DVDs carry them). UDF 2.50's metadata partition (Blu-ray) cannot be made here.
@Suite("Disc images")
struct DiscImageTests {
    /// A folder like a disc's, with files of known bytes (one over a sector, one of several sectors, one empty).
    private func disc(in folder: URL) throws -> [String: Data] {
        var files: [String: Data] = [:]
        func put(_ path: String, _ data: Data) throws {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
            files[path] = data
        }
        try put("VIDEO_TS/VIDEO_TS.IFO", Data((0..<3000).map { UInt8($0 % 251) }))
        try put("VIDEO_TS/VTS_01_0.IFO", Data((0..<2048).map { UInt8($0 % 13) }))
        try put("VIDEO_TS/VTS_01_1.VOB", Data((0..<300_000).map { UInt8(($0 * 7) % 256) }))
        try put("VIDEO_TS/VTS_01_2.VOB", Data((0..<70_001).map { UInt8(($0 * 3) % 253) }))
        try put("AUDIO_TS/EMPTY.TXT", Data())
        return files
    }

    private func image(_ arguments: [String], from folder: URL, to output: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["makehybrid", "-quiet", "-o", output.path] + arguments + [folder.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "hdiutil \(arguments)")
    }

    @Test("every file is found by its path and reads byte for byte, in ISO 9660, UDF 1.02, UDF 1.50 and both",
          .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/hdiutil")))
    func reads() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("discimage-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("DISC", isDirectory: true)
        let files = try disc(in: folder)
        for (name, arguments) in [("iso", ["-iso"]), ("udf102", ["-udf", "-udf-version", "1.02"]), ("udf150", ["-udf", "-udf-version", "1.50"]),
                                  ("bridge", ["-iso", "-udf", "-udf-version", "1.02"])] {
            let output = root.appendingPathComponent("\(name).iso")
            try image(arguments, from: folder, to: output)
            let disc = try DiscImage(source: try FileByteSource(url: output))
            for (path, data) in files where !data.isEmpty {
                let file = try #require(disc.file(path.lowercased()), "\(name): \(path) in \(disc.files.map(\.path))")
                #expect(file.size == Int64(data.count), "\(name): \(path)")
                #expect(try disc.data(of: file) == data, "\(name): \(path)")
            }
            #expect(disc.files(in: "VIDEO_TS").count == 4, "\(name)")
            // Reads that start inside the file and cross its sectors.
            let vob = try #require(disc.file("VIDEO_TS/VTS_01_1.VOB"))
            let source = disc.byteSource(for: vob)
            var buffer = [UInt8](repeating: 0, count: 5000)
            let read = try buffer.withUnsafeMutableBytes { try source.read(at: 4000, into: $0) }
            #expect(read > 0 && Array(buffer.prefix(read)) == Array(files["VIDEO_TS/VTS_01_1.VOB"]!.dropFirst(4000).prefix(read)), "\(name)")
            #expect(try buffer.withUnsafeMutableBytes { try source.read(at: 300_000, into: $0) } == 0, "\(name): the end")
        }
    }

    @Test("a file that is no image is refused")
    func notAnImage() throws {
        #expect(throws: DiscImage.ReadError.notADiscImage) { try DiscImage(source: DataByteSource(Data(repeating: 7, count: 1_000_000))) }
    }
}
#endif
