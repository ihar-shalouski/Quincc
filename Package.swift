// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Quinnc",
    defaultLocalization: "en",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "XFilesCore", targets: ["XFilesCore"]),
        .executable(name: "Quinnc", targets: ["XFiles"])
    ],
    targets: [
        .target(name: "XFilesCore", resources: [.process("Resources")]),
        .systemLibrary(name: "CZipArchive"),
        .target(name: "XFilesMac", dependencies: ["XFilesCore", "CZipArchive"]),
        .executableTarget(name: "XFiles", dependencies: ["XFilesCore", "XFilesMac"]),
        .testTarget(name: "XFilesTests", dependencies: ["XFilesCore", "XFilesMac"])
    ]
)
