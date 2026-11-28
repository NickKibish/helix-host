# Helix Host

A tiny standalone macOS host for **Line 6 Helix Native**.

Helix Native ships only as a plug-in (AU / VST3 / AAX), so playing through it normally means opening Logic Pro, MainStage or another DAW. Helix Host is a single-window app that loads the Helix Native Audio Unit, shows its editor, and routes your audio interface through it — nothing else.

> Helix Host is an independent project and is not affiliated with or endorsed by Line 6 / Yamaha Guitar Group. You need your own licensed copy of Helix Native.

## Features

- Opens Helix Native's own editor in a native window (follows the plug-in's UI scaling).
- **Audio settings** (⌘,): input device, input channel (mono or stereo pair), output device, buffer size.
- Input and output can be **different devices** (e.g. a USB interface in, the Mac's speakers out) — a private aggregate device with drift compensation is created on the fly and is invisible to other apps.
- **Remembers the plug-in state**: the current preset, snapshots and settings are restored exactly as you left them on next launch.
- Reacts to hot-plugging: when an interface is connected/disconnected or the system default device or sample rate changes, audio restarts automatically.
- Low-latency path: one CoreAudio AUHAL unit with Helix rendering directly in its I/O callback (no AVAudioEngine graph, no extra buffering).

## Requirements

- macOS 14 or later (Apple Silicon or Intel)
- [Helix Native](https://line6.com/helix/helix-native.html) installed as an Audio Unit (`/Library/Audio/Plug-Ins/Components/Helix Native.component`)
- Xcode 15+ to build

## Build

The Xcode project is generated from `project.yml` with [XcodeGen](https://github.com/yonaskolb/XcodeGen); a generated `HelixHost.xcodeproj` is committed too, so XcodeGen is only needed if you change the project layout.

```bash
# optional: regenerate the project
brew install xcodegen
xcodegen generate

# build
xcodebuild -project HelixHost.xcodeproj -scheme HelixHost -configuration Release -derivedDataPath build build

# install
mv "build/Build/Products/Release/Helix Host.app" ~/Applications/
```

Or open `HelixHost.xcodeproj` in Xcode and press **Run**.

The app icon is drawn in code by `Tools/make-icon.swift`; run `swift Tools/make-icon.swift` to regenerate `Sources/Assets.xcassets/AppIcon.appiconset` after tweaking it.

The app is ad-hoc signed and built **without** the hardened runtime and sandbox, because third-party Audio Units are loaded in-process.

## First launch

1. macOS asks for **microphone access** — allow it, otherwise the input is silent. (With ad-hoc signing macOS may ask again after each rebuild.)
2. Press **⌘,** and pick your input device, the channel your guitar is on (usually *Mono 1*), the output device and buffer size.
3. Play. The window subtitle shows the active route, e.g. `EVO Mic [1] → EVO4 · 48 kHz · 128 smp`.

The sample rate follows the output device — change it in **Audio MIDI Setup** if needed.

## Where things are stored

| What | Where |
| --- | --- |
| Plug-in state (preset etc.) | `~/Library/Application Support/Helix Host/PluginState.plist` — written every 5 s when changed and on quit |
| Audio settings | `defaults read local.helixhost` |

The state is the plug-in's `ClassInfo` — the same data Logic Pro stores in a project — so restoring it brings back the exact preset you had.

## How it works

| File | Role |
| --- | --- |
| `Sources/PluginHost.swift` | Finds Helix Native (`aumf` / `6HPA` / `LSIX`), opens it as an AUv2 unit, configures formats (1-in or 2-in, 2-out), loads its Cocoa view, saves/restores `kAudioUnitProperty_ClassInfo`. |
| `Sources/AudioIO.swift` | AUHAL setup, aggregate-device handling and the real-time render callbacks (pull input → Helix → output). The render path uses plain C-style state, no allocations or Swift objects. |
| `Sources/HAL.swift` | CoreAudio HAL helpers: device list, channel counts, sample rate, buffer size, aggregate creation. |
| `Sources/Settings.swift` | Persisted settings and the SwiftUI settings window. |
| `Sources/AppDelegate.swift` | Window, menus, microphone permission, device-change listeners, periodic state saving. |

## Limitations / ideas

- No MIDI input yet (e.g. foot controllers for preset switching).
- Sample rate isn't selectable in the app; it uses the output device's current rate.
- Only the Audio Unit version of Helix Native is supported (no VST3 hosting).

## License

[MIT](LICENSE). Helix Native itself is proprietary software by Line 6 and is not included.
