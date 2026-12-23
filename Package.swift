// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Tile",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "TileCore", targets: ["TileCore"]),
        .library(name: "TileNetwork", targets: ["TileNetwork"]),
        .library(name: "TileComposeCore", targets: ["TileComposeCore"]),
        .library(name: "TileCompose", targets: ["TileCompose"]),
    ],
    dependencies: [
        .package(path: "../MetalCompose/MetalCompose"),
    ],
    targets: [
        // Platform-free image loading core: models, two-tier memory cache, atomic disk cache,
        // Nuke-style coalescing pipeline, Coil-style component registry, ImageIO + pure-Swift decoders.
        .target(
            name: "TileCore",
            dependencies: []
        ),
        // Cross-platform HTTP fetcher (URLSession on Apple / FoundationNetworking on Linux & Windows,
        // plus pluggable NetworkClient for Android/NIO/custom transports), Cache-Control, ETag/304.
        .target(
            name: "TileNetwork",
            dependencies: ["TileCore"]
        ),
        // MetalComposeRuntime bindings: LocalImageLoader, SingletonImageLoader, AsyncImageController
        // (RememberObserver + MutableState), ConstraintsSizeResolver. Builds on iOS/macOS/Android/Linux/Windows.
        .target(
            name: "TileComposeCore",
            dependencies: [
                "TileCore",
                .product(name: "MetalComposeRuntime", package: "MetalCompose"),
            ]
        ),
        // Full MetalCompose UI layer: AsyncImage, SubcomposeAsyncImage, AsyncImagePainter,
        // CrossfadePainter, and ImageBitmap bridge with off-main prepareToDraw().
        .target(
            name: "TileCompose",
            dependencies: [
                "TileCore",
                "TileNetwork",
                "TileComposeCore",
                .product(name: "MetalComposeRuntime", package: "MetalCompose"),
                .product(name: "MetalCompose", package: "MetalCompose"),
            ]
        ),
        .testTarget(
            name: "TileCoreTests",
            dependencies: ["TileCore"]
        ),
        .testTarget(
            name: "TileNetworkTests",
            dependencies: ["TileNetwork", "TileCore"]
        ),
        .testTarget(
            name: "TileComposeCoreTests",
            dependencies: [
                "TileComposeCore",
                "TileCore",
                .product(name: "MetalComposeRuntime", package: "MetalCompose"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
