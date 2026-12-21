// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Cantrip",
    platforms: [.macOS(.v14)],
    dependencies: [
        // libsodium for the cluster's sealed boxes and device signatures (design decision 5).
        .package(url: "https://github.com/jedisct1/swift-sodium.git", exact: "0.9.1"),
    ],
    targets: [
        .target(
            name: "CantripCluster",
            dependencies: [.product(name: "Clibsodium", package: "swift-sodium")],
            path: "Sources/CantripCluster"
        ),
        .executableTarget(
            name: "Cantrip",
            dependencies: ["CantripCluster"],
            path: "Sources/Cantrip"
        ),
        .testTarget(
            name: "DuplexVoiceTests",
            dependencies: ["Cantrip"],
            path: "Tests/DuplexVoiceTests"
        ),
        .testTarget(
            name: "ClusterHostTests",
            dependencies: ["Cantrip", "CantripCluster"],
            path: "Tests/ClusterHostTests"
        ),
        .testTarget(
            name: "ClusterKernelTests",
            dependencies: ["CantripCluster"],
            path: "Tests/ClusterKernelTests"
        ),
    ]
)
