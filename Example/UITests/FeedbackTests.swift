import XCTest
import Network

final class FeedbackTests: XCTestCase {
    private func open(dark: Bool = false, large: Bool = false, port: UInt16 = 49382) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["CANDOR_API_URL"] = "http://127.0.0.1:\(port)"
        app.launchEnvironment["CANDOR_APPEARANCE"] = dark ? "dark" : "light"
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launch()
        let button = app.buttons["Feedback"]
        XCTAssertTrue(button.waitForExistence(timeout: 6))
        button.tap()
        XCTAssertTrue(app.buttons["candor.type"].waitForExistence(timeout: 5))
        return app
    }

    private func capture(_ name: String) {
        Thread.sleep(forTimeInterval: 0.7)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testShowNotesAndTabBar() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["CANDOR_API_URL"] = "http://127.0.0.1:49382"
        app.launch()
        let tab = app.tabBars.buttons["Show notes"]
        XCTAssertTrue(tab.waitForExistence(timeout: 6))
        tab.tap()
        XCTAssertTrue(app.webViews.staticTexts["Rain on the roof"].waitForExistence(timeout: 6))
        let feedback = app.buttons["Feedback"]
        capture("show-notes")
        XCTAssertLessThanOrEqual(feedback.frame.maxY, app.tabBars.firstMatch.frame.minY)
        feedback.tap()
        app.buttons["candor.type"].tap()
        app.buttons["candor.markup"].tap()
        capture("web-markup")
    }

    func testIdentityAndReset() {
        let app = open()
        app.buttons["candor.type"].tap()
        XCTAssertTrue(app.staticTexts["Review feedback"].waitForExistence(timeout: 4))
        app.buttons["Close"].tap()
        app.buttons["Identify as listener"].tap()
        app.buttons["Feedback"].tap()
        XCTAssertTrue(app.staticTexts["Review feedback"].waitForExistence(timeout: 4))
        app.buttons["Close"].tap()
        app.buttons["Sign out"].tap()
        app.buttons["Feedback"].tap()
        XCTAssertTrue(app.buttons["candor.type"].waitForExistence(timeout: 4))
    }

    func testLight() {
        let app = open()
        capture("light")
        app.buttons["candor.type"].tap()
        let markup = app.buttons["candor.markup"]
        XCTAssertTrue(markup.waitForExistence(timeout: 4))
        capture("review")
        markup.tap()
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.30, dy: 0.34))
        start.press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.68, dy: 0.34)))
        capture("markup")
        app.buttons["Done"].tap()
        app.buttons["candor.send"].tap()
        XCTAssertTrue(app.staticTexts["Please add a short title."].waitForExistence(timeout: 5))
        app.buttons["Close"].tap()
        app.buttons["Feedback"].tap()
        XCTAssertTrue(app.staticTexts["Please add a short title."].waitForExistence(timeout: 5))
        let title = app.descendants(matching: .any)["candor.title"].firstMatch
        title.tap()
        title.typeText("P")
        XCTAssertFalse(app.staticTexts["Please add a short title."].exists)
    }

    func testPermissionDenied() throws {
        let sample = XCUIApplication()
        sample.resetAuthorizationStatus(for: .microphone)
        defer { sample.resetAuthorizationStatus(for: .microphone) }
        let app = open()
        app.buttons["candor.record"].tap()
        let prompt = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if prompt.waitForExistence(timeout: 5) {
            prompt.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Don'")).firstMatch.tap()
        }
        XCTAssertTrue(app.buttons["Open Settings"].waitForExistence(timeout: 4))
        capture("denied")
        app.buttons["candor.type"].tap()
        XCTAssertTrue(app.staticTexts["Review feedback"].waitForExistence(timeout: 4))
    }

    func testDisabledBlocksButtonAndProgrammaticOpen() {
        let app = XCUIApplication()
        app.launchEnvironment["CANDOR_DISABLED"] = "1"
        app.launch()
        XCTAssertTrue(app.buttons["Suggest an idea"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["Feedback"].exists)
        app.buttons["Suggest an idea"].tap()
        XCTAssertFalse(app.buttons["candor.record"].waitForExistence(timeout: 1))
        app.buttons["Enable feedback"].tap()
        XCTAssertTrue(app.buttons["Feedback"].waitForExistence(timeout: 4))
        app.buttons["Suggest an idea"].tap()
        XCTAssertTrue(app.buttons["candor.record"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts["Closed 0"].exists)
        app.buttons["Close"].tap()
        XCTAssertTrue(app.staticTexts["Closed 1"].waitForExistence(timeout: 4))
        // Swiping the sheet away takes a different path from the Close button.
        app.buttons["Suggest an idea"].tap()
        XCTAssertTrue(app.buttons["candor.record"].waitForExistence(timeout: 4))
        app.staticTexts["Tell us what happened"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.99)))
        XCTAssertTrue(app.staticTexts["Closed 2"].waitForExistence(timeout: 4))
    }

    private func openWithOwnScreenshot(_ mode: String) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["CANDOR_TAKE_SCREENSHOT"] = mode
        app.launch()
        XCTAssertTrue(app.staticTexts["Closed 0"].waitForExistence(timeout: 6))
        app.buttons["Feedback"].tap()
        return app
    }

    func testAppSuppliesScreenshot() {
        let app = openWithOwnScreenshot("picture")
        XCTAssertTrue(app.buttons["candor.type"].waitForExistence(timeout: 4))
        app.buttons["candor.type"].tap()
        XCTAssertTrue(app.buttons["candor.markup"].waitForExistence(timeout: 4))
        capture("own-screenshot")
        XCTAssertGreaterThan(magentaPixels(), 1000)
        app.buttons["Close"].tap()
        XCTAssertTrue(app.staticTexts["Closed 1"].waitForExistence(timeout: 4))
    }

    func testAppSuppliesNoScreenshot() {
        for mode in ["none", "slow"] {
            let app = openWithOwnScreenshot(mode)
            XCTAssertTrue(app.buttons["candor.type"].waitForExistence(timeout: 6), mode)
            app.buttons["candor.type"].tap()
            XCTAssertTrue(app.staticTexts["Review feedback"].waitForExistence(timeout: 4), mode)
            XCTAssertFalse(app.buttons["candor.markup"].exists, mode)
        }
    }

    func testSigningOutWhileAppTakesScreenshot() {
        let app = openWithOwnScreenshot("signOut")
        XCTAssertTrue(app.staticTexts["Closed 1"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["candor.type"].waitForExistence(timeout: 2))
        XCTAssertTrue(app.staticTexts["Closed 1"].exists)
        XCTAssertTrue(app.buttons["Feedback"].isHittable)
    }

    private func magentaPixels() -> Int {
        guard let image = XCUIScreen.main.screenshot().image.cgImage else { return 0 }
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8,
                                bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return stride(from: 0, to: bytes.count, by: 4).filter { bytes[$0] > 230 && bytes[$0 + 1] < 60 && bytes[$0 + 2] > 230 }.count
    }

    func testDark() {
        let app = open(dark: true)
        capture("dark")
        app.buttons["candor.type"].tap()
        capture("dark-review")
    }

    func testLarge() {
        let app = open(large: true)
        capture("large")
        app.buttons["candor.type"].tap()
        XCTAssertTrue(app.staticTexts["Review feedback"].waitForExistence(timeout: 4))
        capture("large-review")
        app.swipeUp()
        capture("large-footer")
    }

    func testRetryAndReports() throws {
        let attached = expectation(description: "Background request with profile on the original device")
        attached.assertForOverFulfill = true
        let server = try LocalIngest(attached: attached)
        defer { server.listener.cancel() }
        let ready = expectation(description: "Local ingest ready")
        server.listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        server.listener.start(queue: server.queue)
        wait(for: [ready], timeout: 5)
        let app = open(port: try XCTUnwrap(server.listener.port?.rawValue))
        app.buttons["candor.type"].tap()
        let title = app.descendants(matching: .any)["candor.title"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 4))
        title.tap()
        title.typeText("Playback stops")
        let details = app.descendants(matching: .any)["candor.details"].firstMatch
        details.tap()
        details.typeText("The episode pauses after a minute.")
        app.buttons["Done"].tap()
        app.buttons["candor.send"].tap()
        XCTAssertTrue(app.staticTexts["Please try in a moment."].waitForExistence(timeout: 6))
        capture("retry")
        app.buttons["candor.send"].tap()
        XCTAssertTrue(app.staticTexts["Thanks. We got it."].waitForExistence(timeout: 5))
        capture("thanks")
        app.buttons["Your reports"].tap()
        XCTAssertTrue(app.staticTexts["Ready to try"].waitForExistence(timeout: 5))
        capture("reports")
        app.buttons["Done"].tap()
        app.buttons["Close"].tap()
        app.buttons["Identify as listener"].tap()
        wait(for: [attached], timeout: 5)
    }
}

// Local HTTP fixture for the unmodified SDK. The listener never accepts external connections.
private final class LocalIngest {
    let listener: NWListener
    let queue = DispatchQueue(label: "sh.candor.example.fixture")
    private var first = true
    private let attached: XCTestExpectation
    private var device: String?
    private let report = #"{"id":"one","kind":"bug","title":"Playback stops","body":"The episode pauses after a minute.","status":"ready_to_try","issueNumber":15,"previewUrl":"https://example.invalid/fix","createdAt":"2026-12-12T00:00:00.000Z"}"#

    init(attached: XCTestExpectation) throws {
        self.attached = attached
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.receive(connection, data: Data())
        }
    }

    private func receive(_ connection: NWConnection, data: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] bytes, _, _, error in
            guard let self, let bytes, error == nil else { connection.cancel(); return }
            let request = data + bytes
            guard let split = request.range(of: Data("\r\n\r\n".utf8)) else {
                self.receive(connection, data: request)
                return
            }
            let header = String(decoding: request[..<split.lowerBound], as: UTF8.self).lowercased()
            let length = header.components(separatedBy: "\r\n").first { $0.hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            if request.count - split.upperBound < length {
                self.receive(connection, data: request)
                return
            }
            let device = header.components(separatedBy: "\r\n").first { $0.hasPrefix("x-candor-device:") }
            XCTAssertNotNil(device)
            if self.device == nil { self.device = device }
            XCTAssertEqual(device, self.device)
            XCTAssertFalse(header.contains("x-candor-guest:"))
            if header.contains("x-candor-user:") {
                XCTAssertTrue(header.hasPrefix("get "))
                self.attached.fulfill()
            }
            let status: String
            let json: String
            if header.hasPrefix("get ") {
                status = "200 OK"
                json = #"{"reports":[\#(self.report)]}"#
            } else if self.first {
                self.first = false
                status = "503 Service Unavailable"
                json = #"{"error":"Please try in a moment."}"#
            } else {
                status = "201 Created"
                json = #"{"report":\#(self.report)}"#
            }
            let response = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(json.utf8.count)\r\nConnection: close\r\n\r\n\(json)"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
