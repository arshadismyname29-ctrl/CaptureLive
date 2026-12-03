# Card-60 mode: latency and frame-pacing research (2026-12-03)

**Goal:** Smooth 60 with the capture card at 60 fps should have less delay and no hitches. Today it runs at about
66–88 ms card→screen, with a visible hitch roughly every 2 s. Card 30 is perfectly even, but at 91–139 ms.

## 1. What the logs from earlier sessions show

Smooth 60 sessions logged every 2 s (`--stats`), analysed from this project's history:

| | Card 60 (Smooth 60) | Card 30 (Smooth 60) |
|---|---|---|
| Frames in | **59.3–59.6 fps** (should be 60) | 30.0 fps |
| Unique gaps (refreshes) | `1:1 2:59` in most windows: one odd short gap every ~2 s | `2:61` always, perfect |
| Screen gaps >25 ms (a visible repeat) | **1–2 every 2 s** | 0 |
| Delay | 66–69 ms in steady runs | 91, 104, 133 or 139 ms, depending on the run, creeping +0.35 ms every 2 s |

Readings:
- **The ~2 s hitch in card-60 mode is real.** It matches the "60 fps line not straight" complaint. It lines up
  with the card delivering ~59.6 instead of 60 frames a second, so the card (or macOS) probably loses about one
  frame every 2–3 s. Early runs in the `420v` format read exactly 60.0 fps in; later `yuvs` runs read 59.3–59.6.
  The cheap MS2130-type cards are known to drop frames with uncompressed 1080p60 YUY2 over USB (forum reports
  below). **Not yet proven:** the stats can't show which frame went missing. The first test below (per-frame
  trace) settles it.
- **Card 30's delay depends on which queue level the run settles at** (91 / 104 / 133–139 ms, about one
  refresh per level). It also creeps 0.35 ms every 2 s, because the card's clock runs ~175 ppm off the Mac's
  screen clock. The PS5 itself sends 59.94 Hz, but the card evidently runs its own ~60 Hz clock. A run that
  settles one or two levels deep wastes 17–33 ms all the time.
- **The MacBook screen is exactly 60.000 Hz** (measured 1199 refreshes in 19.98 s). 60 Hz is its only rate, so
  matching the PS5's 59.94 isn't possible on this screen.

## 2. Measured today on this M2: the interpolator is slow because the Mac idles between frames

Apple's interpolator at 1280×720, phase 0.5, called once every 33 ms (what the app does), vs back-to-back:

| Condition | avg | p95 | max |
|---|---|---|---|
| Back-to-back (how it was first benchmarked) | 3.9 ms | 4.0 | 4.4 |
| **Every 33 ms, like the app (today)** | **10.4–11.0 ms** | 11.5 | 12–20 |
| + GPU kept busy (spinning compute job) | 8.3–10.9 | 9–11.5 | 15 |
| + throwaway request 5 ms before | 7.4 | 8.0 | 13 |
| CPU busy only in the last 3 ms | 10.0 | 11.3 | 14 |
| **+ one CPU thread kept busy all the time** | **4.3–4.4** | **4.6** | **4.8** |
| same, thread at *background* priority (efficiency core) | 4.4–4.7 | 4.6–5.4 | 6.9 |
| spinner that sleeps half the time (1 ms on / 1 ms off) | 10.9 | 11.5 | 35 |

`numberOfInterpolatedFrames` 1 vs 2 made no difference (3.9 vs 3.9 ms back-to-back).

**Conclusion:** the Mac drops into a deep idle state in the 33 ms gaps, and waking up costs ~6 ms per generated
frame plus jitter. Any sleep, even 1 ms, lets it idle. One busy-looping thread at *background* priority (on an
efficiency core, cheap on power) keeps it awake. The interpolator then takes **~4.4 ms instead of ~10.8 ms, and
very steadily**. That's ~6 ms less delay on every real frame, and far fewer frames that miss the screen's
cut-off (the main cause of uneven pacing). Run it only while Smooth is on and the app is in front.

## 3. What meyra (github.com/k33bs/meyra) does

meyra is an open-source Mac app with the same idea (capture card → Mac, Apple's interpolator, 30→60). It's
GPL-3.0, so **no code from it can go into CaptureLive (MIT)**. Its documented methods and measurements are useful
for ideas only:

- They hit the same idle problem: "keep the gpu awake" (6.6 → 4.1 ms for their GPU generator). Their docs say
  Apple's interpolator runs on the Neural Engine, where a GPU job didn't help it (consistent with our test). Their
  frame generation "keeps one cpu core busy", which matches our CPU finding above.
- **"Capture clock":** present timing is planned from the card's own timestamps, plus a tracked offset, instead
  of from when the callback happens to run. One late callback is ignored; two in a row on the same side are
  followed.
- **"On the tick" vs "early" schedules:** on the tick is steadier and early is about 3 ms sooner. They report
  ~23 ms from arrival to hand-over with frame generation at 720p (M4 Max). That's in line with ours; the card
  and screen add the rest.
- **Generated-frame deadline "by the usual":** p95 of recent generation times + 2 ms, instead of a fixed budget.
- **Repeat detection** checks two things: samples within ±3 levels, and that hardly any of ~510 blocks shifted
  their average brightness. The second check stops slow pans and fades being taken for repeats.
- **Tried and dropped:** guessing the *next* frame (extrapolation, which would remove the interpolation delay)
  looked "jittery, fuzzy". So that route is out.
- Variable refresh screens cut their delay a lot (85 → 36 ms with frame generation), but the MacBook Air has no
  variable refresh.
- Cheap USB cards often can't deliver uncompressed 1080p60 reliably. They log the card's real rate every second
  and suggest MJPEG or a lower format.

## 4. The screen side: possibly one refresh (16.7 ms) to win

- present→screen measures **25–33 ms**. If the picture went straight to the display ("direct to display"), it
  should be ~1 refresh. Apple's rules for that: full screen, an opaque Metal layer, RGB pixels, Apple silicon,
  "in most situations". Our layer is opaque and BGRA in native full screen, so something may still force macOS
  to composite. Suspects: the camera notch (our full-screen window is 1470×923 of 956), the colour-space tag
  (the Natural look tags sRGB on a P3 screen), the toast window, or the cursor (one developer fixed "display
  rejected" by hiding the cursor).
- **Check, don't guess:** run with the Metal HUD (`MTL_HUD_ENABLED=1`), which says whether presentation is
  direct or composited. If it's composited, try each suspect in turn.
- `CAMetalDisplayLink` (macOS 14+) is Apple's recommended way to pace Metal frames, with `preferredFrameLatency`
  1. It's worth a measured try, but our earlier tests of timed presenting (`present(atTime:)`) cost +1 refresh,
  so it has to beat immediate hand-over on numbers before it stays.

## 5. Test plan when the capture card is connected (in this order)

Each step is measured with `--stats` against the current build (A/B), on the MacBook screen, card 60 + Smooth 60.

1. **Per-frame trace (`--trace`)**, ~30 s of gameplay. For each card frame, log: card timestamp, arrival, change
   score, repeat decision, generation start and end, hand-over, and time on screen. This proves where the ~2 s
   hitch comes from (lost card frames vs a repeat-detection mistake vs a missed screen cut-off) and whether
   `420v` really delivers 60.0 where `yuvs` delivers 59.6.
2. **CPU keep-awake** (background-priority spinner while Smooth is on). Expected: generation ~4.4 ms steady,
   ~6 ms less delay, fewer "late" skips.
3. **Fix the ~2 s hitch** using what the trace shows. If the card drops frames in `yuvs`, compare `420v`
   (60.0 fps in earlier runs, +5 ms card→app) and MJPEG if the card offers it. If it's repeat detection, add the
   block-brightness check.
4. **Capture-clock timing:** smooth out callback wobble by planning from card timestamps.
5. **Steady hand-over phase with hysteresis:** learn where the compositor's cut-off is from the presented times,
   and keep hand-overs a small margin before it, so jitter can't flip frames between refreshes. That costs ~0–3 ms.
6. **Deadline by p95 + 2 ms** instead of a fixed 16 ms.
7. **Direct-to-display check** with the Metal HUD, then fix whatever blocks it (up to −16 ms).
8. **Card-30 bonus:** stop it settling one or two queue levels deep (91 vs 139 ms seen), e.g. drop one queued
   frame when the delay stays a refresh above its best for a few seconds.

Realistic target for card 60 + Smooth 60 on the MacBook: **~55–65 ms with no regular hitches**. It could be
**~45 ms** if direct-to-display works. The unavoidable part is that a real frame has to wait one refresh behind
its in-between frame, plus whatever delay the card and macOS add.

## Sources

- meyra README and MANUAL (methods and measurements only; GPL-3.0): https://github.com/k33bs/meyra
- Apple, *Managing your game window for Metal in macOS* (direct-to-display requirements):
  https://developer.apple.com/documentation/metal/managing-your-game-window-for-metal-in-macos
- Apple, `CAMetalDisplayLink`: https://developer.apple.com/documentation/quartzcore/cametaldisplaylink
- Apple forums on CAMetalLayer latency and direct-to-display: https://developer.apple.com/forums/thread/711033 ,
  https://developer.apple.com/forums/thread/763426
- MS2130 1080p60 YUY2 frame drops: https://obsproject.com/forum/threads/frame-rate-drop-in-the-preview-window.175312/ ,
  https://github.com/awawa-dev/HyperHDR/discussions/499
- Local SDK header `VTFrameProcessor_LowLatencyFrameInterpolation.h` (phases: 2^N − 1 fixed points)
- Benchmarks: scratchpad `bench*.swift` (Apple interpolator 1280×720, M2, macOS 27.2)

## 6. Live results (2026-12-03, PS5 + GTA 6, MacBook screen, card 60 + Smooth 60, per-frame trace)

Note first: the card had come up at **USB 2 (480 Mb/s)**, which only allows 640×480 or 1080p at 10 fps. A firm replug
gave 5 Gb/s. If the picture ever looks soft, check *System Information → USB → Link Speed*.

| 25–40 s of gameplay | yuvs | 420v |
|---|---|---|
| Card frames (card timestamps) | **58.5–59.3 fps** (17.1 ms apart), none lost | **60.01 fps** |
| Frame generation | **5.1 ms** | 11.3 ms (only live; offline both are 4.3 ms) |
| Delay card→screen | **70.5 ms** | 91.8 ms |
| Visible hitches | ~0.9–1.6 /s (screen repeats a frame because the card is slow) | about as many (generator too slow, skips) |

- **The cause of the hitch in card-60 mode:** in yuvs the card can't reach a true 60 fps over USB, and 59 frames
  can't fill 60 refreshes. It's a hardware limit. Card 30 mode avoids it, which is why it was always perfectly even.
- **Standing queue confirmed and fixed:** frames waited 30 ms longer than needed inside the app until something
  drained the queue. A guard now drops one in-between frame when the best wait of the last 1.5 s is a whole refresh
  worse than usual (at most once per 5 s). First version: the hand-over→draw wait went from 30.6 to 4.3 ms. Its first
  version took a display buffer before dropping a frame, which froze the screen; it was fixed by deciding first.
- **Keep-awake thread:** no effect live (11.1 vs 11.3 ms); now off by default (`--keepawake` to test).
- **60 fps content in Smooth** (menus): it now uses the normal 2-frame limit (it had piled up to 104–126 ms).
- 420v remains available (`--format 420v`), with detail restore and HUD protection working (self-test passes).
- Card 30 + Smooth 60 after the fixes: 60.0 shown, perfectly even, ~98–100 ms (it drifts slowly with the card clock).
