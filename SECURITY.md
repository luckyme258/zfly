# Security policy

zfly is a GUI framework: it parses untrusted input (images, JSON from the
network) and calls into a lot of `unsafe` Win32 / D3D11 surface. Memory-safety
bugs here are real bugs, and we would rather hear about them privately first.

## Reporting

Use GitHub's private reporting: **Security → Advisories → Report a vulnerability**
on this repository. If that is unavailable, open a minimal issue that says only
"security report, please contact me" plus a way to reach you, and nothing else.

Please do not attach a working exploit to a public issue.

Useful in a report:

- `zig version`, Windows build number, GPU and driver version.
- The input that triggers it (image bytes, JSON, command line) if it can be
  shared; if it cannot, say what shape it has.
- Whether it reproduces with `zig build test` (headless) or needs a window.

## In scope

- Memory corruption, out-of-bounds access, use-after-free in the renderer,
  layout, text, image and JSON paths.
- Crashes or logic bugs reachable from untrusted input: crafted PNG/JPEG,
  hostile JSON, a malicious window message.
- DLL search-order problems in the libmpv extension (`ZFLY_LIBMPV_DLL` →
  exe folder → `PATH`), and anything that lets a file next to the exe run code
  the user did not ask for.

## Out of scope

- A compromised `libmpv-2.dll` or `mpv.exe` that the user supplied themselves.
- Denial of service that is "give it a 200 MB image on a 2 GB machine" — the
  decode path has explicit limits (8192 px edge, 24 Mpx, 32 MB input) and
  rejects past them; a bypass of those limits *is* in scope.
- Anything requiring physical access, or running as a different user.

## What to expect

This is a single-maintainer project. We aim to acknowledge within a week and to
ship a fix or a mitigation note before publishing an advisory. There is no bug
bounty.
