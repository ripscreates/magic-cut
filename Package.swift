// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MagicCut",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "MagicCut", targets: ["MagicCut"]),
        .executable(name: "CutCoreChecks", targets: ["CutCoreChecks"])
    ],
    targets: [
        .target(name: "CutCore"),
        .executableTarget(name: "MagicCut", dependencies: ["CutCore"]),
        .executableTarget(name: "CutCoreChecks", dependencies: ["CutCore"])
    ]
)
