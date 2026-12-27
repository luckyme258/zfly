# zfly

**English** | [中文](README.zh-CN.md)

[![CI](https://github.com/luckyme258/zfly/actions/workflows/ci.yml/badge.svg)](https://github.com/luckyme258/zfly/actions/workflows/ci.yml)

**Native Windows UI in Zig.** One 1.09 MiB exe, no runtime, no WebView, no DLLs to
ship — zfly calls `user32` / `d3d11` / `dxgi` / `dwrite` / `d3dcompiler_47`
directly and draws every pixel itself.

- **1.10 MiB** (1,152,000 B) ReleaseSmall exe, statically linked, nothing to install beside it
- **275 headless tests**, green on every push
- dirty-rect repaint, SDF rounded corners, CJK text, IME, tray icon, taskbar progress
- Windows-only by design, MPL-2.0, Zig 0.17.1

**Who it is for:** Windows-only tools, launchers and desktop clients that must ship
as one small file, run on old hardware, and draw every pixel themselves.

**Who it is not for:** products that also need macOS or Linux, screens that are HTML
and change every week, or teams who would rather let the OS draw the controls.

Do not want to install Zig first? The same exe is attached to the
[latest release](https://github.com/luckyme258/zfly/releases/latest) — run it, the
demo is what you get. It follows the system UI language; `ZFLY_DEMO_LANG=en|zh`
overrides the copy.

> **New here?** [`QUICKSTART.md`](QUICKSTART.md) takes you from nothing to a window
> you have changed yourself in five minutes. Writing code with an AI agent?
> Point it at [`AGENTS.md`](AGENTS.md) first — it lists the invariants, the exact
> commands and the traps.

```zig
const app = try zfly.App.create(std.heap.page_allocator, init.io);
defer app.destroy(std.heap.page_allocator);
try app.run();
```

A window, an event loop, a swap chain, a text pipeline and a dirty-rect renderer
come up with those three lines. Nothing else is registered, initialised or
configured.

> **Status: 0.x, pre-1.0.** The API still changes between releases, sometimes
> without deprecation. Pin a commit if you need stability. Windows only.

![The bundled demo: component list on the left, content card on the right, live frame stats at the bottom](docs/images/demo_en.png)

That is exactly what `zig build run` gives you — no effects pass, no textures:
rounded corners, shadows, text and scrollbars are all drawn by the framework.

The screenshot above is the same demo with `ZFLY_DEMO_LANG=en`, i.e. the bundled
example drawing English copy. **The framework itself is not locale-aware** — every
label is just a string you pass in; the demo keeps a two-column table (zh/en) to
show that switching language is a data change, not an engine change. The demo's
other acceptance pages are Chinese-only for now.

## Requirements

| | |
| --- | --- |
| OS | Windows 10 / 11, x86_64. Build **17763** (1809) or newer for a dark title bar; build **22621** (Win11 22H2) for a custom caption colour. Older builds still run — the caption just stays light. |
| Zig | **0.17.1** (no other version is tested) |
| GPU | D3D11 at feature level **10_0 or 11_0**; integrated UMA is fine. If hardware device creation fails it retries on WARP, the software rasterizer. That fallback is implemented but **not verified on a GPU-less machine** yet; even when it works, don't expect smooth scrolling. |
| libmpv | Optional. Only the video extension needs it, and you supply `libmpv-2.dll` yourself. |

## Quick start

```sh
git clone https://github.com/luckyme258/zfly.git
cd zfly
zig build run        # builds and opens the demo panel
```

Other steps:

| Command | What it does |
| --- | --- |
| `zig build` | debug build → `zig-out/bin/zfly.exe` |
| `zig build -Drelease=true` | ReleaseSmall build |
| `zig build test` | headless render tests (no window) |
| `zig build check` | tests + link self-check + release build + size report |

The demo panel you get from `zig build run` is a component gallery: scroll list
on the left, a card with an input field on the right, live frame statistics at
the bottom. It is written against the public API only — read `src/app.zig` if you
want to see how a real view is put together.

## Using zfly in your project

### Adding the dependency

Side by side on disk, use a path:

```zig
.dependencies = .{
    .zfly = .{ .path = "../zfly" },
},
```

To pin a version, point at the tag tarball (`zig fetch` fills in the `.hash` for you):

```powershell
cd your-project
zig fetch --save https://github.com/luckyme258/zfly/archive/refs/tags/v0.1.3.tar.gz
```

That is what lands in your zon. The hash is the real one for v0.1.3; a different tag gives a different hash:

```zig
.dependencies = .{
    .zfly = .{
        .url = "https://github.com/luckyme258/zfly/archive/refs/tags/v0.1.3.tar.gz",
        .hash = "zfly-0.1.3-TeP9BgNOKwDhZ0qgqm2SVveWfeV_omcOMH98dpztaf6p",
    },
},
```

### Wiring build.zig

`build.zig`:

```zig
const zfly = b.dependency("zfly", .{});
const exe = b.addExecutable(.{ .name = "hello", .root_module = b.createModule(.{
    .root_source_file = b.path("src/main.zig"),
    .target = target,
    .optimize = optimize,
}) });
exe.root_module.addImport("zfly", zfly.module("zfly-ui"));
b.installArtifact(exe);
```

`zfly-ui` is the facade module (`src/zfly.zig`, re-exports only). System libraries
(`user32`, `gdi32`, `d3d11`, `dxgi`, `dwmapi`, `d3dcompiler_47`, `imm32`, `winhttp`,
…) and C sources (stb image, qrcodegen) are already attached to it — you do not
repeat any of that.

A complete 8-line example lives in [`examples/hello`](examples/hello).

### Product defaults vs user config

`App.create` starts from the built-in `theme.Config` defaults. If your product has
its own window size, minimum size or palette, pass them as a **base** instead of
shipping a `zfly.ini` next to the exe:

```zig
const app = try zfly.App.createWith(alloc, init.io, .{
    .metrics = .{ .win_w = 1184, .win_h = 661, .min_w = 900, .min_h = 520 },
});
```

Precedence, lowest to highest: `base` (your source constant) → `zfly.ini` (what
the user changed) → `[Window]` (the size/position the window last had). A key that
does not appear in `zfly.ini` keeps your base value; `theme.loadInto` does that
per key, it is not an all-or-nothing file override.

`win_w` / `win_h` / `min_w` / `min_h` are **logical client-area pixels**: they are
multiplied by the DPI scale, and after the window exists zfly measures the real
client area and grows the frame to match, so a window asking for `1184×661` really
lays out at `1184×661` even with a native title bar. `create(alloc, io)` is just
`createWith(alloc, io, .{})` — nothing changes for existing callers.


## What is in the box

| Area | What you get |
| --- | --- |
| Window | D3D11 swap chain, self-drawn title bar, multi-window over one message pump, DPI aware |
| Rendering | one vertex pool, SDF rounded rects, vertex-level clipping (`discard`), dirty-rect partial redraw with a triple-buffered ledger, sRGB target |
| Text | GDI grayscale glyphs, 1× grid-fitted (`GGO_GRAY8`, stems snap to whole pixels), one atlas for CJK + Latin, coverage gamma, optional 4× outline mode when you need sub-pixel phases; **measuring never bakes**, painting bakes under a per-frame budget (cold text no longer costs a dropped frame) |
| Layout | flex (row/column/gap/pad/grow/align) + grid (tracks, span, auto-flow) + flow-absolute inset + auto margins |
| Interaction | focus chain, Tab / arrows / Home / End / PageUp / PageDown, wheel, drag, hit table (O(1) lookup), IME composition, edit cursor blink |
| Widgets | button, segmented, checkbox, radio, switch, slider, progress, tabs, list-nav, menu, popover, modal, select, text field, text area, tooltip, scrollbar, virtual list (fixed height or your own offsets) |
| Images | PNG/JPEG decode (stb), async decode on worker threads, decode-at-display-size (scale before upload), 128-slot adjustable texture pool with visible state, cover/contain fit |
| Net & media | WinHTTP client, JSON path helper, external mpv hosting with a Job object (no orphans); **libmpv extension**: video rendered into a D3D11 texture, so it rounds, layers and pauses like any other image |
| Diagnostics | per-frame timing hooks (`ZFLY_BENCH`), hit-table dump (`ZFLY_HITDUMP`), flight recorder + offline replay (`ZFLY_RECORD`) |
| Theme | full palette + metrics, hot-reloaded from `zfly.ini`, runtime swap through `ViewApi.cfgMut()` |
| System integration | native file dialog (modern `IFileDialog`: open/save/pick-folder, can follow dark), clipboard text, file drop, `ShellExecute` for links / files / reveal-in-Explorer, window icon (`.ico` or system default), single instance (named mutex + raise the existing window) |

## How zfly compares

Zig has three other UI options worth looking at before choosing. All three are
older and larger than zfly, and for most projects they are the safer choice.

| | zfly | [dvui](https://github.com/david-vanderson/dvui) | [capy](https://github.com/capy-ui/capy) | [mach](https://github.com/hexops/mach) |
|---|---|---|---|---|
| Model | retained widgets over an immediate-mode scene | immediate mode | wrappers around OS-native controls | game engine and graphics toolkit |
| Who draws | zfly itself, into a D3D11 target | the backend | the OS | the engine, several GPU backends |
| Platforms | Windows 10/11 x64 | Windows, macOS, Linux, web | Windows, Linux, web | Windows, macOS, Linux, web |
| Footprint | one statically linked exe, no runtime | Zig plus a windowing backend | Zig plus the OS toolkits | a full engine |
| Maturity | 0.1.0, 2026, one maintainer | about 1.8k stars, since 2022 | about 2.7k stars, since 2021 | about 4.9k stars, since 2021 |

Choose by what you cannot compromise on:

- **Linux, macOS or the web.** zfly does not run there. Use dvui or capy.
- **Controls that the OS draws**, so the app matches the system look with little
  work. That is capy; zfly implements every widget itself.
- **A game, or a 3D scene.** That is mach; zfly has no 3D path.
- **Windows only, one small exe, and CJK text you tune pixel by pixel.** That is
  the case zfly was built for: no runtime, no DLLs, 1.09 MiB, DirectWrite shaping
  and IME composition in-tree.

If star count, a second maintainer or a longer track record matters, the other
three are the safer bet. zfly's bet is narrow on purpose: one platform, one GPU
API, no dependencies.

## System integration: what you hand to the OS

The UI is self-drawn, but file dialogs, the clipboard, drops and "open with the
default program" have to be done by the system. They are all on the facade, so
`@import("zfly")` reaches them:

```zig
const zfly = @import("zfly");

// Native open/save dialog: the path lands in your buffer, cancel returns null
var buf: [512]u8 = undefined;
const got = a.askFile(&buf, .open, "Pick a file", &.{.{ .name = "Text", .pattern = "*.txt" }},
    "", "txt", .{});
if (got) |path| {
    // `path` is UTF-8 and points into `buf`
}

// The last argument is the switch set: pick a folder, follow dark, force legacy comdlg32
var dir_buf: [512]u8 = undefined;
_ = a.askFile(&dir_buf, .open, "Pick a folder", &.{}, "", "", .{ .folder = true, .dark = true });

_ = zfly.shell.openUrl("https://example.com");   // default browser
_ = zfly.shell.revealInExplorer(path);           // select it in Explorer

// Single instance: false means another one is already running
if (!a.claimSingleInstance("myapp")) return;
a.setWindowIconPath("E:\\app\\app.ico");        // omit for the system default icon
```

The dialog is **synchronous-modal but frames keep coming**: the call still blocks
until the user picks something (or cancels), but the dialog runs its own modal
message loop and the framework rides its `WM_TIMER` to keep drawing — video,
tweens and async callbacks keep moving while the dialog sits on top. Still call it
once from a click handler, never from a per-frame path.

It costs nothing when idle: the 16 ms ticker exists only while a dialog is
actually open, and is killed the moment it closes.

The facade also carries a few small Win32 pieces so a product does not rewrite
them: `fs` (read/write a whole file, existence), `proc` (spawn under a Job so the
child dies with the parent), `uia` (MSAA accessibility bridge), `ime` (IME
context), `window` (DPI, primary work area, UTF-8↔UTF-16, `nowNs`).

### Following the system theme

Two preset palettes ship with the framework and can be swapped at runtime —
body, cards and the title bar change together:

```zig
a.setDarkMode(true);      // switch to the dark palette now
a.followSystemTheme();    // read the registry once, then keep up with the OS
```

When the OS changes its light/dark mode, its fonts or its non-client metrics, the
window receives `WM_SETTINGCHANGE`, `WM_THEMECHANGED`, `WM_SYSCOLORCHANGE` and
`WM_FONTCHANGE`. The framework handles all of them: swapping the palette,
re-folding text coverage for the new polarity, and invalidating the whole glyph
cache to re-bake. To react yourself, install `ViewHook.on_system`:

```zig
pub const SystemEvent = union(enum) { theme_dark: bool, font_changed: void, colors_changed: void };
```

Two traps: `WM_SETTINGCHANGE` is sync-only (`ERROR_MESSAGE_SYNC_ONLY`), so a test
script cannot `PostMessage` it — use `SendMessage` or
`SendMessageTimeout(HWND_BROADCAST, ...)`. And a font change means row heights
change: the framework drops its own metric caches, but **your** layout caches
(measured table row heights, for instance) must be cleared in `on_system`.

### Drawing your own title bar under `takeover`

Install `ViewHook.takeover` and you build the whole view tree yourself. What the
framework stops doing is one thing only: **it no longer draws the title bar** -
`buildView` returns right after your callback. Everything else still runs: hit
testing (`HTCAPTION` for the top `titlebar_h` band, `HTCLIENT` for the three
buttons), `windowCmd`, IME, the dirty-rect ledger, timers.

So leaving the title bar undrawn leaves a dead strip: the top band looks like your
content but clicks there start a window drag. Two valid choices - draw it yourself
(fill from `y = 0`, place the buttons, call `windowCmd`), or set
`win.self_draw = false` and use the system caption. Pick neither and the framework
prints one `[takeover]` warning on the first frame.

### Notification-area icon

```zig
const items = [_]zfly.tray.Item{
    .{ .label = "Show window", .cmd = 1 },
    .{ .label = "Quit", .cmd = 9 },
};
_ = a.addTray(.{ .tip = "myapp", .items = &items });
a.trayBalloon("myapp", "Still running in the tray", zfly.tray.NIIF_INFO);
```

A left click brings the window back to the foreground by default (claim
`.tray.click` in `on_event` to skip that); the right-click menu is popped by the
framework through the system `TrackPopupMenu`, and the picked item arrives as
`Event.tray.command` — products never see an `HMENU`. `destroy` removes the icon;
on Explorer restart the framework re-adds it after `TaskbarCreated`.

The icon belongs to Explorer, not to your window, so the framework covers the two
usual leaks: **removal before exit** (no zombie icon) and **re-adding after an
Explorer restart**. Measured: the notification-area button count goes 0 → 1 → 0
— added, present, gone.

### Taskbar progress and global hotkeys

```zig
a.setTaskbarProgress(64, 100);                       // 64% on the taskbar button
a.setTaskbarProgressState(zfly.taskbar.ProgressState.error_red);   // red / paused / indeterminate
a.clearTaskbarProgress();

_ = a.registerHotkey(77, zfly.hotkey.MOD_CONTROL | zfly.hotkey.MOD_ALT, 0x78); // Ctrl+Alt+F9
```

The taskbar side is COM's `ITaskbarList3` (`setTaskbarOverlay` adds a badge icon);
the interface is created on first use and silently skipped where unavailable. A
hotkey arrives as `Event.hotkey` with its id; the framework always adds
`MOD_NOREPEAT` and unregisters everything on exit. A `false` from `registerHotkey`
usually means another program already owns that combination.

### Taskbar thumbnail buttons

The flyout you get by hovering the taskbar button can carry a row of buttons
(Win7+, seven at most) — previous/next track for a player, pause for a downloader:

```zig
const ico = zfly.icon.systemDefault();          // or icon.fromIcoFile("play.ico")
var btns = [_]zfly.taskbar.ThumbButton{ .{}, .{} };
btns[0].i_id = 1;                                // id reported on click
btns[0].h_icon = if (ico) |s| (s.small orelse s.big) else null;
btns[0].dw_mask = zfly.taskbar.THB_ICON;
zfly.taskbar.setTip(&btns[0], "Previous");        // also sets THB_TOOLTIP
btns[1] = btns[0];
btns[1].i_id = 2;
zfly.taskbar.setTip(&btns[1], "Next");

a.setThumbButtons(&btns);                        // install the row (also to swap icons/tips)
a.updateThumbButtons(&btns);                     // change state/icon only, no rebuild
```

**When to call it**: after the window is already shown (`win.show()` / after the
first frame). While the window is still hidden, `ThumbBarAddButtons` still returns
`S_OK` but the buttons never appear — hit on real hardware, so do not move the
"show at frame 1" ordering earlier.

A click does **not** arrive as `Event.click`: the system sends `WM_COMMAND`
(`HIWORD = THBN_CLICKED`) and the framework turns it into `Event.thumb_click`
carrying the button's `i_id`.

> **Upgrade note**: `Event` is an exhaustive union, so adding `thumb_click` makes
> every consumer's `switch (ev)` fail to compile until a branch is added — that is
> deliberate, no event is swallowed silently. Measured on real hardware
> (`ZFLY_DEMO_THUMB=1`): `[taskbar] thumb buttons 2 hr=0x0`, then
> `PostMessage(hwnd, WM_COMMAND, MAKELONG(id, THBN_CLICKED), 0)` produced
> `click 1` / `click 2` respectively, and the process exited with `left=0`.

The `i_bitmap` path (an `HBITMAP` instead of an `HICON`) is in the same struct —
pass `THB_BITMAP` in `dw_mask`. `THBF_DISABLED` / `THBF_HIDDEN` toggle availability;
use `updateThumbButtons` for state-only changes.

### Multiple monitors and window placement

The window rect is remembered in `zfly.ini` under `[Window]` (`window.x/y/w/h`) and
restored on the next launch. Two multi-monitor behaviours are handled for you:

- **Clamped to the monitor the window is on.** If the remembered rect lands outside
  every screen (secondary monitor unplugged, resolution or scaling changed), the
  framework takes the monitor under the window centre, reads its work area, and
  pulls the window back: at least 120×40 of title bar stays on screen, and the size
  is clamped between the minimum size and the work area. A real log line reads
  `[win] 上次位置 9000,7000 1100x720 不在屏内，夹到 1246,680 1100x720`.
- **Placement never assumes the primary monitor.** The `zfly.ini` layer only
  sanity-checks the size and hands the position through to `App.create`, so a
  window last used on a secondary monitor is not dragged back to the primary.

For your own control:

```zig
const wa = a.workArea();                 // work area of the monitor the window is on
a.centerOnMonitorAt(cursor_x, cursor_y); // centre on the monitor under that point
```

`window` also exposes the pure helpers `workAreaAt(x, y)`, `workAreaFor(hwnd)` and
`clampToWorkArea(...)`, so you never need to touch `MonitorFromWindow` yourself.

Known limitation: when dragging across monitors of different DPI, the framework
re-lays out from the `WM_DPICHANGED` suggestion rectangle after the drag; there is no
per-pixel cross-screen transition. The multi-monitor path has only been verified for
position clamping, on a single-monitor machine.

### Recovering from a lost graphics device

A driver reset (TDR), a GPU switch on a laptop, or a dropped RDP session invalidates
the D3D device and `Present` starts returning `DXGI_ERROR_DEVICE_REMOVED` forever.
The framework **rebuilds the whole pipeline itself**:

- Only `DEVICE_REMOVED` / `DEVICE_RESET` / `DEVICE_HUNG` / `DRIVER_INTERNAL_ERROR`
  count as a lost device; an ordinary failed call does not trigger a rebuild
  (otherwise every hiccup would tear the device down and re-upload the atlas);
- The atlas is re-uploaded **whole** and the glyph cache is kept — glyph bitmaps
  live in the CPU-side atlas, the GPU texture is only a mirror, so hundreds of
  glyphs do not need re-hinting. The first frame after a rebuild is a full repaint;
- If the rebuild fails, drawing stops with a log line (the window stays, content
  freezes) and a restart is required.

The one thing products own is **their own textures**: every old `TexId` is invalid,
so re-upload and request a frame:

```zig
fn onLost(ctx: ?*anyopaque, api: *zfly.ViewApi, rebuilds: u32) void {
    _ = rebuilds;
    const me: *MyApp = @ptrCast(@alignCast(ctx.?));
    api.releaseTexture(me.tex);   // idempotent: an empty slot is a no-op
    me.tex = api.createTexture(me.w, me.h, me.pixels) catch return;
    api.requestFrame();
}
```

The `libmpv` path is already wired: after a rebuild the video texture is dropped and
the next frame creates a new one from `dwidth/dheight` and hands it back to mpv as
the FBO.

For acceptance testing there is `ZFLY_DEMO_DEVICE_REBUILD=<frame>`: it fakes a lost
device on that frame and runs the real recovery path (its log starts with
`[demo] 模拟设备丢失`, so it is never confused with a real loss). Measured: the frame
after the rebuild differs from a control frame by 0.00% of sampled pixels.

## Text editing: undo / redo

The input kernel (`text_edit.Editor`) carries its own history: fixed-size deltas, 32 steps,
at most 24 bytes of insert/delete per step, no allocator involved — it lives inside the
`Editor` value.

```zig
if (ed.canUndo()) _ = ed.undo();
if (ed.canRedo()) _ = ed.redo();
ed.clearUndo();      // clear it yourself when swapping documents; setText already does
```

- The built-in text field already binds the shortcuts: `Ctrl+Z` undo, `Ctrl+Shift+Z` or
  `Ctrl+Y` redo (both Windows conventions). Externally bound fields (`editBind`) go through
  the same `activeEditor()`, so the shortcuts apply there too.
- Merging: continuous typing, continuous backspace and continuous Delete each collapse into
  one step; **any cursor move breaks the merge** (arrows, click, `setCursor` elsewhere,
  `setSelection`, `selectAll`).
- An edit larger than 24 bytes (pasting a block, say) cannot be recorded, so the whole
  history is dropped and `canUndo()` turns false — no fake history that could rewrite the
  document into something else.
- `undo` / `redo` verify the bytes on the spot before touching anything; on a mismatch they
  clear the history and return false.

## Images: texture pool and decode-at-display-size

A card wall puts dozens of images on screen at once. Three things on that path:

**1. The texture pool.** External full-colour textures default to 128 slots (hard
cap 256) and `TexId` is a `u16`. Slots are released **two frames late** (with three
buffers a batch submitted this frame may still reference the SRV), so
"release then create in the same frame" can never reuse the slot — the trap a small
pool walks into first. The cap is adjustable at runtime:

```zig
a.setImageLimit(192); // 1..256; shrinking never evicts slots still in use
```

**2. The pool state is readable.** Don't wait for `TexturePoolFull` and roll back:

```zig
if (a.texturePool()) |st| {
    // st.limit / st.used / st.pending_free / st.free_ready
    if (st.free_ready == 0) return; // skip this frame, let the release queue drain
}
```

`pending_free` counts slots already asked to release but still inside those two
frames; `free_ready` counts slots allocatable right now.

**3. Decode at display size** (the one that actually costs you). `createTexture`
builds every mip level with a CPU 2×2 box and one `UpdateSubresource` per level, so
a 1920×1080 upload lands in the tens of milliseconds — while the card shows it at
300×168:

```zig
// decode + scale on a worker thread, main thread only uploads
_ = decoder.submitScaled(png_bytes, cell_w, cell_h); // aspect kept, never upscaled
// or the synchronous form
const d = try zfly.decodeScaledRGBA8(png_bytes, 300, 168);
```

The box filter is alpha-weighted: averaging RGB across semi-transparent edge pixels
bleeds toward whatever dark or white sits under alpha=0 and leaves a dirty rim.
Passing 0 (or a limit larger than the image) means "don't scale".

Measured on real hardware (ReleaseSmall, A4-5300 / HD7480D, `ZFLY_DEMO_TEXBENCH=1`):

| Path | 1920×1080 → 298×168 |
| --- | --- |
| Upload at full size (8 mips) | **135.71 ms**, all on the main thread |
| Scale first, then upload | upload **0.79 ms** (main thread) + 59.39 ms scaling (worker thread) |

The main-thread upload drops by 99%, and the scaling moves to the worker threads
where it runs alongside other decodes. `ZFLY_TEX_MIPS` still narrows the mip chain
further (4 levels is plenty for thumbnails).

**4. The image pipeline** (`zfly.Pipe`). The three items above fix "uploads are
expensive" and "the pool is small"; what is left is scheduling — dozens of images per
screen, scrolling faster than the network: never fetch the same key twice, fetch what
is on screen first, don't hammer a failing URL, and only upload a few per frame.
`src/image/pipe.zig` covers exactly that, and **it touches neither network policy nor
disk caching** — how you obtain the bytes (cookies, Referer, UA) is injected by you:

```zig
var pipe: zfly.Pipe = undefined;
try pipe.init(alloc, zfly.imagePipe.suggestedThreads()); // threads = core count, don't exceed
defer pipe.deinit();
pipe.setFetcher(ctx, myFetch);        // fn(ctx, alloc, key) anyerror![]u8

// prio 0 for what is on screen, 1 for prefetch; max_w/max_h are the cell size
_ = try pipe.request(.{ .key = url, .prio = 0, .max_w = 320, .max_h = 180 });

// at most 2 per frame: `out.len` is the throttle
var out: [2]zfly.imagePipe.Done = undefined;
const n = pipe.poll(&out);
for (out[0..n]) |d| {
    defer d.deinit();                 // ref-counted: one image shared by several Done values
    switch (d.value()) {
        .pixels => |px| upload(px.width, px.height, px.pixels), // already scaled
        .bytes => |b| { /* only when decode = false */ },
        .failed => |e| { /* same key returns CoolingDown; no network retry */ },
    }
}
pipe.release(handle);                 // scrolled away: an in-flight result is dropped, no texture slot burned
```

`request` errors are explicit: `EmptyKey` / `KeyTooLong` / `TableFull` (256 live entries) /
`Closed` / `CoolingDown` (in backoff, don't retry immediately) / `NoFetcher`. Backoff is
2s→4s→8s→16s→30s capped, keyed by a hash (the key itself is not stored).
`pipe.stat()` reports `{entries, queued, fetching, ready}`.

**Who owns the pixels (easy to get wrong)**: `.pixels` in `d.value()` is a `decode.Decoded`.
When `scaled == true` the buffer belongs to a std allocator; when `scaled == false` (the image
already fit, so no scaling happened) it belongs to **stb — do not `page_allocator.free` it**.
To keep pixels in your own slot (a scrolled card, a reusable avatar), call `d.copyPixels(alloc)`
and `d.deinit()` as usual; holding the raw pointer and freeing it later ends in
`free of invalid memory`. It is a copy rather than an ownership hand-off because several
`Done`s for one key share one buffer (reference counting) — handing it to one waiter would
leave the others dangling.

After `release`, the same key **is fetched again**: the in-flight entry is marked dropped and
retires itself when the worker finishes, while the new request gets its own entry. Scrolling
a card out and back is therefore safe and never returns a handle that never completes.

Measured on real hardware (same box, `ZFLY_DEMO_PIPEBENCH=1`; 128 keys submitted twice,
each an 8×8 PNG decoded and scaled to 4×4):

| Fetch threads | Actual fetches | Done handed out | Worst single `poll` |
| --- | --- | --- | --- |
| 1 | 128 (256 submissions, half merged) | 256 | 39 µs |
| 2 (= cores) | 128 | 256 | 29–52 µs |
| 4 | 128 | 256 | 29–75 µs, but once 118 ms |

**Don't go past the core count**: with 4 threads on 2 cores the main thread loses a whole
time slice. `suggestedThreads()` returns the core count (clamped to 1..4) — just use it.

## Long lists and text measurement

Chat logs, tables and message threads have thousands of rows with different heights. Three pieces work together: **a way to measure height**, **a variable-height virtual list**, and **a viewport height you can read in the current frame**.

### Measuring: `Scene.measureText`

```zig
const m = api.scene.?.measureText(msg, 13 * api.scale, 400, max_w); // m.h is in pixels
```

- Same measurement path as `scene.label`: what you measure is what gets drawn
- `size_px` and `max_w` are **pixels** - multiply by `api.scale` yourself
- `max_w = 0` means no wrapping
- Results are cached, so re-measuring the same string takes under a microsecond. **Changed content always re-measures** (content is part of the cache key); 2000 characters costs about 2.2 ms. See [`docs/TROUBLES.md`](docs/TROUBLES.md)

### Mixed heights: `vlist.offsets`

Keep `row_h` when every row is the same height. When they differ, pass `offsets`:

```zig
var offsets: [n + 1]f32 = undefined;
offsets[0] = 0;
for (items, 0..) |msg, i| {
    const m = api.scene.?.measureText(msg, 13 * api.scale, 400, w_px - pad * 2 * api.scale);
    offsets[i + 1] = offsets[i] + m.h / api.scale + gap; // offsets are DIP, measureText returns pixels
}

const vl = vlist.VirtualList{
    .id_base = 9000,
    .count = n,
    .offsets = &offsets,
    .style = .{ .view_h = view_h_dip },
};
```

- The length must be `count + 1`: `offsets[i]` is the top edge of row i, and `offsets[count]` is the total content height
- When set, `range()` binary-searches for the first visible row, `reveal()` aligns to real edges, and both spacers use the real offsets
- Appending a row changes one element - O(1) amortised, so a message list never reshuffles the whole table
- A wrong length falls back to fixed height and builds everything: slower, but never out of bounds

### Viewport height: `ViewApi.client_h`

Layout is not solved while you build the tree, so **do not** read the solve result from the previous frame. That costs a whole extra frame, and the resize frame shows blank space.

`ViewApi` gives you the current client size in pixels (already new right after `WM_SIZE`):

```zig
const view_h_px = api.client_h - toolbar_h_px - input_h_px; // your own fixed chrome
const view_h_dip = view_h_px / api.scale;
```

A chat list is just client height minus your fixed chrome, so one pass is enough - no double build. If you do hit a container whose height depends on a sibling layout result, describe the case and we can talk about an optional pre-pass.

## Video playback: two shapes

The framework ships no player and bundles no player binary.

1. **External process (zero dependency)** — `player/mpv.zig` launches an `mpv.exe`
   and hosts its window. It is a separate window, so it cannot be composited into
   your UI. Point `ZFLY_MPV` at the executable.
2. **Extension (recommended)** — `player/libmpv_player.zig` drives libmpv's
   **D3D11 render API** and renders video into a texture. To you that texture is
   just an image: rounded corners, masks, overlaid controls, pause and seeking all
   go through the normal pipeline.

   This path needs a `libmpv-2.dll` of your own (~120MB, **not in this repository
   and not in any release archive**). At runtime it is looked up via
   `ZFLY_LIBMPV_DLL` → the executable's folder → `PATH`; if it is missing the
   player falls back to the external-process path instead of failing.

## Environment variables

None of these are required. They exist so that a running app can be diagnosed
without a debugger.

| Variable | Effect |
| --- | --- |
| `ZFLY_BENCH=1` | print per-frame build / render / present timings |
| `ZFLY_HITDUMP=1` | dump every hit-testable rect on stderr (re-dumped only when the geometry changes, never stale) |
| `ZFLY_HITDUMP=2` | same, but **every frame**, with a frame number and a centre-point read-back (`verify=ok` / `MISS`) — use this while scrolling or expanding a panel |
| `ZFLY_DIRTY=1` | print the dirty-rect ledger every frame: `changed` / `added` / `removed` / caller-reported rects / rect count / area / share of the screen, plus **each rect**. Use it to answer "was the area that changed actually marked dirty" instead of diffing screenshots |
| `ZFLY_DIRTY_CHECK=1` | *experimental.* A/B self-check: let a few partial frames go by, snapshot the canvas, force one full repaint and diff the two. Anything that differs **outside** the dirty set is a pixel partial frames never repainted. `=2` compares a full frame against a full frame instead, which measures the noise floor of your driver/format chain. Output format is not stable |
| `ZFLY_TEXTDUMP=1` | *experimental.* print one line per glyph the first time it is drawn: raster `w×h`, quad `w×h`, landing point, sampler. `raster` and `quad` **must** be equal (a mismatch means the glyph is scaled at draw time, and a scaled glyph can only come out softer); the landing point **must** be integer (a half-pixel landing resamples the whole bitmap). Ends with `non-integer N / quad≠raster M`, both of which must be 0. This turns "did the text get blurrier" into an assertion instead of a screenshot comparison |
| `ZFLY_PAINT_PROBE=1\|2\|3` | *experimental.* `1` paints dirty blocks magenta and emits no geometry, `2` keeps the layout but flattens every texture to a solid color, `3` clears only and reads each block back (`off=0` means the clear really covered it). Those three separate "the clear missed", "the geometry missed" and "the texture missed" |
| `ZFLY_TEX_MIPS=n` | cap mip levels for uploaded textures (default 8) |
| `ZFLY_TEX_POOL=n` | texture pool slots (default 128, max 256; same as `setImageLimit` at startup) |
| `ZFLY_DEMO_TEXBENCH=1` | the demo measures "full-size upload vs scale first" once at startup and prints one line |
| `ZFLY_DEMO_PIPEBENCH=1` | the demo measures the image pipeline (dedup / main-thread `poll` latency) once at startup, sweeping thread counts |
| `ZFLY_DEMO_THUMB=1` | the demo puts two thumbnail-toolbar buttons (previous / next) on its own taskbar button and logs clicks to stderr |
| `ZFLY_RECORD=1` | write a frame flight recording |
| `ZFLY_CFG_WATCH=0` | disable hot reload of `zfly.ini` |
| `ZFLY_MSGDUMP=1` | print incoming window messages on stderr (mouse move / timer / paint / hit-test excluded) |
| `ZFLY_MPV` / `ZFLY_MPV_LOG` | external player path / log path |
| `ZFLY_LIBMPV_DLL=<path>` | libmpv extension: where `libmpv-2.dll` lives |
| `ZFLY_MPV_RENDERER=gpu` | libmpv extension: render backend, `gpu-next` by default; older GPUs (e.g. HD7480D with a 2015 driver) are steadier on `gpu` |
| `ZFLY_MPV_URL=<url>` | libmpv extension: clip for the sample app (the first command-line argument works too) |

## Repository layout

```
src/
  zfly.zig          facade — re-exports only, no logic
  app.zig           window, event loop, view hooks, dirty ledger
  scene/            display list: nodes, snapshot diff
  layout/           flex + grid solver
  dwrite_text/      glyph raster, atlas, measurement
  d3d11_backend/    device, swap chain, batching
  widgets/          reusable controls
  image/            decode, async decode, fit, qr
  player/           external mpv hosting + libmpv extension (texture compositing)
  net.zig, util/    WinHTTP client, JSON helpers
  win32/            thin bindings (no C headers, no zig bindings crate)
tools/              flight-recorder report reader
examples/hello/     minimal consumer
```

## Design notes

- **Nothing is hidden behind a runtime.** There is no GC, no allocator inside the
  frame path, no hidden thread. The view is rebuilt into an arena that resets
  every frame; the diff decides what to redraw.
- **The framework does not know your product.** No site logic, no "episode", no
  auth. It gives you streams and titles; you decide where they come from.
- **Numbers over intuition.** Startup, first frame, per-frame cost and hit-test
  cost are all measurable from the outside — see the env vars above.

## Known limitations

Everything here is a deliberate trade-off that exists **today**, not a bug
waiting to be fixed. Read it before you pick the framework.

| Limitation | What it means |
| --- | --- |
| Windows only | Bound straight to `user32` / `d3d11` / `dwrite`, no portability layer. Windows 10 / 11 x86_64; ARM64 untested |
| Zig 0.17.1 only | Uses the new `std.Io` interfaces; other versions do not compile, and upgrades move with the version |
| 0.x, no deprecation window | Signatures may change between minor releases — pin a commit or a tag |
| Video texture is a full-frame blit | The libmpv extension renders into a texture and composites it, so each frame costs one full-screen copy. Measured at 720p: 3.17 MB/frame, ~20% process CPU while playing; 1080p is ~8.3 MB/frame, 4K is more |
| ClearType is opt-in, and minimal | The default raster is still GDI grayscale, 1× grid-fitted: stems pin to the pixel grid, so there is neither colour fringing nor the grey halo left by 4× downsampling, and the 4× outline mode covers sub-pixel phases. `ZFLY_TEXT_RASTER=ct` additionally turns on ClearType 3×1 three-channel text through dual-source blending, but that tier only covers opaque backgrounds with glyphs snapped to whole pixels (no sub-pixel phase), and it silently falls back to the default raster when the GPU rejects dual-source blending. Atlas cap is 1024 KB, so extreme weight/size spreads evict and re-raster |
| The video extension needs your own `libmpv-2.dll` | ~120 MB, not in the repo and not in release artifacts; only mpv's official Windows builds are tested |
| D3D11 is the only backend | No Vulkan / D3D12 / OpenGL backend. Old GPUs (e.g. HD 7480D with 2015 drivers) need `ZFLY_MPV_RENDERER=gpu` on the libmpv side |
| Thumbnail buttons need the preview flyout to exist | Those buttons live inside the flyout that pops up when you hover a taskbar button. `setThumbButtons` returns `hr=0x0` (the shell accepted it), but if the machine or session never shows that flyout (some remote sessions and policy-trimmed taskbars do not), the buttons are installed and invisible — hovering the taskbar button simply does nothing |
| Variable-height lists need your own measurement | You fill `offsets` by calling `measureText` row by row. The first fill costs n measurements, which can eat part of a frame when there are many long rows; appending a row costs one, independent of the total |

## Judging text sharpness from a screenshot

`PrintWindow` (`PW_RENDERFULLCONTENT`) is the right way to capture one window without dragging
the desktop into the shot, and it is trustworthy for layout, geometry and colour. It is **not**
faithful enough to judge glyph quality: on the same frame and the same glyph cache, 11–15 px CJK
captured through `PrintWindow` shows broken strokes and a grey halo that the real screen does not
have, and it still does that after the window has been idle for six seconds.

When the question is "is this glyph sharp", capture the screen with the window visible
(`BitBlt` / `Graphics.CopyFromScreen`) and crop. A `PrintWindow` shot has no vote on stroke
quality — this has already cost one wrong root-cause hunt, and it will look exactly like a raster
bug if you trust it.
## License

zfly is free software under the **Mozilla Public License 2.0 (MPL-2.0)**.
The full text is in [LICENSE](LICENSE).

    Copyright (C) 2026 luckyme258

    This Source Code Form is subject to the terms of the Mozilla Public
    License, v. 2.0. If a copy of the MPL was not distributed with this
    file, You can obtain one at https://mozilla.org/MPL/2.0/.
**What MPL-2.0 means in practice:** file-level copyleft. Your own app can stay closed.

You can sell it and keep the source. **If you change zfly's own files, those
files have to be published.** The rule stays on the framework; it does not
spread to your application. Unlike AGPL/GPL it does not force your whole
program open, and unlike MIT it does not let anyone privatise the framework.




**Why MPL and not AGPL:** AGPL's extra clause barely applies to a desktop framework
- section 13 only covers offering a modified version as a network service - yet
the three letters are enough for corporate legal to veto the whole thing. The
cost was real, the protection was not. MPL keeps the one line that matters: the
framework cannot be privatised, while app builders pay nothing and worry about
nothing. **Exhibit B is not used**, so downstream GPL/AGPL projects stay compatible.

Releases up to and including **v0.1.1** were published under MIT. Those copies
stay MIT — the MIT grant is irrevocable — and `git show v0.1.1:LICENSE` still
has the text. Everything from v0.1.2 on is MPL-2.0.
