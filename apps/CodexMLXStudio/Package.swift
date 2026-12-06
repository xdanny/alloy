// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "CodexMLXStudio",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "CodexMLXStudio", targets: ["CodexMLXStudio"])
    ],
    targets: [
        .executableTarget(
            name: "CodexMLXStudio",
            path: "Sources/CodexMLXStudio",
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
            name: "CodexMLXStudioTests",
            dependencies: ["CodexMLXStudio"],
            path: "Tests/CodexMLXStudioTests",
            resources: [.copy("Fixtures")],
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),
    ]
)
