# Troubleshooting

Start here when something goes wrong. Every entry has the same five parts: **what you see → why it happens → what to do → the numbers → limits**. If an entry has no numbers, it is not in this file. A troubleshooting guide is only as good as what you can check.

> The Chinese version (`排错手册.md`) is the source. This file is a translation.

| Marker | Meaning |
|---|---|
| `[fixed]` | Upgrade to the version shown. No code change needed. |
| `[workaround]` | The framework will not change. Do this instead. |
| `[not implemented]` | No fix yet. Only the current behaviour and a temporary workaround. |

---

## Find your symptom

| What you see | Entry |
|---|---|
| Playback gets slower over time; seeking freezes | [1](#1-playback-gets-slower-over-time-seeking-freezes-workaround) |
| Every project has its own 100 MB+ `mpv-2.dll` | [2](#2-every-project-ships-its-own-mpv-dll-not-implemented) |
| Light text on dark looks washed out | [3](#3-light-text-on-dark-looks-washed-out-workaround) |
| Chinese text at 12px looks fuzzy | [4](#4-12px-chinese-text-looks-fuzzy-workaround) |
| Frames drop while a chat message streams in | [5](#5-frame-drops-while-text-streams-in-workaround) |
| Long lists stutter when scrolling | [6](#6-long-lists-stutter-when-scrolling-workaround) |
| Cannot select or copy text | [7](#7-cannot-select-or-copy-text-not-implemented) |
| Child process fails with `ERROR_ACCESS_DENIED (5)` | [8](#8-child-process-fails-with-error_access_denied-5-fixed) |
| Changing volume, tracks or extra options on the libmpv path | [9](#9-libmpv-runtime-properties-and-extra-options-fixed) |
| Clicks land on the row above or below | [10](#10-clicks-land-on-the-wrong-row-fixed) |

---

## 1. Playback gets slower over time, seeking freezes `[workaround]`

### What you see

Playback starts fine. After ten minutes it gets choppy. If you seek to a part that is not buffered, it freezes for several seconds. Local files are fine. HTTP and HLS streams have this problem from the start.

### Why it happens

`Cache` in zfly is fully optional. If you pass nothing, zfly adds no flags at all. Everything goes to libmpv's own defaults, and those are much smaller than most people think: **150 MiB** forward buffer, 50 MiB back, one second of readahead.

There is one trap. `cache-secs` defaults to `3600000`, which is one hour. It looks like there is no limit. The real limit is `demuxer-max-bytes`.

### What to do

Pass `Cache` with both values. If you set only the time, memory can grow too much on high-bitrate content. If you set only the bytes, the window is too short on low-bitrate content.

```zig
.cache = .{
    .secs = 300,     // 300-second window
    .max_mib = 256,  // but no more than 256 MiB of RAM
},
```

If you come from 0.1.x and want the old values back, use `Cache.legacy()`. It restores 15/64/32/30.

### The numbers

Measured on `mpv v0.42.0-38-gbcde6b93c` with `--no-config`. Values are from `--list-options`, not from documentation:

| Option | Default |
|---|---|
| `cache` | `auto` |
| `cache-secs` | `3600000` (one hour, so no real limit) |
| `demuxer-max-bytes` | `150 MiB` |
| `demuxer-max-back-bytes` | `50 MiB` |
| `demuxer-readahead-secs` | `1` |
| `network-timeout` | `60` |

The important line is `demuxer-max-bytes`. The time window is very large, so the 150 MiB byte limit is the limit you actually have.

### Limits

- `Cache` has no `readahead_secs` field. If you need to change readahead depth, pass mpv's `--demuxer-readahead-secs` yourself.
- More than 256 MiB usually does not help. In most cases the bottleneck is the network or the disk, not the buffer.
- This looks the same as "decoding is slow". Check `demuxer-max-bytes` first.

### Same entry: rescale quality is configurable too (new default)

It also goes in before `mpv_initialize`, through `Scale` — this one is about the resampling kernel, not buffering:

```zig
.libmpvPlayer.createOpts(..., .{
    .scale = .{ .up = "spline36", .down = "spline36", .correct_downscaling = true },
})
```

The default moved from mitchell to **spline36**: a 1080p source fitted into an 1100px-wide client area is a 1.7x downscale, and mitchell is visibly soft at that ratio — it looks like "1080p that is somehow blurry". For the 0.1.x look, pass `.up = "mitchell", .down = "mitchell", .correct_downscaling = false` explicitly.

`Scale` only changes how it looks, not CPU cost — it is all GPU work. On old iGPUs, going further up to lanczos will visibly cost frames.

---

## 2. Every project ships its own mpv dll `[not implemented]`

### What you see

Two or three projects use the zfly player. Each one has its own `mpv-2.dll` next to the binary, and each file is **117.6 MB**. When you upgrade mpv, you copy the file into every project by hand.

### Why it happens

The player has two paths: an external mpv process, or loading libmpv directly. The libmpv path needs the dll in a location it can find. zfly has no shared dependency folder yet, so each project keeps a copy.

### What to do

There is no framework feature for this today. **Shared dependency caching (download once, reuse in several projects) is a logged request, not implemented.** For now, do it at the system level: keep one dll in a fixed folder and point to it with `PATH` or your build script. Do not keep a copy in each project.

### The numbers

A current mainstream build is **123,267,584 bytes (117.6 MB)**, sha256 `0cdea144d82472c0fa7b74e6184d30cbea123d2bcad9f4f8dec9bded4fccb62a`. Two projects take 235 MB. Five projects take 588 MB.

### Limits

- Do not test compatibility by version number. Test the capability: if `mpv_render_context_create(MPV_RENDER_API_TYPE_D3D11)` succeeds, it works. Use the version number only to make error messages easier to read.
- Builds differ a lot in size (official build, shinchiro, distro packages). The numbers above apply to this one build only.

---

## 3. Light text on dark looks washed out `[workaround]`

### What you see

Light text on a dark background looks muddy. Thin strokes merge into each other. The same size and weight looks fine on a light theme.

### Why it happens

Light text on a dark background looks bolder than it is, because the antialiasing fringe looks like extra stroke. zfly thins this fringe with a gamma curve: `alpha = gamma[raw]`. The default exponent is **0.7**. Values below 1 make the fringe thinner.

The default was measured, not guessed.

### What to do

Keep 0.7. **Do not raise it.** A higher `e` makes glyphs thinner and adds fringe. On a dark theme that looks worse, not sharper.

Only change it if your font and size combination is unusual. One thing to note: **writing the theme field directly (`cfgMut().theme`) does not recompute gamma.** Only window creation and `setDark` call `applyTextGamma`. If you switch themes yourself, call it after the switch.

### The numbers

13px Microsoft YaHei UI, hinted grayscale, 20 common Chinese characters, five exponents. `T200` and `T128` count only pixels above alpha 200 and 128. `ink Σα` is the sum of alpha over the glyph box:

| e | solid % (T200) | fringe % (T200) | ink Σα | solid % (T128) | fringe % (T128) |
|---|---|---|---|---|---|
| 0.55 | 27.82 | 14.44 | 246055 | 33.89 | 8.37 |
| **0.70** | **26.04** | **16.23** | **235943** | **32.35** | **9.91** |
| 1.00 | 24.56 | 17.70 | 220904 | 30.77 | 11.49 |
| 1.50 | 23.02 | 18.39 | 204097 | 28.13 | 13.28 |
| 2.00 | 18.52 | 21.61 | 192564 | 26.04 | 14.10 |

How to read this table:

- From 0.7 to 2.0, ink drops by **18.4%**, solid coverage drops by **7.5 points**, and fringe grows by **5.4 points**. This is "thinner and less clear", measured.
- From 0.7 to 0.55, ink grows by only **4.29%**. The gain is small, and the risk of strokes merging is real.
- 0.7 is the good point on this curve.
- `e = 1.0` is not a neutral value. It has 6.8% less ink than 0.7.

### Limits

- Do not compare these numbers with full-row screenshot measurements. The method is different, so the numbers cannot be compared.
- Gamma changes how the fringe is distributed. It cannot change the glyph shape. If the font is too thin, gamma will not fix it. Use a heavier weight.

---

## 4. 12px Chinese text looks fuzzy `[workaround]`

### What you see

Chinese text at 11–13px looks blurry and is hard to read at 100% scaling. At 16px and above it looks fine.

### Why it happens

At small sizes a Chinese character is only about a dozen pixels tall. The space between strokes is less than one pixel. At this size, layout metrics and drawing metrics must match exactly. A quarter-pixel difference makes the letter spacing drift and the strokes land in the wrong place.

zfly handles this with a hinted raster path: a 1× font and `GGO_GRAY8_BITMAP` grayscale, so measuring and drawing use the same metrics. This path is on by default.

### What to do

The default path is the right one. There is nothing to configure. The only things left are **font choice and weight**: a heavier or more open font reads better at small sizes, but the layout gets tighter.

### The numbers

- Hinted path: `alpha = gamma[raw * 255 / 64]` (GGO_GRAY8 has 64 levels)
- Changing weight from 400 to 600 at small sizes makes text clearly easier to read, with visibly tighter spacing

### Limits

- The **DirectWrite 8-bit grayscale path is not connected.** It is the theoretical best case, with four times the gray levels of GDI's 64. But it has never been measured in this framework, so there is no promise about how much it would help.
- 12px is already at the limit of readability. Do not use 10–11px for body text.

---

## 5. Frame drops while text streams in `[workaround]`

### What you see

Chat panels, log windows, and any UI where text appears one character at a time. Every append causes a small freeze, and it gets worse as the text gets longer.

### Why it happens

`measureText` has a cache, but the **cache key includes the text content**, hashed together with size, weight and available width. When the content changes every frame, every lookup misses, and the whole string is measured again from the start.

A cache hit is not free either. The content hash must run over the whole string before the hit can be confirmed.

### What to do

**Split the text into several nodes on the application side.** Do not put a whole conversation into one text node. Give each finished paragraph its own node. Its content no longer changes, so it stays a cache hit. Only the last paragraph, the one still streaming, is measured again each frame. The cost then depends on the last paragraph, not on the whole transcript.

### The numbers

13px, weight 400, width 520, hinted grayscale, looping Chinese text, 120 samples per point, p50:

| Characters | Append (cache miss) | Cache hit |
|---|---|---|
| 0 | 64–68 µs | 0.6 µs |
| 500 | 588–606 µs | 11.1 µs |
| 1000 | 1084–1126 µs | 21.0 µs |
| 2000 | 2185–2214 µs | 41.6 µs |

What this means in practice:

- 2000 characters costs **2.2 ms** per miss. The cost grows in a straight line: about **530 µs per 500 characters**.
- A chat UI that appends 20 times per second uses 44 ms per second. That is about **4.4% of one core**, so it is not a bottleneck.
- Two cases do hurt: several nodes appending in the same frame (K × 2.2 ms), or one message longer than 4000 characters (about 4.4 ms, which is 27% of a 16.6 ms frame).
- Even with no appends, each text node pays 42 µs per frame for the hash.

p90 is close to p50, so this cost is steady. It does not spike at random. If you see lag that happens all the time, this is the likely cause.

### Limits

- Incremental measurement (re-measuring only the changed lines) is **not planned**. It would need line-break rules, word backtracking and cross-style wrapping all handled together, and the gain would be small.
- Rich text is more expensive. It calls measure **once per character**. The exact ratio has not been measured, so there is no number here.
- These numbers cover **measurement only**. They do not include tree building or drawing.

---

## 6. Long lists stutter when scrolling `[workaround]`

### What you see

A list with hundreds or thousands of rows drops frames while scrolling. It gets worse the further you scroll.

### Why it happens

Two costs add up.

**Layout**: if every row takes part in layout, every frame measures the text of every row.
**Drawing**: glyphs are rasterized the first time they are used. If one frame needs many new glyphs, all of that work happens in that frame. A few hundred milliseconds is possible.

### What to do

**For layout**: give the list a fixed `row_h`. Do not let rows measure themselves. For rows with different heights, keep an array of cumulative heights on the application side and use binary search to find the visible range. The framework supports rows of equal height only.

**For drawing**: the rasterization budget is already built in. When a frame goes over its budget, zfly stops and continues in the next frame. It is on by default and needs no configuration.

### The numbers

- Rasterizing one glyph: **0.46–1.1 ms**. A few hundred new glyphs in one frame can reach **0.6 s**. That is the "scroll and freeze for half a second" case.
- Creating a texture: **7–13 ms** each.
- The texture pool has **64 slots** by default. A wall of 42–48 images nearly fills it.

### Limits

- The budget means "draw fewer glyphs in this frame". When you scroll fast, some glyphs will be **missing for a moment** and appear when you stop. This is by design, not a bug.
- The binary search for variable rows is entirely on your side. The framework does not handle scroll anchoring (keeping the position when content above changes) either. Track the anchor row and offset yourself.

---

## 7. Cannot select or copy text `[not implemented]`

### What you see

Dragging over text in the UI does not highlight anything. `Ctrl+C` does nothing.

### Why it happens

The framework has no text selection. This is not a missing shortcut. The whole model is missing: mapping between character offsets and pixel rectangles (in both directions), anchors that cross node boundaries, the same line layout after wrapping, correct highlight rectangles under scaling, and getting the original text back from a selection.

**Selection per widget is rejected by design.** The real need is selection across messages and paragraphs: drag from one chat message into the previous one. A widget-level implementation cannot do that.

### What to do

There is one temporary workaround: **copy the whole message**. Keep the message text and write it to the clipboard when the user clicks. This covers most real use and needs no framework change.

### The numbers

None. This is "not built", not "slow".

### Limits

- A global selection model is **logged but has no schedule**. Do not plan on it arriving next release.
- The workaround cannot copy part of a message. Do not build "quote a fragment" features on it.

---

## 8. Child process fails with ERROR_ACCESS_DENIED (5) `[fixed]`

### What you see

`proc.spawn` fails to start an external program (a player, a helper tool) with `ERROR_ACCESS_DENIED (5)`.

### Why it happens

If the host process runs inside a Job Object (taskbar pinning, some launchers, many sandboxes do this), creating a child process can be refused. The old code retried only one refusal code, 1223 (user cancelled), and stopped at once on code 5. It also **dropped the error code**, so all you got was "create failed".

### What to do

Upgrade. The current code retries any failed creation once, without the breakaway flag. If that also fails, it returns the original error code with the error.

### The numbers

None.

### Limits

- `breakaway` still defaults to `true`. Each host inside a Job Object will **fail once, then use the retry**. One failure in the log is expected and is not a new bug.
- The retry happens once. It does not loop.

---

## 9. libmpv runtime properties and extra options `[fixed]`

### What you see

Calls that work with the external mpv process do not work on the libmpv path: setting volume, switching audio tracks, reading `track-list`, passing extra options at create time.

### Why it happens

`Player` used to expose 11 methods. Property observation was connected only for `time-pos`, `duration` and `pause`, and the option table at create time was a fixed list of 10 items — no general property access and no equivalent of the external path's `extra_args`.

### What to do

Upgrade. Both doors are open now:

```zig
// runtime read/write: covers volume / mute / speed / aid / vid / sid / alang / slang
_ = p.setProperty("volume", "60");
_ = p.setProperty("aid", "2");
var buf: [512]u8 = undefined;
if (p.getProperty("track-list", &buf)) |json| { /* parsing is yours */ }
if (p.getPropertyF64("volume")) |v| { /* numeric properties skip the string */ }

// options that only work before mpv_initialize go through the create call
.libmpvPlayer.createOpts(lib, back, alloc, hwnd, .{
    .extra_opts = &.{ .{ "ao", "wasapi" }, .{ "alang", "jpn,eng" } },
});
```

`extra_opts` is applied after the framework defaults and after `cache` / `scale`, so a repeated key **overrides** the framework default.

### The numbers

None. This is an interface-level change; no real playback was run to read `volume` / `track-list` back. Use a consumer product for that measurement.

### Limits

- The framework still does **not** add one method per property (`setVolume`, `setMute`, …). `setProperty` already covers them; adding more only widens the maintenance surface.
- `track-list` is handed over as a string; parsing belongs to the caller. The framework does not bind mpv's JSON shape into the interface.
- **The framework does not own the audio output** (it never sets `ao`). Mutual exclusion between two players in one process (music ↔ MV) is the product's job — e.g. stop the song before entering MV. To pick a device, pass `ao` via `extra_opts`.
- The only numeric getter is double; read `flag` / `int64` through `getProperty` and convert yourself.
- Screenshots are still not implemented, but you can send `screenshot-to-file` yourself (the `command_string` path is open).

---
## 10. Clicks land on the wrong row `[fixed]`

### What you see

You click one row and get the row above or below it. Sometimes a click on empty space triggers a control.

### Why it happens

If the hit table and the drawing come from different data, "what you see" and "what you can click" do not match. Controls near the start of a row get a wrong x value, and y may still hold layout values from the previous frame. The worst case is not a missed click. It is a click that lands on the neighbouring row and changes real data.

### What to do

Upgrade. Hit testing now uses the same data as drawing.

### The numbers

None.

### Limits

- If clicks still land in the wrong place after upgrading, check whether you write node positions directly (for example, changing `box`) without letting the node lay out again.

---

## Other known limits

| Limit | Status |
|---|---|
| Image walls do not fit | Texture pool size is configurable (64 slots by default in 0.1.x; a 42–48 image wall comes close to the limit) |
| Window takes focus on open | Now optional: a `focus` field, no flag passed by default |
| The 5th input field stops working | Fixed: external input slots went from 4 to 16, and a full table now writes one log line instead of failing without a message |
| Binary size | `ReleaseSmall` build: 997 KB |
| Cannot copy text across windows | See entry 7 |

---

## Reporting a problem

If this guide does not cover your case, or a number here does not match your machine, please include:

1. The zfly version (`version` in `build.zig.zon`)
2. Windows version and display scaling (100%, 125% and 150% behave differently)
3. Steps to reproduce, and a minimal example if you have one
4. **Your measurements.** For performance problems, this matters most.

The most useful issue reads: "I expected A, I measured B, here are the steps." An issue that only says "it is slow" is hard to act on.
