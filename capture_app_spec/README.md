# CaptureFlow - Product and Technical Specification

> **Status:** Product concept and implementation plan  
> **Platforms:** macOS and Windows  
> **Architecture recommendation:** Tauri 2 + React/TypeScript + shared Rust core + native OS adapters  
> **Data model:** Local-first, non-destructive projects  
> **Primary image format:** AVIF for local storage, PNG/bitmap for clipboard compatibility  
> **Primary video strategy:** AV1/WebM when supported; H.264/AAC MP4 compatibility export

**CaptureFlow** is a working name for a native-installed desktop application that combines screenshot capture, screen recording, a clipboard manager, screenshot annotation, lightweight video editing, voiceover narration, and searchable local storage.

The product promise is simple: **Capture -> Edit -> Save -> Copy -> Reuse.**

![CaptureFlow end-to-end workflow](assets/01-workflow.png)

*All interface images and diagrams in this document are original conceptual mockups, not screenshots of an implemented product.*

## Contents

1. [Goals and guiding principles](#1-goals-and-guiding-principles)
2. [Core user journeys](#2-core-user-journeys)
3. [Screenshot capture](#3-screenshot-capture)
4. [Screenshot editor](#4-screenshot-editor)
5. [Screen recording](#5-screen-recording)
6. [Video editor and voiceover](#6-video-editor-and-voiceover)
7. [Clipboard manager](#7-clipboard-manager)
8. [Media library and storage](#8-media-library-and-storage)
9. [Media formats and export](#9-media-formats-and-export)
10. [Technical architecture](#10-technical-architecture)
11. [Suggested project structure](#11-suggested-project-structure)
12. [Data and project model](#12-data-and-project-model)
13. [Shortcuts and system behavior](#13-shortcuts-and-system-behavior)
14. [Privacy, security, and accessibility](#14-privacy-security-and-accessibility)
15. [Performance and reliability](#15-performance-and-reliability)
16. [Development roadmap](#16-development-roadmap)
17. [MVP definition and acceptance criteria](#17-mvp-definition-and-acceptance-criteria)
18. [Risks and decisions](#18-risks-and-decisions)
19. [References](#19-references)

---

## 1. Goals and guiding principles

### Product goals

- Make screenshot capture and image annotation feel as fast as the built-in macOS screenshot interface.
- Create one integrated workflow for images, recordings, clipboard history, and media reuse.
- Save content automatically on the user's machine, without requiring a cloud account.
- Allow screenshots and videos to be edited **after** capture, including after reopening them from history.
- Reduce disk usage through configurable compression and retention policies.
- Support both macOS and Windows from a primarily shared codebase.
- Keep media accessible to other apps through reliable clipboard data and standard export formats.

### Non-goals for v1

- Full professional multitrack video editing, compositing, and color grading.
- Cloud storage, sync across devices, or shared team workspaces.
- Mobile applications.
- Replacing password managers or retaining clipboard secrets.
- Guaranteed bypass of DRM-protected content or operating-system capture restrictions.

### Key design principles

1. **Capture without friction:** global shortcut, precise region/window selection, fast preview.
2. **Edit non-destructively:** retain source files and editable annotation/voiceover data.
3. **Store compactly:** use AVIF for screenshot archives, efficient video codecs for completed exports, and configurable cache cleanup.
4. **Share compatibly:** clipboard formats should maximize paste success, even if archive formats differ.
5. **Private by default:** no cloud dependencies; give users strong exclusion, pause, and deletion controls.
6. **Cross-platform with native integration:** the interface may be shared, but screen/audio capture and clipboard integration must use native system capabilities.

## 2. Core user journeys

### Screenshot: capture to share

1. User presses a configurable global screenshot shortcut.
2. An overlay appears, allowing region, window, or monitor selection.
3. User releases the pointer or confirms capture.
4. The screenshot opens in a lightweight annotation editor (configurable: immediately open or minimize to a thumbnail).
5. User crops, draws arrows, highlights text, blurs sensitive content, or adds numbered steps.
6. User selects **Save & Copy**.
7. The editable project is saved locally; an archive image is generated in AVIF.
8. A widely compatible PNG/bitmap rendition is placed on the system clipboard.
9. The capture becomes searchable in the application's library.

### Recording: capture to narrated explanation

1. User selects a region, application window, or monitor and optionally enables microphone/system audio.
2. User starts/stops the recording using the floating recorder controls.
3. The recording opens in the video editor.
4. User trims the start/end, adjusts crop framing, places annotations at specific times, and records a voiceover against playback.
5. User previews the result and saves the editable project.
6. User exports a compatible MP4 or a space-efficient AV1/WebM file and can copy/share the file reference where supported.
7. Finished and source files appear in the library, subject to retention settings.

### Clipboard: find an earlier item

1. Clipboard monitoring receives a text, image, link, or supported file entry.
2. The item is indexed and deduplicated; configured exclusions are applied.
3. User opens the clipboard panel with a shortcut.
4. User searches, previews, selects, and copies or pastes a historic item.
5. User may pin, favorite, delete, or open captured images/videos in their editor.

## 3. Screenshot capture

![Screen region capture overlay concept](assets/02-capture-overlay.png)

### Capture modes

| Mode | Behavior | Priority |
| --- | --- | --- |
| Region | Drag to select; resize/move selection before confirming | P0 |
| Window | Highlight visible windows on hover; select one | P0 |
| Full display | Capture one chosen monitor, not necessarily all connected screens | P0 |
| Delayed capture | 3/5/10 second timer, useful for menus/tooltips | P1 |
| Scrolling capture | Stitch scrollable content where technically feasible | P2 |
| Multiple monitors | Correctly handle Retina/high-DPI scaling and negative monitor coordinates | P0 |

### Capture overlay

- Fast full-screen overlay with crosshair, selection dimensions, and selection handles.
- Clear capture/record mode switch; `Esc` cancels.
- Modifier keys for moving or constraining selections may be added after core selection works.
- Optional cursor capture; remember last used region/mode.
- Explicit behavior for permission-denied states, capture-protected windows, displays entering sleep mode, and monitor disconnects.
- Do not flash private clipboard content into a screenshot preview.

## 4. Screenshot editor

![Screenshot editing UI with arrows, freehand strokes, highlight and blur](assets/03-screenshot-editor.png)

### Essential tools

| Tool | Behavior | Priority |
| --- | --- | --- |
| Crop | Change visible bounds; undo/adjust later | P0 |
| Freehand pen | Stroke color, width, opacity and optional pressure | P0 |
| Arrow / line | Adjustable endpoints, color and thickness | P0 |
| Rectangle / ellipse | Outline/fill, resize and reposition | P0 |
| Highlighter | Semi-transparent marks without obscuring text | P0 |
| Text | Editable font size, alignment, color, placement | P0 |
| Blur / pixelation | Redact a selected area in the output | P0 |
| Numbered callouts | Automatic step numbering and reordering | P1 |
| Magnifier | Enlarge a screenshot region | P2 |

### Editing requirements

- Undo/redo across crop and annotation operations.
- Select, move, resize, rotate (when applicable), duplicate, and delete annotations.
- Zoom in/out and pan without changing the captured resolution.
- Keyboard controls for undo, redo, save/copy, delete, and tool selection.
- Preserve the unmodified capture and the editor object graph separately.
- Only flatten annotations when generating a preview, clipboard image, or export.
- If blur/pixelation is used to hide sensitive information, the **flattened exported result** must not contain accessible original pixels in metadata or unflattened layers. Editable projects still retain original sensitive pixels and must be treated accordingly.
- Support configurable automatic save and explicit **Save**, **Copy**, and **Save & Copy** actions.

## 5. Screen recording

### Recording modes

- Region, window, and full-display recording.
- Select frames per second and output resolution (e.g. 30 or 60 fps).
- Optional cursor visibility and cursor-click indicator (P1).
- Microphone input selection and monitoring permissions.
- System audio capture on supported OS/API configurations.
- Independent microphone and system-audio tracks where feasible for later mixing.
- Recorder floating controls: countdown, pause/resume, stop, elapsed time and microphone state.
- Visual warning for recording state; do not silently capture the screen or microphone.

### Reliability requirements

- Avoid blocking capture while encoding; use queues/buffers and backpressure handling.
- Prefer a crash-recoverable recording container/workflow instead of holding the complete session only in RAM.
- Handle display changes, app-window closure, audio device changes, disk-full conditions, and sleep/wake events.
- Track dropped frames, capture failures, and actual recorded dimensions in metadata.
- Record source media first; run expensive archival transcoding as a separate background task.

## 6. Video editor and voiceover

![Video editor mockup showing preview, timed drawings and independent voiceover track](assets/05-video-editor.png)

### Editing features

| Capability | Description | Priority |
| --- | --- | --- |
| Trim | Adjust start/end; split an unnecessary section | P0 |
| Crop/reframe | Change visible region while retaining source footage | P0 |
| Playback | Scrub, play/pause, frame-step where supported, zoom timeline | P0 |
| Timed shapes | Draw arrows, circles, rectangles, text that appear during specified intervals | P0 |
| Voiceover | Record commentary while watching playback; place on its own track | P0 |
| Audio mixing | Independent voiceover/original audio volume, mute, basic fade | P0 |
| Freehand timed strokes | Add pen/highlighter strokes with entry/exit times | P1 |
| Live recorded drawing | Draw as playback runs; record stroke timing | P1 |
| Cursor zoom / focus | Zoom to an area of the video during a selected interval | P2 |
| Captions | Manual or speech-to-text captions | P2 |

### Annotation timing modes

**Static timed annotation:** Pause at `00:12`, draw an arrow, set `startMs=12000` and `endMs=16000`. The arrow is visible only in that interval.

**Live drawing:** While a video plays, sample pointer/stylus positions with timestamps. Reconstruct the in-progress stroke in playback. This requires a different representation from a single static shape.

### Voiceover behavior

- **Record voiceover** from a user-selected microphone while previewing the screen video.
- Store each narration take as a separate source track, not baked directly into the original recording.
- Support offset, trim, delete, re-record, split, volume, and optional audio ducking.
- Keep system audio and microphone/voiceover separated when source capture permits it.
- Ensure audio/video sync during scrubbing, timeline playback, preview, and export.
- Export a final audio mix along with rendered visuals.

### Export behavior

- Show export dimensions, FPS, quality preset, estimated output size when reasonably predictable, and codec/container compatibility.
- **Quick share:** H.264 + AAC in MP4 by default.
- **Space-saving:** AV1 + Opus in WebM when the encoder/device and destination are compatible.
- Fall back gracefully to software encoding or alternative codecs when hardware AV1 support is unavailable.
- For large source files, provide render progress and cancellable background jobs.
- The general OS clipboard does not reliably support inline playable video across applications: offer a file reference and an explicit **Export/Share File** action instead.

## 7. Clipboard manager

![Searchable clipboard history conceptual UI](assets/04-clipboard-history.png)

### Supported content

- Plain text and, where meaningful, rich-text representations.
- URLs with title/source metadata when available.
- Images and screenshots, with previews.
- File references and supported file lists.
- Recorded/exported videos as file entries, not as massive raw clipboard payloads.

### History requirements

| Feature | Details | Priority |
| --- | --- | --- |
| Background monitoring | Capture updates while the app is running | P0 |
| Search | Text search; type filter; chronological sort | P0 |
| Quick reuse | Select prior entry to copy or paste through user action | P0 |
| Favorites and pinning | Protect important entries from ordinary cleanup | P0 |
| Deduplication | Avoid repeated identical entries; preserve last-used timestamp | P0 |
| Retention | Maximum age, item count, and storage size controls | P0 |
| Exclusions | Ignore user-selected applications and known sensitive contexts where detectable | P0 |
| Pause | One-click monitoring pause, plus status indicator | P0 |
| Advanced search | Text recognition in screenshots, tags, smart folders | P2 |

### Privacy caveats

Clipboard detection is platform-specific. It is **not always possible to reliably identify** password/secret content or private browsing windows; exclusions are best-effort and must not be presented as perfect protection. Default to conservative retention and give users a prominent pause/delete control. Clipboard items may contain personal and business-sensitive data.

## 8. Media library and storage

### Library experience

- One searchable library with screenshot, video, file and clipboard item filters.
- Grid/list modes, thumbnail previews, date grouping and adjustable sorting.
- Open any screenshot/video as a non-destructive editing project.
- Delete, pin, favorite, rename, copy, open containing folder, and export items.
- Distinguish **editable project**, **flattened local export**, and **temporary recording/source**.
- Optional folder import and configurable storage directory.

### Local directory layout

```text
CaptureFlow/
├── database/
│   └── library.sqlite
├── images/
│   ├── <item-id>.avif
│   └── ...
├── videos/
│   ├── <item-id>.mp4
│   └── <item-id>.webm
├── projects/
│   ├── <item-id>.json
│   └── ...
├── sources/
│   ├── <capture-id>.png
│   └── <recording-id>.<working-container>
├── audio/
│   └── <project-id>-voiceover-001.wav
├── thumbnails/
├── cache/
└── temp/
```

The original media in `sources/` can be large; source-retention policy must be explicit. An AVIF export does not replace a source needed for high-fidelity re-editing unless that tradeoff is accepted by the user.

## 9. Media formats and export

![Split between editable source/project data and output formats](assets/07-storage-strategy.png)

**Important distinction: archival format is not necessarily clipboard format.**

| Asset | Primary storage / project | Clipboard or delivery | Reason |
| --- | --- | --- | --- |
| Screenshot | AVIF archive plus editable project/source | PNG or native bitmap representation | Paste compatibility and clear text |
| Annotated screenshot | Flattened AVIF plus original + annotation metadata | PNG/bitmap | Compact library, editable source |
| Recording source | Capture-appropriate temporary/master container | File reference if supported | Reliability and non-destructive edits |
| Final video (fast sharing) | H.264/AAC MP4 | File export or file reference | Broad compatibility |
| Final video (small files) | AV1/Opus WebM when supported | File export | Compression efficiency |
| Voiceover source | WAV/PCM or another editing-friendly audio format | Mixed into export | Avoid repeated lossy re-encoding |
| Project model | JSON with references to media files | Internal application data | Re-editing |
| Clipboard metadata | SQLite with references to blobs/files | Native clipboard types | Search and retention |

### AVIF guidelines

- Use near-lossless or lossless settings for UI text/code and images with tiny glyphs.
- Let users choose **Balanced**, **Maximum quality**, or **Smallest file** presets.
- AVIF encoding should occur on a background worker.
- Keep accurate color handling and alpha-channel support where relevant.
- Preserve an original or lossless source for non-destructive re-editing as appropriate.

### Video guidelines

- Do not mandate AV1 for every recording: hardware encoding support and performance vary by device and operating-system version.
- Capture to a reliable format first; compress for storage or export afterward.
- Offer MP4 compatibility as the safe default; AV1/WebM is optional rather than required for v1.
- Avoid promising an exact storage reduction: results depend on content, resolution, frame rate, bitrate, codec, quality settings, and hardware.
- If using FFmpeg, review the chosen build and distribution licensing (LGPL/GPL and external codecs).

## 10. Technical architecture

![System architecture: shared core with native macOS and Windows adapters](assets/06-architecture.png)

### Recommended initial approach

**Tauri 2 + React + TypeScript + Rust**, with native OS adapters for system features. This installs as a desktop application but uses a web-rendered UI; the window controls and screen/audio/clipboard integrations are still system-native. If the product requires *strictly native UI controls*, choose separate SwiftUI/AppKit and WinUI 3 UIs over the same Rust core instead.

### Cross-platform implementation matrix

| Capability | macOS | Windows |
| --- | --- | --- |
| Screen/window frames | ScreenCaptureKit | Windows.Graphics.Capture |
| Clipboard observer | NSPasteboard change count/polling or native observation strategy | AddClipboardFormatListener |
| System audio | ScreenCaptureKit where supported | WASAPI loopback |
| Microphone | AVFoundation/Core Audio | WASAPI/Media Foundation |
| Hardware video codecs | VideoToolbox | Media Foundation / vendor encoders |
| Global shortcuts | Platform-native hotkey support | RegisterHotKey and platform-native handling |
| Tray/menu | Menu bar status item | System tray |
| Permissions | Screen recording, microphone, relevant accessibility permissions | Screen/recording prompts and OS/app permissions |
| Storage | SQLite and local filesystem | SQLite and local filesystem |

**Note:** Actual system-audio availability and capture restrictions depend on OS version, app entitlements, privacy settings, protected windows, and chosen APIs. Platform prototypes should validate compatibility before locking the implementation.

### Core service boundaries

| Service | Responsibility |
| --- | --- |
| `capture_service` | OS-neutral capture requests, sessions, monitors and selection regions |
| `clipboard_service` | Clipboard event ingestion, representations, filtering, restore/copy |
| `history_service` | SQLite indexing, deduplication, search and retention |
| `project_service` | Source-media references, annotation object model, autosave |
| `render_service` | Flatten screenshot edits and render timed video overlays |
| `media_service` | AVIF encode/decode, video/audio processing and proxies |
| `audio_service` | Input devices, recording, voiceover and mixing |
| `job_service` | Background tasks, cancellation, progress and recovery |
| `shortcut_service` | System global shortcuts and conflicts |
| `storage_service` | Paths, quota, thumbnails, cleanup and data migration |

### App events and IPC (illustrative)

```text
capture.start({mode: "region" | "window" | "display"})
capture.complete -> {captureId, sourcePath, dimensions}
project.open({itemId})
project.save({projectId, edits})
project.export({projectId, format, quality})
clipboard.history.search({query, type, limit})
clipboard.history.restore({itemId})
recording.start({source, fps, microphone, systemAudio})
recording.stop({sessionId})
video.voiceover.record({projectId, timelineOffsetMs})
jobs.progress -> {jobId, state, fraction}
```

These are conceptual interface contracts, not finalized Tauri command names.

## 11. Suggested project structure

```text
captureflow/
├── apps/
│   └── desktop/
│       ├── src/
│       │   ├── components/
│       │   ├── features/
│       │   │   ├── capture/
│       │   │   ├── image-editor/
│       │   │   ├── video-editor/
│       │   │   ├── clipboard/
│       │   │   └── library/
│       │   └── styles/
│       └── src-tauri/
├── crates/
│   ├── app-core/
│   ├── project-model/
│   ├── capture-api/
│   ├── clipboard-api/
│   ├── media-pipeline/
│   ├── database/
│   └── platform/
│       ├── macos/
│       └── windows/
├── docs/
│   ├── architecture/
│   ├── api/
│   └── decisions/
└── tests/
    ├── integration/
    └── fixtures/
```

Use a typed command/event layer between the UI and Rust services. Keep native adapters isolated so one OS can be debugged without perturbing the other.

## 12. Data and project model

### Core entities

- `LibraryItem`: id, type, createdAt, updatedAt, title, sourceApp, previewPath, pinned, favorite.
- `ClipboardEntry`: id, contentType, textIndex, blobReference, hash, firstSeenAt, lastSeenAt, sourceApp.
- `MediaAsset`: id, projectId, kind, path, codec, dimensions, duration, fileSize, checksum.
- `EditProject`: id, sourceAssetIds, crop/framing, annotations, timeline, exportSettings, version.
- `Annotation`: id, kind, geometry, style, zIndex, startMs/endMs (optional for images).
- `VoiceoverClip`: id, assetId, timelineStartMs, trimInMs, trimOutMs, gain, mute.
- `ExportJob`: id, projectId, target, state, progress, createdAt.

### Example image annotation project

```json
{
  "schemaVersion": 1,
  "projectId": "demo-image-001",
  "sourceAssetId": "source-001",
  "crop": { "x": 120, "y": 80, "width": 1100, "height": 740 },
  "annotations": [
    {
      "id": "arrow-1",
      "kind": "arrow",
      "from": [400, 250],
      "to": [620, 360],
      "style": { "color": "#5CE0E6", "strokeWidth": 6 }
    }
  ]
}
```

### Example timed video annotation

```json
{
  "id": "highlight-5",
  "kind": "highlighter",
  "startMs": 12000,
  "endMs": 16000,
  "geometry": { "x": 0.28, "y": 0.34, "width": 0.42, "height": 0.08 },
  "coordinateSpace": "normalized",
  "style": { "color": "#FFD86D", "opacity": 0.35 }
}
```

Coordinates are conceptual; choose and document one canonical coordinate space to avoid errors across scaling and crop transforms. Increment schema versions and provide migrations so old projects remain editable.

## 13. Shortcuts and system behavior

The following are **suggested defaults**, not guarantees that they will be free on every user's device.

| Action | macOS | Windows |
| --- | --- | --- |
| Capture region | `Cmd+Shift+2` | `Ctrl+Shift+2` |
| Capture window | `Cmd+Shift+3` | `Ctrl+Shift+3` |
| Start recording | `Cmd+Shift+4` | `Ctrl+Shift+4` |
| Clipboard history | `Cmd+Shift+V` | `Ctrl+Shift+V` |
| Open library | Configurable | Configurable |
| Screenshot undo | `Cmd+Z` | `Ctrl+Z` |
| Screenshot save/copy | Configurable | Configurable |

- Detect or explain conflicts with system hotkeys and other applications.
- Do not rely on replacing `Cmd+Shift+5` or `Win+Shift+S` if reserved by the OS.
- Include a first-run onboarding view for permissions, startup behavior and shortcuts.
- Provide status-bar/tray entry points when global shortcuts cannot be registered.

## 14. Privacy, security, and accessibility

### Privacy and security

- Local-only default; telemetry, if ever introduced, must be opt-in and exclude clipboard/media contents.
- No capture starts without user action and clear recording indication.
- Exclude configured applications from history; provide a visible **Pause history** switch.
- Respect the clipboard's source labels/format restrictions when available and avoid reading unnecessary representations.
- Use SQLite transactions, least-privilege file access, integrity checks, and safe cleanup operations.
- Never log raw clipboard text, authentication tokens, screenshot pixel data, or voiceover audio.
- For sensitive image masking, exporting a flattened result must remove underlying unredacted pixels; retaining an editable project means the original may still exist on disk.
- Make **Delete item**, **Delete all history**, **Set retention period**, and **Choose library location** discoverable.
- Offer a way to disable clipboard history entirely while keeping screenshot/recording tools.

### Accessibility

- Keyboard access to capture/editor/library controls.
- Accessible labels, tab order and screen-reader-friendly control descriptions.
- High-contrast UI, visible focus rings and scalable type.
- Color-independent annotation tool feedback and shortcuts configurable for accessibility.

## 15. Performance and reliability

### Proposed targets (validate on representative hardware)

| Metric | Initial target |
| --- | --- |
| Shortcut to screenshot overlay | Feels immediate; aim for < 200 ms on warmed app |
| Capture to editable preview | Aim for < 500 ms for a typical single-display screenshot |
| Clipboard history search | Aim for < 100 ms for ordinary text/filter queries |
| Clipboard restore | Perceptually immediate for text/small images |
| Video preview | Play without full export; use proxies when necessary |
| Encoding | Background jobs; editor remains responsive |
| Crash recovery | Restore autosaved project state and recover finalized media segments when possible |

These are design targets, not benchmark results or guarantees. Instrument cold start, high-DPI monitors, 4K captures, long recordings, GPU changes, low disk space, and memory use.

### Quality-assurance matrix

- Apple Silicon and Intel macOS where supported.
- Windows 11 and a deliberately chosen supported baseline of Windows 10, if required.
- Single, dual and mixed-DPI monitor arrangements.
- Mic/system-audio combinations, device disconnection and silence.
- Empty clipboard, repeated images, very long text, secret-like content, and rapid clipboard updates.
- Long recordings, video export cancellation, interrupted disk writes and relaunch/recovery.
- Image pasting to common target apps; MP4 playback in common video players and browsers.
- UI text and code captures at small font sizes to validate AVIF quality presets.

## 16. Development roadmap

| Phase | Scope | Exit milestone |
| --- | --- | --- |
| **1. Foundation** | Desktop shell, native integration prototypes, tray/menu, shortcuts, SQLite, permissions | App starts on both platforms, stores items and registers shortcuts |
| **2. Screenshot MVP** | Region/window/display capture, editor, crop/pen/arrows/text/blur, AVIF, clipboard PNG | Capture -> annotate -> save -> paste is reliable |
| **3. Clipboard history** | Observer, text/image/link/file history, search, pins, exclusions, cleanup | Fast, usable local-first clipboard panel |
| **4. Screen recorder** | Region/window/display video, mic/system audio, record controls, MP4 export | Reliable recordings with correctly synchronized sound |
| **5. Video editor** | Trim/crop, timeline, static timed annotations, voiceover track/mix, export | Narrated annotated walkthroughs can be produced in-app |
| **6. Polish and release** | AV1 optional export, encoding optimization, backup/recovery, QA, installers/signing | Stable distributable macOS and Windows releases |

### Phase 1: foundation

- [ ] Scaffold Tauri 2 app and shared Rust crates.
- [ ] Implement both OS adapters for at least one basic screenshot capture operation.
- [ ] Implement cross-platform SQLite access, migrations and data directory management.
- [ ] Implement tray/menu items, first-run onboarding, and permission handling.
- [ ] Prove global shortcut behavior and note OS-specific restrictions.

### Phase 2: screenshot MVP

- [ ] Region/window/full-display selection UI.
- [ ] Crop, freehand pen, arrow, line, shape, text, highlight and blur.
- [ ] Undo/redo, editable image project, autosave.
- [ ] Encode flattened AVIF in the background.
- [ ] Copy a compatible bitmap/PNG image to system clipboard.
- [ ] View/reopen a captured screenshot from the library.

### Phase 3: clipboard history

- [ ] Clipboard watcher and supported native clipboard formats.
- [ ] Search, pin, favorite, filter and restore.
- [ ] Deduplication and retention settings.
- [ ] App exclusions, pause history, delete history.

### Phase 4: screen recording

- [ ] Capture region/window/display at configured FPS.
- [ ] Record microphone and supported system audio.
- [ ] Countdown, pause, resume and stop controls.
- [ ] Recover interrupted recordings when technically possible.
- [ ] Export MP4 with expected picture and sound.

### Phase 5: video editing

- [ ] Playback and trim/crop timeline.
- [ ] Timed arrows/shapes/text with start/end values.
- [ ] Separate voiceover takes and original sound controls.
- [ ] Mixed output rendering and progress display.
- [ ] Optional live drawings and AV1/WebM export.

### Phase 6: release

- [ ] Optimize long recordings, high-resolution screenshots and encoding jobs.
- [ ] Validate multi-display and high-DPI rendering.
- [ ] Build signed/notarized macOS distribution and signed Windows installer as applicable.
- [ ] Validate update flows, backup, recovery and data migration.
- [ ] Document media formats, storage policy and privacy behavior.

## 17. MVP definition and acceptance criteria

**Recommended MVP:** build the **screenshot + clipboard product first**; ship the recorder and video timeline as follow-on releases. A first MVP should not require a full video editing engine.

| User story | Acceptance criterion |
| --- | --- |
| Capture | Given a supported OS permission state, a shortcut opens selection, and selected pixels are captured correctly across different DPI scales |
| Annotate | User can add/move/delete arrows, pen strokes, text, crop and highlight; undo/redo works |
| Save | Saving creates a library entry and persists an editable project plus an AVIF rendition |
| Copy | **Save & Copy** places a PNG/bitmap on clipboard that can be pasted into representative external apps |
| History | Text and image clipboard entries appear once after deduplication, can be searched and reused |
| Privacy | Pause and exclusion controls stop future collection as documented; delete removes indexed items and managed files per policy |
| Reopen | Reopening a saved project restores separate annotations without flattening them into the source |
| Offline | All MVP functionality operates without a user account or network connection |
| Reliability | Restart does not corrupt existing library data; interrupted background jobs are handled cleanly |

### Recording and video acceptance criteria (later releases)

- Video can be recorded from a selected region/window/display and replayed with synchronized audio.
- User can trim a clip, crop its image, create an arrow visible only over a selected interval, and export a playable MP4.
- A recorded voiceover is independently movable/trimmable and included in final export.
- Reopening a project preserves annotation timing and unmixed audio sources.
- Background encoding is cancellable and does not freeze the editor.

## 18. Risks and decisions

| Risk / open question | Recommended approach |
| --- | --- |
| Native means actual native widgets or native-installed app? | Assume native-installed; use Tauri UI for v1. Reassess if strict platform UI controls matter. |
| macOS/Windows capture API asymmetry | Prototype platform adapters in Phase 1 before promising parity. |
| Hardware AV1 encoder availability | Offer AV1 as an option, not a guaranteed default; prioritize MP4 compatibility. |
| Editing after AVIF conversion | Keep non-destructive source/project data; do not discard originals until policy permits. |
| Source recordings consume disk | Provide configurable original-media retention and cache quotas. |
| Clipboard image/video interoperability | Output PNG/bitmap for images; file-reference/export for video. |
| Sensitive clipboard items | Conservative defaults; best-effort exclusions; pause and clear-all controls. |
| Video timeline complexity | Start with static timed annotations and a single narration track. |
| FFmpeg packaging/licensing | Review FFmpeg build configuration, linked libraries and redistribution obligations. |
| App store policies and sandbox restrictions | Consider direct distribution first; investigate stores separately for each platform. |

### Product decisions to make early

1. Is Tauri's shared UI acceptable, or must every control be truly native per OS?
2. What minimum macOS and Windows releases will be supported?
3. Should **capture** immediately copy to clipboard, immediately open editor, or follow a configurable preference?
4. Should original image/video sources be retained forever by default, time-limited, or retained only for editable projects?
5. What should happen on clipboard item click: copy only, or simulate paste into the previously active app?
6. Is the product intended primarily for solo local use or eventual teams/cloud sync?

## 19. References

Official documentation and useful starting points for validating the implementation:

- [Tauri 2 documentation](https://v2.tauri.app/)
- [Apple ScreenCaptureKit](https://developer.apple.com/documentation/screencapturekit)
- [Apple NSPasteboard](https://developer.apple.com/documentation/appkit/nspasteboard)
- [Apple VideoToolbox](https://developer.apple.com/documentation/videotoolbox)
- [Microsoft Windows.Graphics.Capture](https://learn.microsoft.com/en-us/uwp/api/windows.graphics.capture)
- [Microsoft AddClipboardFormatListener](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-addclipboardformatlistener)
- [Microsoft WASAPI loopback recording](https://learn.microsoft.com/en-us/windows/win32/coreaudio/loopback-recording)
- [Microsoft Media Foundation](https://learn.microsoft.com/en-us/windows/win32/medfound/microsoft-media-foundation-sdk)
- [libavif](https://github.com/AOMediaCodec/libavif)
- [AOMedia AV1](https://aomedia.org/av1-features/)
- [FFmpeg licensing](https://ffmpeg.org/legal.html)

---

**Version:** 1.0 - 2026-10-19  
**Document format:** Markdown + local PNG illustrations  
**Visual source files:** Corresponding editable SVGs are included in `assets/`.
