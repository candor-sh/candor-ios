import AVFoundation
import XCTest
@testable import Candor

final class MediaTests: XCTestCase {
    func testWAVHeaderSamplesAndLimit() {
        let pcm = Data([0, 128, 255, 127])
        let data = WAV.encode(pcm)
        var expected = Data("RIFF".utf8)
        expected.append(contentsOf: [40, 0, 0, 0])
        expected.append(Data("WAVEfmt ".utf8))
        expected.append(contentsOf: [16, 0, 0, 0, 1, 0, 1, 0, 128, 62, 0, 0, 0, 125, 0, 0, 2, 0, 16, 0])
        expected.append(Data("data".utf8))
        expected.append(contentsOf: [4, 0, 0, 0])
        expected.append(pcm)
        XCTAssertEqual(data, expected)
        let long = WAV.encode(Data(repeating: 3, count: 121 * 16000 * 2))
        XCTAssertEqual(long.count, 44 + 120 * 16000 * 2)
        XCTAssertEqual(long.subdata(in: 40..<44), Data([0, 152, 58, 0]))
        XCTAssertEqual(WAV.seconds, 120)
    }

    func testDeviceRateSamplesConvertedContinuouslyToMono() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000,
                                                 channels: 2, interleaved: true))
        let source = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
        source.frameLength = 4800
        let channel = try XCTUnwrap(source.int16ChannelData?[0])
        for index in 0..<9600 { channel[index] = 8000 }
        var sample: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil,
            refcon: nil, formatDescription: format.formatDescription, sampleCount: 4800,
            presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &sample
        )
        XCTAssertEqual(status, noErr)
        let buffer = try XCTUnwrap(sample)
        XCTAssertEqual(CMSampleBufferSetDataBufferFromAudioBufferList(buffer, blockBufferAllocator: nil,
                       blockBufferMemoryAllocator: nil, flags: 0, bufferList: source.audioBufferList), noErr)
        XCTAssertEqual(CMSampleBufferSetDataReady(buffer), noErr)
        var converter = VoiceConverter()
        var frames = 0
        for _ in 0..<10 {
            let result = try XCTUnwrap(converter.convert(buffer))
            XCTAssertEqual(result.format.channelCount, 1)
            XCTAssertEqual(result.format.sampleRate, 16_000)
            XCTAssertEqual(result.format.commonFormat, .pcmFormatInt16)
            XCTAssertGreaterThan(result.frameLength, 100)
            XCTAssertGreaterThan(result.int16ChannelData?[0][100] ?? 0, 7000)
            frames += Int(result.frameLength)
        }
        XCTAssertEqual(frames, 16_000, accuracy: 64)
    }

    func testAutomaticModeOnlyBlocksLiveRecordingWithoutHandoff() {
        for category: AVAudioSession.Category in [.soloAmbient, .ambient, .playback] {
            for inputs: [AVAudioSession.Port] in [[], [.headsetMic], [.builtInMic]] {
                let policy = AudioPolicy(category: category, inputs: inputs)
                XCTAssertEqual(policy.route(mode: .automatic, handoff: false), .isolated)
                XCTAssertEqual(policy.route(mode: .automatic, handoff: true), .isolated)
            }
        }
        for category: AVAudioSession.Category in [.playAndRecord, .record, .multiRoute] {
            let idle = AudioPolicy(category: category, inputs: [])
            XCTAssertEqual(idle.route(mode: .automatic, handoff: false), .isolated)
            let live = AudioPolicy(category: category, inputs: [.builtInMic])
            XCTAssertNil(live.route(mode: .automatic, handoff: false))
            XCTAssertEqual(live.route(mode: .automatic, handoff: true), .isolated)
        }
    }

    @MainActor
    func testFloatingButtonClearsTabBarAndHonorsCustomInset() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        let bar = UITabBar(frame: CGRect(x: 0, y: 730, width: 390, height: 70))
        window.addSubview(bar)
        XCTAssertNil(ButtonPlacement.findBar(in: window))
        window.isHidden = false
        defer { window.isHidden = true }
        XCTAssertTrue(ButtonPlacement.findBar(in: window) === bar)
        XCTAssertEqual(Candor.buttonBottomInset, 20)
        XCTAssertEqual(ButtonPlacement.inset(in: window, bar: bar, minimum: 20), 82 - window.safeAreaInsets.bottom)
        XCTAssertEqual(ButtonPlacement.inset(in: window, bar: bar, minimum: 130), 130)
        bar.isHidden = true
        XCTAssertEqual(ButtonPlacement.inset(in: window, bar: bar, minimum: 20), 20)
        bar.isHidden = false
        bar.frame.origin.y = 820
        XCTAssertEqual(ButtonPlacement.inset(in: window, bar: bar, minimum: 20), 20)
    }

    func testHardwareModel() {
        #if targetEnvironment(simulator)
        XCTAssertEqual(Hardware.identifier, ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"])
        #else
        XCTAssertTrue(Hardware.identifier.contains(","))
        #endif
    }

    @MainActor
    func testPrivateViewsPasswordAndButtonAreExcludedAndRestored() throws {
        try checkMasks(window: UIWindow(frame: CGRect(x: 0, y: 0, width: 1000, height: 2400)))
        let failed = FailedSnapshotWindow(frame: CGRect(x: 0, y: 0, width: 1000, height: 2400))
        try checkMasks(window: failed)
        XCTAssertTrue(failed.attempted)
    }

    @MainActor
    private func checkMasks(window: UIWindow) throws {
        window.backgroundColor = .white
        window.isHidden = false
        defer { window.isHidden = true }
        let secret = UIView()
        secret.candorPrivate = true
        let password = UITextField()
        password.isSecureTextEntry = true
        let button = UIButton()
        for (i, view) in [secret, password, button].enumerated() {
            view.frame = CGRect(x: 0, y: 100 * i, width: 100, height: 100)
            view.backgroundColor = .red
            window.addSubview(view)
        }
        let shot = try XCTUnwrap(Screenshot.capture(window, excluding: button))
        let cg = try XCTUnwrap(shot.cgImage)
        XCTAssertLessThanOrEqual(cg.height, 2000)
        for (i, view) in [secret, password, button].enumerated() {
            XCTAssertFalse(view.layer.isHidden)
            let pixel = try XCTUnwrap(cg.cropping(to: CGRect(x: 30, y: CGFloat(50 + 100 * i) * shot.scale,
                                                              width: 1, height: 1)))
            var bytes = [UInt8](repeating: 0, count: 4)
            let context = try XCTUnwrap(CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8,
                                                   bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            XCTAssertEqual(bytes[0], bytes[1])
            XCTAssertEqual(bytes[0], i == 2 ? 255 : 82, accuracy: 2)
        }
        XCTAssertLessThanOrEqual(try Screenshot.jpeg(shot, marks: []).count, 4 * 1024 * 1024)
    }

    @MainActor
    func testScreenshotHasNoBlackEdge() throws {
        // Sizes in points of real iPhones, whose scaled width isn't a whole number.
        for size in [CGSize(width: 402, height: 874), CGSize(width: 440, height: 956), CGSize(width: 375, height: 667)] {
            let window = UIWindow(frame: CGRect(origin: .zero, size: size))
            window.backgroundColor = .white
            window.isHidden = false
            defer { window.isHidden = true }
            let shot = try XCTUnwrap(Screenshot.capture(window, excluding: nil))
            for image in [shot, try XCTUnwrap(UIImage(data: Screenshot.jpeg(shot, marks: [])))] {
                let cg = try XCTUnwrap(image.cgImage)
                for corner in [CGPoint(x: cg.width - 1, y: cg.height / 2), CGPoint(x: cg.width / 2, y: cg.height - 1)] {
                    let pixel = try XCTUnwrap(cg.cropping(to: CGRect(origin: corner, size: CGSize(width: 1, height: 1))))
                    var bytes = [UInt8](repeating: 0, count: 4)
                    let context = try XCTUnwrap(CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8,
                                                           bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                    XCTAssertGreaterThan(bytes[0], 250, "\(size) at \(corner)")
                }
            }
        }
    }

    func testAppScreenshotIsShrunkAndNeverBlocks() async {
        let big = UIGraphicsImageRenderer(size: CGSize(width: 3000, height: 1000)).image { _ in }
        let fitted = await Screenshot.from { big }
        XCTAssertEqual(fitted.map { max($0.size.width, $0.size.height) * $0.scale }, 1999)
        let none = await Screenshot.from { nil }
        XCTAssertNil(none)
        let late = await Screenshot.from({ await withCheckedContinuation { _ in } }, timeout: .milliseconds(50))
        XCTAssertNil(late)
    }

    func testAnnotationsNormalizeAndClamp() throws {
        let size = CGSize(width: 200, height: 400)
        let points = [Annotation.Point(CGPoint(x: 220, y: -20), in: size),
                      Annotation.Point(CGPoint(x: 50, y: 200), in: size)]
        let box = try XCTUnwrap(Annotation(tool: .box, number: 1, points: points))
        XCTAssertEqual(box.x, 0.25)
        XCTAssertEqual(box.y, 0)
        XCTAssertEqual(box.w, 0.75)
        XCTAssertEqual(box.h, 0.5)
    }
}

private final class FailedSnapshotWindow: UIWindow {
    var attempted = false
    override func drawHierarchy(in rect: CGRect, afterScreenUpdates afterUpdates: Bool) -> Bool {
        attempted = true
        UIColor.red.setFill()
        UIRectFill(rect)
        return false
    }
}
