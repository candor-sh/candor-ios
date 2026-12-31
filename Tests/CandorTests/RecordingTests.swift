import AVFoundation
import XCTest
@testable import Candor

private final class FakeCapture: AudioCapture {
    var route: AudioPolicy.Route?
    var stops: [Bool] = []
    var event: RecordingAttempt.Sink?

    func start(route: AudioPolicy.Route) { self.route = route }
    func stop(interrupted: Bool) { stops.append(interrupted) }
}

@MainActor
final class RecordingTests: XCTestCase {
    private let builtInMic = AudioPolicy(category: .playAndRecord, inputs: [.builtInMic])

    private func reset() {
        Candor.audioSession = .automatic
        Candor.willStartRecording = nil
        Candor.didFinishRecording = nil
    }

    func testHooksAcrossStopCancelDismissLimitInterruptionAndFailure() async {
        defer { reset() }
        enum Exit: CaseIterable { case stop, cancel, dismiss, limit, interruption, failed }
        for reason in Exit.allCases {
            var log = [String]()
            Candor.audioSession = .hostManaged
            Candor.willStartRecording = {
                log.append("pause")
                await Task.yield()
                log.append("released")
            }
            Candor.didFinishRecording = {
                XCTAssertTrue(Thread.isMainThread)
                log.append("resume")
            }
            var kept: Data?
            let fake = FakeCapture()
            let attempt = RecordingAttempt { event in
                if case .finished(let data, _) = event { kept = data; log.append("finished") }
            }
            XCTAssertTrue(log.isEmpty)
            await attempt.start(policy: { self.builtInMic }) { sink in
                log.append("create")
                fake.event = sink
                return fake
            }
            XCTAssertEqual(log, ["pause", "released", "create"])
            XCTAssertEqual(fake.route, .shared)
            if reason != .failed { fake.event?(.started) }
            switch reason {
            case .stop: attempt.stop()
            case .cancel: attempt.stop(cancel: true)
            case .dismiss: attempt.stop(interrupted: true)
            case .limit, .interruption, .failed: break // Capture ends independently.
            }
            XCTAssertEqual(fake.stops, reason == .dismiss ? [true] : [.cancel, .stop].contains(reason) ? [false] : [])
            XCTAssertFalse(log.contains("resume"))
            let sample = reason == .failed ? nil : Data([1, 2])
            fake.event?(.finished(sample, nil))
            fake.event?(.finished(nil, nil))
            attempt.stop()
            XCTAssertEqual(kept, reason == .cancel ? nil : sample)
            XCTAssertEqual(log, ["pause", "released", "create", "resume", "finished"])
        }
    }

    func testDismissWhileHandoffSuspendedAndThrowingHandoff() async {
        defer { reset() }
        var resumes = 0
        Candor.didFinishRecording = { resumes += 1 }
        var release: CheckedContinuation<Void, Never>?
        Candor.willStartRecording = { await withCheckedContinuation { release = $0 } }
        let attempt = RecordingAttempt { _ in }
        let task = Task {
            await attempt.start(policy: { self.builtInMic }) { _ in XCTFail("Capture after dismissal"); return FakeCapture() }
        }
        while release == nil { await Task.yield() }
        attempt.stop(interrupted: true)
        XCTAssertEqual(resumes, 0)
        release?.resume()
        await task.value
        XCTAssertEqual(resumes, 1)
        Candor.willStartRecording = { throw CancellationError() }
        let failed = RecordingAttempt { _ in }
        await failed.start(policy: { self.builtInMic }) { _ in XCTFail("Capture after throw"); return FakeCapture() }
        XCTAssertEqual(resumes, 2)
    }

    func testPlaybackHookStillStartsIsolatedCapture() async {
        defer { reset() }
        let fake = FakeCapture()
        var prepared = false
        Candor.willStartRecording = { prepared = true }
        let attempt = RecordingAttempt { _ in }
        await attempt.start(policy: { AudioPolicy(category: .playback, inputs: []) }) { sink in
            XCTAssertTrue(prepared)
            fake.event = sink
            return fake
        }
        XCTAssertEqual(fake.route, .isolated)
        fake.event?(.finished(nil, nil))
    }

    func testHookChoosesTheModeForEachRecording() async {
        defer { reset() }
        for (mode, route) in [(Candor.AudioSessionMode.hostManaged, AudioPolicy.Route.shared), (.automatic, .isolated)] {
            Candor.audioSession = mode == .hostManaged ? .automatic : .hostManaged
            Candor.willStartRecording = { Candor.audioSession = mode }
            let fake = FakeCapture()
            let attempt = RecordingAttempt { _ in }
            await attempt.start(policy: { self.builtInMic }) { sink in
                fake.event = sink
                return fake
            }
            XCTAssertEqual(fake.route, route)
            fake.event?(.finished(nil, nil))
        }
    }

    func testHostManagedRefusalDoesNotBlameTheApp() async {
        defer { reset() }
        Candor.audioSession = .hostManaged
        Candor.willStartRecording = {}
        var message: String?
        let attempt = RecordingAttempt { if case .finished(_, let text) = $0 { message = text } }
        await attempt.start(policy: { AudioPolicy(category: .soloAmbient, inputs: []) }) { _ in
            XCTFail("Capture without a recording session")
            return FakeCapture()
        }
        XCTAssertEqual(message, "Recording isn’t available right now. You can type instead.")
    }

    func testHandoffBorrowsBuiltInInputWithoutChangingHostSettings() {
        XCTAssertNil(builtInMic.route(mode: .automatic, handoff: false))
        XCTAssertEqual(builtInMic.route(mode: .automatic, handoff: true), .isolated)
        XCTAssertEqual(builtInMic.route(mode: .hostManaged, handoff: true), .shared)
        XCTAssertNil(builtInMic.route(mode: .hostManaged, handoff: false))
        let headset = AudioPolicy(category: .playAndRecord, inputs: [.bluetoothHFP])
        XCTAssertNil(headset.route(mode: .hostManaged, handoff: true))
        let app = AVAudioSession.sharedInstance()
        func snapshot() -> [String] {
            [app.category.rawValue, app.mode.rawValue, String(app.categoryOptions.rawValue),
             String(app.preferredSampleRate), String(app.preferredIOBufferDuration),
             app.preferredInput?.uid ?? "", app.inputDataSource?.dataSourceName ?? "",
             app.inputDataSource?.preferredPolarPattern?.rawValue ?? "", String(app.preferredInputOrientation.rawValue)]
        }
        let before = snapshot()
        for route: AudioPolicy.Route in [.shared, .isolated] {
            let session = AVCaptureSession()
            Recording.configure(session, route: route)
            XCTAssertEqual(session.usesApplicationAudioSession, route == .shared)
            XCTAssertFalse(session.automaticallyConfiguresApplicationAudioSession)
            XCTAssertEqual(snapshot(), before)
        }
    }
}
