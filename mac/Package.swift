// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "BatteryBar",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "BatteryBar", dependencies: ["FanCore"], path: "Sources/BatteryBar"),
        // Fans and temperature sensors (the SMC), shared by the app and its root helper.
        .target(name: "FanCore", path: "Sources/FanCore"),
        // The only part that runs as root: sets fan speeds. Bundled as Batron.app/Contents/MacOS/batron-fan.
        .executableTarget(name: "BatronFan", dependencies: ["FanCore"], path: "Sources/BatronFan"),
        // Desktop / Notification Center widget, bundled as Batron.app/Contents/PlugIns/BatteryWidget.appex
        .executableTarget(
            name: "BatteryWidget", path: "Sources/BatteryWidget",
            swiftSettings: [.unsafeFlags(["-application-extension"])],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-application_extension", "-Xlinker", "-e", "-Xlinker", "_NSExtensionMain"])]
        ),
    ]
)
