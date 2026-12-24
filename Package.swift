// swift-tools-version:6.0
import PackageDescription

// The neighbours come from GitHub, or from the folder SWIFT_MULTIPLATFORM_LOCAL, where each has its repo's name.
func library(_ repo: String) -> Package.Dependency {
    Context.environment["SWIFT_MULTIPLATFORM_LOCAL"].map { .package(path: "\($0)/\(repo)") } ?? .package(url: "https://github.com/CubanAzcuy/\(repo).git", branch: "main")
}

// Tile uses Foundation and URLSession when the app has Foundation anyway, and always on Apple. SwiftMultiplatform's
// compose-android and compose-linux find that out and set COMPOSE_FOUNDATION; unset, as with a plain `swift build`,
// it is 1. With 0 Tile uses SwiftMultiplatform's SwiftMultiplatformFoundation and SwiftMultiplatformHttp on Android and Linux (Foundation
// brings tens of MB of ICU data).
let foundation = Context.environment["COMPOSE_FOUNDATION"] != "0"
let noFoundation: [Target.Dependency] = foundation ? [] : [("SwiftMultiplatformFoundation", "swift-multiplatform"), ("SwiftMultiplatformHttp", "swift-multiplatform-http")].map {
    .product(name: $0.0, package: $0.1, condition: .when(platforms: [.android, .linux]))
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
        library("swift-multiplatform"),
    ] + (foundation ? [] : [library("swift-multiplatform-http")]),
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
                .product(name: "SwiftMultiplatformRuntime", package: "swift-multiplatform"),
                .product(name: "SwiftMultiplatform", package: "swift-multiplatform"),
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
                .product(name: "SwiftMultiplatformRuntime", package: "swift-multiplatform"),
            ] + noFoundation,
            swiftSettings: settings
        ),
    ],
    swiftLanguageModes: [.v6]
)
