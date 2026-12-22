# SSnap for macOS

Native (Swift + AppKit + ScreenCaptureKit) menu bar screenshot tool: capture → annotate in place → save + copy. Also records the screen or an area to MP4.
Spec: [`../capture_app_spec/README.md`](../capture_app_spec/README.md). Requires macOS 14+.

## Build & run

```sh
./scripts/build-app.sh        # → build/SSnap.app (Command Line Tools are enough, no Xcode needed)
open build/SSnap.app
```

The first build also compiles the [SVT-AV1](https://gitlab.com/AOMediaCodec/SVT-AV1) encoder (BSD) into `Vendor/`
via `scripts/build-svt-av1.sh`; it needs `cmake` (`brew install cmake`). Plain `swift build` expects it to be there.

The first capture asks for **Screen Recording** permission.

### Signing

Builds are signed with the self-signed "onoff.top" identity when it is in the keychain, else ad-hoc. With ad-hoc
signing macOS treats every rebuild as a new app and forgets the permission, and in-app updates are refused. To use the
same identity on every Mac:

```sh
./scripts/signing-cert.sh create                 # first Mac only; writes ~/Documents/onoff.top signing.p12
./scripts/signing-cert.sh password               # copies the .p12 password to the clipboard
./scripts/signing-cert.sh import FILE.p12        # every other Mac
```

If captures stop working after the signature changed, reset the permission and grant it again:

```sh
tccutil reset ScreenCapture dev.ssnap.mac
```

## Usage

`⌘⇧2` (or **Capture** in the menu bar panel) → hover a window and click it, click empty desktop for the full screen, or drag a region.

### Menu bar panel

Click the menu bar icon for the panel: search, folder and settings buttons, then Capture / Full Screen / Record /
Record Screen, a filter (All / Screenshots / Videos), then recent captures grouped by day (thumbnail, duration, time,
codec, size). Click a capture to open it, drag it into another app, or hover for Copy, Copy Text (screenshots), Save as
GIF (videos), Show in Finder and Move to Trash (also in the right-click menu). Files being re-encoded show a
progress bar. Right-click the menu bar icon for the classic menu.

**Quick preview:** rest the pointer on a thumbnail and a large preview opens beside the panel; videos play muted in a
loop. It closes when the pointer leaves the capture. Turn it off or change the delay in Settings → General.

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

### Screen recording

**Record** (pick an area or window the same way as for a screenshot) or **Record Screen**. Before recording starts, a
bar under the selection sets resolution, frame rate, codec and quality for this recording (defaults are in Settings);
the selection can still be resized. Return or **Record** starts, Esc cancels. A red frame marks the recorded area.
Stop by clicking the pulsing red ■ icon in the menu bar or pressing the record shortcut again. A small floating bar shows the time and has
pause, stop and discard (moves the recording to the Trash); drag it anywhere. It isn't in the video, and pauses are cut
out. Video only (no audio), MP4,
mouse pointer included. HEVC / H.264 are hardware-encoded on Apple Silicon; captures above the encoder limit
(H.264: 4096 × 2304, HEVC: 8192 × 4320) are scaled down.

### Copy text and GIFs

**Copy Text** reads the text in a screenshot on this Mac (Apple Vision, in your macOS languages and English) and puts it on
the clipboard: from the panel, the corner preview, or the editor (⇧⌘C; only the cropped area).
**Save as GIF** turns a video into a looping GIF next to it. Size and frame rate are in Settings → Recording.

### Background re-encoding

Optional, in Settings. After a capture is saved it is re-encoded in the background and replaced only if the result is
smaller: videos to AV1 (SVT-AV1, about 2–3× smaller than hardware HEVC; QuickTime/Safari on M1/M2 can't play it) or
software HEVC, screenshots to AVIF or HEIC. Editable projects are updated to point at the new image.

## Settings

Menu bar icon → **Settings…** (⌘,):

- **General:** theme (System / Light / Dark) and accent color, quick preview on hover and its delay, launch at login, restore defaults. The capture overlay and editors are always dark.
- **Shortcuts:** capture area (default ⇧⌘2), capture full screen, record area, record full screen (no default). Warns when a combo is taken by another app or used twice.
- **Saving:** folder, file name prefix, format (PNG / JPEG / HEIC / AVIF, whichever this Mac can encode) with quality, Retina full-res or 1×, keep editable project on/off.
- **Screen recording:** codec (HEVC default, about 30% smaller than H.264; each marked hardware or software for this Mac), quality (default 65%), 15 / 24 / 30 / 60 fps, resolution (as on screen 1× by default, 100% Retina, 75 / 50 / 25%, or fit 2160p / 1440p / 1080p / 720p), floating controls, GIF size and frame rate.
- **Optimize:** background re-encoding of videos (off / AV1 / software HEVC, quality, AV1 speed) and screenshots (off / AVIF / HEIC, quality).
- **After capture:** what Done does (save + copy / copy / save), sound, confirmation toast, include mouse pointer.

The editor also remembers your last tool, color and stroke width.

## Output

- `<folder>/<prefix> <date> at <time>.<format>`: the flattened image (the clipboard always gets PNG + TIFF)
- `<folder>/Projects/<name>.json` + `<name>-source.png`: editable project (crop + annotations) and the original full-screen capture
- `<folder>/<prefix> <date> at <time>.mp4`: screen recording (copied to the clipboard as a file unless Done is set to "Save only")

## Layout

| File | Role |
| --- | --- |
| `AppDelegate.swift` | Menu bar item and panel, global hotkeys, stop-recording button |
| `LibraryView.swift` | Menu bar panel: actions, recent captures list, copy / reveal / trash |
| `QuickPreview.swift` | Large hover preview beside the panel, looping muted video |
| `Theme.swift` | Light / dark theme and accent colors |
| `SettingsView.swift` | Settings window: General, Capture, Recording, Optimize, Shortcuts, Updates tabs |
| `RecordingBar.swift` | Floating timer, pause, stop and discard while recording |
| `TextRecognizer.swift` | Copy text from a screenshot (Vision) |
| `GIFExporter.swift` | Video → GIF, written frame by frame |
| `CaptureSession.swift` | Freezes all screens, one overlay panel per screen |
| `OverlayView.swift` | Region/window selection, then in-place editor (mouse, keys, undo) |
| `EditorToolbar.swift` | Floating toolbar under the selection |
| `Annotation.swift` | Tools, annotation model, hit-testing and drawing (shared by editor and export) |
| `Exporter.swift` | Full-resolution flattening, PNG/clipboard, saving, toast |
| `ScreenCapturer.swift` | Permission, ScreenCaptureKit display capture, window list |
| `ScreenRecorder.swift` | Screen/area recording: SCStream → AVAssetWriter (HEVC / H.264 MP4), recording frame |
| `RecordingSetupBar.swift` | Quick settings bar shown before a recording starts |
| `Transcoder.swift` | Background re-encoding queue: SVT-AV1 / software HEVC for video, AVIF / HEIC for images |
| `HotKey.swift` | Carbon global hotkey |
