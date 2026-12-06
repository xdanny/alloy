// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Alloy",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "Alloy", targets: ["Alloy"])
    ],
    targets: [
        .executableTarget(
            name: "Alloy",
            path: "Sources/Alloy",
            resources: [.process("Resources")],
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("ExistentialAny"),
                .defaultIsolation(MainActor.self),
            ],
            linkerSettings: [
                .linkedFramework("Metal"),
                .linkedFramework("Security"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        .testTarget(
            name: "AlloyTests",
            dependencies: ["Alloy"],
            path: "Tests/AlloyTests",
            resources: [.copy("Fixtures")],
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),
    ]
)
