// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Tile",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "TileCore", targets: ["TileCore"]),
        .library(name: "TileCompose", targets: ["TileCompose"]),
    ],
    dependencies: [
        .package(path: "../MetalCompose/MetalCompose"),
    ],
    targets: [
        // Cross-platform image loading core + HTTP networking (iOS, macOS, Android, Linux, Windows).
        // Zero UI or Compose dependencies.
        .target(
            name: "TileCore",
            dependencies: []
        ),
        // MetalCompose UI & runtime bindings: LocalImageLoader, AsyncImageController,
        // ConstraintsSizeResolver, AsyncImagePainter, CrossfadePainter, AsyncImage, SubcomposeAsyncImage.
        .target(
            name: "TileCompose",
            dependencies: [
                "TileCore",
                .product(name: "MetalComposeRuntime", package: "MetalCompose"),
                .product(name: "MetalCompose", package: "MetalCompose"),
            ]
        ),
        .testTarget(
            name: "TileCoreTests",
            dependencies: ["TileCore"]
        ),
        .testTarget(
            name: "TileComposeTests",
            dependencies: [
                "TileCompose",
                "TileCore",
                .product(name: "MetalComposeRuntime", package: "MetalCompose"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
