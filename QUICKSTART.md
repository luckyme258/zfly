# zfly in five minutes

**English** | [中文](QUICKSTART.zh-CN.md)

You want a native Windows window, drawn by your own code, with no WebView and no
runtime, built by one `zig build`. This page gets you from nothing to a window you
have changed yourself.

## 0. Before you clone

| You need | Why it matters |
| --- | --- |
| **Windows 10 / 11, x86_64** | the only platform; there is no Linux or macOS backend |
| **Zig 0.17.1, exactly** | the build breaks on any other version — check with `zig version` before anything else |
| **a GPU with a D3D11 driver** | integrated graphics is fine; a headless VM without a driver is not |

Nothing else. No Visual Studio, no Windows SDK, no vcpkg, no package manager:
system libraries and the C sources are declared by the dependency and linked by
the build.

## 1. See it running

```sh
zig version            # must print 0.17.1
git clone https://github.com/luckyme258/zfly.git
cd zfly
zig build run          # builds and opens the component demo
```

You should get a 1366-wide window titled `zfly` with a scrollable component list
on the left, a content card on the right, and a live frame-time line at the
bottom. Scroll it, click the widgets, type in the field — everything on that
screen is drawn by the framework, including the title bar buttons.

`ZFLY_DEMO_LANG=en` runs the same demo with English copy, which is how the
screenshot in the README was taken.

## 2. Your own window

`examples/hello` is the smallest thing that opens a zfly window. Its whole
program is this — no other setup, no registration, no init calls besides the
allocator and `io`:

```zig
const std = @import("std");
const zfly = @import("zfly");

pub fn main(init: std.process.Init) !void {
    const backing = std.heap.page_allocator;
    const app = try zfly.App.create(backing, init.io);
    defer app.destroy(backing);
    try app.run();
}
```

To wire it to your own project, add the dependency to `build.zig.zon` — a path
dependency on a checkout of this repo is the tested shape:

```zig
.dependencies = .{
    .zfly = .{ .path = "../zfly" },
},
```

and then three lines in `build.zig`:

```zig
const zfly = b.dependency("zfly", .{});
// ... inside the module you created for your exe:
exe.root_module.addImport("zfly", zfly.module("zfly-ui"));
```

`examples/hello` is compiled by CI on every push, so it is never out of date; if
copying it does not build, the problem is on your side of the boundary.

## 3. Change one thing

**Pick your window size and keep it in your source** (not in a config file next
to the exe):

```zig
const app = try zfly.App.createWith(backing, init.io, .{
    .metrics = .{ .win_w = 1184, .win_h = 661, .min_w = 900, .min_h = 520 },
});
```

Those numbers are **logical client-area pixels**: they are DPI-scaled for you and
the frame is grown so the layout really gets `1184×661`.

**Draw your own content** instead of the demo panel — the app gives you a scene
per frame and the framework does layout, clipping, diffing, the hit table, the
window buttons and IME:

```zig
app.setViewHook(.{ .takeover = myView });   // myView(api) adds nodes to api.scene
```

`src/app.zig` is a complete view written against the public API only; it is the
reference to copy from.

**Follow the system theme**, or force one:

```zig
app.setDarkMode(true);        // dark palette now
app.followSystemTheme();      // read the registry, then keep up with the OS
```

## 4. Where to go next

| You want | Read |
| --- | --- |
| the whole feature list | [`README.md`](README.md) |
| tray icon, taskbar progress, hotkeys, thumbnail buttons | README, *System integration* |
| multi-monitor placement, device-loss recovery | README, *Multiple monitors* / *Recovering from a lost graphics device* |
| images, video, libmpv | README, *Images* / *Video playback* |
| what changed in this version | [`CHANGELOG.md`](CHANGELOG.md) |
| writing code with an AI agent | [`AGENTS.md`](AGENTS.md) |

The demo (`zig build run`) is the living tutorial: each acceptance page exercises
one area of the API and is written against the public surface only.

## 5. When it does not work

| Symptom | Cause | Fix |
| --- | --- | --- |
| build fails with unknown `std` members or `comptime` errors in `src/` | your Zig is not 0.17.1 | install 0.17.1; nothing else is supported |
| `zig build run` produces no window, or the process exits immediately | no D3D11 device (VM without a GPU, or a driver that only exposes D3D9) | run on real hardware, or with a GPU-capable VM |
| text looks soft compared to the rest of Windows | glyphs are GDI grayscale, not ClearType | by design; see *Known limitations* |
| `error: unable to open libmpv-2.dll` | the libmpv extension needs the DLL you supply | put [`libmpv-2.dll`](https://sourceforge.net/projects/mpv-player-windows/files/libmpv/) next to the exe, or skip that feature |
| video shows a black rectangle | very old GPU driver | try `ZFLY_MPV_RENDERER=gpu` |

## 6. Versioning

Pre-1.0: minor versions may change the API without a deprecation window. Pin a
tag if you are shipping. AGPL-3.0-or-later.
