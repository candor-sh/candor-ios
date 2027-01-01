import XCTest
@testable import Candor

private final class Stub: URLProtocol {
    static var responses: [(Int, String)] = []
    static var requests: [URLRequest] = []
    static var bodies: [Data] = []
    static var hangs = false
    static var stops = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requests.append(request)
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                data.append(contentsOf: buffer.prefix(n))
            }
        }
        Self.bodies.append(data)
        if Self.hangs { return }
        guard !Self.responses.isEmpty, let url = request.url else {
            XCTFail("Unexpected request")
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (status, json) = Self.responses.removeFirst()
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { if Self.hangs { Self.stops += 1 } }
}

@MainActor
final class APITests: XCTestCase {
    private let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private let empty = #"{"reports":[]}"#
    private let rejected = #"{"error":"Please sign in again. [Keep this](verbatim)"}"#
    private let receipt = #"{"report":{"id":"a","title":"Slow","body":"Very slow","kind":"bug","status":"received","createdAt":"2026-10-15T12:00:00.000Z"}}"#

    private func api(_ provider: API.Provider? = nil) throws -> API {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Stub.self]
        return try XCTUnwrap(API(project: "proj_example", apiUrl: "https://example.invalid/",
                                 provider: provider, configuration: configuration,
                                 directory: directory))
    }

    override func tearDown() {
        for request in Stub.requests {
            let raw = request.value(forHTTPHeaderField: "X-Candor-Device") ?? ""
            XCTAssertNotNil(UUID(uuidString: raw))
            XCTAssertEqual(raw.split(separator: "-").dropFirst(2).first?.first, "4")
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Candor-Guest"))
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization") == nil ||
                          request.value(forHTTPHeaderField: "X-Candor-User") == nil)
        }
        Stub.responses = []
        Stub.requests = []
        Stub.bodies = []
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    func testDeviceStableAcrossClientsAndAnonymousNeverRefreshes() async throws {
        Stub.responses = [(200, empty), (401, rejected)]
        _ = try await api().reports()
        do { _ = try await api().reports(); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "Please sign in again. [Keep this](verbatim)") }
        let device = try XCTUnwrap(Stub.requests.first?.value(forHTTPHeaderField: "X-Candor-Device"))
        XCTAssertNotNil(UUID(uuidString: device))
        XCTAssertEqual(Stub.requests.count, 2)
        for request in Stub.requests {
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Candor-Device"), device)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.timeoutInterval, 20)
            XCTAssertEqual(request.url?.absoluteString, "https://example.invalid/api/ingest/proj_example/feedback")
        }
    }

    func testRefreshOnceAndCacheReplacement() async throws {
        var count = 0
        let client = try api { count += 1; return "user-\(count)" }
        Stub.responses = [(401, rejected), (200, empty), (200, empty)]
        _ = try await client.reports()
        _ = try await client.reports()
        XCTAssertEqual(count, 2)
        XCTAssertEqual(Stub.requests.map { $0.value(forHTTPHeaderField: "Authorization") },
                       ["Bearer user-1", "Bearer user-2", "Bearer user-2"])
        XCTAssertEqual(Set(Stub.requests.compactMap { $0.value(forHTTPHeaderField: "X-Candor-Device") }).count, 1)
    }

    func testSecond401StopsAndMalformedTokenDoesNotBecomeAnonymous() async throws {
        Stub.responses = [(401, rejected), (401, rejected)]
        do { _ = try await api { "invalid" }.reports(); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "Please sign in again. [Keep this](verbatim)") }
        do { _ = try await api { "" }.reports(); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "Please sign in to send feedback.") }
        XCTAssertEqual(Stub.requests.count, 2)
    }

    func testChangingYourMindStopsTheUpload() async throws {
        defer { Stub.hangs = false; Stub.stops = 0 }
        for change in [{ $0.removeAudio() }, { $0.discard() }, { $0.close() }] as [@MainActor (Draft) -> Void] {
            Stub.hangs = true
            Stub.stops = 0
            let sent = Stub.requests.count
            let draft = Draft(api: try api(), kind: nil, image: nil, context: [:])
            draft.stage = .edit
            draft.audio = Data([1, 2])
            draft.writeUp()
            for _ in 0..<200 where Stub.requests.count == sent { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(Stub.requests.count, sent + 1)
            change(draft)
            XCTAssertFalse(draft.transcribing)
            for _ in 0..<200 where Stub.stops == 0 { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(Stub.stops, 1)
            XCTAssertNil(draft.writeError)
            XCTAssertNil(draft.transcript)
        }
    }

    func testEveryCloseIsReportedOnceTheRecordingHasStopped() throws {
        let draft = Draft(api: try api(), kind: nil, image: nil, context: [:])
        var closes = [Int]()
        draft.capturing = true
        draft.afterRecording { closes.append(1) }
        draft.afterRecording { closes.append(2) }
        XCTAssertEqual(closes, [])
        draft.recordingEnded()
        XCTAssertEqual(closes, [1, 2])
        draft.recordingEnded()
        draft.afterRecording { closes.append(3) }
        XCTAssertEqual(closes, [1, 2, 3])
    }

    func testAClosedDraftCanStillBeWrittenUp() async throws {
        let draft = Draft(api: try api(), kind: nil, image: nil, context: [:])
        draft.audio = Data([1, 2])
        draft.writeUp()
        draft.close()
        XCTAssertNotNil(draft.audio)
        Stub.responses = [(200, #"{"kind":"idea","title":"T","description":"D","transcript":"d"}"#)]
        draft.writeUp()
        for _ in 0..<200 where draft.transcript == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(draft.title, "T")
        XCTAssertFalse(draft.transcribing)
    }

    func testWriteUp() async throws {
        let wav = WAV.encode(Data([1, 2]))
        Stub.responses = [(200, #"{"kind":"idea","title":"One","description":"Two","transcript":"Three"}"#)]
        let result = try await api().transcribe(wav)
        XCTAssertEqual(result.kind, .idea)
        XCTAssertEqual(result.description, "Two")
        let request = try XCTUnwrap(Stub.requests.first)
        XCTAssertEqual(request.timeoutInterval, 75)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "audio/wav")
        XCTAssertEqual(request.url?.lastPathComponent, "transcribe")
        XCTAssertEqual(Stub.bodies.first, wav)
    }

    func testDraftRetainsAttachmentsAndIDThroughWriteUpFailureRefreshAndManualRetry() async throws {
        let draft = Draft(api: try api { "token" }, kind: .idea, image: nil, context: ["screen": "Library"])
        let audio = WAV.encode(Data([11, 22]))
        draft.stage = .edit
        draft.audio = audio
        draft.body = "My own words"
        Stub.responses = [(422, #"{"error":"No words."}"#), (401, rejected), (503, rejected), (201, receipt)]
        draft.writeUp()
        try await waitUntilIdle(draft)
        XCTAssertEqual(draft.writeError, "No words.")
        draft.send()
        try await waitUntilIdle(draft)
        XCTAssertEqual(draft.sendError, "Please sign in again. [Keep this](verbatim)")
        XCTAssertEqual(draft.body, "My own words")
        XCTAssertEqual(draft.audio, audio)
        XCTAssertEqual(draft.stage, .edit)
        draft.send()
        try await waitUntilIdle(draft)
        XCTAssertEqual(draft.stage, .thanks)
        XCTAssertEqual(Stub.requests.count, 4)
        for request in Stub.requests.dropFirst() {
            XCTAssertEqual(request.timeoutInterval, 120)
            XCTAssertEqual(request.httpMethod, "POST")
        }
        for data in Stub.bodies.dropFirst() {
            let text = String(decoding: data, as: UTF8.self)
            XCTAssertTrue(text.contains(draft.id.uuidString))
            XCTAssertTrue(text.contains(#"name="payload""#))
            XCTAssertTrue(text.contains(#"filename="voice.wav""#))
            XCTAssertTrue(text.contains(#""platform":"ios""#))
            XCTAssertTrue(text.contains(Hardware.identifier))
            XCTAssertTrue(text.contains(#""screen":"Library""#))
            XCTAssertNotNil(data.range(of: audio))
        }
        XCTAssertEqual(Stub.bodies.dropFirst().first, Stub.bodies.dropFirst(2).first)
    }

    private func waitUntilIdle(_ draft: Draft) async throws {
        for _ in 0..<200 where draft.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(draft.busy)
    }

    func testInvalidSetup() {
        XCTAssertNil(API(project: "../bad", apiUrl: "https://example.invalid", provider: nil))
        XCTAssertNil(API(project: "proj_test", apiUrl: "http://example.invalid", provider: nil))
    }

    func testOnlyReadyHTTPSFixes() {
        func fix(_ url: String, status: String = "ready_to_try") -> URL? {
            Report(id: "", kind: .bug, title: "", body: "", status: status, createdAt: "",
                   issueNumber: nil, previewUrl: url).fix
        }
        XCTAssertEqual(fix("https://example.org/fix")?.host, "example.org")
        XCTAssertNil(fix("https://example.org", status: "open"))
        for link in ["http://example.org", "javascript:alert(1)", "https:test", "https:///foo", "file:///"] {
            XCTAssertNil(fix(link))
        }
    }

    private func user(_ request: URLRequest) throws -> [String: String] {
        let header = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Candor-User"))
        XCTAssertNil(header.rangeOfCharacter(from: CharacterSet(charactersIn: "+/=")))
        var raw = header.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while raw.count % 4 != 0 { raw += "=" }
        return try JSONDecoder().decode([String: String].self, from: XCTUnwrap(Data(base64Encoded: raw)))
    }

    private func post(_ client: API) async throws {
        let payload = Payload(clientId: UUID(), kind: .bug, title: "Slow", body: "Very slow",
                              transcript: nil, annotations: [], context: [:])
        _ = try await client.submit(payload, audio: nil, screenshot: nil)
    }

    func testNoStorageOrTokenAtStartThenOpenCreatesUnbackedDevice() throws {
        let client = try api { XCTFail("No anonymous feedback to attach"); return nil }
        XCTAssertNil(client.attachment)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        client.opened()
        let file = directory.appending(path: "device.json")
        XCTAssertEqual(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        let first = try Data(contentsOf: file)
        client.opened()
        XCTAssertEqual(try Data(contentsOf: file), first)
        XCTAssertTrue(Stub.requests.isEmpty)
    }

    func testProfileLimitsUTF8AndMemoryOnly() async throws {
        let client = try api { nil }
        Stub.responses = Array(repeating: (200, empty), count: 4)
        client.identify(id: "")
        client.identify(id: String(repeating: "x", count: 201))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        _ = try await client.reports()
        XCTAssertNil(Stub.requests[0].value(forHTTPHeaderField: "X-Candor-User"))
        let id = String(repeating: "ø", count: 200)
        client.identify(id: id, name: String(repeating: "漢", count: 81), email: String(repeating: "a", count: 255))
        XCTAssertNil(client.attachment)
        _ = try await client.reports()
        XCTAssertEqual(try user(Stub.requests[1]), ["id": id, "name": String(repeating: "漢", count: 80),
                                                     "email": String(repeating: "a", count: 254)])
        client.identify(id: id)
        _ = try await client.reports()
        XCTAssertEqual(try user(Stub.requests[2]), ["id": id])
        _ = try await api().reports()
        XCTAssertNil(Stub.requests[3].value(forHTTPHeaderField: "X-Candor-User"))
        XCTAssertEqual(Set(Stub.requests.compactMap { $0.value(forHTTPHeaderField: "X-Candor-Device") }).count, 1)
    }

    func testTokenWinsAndResetOrAccountSwitchRotatesDeviceAndForgetsCache() async throws {
        var calls = 0
        let client = try api { calls += 1; return calls < 3 ? "token-\(calls)" : nil }
        Stub.responses = Array(repeating: (200, empty), count: 4)
        XCTAssertFalse(client.identify(id: "one"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        _ = try await client.reports()
        XCTAssertFalse(client.identify(id: "one", name: "New name"))
        _ = try await client.reports()
        XCTAssertTrue(client.identify(id: "two"))
        _ = try await client.reports()
        client.reset()
        _ = try await client.reports()
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(Stub.requests.map { $0.value(forHTTPHeaderField: "Authorization") },
                       ["Bearer token-1", "Bearer token-1", "Bearer token-2", nil])
        XCTAssertTrue(Stub.requests.allSatisfy { $0.value(forHTTPHeaderField: "X-Candor-User") == nil })
        let devices = Stub.requests.compactMap { $0.value(forHTTPHeaderField: "X-Candor-Device") }
        XCTAssertEqual(devices[0], devices[1])
        XCTAssertEqual(Set(devices).count, 3)
    }

    func testInvalidIDSignsOutTheCurrentPersonButKeepsAGuestsDevice() async throws {
        let client = try api()
        Stub.responses = Array(repeating: (200, empty), count: 4)
        _ = try await client.reports()
        XCTAssertFalse(client.identify(id: ""))
        _ = try await client.reports()
        client.identify(id: "one")
        _ = try await client.reports()
        XCTAssertTrue(client.identify(id: " "))
        _ = try await client.reports()
        XCTAssertEqual(Stub.requests.map { $0.value(forHTTPHeaderField: "X-Candor-User") != nil },
                       [false, false, true, false])
        let devices = Stub.requests.compactMap { $0.value(forHTTPHeaderField: "X-Candor-Device") }
        XCTAssertEqual(Set(devices.prefix(3)).count, 1)
        XCTAssertNotEqual(devices[2], devices[3])
    }

    func testThrowingProviderNeverSendsAsProfileAndKeepsDraftForRetry() async throws {
        var fail = true
        let client = try api {
            if fail { throw URLError(.notConnectedToInternet) }
            return nil
        }
        client.identify(id: "one")
        let draft = Draft(api: client, kind: nil, image: nil, context: [:])
        draft.stage = .edit
        draft.title = "Slow"
        draft.body = "Very slow"
        draft.send()
        try await waitUntilIdle(draft)
        XCTAssertTrue(Stub.requests.isEmpty)
        XCTAssertNotNil(draft.sendError)
        XCTAssertEqual(draft.body, "Very slow")
        fail = false
        Stub.responses = [(201, receipt)]
        draft.send()
        try await waitUntilIdle(draft)
        XCTAssertEqual(draft.stage, .thanks)
        XCTAssertEqual(try user(Stub.requests[0]), ["id": "one"])
        XCTAssertNil(client.attachment)
    }

    func testSignInCodeShowsExactMessageWithoutRefresh() async throws {
        var count = 0
        Stub.responses = [(401, #"{"code":"sign_in","error":"Please sign in here."}"#)]
        do { _ = try await api { count += 1; return "token" }.reports(); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "Please sign in here.") }
        XCTAssertEqual(count, 1)
        XCTAssertEqual(Stub.requests.count, 1)
    }

    func testAnonymousSubmissionSchedulesOneAttachmentOnIdentifyAndClearsOnSuccess() async throws {
        Stub.responses = [(201, receipt), (200, empty)]
        let client = try api()
        try await post(client)
        XCTAssertNil(client.attachment)
        XCTAssertTrue(DeviceStore(directory: directory).pending)
        client.identify(id: "one")
        client.identify(id: "one")
        await client.attachment?.value
        XCTAssertEqual(Stub.requests.count, 2)
        XCTAssertEqual(Stub.requests.last?.httpMethod, "GET")
        XCTAssertEqual(try user(Stub.requests[1]), ["id": "one"])
        XCTAssertFalse(DeviceStore(directory: directory).pending)
        let next = try api { XCTFail("Already attached"); return "token" }
        next.identify(id: "one")
        XCTAssertNil(next.attachment)
    }

    func testRelaunchWithPendingFlagWaitsForIdentityAndSilentlyRetriesLater() async throws {
        Stub.responses = [(201, receipt), (503, rejected), (200, empty)]
        try await post(api())
        let noToken = try api { nil }
        await noToken.attachment?.value
        let throwing = try api { throw URLError(.timedOut) }
        await throwing.attachment?.value
        XCTAssertEqual(Stub.requests.count, 1)
        let failed = try api { "token" }
        await failed.attachment?.value
        XCTAssertEqual(Stub.requests.count, 2)
        XCTAssertTrue(DeviceStore(directory: directory).pending)
        let signed = try api { "token" }
        await signed.attachment?.value
        XCTAssertEqual(Stub.requests.count, 3)
        XCTAssertEqual(Stub.requests[2].value(forHTTPHeaderField: "Authorization"), "Bearer token")
        XCTAssertFalse(DeviceStore(directory: directory).pending)
    }

    func testFailedPostAndResetDoNotTriggerAttachment() async throws {
        let client = try api()
        Stub.responses = [(503, rejected), (201, receipt)]
        do { try await post(client); XCTFail() } catch {}
        XCTAssertFalse(DeviceStore(directory: directory).pending)
        try await post(client)
        client.reset()
        client.identify(id: "one")
        XCTAssertNil(client.attachment)
        XCTAssertFalse(DeviceStore(directory: directory).pending)
        XCTAssertEqual(Stub.requests.count, 2)
    }

    func testResetWhileLookingUpTokenCannotSendOrCacheOldIdentity() async throws {
        var pending: CheckedContinuation<String?, Never>?
        var calls = 0
        let client = try api {
            calls += 1
            if calls == 1 { return await withCheckedContinuation { pending = $0 } }
            return nil
        }
        client.identify(id: "first")
        let request = Task { try await client.reports() }
        while pending == nil { await Task.yield() }
        client.reset()
        pending?.resume(returning: "prior-token")
        do { _ = try await request.value; XCTFail() } catch is CancellationError {}
        XCTAssertTrue(Stub.requests.isEmpty)
        Stub.responses = [(200, empty)]
        _ = try await client.reports()
        XCTAssertEqual(calls, 2)
        XCTAssertNil(Stub.requests.first?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(Stub.requests.first?.value(forHTTPHeaderField: "X-Candor-User"))
    }

    func testRejectedSignedSubmissionCannotRetryAsAnotherIdentity() async throws {
        var calls = 0
        let client = try api { calls += 1; return calls == 1 ? "first" : nil }
        client.identify(id: "profile")
        Stub.responses = [(401, rejected)]
        do { try await post(client); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "Please sign in again. [Keep this](verbatim)") }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(Stub.requests.count, 1)
        XCTAssertFalse(DeviceStore(directory: directory).pending)
    }

    func testPlainAnonymousLookupWithNilProviderDoesNotSetPending() async throws {
        let client = try api { nil }
        Stub.responses = [(200, empty)]
        _ = try await client.reports()
        XCTAssertNil(Stub.requests.first?.value(forHTTPHeaderField: "X-Candor-User"))
        XCTAssertNil(Stub.requests.first?.value(forHTTPHeaderField: "Authorization"))
        client.identify(id: "one")
        XCTAssertNil(client.attachment)
        XCTAssertFalse(DeviceStore(directory: directory).pending)
    }

    func testPrestartProfileAttachesEarlierSubmissionAndIsAppliedOnlyOnce() async throws {
        Stub.responses = [(201, receipt), (200, empty), (200, empty)]
        try await post(api())
        var startup = StartupIdentity(directory: directory)
        startup.identify(id: "listener", name: "Sam", email: nil)
        let client = try api()
        startup.apply(to: client)
        await client.attachment?.value
        XCTAssertEqual(try user(Stub.requests[1]), ["id": "listener", "name": "Sam"])
        XCTAssertEqual(Stub.requests[0].value(forHTTPHeaderField: "X-Candor-Device"),
                       Stub.requests[1].value(forHTTPHeaderField: "X-Candor-Device"))
        let another = try api()
        startup.apply(to: another)
        _ = try await another.reports()
        XCTAssertNil(Stub.requests[2].value(forHTTPHeaderField: "X-Candor-User"))
    }

    func testPrestartResetAndProfileChangeRotateDevice() async throws {
        var startup = StartupIdentity(directory: directory)
        startup.identify(id: "one", name: nil, email: nil)
        func deviceID() -> UUID {
            var store = DeviceStore(directory: directory)
            return store.ensureID()
        }
        let first = deviceID()
        startup.identify(id: "one", name: "Sam", email: nil)
        XCTAssertEqual(first, deviceID())
        startup.identify(id: "two", name: nil, email: nil)
        let second = deviceID()
        XCTAssertNotEqual(first, second)
        startup.identify(id: "", name: nil, email: nil)
        let third = deviceID()
        XCTAssertNotEqual(second, third)
        startup.identify(id: "", name: nil, email: nil)
        XCTAssertEqual(third, deviceID())
        startup.reset()
        XCTAssertNotEqual(third, deviceID())
        Stub.responses = [(200, empty)]
        let client = try api()
        startup.apply(to: client)
        _ = try await client.reports()
        XCTAssertNil(Stub.requests[0].value(forHTTPHeaderField: "X-Candor-User"))
    }
}
