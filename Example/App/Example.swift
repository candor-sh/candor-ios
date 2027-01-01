import SwiftUI
import Candor
import WebKit
import AVFoundation

@main
struct Example: App {
    @State private var identified = false
    @State private var passcode = ""
    @State private var closes = 0

    init() {
        let env = ProcessInfo.processInfo.environment
        Candor.start(project: env["CANDOR_PROJECT"] ?? "proj_example",
                     apiUrl: env["CANDOR_API_URL"] ?? "http://127.0.0.1:3004")
        #if DEBUG
        Candor.isEnabled = env["CANDOR_DISABLED"] != "1"
        if let mode = env["CANDOR_TAKE_SCREENSHOT"] { Candor.takeScreenshot = { await ownScreenshot(mode) } }
        if env["CANDOR_PLAYBACK_PROBE"] == "1" { PlaybackProbe.shared.start() }
        #endif
        Candor.context = { ["screen": "Library", "episode": "24"] }
    }

    var body: some Scene {
        WindowGroup {
            TabView {
                library.tabItem { Label("Library", systemImage: "books.vertical") }
                ShowNotes().tabItem { Label("Show notes", systemImage: "doc.text") }
            }
        }
    }

    private var library: some View {
        NavigationStack {
            List {
                #if DEBUG
                if ProcessInfo.processInfo.environment["CANDOR_PLAYBACK_PROBE"] == "1" {
                    PlaybackStatus()
                }
                #endif
                Section("Up next") {
                    Episode(number: 24, title: "The sound of rain", icon: "cloud.rain.fill", color: .indigo)
                    Episode(number: 23, title: "Off the map", icon: "map.fill", color: .teal)
                    Episode(number: 22, title: "Night skies", icon: "moon.stars.fill", color: .purple)
                }
                Section("Private account") {
                    Text("listener@example.com").candorPrivate()
                    SecureField("Passcode", text: $passcode)
                    Button(identified ? "Sign out" : "Identify as listener") {
                        if identified {
                            Candor.reset()
                        } else {
                            Candor.identify(id: "listener-24", name: "Sam", email: "listener@example.com")
                        }
                        identified.toggle()
                    }
                }
                Button("Suggest an idea") { Candor.open(.idea) }
                #if DEBUG
                if ProcessInfo.processInfo.environment["CANDOR_DISABLED"] == "1" {
                    Button("Enable feedback") {
                        Candor.didClose = { closes += 1 }
                        Candor.isEnabled = true
                    }
                    Text("Closed \(closes)")
                }
                if ProcessInfo.processInfo.environment["CANDOR_TAKE_SCREENSHOT"] != nil {
                    Text("Closed \(closes)").onAppear { Candor.didClose = { closes += 1 } }
                }
                #endif
            }.navigationTitle("Library")
            #if DEBUG
            .task {
                guard let style = ProcessInfo.processInfo.environment["CANDOR_APPEARANCE"] else { return }
                for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                    for window in scene.windows { window.overrideUserInterfaceStyle = style == "dark" ? .dark : .light }
                }
            }
            #endif
        }
    }
}

struct Episode: View {
    let number: Int
    let title, icon: String
    let color: Color

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: icon).foregroundStyle(.white)
                .frame(width: 54, height: 54).background(color.gradient, in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text("Episode \(number)").font(.subheadline).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 6)
    }
}

private struct ShowNotes: View {
    var body: some View {
        NotesPage()
            .overlay(alignment: .topLeading) {
                Label("Episode 24", systemImage: "waveform")
                    .font(.headline).padding()
                    .background(.ultraThinMaterial, in: Capsule()).padding(24)
            }
    }
}

private struct NotesPage: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let view = WKWebView()
        view.loadHTMLString("""
            <meta name="viewport" content="width=device-width,initial-scale=1">
            <style>
            body { margin:0; font: 18px/1.55 -apple-system; color:#183340 }
            header { background: radial-gradient(circle at 32% 21%, #ffba71, transparent 26%),
                linear-gradient(120deg, #73e5c8, #a98fef); padding:120px 28px 36px }
            h1 { margin:0; line-height:1.1; font-size:42px; letter-spacing:-1px }
            main { padding:10px 28px }
            </style>
            <header><h1>The sound of rain</h1></header>
            <main><h2>Rain on the roof</h2>
            <p>How does the sound of a storm change as it moves from an open field to a city street?</p>
            <p>In this episode we listen from a greenhouse, a train platform and a quiet kitchen.</p></main>
            """, baseURL: nil)
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}
}

#if DEBUG
// Stands in for an app that draws its own screen.
@MainActor
private func ownScreenshot(_ mode: String) async -> UIImage? {
    if mode == "none" { return nil }
    if mode == "slow" { try? await Task.sleep(for: .seconds(30)) }
    if mode == "signOut" { Candor.reset() }
    return UIGraphicsImageRenderer(size: CGSize(width: 390, height: 844)).image { context in
        UIColor(red: 1, green: 0, blue: 1, alpha: 1).setFill()
        context.fill(CGRect(x: 0, y: 0, width: 390, height: 844))
    }
}

// Optional test host. Play silence and observe the shared session without resuming it.
private final class PlaybackProbe: ObservableObject {
    static let shared = PlaybackProbe()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    @Published var events = "Idle"

    func start() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1),
                  let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000) else { return }
            silence.frameLength = silence.frameCapacity
            silence.floatChannelData?[0].update(repeating: 0, count: 48000)
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            try engine.start()
            player.scheduleBuffer(silence, at: nil, options: .loops, completionHandler: nil)
            player.play()
            events = "Playing"
            NotificationCenter.default.addObserver(self, selector: #selector(interruption),
                name: AVAudioSession.interruptionNotification, object: session)
        } catch { events = "Playback unavailable" }
    }

    @objc private func interruption(_ notification: Notification) {
        guard let value = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
        let event = value == AVAudioSession.InterruptionType.began.rawValue ? "began" : "ended"
        DispatchQueue.main.async { self.events += " " + event }
    }
}

private struct PlaybackStatus: View {
    @ObservedObject var probe = PlaybackProbe.shared
    var body: some View { Text(probe.events).accessibilityIdentifier("probe") }
}
#endif
