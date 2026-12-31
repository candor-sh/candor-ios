// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Candor",
    platforms: [.iOS(.v16)],
    products: [.library(name: "Candor", targets: ["Candor"])],
    targets: [
        .target(name: "Candor", resources: [.process("PrivacyInfo.xcprivacy")]),
        .testTarget(name: "CandorTests", dependencies: ["Candor"])
    ]
)
