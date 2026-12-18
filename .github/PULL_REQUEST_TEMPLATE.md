## What changed

<!-- One paragraph. Link the issue if there is one. -->

## Why

<!-- The behaviour that is wrong, or the capability that is missing. -->

## How it was measured

Paste the `Build Summary` line from `zig build check`, verbatim, as text (not a
screenshot):

```
Build Summary: ...
```

- `zig version`:
- Windows build (e.g. `10.0.22631`):
- GPU and driver (required if this touches the renderer):

## Checklist

- [ ] `zig build check` passes (tests + link self-check + ReleaseSmall + size report)
- [ ] One logical change per commit
- [ ] Comments explain **why**; any decision that came from a measurement carries the number
- [ ] No new dependency

## Does this touch the mirrored area?

`src/`, `build.zig` and `tools/flight_report.zig` are mirrored from the private
development repository and replaced wholesale on every sync. A PR that edits
them is applied by hand and the commit rewritten — the thread is where the value
is. Say so here if that is the case.

- [ ] No — this only touches docs, examples, `.github/`, `build.zig.zon` or config
- [ ] Yes — it edits `src/` or `build.zig` (expect a hand-applied change, not an as-is merge)
