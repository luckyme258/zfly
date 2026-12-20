# zfly — notes for coding agents

**English** | [中文](AGENTS.zh-CN.md)

This file is written for an AI agent (and for the human reviewing its work). It is
deliberately plain: exact commands, exact paths, exact strings. Prose sections in
[`README.md`](README.md) explain *why*; this file says *what is true*.

Two situations, read the matching half:

- **A. Writing an application with zfly** → section 2.
- **B. Changing zfly itself** → section 3.

## 1. Facts to load before anything else

| Fact | Consequence for you |
| --- | --- |
| Windows 10/11 x86_64 only | no Linux/macOS code path exists; do not add `if (builtin.os.tag)` branches "for portability" |
| **Zig 0.17.1 exactly** | `zig version` first; other versions fail with unrelated-looking `std` errors |
| D3D11 backend only | there is no software renderer; a GPU-less VM cannot run the tests |
| The public API is what `src/zfly.zig` re-exports | if a symbol is not reachable from `@import("zfly")`, it is internal: do not call it from an app |
| AGPL-3.0-or-later, pre-1.0 | minor versions may break the API; pin a tag in a real project |

If you are unsure whether an API exists, **search `src/` for the definition**. Do
not invent a function name and do not assume a familiar UI-framework API exists
here (there is no `Widget` base class, no async runtime, no allocator-per-node).

## 2. Writing an application with zfly

### Dependency

`build.zig.zon`, path dependency on a checkout (this is the shape CI compiles):

```zig
.dependencies = .{
    .zfly = .{ .path = "../zfly" },
},
```

`build.zig`, inside the executable's module:

```zig
const zfly = b.dependency("zfly", .{});
exe.root_module.addImport("zfly", zfly.module("zfly-ui"));
```

The module name is `zfly-ui`. Importing `system-sdk` or anything else by hand is
wrong: the dependency already declares the system libraries and C sources.

### Smallest correct program

`examples/hello/src/main.zig` is canonical and compiled on every push. Copy its
shape exactly — `main` takes `std.process.Init` in Zig 0.17, and the app owns its
own frame loop:

```zig
const app = try zfly.App.create(backing, init.io);
defer app.destroy(backing);
try app.run();
```

Use `App.createWith(backing, init.io, base)` when the product needs its own
defaults (window size, minimum size, palette, metrics). Precedence is
`base` → `zfly.ini` (per key) → `[Window]` placement, so `createWith` is a base,
not an override.

### Drawing

The framework calls your view once per frame with a `ViewApi`. Register it with:

```zig
app.setViewHook(.{ .takeover = myView });
```

Inside, add nodes to `api.scene`; layout, clipping, diffing, the hit table, the
title-bar buttons and IME are the framework's job. `src/app.zig` is a complete
view written against the public API only — treat it as the reference.

Rules that keep an app working:

- Do not call `user32` / `d3d11` yourself. If you need a Win32 feature, check
  whether `src/win32/` already exposes it.
- Do not create your own message loop or call `DestroyWindow`; `app.run()`
  returns when the last window is gone.
- Sizes are **logical client-area pixels**; never pre-multiply by DPI.
- Report regions you replaced with `ViewApi.markDirtyRect` instead of turning
  every frame into a full repaint.

## 3. Changing zfly itself

### Commands and their expected outputs

| Command | Meaning | Expected |
| --- | --- | --- |
| `zig build` | debug build | exit 0 |
| `zig build run` | opens the demo panel (needs a visible desktop) | window appears |
| `zig build test` | headless render tests, no window | all tests pass |
| `zig build check` | tests + link self-check + ReleaseSmall + size report | `17/17 steps succeeded; 247/247 tests passed` |

`zig build check` is the gate: if the summary shows a different step or test
count, something was added or removed — say so in the change description rather
than silently accepting the new number.

### Invariants

1. **Version lives in three places** and they must agree: `build.zig.zon`
   (`.version`), `src/zfly.zig` (`pub const version`), and the git tag.
2. **Docs are English-first.** `README.md`, `QUICKSTART.md`, `AGENTS.md` are
   English; their `*.zh-CN.md` twins carry the same structure. Editing one side
   means editing the other.
3. **New and edited comments are English**, and they say what the code is for. Most
   older comments in `src/` are still Chinese and are migrated file by file as they
   are touched — match the file you are in, but never add a new Chinese comment. No
   internal work item numbers, no internal project names, no absolute paths from a
   developer machine.
4. **Do not weaken tests to make a build green.** 247 tests are the contract;
   a flaky test is a bug in the test or in the code.
5. **This repository is a published mirror.** Source changes land in the
   development repository and are synced here by a tool with four gates (banned
   words, CHANGELOG version, documented environment variables, release build).
   Hand-editing `src/` here produces a tree that the next sync overwrites, so a
   patch to this repo cannot be merged as-is — open an issue instead.

### Where things are

| Path | Responsibility |
| --- | --- |
| `src/app.zig` | `App`: window, frame loop, view hook, theme, tray/taskbar wiring; also the reference view |
| `src/zfly.zig` | the public facade (re-exports, `version`, `nowNs`) |
| `src/win32/window.zig` | Win32 window, message pump, DPI, placement, device loss, `nowNs` |
| `src/win32/dialog.zig` | file dialogs (`IFileDialog` with `comdlg32` fallback) |
| `src/win32/{tray,taskbar,hotkey,shell,icon,clipboard,drop,ime,uia,single,fs,proc}.zig` | one OS integration each |
| `src/d3d11_backend/backend.zig` | device, swap chain, pipelines, vertex pool |
| `src/d3d11_backend/atlas.zig` | glyph atlas |
| `src/dwrite_text/text.zig` | text layout, measure/ellipsize, advance cache, bake budget |
| `src/dwrite_text/raster.zig` | GDI glyph rasterisation |
| `src/layout/{layout,grid}.zig` | flex and grid |
| `src/scene/{scene,diff,rich}.zig` | node list, cross-frame diff, rich text runs |
| `src/dirty.zig` | dirty-rect ledger, `markDirtyRect`, `ZFLY_DIRTY` |
| `src/widgets/*.zig` | one file per widget, plus focus chain and spatial navigation |
| `src/image/*.zig` | decode, async pipeline, fit, texture pool, QR |
| `src/player/mpv.zig` | external mpv supervision (Job object) |
| `src/player/libmpv*.zig` | in-process video through libmpv's D3D11 render API |
| `src/theme.zig` | palette, metrics, `zfly.ini` load/loadInto, presets |
| `src/text_edit.zig` | editor buffer, undo/redo |
| `src/net.zig`, `src/util/json.zig` | WinHTTP client and JSON access |
| `src/debug/flight.zig` | `ZFLY_RECORD` frame record and offline replay |
| `examples/hello/` | the minimal consumer; compiled by CI |

## 4. Environment variables: three classes

| Class | Examples | Stability |
| --- | --- | --- |
| **public** | `ZFLY_BENCH`, `ZFLY_HITDUMP`, `ZFLY_DIRTY`, `ZFLY_TEX_POOL`, `ZFLY_TEX_MIPS`, `ZFLY_RECORD`, `ZFLY_CFG_WATCH`, `ZFLY_MSGDUMP`, `ZFLY_MPV`, `ZFLY_MPV_LOG`, `ZFLY_LIBMPV_DLL`, `ZFLY_MPV_RENDERER`, `ZFLY_MPV_URL` | documented in README; safe to script against |
| **internal** | behavior switches used by the framework and its demo (~47 of them, e.g. `ZFLY_TEXT_BUDGET`, `ZFLY_DEMO_*`) | may disappear between versions |
| **experimental** | `ZFLY_DIRTY_CHECK`, `ZFLY_PAINT_PROBE` | output format will change without notice — never parse it in an automated check |

A new public variable must be added to the README table; otherwise the release
gate fails on purpose.

## 5. Traps that cost real time here

- Zig 0.17: `main(init: std.process.Init)`, `std.time.nanoTimestamp` is gone (use
  `zfly.nowNs`), and `std.process` owns `io` — do not thread a stale `Io` around.
- `WM_SETTINGCHANGE` is sync-only: `PostMessage` fails with
  `ERROR_MESSAGE_SYNC_ONLY` (1159). Use `SendMessage` or
  `SendMessageTimeout(HWND_BROADCAST, ...)`.
- Tests render offscreen through D3D11; a machine without a GPU driver fails
  multi-target tests by design, not because the code is broken.
- `zig build run` needs a visible desktop; a headless session gets no window.
- Do not commit `zig-out/`, `.zig-cache/`, `libmpv-2.dll` (~120 MB) or any
  `zfly.ini` produced by a run.

## 6. Answering "how do I…" questions

Use the README's section index first — it is ordered by intent (window, system
integration, text editing, images, video, environment variables, design notes).
Then `CHANGELOG.md`, which records why every non-obvious decision was made and
what was measured. `src/app.zig` answers "what does idiomatic use look like".
