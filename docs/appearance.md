# Color and interface size

## Contrast

Apple recommends respecting the system appearance and checking light, dark, and Increase Contrast modes. Dynamic system colors suit standard controls. Quinnc checks its custom row colors in light and dark appearances, including selected rows. Shapes and symbols also communicate the meaning of a color. [Apple HIG — Color](https://developer.apple.com/design/human-interface-guidelines/color) · [Apple HIG — Dark Mode](https://developer.apple.com/design/human-interface-guidelines/dark-mode) · [Apple HIG — Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility)

Quinnc uses WCAG contrast thresholds as a reference. The minimum is 4.5:1 for small text and 3:1 for meaningful graphics. These measurements apply to the color pairs listed here. [W3C — Contrast Minimum](https://www.w3.org/WAI/WCAG22/Understanding/contrast-minimum.html) · [W3C — Non-text Contrast](https://www.w3.org/WAI/WCAG22/Understanding/non-text-contrast.html)

| Palette | Lowest contrast for row text or icons | Lowest contrast for the cursor outline |
| --- | ---: | ---: |
| Light | 5.81:1 | 5.92:1 |
| Dark | 5.67:1 | 6.43:1 |
| High Contrast | 6.76:1 | 11.50:1 |

The measurements cover all file colors, hidden names, and metadata on regular, alternating, and selected rows. The cursor outline is also measured against the window background. The light palette keeps the same row contrast and strengthens borders when the system's Increase Contrast setting is on.

## Settings

Choose **Quinnc → Settings…** or press **⌘,**. The **Appearance** section controls color and size. The **Navigation** section controls whether file panes show the parent folder row. Add future sections as separate blocks in `SettingsWindow`.

- **System** is the default and follows the macOS appearance.
- **Light** and **Dark** keep the selected appearance.
- **High Contrast** uses a dark background, stronger borders, and a pale yellow cursor.

Each scheme defines its own colors for backgrounds, metadata, hidden items, and selection. An outline shows the cursor position. A bar on the left marks explicit selection. File types use color and distinct SF Symbols.

| Size | Scale | Row height |
| --- | ---: | ---: |
| Mini | 85% | 20 pt |
| Default | 100% | 24 pt |
| Large | 120% | 29 pt |
| Max | 145% | 35 pt |

Fonts, symbols, rows, columns, spacing, custom dialog fields, and Settings controls resize immediately. macOS draws the window frame, title bar, system menu, and native alert text. AppKit chooses the closest standard size for native control frames. Quinnc scales their fonts and icons.

`Appearance.swift` defines the appearance options, metrics, palette, and persistence in `UserDefaults`. `App.swift` applies changes to windows. `Pane.swift` redraws visible rows without reloading the folder. Settings persist across launches.
