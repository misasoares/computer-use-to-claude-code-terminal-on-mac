// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "MacComputerUse",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "MacComputerUse", path: "Sources/MacComputerUse")
    ]
)
