// swift-tools-version:6.0
import PackageDescription

// Foundation and CryptoKit only; the rules here run in hooks, so they must start fast and must
// not link the app. `scripts/test-guidekit.sh` runs this package's tests.
let package = Package(
    name: "GuideKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "GuideKit", targets: ["GuideKit"]),
    ],
    targets: [
        .target(name: "GuideKit"),
        // Fixtures are read by path (#filePath), not bundled, so SwiftPM must not treat them as resources.
        .testTarget(name: "GuideKitTests", dependencies: ["GuideKit"], exclude: ["Fixtures"]),
    ]
)
