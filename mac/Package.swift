// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "BatteryBar",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "BatteryBar", path: "Sources/BatteryBar"),
        // Desktop / Notification Center widget, bundled as Batron.app/Contents/PlugIns/BatteryWidget.appex
        .executableTarget(
            name: "BatteryWidget", path: "Sources/BatteryWidget",
            swiftSettings: [.unsafeFlags(["-application-extension"])],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-application_extension", "-Xlinker", "-e", "-Xlinker", "_NSExtensionMain"])]
        ),
    ]
)
