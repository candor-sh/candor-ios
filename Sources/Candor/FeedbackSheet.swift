import SwiftUI

private let green = Color(red: 0.06, green: 0.46, blue: 0.27)
private let accent = Color(uiColor: UIColor { traits in
    traits.userInterfaceStyle == .dark ? UIColor(red: 0.39, green: 0.89, blue: 0.65, alpha: 1) : UIColor(green)
})

private let supportingText = Color(uiColor: UIColor { traits in
    UIColor(white: traits.userInterfaceStyle == .dark ? 0.75 : 0.36, alpha: 1)
})

struct FeedbackSheet: View {
    @ObservedObject var draft: Draft
    let close: (Bool) -> Void
    let expand: () -> Void
    @State private var markup = false
    @State private var discard = false
    @State private var reports = false
    @Environment(\.dynamicTypeSize) private var size
    @FocusState private var editing: Bool

    var body: some View {
        VStack(spacing: 0) {
            header.padding(.horizontal, 18).padding(.top, 14)
            ScrollView {
                VStack(spacing: 18) {
                    switch draft.stage {
                    case .intro: intro
                    case .recording: recording
                    case .edit: editor
                    case .thanks:
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 72))
                            .foregroundStyle(accent).accessibilityHidden(true).padding(.top, 40)
                        heading("Thanks. We got it.")
                        Button("Your reports") { reports = true }.buttonStyle(Primary())
                    }
                }
                .frame(maxWidth: 520)
                .padding(.horizontal, 22)
                .padding(.top, 12)
                .padding(.bottom, 26)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollBounceBehaviorIfAvailable()
        }
        .background(Color(uiColor: .systemBackground))
        .tint(accent)
        .interactiveDismissDisabled(draft.submitting)
        .onDisappear { draft.close() }
        .onChange(of: draft.stage) { if $0 == .edit { expand() } }
        .onChange(of: draft.recordingMessage) { if $0 != nil { expand() } }
        .onChange(of: draft.sendError) { if let message = $0 { UIAccessibility.post(notification: .announcement, argument: message) } }
        .confirmationDialog("Discard this draft?", isPresented: $discard, titleVisibility: .visible) {
            Button("Discard draft", role: .destructive) { close(true) }
        }
        .fullScreenCover(isPresented: $markup) {
            if let image = draft.image { Markup(image: image, marks: $draft.marks).tint(accent) }
        }
        .sheet(isPresented: $reports) { Reports(api: draft.api).tint(accent) }
    }

    private var header: some View {
        HStack {
            if draft.stage == .edit {
                Button { discard = true } label: {
                    Image(systemName: "trash").font(.system(size: 19)).frame(width: 44, height: 44)
                }.accessibilityLabel("Discard draft").disabled(draft.submitting)
            } else if draft.stage == .intro {
                Button { reports = true } label: {
                    Label("Your reports", systemImage: "tray").font(.subheadline.weight(.semibold))
                        .labelStyle(ReportsLabel(compact: size.isAccessibilitySize))
                        .fixedSize(horizontal: false, vertical: true).frame(minHeight: 44)
                }.disabled(draft.busy)
            }
            Spacer()
            if editing {
                Button("Done") { editing = false }.bold().frame(minHeight: 44)
            } else if draft.stage != .recording {
                Button { close(false) } label: {
                    Image(systemName: "xmark").font(.system(size: 14, weight: .bold))
                        .foregroundStyle(Color(uiColor: .secondaryLabel)).frame(width: 32, height: 32)
                        .background(Color(uiColor: .secondarySystemBackground), in: Circle())
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Close").disabled(draft.submitting)
            }
        }.frame(minHeight: 44)
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.title2.bold()).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var intro: some View {
        heading("Tell us what happened")
        Text(size.isAccessibilitySize ? "Up to 2 minutes. It’s sent when you stop, to write a draft." : "Record up to 2 minutes. When you stop, your voice note is sent to write a draft you can edit.")
            .font(.subheadline).foregroundStyle(supportingText).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: size.isAccessibilitySize ? .infinity : 300)
        Button { Task { await draft.record() } } label: {
            VStack(spacing: 10) {
                ZStack {
                    Circle().fill(green.opacity(0.10)).frame(width: 132, height: 132)
                    Circle().fill(green).frame(width: 108, height: 108)
                    if draft.preparing { ProgressView().tint(.white) }
                    else { Image(systemName: "mic.fill").font(.system(size: 43)).foregroundStyle(.white) }
                }
                Text(draft.preparing ? "Getting ready…" : "Tap to record").font(.headline)
            }
        }.disabled(draft.preparing).accessibilityIdentifier("candor.record")
        if let message = draft.recordingMessage {
            notice(message)
            if draft.denied {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }.frame(minHeight: 44)
            }
        }
        Button { draft.recordingMessage = nil; draft.stage = .edit } label: {
            Label("Type instead", systemImage: "keyboard").font(.headline)
                .frame(maxWidth: .infinity, minHeight: 52).padding(.vertical, 2)
                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
        }.foregroundStyle(.primary).disabled(draft.preparing)
            .accessibilityIdentifier("candor.type")
    }

    @ViewBuilder private var recording: some View {
        heading("Recording")
        Text(String(format: "%d:%02d", Int(draft.seconds) / 60, Int(draft.seconds) % 60))
            .font(.largeTitle.monospacedDigit().bold())
            .accessibilityLabel("\(Int(draft.seconds)) seconds")
        HStack(spacing: 4) {
            ForEach(0..<22, id: \.self) { n in
                Capsule().fill(Double(n) < draft.level * 22 ? accent : accent.opacity(0.18))
                    .frame(maxWidth: 8, maxHeight: 40)
            }
        }.frame(height: 40).accessibilityElement().accessibilityLabel("Microphone level")
            .accessibilityValue("\(Int(draft.level * 100)) percent")
        Button { draft.stop() } label: { Label("Stop", systemImage: "stop.fill") }.buttonStyle(Primary())
        Button("Cancel") { draft.cancel() }.frame(minHeight: 44)
    }

    @ViewBuilder private var editor: some View {
        heading("Review feedback")
        VStack(alignment: .leading, spacing: 16) {
            if draft.audio != nil {
                if let message = draft.recordingMessage { notice(message) }
                HStack {
                    if draft.transcribing {
                        ProgressView()
                        Text("Writing your draft…")
                    } else {
                        Label("Recording attached", systemImage: "waveform")
                    }
                    Spacer()
                    remove("Remove recording") { draft.removeAudio() }
                }
                if let message = draft.writeError {
                    notice(message)
                    Text("Add your own words or send the recording as it is.").font(.subheadline)
                }
                if draft.transcript == nil, !draft.transcribing {
                    Button(draft.writeError == nil ? "Write my draft" : "Try again") { draft.writeUp() }
                        .frame(minHeight: 44)
                }
            }
            details.disabled(draft.transcribing).opacity(draft.transcribing ? 0.45 : 1)
        }.disabled(draft.submitting)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 16) {
            let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
            layout {
                kindButton(.bug, "Bug", "ladybug")
                kindButton(.idea, "Idea", "lightbulb")
            }
            field("Title", value: $draft.title, lines: 1...4)
            field("Details", value: $draft.body, lines: 4...10)
            if let image = draft.image {
                HStack {
                    Button { editing = false; markup = true } label: {
                        HStack(spacing: 12) {
                            AnnotatedImage(image: image, marks: draft.marks).frame(width: 50, height: 78)
                                .accessibilityHidden(true)
                            Label(size.isAccessibilitySize ? "Draw" : "Mark up screenshot", systemImage: "pencil.tip")
                                .multilineTextAlignment(.leading).font(.subheadline.bold())
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }.accessibilityLabel("Mark up screenshot").accessibilityIdentifier("candor.markup")
                    Spacer(minLength: 0)
                    remove("Remove screenshot") { draft.image = nil; draft.marks = [] }
                }.padding(8).background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
            }
            Text(disclosure).font(.footnote).foregroundStyle(supportingText).fixedSize(horizontal: false, vertical: true)
            if let message = draft.sendError { notice(message) }
            Button { editing = false; draft.send() } label: {
                if draft.submitting { ProgressView("Sending…").tint(.white) }
                else { Label(draft.sendError == nil ? "Send" : "Try again", systemImage: "paperplane.fill") }
            }.buttonStyle(Primary()).accessibilityIdentifier("candor.send")
        }
    }

    private var disclosure: String {
        var parts = ["your report"]
        if draft.audio != nil { parts.append("recording") }
        if draft.image != nil { parts.append("screenshot") }
        parts.append("app and phone details")
        return "We’ll send " + parts.formatted(.list(type: .and)) + "."
    }

    private func kindButton(_ kind: Kind, _ title: String, _ icon: String) -> some View {
        Button { draft.kind = kind } label: {
            Label(title, systemImage: icon).font(.headline)
                .frame(maxWidth: .infinity, minHeight: 48).padding(.vertical, 2)
                .foregroundStyle(kind == draft.kind ? Color.white : Color.primary)
                .background(kind == draft.kind ? green : Color(uiColor: .secondarySystemBackground),
                            in: RoundedRectangle(cornerRadius: 14))
        }.accessibilityAddTraits(kind == draft.kind ? .isSelected : [])
    }

    private func field(_ title: String, value: Binding<String>, lines: ClosedRange<Int>) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.subheadline.bold()).accessibilityHidden(true)
            TextField(title, text: value, prompt: Text(title == "Title" ? "A short summary" : "What happened?"), axis: .vertical).lineLimit(lines)
                .focused($editing).accessibilityIdentifier("candor." + title.lowercased())
                .padding(13).overlay(RoundedRectangle(cornerRadius: 14).stroke(Color(uiColor: .opaqueSeparator)))
        }
    }

    private func remove(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "xmark.circle.fill").font(.system(size: 21)).frame(width: 44, height: 44) }
            .foregroundStyle(supportingText).accessibilityLabel(title)
    }

    private func notice(_ message: String) -> some View {
        Text(verbatim: message).font(.subheadline.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            .padding(12).background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct ReportsLabel: LabelStyle {
    let compact: Bool

    func makeBody(configuration: Configuration) -> some View {
        if compact { configuration.icon.font(.system(size: 22)).accessibilityLabel("Your reports") }
        else { Label(configuration) }
    }
}

private struct Primary: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.headline).foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 52).padding(.vertical, 2)
            .background(green.opacity(configuration.isPressed ? 0.8 : 1), in: RoundedRectangle(cornerRadius: 16))
    }
}

private struct Reports: View {
    let api: API
    @State private var reports: [Report]?
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if let error {
                        Text(verbatim: error)
                        Button("Try again") { Task { await load() } }.frame(minHeight: 44)
                    } else if let reports {
                        if reports.isEmpty { Text("You haven’t sent anything yet.") }
                        ForEach(reports) { report in
                            VStack(alignment: .leading, spacing: 10) {
                                Label(report.statusLabel, systemImage: report.kind == .bug ? "ladybug" : "lightbulb")
                                    .font(.subheadline.bold()).foregroundStyle(accent)
                                Text(report.title).font(.headline)
                                Text(report.body).foregroundStyle(supportingText)
                                if let date = ISO8601DateFormatter().date(from: report.createdAt)
                                    ?? (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(report.createdAt)) {
                                    Text(date, style: .date).font(.footnote)
                                }
                                if let url = report.fix { Link("Try the fix", destination: url).buttonStyle(Primary()) }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding()
                                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
                        }
                    } else { ProgressView("Loading…") }
                }.padding()
            }
            .navigationTitle("Your reports").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .task { await load() }
        }
    }

    private func load() async {
        error = nil
        do { reports = try await api.reports() }
        catch { self.error = error.localizedDescription }
    }
}

private extension View {
    @ViewBuilder func scrollBounceBehaviorIfAvailable() -> some View {
        if #available(iOS 16.4, *) { scrollBounceBehavior(.basedOnSize) }
        else { self }
    }
}
