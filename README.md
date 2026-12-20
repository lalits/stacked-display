# StackedDisplay

[![Build](https://github.com/lalits/stacked-display/actions/workflows/build.yml/badge.svg)](https://github.com/lalits/stacked-display/actions/workflows/build.yml)

Make macOS treat two or more monitors as **one display**.

macOS has no display spanning: every monitor is its own desktop, a window cannot be maximised across two of them, and stacked or side-by-side portable monitors always behave as separate screens. StackedDisplay sits in the menu bar and merges the monitors you pick into a single large display that windows, the Dock and full-screen apps all see as one screen.

- Works with stacked (one above the other), side-by-side and mixed layouts
- One switch in the menu bar, plus a global shortcut (Control+Option+Command+M)
- Survives unplugging: it pauses, then merges again when the monitors come back
- Moves your windows onto the merged display, in the same spot, and back again when you switch off
- Bezel gap compensation, so lines crossing the bezel stay straight
- No kernel extension, no driver, no restart or logout

## How it works

1. It creates a virtual display as large as the chosen monitors combined.
2. It captures that virtual display with ScreenCaptureKit.
3. On each real monitor it shows a borderless full-screen window containing that monitor's slice of the picture.
4. The real monitors are parked at a corner of the desktop so the pointer and new windows stay on the merged display.

Switching off, or quitting, removes the virtual display and puts the monitors back where they were.

## Requirements

- macOS 14 or newer (built and used on macOS 26, Apple silicon)
- Xcode Command Line Tools to build (`xcode-select --install`)

## Build and run

```sh
./build.sh
open ~/Applications/StackedDisplay.app
```

On first run macOS asks for two permissions:

| Permission | Why | Required |
| --- | --- | --- |
| Screen & System Audio Recording | To copy the merged display's picture onto the monitors | Yes |
| Accessibility | To move other apps' windows onto the merged display and back | No, but windows left on the real monitors stay hidden without it |

Nothing is recorded, saved or sent anywhere. The app has no network code.

## Tests

```sh
./test.sh
```

Runs the tests for the layout maths (`Layout.swift`): merged display size, bezel gap and each monitor's slice, for side-by-side, stacked and grid arrangements. They need no monitors and no Xcode project.

## Options

All options are in the menu bar icon's menu.

| Option | What it does | Default |
| --- | --- | --- |
| Merge displays | The on/off switch | On |
| Monitors to merge | Which external monitors take part. The layout comes from System Settings > Displays | All external monitors |
| Merged display position | Where the merged display sits relative to the main screen: right, left, above or below | Right |
| Bezel gap | Pixels skipped between monitors, to account for the bezels | None |
| Frame rate | 30 or 60 fps. 30 uses less CPU and GPU | 60 |
| Merge when StackedDisplay opens | Start merged, or wait for the switch | On |
| Move windows along when merging | Carry windows onto the merged display and back | On |
| Keep pointer off the hidden monitors | Bounce the pointer back if it reaches a parked monitor | On |
| Use merged display as main display | Put the menu bar and Dock on the merged display | Off |
| Keyboard shortcut | Control+Option+Command+M toggles merging | On |
| Open at login | Start with the Mac | Off |
| Bring hidden windows here | Move stranded windows onto the merged display now | |

## Limitations

- **Some latency.** The picture is a live capture, so it is a frame or two behind. Fine for code, documents and browsing; not ideal for fast games.
- **Recording indicator.** macOS shows its screen-recording indicator while merging is on, and asks you to re-confirm the permission from time to time.
- **Protected video.** DRM-protected video may show as black on the merged display.
- **Private API.** The virtual display uses `CGVirtualDisplay`, which Apple does not document. It can change between macOS releases, and it rules out the Mac App Store.
- **Unsigned builds.** A build signed ad hoc gets a new identity every time, so macOS asks for the permissions again after each rebuild. Signing with a stable certificate avoids this.
- **Windows on other Spaces** may not be moved automatically; use Mission Control to drag them over.
- Retina (HiDPI) monitors and using the merged display as the main display have had little testing.

## Troubleshooting

- Log file: `~/Library/Logs/StackedDisplay.log`
- Monitors stuck in an odd arrangement after a crash: open and quit StackedDisplay once, or rearrange them in System Settings > Displays.
- A permission shows as on but does not work after a rebuild: run `tccutil reset ScreenCapture local.stackeddisplay` and `tccutil reset Accessibility local.stackeddisplay`, then grant again.

## Roadmap

- Custom keyboard shortcut
- Per-monitor rotation and mixed resolutions with scaling
- Remembered profiles per set of monitors
- HiDPI canvas with downsampling for sharper text
- Lower-latency path using a display stream
- App icon, signed and notarised releases, Homebrew cask

## License

MIT. See [LICENSE](LICENSE).
