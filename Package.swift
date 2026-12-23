// swift-tools-version:6.1
import PackageDescription

// Where MetalCompose is: next to this package, or where METALCOMPOSE_PATH says.
let metalCompose = Context.environment["METALCOMPOSE_PATH"] ?? "../MetalCompose/MetalCompose"

// Tile uses Foundation and URLSession wherever it can: the trait "Foundation" is on unless every package that
// depends on Tile turns it off. An Android or Linux app that keeps Foundation out (it brings tens of MB of ICU
// data) depends on Tile with `traits: []`, and Tile then uses MetalCompose's ComposeFoundation and ComposeHttp.
// Apple platforms always use Foundation. SwiftPM can't name a dependency for a trait that is off, so these two
// are listed for both; with the trait on Tile doesn't import them.
let noFoundation: [Target.Dependency] = ["ComposeFoundation", "ComposeHttp"].map {
    .product(name: $0, package: "MetalCompose", condition: .when(platforms: [.android, .linux]))
}

let package = Package(
    name: "Tile",
    platforms: [.iOS(.v17), .macOS(.v14), .tvOS(.v17), .macCatalyst(.v17)],
    products: [
        .library(name: "TileCore", targets: ["TileCore"]),
        .library(name: "TileCompose", targets: ["TileCompose"]),
    ],
    traits: [
        .trait(name: "Foundation", description: "Use Foundation and URLSession, also on Android and Linux."),
        .default(enabledTraits: ["Foundation"]),
    ],
    dependencies: [
        .package(name: "MetalCompose", path: metalCompose),
    ],
    targets: [
        // Cross-platform image loading core + HTTP networking (iOS, macOS, Android, Linux, Windows).
        // Zero UI or Compose dependencies.
        .target(
            name: "TileCore",
            dependencies: noFoundation
        ),
        // MetalCompose UI & runtime bindings: LocalImageLoader, AsyncImageController,
        // ConstraintsSizeResolver, AsyncImagePainter, CrossfadePainter, AsyncImage, SubcomposeAsyncImage.
        .target(
            name: "TileCompose",
            dependencies: [
                "TileCore",
                .product(name: "MetalComposeRuntime", package: "MetalCompose"),
                .product(name: "MetalCompose", package: "MetalCompose"),
            ] + noFoundation
        ),
        .testTarget(
            name: "TileCoreTests",
            dependencies: ["TileCore"] + noFoundation
        ),
        .testTarget(
            name: "TileComposeTests",
            dependencies: [
                "TileCompose",
                "TileCore",
                .product(name: "MetalComposeRuntime", package: "MetalCompose"),
            ] + noFoundation
        ),
    ],
    swiftLanguageModes: [.v6]
)
