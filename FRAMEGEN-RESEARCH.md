# Frame generation for CaptureLive: research (2026-12-02)

**Question:** can we add XeSS or FSR frame generation to CaptureLive (capture card → Mac viewer)?

**Short answer:** not XeSS or FSR. Both are built to run *inside a game* and need data that a capture card
can't provide. The option that fits is Apple's **VideoToolbox Low-Latency Frame Interpolation**
(macOS 26+). It needs only the previous and current video frame. We tested it on this M2: it works at
1080p and takes about 17 ms per generated frame.

## Why FSR and XeSS don't fit

Our app receives finished pictures from the HDMI capture card. Game frame generators need extra data from
the game engine for every frame:

| Tech | Needs from the game | Platforms | Fit for a capture card on a Mac |
|---|---|---|---|
| **AMD FSR 3.1 frame gen** (FidelityFX SDK, open source) | Motion vectors + depth at render resolution, camera info | DX12, Vulkan (no Metal) | ❌ No motion vectors or depth from HDMI. Porting the HLSL to Metal and inventing the inputs would be a large effort with poor results |
| **AMD FSR 4 / ML frame gen** | Same game inputs | DX12, RDNA4 Radeon only | ❌ |
| **AMD Fluid Motion Frames (AFMF)** | Nothing (driver-level) | Windows + Radeon driver only | ❌ Not an SDK; can't be embedded |
| **Intel XeSS-FG (XeSS 2/3)** | Motion vectors, depth, view/projection matrices; XeLL required | Windows 10/11, **DirectX 12 only**, closed binaries | ❌ No macOS build at all |
| **Apple MetalFX Frame Interpolation** (macOS 26) | Two frames **+ motion vectors + depth** | Metal | ❌ Same problem: needs game data |
| **Lossless Scaling LSFG / lsfg-vk** | Nothing (works on video-like input) | Windows app; lsfg-vk is a Linux Vulkan layer that loads the Windows `Lossless.dll` | ❌ No macOS or MoltenVK support exists |
| **Apple VideoToolbox Low-Latency Frame Interpolation** | **Only the previous frame + current frame** (ML model, no motion vectors) | macOS 26+, Apple Silicon | ✅ **Fits** |

## Apple's interpolator measured on this Mac

A small benchmark program (it creates two 1080p/720p test frames and times `VTLowLatencyFrameInterpolation`), run on the M2 with macOS 27.2:

- `VTLowLatencyFrameInterpolationConfiguration.isSupported` → **YES**
- Maximum size at 1× (no upscaling): **1920 px per side, 1920×1080 pixels in total**, so exactly 1080p
- Pixel format: **`420v` only**. The card supports `420v`, but it measured about 5 ms slower than the `yuvs` format we use now.
- First start: **~3.7 s** to load the ML model (do it off the UI thread at launch)
- **1080p, 1 in-between frame: ~17 ms average (16–24 ms)**
- It also has a 2× upscale + interpolate mode (e.g. 960×540 → 1080p). That isn't useful here because the source is already 1080p.

## What it would and wouldn't do

- **Only helps 30 fps games.** The MacBook Air screen is 60 Hz, so a 60 fps game can't be shown any
  smoother. For a 30 fps game (the card sends each frame twice at 60 Hz), we'd discard the duplicates,
  generate the in-between frame, and show real 60 fps motion.
- **It adds input lag, unavoidably.** To create the frame between A and B, we must already have B. So B
  gets shown later than it is now:
  - each real frame is delayed by about **17 ms (processing) + ~17 ms (half a 30 fps frame)** ≈ **+34 ms**
  - tear-free total: **~43 ms now → ~75–80 ms**; lowest-lag mode: **~21 ms → ~55 ms**
- **Quality:** it's an ML video interpolator (made for video calls and streaming), so expect some artifacts
  in fast motion and on HUD elements like the minimap, speedometer and text. Game frame generators avoid these
  by using the game's own motion data.

## Implementation plan (if we build it)

1. **Optional "Smooth" mode** on a key (e.g. **G**), off by default because it adds lag. Show the toast
   "Smooth (adds ~35 ms lag)".
2. Capture in `420v` while Smooth is on (the interpolator's only format). Keep `yuvs` when it's off.
3. **Duplicate detection:** compare each new frame against the last unique one on the GPU, using a
   downsampled difference in a tiny Metal compute pass, so we keep only the 30 unique frames per second.
   Handle uneven game pacing (a frame occasionally repeated 3× instead of 2×).
4. On each new unique frame B: run `VTFrameProcessor.process` with phase 0.5 on (A, B) on a background
   queue. Then queue **mid(A,B)** and **B** to our existing tear-free presenter, timed one refresh apart.
5. **Auto-bypass:** if the source is already about 60 unique fps, or the interpolator falls behind (>20 ms),
   pass frames through untouched so it never makes things worse.
6. Run the colour grade (Pop look) after interpolation so all frames match. Add Smooth's stats to `--stats`.

Rough effort: a focused day of work in `app/main.swift`. Main risk: the image quality of the ML interpolator on
fast gameplay. We'd judge that by eye.

## Built (2026-12-02): Smooth mode, G key

Implemented in `app/main.swift` (`SmoothEngine` and `MetalRenderer.smoothFrame`). Off by default; the setting is remembered.
Measured on the M2 with `--stats --smooth --simulate30` (drops every other frame to mimic a 30 fps game):

| | Result |
|---|---|
| Unique frames in | 30 fps |
| Generated frames | 30 fps, **20.6 ms avg** (worst ~26 ms) |
| Shown | **steady 60 fps**, no tearing |
| Card → screen delay | **~77–85 ms** (vs ~43 ms with Smooth off) |
| Engine start | ~3.7 s the first time, ~70 ms when cached |

- With a 60 fps source, the app detects it and generates nothing (checked: 60 unique fps, 0 generated).
- **Repeat detection (fixed after real-game testing):** the capture card adds faint noise, so the PS5's two
  copies of a 30 fps frame are never identical. Measured on GTA: repeats change ~0.3% of pixels and new
  frames ~0.9% when the scene is still, so a fixed threshold failed (it counted all 60 frames as unique and
  generated nothing). The detector now samples a 320×180 brightness grid and learns the low/high
  **alternating rhythm** over the last 24 frames. It only drops repeats when that rhythm is clearly present,
  so a 60 fps game is never touched. On real 30 fps gameplay: 30 unique, 30 generated, **60 distinct frames
  shown**, ~82 ms card→screen.
- If generation averages more than 26 ms, the app passes frames through for 5 s.
- Not yet checked: image quality on real 30 fps gameplay, and pressing G while running (switching formats at runtime).

## Round 3 (2026-12-02): lower delay and sharper generated frames

- **Generating at 720p** (Apple's model): 3.9–5 ms vs 15.8–19 ms at 1080p. There's a cliff: 810p–972p still
  take 11–15 ms. The hardware scaler (`VTPixelTransferSession`) makes the 720p `420v` copies straight from
  the card's `yuvs` frames, so capture stays in the faster format (card→app 18 ms instead of 23 ms).
- **Detail restore:** 720p in-between frames had only ~28% of the real frames' fine detail (4.9 vs 17.5),
  which made Smooth look flat. The detail 720p loses (real frame − its 720p copy) is added back from both
  real frames, faded where they disagree (motion) to avoid ghost edges. Result: 15.1 vs 17.5, and the
  +0.30 extra sharpening on generated frames closes the rest. (Measured on a mostly still scene; not yet
  checked visually in fast motion.)
- **Colour was never lost:** the renderer self-test (`--selftest`) and frame dumps show identical colours
  in Smooth. The flat look came only from the softer generated frames.
- **GPU work cut ~2.3×** by drawing at the picture's own 1920-wide size and letting the display hardware
  scale to the panel: real frames 3.6 → 1.45 ms, generated 6.5 → 2.8 ms (this helps Smooth off too).
- **Delay, real frames only, back-to-back:** Smooth off ~61–67 ms, Smooth on ~67–84 ms, so Smooth now adds
  ~0–20 ms (was ~+40). The rest can't be avoided tear-free: a real frame must wait one refresh behind its
  in-between frame. The baseline itself drifts ~45–75 ms over minutes with the PS5↔Mac timing phase.
- macOS **Reactions** (gesture effects) was enabled for the app and runs a model on every frame; it has to be
  switched off by the user in Control Center → Video Effects.

## HUD / crosshair flicker fix (2026-12-02)

The ML interpolator doesn't know the crosshair is an overlay. As the world moves behind it, the generated frame
smeared it (crosshair brightness 75–169 instead of 255), so it flickered at 60 Hz between sharp (real) and
faded (generated). **HUD protection:** pixels identical in both real frames (crosshair, minimap frame,
ammo, health) are taken from the real frames; only changing pixels use the generated picture. Self-test
(`--hudtest`: fixed crosshair over a moving striped background, real interpolator):

| | Crosshair brightness |
|---|---|
| Real frame | 255 255 255 255 |
| Generated, before | 169 75 123 113 |
| Generated, with HUD protection | **255 255 255 255** |

Background next to the crosshair stays a true in-between (91–140, between the real frames' 51 and 156), with no ghosting.

**Follow-up: slow objects looked low-fps.** The first rule ("same in both real frames") also caught
slow-moving objects. Many of their pixels barely change between two frames, so they were shown as a 50/50
blend instead of an in-between position, which looks like 30 fps. Fix: a GPU pass keeps a per-pixel **stillness
count** (unchanged real frames in a row), and HUD protection applies only after ~6 frames (~0.2 s).
Self-test over 10 frames (crosshair fixed, background moving 36 px, object moving 3 px per frame): the old rule
froze **70%** of the slow object's pixels; the stillness rule freezes **0%**. The crosshair is still held (255).
Trade-off: a HUD element that has just appeared takes ~0.2 s before it's protected.

## Sources

- AMD FSR frame generation docs: https://gpuopen.com/manuals/fsr_sdk/techniques/frame-interpolation/ ,
  https://gpuopen.com/manuals/fidelityfx_sdk/techniques/super-resolution-interpolation/ ,
  https://gpuopen.com/learn/amd_fsr_3_1_release/
- FSR 3.1 integration overview (DX12/Vulkan, depth/MV inputs):
  https://gpuopen.com/presentations/2024/FidelityFX_Super_Resolution_3-1_Release-Overview_and_Integration.pdf
- Intel XeSS-FG developer guide: https://intel.com/content/www/us/en/developer/articles/technical/xess-fg-developer-guide.html ,
  https://github.com/intel/xess , XeSS 3 coverage: https://www.pcgamer.com/hardware/graphics-cards/intel-has-released-the-sdk-for-xess-3-so-hopefully-it-wont-be-long-before-arc-gpu-owners-get-in-on-native-multi-frame-gen-action
- Apple VideoToolbox low-latency interpolation: https://developer.apple.com/documentation/videotoolbox/vtlowlatencyframeinterpolationconfiguration ,
  WWDC25 session index: https://nonstrict.eu/wwdcindex/wwdc2025/300/ (and the local SDK header
  `VTFrameProcessor_LowLatencyFrameInterpolation.h`)
- Apple MetalFX frame interpolation (needs MVs + depth): https://developer.apple.com/videos/play/wwdc2025/211 ,
  https://developer.apple.com/documentation/metalfx/mtlfxframeinterpolatordescriptor
- lsfg-vk (Linux only, needs Lossless.dll): https://github.com/LoveDoLove/lsfg-vk ,
  https://github.com/xXJSONDeruloXx/decky-lsfg-vk
