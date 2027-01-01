# Candor for iOS

A feedback button for your app. People tap it, talk or type, mark up a screenshot and send. You get an issue your coding agent can fix.

- iOS 16 or later, Swift 5.9 or later
- No other dependencies
- MIT license

## Install

### Xcode

1. Choose **File > Add Package Dependencies…** and enter this URL.

   ```
   https://github.com/candor-sh/candor-ios
   ```

2. Keep **Up to Next Major Version** and choose **Add Package**.
3. Add the **Candor** library to your app target.

### Package.swift

```swift
dependencies: [
    .package(url: "https://github.com/candor-sh/candor-ios", from: "0.1.0")
],
targets: [
    .target(name: "YourApp", dependencies: [
        .product(name: "Candor", package: "candor-ios")
    ])
]
```

### XcodeGen

```yaml
packages:
  Candor:
    url: https://github.com/candor-sh/candor-ios
    from: 0.1.0
targets:
  YourApp:
    dependencies:
      - package: Candor
```

### CocoaPods

Candor isn't on CocoaPods, which [stopped taking new releases in December 2026](https://blog.cocoapods.org/CocoaPods-Specs-Repo/). If your app has a `Podfile`, open the `.xcworkspace` and add the package in Xcode as above. Both work in the same app.

## Start Candor

Call `start` once when your app launches, with the project ID from your project's **Setup** tab at [candor.sh](https://candor.sh/dashboard/projects). It isn't a secret.

**SwiftUI**

```swift
import SwiftUI
import Candor

@main
struct YourApp: App {
    init() {
        Candor.start(project: "proj_example")
    }

    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
```

**UIKit**

```swift
import UIKit
import Candor

@main
class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        Candor.start(project: "proj_example")
        return true
    }
}
```

## Allow voice notes

Add **Privacy - Microphone Usage Description** (`NSMicrophoneUsageDescription`) to your app target's **Info** tab. For example, “Record a voice note to include with your feedback.” Candor asks for the microphone only after someone taps Record. Without this key, or if they say no, they can still type.

## Check that it works

1. Run the app and tap **Feedback**.
2. Choose **Type instead**, add a title and a few details, and tap **Send**.
3. Open your project's **Inbox** at [candor.sh](https://candor.sh/dashboard/projects). Your report is there with a screenshot.

Test voice notes on a real iPhone. The iOS Simulator often can't record (AVFoundation error -11800), and Candor then offers typing. If the button doesn't appear, look for lines starting with `[Candor]` in the Xcode console.

## Say who is using the app

If the app knows who is signed in, call this on every launch once the account is available. Only `id` is required.

```swift
Candor.identify(id: user.id, name: user.name, email: user.email)
```

The profile stays in memory. Use a stable ID of 1 to 200 characters. Names are limited to 80 characters and email addresses to 254. This identifies the person without verifying them. **Your reports** remains specific to this device for an unverified person.

On sign-out, clear the profile, cached token and current draft, and rotate the device ID.

```swift
Candor.reset()
```

You can call `identify` and `reset` before `start`. The latest profile applies at startup, and sign-out takes effect immediately. Identifying a different user ID automatically resets first. An invalid ID logs a warning and signs the current person out. Identifying someone for the first time keeps the device ID so the server can attach earlier anonymous feedback.

## Verify an owner so agents can act on their feedback

To let an owner’s feedback go straight to agents, have your own server issue a signed token. Use this start call in place of the basic one. Keep signing keys on your server.

```swift
Candor.start(project: "proj_example") {
    guard api.isSignedIn else { return nil }
    return try await api.candorToken()
}
```

The closure returns `String?`. A signed token takes precedence over an unverified profile. Returning `nil` uses the device and any profile supplied by `identify`. Throw on a token lookup failure. Candor shows a retry option and keeps the draft without submitting under another identity. Call `reset()` when signing out even if you only use tokens.

Tokens are cached for up to five minutes. A signed request that receives HTTP 401 refreshes once unless the server returns `code: "sign_in"`. That code means sign-in is required and Candor displays the server’s message directly.

## How reports follow a person

The first open, submission or identification creates a random UUID in Application Support, excluded from backup. Every request sends it as `X-Candor-Device`. A signed request adds `Authorization`. An unverified profile adds `X-Candor-User` with the unpadded base64url encoding of UTF-8 JSON.

After a successful anonymous submission, Candor remembers one flag alongside the UUID. When someone identifies or the app starts with a signed-in token, one background request for their reports lets the server attach earlier anonymous reports. A successful identified request clears the flag. Background failures are silent and leave it set for a later attempt.

## Customize the button and protect content

The floating button clears a visible bottom tab bar. It sits at least 20 points above the safe area by default. Set `Candor.buttonBottomInset = 84` for a taller custom bar or mini player.

```swift
Candor.showsButton = false  // Keep programmatic opens available.
Candor.context = { ["screen": "Player", "episode": episodeID] }
Candor.open(.bug)  // Also accepts .idea or no argument.
```

Set `Candor.isEnabled = false` during an app-owned recording to hide the button, close any sheet and ignore `open()`. Set it back to true when finished. This preserves the `showsButton` preference.

`open()` returns `true` if the sheet opened, so you can react when it didn't. `Candor.didClose` runs on the main actor each time the sheet has closed, for any reason, after any `didFinishRecording`.

```swift
Candor.didClose = { player.showControls() }
```

The SDK captures the window and context when a fresh draft opens. The device model is a hardware identifier such as `iPhone16,1`. Mark sensitive content before opening the sheet.

```swift
Text(account.email).candorPrivate()   // SwiftUI
accountLabel.candorPrivate = true     // UIKit
```

Candor captures the view hierarchy, including visible web and material content, with a layer fallback. Some video and protected surfaces may be blank. Native secure fields are masked automatically. Mark the entire container for custom-drawn secrets or embedded web content. The SwiftUI modifier clips to the marked bounds. Keep secrets out of context. The screenshot stays local until Send. The person can mark it up or remove it.

### Apps that draw their own screen

Candor's screenshot can come out blank in an app drawn with Metal, Unity or another engine. Supply your own picture instead.

```swift
Candor.takeScreenshot = { await renderer.currentFrame() }   // UIImage, or nil for none
```

Candor then never takes its own, so leave out anything private. It waits up to two seconds, then opens without a screenshot.

## Audio ownership

Playback apps need no setup. The default `.automatic` mode uses [private capture](https://developer.apple.com/documentation/avfoundation/avcapturesession/usesapplicationaudiosession) even with headphones or a playing podcast. Playback may pause. Keep your usual [interruption handling](https://developer.apple.com/documentation/avfaudio/handling-audio-interruptions). Candor never deactivates the shared session or enables HFP. [iOS selects the physical microphone](https://developer.apple.com/documentation/avfoundation/avcapturedevice/devicetype-swift.struct/microphone) on private sessions.

If your app has a recording category and live input, Candor offers typing unless you supply a handoff. To guarantee the built-in microphone, keep it selected on your active shared session and use host-managed capture.

```swift
Candor.audioSession = .hostManaged
Candor.willStartRecording = { try await audio.pauseCapture() }
Candor.didFinishRecording = { audio.resumeCaptureIfNeeded() }
```

`.hostManaged` records only if all of these are true when `willStartRecording` returns. Otherwise the person is offered typing and the console says why.

- `willStartRecording` is set.
- The shared session is active, with category `.playAndRecord`, `.record` or `.multiRoute`.
- The current route has exactly one input, the built-in microphone. A Bluetooth headset microphone doesn't count.
- Your own capture has fully stopped.

If your app only sometimes uses the microphone, choose the mode in the hook. Candor reads it after the hook returns.

```swift
Candor.willStartRecording = {
    guard audio.isCapturing else { Candor.audioSession = .automatic; return }
    try await audio.pauseCapture()
    Candor.audioSession = .hostManaged
}
```

Both hooks run on the main actor after permission. Candor waits for capture to pause and calls the finish hook once after release, including cancellation, interruption and failure. Host-managed capture leaves session settings unchanged.

When someone stops a note, it is sent to the configured transcription endpoint right away, before they tap Send. The sheet says so before they record. This has the draft ready sooner. The server holds that copy in memory and never stores it. Google’s Gemini API writes the draft, and [Google may keep requests for up to 55 days](https://aistudio.google.com/docs/usage-policies) to check for abuse, which cancelling can’t undo. Mention this in your privacy policy. Removing the recording, discarding the draft, closing the sheet or `reset()` stops the upload and the write-up. If a recording ends any other way, such as swiping the sheet away or a phone call, it stays on the phone until they tap **Write my draft**. Only Send stores the recording with the report. Word your microphone usage description to match. Audio is 16 kHz mono 16-bit PCM WAV, capped at 120 seconds. If transcription fails, retry or submit with your own words. A failed send keeps the draft and its original client ID. Closing and reopening resumes the draft in memory. App termination and calling start again clear that memory. Use `reset()` on sign-out.

## App Store privacy details

Before you release, add what Candor collects to **App Privacy** in App Store Connect. None of it is used for tracking.

| Data type | What it is | When |
| --- | --- | --- |
| Audio Data | The voice note | If they record one |
| Photos or Videos | The screenshot | Unless they remove it |
| Other User Content | The feedback text and any marks on the screenshot | When they send it |
| Device ID | A random ID made by Candor, not the advertising ID | With every request |
| User ID, Name, Email Address | What you pass to `identify` or your token | If you pass it |
| Other Diagnostic Data | App and iOS version, iPhone model, language | When they send it |

Choose **App Functionality** as the purpose and mark it as linked to the person. The package's [privacy manifest](https://developer.apple.com/documentation/bundleresources/privacy-manifest-files) says the same, so Xcode's privacy report includes it.

## Privacy

The SDK doesn’t track people. If you add custom context, include it in your own disclosures. Requests go to `https://candor.sh` by default. The client refuses redirects. Only HTTPS fix links on reports ready to try can open.

## Sample and tests

Open `Example/CandorExample.xcodeproj`, choose **CandorExample**, and run on a simulator. The project references this package by relative path. Edit the scheme’s Run environment variables to set `CANDOR_API_URL` (defaults to `http://127.0.0.1:3004`) and `CANDOR_PROJECT` (defaults to `proj_example`). Use a development project. Start anonymously, then tap **Identify as listener** and **Sign out** to exercise identity changes with a fictional profile. HTTP is accepted only on loopback.

To override the API base URL in your app, use `Candor.start(project: "proj_example", apiUrl: "http://127.0.0.1:3004")`.

The **Show notes** tab demonstrates a local web page and blurred material. To check playback on an iPhone, set `CANDOR_PLAYBACK_PROBE=1` in the Debug scheme. The sample plays silence and lists shared-session interruption events in Library. Start a note, cancel it and close the sheet. Check for `began` and `ended`. On iOS 27.3 Simulator, AVFoundation failed to start capture (−11800), so neither event arrived. Confirm playback resumption and AirPods routing on hardware.

Run from this directory with an installed simulator name.

```sh
destination='platform=iOS Simulator,name=iPhone 16'
xcodebuild -scheme Candor -destination "$destination" -parallel-testing-enabled NO test
xcodebuild -project Example/CandorExample.xcodeproj -scheme CandorExample \
  -destination "$destination" -parallel-testing-enabled NO test
```

The package tests use URLProtocol fixtures. The UI suite uses a loopback listener and saves screenshots as XCTest attachments. Test routing, interruptions, microphone quality and Bluetooth with the real host on physical hardware before shipping.
