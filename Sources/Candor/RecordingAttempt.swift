import AVFoundation
import UIKit

// Read-only by design. Neither path needs to mutate the app's session or infer activation.
struct AudioPolicy {
    let category: AVAudioSession.Category
    let inputs: [AVAudioSession.Port]

    static func current() -> Self {
        let audio = AVAudioSession.sharedInstance()
        return Self(category: audio.category, inputs: audio.currentRoute.inputs.map(\.portType))
    }

    enum Route: Equatable { case isolated, shared }

    func route(mode: Candor.AudioSessionMode, handoff: Bool) -> Route? {
        let recordingCategory = [AVAudioSession.Category.playAndRecord, .record, .multiRoute].contains(category)
        if mode == .hostManaged {
            return handoff && recordingCategory && inputs == [.builtInMic] ? .shared : nil
        }
        // Playback and headphones are fine. Only protect a live host microphone.
        return recordingCategory && !inputs.isEmpty && !handoff ? nil : .isolated
    }

    /// What the person sees when there is no route. The developer gets the reason in the console.
    static func unavailable(mode: Candor.AudioSessionMode, handoff: Bool) -> String {
        guard mode == .hostManaged else {
            debugPrint("[Candor] The app is using the microphone. Set Candor.willStartRecording to pause it first.")
            return "The app is using the microphone. You can type instead."
        }
        debugPrint(handoff
            ? "[Candor] .hostManaged needs an active recording category with the built-in microphone as the only input."
            : "[Candor] .hostManaged needs Candor.willStartRecording.")
        return "Recording isn’t available right now. You can type instead."
    }
}

protocol AudioCapture: AnyObject {
    func start(route: AudioPolicy.Route)
    func stop(interrupted: Bool)
}

/// Owns the hook pair until capture has actually stopped, even across sheet dismissal.
/// The callback from a running recorder retains this attempt until its terminal event.
@MainActor
final class RecordingAttempt {
    typealias Sink = @MainActor (Recording.Event) -> Void
    typealias Factory = (@escaping Sink) -> AudioCapture
    private let before: (@MainActor () async throws -> Void)?
    private let after: (@MainActor () -> Void)?
    private let event: Sink
    private var started = false
    private var ended = false
    private var stopping = false
    private var cancelled = false
    private var capture: AudioCapture?

    init(event: @escaping Sink) {
        before = Candor.willStartRecording
        after = Candor.didFinishRecording
        self.event = event
    }

    func start(policy: () -> AudioPolicy = AudioPolicy.current,
               make: Factory = { Recording(event: $0) }) async {
        guard !started else { return }
        started = true
        do { try await before?() } catch {
            complete(nil, "We couldn’t start recording. Try again or type instead.")
            return
        }
        guard !stopping, !Task.isCancelled, Candor.isEnabled,
              UIApplication.shared.applicationState != .background else {
            complete(nil, nil)
            return
        }
        let mode = Candor.audioSession
        guard let route = policy().route(mode: mode, handoff: before != nil) else {
            complete(nil, AudioPolicy.unavailable(mode: mode, handoff: before != nil))
            return
        }
        capture = make { [self] value in
            guard !ended else { return }
            switch value {
            case .finished(let data, let message):
                complete(data, message)
            case .started, .level:
                if !stopping { event(value) }
            }
        }
        capture?.start(route: route)
    }

    func stop(interrupted: Bool = false, cancel: Bool = false) {
        guard !ended, !stopping else { return }
        cancelled = cancel
        stopping = true
        // During an async handoff, wait for the host to release capture before restoring it.
        capture?.stop(interrupted: interrupted)
    }

    private func complete(_ data: Data?, _ message: String?) {
        guard !ended else { return }
        ended = true
        capture = nil
        after?()
        event(.finished(cancelled ? nil : data, cancelled ? nil : message))
    }
}
