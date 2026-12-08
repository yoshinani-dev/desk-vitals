// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "desk-vitals",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "DeskVitals", targets: ["DeskVitals"])],
    targets: [.executableTarget(name: "DeskVitals")],
    swiftLanguageModes: [.v5]
)
