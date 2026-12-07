# Working on Quinnc

[README.md](README.md) covers setup and user commands. [CONTRIBUTING.md](CONTRIBUTING.md) covers contribution and verification expectations. [docs/architecture.md](docs/architecture.md) describes module boundaries, file operation guarantees, and how to add a platform. Update these documents when behavior, build paths, or operation guarantees change.

Write project documentation, code comments, and user-facing copy in English. Use `Localization.text` for UI strings.

## Where to make changes

- `Sources/QuinncCore/FileSystem.swift` defines the models, filesystem contract, and cancellation token.
- `Sources/QuinncCore/Resources/en.lproj/Localizable.strings` contains the English UI strings and messages.
- `Sources/QuinncCore/FilePreview.swift` and `Sources/Quinnc/PreviewWindow.swift` handle bounded reads, format detection, hex output, and the F3 preview window.
- `Sources/QuinncCore/FolderUsage.swift` and `Sources/Quinnc/PropertiesWindow.swift` define folder size statistics and the cancellable Properties window.
- `Sources/QuinncCore/FolderSizeCache.swift` holds completed folder sizes shared by both panes for the current session.
- `Sources/QuinncCore/FileOperations.swift` sequences file operations and manages undo history.
- `Sources/QuinncMac/MacFileSystem.swift` handles directory listing, file types, atomic moves, and the macOS Trash.
- `Sources/QuinncMac/ZipFileSystem.swift` handles virtual ZIP paths, browsing, and file operations. `ZipReader.swift`, `ZipWriter.swift`, and `Sources/CZipArchive` handle streaming I/O. `ZipRevision.swift` handles atomic archive replacement and version history.
- `Sources/Quinnc/Appearance.swift` and `SettingsWindow.swift` define the color schemes, interface sizes, and Settings window. See [docs/appearance.md](docs/appearance.md) for the research and contrast measurements.
- `Sources/Quinnc/App.swift` assembles the main window and handles global commands, keyboard shortcuts, and operation status.
- `Sources/Quinnc/FileDialogs.swift` provides transfer conflicts, editable Copy and Move destinations, Trash confirmation, and the New Folder dialog.
- `Sources/Quinnc/SearchWindow.swift` handles background recursive search, incremental results, and reveal. `Sources/QuinncCore/FileNameMask.swift` defines mask matching.
- `Sources/Quinnc/Pane.swift` handles navigation, background listing, sorting, table cells, and inline renaming.
- `Sources/Quinnc/FileDragPromise.swift` supplies file URLs and promises for drag-out to other macOS apps.
- `Tests/QuinncTests` covers the core and the real filesystem. Each filesystem test uses its own temporary directory.
- `scripts/build.sh` and `scripts/Info.plist` package the local `dist/Quinnc.app` build.

## Verifying changes

1. Run `swift test`.
2. Run `./scripts/build.sh` and open `dist/Quinnc.app` to check the UI.
3. When changing a file operation, check successful completion, name conflicts, batch cancellation, and undo. Use disposable test files for Trash checks.

Run filesystem I/O on background queues. Route disk mutations through `FileOperations`. Copy and move adapters must prevent overwrites. Changes that reach disk before cancellation must get an undo entry when the system provides enough information to restore them. New platforms use a separate adapter and UI over `QuinncCore`.
