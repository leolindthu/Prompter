import CryptoKit
import Foundation

/// The speech model (169 MB). It is not in the app file, so the app installs in seconds.
/// The first start gets it once and keeps it, also through updates. Parts that arrived stay when
/// the internet breaks off, and every file is checked before use.
/// Simulator builds carry the model inside, so tests need no download.
enum SpeechModel {
    struct File { let name: String; let size: Int; let sha256: String }

    static let files = [
        File(name: "tokens.txt", size: 58_806, sha256: "b818a60878b9aae978cbb8ad594acbd403d76d1af2e31ef4197c84e2dbdba27c"),
        File(name: "joiner.int8.onnx", size: 2_581_422, sha256: "aedb7fa697b2ab43f20499826fff7c997eea7d67db77be97769aeeeb726e63b3"),
        File(name: "decoder.onnx", size: 11_309_084, sha256: "a1cbc9eac2d5e3fb6617a218c67ad6daaa7f4e0fd225f08b2c22ab0413c8c257"),
        File(name: "encoder.int8.onnx", size: 155_278_641, sha256: "68633dced8b8891be5b9309496cd939bbeba9188f1c1774957196f11a491aa25"),
    ]
    /// A copy of the makers' release (k2-fsa/sherpa-onnx, tag asr-models) on ModelScope: quick in China and open elsewhere.
    static let source = URL(string: "https://modelscope.cn/models/bujidc/sherpa-onnx-x-asr-160ms-streaming-zipformer-transducer-zh-en-punct-int8-2026-06-05/resolve/master")!
    static let home = URL.applicationSupportDirectory.appendingPathComponent("speech-160ms")

    /// The folder with the complete model, or nil before the first download is done.
    static var folder: URL? {
        [Bundle.main.resourceURL?.appendingPathComponent("speech"), home].compactMap { $0 }.first { dir in
            files.allSatisfy { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0.name).path) }
        }
    }

    private static let partSize = 4 << 20

    /// `progress` goes from 0 to 1. Throws when the internet is away; call it again to go on.
    static func fetch(_ files: [File] = files, into home: URL = home, progress: @escaping (Double) -> Void) async throws {
        let fm = FileManager.default
        let parts = home.appendingPathComponent("parts")
        try fm.createDirectory(at: parts, withIntermediateDirectories: true)
        var noBackup = URLResourceValues()
        noBackup.isExcludedFromBackup = true
        var folder = home
        try folder.setResourceValues(noBackup)

        let total = files.reduce(0) { $0 + $1.size }
        var done = 0
        for file in files {
            let place = home.appendingPathComponent(file.name)
            if fm.fileExists(atPath: place.path) { done += file.size; continue }
            let starts = Array(stride(from: 0, to: file.size, by: partSize))
            try await withThrowingTaskGroup(of: Int.self) { group in
                var waiting = starts.makeIterator()
                for _ in 0..<6 { if let s = waiting.next() { group.addTask { try await part(file, s, parts) } } }
                while let n = try await group.next() {
                    done += n
                    progress(Double(done) / Double(total))
                    if let s = waiting.next() { group.addTask { try await part(file, s, parts) } }
                }
            }
            let whole = parts.appendingPathComponent(file.name)
            fm.createFile(atPath: whole.path, contents: nil)
            let out = try FileHandle(forWritingTo: whole)
            var hash = SHA256()
            for s in starts {
                let data = try Data(contentsOf: partURL(file, s, parts))
                hash.update(data: data)
                try out.write(contentsOf: data)
            }
            try out.close()
            for s in starts { try fm.removeItem(at: partURL(file, s, parts)) }
            guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == file.sha256 else { throw CocoaError(.fileReadCorruptFile) }
            try fm.moveItem(at: whole, to: place)
        }
        try fm.removeItem(at: parts)
    }

    private static func partURL(_ file: File, _ start: Int, _ parts: URL) -> URL { parts.appendingPathComponent("\(file.name).\(start)") }

    private static func part(_ file: File, _ start: Int, _ parts: URL) async throws -> Int {
        let place = partURL(file, start, parts), size = min(partSize, file.size - start)
        if (try? place.resourceValues(forKeys: [.fileSizeKey]))?.fileSize == size { return size }
        var ask = URLRequest(url: source.appendingPathComponent(file.name), timeoutInterval: 30)
        ask.setValue("bytes=\(start)-\(start + size - 1)", forHTTPHeaderField: "Range")
        let (data, _) = try await URLSession.shared.data(for: ask)
        guard data.count == size else { throw URLError(.badServerResponse) }
        try data.write(to: place, options: .atomic)
        return size
    }
}
