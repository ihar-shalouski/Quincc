# Quinnc architecture

## Module boundaries

```text
Quinnc (AppKit) ──► QuinncCore (commands, history, filesystem contract)
       └──────────► QuinncMac ──► QuinncCore
                         └──────► CZipArchive
```

The entry point creates the filesystem adapter and passes it to the window. Both panes and the command runner use the same `FileSystem` interface. The core uses Swift, Foundation, and Dispatch. AppKit, Uniform Type Identifiers, and Darwin calls live in the UI and platform adapter. The app needs no additional frameworks or background processes.

Each pane has a serial queue for reads. The app stores each pane’s last successfully loaded path separately in `UserDefaults`. On launch, the same read queue tries the saved path and falls back to the home folder if it cannot load that path. Failed or canceled navigation leaves the saved path as it was. Navigation or refresh requests signal cancellation to the previous request and ignore any stale result. The table creates and reuses cells for visible rows only. The model stores metadata for a single directory level. The Size column uses the shared cache for folder totals. The date column shows the last modification time.

`FileOperations` uses one serial queue to coordinate mutations from both panes. Other processes can independently change files on disk. The source can therefore change while Quinnc is working with it.

## File mutations

| Command | How it works | Undo |
| --- | --- | --- |
| Copy | Copy into a private staging directory on the destination volume, then publish the complete item with an atomic rename that prevents overwrites. | Send the copy to the Trash. |
| Move on one volume | Rename atomically without replacing an existing item. | Move the item back to its original path. |
| Move across volumes | Publish the copy, verify the source identity, then send the original to its volume's Trash. If the second step fails, the copy remains available for undo. | Restore the original from the Trash, then send the copy to the Trash. |
| Create folder | Use atomic `mkdir` without replacing an item on disk, or add a directory entry to a ZIP archive. | Send the empty folder to the Trash or restore the previous ZIP version. |
| Rename | Use the same atomic rename within the current directory. | Restore the previous name. |
| Move to Trash | Use the system `FileManager.trashItem` operation. | Move the item back from its known Trash path. |

The AppKit UI owns confirmation dialogs. After confirmation, it passes the full destination path for a single item or the destination directory for a batch. Canceling the dialog leaves the files untouched.

On a Copy or Move collision, the serialized worker pauses for the AppKit sheet. The decision can apply to future collisions in the batch. Keep Both retries the ordinary non-overwriting transfer with numbered destination names. Replace rejects overlapping source and destination trees. It checks the destination version before displacement. The macOS adapter moves the old destination into a private sibling directory before sending it to the Trash and recording its recovery path. The ZIP adapter retains the previous archive revision. If the replacement transfer fails or is stopped, the runner reverses its completed steps and restores the old destination. If recovery is also blocked, the unfinished steps remain in undo history. Undo and recovery never overwrite an occupied path.

Copies preserve metadata and use cloning where the filesystem supports it. Symbolic links remain links. Directory copies are recursive, and hard-linked entries within the tree can become independent copies. The adapter rejects a destination inside the source directory, including when a symbolic link resolves there. [Apple copyfile manual](https://github.com/apple-oss-distributions/copyfile/blob/main/copyfile.3)

Cancellation is cooperative. The command bar delays enabling Stop by 200 ms while the Escape shortcut remains available immediately. Quinnc checks for it between batch items, in the data transfer callback, and before publication. An in-flight system call may finish later. The UI and the other pane stay responsive while the OS waits for a network volume, permission, or a driver. On the affected pane, the next request starts when the blocked call returns. Normal cancellation or failure cleans up the incomplete copy. A crash or a cleanup failure can leave a hidden `.quinnc-*` directory at the destination.

Undo history lives in memory until the app closes. Undo runs steps in reverse order. Retrying after an error resumes at the unfinished step. Identity checks use the volume, inode, and creation time to detect an item replaced at the same path. Permissions, a disconnected volume, an occupied original path, or an emptied Trash can prevent undo. The operation reports an error when the system Trash is inaccessible. macOS controls permission prompts. Refresh a pane to see external changes.

## Context menu and folder properties

The pane offers a context menu for the clicked item when it has no selection and quick search is closed. The menu keeps the target URL and checks that it is still in the pane before dispatching. Rename and Trash reuse the same editor and confirmation paths as keyboard and toolbar commands.

`PropertiesWindow` calls `FileSystem.folderUsage` on its own background queue. The macOS adapter streams descendants and adds logical file sizes from metadata. The scan never follows symbolic links or reenters an active directory identity. It skips mounted-volume roots inside the tree, which can be measured by a separate scan. The adapter identifies multiply linked regular files by device and inode. It tracks their last occurrence in the depth-first traversal so each subtree counts a file once even if an earlier link was outside that subtree. ZIP scans read uncompressed size metadata without extracting entries. A failed child read marks the result as partial. An unavailable root reports an error.

The window shows the running byte total, regular file count, and count of scanned entries. Updates are limited to once every 100 ms during the scan. Closing the window or opening another folder sets the cancellation token and discards stale progress. Cancellation is checked between entries.

The macOS adapter publishes complete subtrees as the depth-first scan leaves them. ZIP entry order can interleave paths, so the ZIP adapter uses the limit at scan start to bound its descendant totals, prioritizing shallower paths and reserving space for the requested folder. It publishes these totals after reading the archive. Both adapters report depth relative to the directory requested in Properties. Partial sizes stay in the Properties window. Fully measured subtrees can remain available if a later part of the scan is cancelled or unreadable.

`Commander` shares one thread-safe `FolderSizeCache` across Properties and both panes. The cache stores logical bytes by standardized path in memory. The settings slider commits at the end of a drag and persists a power-of-two limit in units of 1,024 entries. The default is 256 units, with stops from 16 through 1024. Loading a previously saved value rounds it to the nearest stop, choosing the lower stop on a tie.

The cache keeps a queue for each scan depth. It evicts 805 entries on overflow, starting at the deepest nonempty queue and removing its oldest measurements first. The new measurement participates in eviction. Recalculating a path updates both its depth and its age. Reducing the limit applies the same order and evicts only the excess entries. A Properties update, scan completion, or eviction from a settings change refreshes the visible Size cells. Sorting by Size takes a snapshot of the listed folders. The cache has no disk invalidation.

## File preview

`FileSystem.readPreview` reads a regular file or ZIP entry off the UI thread. The adapter checks the size first. If the size is unknown or the file has grown, block reads stop after 64 KiB plus one byte so the adapter can detect overflow. The ZIP reader streams the entry directly from the archive. Closing the preview or choosing another file cancels the request.

`FilePreview` detects the display mode from the bytes. It accepts UTF-8 and text with a UTF-8, UTF-16, or UTF-32 BOM. A clear pattern of alternating zero bytes can identify UTF-16 without a BOM. Binary control bytes rule out text mode. Other data appears in hexadecimal with an ASCII column. Formatting runs on the same background queue. `PreviewWindow` applies the current palette and interface size.

## Recursive search

`SearchWindow` runs `FileSystem.find` on a separate cancellable queue using the directory captured from the active pane. The disk adapter streams entries in depth-first order and avoids descending through links, mounted volumes, or a repeated ancestor identity. The ZIP adapter reads paths and infers virtual folders without extraction. Both adapters share the basename mask matcher, and the window batches relative paths for the UI and stops at 10,000 matches. A request token prevents canceled or replaced requests from changing the current results. Reveal loads the result's parent and places the cursor on the matching row.

## ZIP archives

The UI receives `ZipFileSystem`, which delegates ordinary disk operations to `MacFileSystem`. A path such as `/folder/archive.zip/nested` addresses a directory within the archive. File commands targeting the ZIP itself treat it as a regular file. Browsing its contents uses the archive path as the root of the virtual directory. The file type and whether the item opens in the pane are separate properties.

`ZipReader` reads ZIP entries using the system libarchive library. A directory listing keeps metadata for immediate children and infers intermediate folders from entry paths. The reader streams file contents on demand for opening or copying and checks for cancellation between blocks. A copy first lands in a private temporary directory, then uses the standard publication mechanism that prevents overwrites. Opening a file in another app leaves the copy in the system temporary directory. [libarchive source](https://github.com/libarchive/libarchive/tree/master/libarchive)

For mutations, `FileOperations` first offers each item to the adapter through `performSpecialMutation`. The ZIP adapter records undo steps after each disk change. A move within one ZIP updates it in a single operation. A move between ZIP archives publishes the destination first and then removes the entry from the source archive. A move from disk into ZIP updates the archive first and then sends the original to the Trash. A move to disk publishes the extracted copy first. If the second step is canceled or fails, the result of the first step is available for undo.

For each modification, `ZipWriter` streams a rebuilt archive into a replacement directory on the destination volume. An atomic swap publishes the complete file. `ZipRevision` checks the file identity, size, and modification time and keeps the exact previous version in a system temporary folder for the session. Undo swaps the versions back. If an external process changed the archive, undo preserves that file and reports the conflict. Normal exit removes temporary versions. Editing large archives requires time for recompression and disk space for retained versions. Extra ZIP fields and comments can change during a rebuild.

Removing an entry extracts a copy to the system Trash before the adapter publishes the new ZIP version. Undo restores the previous ZIP and leaves the extracted copy in the Trash. If publication fails, the adapter attempts to move the copy back to the temporary directory for cleanup. ZIP operations use the same background queues as disk operations.

The adapter accepts relative entry paths confined to the archive root. Extraction rejects symbolic links and special files. Encrypted entries and browsing a nested ZIP as a virtual folder are currently unsupported. If an entry cannot be safely re-encoded, the original archive stays in place.

## Keyboard and navigation

A slow second click on a name starts the inline editor for that row. A double-click opens the item. The mouse gesture and F2 share the editor and file operation path. The optional `..` row sits above the sorted entries and receives the cursor when a directory opens. Going up restores the cursor to the child directory when it is visible. The pane maps visible rows to file entries after this offset. The parent row only participates in navigation and is excluded from selection, quick-search matches, file operations, and item counts. The setting is stored in `UserDefaults` and applies to both panes immediately. Quick search marks matching rows. Cursor movement, selection, and file operations use that set. Normal navigation reads macOS packages as directories. Shift+Enter opens a package in its associated system app. The Edit menu sends clipboard commands to the active text field through the AppKit responder chain.

During inline rename the row's normal name label is hidden until editing finishes. The selection covers the file stem or the entire folder name. Undo and Redo use the focused field editor's AppKit undo manager, including in sheets and the search window. The file-operation undo command is available from the main pane outside text editing.

The pane waits for mouse-up before handling an ordinary click. Movement past the drag threshold starts an AppKit drag session with the grabbed row or its explicit selection. The source allows external copy operations and supplies file URLs for ordinary disk entries. ZIP entries use file promises and are copied on a background queue to a coordinated destination chosen by the receiving app. The receiver owns delivered copies and their history.

## Localization

`Package.swift` sets English as the default language. Quinnc's menus, status text, hints, and errors live in `Sources/QuinncCore/Resources/en.lproj/Localizable.strings`. `Localization.text` looks up keys in the resource bundle, and `Localization.locale` controls the date and size formats in the panes. `scripts/build.sh` assembles and signs a fresh app package with the SwiftPM resource bundle, then replaces the previous local build.

To add a translation, create a sibling `<language-code>.lproj` directory with a `Localizable.strings` file that uses the same keys. Keep the argument types in format strings. Positional arguments let translators reorder words and values. Permission prompts and other UI drawn by macOS use the system language.

## Adding a platform

1. Implement `FileSystem` in a separate module. The contract requires publishing complete copies, preventing overwrites on moves, keeping item identity stable throughout the session, reporting volume boundaries, and returning the resulting path in the system Trash.
2. Add a platform UI and connect it to `FileOperations`. Run adapter calls off the UI thread.
3. Run behavior tests on the target filesystems. Check conflicts, permission errors, links, Trash behavior, and cancellation.

The current package builds the macOS UI and adapter. Windows and Linux still need their own implementations and build and test environments.
