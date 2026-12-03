# Contributing to Quinnc

## Build and test

Use macOS 13 or later with Xcode or the Command Line Tools and Swift 5.9 or later.

```sh
swift test
./scripts/build.sh
open dist/Quinnc.app
```

Tests create disposable files and archives in temporary directories. Trash integration tests require access to the system Trash. Use disposable files for manual tests involving Trash, replacement, or undo.

## Making changes

- See [AGENTS.md](AGENTS.md) for the source map and [the architecture notes](docs/architecture.md) for module boundaries and file operation guarantees.
- Run filesystem I/O off the UI thread and route file mutations through `FileOperations`. For mutation changes, verify success, name conflicts, cancellation, and undo.
- Write documentation, comments, and UI copy in English. Add UI strings to the localization resources. Update the [README](README.md) when user-facing behavior changes.
- Keep build output, editor state, credentials, local settings, and personal paths out of commits. Use generated fixtures for tests and examples.

In the pull request, summarize the behavior change and list the tests and manual checks you ran.
