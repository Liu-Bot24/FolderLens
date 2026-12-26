// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "FolderLens",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "FolderLens", targets: ["FolderLens"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.5.0"),
    ],
    targets: [
        .target(name: "FolderLensCore", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        .executableTarget(
            name: "FolderLens",
            dependencies: ["FolderLensCore"]
        ),
        .executableTarget(name: "FolderLensFixtures"),
        .executableTarget(name: "FolderLensBench", dependencies: ["FolderLensCore"]),
        .testTarget(
            name: "FolderLensCoreTests",
            dependencies: ["FolderLensCore"]
        ),
    ]
)
