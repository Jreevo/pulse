// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Pulse",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "PulseSensorsC",
            path: "Sources/PulseSensorsC",
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]
        ),
        .target(name: "PulseFanCore", dependencies: ["PulseSensorsC"], path: "Sources/PulseFanCore"),
        .executableTarget(
            name: "PulseFanHelper",
            dependencies: ["PulseFanCore"],
            path: "Sources/PulseFanHelper",
            linkerSettings: [.linkedFramework("Security"), .linkedFramework("SystemConfiguration")]
        ),
        .executableTarget(
            name: "Pulse",
            dependencies: ["PulseSensorsC", "PulseFanCore"],
            path: "Sources/Pulse",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("CoreWLAN"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("UserNotifications"),
            ]
        ),
        .testTarget(name: "PulseFanCoreTests", dependencies: ["PulseFanCore"], path: "Tests/PulseFanCoreTests"),
        .testTarget(name: "PulseTests", dependencies: ["Pulse"], path: "Tests/PulseTests"),
    ]
)
