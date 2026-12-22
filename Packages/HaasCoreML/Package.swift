// swift-tools-version:6.0
import PackageDescription

// Vendored from third-intelligence/Haas-ASR (ondevice/coreml/swift),
// Apache-2.0, see LICENSE. Library target only (CLI/example/test targets
// of the upstream package are not needed by Subly).
let package = Package(
    name: "HaasCoreML",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "HaasCoreML", targets: ["HaasCoreML"])
    ],
    targets: [
        .target(
            name: "HaasCoreML",
            resources: [.copy("PrivacyInfo.xcprivacy")]
        )
    ],
    swiftLanguageModes: [.v5]
)
