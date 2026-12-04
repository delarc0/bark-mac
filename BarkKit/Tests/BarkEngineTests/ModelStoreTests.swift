@testable import BarkEngine
import CryptoKit
import Foundation
import Synchronization
import Testing

@Suite(.serialized)
struct ModelStoreTests {
    let root = FileManager.default.temporaryDirectory.appending(path: "bark-store-\(UUID().uuidString)")

    /// Source files served over file:// and a manifest for them.
    func source(_ contents: [String: String]) throws -> ModelManifest {
        let served = root.appending(path: "served")
        try FileManager.default.createDirectory(at: served, withIntermediateDirectories: true)
        var files: [ModelManifest.File] = []
        for (name, text) in contents.sorted(by: { $0.key < $1.key }) {
            let url = served.appending(path: name)
            try Data(text.utf8).write(to: url)
            files.append(.init(name: name, url: url, sha256: try ModelStore.sha256(of: url), size: Int64(text.utf8.count)))
        }
        return ModelManifest(id: "test-model", files: files)
    }

    @Test func downloadsVerifiesAndInstalls() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let manifest = try source(["config.json": "{}", "weights.safetensors": String(repeating: "w", count: 100_000), "tokenizer.json": "[]"])
        let store = ModelStore(root: root.appending(path: "Models"))
        #expect(!store.isInstalled("test-model"))
        let last = Mutex<(Int64, Int64)>((0, 0))
        try await store.download(manifest) { done, total in last.withLock { $0 = (done, total) } }
        #expect(store.isInstalled("test-model"))
        #expect(last.withLock { $0 } == (100_004, 100_004))
        let installed = try FileManager.default.contentsOfDirectory(atPath: store.folder("test-model").path)
        #expect(Set(installed) == Set(ModelStore.files))
        #expect(try String(contentsOf: store.folder("test-model").appending(path: "config.json"), encoding: .utf8) == "{}")
    }

    @Test func wrongChecksumIsRejectedAndLeavesNothing() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let good = try source(["config.json": "{}"])
        let file = good.files[0]
        let bad = ModelManifest(id: good.id, files: [.init(name: file.name, url: file.url, sha256: String(repeating: "0", count: 64), size: file.size)])
        let store = ModelStore(root: root.appending(path: "Models"))
        await #expect(throws: EngineError.self) { try await store.download(bad) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.folder(good.id).path).isEmpty)
    }

    @Test func missingSourceThrows() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let manifest = ModelManifest(id: "gone", files: [.init(name: "config.json", url: root.appending(path: "nope.json"), sha256: "", size: 2)])
        await #expect(throws: (any Error).self) { try await ModelStore(root: root).download(manifest) }
    }

    @Test func fileOfTheRightSizeIsNotFetchedAgain() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let manifest = try source(["config.json": "{}"])
        let store = ModelStore(root: root.appending(path: "Models"))
        try await store.download(manifest)
        try FileManager.default.removeItem(at: manifest.files[0].url)
        try await store.download(manifest) // the source is gone, so this only passes if nothing is fetched
        #expect(FileManager.default.fileExists(atPath: store.folder("test-model").appending(path: "config.json").path))
    }

    /// The real thing, 1.6 GB from GitHub, so it only runs when asked: BARK_DOWNLOAD_TEST=1 swift test.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BARK_DOWNLOAD_TEST"] == "1"))
    func aPublishedModelDownloadsAndVerifies() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ModelStore(root: root)
        try await store.download(try #require(ModelManifest.all.first { $0.id == ModelID.general8 }))
        #expect(store.isInstalled(ModelID.general8))
    }

    @Test(arguments: [true, false])
    func droppedDownloadContinuesWhereItStopped(serverSendsTheRest: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let body = Data((0 ..< 200_000).map { UInt8($0 % 251) })
        let host = "\(UUID().uuidString.lowercased()).models.test"
        Flaky.serve(body, host: host, sendsTheRest: serverSendsTheRest)
        Downloader.configuration.protocolClasses = [Flaky.self]
        let url = try #require(URL(string: "https://\(host)/weights.safetensors"))
        let manifest = ModelManifest(id: "test-model", files: [.init(name: "weights.safetensors", url: url, sha256: sha256(body), size: Int64(body.count))])
        let store = ModelStore(root: root.appending(path: "Models"))
        await #expect(throws: URLError.self) { try await store.download(manifest) }
        let partial = store.folder("test-model").appending(path: "weights.safetensors.partial")
        #expect(try Data(contentsOf: partial) == body.prefix(Flaky.dropAt))
        try await store.download(manifest)
        #expect(try Data(contentsOf: store.folder("test-model").appending(path: "weights.safetensors")) == body)
        #expect(!FileManager.default.fileExists(atPath: partial.path))
        #expect(Flaky.ranges(host) == [nil, "bytes=\(Flaky.dropAt)-"])
    }

    func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Only the 8-bit pair is published, as GitHub releases of the Bark repo.
    @Test func manifestsCoverEveryModelAndOnlyThe8BitPairIsPublished() {
        #expect(Set(ModelManifest.all.map(\.id)) == [ModelID.swedish, ModelID.swedish8, ModelID.general, ModelID.general8])
        for manifest in ModelManifest.all {
            let base = manifest.id.hasSuffix("-8bit")
                ? "https://github.com/delarc0/bark-mac/releases/download/model-\(manifest.id)/" : "https://models.invalid/bark/\(manifest.id)/"
            #expect(manifest.files.map(\.name).sorted() == ModelStore.files.sorted())
            #expect(manifest.files.allSatisfy { $0.url.absoluteString == base + $0.name && $0.sha256.count == 64 }, "\(manifest.id)")
        }
    }

    /// Sizes only: hashing the installed gigabytes on every test run is too slow.
    @Test(.enabled(if: ModelManifest.all.contains { Fixtures.store.isInstalled($0.id) }))
    func installedModelsMatchTheirManifests() throws {
        for manifest in ModelManifest.all where Fixtures.store.isInstalled(manifest.id) {
            for file in manifest.files {
                let path = Fixtures.store.folder(manifest.id).appending(path: file.name).resolvingSymlinksInPath().path
                #expect(try FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64 == file.size)
            }
        }
    }
}

/// Serves a file on its host and drops the first request after `dropAt` bytes; later requests get
/// the bytes from their Range header on (206), or the whole file (200) from a server without ranges.
final class Flaky: URLProtocol, @unchecked Sendable {
    static let dropAt = 70_000
    private struct Served {
        let body: Data
        let sendsTheRest: Bool
        var ranges: [String?] = []
    }

    private static let served = Mutex<[String: Served]>([:])

    static func serve(_ body: Data, host: String, sendsTheRest: Bool) {
        served.withLock { $0[host] = Served(body: body, sendsTheRest: sendsTheRest) }
    }

    static func ranges(_ host: String) -> [String?] { served.withLock { $0[host]?.ranges ?? [] } }

    override class func canInit(with request: URLRequest) -> Bool {
        served.withLock { $0[request.url?.host() ?? ""] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let range = request.value(forHTTPHeaderField: "Range")
        let (body, sendsTheRest, first) = Self.served.withLock { served in
            served[url.host()!]!.ranges.append(range)
            let entry = served[url.host()!]!
            return (entry.body, entry.sendsTheRest, entry.ranges.count == 1)
        }
        let from = sendsTheRest ? range.flatMap { Int($0.dropFirst(6).dropLast()) } ?? 0 : 0
        let response = HTTPURLResponse(url: url, statusCode: from > 0 ? 206 : 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if first {
            client?.urlProtocol(self, didLoad: body.prefix(Self.dropAt))
            // A real drop comes after the bytes have reached the delegate.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { self.client?.urlProtocol(self, didFailWithError: URLError(.timedOut)) }
        } else {
            client?.urlProtocol(self, didLoad: body.dropFirst(from))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}
