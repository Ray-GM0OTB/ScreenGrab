<p align="center">
  <img src="icon.png" width="128" alt="ScreenGrab icon">
</p>

<h1 align="center">ScreenGrab</h1>

<p align="center">
  A fast, native macOS menu bar app for high-resolution screenshots, quick markup and screen recording.<br>
  It never disturbs what's on screen: open menus and drop-downs stay in the shot.
</p>

<p align="center">
  <img alt="macOS 14+" src="https://img.shields.io/badge/macOS-14%2B-blue">
  <img alt="Apple Silicon and Intel" src="https://img.shields.io/badge/Apple%20Silicon%20%26%20Intel-native-brightgreen">
  <img alt="Swift" src="https://img.shields.io/badge/Swift-AppKit%20%2B%20ScreenCaptureKit-orange">
  <img alt="MIT licence" src="https://img.shields.io/badge/licence-MIT-lightgrey">
</p>

> **About the screenshots:** the images below are illustrations of ScreenGrab's interface, drawn to match the app.
> They aren't captures from a running copy.

---

## Features

- **Pixel-perfect grabs**: every display is captured at its full native (Retina) resolution, with the right DPI metadata.
- **Doesn't disturb your screen**: the screen is frozen the instant you press the hotkey, *before* anything appears,
  so open menus, drop-downs, tooltips and hover states end up in the grab. The app you're using keeps focus.
- **Area or full screen**, sent to the **clipboard** or saved to a **file** (PNG, JPEG or TIFF).
- **Precise selection** with a pixel magnifier, colour readout (hex), live size and crosshair guides.
- **Preview and markup** before you copy or save: **crop**, **marker**, **highlighter**, 7 colours, 3 sizes, undo and redo.
- **Drag and drop**: drag the image straight out of the preview into Mail, Messages, Finder and other apps.
- **Screen recording** (macOS 15+) of an area or the whole screen, at 30 or 60 fps, with optional system audio,
  microphone and click highlighting. Saved as MP4 (H.264) or MOV (HEVC).
- **Delayed grab** (3, 5 or 10 s) for menus that only stay open while you hold the mouse button.
- Lives quietly in the **menu bar**, with no Dock icon. Optionally opens at login.

## Screenshots

### Select an area: open menus stay in the shot
![Selecting an area with a drop-down menu still open, showing the magnifier and size readout](docs/screenshots/select.png)

### Preview with crop, marker and highlighter
![The preview window with the markup toolbar, a red marker annotation and a yellow highlight](docs/screenshots/preview.png)

### Menu bar menu
![The ScreenGrab menu bar menu showing the Capture, Record, Saving and Options sections](docs/screenshots/menu.png)

### Screen recording
![An area being recorded, outlined in dashed red, with a red timer in the menu bar](docs/screenshots/record.png)

---

## Install

ScreenGrab is built from source in about 30 seconds. All you need is Apple's free command line tools.

```bash
xcode-select --install          # only if you don't already have the Swift compiler
git clone https://github.com/Ray-GM0OTB/ScreenGrab.git
cd ScreenGrab
bash build.sh install            # builds, installs to ~/Applications and launches
```

A viewfinder icon appears in the menu bar. The first time you grab, macOS asks for **Screen & System Audio Recording**
permission. Allow it, then quit ScreenGrab from its menu and open it again.

### Make a disk image (.dmg)

```bash
bash make_dmg.sh                 # creates build/ScreenGrab-1.0.dmg with a drag-to-Applications window
```

> ScreenGrab is signed with a local certificate rather than an Apple Developer ID. If you copy it to another Mac, macOS
> will say it's from an unidentified developer. Right-click the app and choose **Open** the first time.

## Hotkeys

| Keys | Action |
|---|---|
| ⌃⇧4 | Select an area → clipboard |
| ⌃⇧5 | Select an area → file |
| ⌃⇧3 | Whole screen (the one the mouse is on) → file |
| ⌃⇧6 | Record an area (press again to stop) |
| ⌃⇧7 | Record the whole screen (press again to stop) |

**While selecting:** drag to choose an area, click or press ⏎ for the whole screen, and press Esc or right-click to cancel.

To change the hotkeys, edit the `Keys` section at the top of [`Sources/ScreenGrab.swift`](Sources/ScreenGrab.swift) and rebuild.

## Preview and markup

After you select an area, a preview window opens. Press ⏎ to do what your hotkey would have done (⌃⇧4 copies, ⌃⇧5 saves),
or use **Copy** (⌘C), **Save** (⌘S) or **Save As…** (⇧⌘S). Press Esc to discard the grab.

| Tool | Key | What it does |
|---|---|---|
| Select | V | Drag the image out to share it |
| Crop | C | Drag the edges or corners, drag inside to move, or drag outside to start again. Press ⏎ or double-click to apply |
| Marker | M | Draw freehand. Hold ⇧ for a straight line |
| Highlighter | H | A translucent highlighter pen |

Undo with ⌘Z, redo with ⇧⌘Z, or use **Revert** to go back to the original. Edits are applied at full resolution.
To skip the preview, turn off **Preview After Selecting** in the menu.

## Screen recording

Requires macOS 15 (Sequoia) or later. After an optional 3-second countdown, the menu bar icon becomes a red record button
with a timer. Click it, or press the hotkey again, to stop. A dashed red outline marks the recorded area. It isn't
recorded itself.

Under **Recording Options** you can choose:
- **MP4 (H.264)**, which plays everywhere and is capped at 4096 px, or **MOV (HEVC)**, which gives smaller files and goes up to 8K
- **30 or 60 fps**, **system audio**, **microphone**, **show mouse clicks**, the **countdown**, and **open when finished**

## How it works

- **Capture:** [ScreenCaptureKit](https://developer.apple.com/documentation/screencapturekit) `SCScreenshotManager`
  grabs each display at its backing-pixel resolution.
- **No focus stealing:** global hotkeys use Carbon `RegisterEventHotKey`, so no Accessibility permission is needed and
  ScreenGrab never activates. The selection overlay is a non-activating panel that shows the frozen frame.
- **Recording:** `SCStream` with `SCRecordingOutput` writes hardware-encoded video straight to disk.
- **Stable permissions:** `build.sh` signs the app with a local "ScreenGrab Local Signer" certificate (created once in
  your login keychain), so macOS keeps the Screen Recording permission when you rebuild.

## Project layout

```
Sources/ScreenGrab.swift   The whole app (AppKit, ScreenCaptureKit, Carbon hotkeys)
Info.plist                 App bundle settings (menu bar app, microphone usage text)
build.sh                   Build, sign and optionally install the app
make_dmg.sh, dmg/          Disk image packaging (background, window layout)
icon.png                   1024×1024 app icon (converted to .icns at build time)
docs/screenshots/          Illustrations used in this README
```

## Requirements

- macOS 14 Sonoma or later (screen recording needs macOS 15 Sequoia or later)
- Xcode or the Xcode Command Line Tools (`xcode-select --install`)

## Licence

[MIT](LICENSE)
