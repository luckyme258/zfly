# Contributing

Thanks for looking. This is a small project with a narrow target, so the fastest
way to get a change accepted is to keep it small and explain the measurement.

## Before you start

- **Zig 0.17.1.** Other versions do not build. `zig version` should print exactly
  that.
- **Windows 10/11 + a D3D11 driver.** The test suite renders offscreen through
  D3D11; there is no CPU fallback.
- Run `zig build check` before opening a pull request. It runs the tests, checks
  the link, builds ReleaseSmall and prints the binary size.

## Where the source lives

`src/`, `build.zig` and `tools/flight_report.zig` are mirrored from a private
development repository and are replaced wholesale on every sync. A pull request
that edits them will be applied by hand and the commit rewritten, so the comment
thread is where the value is — please open an issue or PR describing the change
rather than expecting the patch to merge as-is.

Everything else (`README*`, `CHANGELOG.md`, `CONTRIBUTING.md`, `.github/`,
`examples/`, `build.zig.zon`, `.gitignore`, `LICENSE`) is maintained in this
repository and is never overwritten by the mirror.

## Scope

zfly is a framework, not a toolkit for one product. Things that belong here:

- A capability any consumer could need: layout, rendering, input, text, image,
  window management, diagnostics.
- A fix for behaviour that contradicts the documented contract.

Things that do not:

- Anything specific to one site or service (auth flows, API shapes, stream
  picking, naming rules for that site's content).
- A new dependency. The whole point is that this links to `user32`, `d3d11`,
  `dwrite` and the C runtime, and nothing else.

## Style

- Comments and identifiers: Chinese is fine in comments, identifiers stay ASCII.
  Existing files mix both; match the file you are editing.
- Every non-obvious decision gets a comment explaining **why**, not what. If you
  had to measure something to decide, put the number in the comment.
- One logical change per commit.

## Tests

```sh
zig build test
```

Tests that need a window are kept out of the default run. If your change touches
the renderer, say which GPU and driver you ran it on — "it worked on my machine"
without that context cannot be reviewed.

Pass/fail is the `Build Summary` line, nothing else:

```
Build Summary: 17/17 steps succeeded; 254/254 tests passed
```

Zig's test runner talks to the build system over a `--listen` pipe and echoes
`failed command: "...\test.exe" ... --listen=-` when that pipe closes — on
Windows this shows up even for a clean run. Judge by the summary above (or run
the test binary by hand: it prints `All 254 tests passed.` and exits 0). The test
step is marked `has_side_effects` so it actually re-runs instead of reporting
`cached`.

## Reporting a bug

Include:

1. `zig version` and Windows build number.
2. GPU model and driver version.
3. The smallest view that reproduces it, or the exact steps on the demo panel.
4. Output of the run with `ZFLY_BENCH=1` (and `ZFLY_HITDUMP=1` if it is a
   click-target problem).

Numbers beat adjectives. "Startup takes 3 seconds" is a report; "startup takes
2981 ms, of which 1545 ms is PNG decode" is a bug report we can act on.

## License

By contributing you agree that your contribution is licensed under the **GNU
Affero General Public License, version 3 or later** — the same terms as
[LICENSE](LICENSE). You keep your copyright; no CLA is required.

Contributions stay under AGPL-3.0-or-later. No CLA is signed, so the maintainer
does not claim a right to relicense your work under other terms: what you
contribute stays free software for everyone, including the network-source
obligation of AGPL section 13.

Do not contribute code you did not write, or code whose licence you cannot pass
on under these terms.
