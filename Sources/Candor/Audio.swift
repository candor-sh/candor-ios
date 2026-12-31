import AVFoundation
import UIKit

struct WAV {
    static let rate = 16_000
    static let seconds = 120
    static let maxBytes = seconds * rate * 2

    static func encode(_ pcm: Data) -> Data {
        let count = min(pcm.count, maxBytes) & ~1
        var result = Data()
        func integer<T: FixedWidthInteger>(_ number: T) {
            withUnsafeBytes(of: number.littleEndian) { result.append(contentsOf: $0) }
        }
        result.append(contentsOf: "RIFF".utf8)
        integer(UInt32(count + 36))
        result.append(contentsOf: "WAVEfmt ".utf8)
        integer(UInt32(16))
        integer(UInt16(1))
        integer(UInt16(1))
        integer(UInt32(rate))
        integer(UInt32(rate * 2))
        integer(UInt16(2))
        integer(UInt16(16))
        result.append(contentsOf: "data".utf8)
        integer(UInt32(count))
        result.append(pcm.prefix(count))
        return result
    }
}

// One instance per tap. All session operations and sample delivery run on the same queue.
// The host may lend its configured input, otherwise use an isolated session.
final class Recording: NSObject, AudioCapture, AVCaptureAudioDataOutputSampleBufferDelegate {
    enum Event {
        case started
        case level(Double, Double)
        case finished(Data?, String?)
    }

    private let queue = DispatchQueue(label: "sh.candor.capture", qos: .userInitiated)
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private var observers = [NSObjectProtocol]()
    private var converter = VoiceConverter()
    private var pcm = Data()
    private var ended = false
    private var lastUpdate = 0
    private let event: @MainActor (Event) -> Void

    init(event: @escaping @MainActor (Event) -> Void) {
        self.event = event
    }

    private func emit(_ value: Event) {
        DispatchQueue.main.async { [event] in event(value) }
    }

    static func configure(_ session: AVCaptureSession, route: AudioPolicy.Route) {
        session.automaticallyConfiguresApplicationAudioSession = false
        session.usesApplicationAudioSession = route == .shared
    }

    func start(route: AudioPolicy.Route) {
        queue.async { [self] in
            guard !ended else { return }
            // iOS exposes a single microphone capture device. Never opt into HFP.
            let microphone: AVCaptureDevice.DeviceType
            if #available(iOS 17, *) { microphone = .microphone }
            else { microphone = .builtInMicrophone }
            guard let device = AVCaptureDevice.default(microphone, for: .audio, position: .unspecified),
                  let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input) else { finish(); return }
            Self.configure(session, route: route)
            session.addInput(input)
            guard session.canAddOutput(output) else { finish(); return }
            output.setSampleBufferDelegate(self, queue: queue)
            session.addOutput(output)
            observeChanges(route: route)
            session.startRunning()
            guard session.isRunning, !session.isInterrupted else { finish(); return }
            emit(.started)
            queue.asyncAfter(deadline: .now() + .seconds(WAV.seconds)) { [weak self] in self?.finish() }
            queue.asyncAfter(deadline: .now() + 3) { [weak self] in
                if self?.pcm.isEmpty == true { self?.finish() }
            }
        }
    }

    private func observeChanges(route: AudioPolicy.Route) {
        let names: [Notification.Name] = [
            .AVCaptureSessionWasInterrupted, .AVCaptureSessionRuntimeError, .AVCaptureSessionDidStartRunning,
            AVAudioSession.interruptionNotification, AVAudioSession.routeChangeNotification,
            AVAudioSession.mediaServicesWereResetNotification, UIApplication.didEnterBackgroundNotification
        ]
        for name in names {
            let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) {
                [weak self] note in
                guard let self else { return }
                if name == .AVCaptureSessionDidStartRunning {
                    guard note.object as? AVCaptureSession !== self.session else { return }
                }
                if name == .AVCaptureSessionWasInterrupted || name == .AVCaptureSessionRuntimeError {
                    guard note.object as? AVCaptureSession === self.session else { return }
                }
                // The isolated session can interrupt the host player at startup. Only
                // AVCaptureSession knows when that private recording is interrupted.
                if name == AVAudioSession.interruptionNotification {
                    guard route == .shared,
                          note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ==
                            AVAudioSession.InterruptionType.began.rawValue else { return }
                }
                if name == AVAudioSession.routeChangeNotification, route == .isolated {
                    let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                        .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
                    guard reason == .newDeviceAvailable || reason == .oldDeviceUnavailable else { return }
                }
                self.stop(interrupted: true)
            }
            observers.append(token)
        }
    }

    func stop(interrupted: Bool = false) {
        queue.async { self.finish(interrupted: interrupted) }
    }

    private func finish(interrupted: Bool = false) {
        guard !ended else { return }
        ended = true
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        output.setSampleBufferDelegate(nil, queue: nil)
        if session.isRunning || session.isInterrupted { session.stopRunning() }
        // Release the device before telling the host it can resume its own capture.
        session.inputs.forEach { session.removeInput($0) }
        if pcm.isEmpty {
            emit(.finished(nil, "We couldn’t record audio. Try again or type instead."))
        } else {
            emit(.finished(WAV.encode(pcm), interrupted ? "Recording stopped. We kept what we heard." : nil))
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard !ended else { return }
        guard let converted = converter.convert(sample), let channel = converted.int16ChannelData?[0] else {
            finish(interrupted: true)
            return
        }
        let frames = UnsafeBufferPointer(start: channel, count: Int(converted.frameLength))
        pcm.append(contentsOf: UnsafeRawBufferPointer(frames))
        if pcm.count >= WAV.maxBytes { finish(); return }
        if pcm.count - lastUpdate >= WAV.rate / 5 {
            lastUpdate = pcm.count
            let peak = frames.reduce(0) { max($0, abs(Int($1))) }
            emit(.level(Double(pcm.count) / Double(WAV.rate * 2), sqrt(Double(peak) / 32768)))
        }
    }
}

// Keep converter state between buffers so resampling stays continuous.
struct VoiceConverter {
    private var converter: AVAudioConverter?

    mutating func convert(_ sample: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let description = sample.formatDescription,
              let stream = description.audioStreamBasicDescription,
              stream.mFormatID == kAudioFormatLinearPCM, (8000...192000).contains(stream.mSampleRate),
              (1...8).contains(stream.mChannelsPerFrame), (1...192000).contains(sample.numSamples),
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(WAV.rate),
                                         channels: 1, interleaved: false) else { return nil }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        let count = AVAudioFrameCount(sample.numSamples)
        if converter == nil { converter = AVAudioConverter(from: format, to: target) }
        guard let converter, converter.inputFormat == format,
              let source = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
              let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: count * 2 + 128) else {
            return nil
        }
        // AVAudioConverter can ask for less than one device buffer. Feed every
        // requested slice or the end of each buffer is silently dropped.
        var offset = 0
        var copyFailed = false
        let status = converter.convert(to: converted, error: nil) { requested, state in
            let length = min(Int(requested), sample.numSamples - offset)
            guard length > 0 else { state.pointee = .noDataNow; return nil }
            source.frameLength = AVAudioFrameCount(length)
            do {
                try sample.copyPCMData(fromRange: offset..<(offset + length), into: source.mutableAudioBufferList)
            } catch {
                copyFailed = true
                state.pointee = .noDataNow
                return nil
            }
            offset += length
            state.pointee = .haveData
            return source
        }
        return status == .error || copyFailed ? nil : converted
    }
}
