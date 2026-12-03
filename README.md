# CaptureLive: smooth 60 fps console play on your Mac

**CaptureLive** is a free, open-source capture card viewer for **macOS** with low input lag. It turns your **MacBook or Mac** into a monitor for your **PS5, Xbox or Nintendo Switch**, and it can smooth **30 fps console games to 60 fps** on your Mac screen with **frame generation** (similar in spirit to DLSS / FSR frame generation and Lossless Scaling, but made for capture cards on Apple Silicon).

It was built for playing **GTA 6 on a PS5 through a USB capture card on a MacBook Air M2**, but it works with any game and any UVC (driverless) USB capture card.

> **Honest note:** CaptureLive cannot change how fast the game runs on the console. GTA 6 still renders at 30 fps on the PS5.
> CaptureLive generates the in-between frames on your Mac, so **motion on your Mac screen is 60 fps**. Controls still respond
> at the game's 30 fps rhythm, and frame generation adds some delay (numbers below).

---

## Features

- **Low-lag capture viewer.** Frames go from the capture card straight to the GPU with no copies, and are handed to macOS the moment they're ready. About **42–58 ms** from card to screen on a MacBook Air M2, with no tearing.
- **Smooth: 30 → 60 fps frame generation.** Uses Apple's on-device ML frame interpolation (VideoToolbox *Low-Latency Frame Interpolation*). It needs only the video frames, so it works with any console game. No game support or mods needed.
  - Detects the console's repeated frames (a 30 fps game sends each frame twice at 60 Hz).
  - **HUD protection** keeps the crosshair, minimap frame and health bars rock steady, with no flicker.
  - **Detail restore** keeps generated frames as sharp as real ones.
  - A watchdog makes sure the screen never freezes if frame generation stalls.
  - **Smooth 60** (most fluid) or **Smooth 45** (less delay).
  - Option to have the capture card itself deliver **1080p 30 fps** for the most even frame pacing.
- **No tearing (V-Sync) or lowest-lag mode**, switchable live.
- **Colour looks:** *Pop*, *Vivid*, *Punchy* and *Natural*. Pop uses the MacBook's wide P3 colour, keeps skin tones natural and adds adaptive (CAS-style) sharpening.
- **MetalFX upscaling** from 1080p to your Mac's screen resolution (Apple's game upscaler).
- **4K monitor support:** sharp integer 2× scaling on 4K screens, a key to move between screens, and MetalFX remembered per screen.
- **Performance overlay** with a live FPS graph, game fps, delay and GPU time.
- **Shortcut panel**: press **H** at any time.

## Requirements

- A Mac with **Apple Silicon** (M1 or later). Developed and measured on a **MacBook Air M2**.
- **macOS 26 or later** (developed on macOS 27).
- A **USB capture card** that supports **1080p 60 fps** uncompressed (YUY2), such as the many low-cost "USB 3.0 HDMI capture" cards. No drivers needed.
- A console connected to the capture card over HDMI.

## Download (easiest)

1. Download the **CaptureLive-…-macOS-AppleSilicon.zip** file from the [latest release](https://github.com/arshadismyname29-ctrl/CaptureLive/releases/latest).
2. Double-click the zip and move **CaptureLive.app** to your **Applications** folder.
3. Open it. The first time, macOS will say it can't check the app for malware, because CaptureLive is a free open-source app that isn't signed with a paid Apple developer account. Click **Done**, then go to **System Settings → Privacy & Security**, scroll down and click **Open Anyway** next to CaptureLive. You only need to do this once.
4. When macOS asks for **camera** access (capture cards appear as cameras), click **Allow**.

## Install (build from source)

If you'd rather build it yourself, you need Xcode or the Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/arshadismyname29-ctrl/CaptureLive.git
cd CaptureLive/app
./build.sh
open ../CaptureLive.app
```

On first launch macOS asks for **camera** access (capture cards appear as cameras). Click **Allow**.

## Keys

| Key | What it does |
|---|---|
| **H** | Show / hide all shortcuts |
| **G** | Smooth frame generation: Off → 60 → 45 |
| **I** | Smooth 60 card input: 30 fps (most even pacing) ↔ 60 fps (lower delay) |
| **T** | No tearing (V-Sync) ↔ lowest lag (may tear) |
| **U** | MetalFX upscaling on / off (remembered per screen) |
| **C** | Colour look: Pop → Vivid → Punchy → Natural |
| **P** | Performance overlay (FPS graph) |
| **M** | Move to the next screen |
| **F** | Full screen on / off |
| **Q** / **Esc** | Quit |

## Measured performance (MacBook Air M2, PS5 → USB capture card, GTA 6)

| Mode | Shown on screen | Delay, card → screen |
|---|---|---|
| Smooth off, no tearing | 60 fps (game's own 30) | ~42–58 ms |
| Smooth off, lowest lag (tearing) | 60 fps | ~21 ms |
| **Smooth 60**, card input 60 | **60 fps**, about one repeated frame a second (many USB cards reach only ~59 fps at 1080p) | ~70 ms |
| **Smooth 60**, card input 30 | **60 fps, perfectly even pacing** | ~98–100 ms |
| Smooth 45 | ~45 fps | ~56–58 ms |

The delay drifts by up to one screen refresh (16.7 ms) as the console's and the Mac's timing line up differently. Most USB capture cards add their own fixed delay, which no app can remove.

## Tips for the best result

- **On the PS5:** set the resolution to **1080p** and turn **HDR off** (Settings → Screen and Video).
- **On the Mac:** with CaptureLive in front, open **Control Center → Video Effects** and turn **Reactions** off. It runs a model on every frame and competes with frame generation.
- Pause heavy background work (like iCloud Drive sync) while playing, because the capture driver needs CPU time too.
- Plug the capture card **straight into the Mac**, not through a hub.
- For sound, use headphones in the controller: CaptureLive is video only, for the lowest delay.

## FAQ

**Can I play GTA 6 at 60 fps on a Mac?**
GTA 6 runs on PS5 and Xbox, not on macOS. With a capture card and CaptureLive, you can play it on your Mac's screen and see **60 fps motion** instead of 30. The game itself still runs at 30 fps on the console.

**Does it use DLSS, FSR or XeSS frame generation?**
No. Those need data from inside the game (motion vectors and depth), and a capture card only provides finished pictures. XeSS frame generation is Windows-only. CaptureLive uses Apple's own frame interpolation, which works from two finished frames. See [FRAMEGEN-RESEARCH.md](FRAMEGEN-RESEARCH.md) for the full comparison.

**Can it show 120 fps?**
Not on 60 Hz screens like the MacBook Air's or most office monitors. A 60 Hz screen can't show more than 60 frames a second.

**Is this like Lossless Scaling for Mac?**
It's a similar idea (frame generation without game support), built specifically for capture cards on macOS.

## How it works (short version)

Capture card (1080p60) → zero-copy GPU texture → repeat-frame detection → Apple VideoToolbox ML interpolation at 720p (~5–8 ms on an M2) → detail restore and HUD protection → colour look and CAS sharpening → optional MetalFX upscale → tear-free hand-over to macOS with a queue of at most 2 frames.

All the measurements and decisions behind it are in [FRAMEGEN-RESEARCH.md](FRAMEGEN-RESEARCH.md).

For troubleshooting, run with `--stats` to log live performance to `~/Library/Logs/CaptureLive.log`:

```bash
open CaptureLive.app --args --stats
```

## Disclaimer

CaptureLive is an independent project. It is not affiliated with, endorsed by, or connected to Sony Interactive Entertainment, Rockstar Games, Microsoft, Nintendo or Apple. PlayStation and PS5 are trademarks of Sony Interactive Entertainment; Grand Theft Auto and GTA are trademarks of Take-Two Interactive. They're mentioned only to describe compatibility.

## Licence

MIT. See [LICENSE](LICENSE).
