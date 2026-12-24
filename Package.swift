// swift-tools-version:6.0
import PackageDescription

// Where MetalCompose is: next to this package, or where METALCOMPOSE_PATH says.
let metalCompose = Context.environment["METALCOMPOSE_PATH"] ?? "../MetalCompose/MetalCompose"

// Tile uses Foundation and URLSession when the app has Foundation anyway, and always on Apple. MetalCompose's
// compose-android and compose-linux find that out and set COMPOSE_FOUNDATION; unset, as with a plain `swift build`,
// it is 1. With 0 Tile uses MetalCompose's ComposeFoundation and ComposeHttp on Android and Linux (Foundation
// brings tens of MB of ICU data).
let foundation = Context.environment["COMPOSE_FOUNDATION"] != "0"
let noFoundation: [Target.Dependency] = foundation ? [] : ["ComposeFoundation", "ComposeHttp"].map {
    .product(name: $0, package: "MetalCompose", condition: .when(platforms: [.android, .linux]))
}
let settings: [SwiftSetting] = foundation ? [] : [.define("TILE_NO_FOUNDATION")]

let package = Package(
    name: "Tile",
    platforms: [.iOS(.v17), .macOS(.v14), .tvOS(.v17), .macCatalyst(.v17)],
    products: [
        .library(name: "TileCore", targets: ["TileCore"]),
        .library(name: "TileCompose", targets: ["TileCompose"]),
    ],
    dependencies: [
        .package(name: "MetalCompose", path: metalCompose),
    ],
    targets: [
        // Cross-platform image loading core + HTTP networking (iOS, macOS, Android, Linux, Windows).
        // Zero UI or Compose dependencies.
        .target(
            name: "TileCore",
            dependencies: noFoundation,
            swiftSettings: settings
        ),
        // MetalCompose UI & runtime bindings: LocalImageLoader, AsyncImageController,
        // ConstraintsSizeResolver, AsyncImagePainter, CrossfadePainter, AsyncImage, SubcomposeAsyncImage.
        .target(
            name: "TileCompose",
            dependencies: [
                "TileCore",
                .product(name: "MetalComposeRuntime", package: "MetalCompose"),
                .product(name: "MetalCompose", package: "MetalCompose"),
            ] + noFoundation,
            swiftSettings: settings
        ),
        .testTarget(
            name: "TileCoreTests",
            dependencies: ["TileCore"] + noFoundation,
            swiftSettings: settings
        ),
        .testTarget(
            name: "TileComposeTests",
            dependencies: [
                "TileCompose",
                "TileCore",
                .product(name: "MetalComposeRuntime", package: "MetalCompose"),
            ] + noFoundation,
            swiftSettings: settings
        ),
    ],
    swiftLanguageModes: [.v6]
)
