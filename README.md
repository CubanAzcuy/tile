# Tile

[![License: Apache 2.0](https://img.shields.io/badge/license-Apache_2.0-blue)](LICENSE)
![State: experimental](https://img.shields.io/badge/state-experimental-orange)

Image loading for [Swift Multiplatform](https://github.com/CubanAzcuy/swift-multiplatform) apps on iPhone, iPad, Mac, Apple TV, Android and Linux. The API follows [Coil 3](https://github.com/coil-kt/coil).

> [!WARNING]
> **Vibe coded and highly experimental.** Almost all of this code was written by AI, directed by one person. It is not ready for real products:
> expect bugs, missing parts and changes that break your code without notice.

```swift
import SwiftMultiplatform
import SwiftMultiplatformRuntime
import TileUI
import TileCore

@Composable
func Poster(url: String) {
    AsyncImage(
        request: ImageRequest(urlString: url),
        contentDescription: "Poster",
        modifier: Modifier.empty.size(120),
        contentScale: .crop,
        crossfadeMillis: 200
    )
}
```

An image without a size of its own is decoded at the size it is shown with. Loading never recomposes the caller.

## Examples

**While it loads, and if it fails.** Give painters:

```swift
AsyncImage(
    urlString: url,
    contentDescription: "Poster",
    modifier: Modifier.empty.size(120),
    placeholder: ColorPainter(Color(0xFFE0E0E0)),
    error: ColorPainter(Color(0xFFB3261E)),
    contentScale: .crop
)
```

**Your own composables for each state:**

```swift
SubcomposeAsyncImage(
    request: ImageRequest(urlString: url),
    contentDescription: "Poster",
    modifier: Modifier.empty.size(120),
    loading: { _ in
        CircularProgressIndicator()
    },
    error: { _, _ in
        BasicText("No picture")
    }
)
```

**A round picture from a server that wants a token:**

```swift
var request = ImageRequest(urlString: url)
    .transformations([CircleCropTransformation()])
request.headers = ["Authorization": "Bearer \(token)"]

AsyncImage(
    request: request,
    contentDescription: "Profile picture",
    modifier: Modifier.empty.size(48)
)
```

**One loader for the whole app.** Set it once, at start:

```swift
SingletonImageLoader.set(
    ImageLoaderBuilder()
        .platformDefaults()
        .maxConcurrentFetches(8)
        .build()
)
```

**Without UI,** with `TileCore` alone:

```swift
let loader = ImageLoaderBuilder()
    .platformDefaults()
    .build()

switch await loader.execute(ImageRequest(urlString: url)) {
case .success:
    print("Loaded, and now in the cache")
case .failure:
    print("Failed")
}
```

## What it does

- **Shares work:** the same image asked for twice is loaded once. It is cancelled only when nobody wants it any more.
- **Two caches:** memory, by size in bytes, and disk, following HTTP's cache headers.
- **Formats:** each platform's own decoder on Apple and Android, and Skia on Linux. PNG, GIF, BMP and PPM can also be decoded in plain Swift.
- **Parts you can replace:** fetchers, decoders, caches, the network client and transformations.

```swift
let loader = ImageLoaderBuilder()
    .platformDefaults()          // the system's decoders and a disk cache, on Android and Linux
    .maxConcurrentFetches(8)
    .build()
```

## Add it to an app

```swift
.package(url: "https://github.com/CubanAzcuy/tile.git", branch: "main")
```

| Module | What it is |
|---|---|
| `TileCore` | The loader, memory and disk cache, network, decoders and transformations. No UI |
| `TileUI` | `AsyncImage`, `SubcomposeAsyncImage`, `rememberAsyncImagePainter`, `LocalImageLoader` and the loader an app shares |

## Build and test

To work on several of these repos at once, put them side by side under their own names and set `SWIFT_MULTIPLATFORM_LOCAL` to that folder. Without it the
neighbours come from GitHub.

```
swift test
```

On Android and Linux, `COMPOSE_FOUNDATION=0` builds it without Foundation, which keeps an app much smaller. Set it when you build the app.

## License

[Apache License 2.0](LICENSE).

Want to help? See [Contributing](CONTRIBUTING.md).
