import SwiftUI
import ObjectiveC

private var privateKey: UInt8 = 0

public extension UIView {
    var candorPrivate: Bool {
        get { objc_getAssociatedObject(self, &privateKey) as? Bool ?? false }
        set { objc_setAssociatedObject(self, &privateKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }
}

private struct PrivateArea: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let marker = UIView()
        marker.isUserInteractionEnabled = false
        marker.candorPrivate = true
        return marker
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}

public extension View {
    func candorPrivate() -> some View {
        clipped().background(PrivateArea().allowsHitTesting(false))
    }
}

@MainActor
enum Screenshot {
    static func capture(_ window: UIWindow, excluding button: UIView?) -> UIImage? {
        let size = window.bounds.size
        guard size.width.isFinite, size.height.isFinite, min(size.width, size.height) > 0 else { return nil }
        var masks = [CGRect]()
        var hidden = [CALayer]()
        func inspect(_ view: UIView) {
            let secure = (view as? UITextInputTraits)?.isSecureTextEntry == true
            if view === button || view.candorPrivate || secure {
                if !view.layer.isHidden {
                    hidden.append(view.layer)
                    view.layer.isHidden = true
                }
                if view !== button {
                    masks.append(view.convert(view.bounds, to: window).insetBy(dx: -3, dy: -3))
                }
            } else {
                view.subviews.forEach(inspect)
            }
        }
        // drawHierarchy needs the visibility change committed before it snapshots
        // the render server. An open CATransaction here can capture the old button.
        let wasHidden = button?.isHidden ?? false
        UIView.performWithoutAnimation {
            button?.isHidden = true
            inspect(window)
        }
        defer {
            UIView.performWithoutAnimation {
                hidden.forEach { $0.isHidden = false }
                button?.isHidden = wasHidden
            }
        }
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.scale = min(window.screen.scale, 1999 / max(size.width, size.height))
        // Whole pixels only. A part pixel at the edge is never drawn and shows as a black line.
        let whole = CGSize(width: floor(size.width * format.scale) / format.scale,
                           height: floor(size.height * format.scale) / format.scale)
        return UIGraphicsImageRenderer(size: whole, format: format).image { context in
            if !window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) {
                // A failed hierarchy snapshot may have left partially rendered pixels.
                context.cgContext.clear(window.bounds)
                window.layer.render(in: context.cgContext)
            }
            UIColor(white: 0.32, alpha: 1).setFill()
            masks.forEach { context.fill($0) }
        }
    }

    /// The app's own picture, or nil if it has none or takes too long.
    static func from(_ take: @escaping @MainActor () async -> UIImage?,
                     timeout: Duration = .seconds(2)) async -> UIImage? {
        var answer: CheckedContinuation<UIImage?, Never>?
        func finish(_ image: UIImage?) {
            answer?.resume(returning: image)
            answer = nil
        }
        let image = await withCheckedContinuation { continuation in
            answer = continuation
            Task { finish(await take()) }
            Task {
                try? await Task.sleep(for: timeout)
                if answer != nil { debugPrint("[Candor] takeScreenshot took too long, so there is no screenshot.") }
                finish(nil)
            }
        }
        return image.flatMap(fit)
    }

    /// Scaled down so the long side is under 2,000 pixels.
    static func fit(_ image: UIImage) -> UIImage? {
        let long = max(image.size.width, image.size.height)
        guard long.isFinite, min(image.size.width, image.size.height) > 0 else { return nil }
        guard long * image.scale > 1999 else { return image }
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.scale = 1999 / long
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in image.draw(at: .zero) }
    }

    static func jpeg(_ image: UIImage, marks: [Annotation]) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = true
        let snapshot = UIGraphicsImageRenderer(size: image.size, format: format).image { context in
            image.draw(at: .zero)
            for mark in marks { mark.draw(in: context.cgContext, size: image.size) }
        }
        for quality in [0.9, 0.7, 0.45, 0.2] {
            if let data = snapshot.jpegData(compressionQuality: quality), data.count <= 4 * 1024 * 1024 {
                return data
            }
        }
        throw FeedbackError(error: "We couldn’t attach the screenshot. Try removing it.")
    }
}

struct Annotation: Codable, Identifiable {
    struct Point: Codable {
        let x, y: CGFloat

        init(_ point: CGPoint, in size: CGSize) {
            func fraction(_ n: CGFloat, _ length: CGFloat) -> CGFloat {
                (min(1, max(0, n / max(1, length))) * 10000).rounded() / 10000
            }
            x = fraction(point.x, size.width)
            y = fraction(point.y, size.height)
        }

        func location(_ size: CGSize) -> CGPoint { CGPoint(x: x * size.width, y: y * size.height) }
    }

    enum Tool: String, Codable, CaseIterable {
        case box, arrow, highlight
        var icon: String {
            switch self {
            case .box: return "square"
            case .arrow: return "arrow.up.right"
            case .highlight: return "highlighter"
            }
        }
    }

    var id = UUID()
    let number: Int
    let tool: Tool
    var color = "#ef4444"
    let x, y: CGFloat
    var x2, y2, w, h: CGFloat?
    var points: [Point]?

    init?(tool: Tool, number: Int, points path: [Point]) {
        guard let start = path.first, let end = path.last else { return nil }
        self.number = number
        self.tool = tool
        if tool == .box {
            x = min(0.96, min(start.x, end.x))
            y = min(0.98, min(start.y, end.y))
            w = min(1 - x, max(0.04, abs(start.x - end.x)))
            h = min(1 - y, max(0.02, abs(start.y - end.y)))
        } else {
            x = start.x
            y = start.y
            if tool == .arrow { x2 = end.x; y2 = end.y }
            else { points = path }
        }
    }

    func draw(in context: CGContext, size: CGSize) {
        context.saveGState()
        defer { context.restoreGState() }
        let unit = min(size.width, size.height) / 375
        let start = CGPoint(x: x * size.width, y: y * size.height)
        context.setStrokeColor(UIColor(red: 239/255, green: 68/255, blue: 68/255, alpha: 1).cgColor)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setLineWidth(4 * unit)
        if let w, let h {
            context.stroke(CGRect(origin: start, size: CGSize(width: w * size.width, height: h * size.height)))
        } else if let x2, let y2 {
            let tip = CGPoint(x: x2 * size.width, y: y2 * size.height)
            let angle = atan2(tip.y - start.y, tip.x - start.x)
            context.move(to: start)
            context.addLine(to: tip)
            for a in [angle - 0.5, angle + 0.5] {
                context.move(to: tip)
                context.addLine(to: CGPoint(x: tip.x - cos(a) * unit * 18, y: tip.y - sin(a) * unit * 18))
            }
        } else if let points {
            context.setAlpha(0.55)
            context.setLineWidth(16 * unit)
            context.move(to: start)
            points.forEach { context.addLine(to: $0.location(size)) }
        }
        context.strokePath()
    }
}

struct AnnotatedImage: View {
    let image: UIImage
    let marks: [Annotation]

    var body: some View {
        Image(uiImage: image).resizable().scaledToFit()
            .overlay {
                Canvas { context, size in
                    context.withCGContext { cg in marks.forEach { $0.draw(in: cg, size: size) } }
                }
            }
    }
}

struct Markup: View {
    let image: UIImage
    @Binding var marks: [Annotation]
    @Environment(\.dismiss) private var dismiss
    @State private var tool = Annotation.Tool.highlight
    @State private var path = [Annotation.Point]()

    private var current: Annotation? { Annotation(tool: tool, number: marks.count + 1, points: path) }

    var body: some View {
        VStack {
            HStack {
                Button { _ = marks.popLast() } label: {
                    Image(systemName: "arrow.uturn.backward").frame(width: 44, height: 44)
                }.accessibilityLabel("Undo").disabled(marks.isEmpty)
                Spacer()
                Button("Done") { dismiss() }.bold().frame(minHeight: 44)
            }
            Spacer(minLength: 0)
            AnnotatedImage(image: image, marks: marks + [current].compactMap { $0 })
                .accessibilityLabel("Screenshot, \(marks.count) marks")
                .overlay {
                    GeometryReader { geometry in
                        Color.clear.contentShape(Rectangle())
                            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                                guard marks.count < 30 else { return }
                                // Bound the serialized path so 30 marks fit the server's 120k limit.
                                if path.count >= 120 { path = path.enumerated().compactMap { $0.offset % 2 == 0 ? $0.element : nil } }
                                path.append(.init(value.location, in: geometry.size))
                            }.onEnded { _ in
                                if let current { marks.append(current) }
                                path.removeAll()
                            })
                    }
                }
            Spacer(minLength: 0)
            if marks.count == 30 { Text("You can add up to 30 marks.").font(.footnote) }
            HStack(spacing: 24) {
                ForEach(Annotation.Tool.allCases, id: \.self) { item in
                    Button { tool = item } label: {
                        Image(systemName: item.icon).frame(width: 54, height: 48)
                            .background(tool == item ? Color.accentColor.opacity(0.2) : .clear, in: Capsule())
                    }
                    .accessibilityLabel(item.rawValue.capitalized)
                    .accessibilityAddTraits(tool == item ? .isSelected : [])
                }
            }
        }.padding().background(Color(uiColor: .secondarySystemBackground))
    }
}
