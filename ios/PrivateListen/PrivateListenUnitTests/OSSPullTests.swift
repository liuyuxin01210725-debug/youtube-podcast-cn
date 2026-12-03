import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PrivateListen

private final class InMemoryOSSSecretStore: OSSSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]
    var failWrites = false
    var writeResultOverride: OSSSecretWriteResult?

    private func key(_ service: String, _ account: String) -> String {
        "\(service)::\(account)"
    }

    func read(service: String, account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key(service, account)]
    }

    func write(_ value: String, service: String, account: String) -> OSSSecretWriteResult {
        lock.lock()
        defer { lock.unlock() }
        if let override = writeResultOverride {
            if override == .success {
                storage[key(service, account)] = value
            }
            return override
        }
        if failWrites { return .failure }
        storage[key(service, account)] = value
        return .success
    }

    func delete(service: String, account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: key(service, account))
        return true
    }
}

private final class StubOSSURLProtocol: URLProtocol, @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let url: URL
        let method: String
        let tokenHeader: String?
    }

    struct StubResponse: Sendable {
        let statusCode: Int
        let headers: [String: String]
        let body: Data
        let error: Error?

        init(statusCode: Int = 200, headers: [String: String] = [:], body: Data = Data(), error: Error? = nil) {
            self.statusCode = statusCode
            self.headers = headers
            self.body = body
            self.error = error
        }
    }

    private struct ScopeEntry: Sendable {
        let host: String
        let pathPrefix: String
        let handler: @Sendable (URLRequest) -> StubResponse
        var scopeKey: String { "\(host)|\(pathPrefix)" }
    }

    private final class Registry: @unchecked Sendable {
        let lock = NSLock()
        var entries: [String: ScopeEntry] = [:]
        var requestsByScope: [String: [RecordedRequest]] = [:]
    }

    private static let registry = Registry()

    static func register(
        scopeHost: String,
        pathPrefix: String = "",
        handler: @escaping @Sendable (URLRequest) -> StubResponse
    ) {
        let entry = ScopeEntry(host: scopeHost, pathPrefix: pathPrefix, handler: handler)
        registry.lock.lock()
        registry.entries[entry.scopeKey] = entry
        registry.requestsByScope[entry.scopeKey] = []
        registry.lock.unlock()
    }

    static func unregister(scopeHost: String, pathPrefix: String = "") {
        let key = "\(scopeHost)|\(pathPrefix)"
        registry.lock.lock()
        registry.entries.removeValue(forKey: key)
        registry.requestsByScope.removeValue(forKey: key)
        registry.lock.unlock()
    }

    static func requests(for scopeHost: String, pathPrefix: String = "") -> [RecordedRequest] {
        let key = "\(scopeHost)|\(pathPrefix)"
        registry.lock.lock()
        defer { registry.lock.unlock() }
        return registry.requestsByScope[key] ?? []
    }

    private static func matchingEntry(for url: URL) -> ScopeEntry? {
        guard let host = url.host?.lowercased() else { return nil }
        let path = url.path
        return registry.entries.values
            .filter { $0.host.lowercased() == host && ($0.pathPrefix.isEmpty || path.hasPrefix($0.pathPrefix)) }
            .max { $0.pathPrefix.count < $1.pathPrefix.count }
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubOSSURLProtocol.self]
        config.urlCache = nil
        config.httpCookieStorage = nil
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let url = request.url else { return false }
        registry.lock.lock()
        let matched = matchingEntry(for: url) != nil
        registry.lock.unlock()
        return matched
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let recorded = RecordedRequest(
            url: url,
            method: request.httpMethod ?? "GET",
            tokenHeader: request.value(forHTTPHeaderField: "X-Shengjian-Token")
        )

        Self.registry.lock.lock()
        let entry = Self.matchingEntry(for: url)
        if let entry {
            Self.registry.requestsByScope[entry.scopeKey, default: []].append(recorded)
        }
        Self.registry.lock.unlock()

        guard let entry else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }

        let stub = entry.handler(request)
        if let error = stub.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }

        let response = HTTPURLResponse(
            url: url,
            statusCode: stub.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: stub.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !stub.body.isEmpty {
            client?.urlProtocol(self, didLoad: stub.body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
final class OSSPullTests: XCTestCase {
    private struct TestFixture {
        let rootTemp: URL
        let suiteName: String
        let defaults: UserDefaults
        let secretStore: InMemoryOSSSecretStore
        let bridgeHost: String
        let ossHost: String
        let ossPathPrefix: String

        var baseURLString: String { "https://\(bridgeHost)" }
        var libraryRoot: URL { rootTemp.appendingPathComponent("中文播客私人库", isDirectory: true) }

        func signedURL(workId: String, name: String, query: String = "?Signature=abc") -> String {
            "https://\(ossHost)\(ossPathPrefix)/\(workId)/\(name)\(query)"
        }

        func cleanup() {
            StubOSSURLProtocol.unregister(scopeHost: bridgeHost)
            StubOSSURLProtocol.unregister(scopeHost: ossHost, pathPrefix: ossPathPrefix)
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: rootTemp)
        }
    }

    private func makeFixture() throws -> TestFixture {
        let id = UUID().uuidString
        let rootTemp = FileManager.default.temporaryDirectory.appendingPathComponent("oss-test-\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootTemp, withIntermediateDirectories: true)
        let suiteName = "PrivateListen.oss-test.\(id)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return TestFixture(
            rootTemp: rootTemp,
            suiteName: suiteName,
            defaults: defaults,
            secretStore: InMemoryOSSSecretStore(),
            bridgeHost: "bridge-\(id).test",
            ossHost: "oss-cn-shanghai.aliyuncs.com",
            ossPathPrefix: "/fixture-\(id)"
        )
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func writeLocalEpisode(
        id: String,
        title: String,
        in libraryRoot: URL,
        extraRowFields: [String: Any] = [:]
    ) throws -> Data {
        let fm = FileManager.default
        try fm.createDirectory(at: libraryRoot, withIntermediateDirectories: true)

        let audio = Data("local-audio-\(id)".utf8)
        let emptyJSON = Data("{}".utf8)
        let files: [String: Data] = [
            "output.mp3": audio,
            "document.json": emptyJSON,
            "source-identity.json": emptyJSON,
            "render-identity.json": emptyJSON,
            "episode.json": emptyJSON,
        ]
        var hashes: [String: String] = [:]
        for (name, data) in files {
            hashes[name] = sha256Hex(data)
        }
        let entries = hashes.sorted { $0.key < $1.key }.map { "  \"\($0.key)\": \"\($0.value)\"" }
        let manifest = "{\n" + entries.joined(separator: ",\n") + "\n}\n"
        let revision = sha256Hex(Data(manifest.utf8))

        let objDir = libraryRoot.appendingPathComponent("objects/\(revision)", isDirectory: true)
        try fm.createDirectory(at: objDir, withIntermediateDirectories: true)
        for (name, data) in files {
            try data.write(to: objDir.appendingPathComponent(name), options: .atomic)
        }

        var row: [String: Any] = [
            "id": id,
            "title": title,
            "created_at": "2026-11-28T10:00:00Z",
            "duration_sec": 120.0,
            "file": "output.mp3",
            "media_revision": [
                "sha256": revision,
                "path": "objects/\(revision)",
                "previous_path": "",
                "resume_policy": "reset_unmapped",
                "files": hashes,
            ],
        ]
        for (k, v) in extraRowFields {
            row[k] = v
        }
        let catalog: [String: Any] = [
            "schema": PushStaging.schema,
            "generation": 1,
            "episodes": [row],
            "transactions": [:],
        ]
        let catalogData = try LibrarySnapshot.json(catalog)
        try catalogData.write(to: libraryRoot.appendingPathComponent("library.json"), options: .atomic)
        return catalogData
    }

    // 1. 未配置严格无操作
    func testUnconfiguredIsStrictNoOp() async throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }

        let beforeCatalog = try writeLocalEpisode(id: "ep-local", title: "Local Title", in: fx.libraryRoot)

        StubOSSURLProtocol.register(scopeHost: fx.bridgeHost) { _ in
            XCTFail("Unconfigured OSSConfig must never hit network")
            return StubOSSURLProtocol.StubResponse(statusCode: 500)
        }

        let client = OSSLibraryClient(session: StubOSSURLProtocol.makeSession())

        let cases: [(String?, String?)] = [
            (nil, nil),
            (fx.baseURLString, nil),
            (nil, "secret-token"),
            ("file:///tmp/bad-scheme", "secret-token"),
            ("https://user:pass@\(fx.bridgeHost)", "secret-token"),
        ]

        for (rawURL, rawToken) in cases {
            fx.defaults.removeObject(forKey: OSSConfig.baseURLDefaultsKey)
            fx.defaults.removeObject(forKey: OSSConfig.legacyTokenDefaultsKey)
            _ = fx.secretStore.delete(service: OSSConfig.keychainService, account: OSSConfig.keychainAccount)
            if let rawURL {
                fx.defaults.set(rawURL, forKey: OSSConfig.baseURLDefaultsKey)
            }
            let config = OSSConfig(defaults: fx.defaults, secretStore: fx.secretStore)
            if let rawToken {
                _ = config.setBridgeToken(rawToken)
            }
            XCTAssertFalse(config.isConfigured)

            let puller = OSSEpisodePuller(client: client)
            let store = LibraryStore(
                defaults: fx.defaults,
                loadLibraryOnInit: true,
                documentsDirectory: fx.rootTemp,
                ossConfig: config,
                ossPuller: puller
            )
            store.remember(id: "ep-local", seconds: 42, duration: 120)
            let progressBefore = fx.defaults.data(forKey: "PrivateListen.progress")

            store.refreshLocalLibraryOnActivation()
            await store.waitForOSSPull()

            XCTAssertEqual(StubOSSURLProtocol.requests(for: fx.bridgeHost).count, 0)
            let errorFile = fx.rootTemp.appendingPathComponent(".library-activation-oss-pull-error.json")
            XCTAssertFalse(FileManager.default.fileExists(atPath: errorFile.path))
            let afterCatalog = try Data(contentsOf: fx.libraryRoot.appendingPathComponent("library.json"))
            XCTAssertEqual(afterCatalog, beforeCatalog)
            XCTAssertEqual(fx.defaults.data(forKey: "PrivateListen.progress"), progressBefore)
        }
    }

    // 2. Token 迁移与脱敏
    func testLegacyTokenMigrationAndKeychainFailure() throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }

        fx.defaults.set("legacy-token-123", forKey: OSSConfig.legacyTokenDefaultsKey)
        let config = OSSConfig(defaults: fx.defaults, secretStore: fx.secretStore)

        XCTAssertEqual(config.bridgeToken, "legacy-token-123")
        XCTAssertNil(fx.defaults.string(forKey: OSSConfig.legacyTokenDefaultsKey))
        XCTAssertEqual(
            fx.secretStore.read(service: OSSConfig.keychainService, account: OSSConfig.keychainAccount),
            "legacy-token-123"
        )

        // Keychain write failure path: fail-closed, does not crash, does not treat plaintext as configured
        let failingStore = InMemoryOSSSecretStore()
        failingStore.failWrites = true
        fx.defaults.set(fx.baseURLString, forKey: OSSConfig.baseURLDefaultsKey)
        fx.defaults.set("unmigrated-secret", forKey: OSSConfig.legacyTokenDefaultsKey)
        let failConfig = OSSConfig(defaults: fx.defaults, secretStore: failingStore)

        XCTAssertNil(failConfig.bridgeToken)
        XCTAssertFalse(failConfig.isConfigured)
        XCTAssertEqual(fx.defaults.string(forKey: OSSConfig.legacyTokenDefaultsKey), "unmigrated-secret")
    }

    // 3. 正常按集拉库与合并（不依赖真实集数）
    func testIncrementalPullPreservesLocalEpisodesNotesAndMarks() async throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }

        _ = try writeLocalEpisode(
            id: "ep-local-only",
            title: "Local Original Title",
            in: fx.libraryRoot,
            extraRowFields: ["phone_only": "keep-me"]
        )
        let notesURL = fx.rootTemp.appendingPathComponent("listen_notes.json")
        let alongURL = fx.rootTemp.appendingPathComponent("listen_along_notes.json")
        let notesData = Data("{\"ep-local-only\":\"my note\"}".utf8)
        let alongData = Data("[{\"id\":\"1\"}]".utf8)
        try notesData.write(to: notesURL, options: .atomic)
        try alongData.write(to: alongURL, options: .atomic)

        let remoteAudio = Data("remote-mp3-bytes-ep-remote-new".utf8)
        let remoteDoc = Data("{\"segments\":[]}".utf8)
        let token = "test-bridge-token"

        StubOSSURLProtocol.register(scopeHost: fx.bridgeHost) { req in
            let path = req.url?.path ?? ""
            if path == "/v1/library" {
                let payload: [String: Any] = [
                    "ok": true,
                    "episodes": [
                        ["id": "ep-local-only", "title": "Remote Overwrite Attempt", "file": "output.mp3"],
                        ["id": "ep-remote-new", "title": "Remote New Episode", "duration_sec": 95.0, "file": "output.mp3"],
                    ],
                ]
                let data = try! JSONSerialization.data(withJSONObject: payload)
                return StubOSSURLProtocol.StubResponse(statusCode: 200, body: data)
            }
            if path == "/v1/signed-get",
               let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false),
               let workId = comps.queryItems?.first(where: { $0.name == "work_id" })?.value,
               let name = comps.queryItems?.first(where: { $0.name == "name" })?.value {
                let signed = fx.signedURL(workId: workId, name: name)
                let data = try! JSONSerialization.data(withJSONObject: ["ok": true, "url": signed])
                return StubOSSURLProtocol.StubResponse(statusCode: 200, body: data)
            }
            return StubOSSURLProtocol.StubResponse(statusCode: 404)
        }

        StubOSSURLProtocol.register(scopeHost: fx.ossHost, pathPrefix: fx.ossPathPrefix) { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/ep-remote-new/output.mp3") {
                return StubOSSURLProtocol.StubResponse(statusCode: 200, headers: ["Content-Type": "audio/mpeg"], body: remoteAudio)
            }
            if path.hasSuffix("/ep-remote-new/document.json") {
                return StubOSSURLProtocol.StubResponse(statusCode: 200, headers: ["Content-Type": "application/json"], body: remoteDoc)
            }
            return StubOSSURLProtocol.StubResponse(statusCode: 404)
        }

        let config = OSSConfig(defaults: fx.defaults, secretStore: fx.secretStore)
        config.setBridgeBaseURL(fx.baseURLString)
        XCTAssertTrue(config.setBridgeToken(token))

        let client = OSSLibraryClient(session: StubOSSURLProtocol.makeSession())
        let puller = OSSEpisodePuller(client: client, successCooldown: 60)
        let store = LibraryStore(
            defaults: fx.defaults,
            loadLibraryOnInit: true,
            documentsDirectory: fx.rootTemp,
            ossConfig: config,
            ossPuller: puller
        )
        store.remember(id: "ep-local-only", seconds: 33, duration: 120)
        let localBefore = try XCTUnwrap(store.episodes.first { $0.id == "ep-local-only" })

        store.refreshLocalLibraryOnActivation()
        await store.waitForOSSPull()

        // Local episode untouched
        let localAfter = try XCTUnwrap(store.episodes.first { $0.id == "ep-local-only" })
        XCTAssertEqual(localAfter.title, "Local Original Title")
        XCTAssertEqual(localAfter.audioURL, localBefore.audioURL)
        XCTAssertEqual(store.resumeSeconds(for: "ep-local-only"), 33, accuracy: 0.01)

        // Remote new episode playable on disk
        let remoteAfter = try XCTUnwrap(store.episodes.first { $0.id == "ep-remote-new" })
        XCTAssertTrue(remoteAfter.isPlayableNow)
        XCTAssertTrue(LocalAudio.isPlayable(remoteAfter.audioURL))
        XCTAssertTrue(remoteAfter.audioURL.path.contains("/objects/"))

        // phone_only preserved in library.json
        let catalogData = try Data(contentsOf: fx.libraryRoot.appendingPathComponent("library.json"))
        let snap = try LibrarySnapshot(catalogData)
        let localRow = snap.rows.first { ($0["id"] as? String) == "ep-local-only" }
        XCTAssertEqual(localRow?["phone_only"] as? String, "keep-me")

        // Notes untouched byte-for-byte
        XCTAssertEqual(try Data(contentsOf: notesURL), notesData)
        XCTAssertEqual(try Data(contentsOf: alongURL), alongData)

        // Presigned OSS downloads never received X-Shengjian-Token
        let ossRequests = StubOSSURLProtocol.requests(for: fx.ossHost, pathPrefix: fx.ossPathPrefix)
        XCTAssertFalse(ossRequests.isEmpty)
        XCTAssertTrue(ossRequests.allSatisfy { $0.tokenHeader == nil })

        // Cold restart still sees both episodes playable
        let coldStore = LibraryStore(
            defaults: fx.defaults,
            loadLibraryOnInit: true,
            documentsDirectory: fx.rootTemp,
            ossConfig: config,
            ossPuller: puller
        )
        let coldRemote = try XCTUnwrap(coldStore.episodes.first { $0.id == "ep-remote-new" })
        XCTAssertTrue(coldRemote.isPlayableNow)
        XCTAssertTrue(LocalAudio.isPlayable(coldRemote.audioURL))

        // Second activation hits cooldown -> zero extra requests
        let countBefore = StubOSSURLProtocol.requests(for: fx.bridgeHost).count
        store.refreshLocalLibraryOnActivation()
        await store.waitForOSSPull()
        XCTAssertEqual(StubOSSURLProtocol.requests(for: fx.bridgeHost).count, countBefore)
    }

    // 4. /v1/library 全类失败安静降级
    func testLibraryFailuresDegradeQuietlyAndCooldown() async throws {
        let failureModes: [(String, StubOSSURLProtocol.StubResponse)] = [
            ("empty-502", StubOSSURLProtocol.StubResponse(statusCode: 502, body: Data())),
            ("json-502", StubOSSURLProtocol.StubResponse(statusCode: 502, body: Data("{\"ok\":false,\"error\":\"library_invalid_json\"}".utf8))),
            ("404-catalog-missing", StubOSSURLProtocol.StubResponse(statusCode: 404, body: Data("{\"ok\":false,\"error\":\"catalog_missing\"}".utf8))),
            ("401", StubOSSURLProtocol.StubResponse(statusCode: 401, body: Data())),
            ("bad-json", StubOSSURLProtocol.StubResponse(statusCode: 200, body: Data("not-json".utf8))),
            ("timeout", StubOSSURLProtocol.StubResponse(error: URLError(.timedOut))),
        ]

        for (label, stub) in failureModes {
            let fx = try makeFixture()
            defer { fx.cleanup() }

            let beforeCatalog = try writeLocalEpisode(id: "ep-local", title: "Local \(label)", in: fx.libraryRoot)
            let token = "secret-token-\(label)"

            StubOSSURLProtocol.register(scopeHost: fx.bridgeHost) { _ in stub }

            let config = OSSConfig(defaults: fx.defaults, secretStore: fx.secretStore)
            config.setBridgeBaseURL(fx.baseURLString)
            XCTAssertTrue(config.setBridgeToken(token))

            let client = OSSLibraryClient(session: StubOSSURLProtocol.makeSession())
            let puller = OSSEpisodePuller(client: client, failureCooldown: 300)
            let store = LibraryStore(
                defaults: fx.defaults,
                loadLibraryOnInit: true,
                documentsDirectory: fx.rootTemp,
                ossConfig: config,
                ossPuller: puller
            )
            store.remember(id: "ep-local", seconds: 15, duration: 120)
            let progressBefore = fx.defaults.data(forKey: "PrivateListen.progress")

            store.refreshLocalLibraryOnActivation()
            await store.waitForOSSPull()

            XCTAssertNil(store.message, "Failure \(label) must not touch library.message")
            XCTAssertEqual(store.episodes.count, 1)
            XCTAssertEqual(try Data(contentsOf: fx.libraryRoot.appendingPathComponent("library.json")), beforeCatalog)
            XCTAssertEqual(fx.defaults.data(forKey: "PrivateListen.progress"), progressBefore)

            let errorFile = fx.rootTemp.appendingPathComponent(".library-activation-oss-pull-error.json")
            let errorBytes = try Data(contentsOf: errorFile)
            let errorText = String(decoding: errorBytes, as: UTF8.self)
            XCTAssertFalse(errorText.contains(token), "Error log leaked token for \(label)")
            XCTAssertFalse(errorText.contains("Signature="), "Error log leaked presigned query for \(label)")

            let reqs = StubOSSURLProtocol.requests(for: fx.bridgeHost)
            XCTAssertEqual(reqs.count, 1, "Expected 1 request for \(label)")
            XCTAssertFalse(reqs.contains { $0.url.path.contains("signed-get") })

            // Immediate second activation is blocked by cooldown / 401 lockout
            store.refreshLocalLibraryOnActivation()
            await store.waitForOSSPull()
            XCTAssertEqual(StubOSSURLProtocol.requests(for: fx.bridgeHost).count, 1)
        }
    }

    // 5. 单集部分失败隔离 & 坏载荷拒收
    func testPartialEpisodeFailureIsolationAndBadPayloads() async throws {
        let badAudioCases: [(String, StubOSSURLProtocol.StubResponse)] = [
            ("html-200", StubOSSURLProtocol.StubResponse(statusCode: 200, headers: ["Content-Type": "text/html; charset=utf-8"], body: Data("<html>login</html>".utf8))),
            ("empty-0-bytes", StubOSSURLProtocol.StubResponse(statusCode: 200, headers: ["Content-Type": "audio/mpeg"], body: Data())),
            ("oss-502", StubOSSURLProtocol.StubResponse(statusCode: 502, body: Data())),
        ]

        for (label, badAudioStub) in badAudioCases {
            let fx = try makeFixture()
            defer { fx.cleanup() }

            let goodAudio = Data("good-audio-\(label)".utf8)
            StubOSSURLProtocol.register(scopeHost: fx.bridgeHost) { req in
                if req.url?.path == "/v1/library" {
                    let payload: [String: Any] = [
                        "ok": true,
                        "episodes": [
                            ["id": "ep-bad", "title": "Bad Episode", "file": "output.mp3"],
                            ["id": "ep-good", "title": "Good Episode", "file": "output.mp3"],
                        ],
                    ]
                    return StubOSSURLProtocol.StubResponse(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: payload))
                }
                if req.url?.path == "/v1/signed-get",
                   let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false),
                   let workId = comps.queryItems?.first(where: { $0.name == "work_id" })?.value,
                   let name = comps.queryItems?.first(where: { $0.name == "name" })?.value {
                    let signed = fx.signedURL(workId: workId, name: name, query: "?Signature=xyz")
                    return StubOSSURLProtocol.StubResponse(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: ["ok": true, "url": signed]))
                }
                return StubOSSURLProtocol.StubResponse(statusCode: 404)
            }

            StubOSSURLProtocol.register(scopeHost: fx.ossHost, pathPrefix: fx.ossPathPrefix) { req in
                let path = req.url?.path ?? ""
                if path.hasSuffix("/ep-bad/output.mp3") { return badAudioStub }
                if path.hasSuffix("/ep-good/output.mp3") {
                    return StubOSSURLProtocol.StubResponse(statusCode: 200, headers: ["Content-Type": "audio/mpeg"], body: goodAudio)
                }
                return StubOSSURLProtocol.StubResponse(statusCode: 404)
            }

            let config = OSSConfig(defaults: fx.defaults, secretStore: fx.secretStore)
            config.setBridgeBaseURL(fx.baseURLString)
            XCTAssertTrue(config.setBridgeToken("tok"))

            let client = OSSLibraryClient(session: StubOSSURLProtocol.makeSession())
            let puller = OSSEpisodePuller(client: client)
            let store = LibraryStore(
                defaults: fx.defaults,
                loadLibraryOnInit: true,
                documentsDirectory: fx.rootTemp,
                ossConfig: config,
                ossPuller: puller
            )

            store.refreshLocalLibraryOnActivation()
            await store.waitForOSSPull()

            XCTAssertNil(store.episodes.first { $0.id == "ep-bad" })
            let good = try XCTUnwrap(store.episodes.first { $0.id == "ep-good" })
            XCTAssertTrue(good.isPlayableNow)
        }
    }

    // 6. 远端 pendingTranscript 行跳过 & 缺封面降级
    func testPendingTranscriptSkippedAndMissingArtworkDegraded() async throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }

        let audio = Data("audio-no-cover".utf8)
        StubOSSURLProtocol.register(scopeHost: fx.bridgeHost) { req in
            if req.url?.path == "/v1/library" {
                let payload: [String: Any] = [
                    "ok": true,
                    "episodes": [
                        [
                            "id": "ep-pending-skip",
                            "title": "Pending Review",
                            "audio_kind": "original_audio",
                            "status": "pending_review",
                            "transcript_status": "asr_unreviewed",
                            "file": "output.mp3",
                        ],
                        [
                            "id": "ep-missing-cover",
                            "title": "Missing Cover",
                            "artwork": "cover.jpg",
                            "artwork_kind": "provided",
                            "file": "output.mp3",
                        ],
                    ],
                ]
                return StubOSSURLProtocol.StubResponse(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: payload))
            }
            if req.url?.path == "/v1/signed-get",
               let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false),
               let workId = comps.queryItems?.first(where: { $0.name == "work_id" })?.value,
               let name = comps.queryItems?.first(where: { $0.name == "name" })?.value {
                let signed = fx.signedURL(workId: workId, name: name, query: "?Signature=sig")
                return StubOSSURLProtocol.StubResponse(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: ["ok": true, "url": signed]))
            }
            return StubOSSURLProtocol.StubResponse(statusCode: 404)
        }

        StubOSSURLProtocol.register(scopeHost: fx.ossHost, pathPrefix: fx.ossPathPrefix) { req in
            if req.url?.path.hasSuffix("/ep-missing-cover/output.mp3") == true {
                return StubOSSURLProtocol.StubResponse(statusCode: 200, headers: ["Content-Type": "audio/mpeg"], body: audio)
            }
            return StubOSSURLProtocol.StubResponse(statusCode: 404)
        }

        let config = OSSConfig(defaults: fx.defaults, secretStore: fx.secretStore)
        config.setBridgeBaseURL(fx.baseURLString)
        XCTAssertTrue(config.setBridgeToken("tok"))

        let client = OSSLibraryClient(session: StubOSSURLProtocol.makeSession())
        let store = LibraryStore(
            defaults: fx.defaults,
            loadLibraryOnInit: true,
            documentsDirectory: fx.rootTemp,
            ossConfig: config,
            ossPuller: OSSEpisodePuller(client: client)
        )

        store.refreshLocalLibraryOnActivation()
        await store.waitForOSSPull()

        XCTAssertNil(store.episodes.first { $0.id == "ep-pending-skip" })
        let ep = try XCTUnwrap(store.episodes.first { $0.id == "ep-missing-cover" })
        XCTAssertTrue(ep.isPlayableNow)
        XCTAssertNil(ep.artworkFile)

        let snap = try LibrarySnapshot(Data(contentsOf: fx.libraryRoot.appendingPathComponent("library.json")))
        let row = try XCTUnwrap(snap.rows.first { ($0["id"] as? String) == "ep-missing-cover" })
        XCTAssertNil(row["artwork"])
        XCTAssertNil(row["artwork_kind"])
    }

    // 7. 空目录防误覆盖（D3 边界）
    func testNonEmptyDocumentsDirectoryWithoutCatalogFailsClosed() async throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }

        let existingDir = fx.libraryRoot.appendingPathComponent("episodes/existing", isDirectory: true)
        try FileManager.default.createDirectory(at: existingDir, withIntermediateDirectories: true)
        try Data("existing-audio".utf8).write(to: existingDir.appendingPathComponent("output.mp3"))

        StubOSSURLProtocol.register(scopeHost: fx.bridgeHost) { req in
            if req.url?.path == "/v1/library" {
                let payload: [String: Any] = [
                    "ok": true,
                    "episodes": [["id": "ep-remote", "title": "Remote", "file": "output.mp3"]],
                ]
                return StubOSSURLProtocol.StubResponse(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: payload))
            }
            if req.url?.path == "/v1/signed-get",
               let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false),
               let workId = comps.queryItems?.first(where: { $0.name == "work_id" })?.value,
               let name = comps.queryItems?.first(where: { $0.name == "name" })?.value {
                let signed = fx.signedURL(workId: workId, name: name, query: "")
                return StubOSSURLProtocol.StubResponse(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: ["ok": true, "url": signed]))
            }
            return StubOSSURLProtocol.StubResponse(statusCode: 404)
        }
        StubOSSURLProtocol.register(scopeHost: fx.ossHost, pathPrefix: fx.ossPathPrefix) { req in
            if req.url?.path.hasSuffix("/ep-remote/output.mp3") == true {
                return StubOSSURLProtocol.StubResponse(statusCode: 200, body: Data("remote-audio".utf8))
            }
            return StubOSSURLProtocol.StubResponse(statusCode: 404)
        }

        let config = OSSConfig(defaults: fx.defaults, secretStore: fx.secretStore)
        config.setBridgeBaseURL(fx.baseURLString)
        XCTAssertTrue(config.setBridgeToken("tok"))

        let client = OSSLibraryClient(session: StubOSSURLProtocol.makeSession())
        let store = LibraryStore(
            defaults: fx.defaults,
            loadLibraryOnInit: true,
            documentsDirectory: fx.rootTemp,
            ossConfig: config,
            ossPuller: OSSEpisodePuller(client: client)
        )

        store.refreshLocalLibraryOnActivation()
        await store.waitForOSSPull()

        XCTAssertFalse(FileManager.default.fileExists(atPath: fx.libraryRoot.appendingPathComponent("library.json").path))
    }

    // 8. 既有本地 library.json 损坏 fail-closed
    func testCorruptLocalCatalogFailsClosed() async throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }

        try FileManager.default.createDirectory(at: fx.libraryRoot, withIntermediateDirectories: true)
        let corruptBytes = Data("{corrupt-catalog".utf8)
        let listing = fx.libraryRoot.appendingPathComponent("library.json")
        try corruptBytes.write(to: listing)

        StubOSSURLProtocol.register(scopeHost: fx.bridgeHost) { req in
            if req.url?.path == "/v1/library" {
                let payload: [String: Any] = [
                    "ok": true,
                    "episodes": [["id": "ep-remote", "title": "Remote", "file": "output.mp3"]],
                ]
                return StubOSSURLProtocol.StubResponse(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: payload))
            }
            if req.url?.path == "/v1/signed-get",
               let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false),
               let workId = comps.queryItems?.first(where: { $0.name == "work_id" })?.value,
               let name = comps.queryItems?.first(where: { $0.name == "name" })?.value {
                let signed = fx.signedURL(workId: workId, name: name, query: "")
                return StubOSSURLProtocol.StubResponse(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: ["ok": true, "url": signed]))
            }
            return StubOSSURLProtocol.StubResponse(statusCode: 404)
        }
        StubOSSURLProtocol.register(scopeHost: fx.ossHost, pathPrefix: fx.ossPathPrefix) { req in
            if req.url?.path.hasSuffix("/ep-remote/output.mp3") == true {
                return StubOSSURLProtocol.StubResponse(statusCode: 200, body: Data("remote-audio".utf8))
            }
            return StubOSSURLProtocol.StubResponse(statusCode: 404)
        }

        let config = OSSConfig(defaults: fx.defaults, secretStore: fx.secretStore)
        config.setBridgeBaseURL(fx.baseURLString)
        XCTAssertTrue(config.setBridgeToken("tok"))

        let client = OSSLibraryClient(session: StubOSSURLProtocol.makeSession())
        let store = LibraryStore(
            defaults: fx.defaults,
            loadLibraryOnInit: true,
            documentsDirectory: fx.rootTemp,
            ossConfig: config,
            ossPuller: OSSEpisodePuller(client: client)
        )

        store.refreshLocalLibraryOnActivation()
        await store.waitForOSSPull()

        XCTAssertEqual(try Data(contentsOf: listing), corruptBytes)
    }

    // 9. iCloud 激活态不越界
    func testCloudFolderSelectedSkipsOSSPull() async throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }

        let cloudSim = URL(fileURLWithPath: "/tmp/oss-cloud-sim-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: cloudSim, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cloudSim) }

        StubOSSURLProtocol.register(scopeHost: fx.bridgeHost) { _ in
            XCTFail("OSS pull must be skipped when folderURL != nil")
            return StubOSSURLProtocol.StubResponse(statusCode: 500)
        }

        let config = OSSConfig(defaults: fx.defaults, secretStore: fx.secretStore)
        config.setBridgeBaseURL(fx.baseURLString)
        XCTAssertTrue(config.setBridgeToken("tok"))

        let client = OSSLibraryClient(session: StubOSSURLProtocol.makeSession())
        let store = LibraryStore(
            defaults: fx.defaults,
            loadLibraryOnInit: false,
            documentsDirectory: fx.rootTemp,
            ossConfig: config,
            ossPuller: OSSEpisodePuller(client: client)
        )
        store.adopt(cloudSim)
        XCTAssertTrue(store.hasCloudFolder)

        store.refreshLocalLibraryOnActivation()
        await store.waitForOSSPull()

        XCTAssertEqual(StubOSSURLProtocol.requests(for: fx.bridgeHost).count, 0)
        let contents = try FileManager.default.contentsOfDirectory(atPath: cloudSim.path)
        XCTAssertTrue(contents.isEmpty)

        let skippedURL = fx.rootTemp.appendingPathComponent(".library-activation-oss-pull-skipped.json")
        let skippedData = try Data(contentsOf: skippedURL)
        let skippedObject = try XCTUnwrap(try JSONSerialization.jsonObject(with: skippedData) as? [String: Any])
        XCTAssertEqual(skippedObject["reason"] as? String, "external_folder_active")
        XCTAssertNotNil(skippedObject["occurred_at"] as? String)
        let skippedText = String(decoding: skippedData, as: UTF8.self)
        XCTAssertFalse(skippedText.contains("tok"))
        XCTAssertFalse(skippedText.contains("Signature="))
    }

    // 10. 每轮上限与逐集持久化
    func testMaxEpisodesPerActivationLimit() async throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }

        StubOSSURLProtocol.register(scopeHost: fx.bridgeHost) { req in
            if req.url?.path == "/v1/library" {
                let rows = (1...5).map { idx in
                    ["id": "ep-\(idx)", "title": "Episode \(idx)", "file": "output.mp3"] as [String: Any]
                }
                let payload: [String: Any] = ["ok": true, "episodes": rows]
                return StubOSSURLProtocol.StubResponse(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: payload))
            }
            if req.url?.path == "/v1/signed-get",
               let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false),
               let workId = comps.queryItems?.first(where: { $0.name == "work_id" })?.value,
               let name = comps.queryItems?.first(where: { $0.name == "name" })?.value {
                let signed = fx.signedURL(workId: workId, name: name, query: "")
                return StubOSSURLProtocol.StubResponse(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: ["ok": true, "url": signed]))
            }
            return StubOSSURLProtocol.StubResponse(statusCode: 404)
        }
        StubOSSURLProtocol.register(scopeHost: fx.ossHost, pathPrefix: fx.ossPathPrefix) { req in
            if req.url?.path.hasSuffix("/output.mp3") == true {
                return StubOSSURLProtocol.StubResponse(statusCode: 200, headers: ["Content-Type": "audio/mpeg"], body: Data("audio-bytes".utf8))
            }
            return StubOSSURLProtocol.StubResponse(statusCode: 404)
        }

        let config = OSSConfig(defaults: fx.defaults, secretStore: fx.secretStore)
        config.setBridgeBaseURL(fx.baseURLString)
        XCTAssertTrue(config.setBridgeToken("tok"))

        let client = OSSLibraryClient(session: StubOSSURLProtocol.makeSession())
        let puller = OSSEpisodePuller(client: client, maxEpisodesPerActivation: 2)
        let store = LibraryStore(
            defaults: fx.defaults,
            loadLibraryOnInit: true,
            documentsDirectory: fx.rootTemp,
            ossConfig: config,
            ossPuller: puller
        )

        store.refreshLocalLibraryOnActivation()
        await store.waitForOSSPull()

        XCTAssertEqual(store.episodes.count, 2)
        XCTAssertTrue(store.episodes.allSatisfy { $0.isPlayableNow })
    }

    // 11. normalizedBaseURL 强 HTTPS 与拒绝 userinfo
    func testNormalizedBaseURLRejectsHTTPAndUserinfo() {
        XCTAssertNil(OSSConfig.normalizedBaseURL(from: "http://bridge.example.com"))
        XCTAssertNil(OSSConfig.normalizedBaseURL(from: "http://127.0.0.1:8080"))
        XCTAssertNil(OSSConfig.normalizedBaseURL(from: "https://user:pass@bridge.example.com"))
        XCTAssertNil(OSSConfig.normalizedBaseURL(from: "https://user@bridge.example.com"))
        XCTAssertNil(OSSConfig.normalizedBaseURL(from: "https://"))
        XCTAssertNil(OSSConfig.normalizedBaseURL(from: "file:///tmp/bridge"))
        XCTAssertNil(OSSConfig.normalizedBaseURL(from: ""))

        let valid1 = OSSConfig.normalizedBaseURL(from: "https://bridge.example.com/")
        XCTAssertEqual(valid1?.absoluteString, "https://bridge.example.com")

        let valid2 = OSSConfig.normalizedBaseURL(from: "  https://api.shengjian.example:8443/prefix///  ")
        XCTAssertEqual(valid2?.absoluteString, "https://api.shengjian.example:8443/prefix")
    }

    func testPackagedBridgeBaseURLIsHTTPSOnlyAndFillsEmptyDefaults() throws {
        let packaged = OSSConfig.packagedBridgeBaseURLString
        XCTAssertTrue(packaged.hasPrefix("https://"))
        XCTAssertFalse(packaged.lowercased().hasPrefix("http://"))
        let normalized = OSSConfig.normalizedBaseURL(from: packaged)
        XCTAssertEqual(normalized?.absoluteString, "https://101-132-70-116.sslip.io")
        XCTAssertEqual(normalized?.scheme, "https")
        XCTAssertNil(OSSConfig.normalizedBaseURL(from: packaged.replacingOccurrences(of: "https://", with: "http://")))

        let fx = try makeFixture()
        defer { fx.cleanup() }

        fx.defaults.removeObject(forKey: OSSConfig.baseURLDefaultsKey)
        let config = OSSConfig(defaults: fx.defaults, secretStore: fx.secretStore)
        XCTAssertNil(config.bridgeBaseURL)
        config.applyPackagedBridgeBaseURLIfNeeded(force: false)
        XCTAssertNil(config.bridgeBaseURL, "unit tests must not auto-apply the packaged host")
        config.applyPackagedBridgeBaseURLIfNeeded(force: true)
        XCTAssertEqual(config.bridgeBaseURL?.absoluteString, "https://101-132-70-116.sslip.io")
        XCTAssertFalse(config.isConfigured)

        config.setBridgeBaseURL("https://bridge.example.com")
        config.applyPackagedBridgeBaseURLIfNeeded(force: true)
        XCTAssertEqual(config.bridgeBaseURL?.absoluteString, "https://bridge.example.com")

        fx.defaults.set("http://101-132-70-116.sslip.io", forKey: OSSConfig.baseURLDefaultsKey)
        XCTAssertNil(config.bridgeBaseURL)
        config.applyPackagedBridgeBaseURLIfNeeded(force: true)
        XCTAssertEqual(config.bridgeBaseURL?.absoluteString, "https://101-132-70-116.sslip.io")
    }

    // 12. fetchSignedURL 主机白名单与拒绝 HTTP / 内网 / 泛域名
    func testFetchSignedURLHostWhitelistAndNoTokenForwarding() async throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }

        let client = OSSLibraryClient(session: StubOSSURLProtocol.makeSession())
        let baseURL = URL(string: fx.baseURLString)!

        let rejectedURLs = [
            "http://oss-cn-shanghai.aliyuncs.com/ep-1/output.mp3?Signature=a",
            "https://evil.aliyuncs.com/ep-1/output.mp3?Signature=a",
            "https://oss-cn-shanghai-internal.aliyuncs.com/ep-1/output.mp3?Signature=a",
            "https://shengjian-private-hx01.oss-cn-shanghai-internal.aliyuncs.com/ep-1/output.mp3?Signature=a",
            "https://user:pass@oss-cn-shanghai.aliyuncs.com/ep-1/output.mp3?Signature=a",
        ]

        for badSigned in rejectedURLs {
            StubOSSURLProtocol.register(scopeHost: fx.bridgeHost) { _ in
                let data = try! JSONSerialization.data(withJSONObject: ["ok": true, "url": badSigned])
                return StubOSSURLProtocol.StubResponse(statusCode: 200, body: data)
            }
            do {
                _ = try await client.fetchSignedURL(baseURL: baseURL, token: "tok", workId: "ep-1", name: "output.mp3")
                XCTFail("Expected invalidPresignPayload for \(badSigned)")
            } catch let error as OSSClientError {
                XCTAssertEqual(error, .invalidPresignPayload)
            }
        }

        let acceptedURLs = [
            "https://oss-cn-shanghai.aliyuncs.com\(fx.ossPathPrefix)/ep-1/output.mp3?Signature=a",
            "https://shengjian-private-hx01.oss-cn-shanghai.aliyuncs.com\(fx.ossPathPrefix)/ep-1/output.mp3?Signature=b",
        ]
        for goodSigned in acceptedURLs {
            StubOSSURLProtocol.register(scopeHost: fx.bridgeHost) { _ in
                let data = try! JSONSerialization.data(withJSONObject: ["ok": true, "url": goodSigned])
                return StubOSSURLProtocol.StubResponse(statusCode: 200, body: data)
            }
            let resolved = try await client.fetchSignedURL(baseURL: baseURL, token: "tok", workId: "ep-1", name: "output.mp3")
            XCTAssertEqual(resolved.absoluteString, goodSigned)
        }
    }

    // 13. 一次性沙盒引导文件生命周期
    func testBootstrapFileLifecycle() throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }

        let bootstrapURL = fx.rootTemp.appendingPathComponent(".oss-bridge-bootstrap.json")

        // 非法案例：坏 JSON / http URL / 空 token / LTAI 前缀 -> 立即删除且未启用
        let invalidPayloads: [Data] = [
            Data("{not-json".utf8),
            try JSONSerialization.data(withJSONObject: ["base_url": "http://bridge.example.com", "token": "valid-tok"]),
            try JSONSerialization.data(withJSONObject: ["base_url": fx.baseURLString, "token": "   "]),
            try JSONSerialization.data(withJSONObject: ["base_url": fx.baseURLString, "token": "LTAI5tFakeAccessKey123"]),
        ]

        for payload in invalidPayloads {
            fx.defaults.removeObject(forKey: OSSConfig.baseURLDefaultsKey)
            _ = fx.secretStore.delete(service: OSSConfig.keychainService, account: OSSConfig.keychainAccount)
            try payload.write(to: bootstrapURL, options: .atomic)

            let config = OSSConfig(defaults: fx.defaults, secretStore: fx.secretStore)
            let store = LibraryStore(
                defaults: fx.defaults,
                loadLibraryOnInit: false,
                documentsDirectory: fx.rootTemp,
                ossConfig: config,
                ossPuller: OSSEpisodePuller(client: OSSLibraryClient(session: StubOSSURLProtocol.makeSession()))
            )
            store.refreshLocalLibraryOnActivation()

            XCTAssertFalse(FileManager.default.fileExists(atPath: bootstrapURL.path))
            XCTAssertFalse(config.isConfigured)
            XCTAssertNil(config.bridgeBaseURL)
            XCTAssertNil(config.bridgeToken)
        }

        // interactionNotAllowed -> 保留引导文件、设置排除备份、未启用；下次成功写入后删除
        let validPayload = try JSONSerialization.data(withJSONObject: [
            "base_url": fx.baseURLString + "/",
            "token": "bootstrapped-secret-token",
        ])
        try validPayload.write(to: bootstrapURL, options: .atomic)

        fx.secretStore.writeResultOverride = .interactionNotAllowed
        let config = OSSConfig(defaults: fx.defaults, secretStore: fx.secretStore)
        let store = LibraryStore(
            defaults: fx.defaults,
            loadLibraryOnInit: false,
            documentsDirectory: fx.rootTemp,
            ossConfig: config,
            ossPuller: OSSEpisodePuller(client: OSSLibraryClient(session: StubOSSURLProtocol.makeSession()))
        )
        store.refreshLocalLibraryOnActivation()

        XCTAssertTrue(FileManager.default.fileExists(atPath: bootstrapURL.path))
        let resourceValues = try bootstrapURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(resourceValues.isExcludedFromBackup, true)
        XCTAssertFalse(config.isConfigured)

        // 恢复写入成功，再次激活完成迁移并删除引导文件
        fx.secretStore.writeResultOverride = nil
        store.refreshLocalLibraryOnActivation()

        XCTAssertFalse(FileManager.default.fileExists(atPath: bootstrapURL.path))
        XCTAssertTrue(config.isConfigured)
        XCTAssertEqual(config.bridgeBaseURL?.absoluteString, fx.baseURLString)
        XCTAssertEqual(config.bridgeToken, "bootstrapped-secret-token")
    }

    // 14. resetExternalLibraryFolderForTests 后可恢复拉库
    func testResetExternalLibraryFolderEnablesOSSPull() async throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }

        let cloudSim = URL(fileURLWithPath: "/tmp/oss-cloud-reset-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: cloudSim, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cloudSim) }

        StubOSSURLProtocol.register(scopeHost: fx.bridgeHost) { req in
            if req.url?.path == "/v1/library" {
                let payload: [String: Any] = [
                    "ok": true,
                    "episodes": [["id": "ep-after-reset", "title": "After Reset", "file": "output.mp3"]],
                ]
                return StubOSSURLProtocol.StubResponse(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: payload))
            }
            if req.url?.path == "/v1/signed-get",
               let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false),
               let workId = comps.queryItems?.first(where: { $0.name == "work_id" })?.value,
               let name = comps.queryItems?.first(where: { $0.name == "name" })?.value {
                return StubOSSURLProtocol.StubResponse(
                    statusCode: 200,
                    body: try! JSONSerialization.data(withJSONObject: ["ok": true, "url": fx.signedURL(workId: workId, name: name)])
                )
            }
            return StubOSSURLProtocol.StubResponse(statusCode: 404)
        }
        StubOSSURLProtocol.register(scopeHost: fx.ossHost, pathPrefix: fx.ossPathPrefix) { req in
            if req.url?.path.hasSuffix("/ep-after-reset/output.mp3") == true {
                return StubOSSURLProtocol.StubResponse(statusCode: 200, headers: ["Content-Type": "audio/mpeg"], body: Data("after-reset-audio".utf8))
            }
            return StubOSSURLProtocol.StubResponse(statusCode: 404)
        }

        let config = OSSConfig(defaults: fx.defaults, secretStore: fx.secretStore)
        config.setBridgeBaseURL(fx.baseURLString)
        XCTAssertTrue(config.setBridgeToken("tok"))

        let client = OSSLibraryClient(session: StubOSSURLProtocol.makeSession())
        let store = LibraryStore(
            defaults: fx.defaults,
            loadLibraryOnInit: false,
            documentsDirectory: fx.rootTemp,
            ossConfig: config,
            ossPuller: OSSEpisodePuller(client: client)
        )
        store.adopt(cloudSim)
        XCTAssertTrue(store.hasCloudFolder)

        store.refreshLocalLibraryOnActivation()
        await store.waitForOSSPull()
        XCTAssertEqual(StubOSSURLProtocol.requests(for: fx.bridgeHost).count, 0)

        store.resetExternalLibraryFolderForTests()
        XCTAssertFalse(store.hasCloudFolder)

        store.refreshLocalLibraryOnActivation()
        await store.waitForOSSPull()
        XCTAssertNotNil(store.episodes.first { $0.id == "ep-after-reset" })
    }

    // 15. 空库目录只有点文件时不阻断首拉
    func testDotfilesInEmptyLibraryDirectoriesDoNotBlockInitialPull() async throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }

        let episodesDir = fx.libraryRoot.appendingPathComponent("episodes", isDirectory: true)
        let objectsDir = fx.libraryRoot.appendingPathComponent("objects", isDirectory: true)
        try FileManager.default.createDirectory(at: episodesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: objectsDir, withIntermediateDirectories: true)
        try Data("ds".utf8).write(to: episodesDir.appendingPathComponent(".DS_Store"))
        try Data("keep".utf8).write(to: objectsDir.appendingPathComponent(".keep"))

        StubOSSURLProtocol.register(scopeHost: fx.bridgeHost) { req in
            if req.url?.path == "/v1/library" {
                let payload: [String: Any] = [
                    "ok": true,
                    "episodes": [["id": "ep-dotfile-ok", "title": "Dotfile OK", "file": "output.mp3"]],
                ]
                return StubOSSURLProtocol.StubResponse(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: payload))
            }
            if req.url?.path == "/v1/signed-get",
               let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false),
               let workId = comps.queryItems?.first(where: { $0.name == "work_id" })?.value,
               let name = comps.queryItems?.first(where: { $0.name == "name" })?.value {
                return StubOSSURLProtocol.StubResponse(
                    statusCode: 200,
                    body: try! JSONSerialization.data(withJSONObject: ["ok": true, "url": fx.signedURL(workId: workId, name: name)])
                )
            }
            return StubOSSURLProtocol.StubResponse(statusCode: 404)
        }
        StubOSSURLProtocol.register(scopeHost: fx.ossHost, pathPrefix: fx.ossPathPrefix) { req in
            if req.url?.path.hasSuffix("/ep-dotfile-ok/output.mp3") == true {
                return StubOSSURLProtocol.StubResponse(statusCode: 200, headers: ["Content-Type": "audio/mpeg"], body: Data("dotfile-audio".utf8))
            }
            return StubOSSURLProtocol.StubResponse(statusCode: 404)
        }

        let config = OSSConfig(defaults: fx.defaults, secretStore: fx.secretStore)
        config.setBridgeBaseURL(fx.baseURLString)
        XCTAssertTrue(config.setBridgeToken("tok"))

        let store = LibraryStore(
            defaults: fx.defaults,
            loadLibraryOnInit: true,
            documentsDirectory: fx.rootTemp,
            ossConfig: config,
            ossPuller: OSSEpisodePuller(client: OSSLibraryClient(session: StubOSSURLProtocol.makeSession()))
        )

        store.refreshLocalLibraryOnActivation()
        await store.waitForOSSPull()

        let ep = try XCTUnwrap(store.episodes.first { $0.id == "ep-dotfile-ok" })
        XCTAssertTrue(ep.isPlayableNow)
    }

    // 16. 同 id 新 media_revision 更新：文件隔离、旧对象保留、进度与扩展字段保留
    func testSameIDMediaRevisionUpdatePreservesProgressAndOldObject() async throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }

        let oldCatalogData = try writeLocalEpisode(
            id: "ep-rev-update",
            title: "Old Revision Title",
            in: fx.libraryRoot,
            extraRowFields: [
                "resume_seconds": 45.0,
                "starred": true,
                "phone_only": "keep-extension",
            ]
        )
        let oldSnapshot = try LibrarySnapshot(oldCatalogData)
        let oldRevision = try XCTUnwrap(oldSnapshot.records.first?.mediaRevision)
        let oldObjectDir = fx.libraryRoot.appendingPathComponent(oldRevision.path, isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldObjectDir.path))

        let newAudio = Data("new-revision-audio-bytes".utf8)
        let newDoc = Data("{\"v\":2}".utf8)
        let emptyJSON = Data("{}".utf8)
        let newFiles: [String: Data] = [
            "output.mp3": newAudio,
            "document.json": newDoc,
            "source-identity.json": emptyJSON,
            "render-identity.json": emptyJSON,
            "episode.json": emptyJSON,
        ]
        var newHashes: [String: String] = [:]
        for (name, data) in newFiles {
            newHashes[name] = sha256Hex(data)
        }
        let entries = newHashes.sorted { $0.key < $1.key }.map { "  \"\($0.key)\": \"\($0.value)\"" }
        let newManifest = "{\n" + entries.joined(separator: ",\n") + "\n}\n"
        let newRevisionSHA = sha256Hex(Data(newManifest.utf8))
        XCTAssertNotEqual(newRevisionSHA, oldRevision.sha256)

        StubOSSURLProtocol.register(scopeHost: fx.bridgeHost) { req in
            if req.url?.path == "/v1/library" {
                let payload: [String: Any] = [
                    "ok": true,
                    "episodes": [
                        [
                            "id": "ep-rev-update",
                            "title": "New Revision Title",
                            "duration_sec": 180.0,
                            "file": "output.mp3",
                            "media_revision": [
                                "sha256": newRevisionSHA,
                                "path": "objects/\(newRevisionSHA)",
                                "previous_path": "",
                                "resume_policy": "reset_unmapped",
                                "files": newHashes,
                            ],
                        ],
                    ],
                ]
                return StubOSSURLProtocol.StubResponse(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: payload))
            }
            if req.url?.path == "/v1/signed-get",
               let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false),
               let workId = comps.queryItems?.first(where: { $0.name == "work_id" })?.value,
               let name = comps.queryItems?.first(where: { $0.name == "name" })?.value {
                return StubOSSURLProtocol.StubResponse(
                    statusCode: 200,
                    body: try! JSONSerialization.data(withJSONObject: ["ok": true, "url": fx.signedURL(workId: workId, name: name)])
                )
            }
            return StubOSSURLProtocol.StubResponse(statusCode: 404)
        }

        StubOSSURLProtocol.register(scopeHost: fx.ossHost, pathPrefix: fx.ossPathPrefix) { req in
            let filename = req.url?.lastPathComponent ?? ""
            if let body = newFiles[filename] {
                return StubOSSURLProtocol.StubResponse(statusCode: 200, body: body)
            }
            return StubOSSURLProtocol.StubResponse(statusCode: 404)
        }

        let config = OSSConfig(defaults: fx.defaults, secretStore: fx.secretStore)
        config.setBridgeBaseURL(fx.baseURLString)
        XCTAssertTrue(config.setBridgeToken("tok"))

        let store = LibraryStore(
            defaults: fx.defaults,
            loadLibraryOnInit: true,
            documentsDirectory: fx.rootTemp,
            ossConfig: config,
            ossPuller: OSSEpisodePuller(client: OSSLibraryClient(session: StubOSSURLProtocol.makeSession()))
        )
        store.remember(id: "ep-rev-update", seconds: 45, duration: 120)

        store.refreshLocalLibraryOnActivation()
        await store.waitForOSSPull()

        let updatedEp = try XCTUnwrap(store.episodes.first { $0.id == "ep-rev-update" })
        XCTAssertEqual(updatedEp.title, "New Revision Title")
        XCTAssertTrue(updatedEp.audioURL.path.contains("/objects/\(newRevisionSHA)/output.mp3"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldObjectDir.appendingPathComponent("output.mp3").path))

        // reset_unmapped 语义下，UserDefaults 中的旧 revision 进度不得被清掉
        let progressData = try XCTUnwrap(fx.defaults.data(forKey: "PrivateListen.progress"))
        let progressMap = try XCTUnwrap(try JSONSerialization.jsonObject(with: progressData) as? [String: [String: Any]])
        let oldMediaKey = "ep-rev-update.\(oldRevision.sha256)"
        XCTAssertEqual((progressMap[oldMediaKey]?["seconds"] as? Double) ?? 0, 45, accuracy: 0.01)

        let updatedCatalog = try LibrarySnapshot(Data(contentsOf: fx.libraryRoot.appendingPathComponent("library.json")))
        let updatedRow = try XCTUnwrap(updatedCatalog.rows.first { ($0["id"] as? String) == "ep-rev-update" })
        XCTAssertEqual(updatedRow["phone_only"] as? String, "keep-extension")
        XCTAssertEqual(updatedRow["starred"] as? Bool, true)
        XCTAssertEqual(updatedRow["resume_seconds"] as? Double, 45.0)
        let updatedRev = try XCTUnwrap(updatedCatalog.records.first?.mediaRevision)
        XCTAssertEqual(updatedRev.sha256, newRevisionSHA)
        XCTAssertEqual(updatedRev.previousPath, oldRevision.path)
    }

    // 17. 本地无 media_revision 的历史集不被同 id 远端修订覆盖
    func testSameIDWithoutLocalMediaRevisionIsNotOverwritten() async throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }

        let legacyDir = fx.libraryRoot.appendingPathComponent("episodes/ep-legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        let legacyAudio = Data("legacy-local-audio".utf8)
        try legacyAudio.write(to: legacyDir.appendingPathComponent("output.mp3"))
        let legacyCatalog: [String: Any] = [
            "schema": PushStaging.schema,
            "generation": 1,
            "episodes": [
                [
                    "id": "ep-legacy",
                    "title": "Legacy Local Title",
                    "file": "output.mp3",
                ],
            ],
            "transactions": [:],
        ]
        try LibrarySnapshot.json(legacyCatalog).write(to: fx.libraryRoot.appendingPathComponent("library.json"), options: .atomic)

        let emptyJSON = Data("{}".utf8)
        let newFiles: [String: Data] = [
            "output.mp3": Data("remote-overwrite".utf8),
            "document.json": emptyJSON,
            "source-identity.json": emptyJSON,
            "render-identity.json": emptyJSON,
            "episode.json": emptyJSON,
        ]
        var hashes: [String: String] = [:]
        for (name, data) in newFiles { hashes[name] = sha256Hex(data) }
        let entries = hashes.sorted { $0.key < $1.key }.map { "  \"\($0.key)\": \"\($0.value)\"" }
        let revSHA = sha256Hex(Data(("{\n" + entries.joined(separator: ",\n") + "\n}\n").utf8))

        StubOSSURLProtocol.register(scopeHost: fx.bridgeHost) { req in
            if req.url?.path == "/v1/library" {
                let payload: [String: Any] = [
                    "ok": true,
                    "episodes": [
                        [
                            "id": "ep-legacy",
                            "title": "Remote Overwrite",
                            "file": "output.mp3",
                            "media_revision": [
                                "sha256": revSHA,
                                "path": "objects/\(revSHA)",
                                "previous_path": "",
                                "resume_policy": "reset_unmapped",
                                "files": hashes,
                            ],
                        ],
                    ],
                ]
                return StubOSSURLProtocol.StubResponse(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: payload))
            }
            return StubOSSURLProtocol.StubResponse(statusCode: 404)
        }

        let config = OSSConfig(defaults: fx.defaults, secretStore: fx.secretStore)
        config.setBridgeBaseURL(fx.baseURLString)
        XCTAssertTrue(config.setBridgeToken("tok"))

        let puller = OSSEpisodePuller(client: OSSLibraryClient(session: StubOSSURLProtocol.makeSession()))
        let store = LibraryStore(
            defaults: fx.defaults,
            loadLibraryOnInit: true,
            documentsDirectory: fx.rootTemp,
            ossConfig: config,
            ossPuller: puller
        )

        StubOSSURLProtocol.register(scopeHost: fx.bridgeHost) { req in
            if req.url?.path == "/v1/library" {
                let payload: [String: Any] = [
                    "ok": true,
                    "episodes": [
                        [
                            "id": "ep-legacy",
                            "title": "Remote Overwrite",
                            "file": "output.mp3",
                            "media_revision": [
                                "sha256": revSHA,
                                "path": "objects/\(revSHA)",
                                "previous_path": "",
                                "resume_policy": "reset_unmapped",
                                "files": hashes,
                            ],
                        ],
                    ],
                ]
                return StubOSSURLProtocol.StubResponse(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: payload))
            }
            if req.url?.path == "/v1/signed-get",
               let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false),
               let workId = comps.queryItems?.first(where: { $0.name == "work_id" })?.value,
               let name = comps.queryItems?.first(where: { $0.name == "name" })?.value {
                return StubOSSURLProtocol.StubResponse(
                    statusCode: 200,
                    body: try! JSONSerialization.data(withJSONObject: ["ok": true, "url": fx.signedURL(workId: workId, name: name)])
                )
            }
            return StubOSSURLProtocol.StubResponse(statusCode: 404)
        }
        StubOSSURLProtocol.register(scopeHost: fx.ossHost, pathPrefix: fx.ossPathPrefix) { req in
            let filename = req.url?.lastPathComponent ?? ""
            if let body = newFiles[filename] {
                return StubOSSURLProtocol.StubResponse(statusCode: 200, body: body)
            }
            return StubOSSURLProtocol.StubResponse(statusCode: 404)
        }

        let catalog = try await puller.fetchCatalog(baseURL: URL(string: fx.baseURLString)!, token: "tok")
        let item = try XCTUnwrap(catalog.first { $0.id == "ep-legacy" })
        let package = try await puller.pullEpisode(item: item, baseURL: URL(string: fx.baseURLString)!, token: "tok")
        defer { try? FileManager.default.removeItem(at: package.cleanupRoot) }

        let committed = try store.commitOSSPulledEpisode(package)
        XCTAssertFalse(committed)

        let ep = try XCTUnwrap(store.episodes.first { $0.id == "ep-legacy" })
        XCTAssertEqual(ep.title, "Legacy Local Title")
        XCTAssertEqual(try Data(contentsOf: legacyDir.appendingPathComponent("output.mp3")), legacyAudio)
        let skipDiag = fx.rootTemp.appendingPathComponent(".library-activation-oss-pull-update-skipped.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: skipDiag.path))
    }

    // 18. 404 冷却 300 秒后可重试，401 锁死 fingerprint
    func testCatalogMissing404CooldownRetriesAfter300sWhile401StaysLocked() async throws {
        final class Clock: @unchecked Sendable {
            var current = Date(timeIntervalSince1970: 1_700_000_000)
        }

        // 404 catalog_missing -> 300s 后重试成功
        do {
            let fx = try makeFixture()
            defer { fx.cleanup() }
            let clock = Clock()
            var return404 = true

            StubOSSURLProtocol.register(scopeHost: fx.bridgeHost) { req in
                if req.url?.path == "/v1/library" {
                    if return404 {
                        return StubOSSURLProtocol.StubResponse(
                            statusCode: 404,
                            body: Data("{\"ok\":false,\"error\":\"catalog_missing\"}".utf8)
                        )
                    }
                    let payload: [String: Any] = [
                        "ok": true,
                        "episodes": [["id": "ep-after-404", "title": "Recovered", "file": "output.mp3"]],
                    ]
                    return StubOSSURLProtocol.StubResponse(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: payload))
                }
                if req.url?.path == "/v1/signed-get",
                   let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false),
                   let workId = comps.queryItems?.first(where: { $0.name == "work_id" })?.value,
                   let name = comps.queryItems?.first(where: { $0.name == "name" })?.value {
                    return StubOSSURLProtocol.StubResponse(
                        statusCode: 200,
                        body: try! JSONSerialization.data(withJSONObject: ["ok": true, "url": fx.signedURL(workId: workId, name: name)])
                    )
                }
                return StubOSSURLProtocol.StubResponse(statusCode: 404)
            }
            StubOSSURLProtocol.register(scopeHost: fx.ossHost, pathPrefix: fx.ossPathPrefix) { req in
                if req.url?.path.hasSuffix("/ep-after-404/output.mp3") == true {
                    return StubOSSURLProtocol.StubResponse(statusCode: 200, headers: ["Content-Type": "audio/mpeg"], body: Data("audio".utf8))
                }
                return StubOSSURLProtocol.StubResponse(statusCode: 404)
            }

            let config = OSSConfig(defaults: fx.defaults, secretStore: fx.secretStore)
            config.setBridgeBaseURL(fx.baseURLString)
            XCTAssertTrue(config.setBridgeToken("tok"))

            let puller = OSSEpisodePuller(
                client: OSSLibraryClient(session: StubOSSURLProtocol.makeSession()),
                failureCooldown: 300,
                now: { clock.current }
            )
            let store = LibraryStore(
                defaults: fx.defaults,
                loadLibraryOnInit: true,
                documentsDirectory: fx.rootTemp,
                ossConfig: config,
                ossPuller: puller
            )

            store.refreshLocalLibraryOnActivation()
            await store.waitForOSSPull()
            XCTAssertEqual(StubOSSURLProtocol.requests(for: fx.bridgeHost).count, 1)

            // 299 秒时仍在冷却中
            clock.current = clock.current.addingTimeInterval(299)
            store.refreshLocalLibraryOnActivation()
            await store.waitForOSSPull()
            XCTAssertEqual(StubOSSURLProtocol.requests(for: fx.bridgeHost).count, 1)

            // 前进到 301 秒后重试成功
            return404 = false
            clock.current = clock.current.addingTimeInterval(2)
            store.refreshLocalLibraryOnActivation()
            await store.waitForOSSPull()
            XCTAssertNotNil(store.episodes.first { $0.id == "ep-after-404" })
        }

        // 401 -> 即使推进 301 秒仍锁死 fingerprint
        do {
            let fx = try makeFixture()
            defer { fx.cleanup() }
            let clock = Clock()

            StubOSSURLProtocol.register(scopeHost: fx.bridgeHost) { _ in
                StubOSSURLProtocol.StubResponse(statusCode: 401, body: Data())
            }

            let config = OSSConfig(defaults: fx.defaults, secretStore: fx.secretStore)
            config.setBridgeBaseURL(fx.baseURLString)
            XCTAssertTrue(config.setBridgeToken("tok"))

            let puller = OSSEpisodePuller(
                client: OSSLibraryClient(session: StubOSSURLProtocol.makeSession()),
                failureCooldown: 300,
                now: { clock.current }
            )
            let store = LibraryStore(
                defaults: fx.defaults,
                loadLibraryOnInit: true,
                documentsDirectory: fx.rootTemp,
                ossConfig: config,
                ossPuller: puller
            )

            store.refreshLocalLibraryOnActivation()
            await store.waitForOSSPull()
            XCTAssertEqual(StubOSSURLProtocol.requests(for: fx.bridgeHost).count, 1)

            clock.current = clock.current.addingTimeInterval(301)
            store.refreshLocalLibraryOnActivation()
            await store.waitForOSSPull()
            XCTAssertEqual(StubOSSURLProtocol.requests(for: fx.bridgeHost).count, 1)
        }
    }

    // 19. 封面图像校验：合法 PNG/JPEG 通过，HTML/垃圾字节拒绝
    func testArtworkValidationAcceptsValidImageAndRejectsGarbage() async throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }

        let validPNG = try makeTinyImageData(utType: UTType.png.identifier)
        let validJPEG = try makeTinyImageData(utType: UTType.jpeg.identifier)

        let pngURL = fx.rootTemp.appendingPathComponent("valid.png")
        let jpgURL = fx.rootTemp.appendingPathComponent("valid.jpg")
        let htmlURL = fx.rootTemp.appendingPathComponent("fake.jpg")
        let randomURL = fx.rootTemp.appendingPathComponent("garbage.png")

        try validPNG.write(to: pngURL)
        try validJPEG.write(to: jpgURL)
        try Data("<html>not an image</html>".utf8).write(to: htmlURL)
        try Data([0x00, 0x11, 0x22, 0x33, 0x44, 0x55]).write(to: randomURL)

        XCTAssertTrue(ArtworkImageValidator.isValidImage(at: pngURL))
        XCTAssertTrue(ArtworkImageValidator.isValidImage(at: jpgURL))
        XCTAssertFalse(ArtworkImageValidator.isValidImage(at: htmlURL))
        XCTAssertFalse(ArtworkImageValidator.isValidImage(at: randomURL))

        // 端到端：valid cover.png 保留，HTML cover.jpg 去掉 artwork 字段
        StubOSSURLProtocol.register(scopeHost: fx.bridgeHost) { req in
            if req.url?.path == "/v1/library" {
                let payload: [String: Any] = [
                    "ok": true,
                    "episodes": [
                        [
                            "id": "ep-valid-art",
                            "title": "Valid Art",
                            "artwork": "cover.png",
                            "artwork_kind": "provided",
                            "file": "output.mp3",
                        ],
                        [
                            "id": "ep-html-art",
                            "title": "HTML Art",
                            "artwork": "cover.jpg",
                            "artwork_kind": "provided",
                            "file": "output.mp3",
                        ],
                    ],
                ]
                return StubOSSURLProtocol.StubResponse(statusCode: 200, body: try! JSONSerialization.data(withJSONObject: payload))
            }
            if req.url?.path == "/v1/signed-get",
               let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false),
               let workId = comps.queryItems?.first(where: { $0.name == "work_id" })?.value,
               let name = comps.queryItems?.first(where: { $0.name == "name" })?.value {
                return StubOSSURLProtocol.StubResponse(
                    statusCode: 200,
                    body: try! JSONSerialization.data(withJSONObject: ["ok": true, "url": fx.signedURL(workId: workId, name: name)])
                )
            }
            return StubOSSURLProtocol.StubResponse(statusCode: 404)
        }
        StubOSSURLProtocol.register(scopeHost: fx.ossHost, pathPrefix: fx.ossPathPrefix) { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/output.mp3") {
                return StubOSSURLProtocol.StubResponse(statusCode: 200, headers: ["Content-Type": "audio/mpeg"], body: Data("audio-bytes".utf8))
            }
            if path.hasSuffix("/ep-valid-art/cover.png") {
                return StubOSSURLProtocol.StubResponse(statusCode: 200, headers: ["Content-Type": "image/png"], body: validPNG)
            }
            if path.hasSuffix("/ep-html-art/cover.jpg") {
                return StubOSSURLProtocol.StubResponse(statusCode: 200, headers: ["Content-Type": "text/html"], body: Data("<html>login</html>".utf8))
            }
            return StubOSSURLProtocol.StubResponse(statusCode: 404)
        }

        let config = OSSConfig(defaults: fx.defaults, secretStore: fx.secretStore)
        config.setBridgeBaseURL(fx.baseURLString)
        XCTAssertTrue(config.setBridgeToken("tok"))

        let store = LibraryStore(
            defaults: fx.defaults,
            loadLibraryOnInit: true,
            documentsDirectory: fx.rootTemp,
            ossConfig: config,
            ossPuller: OSSEpisodePuller(client: OSSLibraryClient(session: StubOSSURLProtocol.makeSession()))
        )

        store.refreshLocalLibraryOnActivation()
        await store.waitForOSSPull()

        let validEp = try XCTUnwrap(store.episodes.first { $0.id == "ep-valid-art" })
        XCTAssertEqual(validEp.artworkFile, "cover.png")

        let htmlEp = try XCTUnwrap(store.episodes.first { $0.id == "ep-html-art" })
        XCTAssertNil(htmlEp.artworkFile)
        XCTAssertTrue(htmlEp.isPlayableNow)
    }

    private func makeTinyImageData(utType: String) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(
            data: nil,
            width: 2,
            height: 2,
            bitsPerComponent: 8,
            bytesPerRow: 8,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw XCTSkip("CGContext unavailable")
        }
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        guard let cgImage = context.makeImage() else {
            throw XCTSkip("CGImage unavailable")
        }
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, utType as CFString, 1, nil) else {
            throw XCTSkip("CGImageDestination unavailable")
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return mutableData as Data
    }
}
