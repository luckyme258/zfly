# Changelog

All notable changes to this project are documented here.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/);
versions use [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

Nothing yet.

## [0.1.4] - 2026-12-27

### Added

- `text.Raster.ct` / `ZFLY_TEXT_RASTER=ct` - ClearType 3x1 subpixel text. The
  unhinted outline is rasterized into three horizontal 1/3-pixel channels and the
  atlas block keeps them in RGB with alpha pinned to 0, so a mis-wired draw shows
  a missing glyph instead of a white blob. Compositing is dual-source: the pixel
  shader writes ink to `SV_Target0` and per-channel coverage to `SV_Target1`, and
  `SRC1_COLOR` / `INV_SRC1_COLOR` blend factors give
  `out = ink*cov + dst*(1-cov)` per channel - the `INV_SRC_COLOR` shortcut only
  holds for white ink and leaves dark ink unblended. `Backend.ctSupported()` is
  false when either the shader or the blend state cannot be created, and the text
  layer then falls back to `hinted`, so a device that rejects dual-source blending
  is never handed three-channel glyphs. Four GPU assertions render on the real
  adapter and read the pixels back; a fifth compiles the shader itself.

  Minimal tier only: opaque backgrounds, glyphs snapped to whole pixels at phase
  0. The tradeoff is real and stated rather than papered over - sub-pixel advances
  are dropped, so a run's internal spacing can drift by up to one pixel against
  the un-snapped layout, and no multi-phase CT atlas ships in this release.

## [0.1.3] - 2026-12-25

### Added

- `zfly.dpapi` - `protect(alloc, plain)` / `unprotect(alloc, blob)` over DPAPI
  (`CryptProtectData` / `CryptUnprotectData`), bound to the current user and safe to
  call from a worker thread. For tokens that have to survive a restart without
  sitting on disk in clear text. The build now links `crypt32`.
- `zfly.netWorker` - background HTTP worker: `Worker.init` / `start` / `submit` /
  `take` / `inflight` / `deinit`. The UI thread posts a job (url, headers and body
  are copied) and calls `take` once per frame, which never blocks. `Result` carries
  status, body, `set_cookie`, the rate-limit triple, the transport error and a
  caller-owned `tag` so several in-flight jobs can be told apart.
- `net.Method` now covers `put` / `patch` / `delete` / `head` / `options`, plus
  `custom: []const u8` for anything else (WebDAV, UPnP). `verbString()` is the single
  verb mapping and rejects a `custom` verb that is not uppercase ASCII of length 1-32
  with `error.InvalidVerb`, because WinHTTP fails silently on a malformed verb.
- `net.Session.initWith(alloc, .{ .auto_cookie = false })` turns WinHTTP's automatic
  cookie jar off for that session - for callers that write the `Cookie` header
  themselves (the jar appends a second copy and some servers answer 401), and for
  callers that serve several hosts from one session (the jar is per handle, so
  cookies would mix). `init` keeps the previous behaviour.
- `net.Response.rate_limit` / `rate_remaining` / `rate_reset` (from `X-RateLimit-*`)
  and `has_next_page` (from `Link: rel="next"`), parsed without allocating.
- `theme.Config.title` - the window title, shared by the real caption and the
  self-drawn title bar. Defaults to `zfly`; deliberately not read from the ini.
- `libmpvPlayer.Scale` (`up` / `down` / `correct_downscaling`),
  `Options.extra_opts`, `Options.createOpts`, and `Player.setProperty` /
  `getProperty` / `getPropertyF64` for runtime property access.
- `Player.setTargetSize(px_w, px_h, dpi)` / `clearTargetSize` / `aspect()`, with
  `src_w` / `src_h` / `tw` / `th`: source size and texture size are now separate.
- `win32.window.freeW` - the free half of `utf8ToW` (slice length excludes the
  terminator, the allocation is `len + 1`).

### Changed

- The libmpv video texture is created at the size the UI actually draws at, not at
  the source size. `setTargetSize` quantises to 8 px with a 5% dead band, never
  scales above the source, and the default scaler is `spline36` with
  `correct-downscaling = yes`. A 1080p source drawn into a ~1100x619 box is no
  longer downscaled twice (mpv into the texture, then the UI again) and reads sharp.
- `net`: `toW` results are freed symmetrically, body and `set_cookie` come back at
  their exact length, and the request header list no longer leaks.
- `window.create` frees the class name and caption it converted.
- The title drawn by the self-drawn title bar and the one passed to Windows both come
  from `cfg.title` instead of a hard-coded `zfly`.
- `view_hook.takeover` is now documented as "the framework does not draw the title
  bar in takeover mode, yet the top `titlebar_h` still returns `HTCAPTION`".
  Building a takeover view with `win.self_draw = true` prints a one-shot warning:
  that combination leaves a dead strip, drawn nowhere and swallowing clicks.
- The comment that described the dark-theme text gamma as `2.0` now says `0.7`, which
  is what `applyTextGamma` actually applies (`2.0` cuts the stem of 13 px text).
- Docs: the takeover and title-bar rule is in README and in both troubleshooting
  files.

### Removed

- No module, file or function was removed. The only public declaration that changed
  shape is `Method`, from `enum { get, post }` to `union(enum)`; `.get` and `.post`
  still type-check and the `Request.method` field is unchanged.

### Notes

- Default Windows x86_64 ReleaseSmall build: 1,146,368 B (v0.1.2 shipped
  1,145,344 B, so +1 KB).
- Test count 259 -> 266 (`dpapi`, `netWorker`, `Method.verbString`, takeover warning).
- README claimed 0.98 MiB and 254 tests, figures that had been stale for several
  releases; both are corrected here.
## [0.1.2] - 2026-12-22

### Added

- `Scene.measureText(text, size_px, weight, max_w)` - public text measurement, so a
  consumer can size a node before building it. Same path as `scene.label`, so what
  you measure is what gets drawn.
- `vlist` variable-height rows via `offsets: ?[]const f32` (length `count + 1`,
  DIP). `range()` binary-searches the first visible row, `reveal()` aligns to real
  edges, and the spacers use the real offsets. A wrong length falls back to fixed
  height and builds everything. `row_h` is unchanged for uniform rows.
- `ViewApi.client_w` / `client_h` - current client size in pixels, available while
  the tree is being built. Use it for a viewport height instead of reading the
  solve result from the previous frame.
- WebP decoding through libwebp, behind `-Dwebp` (default on). Image hosts behind a
  CDN routinely answer with RIFF/WEBP bytes under a `.jpg` URL, and `stb_image` has
  no WebP decoder at all, so those images used to render as a grey rectangle with
  no error anywhere. Only the decoder, DSP and utility sources are compiled - no
  encoder, no SIMD variants.
- `Request.partial_ok` with `Response.truncated` - a body that arrives complete
  while the connection is never closed no longer has to be thrown away. With the
  flag set, a mid-read error after bytes have landed returns what was read and
  marks the response truncated; hitting `max_bytes` marks it as well. Off by
  default, because a truncated JPEG or WebP cannot be decoded, so image callers
  must keep treating a short body as a failure.

### Changed

- **License: AGPL-3.0-or-later → MPL-2.0**, effective with this release. Every
  copy already published up to and including v0.1.1 stays MIT — that grant is
  irrevocable and `git show v0.1.1:LICENSE` has the old text. MPL-2.0 is file-level
  copyleft: an app built on zfly may stay closed, changes to zfly's own files must
  be published, and Exhibit B is not used so downstream GPL/AGPL projects stay
  compatible.

### Notes

- `THIRD_PARTY_NOTICES.md` is now part of the package `.paths`, so the notices
  travel with the source when the package is consumed via the Zig package
  manager. It also gains a libwebp entry (BSD-3-Clause, decoder ABI 0x0209).
- The libmpv extension is documented as an optional runtime component that this
  repository never ships; it is no longer an unstated third-party dependency.
- MPL-2.0 replaces the AGPL grant that was staged for this release. The rule
  lands on zfly's own files only: a closed app built on the framework is fine,
  a closed fork of the framework is not. Commercial use was never restricted
  by either licence - what copyleft forbids is keeping changes closed.
- Default Windows x86_64 ReleaseSmall build: 4,678,144 B without WebP, 5,900,288 B
  with it (+1.17 MiB, +26%). `-Dwebp=false` reproduces the previous binary byte for
  byte, so the module leaves nothing behind when it is switched off.
- Test count 254 → 259. No public API change beyond the two additions above.

## [0.1.1] - 2026-12-19

### Added

- Malformed-input regression tests for the image decoder: forged PNG headers
  (side over 8192, pixel count over 24M, zero dimensions, 0xFFFFFFFF), a file
  truncated inside IHDR, and a 32 MB + 1 byte buffer. Each one must fail before
  any pixel memory is allocated.
- A tag-triggered release workflow: pushing `v*` builds the exe on CI and
  uploads it to the release.

### Changed

- Banned-word checks in the publish pipeline are case-insensitive, and the sync
  commit subject is checked against the same list.

### Notes

- Test count 247 → 254. No public API change.
## [0.1.0] - 2026-12-18

First release under the name **zfly**.

The framework is the continuation of a codebase published earlier under a
different name in a separate repository. That repository's commit history and
issue tracker are not migrated; this changelog starts fresh at 0.1.0.

### Added

- Native Win32 + Direct3D 11 UI renderer in one statically linked exe — no
  WebView, no runtime to install, no third-party DLLs to ship.
- Retained widget views layered over an immediate-mode scene: layout, solve and
  draw are separate phases, so a frame can be patched without re-solving.
- Dirty-rect repaint, SDF rounded corners, CJK text shaping and IME composition.
- Tray icon, taskbar progress and taskbar thumbnail buttons.
- Headless test suite: the renderer and layout engine run without a window, so
  CI needs no display.
- `tools/check-docs.ps1`: documentation gate that checks every `zig build <step>`
  mentioned in the docs actually exists, that the bilingual pairs stay
  structurally identical, and that the QUICKSTART snippet still matches
  `examples/hello/src/main.zig` byte for byte.

### Notes

- Windows 10/11 x64 only, by design. Zig 0.17.1.
- Pre-1.0: the API can change between releases, sometimes without deprecation.
  Pin a commit if you need stability.
