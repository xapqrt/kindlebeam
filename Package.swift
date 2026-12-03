// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "KindleBeam",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "KindleBeam", targets: ["KindleBeam"])
    ],
    targets: [
        .executableTarget(
            name: "KindleBeam",
            path: "Sources/KindleBeam"
        )
    ]
)
