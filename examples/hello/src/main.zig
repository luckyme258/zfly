//! The smallest consumer: depend on zfly, open a window.
//!
//! These few lines are the whole integration cost — system libraries, C sources
//! and the render pipeline all come with the dependency, and `build.zig` only
//! adds three lines of its own.
//!
//! What you see is the framework's built-in demo panel. To draw your own UI:
//!
//!     app.setViewHook(.{ .takeover = myView });
//!
//! `myView` adds nodes to `api.scene` every frame; the framework handles layout,
//! clipping, diffing, the hit table, the title-bar buttons and IME. `src/app.zig`
//! in the repository root is a complete example written that way.

const std = @import("std");
const zfly = @import("zfly");

pub fn main(init: std.process.Init) !void {
    const backing = std.heap.page_allocator;
    const app = try zfly.App.create(backing, init.io);
    defer app.destroy(backing);
    try app.run();
}
