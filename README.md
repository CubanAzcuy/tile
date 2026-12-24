# Tile

Loads images for [Swift Multiplatform](https://github.com/CubanAzcuy/swift-multiplatform) apps on iPhone, iPad, Mac, Apple TV, Android and Linux.
Its API follows Coil 3.

```swift
import MetalCompose
import MetalComposeRuntime
import TileCompose
import TileCore

@Composable
func Poster(url: String) {
    AsyncImage(request: ImageRequest(urlString: url), contentDescription: "Poster",
               modifier: Modifier.empty.size(120), contentScale: .crop, crossfadeMillis: 200)
}
```

An image without a size of its own is decoded at the size it is shown with. Loading never recomposes the caller.

| Module | What it is |
|---|---|
| `TileCore` | The loader, memory and disk cache, network, decoders and transformations. No UI |
| `TileCompose` | `AsyncImage`, `SubcomposeAsyncImage`, `rememberAsyncImagePainter`, `LocalImageLoader` and the loader an app shares |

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

## Build and test

Tile looks for the core library in `../MetalCompose/MetalCompose`, or where `METALCOMPOSE_PATH` says.

```
METALCOMPOSE_PATH=/path/to/MetalCompose swift test
```

On Android and Linux, `COMPOSE_FOUNDATION=0` builds it without Foundation, which keeps an app much smaller. The app's build tools set it by themselves.
