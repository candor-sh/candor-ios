import Foundation

public enum Kind: String, Codable {
    case bug, idea
}

struct WriteUp: Decodable {
    let kind: Kind
    let title, description, transcript: String
}

struct Report: Decodable, Identifiable {
    let id: String
    let kind: Kind
    let title, body, status, createdAt: String
    let issueNumber: Int?
    let previewUrl: String?

    var fix: URL? {
        guard status == "ready_to_try", let previewUrl, let url = URL(string: previewUrl),
              url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil else { return nil }
        return url
    }

    var statusLabel: String {
        switch status {
        case "received": return "Received"
        case "open": return "On the list"
        case "in_progress": return "Being worked on"
        case "ready_to_try": return "Ready to try"
        case "done": return "Done"
        case "wont_do": return "Closed"
        default: return status
        }
    }
}

struct Payload: Encodable {
    let clientId: UUID
    let kind: Kind
    let title, body: String
    let transcript: String?
    let annotations: [Annotation]
    let context: [String: ContextValue]

    enum ContextValue: Encodable {
        case text(String), device([String: String])

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .text(let value): try container.encode(value)
            case .device(let value): try container.encode(value)
            }
        }
    }
}

struct FeedbackError: LocalizedError, Decodable {
    let error: String
    var code: String?
    var errorDescription: String? { error }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class API {
    typealias Provider = @MainActor () async throws -> String?
    private let base: URL
    private let provider: Provider?
    private var session: URLSession
    private var cached: (token: String, expires: ContinuousClock.Instant)?
    private var device: DeviceStore
    private var profile: Profile?
    private var generation = UUID()
    private(set) var attachment: Task<Void, Never>?

    init?(project: String, apiUrl: String, provider: Provider?,
          configuration: URLSessionConfiguration = .ephemeral,
          directory: URL = DeviceStore.directory) {
        guard project.range(of: #"^proj_[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil,
              let url = URL(string: apiUrl), let host = url.host, !host.isEmpty,
              url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(host)),
              url.query == nil, url.fragment == nil, url.user == nil, url.password == nil else {
            debugPrint("[Candor] Use a proj_… project ID and an HTTPS API URL, or HTTP on localhost.")
            return nil
        }
        base = url.appending(path: "api/ingest/\(project)")
        self.provider = provider
        device = DeviceStore(directory: directory)
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        if provider != nil { attachIfNeeded() }
    }

    deinit { session.invalidateAndCancel() }

    func opened() { device.ensureID() }

    // Return true when the presenter must also dismiss and discard the old draft.
    @discardableResult
    func identify(id: String, name: String? = nil, email: String? = nil) -> Bool {
        guard let next = Profile(id: id, name: name, email: email) else {
            // Whoever this is, don't send their feedback as the previous person.
            guard profile != nil else { return false }
            reset()
            return true
        }
        let switching = profile.map { $0.id != next.id } ?? false
        if switching { reset() }
        profile = next
        device.ensureID()
        attachIfNeeded()
        return switching
    }

    func reset() {
        invalidate()
        session = URLSession(configuration: session.configuration, delegate: NoRedirects(), delegateQueue: nil)
        device.reset()
    }

    func invalidate() {
        generation = UUID()
        attachment?.cancel()
        attachment = nil
        cached = nil
        profile = nil
        session.invalidateAndCancel()
    }

    private func attachIfNeeded() {
        guard device.pending, attachment == nil else { return }
        let current = generation
        attachment = Task { [weak self] in
            guard let self, self.generation == current else { return }
            defer { if self.generation == current { self.attachment = nil } }
            // Authorization may resolve to nil. Never send a background anonymous GET.
            _ = try? await self.reports(attaching: true)
        }
    }

    private func token() async throws -> String? {
        guard let provider else { return nil }
        if let cached, cached.expires > .now { return cached.token }
        let current = generation
        let result: String?
        do { result = try await provider() }
        catch { throw FeedbackError(error: "We couldn’t confirm your account. Please try again.") }
        guard current == generation else { throw CancellationError() }
        guard let token = result else { return nil }
        guard !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw FeedbackError(error: "Please sign in to send feedback.")
        }
        cached = (token, .now + .seconds(300))
        return token
    }

    private func call<T: Decodable>(_ path: String, timeout: TimeInterval,
                                    body: Data? = nil, type: String? = nil,
                                    attaching: Bool = false) async throws -> T {
        let current = generation
        var request = URLRequest(url: base.appending(path: path), timeoutInterval: timeout)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpBody = body
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        request.setValue(device.ensureID().uuidString, forHTTPHeaderField: "X-Candor-Device")
        var rejection: FeedbackError?
        for attempt in 0...1 {
            let bearer = try await token()
            guard current == generation, !Task.isCancelled else { throw CancellationError() }
            if bearer == nil, let rejection { throw rejection }
            let anonymous = bearer == nil && profile == nil
            if attaching && (anonymous || !device.pending) { throw CancellationError() }
            request.setValue(bearer.map { "Bearer \($0)" }, forHTTPHeaderField: "Authorization")
            request.setValue(bearer == nil ? try profile?.header() : nil, forHTTPHeaderField: "X-Candor-User")
            let result: (Data, URLResponse)
            do {
                result = try await session.data(for: request)
            } catch {
                throw FeedbackError(error: "We couldn’t reach the server. Check your connection and try again.")
            }
            guard current == generation else { throw CancellationError() }
            let (data, response) = result
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(status), let value = try? JSONDecoder().decode(T.self, from: data) {
                if !anonymous {
                    device.setPending(false)
                } else if path == "feedback", body != nil {
                    device.setPending(true)
                    if profile != nil { attachIfNeeded() }
                }
                return value
            }
            let message = (try? JSONDecoder().decode(FeedbackError.self, from: data))
                ?? FeedbackError(error: "Something went wrong. Please try again.")
            if status == 401, bearer != nil {
                cached = nil
                if attempt == 0, message.code != "sign_in" { rejection = message; continue }
            }
            throw message
        }
        throw FeedbackError(error: "Something went wrong. Please try again.")
    }

    func transcribe(_ wav: Data) async throws -> WriteUp {
        try await call("transcribe", timeout: 75, body: wav, type: "audio/wav")
    }

    func reports(attaching: Bool = false) async throws -> [Report] {
        struct List: Decodable { let reports: [Report] }
        let response: List = try await call("feedback", timeout: 20, attaching: attaching)
        return response.reports
    }

    func submit(_ payload: Payload, audio: Data?, screenshot: Data?) async throws -> Report {
        struct Receipt: Decodable { let report: Report }
        let boundary = UUID().uuidString
        var form = Data()
        func part(_ name: String, _ data: Data, file: String? = nil, mime: String = "") {
            var header = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\""
            if let file { header += "; filename=\"\(file)\"\r\nContent-Type: \(mime)" }
            form.append(contentsOf: (header + "\r\n\r\n").utf8)
            form.append(data)
            form.append(contentsOf: "\r\n".utf8)
        }
        part("payload", try JSONEncoder().encode(payload))
        if let audio { part("audio", audio, file: "voice.wav", mime: "audio/wav") }
        if let screenshot { part("screenshot", screenshot, file: "screenshot.jpg", mime: "image/jpeg") }
        form.append(contentsOf: "--\(boundary)--\r\n".utf8)
        let response: Receipt = try await call("feedback", timeout: 120, body: form,
                                               type: "multipart/form-data; boundary=\(boundary)")
        return response.report
    }
}
