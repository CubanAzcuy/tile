---
name: compose-ui
description: Write and review Compose UI in Swift (Swift Multiplatform, `import SwiftMultiplatform`) - composables, state and remember, effects and their keys, modifiers, lazy lists, skipping, previews. Use when adding or changing a @Composable, or reviewing such a change.
---

# Compose UI in Swift

The names and behaviour are Jetpack Compose's. This page says how to write them in Swift here. If a name does not compile, look in
`Sources/` of the installed package: the library changes often.

When you are done, run the checks from the repo and fix what they say:

    ../swift-multiplatform-tools/lint/check.sh

## Fix

1. `../swift-multiplatform-tools/lint/check.sh fix` formats and corrects what a tool can, in the changed files.
   Lines are 100 columns; a chain of two or more calls has each `.call()` on its own line, the base on the first.
2. `../swift-multiplatform-tools/lint/check.sh explain` shows each Compose finding with why and how. No Compose rule is fixed
   automatically: change each by judgment. A `remember` or a key in the wrong place changes what the app does.
3. Run the tests, then `check.sh` again.

## Composables

- `@Composable func Name(...)`. One that emits UI is PascalCase and returns nothing. One that returns a value is camelCase (`rememberThing`).
- Composition may run often, in any order, and be thrown away. The body only describes UI: no `Task { }`, no `await`, no writing to
  state it has just read, no I/O.
- Hoist state: pass the value down and an `onChange` closure up. Keep state in the composable only when no one else needs it.

## Modifier parameter

- Every composable that emits one thing takes `modifier: Modifier = .empty`, as its first optional parameter.
- Apply it once, to the outermost element, and start your own chain from it: `Column(modifier.fillMaxWidth()) { ... }`.
- Order matters: `.padding().background()` and `.background().padding()` are not the same.

## State and remember

```swift
let count = remember { mutableStateOf(0) }                 // lost when the composable leaves
let query = rememberSaveable { mutableStateOf("") }        // also survives the process being restarted
let sorted = remember(movies) { movies.sorted() }          // made again when the key changes
let showButton = remember { computedStateOf { scroll.value > 0 } }
```

- `mutableStateOf` in a composable without `remember` starts over on every recomposition.
- Everything a `remember` block reads that can change is a key.
- A condition on something that changes every frame goes in `computedStateOf`; `derivedStateOf` for a heavy calculation read many times.

## Effects and keys

| For | Use |
|---|---|
| Suspending work tied to what is on screen | `LaunchedEffect(key) { _ in ... }` |
| Register, and undo when leaving | `DisposableEffect(key) { ...; return { ... } }` |
| Tell code outside Compose after a recomposition | `SideEffect { ... }`, or with keys |
| Work started by a tap | `rememberCoroutineScope()`, then `scope.launch` in the callback |

- The key is every input the effect reads. Not `true`, `false` or `nil`.
- A value a long effect should see the latest of, without starting again: `rememberUpdatedState(value)`.
- Check `Task.isCancelled` in loops, and don't swallow `CancellationError`.
- Streams: `collectAsState(sequence, initial:)`, or `collectAsStateWithLifecycle` to stop while in the background.

## Lists

```swift
LazyColumn { list in
    list.items(movies, key: { $0.id }, contentType: { _ in "movie" }) { movie in MovieRow(movie) }
}
```

- Lazy lists always get a `key`, stable and unique (`String`, integer, `UUID`), and a `contentType` when rows differ.
- A plain `for` loop that emits composables wraps each in `key(item.id) { ... }`.
- Don't put a lazy list inside a scroll of the same direction.

## Recomposition and skipping

A composable is skipped when all its parameters equal last time's: `Equatable` by `==`, classes by identity, other structs field by
field, closures by what they capture.

- Make models `Equatable` structs. A class that changes inside looks unchanged: keep what changes in `mutableStateOf`.
- Inline closures as parameters are fine. A capture that is new on every pass makes the closure new.
- Read fast-changing values as late as possible, in a block: `.offset { CGPoint(x: x.value, y: 0) }`, `.graphicsLayer { $0.alpha = a.value }`.
- A composable that runs again is not a bug by itself. Measure a release build before changing code for speed.

## Previews

```swift
@PreviewLightDark
@Preview(name: "Large text", fontScale: 1.5, showBackground: true)
@Composable
func MovieRowPreview() {
    MovieRow(Movie.sample)
}
```

- A preview takes sample data, not a database or the network. Several values come through `parameter:` with a `PreviewParameterProvider`.

## Review

Go through the change and check: naming; the `modifier` parameter; `remember` and its keys; effect keys and clean-up; list keys;
work in the body; models that are not `Equatable`; touch targets and `contentDescription`; a preview for new UI.
