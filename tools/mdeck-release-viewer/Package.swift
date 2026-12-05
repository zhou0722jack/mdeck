// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "MDeckReleaseViewer",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "MDeckReleaseViewer", targets: ["MDeckReleaseViewer"])
    ],
    targets: [
        .executableTarget(
            name: "MDeckReleaseViewer",
            path: "Sources/MDeckReleaseViewer"
        )
    ]
)
