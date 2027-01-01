<p align="center">
  <img src="Documentation/Artwork/pixyconsole-icon.png" alt="PixyConsole app icon" width="128">
</p>
<h1 align="center">PixyConsole</h1>
<p align="center"><strong>A lightweight, native macOS menu bar controller for EMEET PIXY 4K.</strong></p>
<p align="center">
  Camera control · Local face tracking · Saved framing · Audio and image settings
</p>
<p align="center">
  <code>v0.1.56 (source)</code> &nbsp; <code>macOS 14+</code> &nbsp; <code>Apple Silicon tested</code> &nbsp; <code>4.1 MB</code>
</p>

<p align="center">
  <a href="https://github.com/chris-horvath/PixyConsole/releases"><strong>Download the public beta for Apple Silicon</strong></a>
</p>

<p align="center">
  <img src="Documentation/Screenshots/pixyconsole-light.png" alt="PixyConsole feature overview in light mode with all sections expanded" width="292">
  &nbsp;
  <img src="Documentation/Screenshots/pixyconsole-dark.png" alt="PixyConsole feature overview in dark mode with all sections expanded" width="292">
</p>
<p align="center"><sub>Light and dark feature previews · Example settings; all controls shown active for illustration. Availability in the app depends on camera mode.</sub></p>

PixyConsole is an independent, unofficial project. It is not affiliated with, endorsed by or sponsored by EMEET. EMEET and PIXY identify the compatible camera.

## 💡 Why PixyConsole?

A focused alternative to EMEET Studio, designed around everyday use of the PIXY 4K.

- **Tiny footprint.** Just **4.1 MB** installed, compared with **600 MB** for EMEET Studio 2.0.9 on the same Mac. That is about 0.7% of the original app's size.
- **Resource-conscious by design.** Uses native macOS frameworks and does not continuously capture or process video in the background. Software Tracking starts only when enabled.
- **Better low-light face tracking.** Software Tracking uses Apple’s Vision framework locally on your Mac to follow faces when the camera's built-in AI Tracking struggles, with a trade-off in movement precision.
- **Visible microphone mute.** The physical LED turns red when muted in Standard or Software Tracking mode and returns to the appropriate green or blue status when unmuted. Native AI Tracking and Privacy retain their firmware-owned indicators.
- **Your preferred startup framing.** Save a custom pan, tilt and supported zoom as the Startup position, automatically recalled when the camera is ready. The physical center position remains independently accessible.
- **Fewer steps for everyday adjustments.** A compact menu bar panel, native right-click shortcuts, one-click position recall, automatic selection of the highest available frame rate and clear zoom availability eliminate the need to open a full settings window.

*Size comparison: total regular-file bytes inside the installed app bundles (PixyConsole 0.1.55 and EMEET Studio 2.0.9). CPU and memory usage depend on the enabled features and have not been comparatively benchmarked. Features and behavior are specific to the tested wired PIXY 4K.*

## 🧩 Compatibility and requirements

| Camera | USB VID:PID | Status |
| --- | --- | --- |
| EMEET PIXY 4K (wired) | `328f:00c0` | Tested on Apple Silicon |
| EMEET PIXY 2K | `328f:0118` | Experimental USB support; testers wanted |
| EMEET PIXY 4K Wireless | Unverified | Testers wanted; USB compatibility unknown, Wi-Fi control not implemented |

- The app recognizes only the exact wired PIXY 4K and 2K USB IDs and requires one supported camera at a time. The [emeet-pixyd project](https://emeet-pixyd.lars.software/getting-started/supported-devices/) reports hardware verification of PIXY 2K on Linux; this does not establish macOS compatibility. PIXY 2K has experimental capability-checked native UVC controls (including finite manual pan/tilt steps at the device's default speed) and HID mode/audio settings. Software Tracking, custom LED colors, startup auto-recall and automatic centering before Privacy are disabled on 2K until verified on hardware.
- macOS 14 or later; Apple Silicon tested.
- Xcode Command Line Tools (Swift and Clang) only for building from source.
- Source builds use Xcode Command Line Tools and fetch a pinned, SHA-256-verified libusb release automatically. The built app includes libusb, its license, and its corresponding upstream source. No Homebrew or OpenMTP is required.

## 🛠️ Build and install

Download the prebuilt Apple Silicon DMG from [GitHub Releases](https://github.com/chris-horvath/PixyConsole/releases): open the disk image, then drag PixyConsole to Applications. The app is self-contained and does not require Homebrew. This beta is ad-hoc signed, not notarized; macOS Gatekeeper may block the first launch. Review the release notes and verify the provided SHA-256 first. Source builds are an alternative. Do not disable Gatekeeper globally.

**From the repository root:**

```sh
./install.sh
```

This builds and ad-hoc signs the app, installs it in `/Applications/PixyConsole.app` and launches it. To build without installing, run `./build.sh`; the result is in `build/PixyConsole.app`.

The app icon and status icon artwork are included in Resources. No external icon files or separate runtime dependencies are required. The controller does not capture video by default, capture audio, run a network listener, or register itself to launch at login unless you explicitly enable Start at login. Explicitly enabling Software Tracking opens a local video session.

## ✨ Features

### Camera and microphone
- A camera power switch toggles Standard and Privacy modes. On the verified PIXY 4K, turning the camera off first attempts to return it to center; Privacy is requested even if centering fails. The experimental PIXY 2K requests Privacy without the extra centering move.
- AI Tracking remains available through the camera's gestures. The status icons reflect Standard, Tracking, Privacy, muted microphone and disconnected states, adapting to light and dark appearances with contrast-aware status colors. The muted microphone glyph is red in both Standard and Tracking modes.
- Independent microphone mute/unmute using the macOS CoreAudio device mute property, when supported. In Standard/Standby, the verified LED turns red while muted and returns to green when unmuted. Software Tracking requests blue during active analysis and red while muted. Native AI Tracking (including lost-target status) and Privacy retain firmware-owned indicators. The microphone control is disabled in Privacy.
- Native right-click menu for turning the camera on/off, muting/unmuting the microphone when on, starting/stopping Software Tracking, optional Start at login, About PixyConsole, and quitting.

### Menu bar status icons

![Menu bar status icons: Privacy (camera and microphone disabled), Standard (camera enabled, microphone unmuted), Tracking (AI or Software Tracking active), Muted (camera enabled, microphone muted), Disconnected (no supported camera detected).](Documentation/Artwork/icon_states.jpg)

*The crossed-out camera icon is included in v0.1.56 source builds; the v0.1.55 beta DMG uses the previous unavailable icon.*

### Position and saved positions
- On the verified PIXY 4K, hold the direction buttons to pan or tilt at 60°/s, with a controlled stop on release. Center and saved position recall use 100°/s. The experimental PIXY 2K uses finite UVC steps and its firmware's default speed instead.
- Spatial radial pan/tilt controls, a native digital zoom slider where supported, and live pan, tilt and zoom values. On the wired PIXY 4K, joystick directions follow the displayed image when either native flip is enabled; Center and saved-position coordinates remain physical.
- Save, recall and delete named positions locally. The first, non-deletable **Startup** position can be edited with the pencil/checkmark button and stores pan, tilt and available zoom. On the verified PIXY 4K it is recalled on startup, reconnect and transition from Privacy to Standard/Standby when manual control is available, without waking a private camera or interrupting Tracking.
- The center button returns to the physical zero position without changing zoom.

### Video
- Resolution and frame-rate menus use the selected physical camera's advertised formats; PIXY 2K is capped at its [specified 2560 × 1440 maximum](https://emeet.com/products/emeet-pixy). Changing resolution selects the highest supported FPS automatically; FPS can also be selected independently.
- On the PIXY 4K, at **3840 × 2160 / 30 fps** and **1920 × 1080 / 60 fps**, digital zoom is unavailable. At 1080p/60 the same restriction is specified for the PIXY 2K. The FPS menu displays `(No zoom)` and the zoom slider is dimmed and disabled at 100%. Saved position recall skips unavailable zoom without altering its saved value.
- Other video applications may override the selected format. The displayed FPS is the configured rate, not measured live throughput.
- Horizontal and vertical flip change the physical camera's image directly on the verified wired PIXY 4K. Both were visually tested in Photo Booth with readback and restoration. No virtual camera is required. Flip controls are disabled during Software Tracking and on unverified variants.

### Audio and image
- Noise cancellation: Light, General and Strong, matching the [manufacturer's three noise-cancellation levels](https://emeet.com/products/emeet-pixy). **General** is the one-time default on the verified wired 4K when ready and not in use by another video app. Later choices are respected; Privacy and native Tracking are not changed. Experimental 2K settings are changed only explicitly.
- White Balance: automatic or manual temperature (2300–7500 K on the tested device).
- Brightness, Contrast, Color Tone, Saturation and Clarity. Brightness requires an active video stream.

### Camera settings
- Anti-Flicker: 50 Hz or 60 Hz. Changing this setting requires an active video stream.
- Firmware Auto Privacy: Never, 10 seconds, 1 minute or 15 minutes. Never is recommended for audio-only calls because firmware Privacy also mutes the microphone. Nonzero timeout writes have not yet been verified on hardware.

### Interface
- Optional **Start at login**, managed using macOS Login Items (off by default); About PixyConsole displays the installed version, creator, license and GitHub link.
- Compact, native menu bar interface with collapsible sections. Saved Positions is open by default and reopens when another section is closed. Click its own header to collapse all sections. Clicking outside the panel dismisses it. A temporary AppKit mouse-down monitor is used solely for dismissal while the panel is open; it does not monitor keystrokes or record input.
- The panel height is constrained to the display where the menu bar item was clicked, with vertical scrolling if needed. Multi-display behavior still needs further real-world validation.

## 🔒 Privacy and limitations

**Privacy mode is not a physical disconnect or a system-wide camera access lock.** Firmware Privacy mutes both video and audio, but an application opening the physical camera may wake it even when PixyConsole is not running. Disconnect the USB device or use a physical power/data switch for guaranteed isolation.

The app uses the three owner-verified discrete LED states (red, green, blue); arbitrary RGB, brightness control, pulsing and native AI Tracking subject-loss detection are not verified. Hardware-global video-only mute, manual 90° rotation and background blur have not been verified. Native horizontal and vertical flip have been verified on PIXY 4K.

Pan/tilt movement, modes, audio modes, image adjustments and selected video-format changes have been tested on the wired PIXY 4K on the maintainer's Apple Silicon Mac. Experimental 2K support and other macOS configurations remain unverified. This is beta software; stop testing if unexpected camera or microphone behavior occurs.

## 🎯 Software Tracking

**Software Tracking** is currently available only for the verified PIXY 4K. It is a host-side alternative to the camera's built-in **AI Tracking**. Apple Vision detects faces on the Mac and follows the subject with the physical PIXY gimbal, including in lighting where the built-in tracker may struggle, with a trade-off in movement precision.

- Enable the switch in the Software Tracking section or the native context menu; it is off by default. Allow camera access when macOS asks. Disable the camera's AI Tracking gesture first.
- The owner-validated tracking algorithm (prototype 0.1.18) uses natural face framing, distance-based responsiveness, an eased pan/tilt curve, a stationary dead zone, bounded recovery at the frame edge and natural completion of short, slow moves.
- **Responsiveness:** while Software Tracking is enabled, adjust the size of the tracking zones, from relaxed to responsive. The default is 50%; your adjustment is saved locally.
- Manual position, zoom, saved-position recall and device-setting controls are disabled while Software Tracking is active. Turn it off to resume manual adjustments. Camera power and microphone mute remain available.
- Software Tracking uses only the wired PIXY’s raw video feed. Close any other app already using the physical camera if capture is unavailable.
- Software Tracking requests a steady blue LED during active analysis, with red taking priority when muted and green restored on stop. Native AI Tracking and Privacy retain firmware-owned LEDs. Alternating blue/green was tested but rejected because sharing the device command queue caused irregular timing; smooth motor control takes priority.
- Tracking motor directions account for the firmware's confirmed horizontal and vertical flip states. If those states change externally or auto-rotate is enabled, tracking stops or refuses to start rather than moving in the wrong direction.
- All face detection and movement planning run locally on your Mac using Apple’s Vision framework, without cloud processing, audio capture or recording images. Privacy mode, native AI Tracking, disconnect, stale frames and quitting cancel movement.
- The tracking algorithm was physically validated on Apple Silicon; the refined speed and settling policy were tested in the tracking prototype.

## 🛠️ Development status

Source, required assets, documentation and build scripts are included. Development experiments, test recordings and compiled binaries are not included.

## 🧪 Beta testing and compatibility reports

Feedback from other Mac users is especially welcome, including owners of the **PIXY 2K** and **PIXY 4K Wireless**. Please [open a GitHub issue](https://github.com/chris-horvath/PixyConsole/issues) with:

- Exact camera model, firmware version (if known), and USB Vendor ID / Product ID (available in macOS System Information → USB).
- Mac model or chip, macOS version, and connection type (direct USB, USB hub, or Wi-Fi).
- Whether installation, launch and camera detection worked. For the wired 4K or experimental 2K model, report separately whether camera on/off, manual pan/tilt, zoom, video format, audio/mic and image settings work. Note whether the reported values match the physical device. Software Tracking and custom LEDs are initially disabled on 2K.
- If the camera is unrecognized, report the USB IDs and stop there; do not try to force unsupported controls. For Wireless, start with a direct USB data connection.

Please do not include device serial numbers, private video/audio, or other personal information in public reports.

## 📜 License

PixyConsole's original source code and artwork are licensed under the [MIT License](LICENSE), unless otherwise noted. See [Third-party notices](THIRD_PARTY_NOTICES.md) for libusb’s LGPL-2.1-or-later license, the corresponding source archive and library replacement instructions, and protocol research acknowledgements.

Protocol references: [emeet-cli](https://github.com/dheldt/emeet-cli), [pixy-control](https://github.com/aronpc/pixy-control), [emeet-pixyd](https://github.com/LarsArtmann/emeet-pixyd).

EMEET and PIXY identify compatible hardware and belong to their respective owner(s). The license grants no rights in third-party trademarks.
