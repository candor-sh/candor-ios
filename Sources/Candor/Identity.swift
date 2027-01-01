import Foundation

struct Profile: Encodable {
    let id: String
    let name: String?
    let email: String?

    init?(id: String, name: String?, email: String?) {
        guard (1...200).contains(id.count), !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            debugPrint("[Candor] Pass an ID of 1 to 200 characters to identify(id:).")
            return nil
        }
        self.id = id
        self.name = name.map { String($0.prefix(80)) }
        self.email = email.map { String($0.prefix(254)) }
    }

    func header() throws -> String {
        try JSONEncoder().encode(self).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// Only the random installation ID and the anonymous-submission flag survive relaunch.
struct DeviceStore {
    static let directory = URL.applicationSupportDirectory.appending(path: "sh.candor.feedback")

    private struct State: Codable {
        var id = UUID()
        var pending = false
    }

    private let file: URL
    private var state: State?

    init(directory: URL) {
        file = directory.appending(path: "device.json")
        if let bytes = try? Data(contentsOf: file) {
            state = try? JSONDecoder().decode(State.self, from: bytes)
        }
    }

    var pending: Bool { state?.pending == true }

    @discardableResult
    mutating func ensureID() -> UUID {
        if let state { return state.id }
        let initial = State()
        save(initial)
        return initial.id
    }

    mutating func reset() {
        // If the next write fails (for example, the disk is full), a relaunch must
        // not recover the signed-out person's reports.
        try? FileManager.default.removeItem(at: file)
        save(State())
    }

    mutating func setPending(_ pending: Bool) {
        guard var state, state.pending != pending else { return }
        state.pending = pending
        save(state)
    }

    private mutating func save(_ value: State) {
        state = value
        var directory = file.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var flags = URLResourceValues()
            flags.isExcludedFromBackup = true
            try directory.setResourceValues(flags)
            try JSONEncoder().encode(value).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var saved = file
            try saved.setResourceValues(flags)
        } catch {
            debugPrint("[Candor] Couldn’t persist the device ID. Check Application Support access.")
        }
    }
}

// Honor account changes before the host has configured the endpoint. Rotate immediately
// on sign-out so even an intervening relaunch cannot attach the previous user's reports.
struct StartupIdentity {
    private let directory: URL
    private var profile: Profile?

    init(directory: URL = DeviceStore.directory) { self.directory = directory }

    mutating func identify(id: String, name: String?, email: String?) {
        guard let next = Profile(id: id, name: name, email: email) else {
            if profile != nil { reset() }
            return
        }
        if let profile, profile.id != id { reset() }
        profile = next
        var device = DeviceStore(directory: directory)
        device.ensureID()
    }

    mutating func reset() {
        profile = nil
        var device = DeviceStore(directory: directory)
        device.reset()
    }

    @MainActor
    mutating func apply(to api: API) {
        guard let profile else { return }
        api.identify(id: profile.id, name: profile.name, email: profile.email)
        self.profile = nil
    }
}
