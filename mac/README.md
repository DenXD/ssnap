# SSnap for macOS

Native (Swift + AppKit + ScreenCaptureKit) menu bar screenshot tool: capture → annotate in place → save + copy.
Spec: [`../capture_app_spec/README.md`](../capture_app_spec/README.md). Requires macOS 14+.

## Build & run

```sh
./scripts/build-app.sh        # → build/SSnap.app (Command Line Tools are enough, no Xcode needed)
open build/SSnap.app
```

The first capture asks for **Screen Recording** permission. Builds are ad-hoc signed, so macOS treats each
rebuild as a new app; if captures stop working after a rebuild, reset and re-grant:

```sh
tccutil reset ScreenCapture dev.ssnap.mac
```

## Usage

`⌘⇧2` (or the menu bar icon) → hover a window and click it, click empty desktop for the full screen, or drag a region.

| Key | Action |
| --- | --- |
| V R O A L P H T N B C E | Select, Rect, Ellipse, Arrow, Line, Pen, Highlighter, Text, Numbered step, Blur, Crop, Eraser |
| Shift while drawing | 45° lines/arrows, square/circle shapes |
| Double-click (Select tool) | Edit a text or step comment |
| Delete | Delete the selected annotation |
| ⌘Z / ⇧⌘Z | Undo / redo |
| Return | Done: save and copy |
| ⌘S / ⌘C | Save only / copy only |
| Esc | Cancel |

Drag the selection handles to resize the capture area, or use the Crop tool to draw a new one.

## Settings

Menu bar icon → **Settings…** (⌘,):

- **Shortcuts:** capture area (default ⇧⌘2) and capture full screen. Warns when a combo is taken by another app.
- **Saving:** folder, file name prefix, format (PNG / JPEG / HEIC / AVIF, whichever this Mac can encode) with quality, Retina full-res or 1×, keep editable project on/off.
- **After capture:** what Done does (save + copy / copy / save), sound, confirmation toast, include mouse pointer.
- **General:** launch at login, restore defaults.

The editor also remembers your last tool, color and stroke width.

## Output

- `<folder>/<prefix> <date> at <time>.<format>`: the flattened image (the clipboard always gets PNG + TIFF)
- `<folder>/Projects/<name>.json` + `<name>-source.png`: editable project (crop + annotations) and the original full-screen capture

## Layout

| File | Role |
| --- | --- |
| `AppDelegate.swift` | Menu bar item, global hotkey |
| `CaptureSession.swift` | Freezes all screens, one overlay panel per screen |
| `OverlayView.swift` | Region/window selection, then in-place editor (mouse, keys, undo) |
| `EditorToolbar.swift` | Floating toolbar under the selection |
| `Annotation.swift` | Tools, annotation model, hit-testing and drawing (shared by editor and export) |
| `Exporter.swift` | Full-resolution flattening, PNG/clipboard, saving, toast |
| `ScreenCapturer.swift` | Permission, ScreenCaptureKit display capture, window list |
| `HotKey.swift` | Carbon global hotkey |
