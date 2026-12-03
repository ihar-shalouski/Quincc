// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Quinnc",
    defaultLocalization: "en",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "QuinncCore", targets: ["QuinncCore"]),
        .executable(name: "Quinnc", targets: ["Quinnc"])
    ],
    targets: [
        .target(name: "QuinncCore", resources: [.process("Resources")]),
        .systemLibrary(name: "CZipArchive"),
        .target(name: "QuinncMac", dependencies: ["QuinncCore", "CZipArchive"]),
        .executableTarget(name: "Quinnc", dependencies: ["QuinncCore", "QuinncMac"]),
        .testTarget(name: "QuinncTests", dependencies: ["QuinncCore", "QuinncMac"])
    ]
)
