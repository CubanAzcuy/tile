// swift-tools-version:6.0
import PackageDescription

// Where SwiftMultiplatform is: next to this package, or where SWIFT_MULTIPLATFORM_PATH says.
let swiftMultiplatform = Context.environment["SWIFT_MULTIPLATFORM_PATH"] ?? "../swift-multiplatform"

// Tile uses Foundation and URLSession when the app has Foundation anyway, and always on Apple. SwiftMultiplatform's
// compose-android and compose-linux find that out and set COMPOSE_FOUNDATION; unset, as with a plain `swift build`,
// it is 1. With 0 Tile uses SwiftMultiplatform's SwiftMultiplatformFoundation and SwiftMultiplatformHttp on Android and Linux (Foundation
// brings tens of MB of ICU data).
let foundation = Context.environment["COMPOSE_FOUNDATION"] != "0"
let noFoundation: [Target.Dependency] = foundation ? [] : ["SwiftMultiplatformFoundation", "SwiftMultiplatformHttp"].map {
    .product(name: $0, package: "SwiftMultiplatform", condition: .when(platforms: [.android, .linux]))
}
let settings: [SwiftSetting] = foundation ? [] : [.define("TILE_NO_FOUNDATION")]

let package = Package(
    name: "Tile",
    platforms: [.iOS(.v17), .macOS(.v14), .tvOS(.v17), .macCatalyst(.v17)],
    products: [
        .library(name: "TileCore", targets: ["TileCore"]),
        .library(name: "TileUI", targets: ["TileUI"]),
    ],
    dependencies: [
        .package(name: "SwiftMultiplatform", path: swiftMultiplatform),
    ],
    targets: [
        // Cross-platform image loading core + HTTP networking (iOS, macOS, Android, Linux, Windows).
        // Zero UI or Compose dependencies.
        .target(
            name: "TileCore",
            dependencies: noFoundation,
            swiftSettings: settings
        ),
        // SwiftMultiplatform UI & runtime bindings: LocalImageLoader, AsyncImageController,
        // ConstraintsSizeResolver, AsyncImagePainter, CrossfadePainter, AsyncImage, SubcomposeAsyncImage.
        .target(
            name: "TileUI",
            dependencies: [
                "TileCore",
                .product(name: "SwiftMultiplatformRuntime", package: "SwiftMultiplatform"),
                .product(name: "SwiftMultiplatform", package: "SwiftMultiplatform"),
            ] + noFoundation,
            swiftSettings: settings
        ),
        .testTarget(
            name: "TileCoreTests",
            dependencies: ["TileCore"] + noFoundation,
            swiftSettings: settings
        ),
        .testTarget(
            name: "TileUITests",
            dependencies: [
                "TileUI",
                "TileCore",
                .product(name: "SwiftMultiplatformRuntime", package: "SwiftMultiplatform"),
            ] + noFoundation,
            swiftSettings: settings
        ),
    ],
    swiftLanguageModes: [.v6]
)
