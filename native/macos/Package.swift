// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "SecurePDF", platforms: [.macOS(.v13)], products: [.executable(name: "SecurePDF", targets: ["SecurePDF"])], targets: [.executableTarget(name: "SecurePDF"), .testTarget(name: "SecurePDFTests", dependencies: ["SecurePDF"], resources: [.copy("Fixtures")])])
