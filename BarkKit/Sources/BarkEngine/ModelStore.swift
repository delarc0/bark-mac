import CryptoKit
import Foundation
import Synchronization

/// One downloadable model: the files of a model folder, each with its checksum.
public struct ModelManifest: Sendable, Codable, Equatable {
    public struct File: Sendable, Codable, Equatable {
        public let name: String
        public let url: URL
        public let sha256: String
        public let size: Int64

        public init(name: String, url: URL, sha256: String, size: Int64) {
            self.name = name
            self.url = url
            self.sha256 = sha256
            self.size = size
        }
    }

    public let id: String
    public let files: [File]

    public init(id: String, files: [File]) {
        self.id = id
        self.files = files
    }
}

/// Model ids. The folders dev-models.sh links, and what the manifests download. The 8-bit pair is
/// the default: same WER as fp16 on every P1a set at half the memory.
public enum ModelID {
    public static let swedish = "kb-whisper-large"
    public static let swedish8 = "kb-whisper-large-8bit"
    public static let general = "whisper-large-v3"
    public static let general8 = "whisper-large-v3-8bit"
}

extension ModelManifest {
    // The fp16 pair is not published: its URLs stay on this placeholder and its download fails.
    public static let unpublishedBaseURL = URL(string: "https://models.invalid/bark")!
    /// The 8-bit defaults are the files of the Bark repo's releases model-<id> (scripts/publish-models.sh).
    public static let publishedBaseURL = URL(string: "https://github.com/delarc0/bark-mac/releases/download")!

    /// Checksums of the local conversions dev-models.sh installs; publishing uploads exactly these.
    public static let all: [ModelManifest] = [
        manifest(ModelID.swedish, [
            ("config.json", 269, "34982ce6ae286095000f82ae9583b3431639e8b092bf60c961f203745e6500e3"),
            ("weights.safetensors", 3_083_280_590, "9e43496e226b98e418a6b0063407ed07fdcf78189793858a682566754340f862"),
            ("tokenizer.json", 3_931_383, "d06d0c877b5143ccdcb761407d5650b18a6afc33f9261fcb7e0dd44acbc1c262"),
        ]),
        manifest(ModelID.swedish8, published: true, [
            ("config.json", 342, "5b01488ca81d15986a4298672891f71d7fe7b850fba001380c0050bb55b0e01f"),
            ("weights.safetensors", 1_644_895_663, "5010c3ad9ba735567004081d1f852d1bd5b6884f21c3cc702c096a16d58f2b2f"),
            ("tokenizer.json", 3_931_383, "d06d0c877b5143ccdcb761407d5650b18a6afc33f9261fcb7e0dd44acbc1c262"),
        ]),
        manifest(ModelID.general, [
            ("config.json", 269, "34982ce6ae286095000f82ae9583b3431639e8b092bf60c961f203745e6500e3"),
            ("weights.safetensors", 3_083_275_757, "005ebcab7856d650f7a38b2c800eed8db62ab9c5c03e5155be5ff859a01e0bec"),
            ("tokenizer.json", 2_480_617, "6d8cbd7cd0d8d5815e478dac67b85a26bbe77c1f5e0c6d76d1ce2abc0e5f21ca"),
        ]),
        manifest(ModelID.general8, published: true, [
            ("config.json", 342, "5b01488ca81d15986a4298672891f71d7fe7b850fba001380c0050bb55b0e01f"),
            ("weights.safetensors", 1_644_890_702, "18a98e89d86e32a7f89e710c9f50ef6ea4069c659c402d3daa353034e2e302c6"),
            ("tokenizer.json", 2_480_617, "6d8cbd7cd0d8d5815e478dac67b85a26bbe77c1f5e0c6d76d1ce2abc0e5f21ca"),
        ]),
    ]

    static func manifest(_ id: String, published: Bool = false, _ files: [(name: String, size: Int64, sha256: String)]) -> ModelManifest {
        let base = published ? publishedBaseURL.appending(path: "model-\(id)") : unpublishedBaseURL.appending(path: id)
        return ModelManifest(id: id, files: files.map {
            File(name: $0.name, url: base.appending(path: $0.name), sha256: $0.sha256, size: $0.size)
        })
    }
}

/// Models on disk: ~/Library/Application Support/Bark/Models/<id>/ holding config.json,
/// weights.safetensors and tokenizer.json.
public struct ModelStore: Sendable {
    public static let files = ["config.json", "weights.safetensors", "tokenizer.json"]
    public let root: URL

    public static var defaultRoot: URL {
        URL.applicationSupportDirectory.appending(path: "Bark/Models")
    }

    public init(root: URL = ModelStore.defaultRoot) {
        self.root = root
    }

    public func folder(_ id: String) -> URL {
        root.appending(path: id, directoryHint: .isDirectory)
    }

    /// Every model file is present. Checksums are verified at download, not on every launch.
    public func isInstalled(_ id: String) -> Bool {
        Self.files.allSatisfy { FileManager.default.fileExists(atPath: folder(id).appending(path: $0).path) }
    }

    /// Downloads every file of the manifest that is missing or the wrong size: each to
    /// <file>.partial, checked against its sha256 and size, then moved into place. A .partial left
    /// by a failed attempt is continued, not restarted. `progress` gets bytes done and total
    /// across the manifest.
    public func download(_ manifest: ModelManifest, progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }) async throws {
        let folder = folder(manifest.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let total = manifest.files.reduce(0) { $0 + $1.size }
        var done: Int64 = 0
        for file in manifest.files {
            let destination = folder.appending(path: file.name)
            if let size = try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(size) == file.size {
                done += file.size
                progress(done, total)
                continue
            }
            let partial = folder.appending(path: file.name + ".partial")
            let before = done
            if (try? FileManager.default.attributesOfItem(atPath: partial.path)[.size] as? Int64) ?? 0 < file.size {
                try await Downloader.fetch(file.url, to: partial) { bytes in progress(before + bytes, total) }
            }
            let size = Int64(try partial.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1)
            let digest = try Self.sha256(of: partial)
            guard size == file.size, digest == file.sha256.lowercased() else {
                try? FileManager.default.removeItem(at: partial)
                throw EngineError(description: "\(manifest.id)/\(file.name): got \(size) bytes, sha256 \(digest); expected \(file.size), \(file.sha256)")
            }
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: partial)
            done += file.size
            progress(done, total)
        }
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// One URLSession transfer appended to a given file as it arrives, so a dropped connection keeps
/// what came: a file that already holds bytes asks for the rest, and is rewritten from the start
/// when the server sends the whole file instead. Reports the bytes in the file.
final class Downloader: NSObject, URLSessionDataDelegate, Sendable {
    /// Tests add a stub URLProtocol here.
    nonisolated(unsafe) static let configuration = URLSessionConfiguration.ephemeral
    private let file: FileHandle
    private let progress: @Sendable (Int64) -> Void
    private let state: Mutex<(continuation: CheckedContinuation<Void, Error>?, size: Int64, error: Error?)>

    private init(file: FileHandle, size: Int64, progress: @escaping @Sendable (Int64) -> Void) {
        self.file = file
        self.progress = progress
        state = Mutex((nil, size, nil))
    }

    static func fetch(_ url: URL, to destination: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        if !FileManager.default.fileExists(atPath: destination.path) {
            FileManager.default.createFile(atPath: destination.path, contents: nil)
        }
        let file = try FileHandle(forWritingTo: destination)
        defer { try? file.close() }
        let size = Int64(try file.seekToEnd())
        var request = URLRequest(url: url)
        if size > 0 { request.setValue("bytes=\(size)-", forHTTPHeaderField: "Range") }
        let delegate = Downloader(file: file, size: size, progress: progress)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withCheckedThrowingContinuation { continuation in
            delegate.state.withLock { $0.continuation = continuation }
            session.dataTask(with: request).resume()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode
        if let status, !(200 ..< 300).contains(status) {
            state.withLock { $0.error = EngineError(description: "HTTP \(status) for \(dataTask.originalRequest?.url?.absoluteString ?? "?")") }
            return completionHandler(.cancel)
        }
        if status != 206 {
            do {
                try file.truncate(atOffset: 0)
                state.withLock { $0.size = 0 }
            } catch {
                state.withLock { $0.error = error }
                return completionHandler(.cancel)
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            try file.write(contentsOf: data)
            progress(state.withLock { $0.size += Int64(data.count); return $0.size })
        } catch {
            state.withLock { $0.error = error }
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (continuation, failure) = state.withLock { state in
            defer { state.continuation = nil }
            return (state.continuation, state.error ?? error)
        }
        if let failure {
            continuation?.resume(throwing: failure)
        } else {
            continuation?.resume()
        }
    }
}
