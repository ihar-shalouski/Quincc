# Quinnc

A native dual-pane file manager for macOS 13 and later. Quinnc uses Swift and AppKit and builds with Swift Package Manager without third-party dependencies. The UI and messages are in English.

## Build and run

You need Xcode or the Command Line Tools with Swift 5.9 or later.

```sh
./scripts/build.sh
open dist/Quinnc.app
```

Use `swift run Quinnc` during development and `swift test` to run the tests. Trash integration tests use disposable temporary files and require the test process to have normal user access to the system Trash.

## Controls

The command bar at the bottom of the window shows an icon, name, and shortcut for each file command.

Each pane reopens its last successfully loaded folder. On first launch, or when a saved folder is unavailable, that pane opens your home folder. Click a pane or press Tab to switch between panes. Enter a location in the path field and press Enter. The field accepts absolute paths, paths relative to the current folder, and `~`.

A single click moves the pane cursor. After a short pause, click the same name again to rename it in place. Space explicitly selects items. Rename, Copy, Move, and Move to Trash act on the selection when one exists. With an empty selection, they use the item under the cursor. Double-click opens the item under the pointer. Enter and → open the item under the cursor. Packages such as `Sample.xcodeproj` and `Sample.app` open as folders in the pane. Shift+Enter opens a package in its associated system app.

Drag a file or folder from either pane to another app. To drag a selection together, start on a row marked with Space. Otherwise the drag carries the row you grabbed. The receiving app decides whether it can open or copy the dropped items. ZIP entries can be dragged to apps that accept macOS file promises, such as Finder.

The `..` row at the top goes to the parent folder with Enter, →, or a double-click. It is shown by default and receives the cursor when you enter a folder. Going up returns the cursor to the folder you left. You can hide the row in **Settings → Navigation**.

Click a column header to sort. Name sorting starts with regular folders, followed by dot-prefixed folders, regular files, and dot-prefixed files. Changing the direction reverses the order within each group. Hidden items are visible in gray by default.

| Shortcut | Action |
| --- | --- |
| Tab | Switch the active pane |
| ←, Backspace, or ⌘↑ | Go to the parent folder |
| → or Enter | Open the item under the cursor. Folders, packages, and ZIP archives open in the pane |
| Shift+Enter | Open a package or file in its associated system app |
| Letter, digit, or period | Start quick search in the active pane |
| ↑ / ↓ | Move the cursor between rows |
| Space | Toggle selection on the current row and advance. Hold to repeat to the end of the list |
| F2 | Rename in place. Enter saves and Esc cancels |
| F3 | Preview the file under the cursor. Esc closes the preview |
| ⌘F | Find files and folders by name or mask, starting in the active pane's folder |
| F5 | Open the Copy dialog |
| F6 | Open the Move dialog |
| F7 | Create a folder in the active pane, including inside a ZIP archive |
| F8 or ⌘⌫ | Confirm moving items to the system Trash |
| ⌘Z | Undo typing in the focused field, or undo the last file operation from the pane |
| ⇧⌘Z | Redo typing in the focused field |
| Esc | Close quick search. Otherwise, clear the active pane's selection and stop any active file operation or read |
| ⌘R | Refresh both panes |
| ⌘. | Toggle hidden items |

**Copy** and **Move** open a dialog with an editable destination. For one item, enter the full destination path, including the name. For multiple items, enter an existing folder. Each item keeps its name. Relative destinations resolve against the other pane's folder. **Move to Trash** asks for confirmation.

If Copy or Move encounters an existing name, choose **Skip**, **Keep Both**, **Replace**, or **Stop**. Keep Both tries numbered names such as `report (2).txt`. Replace substitutes the destination item as a whole, including for folders. It can be undone during the current session. **Apply to remaining conflicts** remembers a choice for the current batch. **Details** shows paths and errors. **Stop** becomes available after 0.2 seconds of background work and requests cancellation at the next available checkpoint. **Esc** can request cancellation immediately.

Quick search matches a case-insensitive fragment of the name. Patterns containing `*` or `?`, such as `*.swift`, match the whole name. Rows that do not match remain visible with dimmed text and backgrounds. Arrow keys, selection, and file commands use matching rows. Esc closes search.

**Edit → Find Files…** searches recursively from the active folder. Enter a case-insensitive mask such as `*.swift` or `report-?.txt`. A name without wildcards matches in full. Results show relative paths and arrive as the search runs. Double-click a result or use **Reveal in Pane** to go to its containing folder. Esc stops the search and keeps the results. Press Esc again to close the window. Search shows up to 10,000 matches and can start inside a ZIP archive. The disk search leaves linked folders, other mounted volumes, and archive contents for separate searches.

F2 and a slow second click replace the visible filename with the inline editor. For files with an extension, the initial selection stops before the last dot. You can edit the extension by moving the selection.

## Context menu

Right-click or Control-click an item when the pane has no selection and quick search is closed. **Rename** opens the inline editor, and **Move to Trash** asks for confirmation. Folders also have **Properties**.

Properties shows the logical size and number of regular files, alongside the number of directory entries scanned. On disk, each hard-linked file counts once within the folder being measured. Symbolic links, directory cycles, and separately mounted volumes do not contribute size. Scan a mounted volume directly to measure it. Unreadable entries make the result partial. ZIP folders use uncompressed file sizes and skip symbolic links. Close the window or press Esc to stop the scan.

Both panes show completed folder sizes in the **Size** column, including sizes of nested folders measured by Properties. Quinnc keeps these sizes for the current session and does not track changes on disk. Use the slider in **Settings → Cache** to choose 16, 32, 64, 128, 256, 512, or 1024 K entries. The default is 256 K, and 1 K equals 1,024 entries. The setting applies when you release the slider and persists across launches. On overflow, Quinnc evicts 805 entries, starting with directories farthest from their scan root and breaking ties by oldest measurement. Lowering the limit removes only the entries that no longer fit, using the same priority.

## File preview

Press **F3** or click **View** to open the file under the cursor in a separate window. Quinnc detects text from the file contents. For other data, it shows offsets, hexadecimal bytes, and printable ASCII characters. Preview also works inside ZIP archives.

The limit is 64 KiB. For larger files, Quinnc suggests an external editor. The preview is read-only. Press ⌘A to select the text and ⌘C to copy it. Editable fields also support ⌘X and ⌘V.

## Appearance

Open **Quinnc → Settings…** or press **⌘,** to find **Appearance**. Choose from four color schemes (**System**, **Light**, **Dark**, **High Contrast**) and four interface sizes (**Mini**, **Default**, **Large**, **Max**). Changes apply immediately and persist across launches. See [the appearance notes](docs/appearance.md) for sources and contrast measurements.

## ZIP archives

Open a ZIP with Enter, →, or a double-click. The archive and its subfolders open in the pane. Use ← or Backspace to go up a level. Individual files can open in their associated system apps from a temporary copy.

**Copy** and **Move** work within a ZIP, between ZIP archives, and between a ZIP and a regular folder. **Rename** changes an entry's name. **Move to Trash** sends a copy of the entry to the system Trash and removes it from the archive. **Undo** restores the previous archive version. The extracted copy stays in the Trash after undo. From the parent folder, you can move or rename the ZIP itself as a regular file.

## Contributing

See the [contribution guide](CONTRIBUTING.md) for development and review checks, [AGENTS.md](AGENTS.md) for the source map, and [the architecture notes](docs/architecture.md) for file operation guarantees and limitations.
