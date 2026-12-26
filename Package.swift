// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "NativeFans",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "NativeFans", targets: ["NativeFans"]),
        .executable(name: "NativeFansHelper", targets: ["NativeFansHelper"]),
        .executable(name: "nativefans-probe", targets: ["nativefans-probe"]),
    ],
    targets: [
        .target(
            name: "CSMC",
            path: "Sources/CSMC",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
        .target(
            name: "SMCKit",
            dependencies: ["CSMC"],
            path: "Sources/SMCKit",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
        .target(
            name: "SMCWriteKit",
            dependencies: ["CSMC", "SMCKit", "HelperProtocol"],
            path: "Sources/SMCWriteKit",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
        .target(
            name: "ThermalSensors",
            dependencies: ["CSMC", "SMCKit"],
            path: "Sources/ThermalSensors",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
        .target(
            name: "HelperProtocol",
            dependencies: ["SMCKit"],
            path: "Sources/HelperProtocol"
        ),
        .target(
            name: "FanCore",
            dependencies: ["SMCKit", "ThermalSensors", "HelperProtocol"],
            path: "Sources/FanCore"
        ),
        .executableTarget(
            name: "NativeFansHelper",
            dependencies: ["SMCWriteKit", "SMCKit", "HelperProtocol"],
            path: "Sources/NativeFansHelper",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
        .executableTarget(
            name: "NativeFans",
            dependencies: ["SMCKit", "ThermalSensors", "FanCore", "HelperProtocol"],
            path: "Sources/NativeFans",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("IOKit"),
            ]
        ),
        .executableTarget(
            name: "nativefans-probe",
            dependencies: ["SMCKit", "ThermalSensors"],
            path: "Sources/nativefans-probe"
        ),
        .target(
            name: "FanTestSupport",
            dependencies: ["FanCore", "SMCKit", "HelperProtocol"],
            path: "Tests/FanTestSupport"
        ),
        .testTarget(
            name: "ThermalSensorsTests",
            dependencies: ["ThermalSensors"],
            path: "Tests/ThermalSensorsTests"
        ),
        .testTarget(
            name: "FanCoreTests",
            dependencies: ["FanCore", "SMCKit", "ThermalSensors", "HelperProtocol", "FanTestSupport"],
            path: "Tests/FanCoreTests"
        ),
        .testTarget(
            name: "HelperTests",
            dependencies: ["HelperProtocol", "FanCore", "SMCKit", "FanTestSupport"],
            path: "Tests/HelperTests"
        ),
    ]
)
