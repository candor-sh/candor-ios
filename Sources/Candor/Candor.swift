import SwiftUI
import AVFoundation

@MainActor
public enum Candor {
    public enum AudioSessionMode { case automatic, hostManaged }
    /// Read when a recording starts, after `willStartRecording`, so that hook can choose it.
    public static var audioSession = AudioSessionMode.automatic
    public static var willStartRecording: (@MainActor () async throws -> Void)?
    public static var didFinishRecording: (@MainActor () -> Void)?
    /// Called once each time the feedback sheet has closed, after any `didFinishRecording`.
    public static var didClose: (@MainActor () -> Void)?
    public static var isEnabled = true {
        didSet { if oldValue != isEnabled { presenter.enabledChanged() } }
    }
    public static var showsButton = true { didSet { presenter.refresh() } }
    public static var context: (() -> [String: String])?
    /// Supplies the screenshot for apps that draw their own screen, instead of Candor's own capture.
    /// Hide private content yourself. Return nil, or take over two seconds, to send no screenshot.
    public static var takeScreenshot: (@MainActor () async -> UIImage?)?
    /// Minimum distance in points above the safe area. A visible tab bar is also cleared.
    public static var buttonBottomInset: CGFloat = 20 { didSet { presenter.updateInset() } }
    private static let presenter = Presenter()

    public static func start(project: String, apiUrl: String = "https://candor.sh",
                             getUserToken: (@MainActor () async throws -> String?)? = nil) {
        presenter.configure(API(project: project, apiUrl: apiUrl, provider: getUserToken))
    }

    /// Supply an optional, unverified profile on each launch.
    public static func identify(id: String, name: String? = nil, email: String? = nil) {
        presenter.identify(id: id, name: name, email: email)
    }

    /// Call after signing out. The next person starts with a new device ID.
    public static func reset() { presenter.reset() }

    /// Returns false if the sheet didn't open, for example while `isEnabled` is false.
    @discardableResult
    public static func open(_ kind: Kind? = nil) -> Bool {
        presenter.open(kind)
    }
}

@MainActor
private final class Presenter: NSObject, UISheetPresentationControllerDelegate {
    private let button = UIButton(type: .system)
    private var api: API?
    private var pending = StartupIdentity()
    private var bottomConstraint: NSLayoutConstraint?
    private weak var tabBar: UITabBar?
    private var tabObservations = [NSKeyValueObservation]()
    private var draft: Draft?
    private weak var sheet: UIViewController?
    private var isOpen = false
    /// Set while `Candor.takeScreenshot` runs, before the sheet opens.
    private var opening: UUID?

    override init() {
        super.init()
        var style = UIButton.Configuration.filled()
        style.title = "Feedback"
        style.image = UIImage(systemName: "bubble.left")
        style.imagePadding = 7
        style.cornerStyle = .capsule
        style.baseBackgroundColor = .label
        style.baseForegroundColor = .systemBackground
        style.contentInsets = .init(top: 12, leading: 16, bottom: 12, trailing: 16)
        button.configuration = style
        button.layer.shadowOpacity = 0.18
        button.layer.shadowRadius = 8
        button.layer.shadowOffset = CGSize(width: 0, height: 4)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.addTarget(self, action: #selector(tapped), for: .touchUpInside)
        for name in [UIWindow.didBecomeKeyNotification, UIScene.didActivateNotification,
                     UIApplication.didBecomeActiveNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: name, object: nil)
        }
    }

    func configure(_ api: API?) {
        self.api?.invalidate()
        self.api = api
        if let api { pending.apply(to: api) }
        discardDraft()
    }

    func identify(id: String, name: String?, email: String?) {
        guard let api else {
            pending.identify(id: id, name: name, email: email)
            return
        }
        if api.identify(id: id, name: name, email: email) { discardDraft() }
    }

    func reset() {
        guard let api else { pending.reset(); return }
        api.reset()
        discardDraft()
    }

    private func discardDraft() {
        cancelOpening()
        let closed = isOpen ? draft : nil
        isOpen = false
        draft?.discard()
        draft = nil
        sheet?.presentingViewController?.dismiss(animated: false)
        sheet = nil
        refresh()
        closed?.afterRecording { Candor.didClose?() }
    }

    private var window: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive && $0.keyWindow?.windowLevel == .normal }?.keyWindow
    }

    func enabledChanged() {
        if !Candor.isEnabled {
            cancelOpening()
            if sheet != nil {
                draft?.close()
                dismiss(discard: false)
            }
        }
        refresh()
    }

    @objc func refresh() {
        guard Candor.isEnabled, api != nil, Candor.showsButton, let window else {
            tabObservations.removeAll()
            tabBar = nil
            bottomConstraint = nil
            button.removeFromSuperview()
            return
        }
        button.isHidden = sheet != nil
        guard button.superview !== window else { updateInset(); return }
        button.removeFromSuperview()
        window.addSubview(button)
        let safe = window.safeAreaLayoutGuide
        let bottom = button.bottomAnchor.constraint(equalTo: safe.bottomAnchor)
        bottomConstraint = bottom
        NSLayoutConstraint.activate([
            button.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
            button.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: 16),
            bottom,
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
        updateInset()
        // SwiftUI may finish mounting TabView after its window becomes key.
        DispatchQueue.main.async { [weak self] in self?.updateInset() }
    }

    func updateInset() {
        guard let window = button.window else { return }
        if tabBar == nil || tabBar?.window !== window {
            tabBar = ButtonPlacement.findBar(in: window)
            tabObservations.removeAll()
            if let bar = tabBar {
                let changed: () -> Void = { [weak self] in
                    DispatchQueue.main.async { self?.updateInset() }
                }
                tabObservations = [
                    bar.observe(\.isHidden) { _, _ in changed() },
                    bar.observe(\.alpha) { _, _ in changed() },
                    bar.observe(\.center) { _, _ in changed() },
                    bar.observe(\.bounds) { _, _ in changed() },
                    bar.observe(\.transform) { _, _ in changed() }
                ]
            }
        }
        bottomConstraint?.constant = -ButtonPlacement.inset(in: window, bar: tabBar, minimum: Candor.buttonBottomInset)
    }

    @objc private func tapped() { _ = open(nil) }

    func open(_ kind: Kind?) -> Bool {
        guard Candor.isEnabled else {
            debugPrint("[Candor] open() ignored because Candor.isEnabled is false.")
            return false
        }
        guard let api else { debugPrint("[Candor] Call Candor.start(project:) before open()."); return false }
        guard sheet == nil, opening == nil, let (window, host) = place() else { return false }
        api.opened()
        if let draft {
            present(draft, from: host, in: window)
            return true
        }
        let context = Candor.context?() ?? [:]
        guard let take = Candor.takeScreenshot else {
            let image = Screenshot.capture(window, excluding: button)
            present(Draft(api: api, kind: kind, image: image, context: context), from: host, in: window)
            return true
        }
        let id = UUID()
        opening = id
        Task {
            let image = await Screenshot.from(take)
            guard opening == id else { return }
            guard let (window, host) = place() else { cancelOpening(); return }
            opening = nil
            present(Draft(api: api, kind: kind, image: image, context: context), from: host, in: window)
        }
        return true
    }

    /// `open` already returned true, so the app still hears that it closed.
    private func cancelOpening() {
        guard opening != nil else { return }
        opening = nil
        Candor.didClose?()
    }

    private func place() -> (UIWindow, UIViewController)? {
        guard let window, var host = window.rootViewController else { return nil }
        while let next = host.presentedViewController { host = next }
        guard host.viewIfLoaded?.window != nil, !host.isBeingDismissed, !(host is UIAlertController) else { return nil }
        return (window, host)
    }

    private func present(_ draft: Draft, from host: UIViewController, in window: UIWindow) {
        self.draft = draft
        let root = FeedbackSheet(draft: draft, close: { [weak self] discard in
            self?.dismiss(discard: discard)
        }, expand: { [weak self] in
            guard let sheet = self?.sheet?.sheetPresentationController else { return }
            sheet.animateChanges { sheet.selectedDetentIdentifier = .large }
        })
        let controller = UIHostingController(rootView: root)
        controller.modalPresentationStyle = .pageSheet
        if let presentation = controller.sheetPresentationController {
            presentation.prefersGrabberVisible = true
            presentation.preferredCornerRadius = 28
            presentation.detents = [.custom(identifier: .init("intro")) { context in
                min(440, context.maximumDetentValue)
            }, .large()]
            if draft.stage == .edit || window.traitCollection.preferredContentSizeCategory.isAccessibilityCategory {
                presentation.selectedDetentIdentifier = .large
            }
            presentation.delegate = self
        }
        sheet = controller
        isOpen = true
        button.isHidden = true
        host.present(controller, animated: true)
    }

    func presentationControllerShouldDismiss(_ presentationController: UIPresentationController) -> Bool {
        draft?.submitting != true
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        if presentationController.presentedViewController === sheet { finish(discard: false) }
    }

    private func dismiss(discard: Bool) {
        // Dismiss the whole feedback stack, including any reports or markup presented over it.
        guard let presenter = sheet?.presentingViewController else { finish(discard: discard); return }
        presenter.dismiss(animated: true) { [weak self, weak sheet] in
            guard let self, self.sheet === sheet else { return }
            self.finish(discard: discard)
        }
    }

    private func finish(discard: Bool) {
        let closed = isOpen ? draft : nil
        isOpen = false
        draft?.close()
        if discard || draft?.hasContent != true { draft = nil }
        sheet = nil
        refresh()
        closed?.afterRecording { Candor.didClose?() }
    }
}

@MainActor
final class Draft: ObservableObject {
    enum Stage { case intro, recording, edit, thanks }
    let api: API
    let id = UUID()
    private let context: [String: Payload.ContextValue]
    private let chooseKind: Bool
    @Published var stage = Stage.intro
    @Published var kind: Kind
    @Published var title = "" { didSet { edited(oldValue, title) } }
    @Published var body = "" { didSet { edited(oldValue, body) } }
    @Published var image: UIImage?
    @Published var marks = [Annotation]()
    @Published var audio: Data?
    @Published var transcript: String?
    @Published var recordingMessage: String?
    @Published var denied = false
    @Published var level = 0.0
    @Published var seconds = 0.0
    @Published var submitting = false
    @Published var transcribing = false
    @Published var writeError: String?
    @Published var sendError: String?
    @Published var preparing = false
    private var recorder: RecordingAttempt?
    private var generation = UUID()
    private var discarded = false
    var capturing = false
    private var waiting: [() -> Void] = []
    private var writing: Task<Void, Never>?

    var busy: Bool { preparing || stage == .recording || submitting || transcribing }
    var hasContent: Bool { stage != .thanks && (stage == .edit || busy || audio != nil) }

    init(api: API, kind: Kind?, image: UIImage?, context: [String: String]) {
        self.api = api
        self.kind = kind ?? .bug
        chooseKind = kind == nil
        self.image = image
        var data = context.mapValues(Payload.ContextValue.text)
        let info = Bundle.main.infoDictionary
        data["device"] = .device([
            "platform": "ios", "osVersion": UIDevice.current.systemVersion, "model": Hardware.identifier,
            "appVersion": info?["CFBundleShortVersionString"] as? String ?? "",
            "build": info?["CFBundleVersion"] as? String ?? "", "sdkVersion": "0.2.1",
            "locale": Locale.current.identifier
        ])
        self.context = data
    }

    private func edited(_ old: String, _ new: String) {
        if old != new, sendError != nil { sendError = nil }
    }

    /// Runs now, or once a recording that is still stopping has handed audio back to the app.
    func afterRecording(_ work: @escaping () -> Void) {
        if capturing { waiting.append(work) } else { work() }
    }

    /// The sheet can close more than once in that time, and the app hears about each one.
    func recordingEnded() {
        capturing = false
        let work = waiting
        waiting = []
        work.forEach { $0() }
    }

    func record() async {
        guard !discarded, !busy, Candor.isEnabled else { return }
        denied = false
        recordingMessage = nil
        guard let usage = Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") as? String,
              !usage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            debugPrint("[Candor] Add NSMicrophoneUsageDescription to the app’s Info.plist to record.")
            recordingMessage = "Recording isn’t available here. You can type instead."
            return
        }
        if Candor.willStartRecording == nil,
           AudioPolicy.current().route(mode: Candor.audioSession, handoff: false) == nil {
            recordingMessage = AudioPolicy.unavailable(mode: Candor.audioSession, handoff: false)
            return
        }
        preparing = true
        let request = generation
        let allowed: Bool
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: allowed = true
        case .notDetermined: allowed = await AVCaptureDevice.requestAccess(for: .audio)
        default: allowed = false
        }
        guard generation == request else { return }
        guard allowed else {
            preparing = false
            denied = true
            recordingMessage = "Microphone access is off. Allow it in Settings or type instead."
            return
        }
        level = 0
        seconds = 0
        capturing = true
        recorder = RecordingAttempt { [self] event in
            defer {
                if case .finished = event {
                    recorder = nil
                    recordingEnded()
                }
            }
            guard generation == request else { return }
            switch event {
            case .started:
                self.preparing = false
                self.stage = .recording
            case .level(let time, let level):
                self.seconds = time
                self.level = level
            case .finished(let data, let message):
                self.preparing = false
                self.recordingMessage = message
                self.stage = data == nil ? .intro : .edit
                self.audio = data
                // They didn't tap Stop if there's a message, so ask before uploading.
                if data != nil, message == nil { self.writeUp() }
            }
        }
        await recorder?.start()
    }

    func discard() {
        discarded = true
        stopWriteUp()
        generation = UUID()
        recorder?.stop(cancel: true)
    }

    func close() {
        stopWriteUp()
        if recorder != nil { recorder?.stop(interrupted: true) }
        else if preparing { generation = UUID(); preparing = false }
    }

    func stop() { recorder?.stop() }

    func cancel() { recorder?.stop(cancel: true) }

    func removeAudio() {
        stopWriteUp()
        audio = nil
        transcript = nil
        recordingMessage = nil
        writeError = nil
    }

    /// The recording is uploaded before they decide to send it, so changing their mind stops it.
    /// The server drops the recording when the request ends.
    private func stopWriteUp() {
        writing?.cancel()
        writing = nil
        transcribing = false
    }

    func writeUp() {
        guard let audio, !transcribing, !submitting else { return }
        transcribing = true
        writeError = nil
        sendError = nil
        writing = Task {
            defer { if !Task.isCancelled { transcribing = false } }
            guard !Task.isCancelled else { return }
            do {
                let result = try await api.transcribe(audio)
                guard !Task.isCancelled else { return }
                if chooseKind && title.isEmpty && body.isEmpty { kind = result.kind }
                if title.isEmpty { title = result.title }
                if body.isEmpty { body = result.description }
                transcript = result.transcript
            } catch { if !Task.isCancelled { writeError = error.localizedDescription } }
        }
    }

    func send() {
        guard !busy, stage == .edit else { return }
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if audio == nil, title.count < 2 { sendError = "Please add a short title."; return }
        if audio == nil, body.count < 3 { sendError = "Please add a few details."; return }
        if title.utf16.count > 140 { sendError = "Shorten the title to 140 characters."; return }
        if body.utf16.count > 4000 { sendError = "Shorten the details to 4,000 characters."; return }
        submitting = true
        sendError = nil
        let payload = Payload(clientId: id, kind: kind, title: title, body: body,
                              transcript: transcript, annotations: marks, context: context)
        Task {
            defer { submitting = false }
            guard !discarded else { return }
            do {
                let screenshot = try image.map { try Screenshot.jpeg($0, marks: marks) }
                _ = try await api.submit(payload, audio: audio, screenshot: screenshot)
                stage = .thanks
            } catch { sendError = error.localizedDescription }
        }
    }
}

enum Hardware {
    static var identifier: String {
        #if targetEnvironment(simulator)
        if let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return model }
        #endif
        var info = utsname()
        guard uname(&info) == 0 else { return "unknown" }
        return withUnsafeBytes(of: info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}

@MainActor
enum ButtonPlacement {
    static func findBar(in view: UIView) -> UITabBar? {
        if let bar = view as? UITabBar { return bar }
        guard !view.isHidden, view.alpha > 0 else { return nil }
        for subview in view.subviews.reversed() {
            if let bar = findBar(in: subview) { return bar }
        }
        return nil
    }

    static func inset(in window: UIWindow, bar: UITabBar?, minimum: CGFloat) -> CGFloat {
        let minimum = minimum.isFinite ? max(0, minimum) : 20
        guard let bar, !bar.isHidden, bar.alpha > 0, bar.window === window else { return minimum }
        let rect = bar.convert(bar.bounds, to: window)
        guard rect.intersects(window.bounds), rect.midY > window.bounds.midY else { return minimum }
        return max(minimum, window.bounds.maxY - window.safeAreaInsets.bottom - rect.minY + 12)
    }
}
