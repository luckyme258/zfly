const std = @import("std");
const app = @import("app.zig");
const win32 = @import("win32/window.zig");
const dialog = @import("win32/dialog.zig");
const tray = @import("win32/tray.zig");
const taskbar_mod = @import("win32/taskbar.zig");
const hotkey_mod = @import("win32/hotkey.zig");
const theme = @import("theme.zig");
const demo_view = @import("demo_view.zig");
const compat_legacy = @import("compat_legacy.zig");

/// HTTP 引擎是 WinHTTP（`src/net.zig`），TLS 由系统栈负责、证书跟着系统走。
/// 所以这行仍要保留：它现在拦的是 std 自带的 TLS 实现（那套要 ca_bundle + rescan），
/// 不再代表「不碰 https」。语义从「因为不用 TLS 所以关」变成「TLS 交给系统栈所以关」。
pub const std_options: std.Options = .{ .http_disable_tls = true };

/// 读一个环境变量（UTF-8 进出），没设或装不下返回空串。
fn envStr(comptime name: [:0]const u8, buf: []u8) []const u8 {
    var wbuf: [256]u16 = undefined;
    const key = std.unicode.utf8ToUtf16LeStringLiteral(name);
    const n = win32.GetEnvironmentVariableW(key, &wbuf, wbuf.len);
    if (n == 0 or n >= wbuf.len) return "";
    const m = std.unicode.utf16LeToUtf8(buf, wbuf[0..n]) catch return "";
    return buf[0..m];
}

pub fn main(init: std.process.Init) !void {
    // 兼容期第一件事：把用户设的旧前缀变量复制成 ZFLY_*，此后全仓只认 ZFLY_。
    // 必须在任何读环境变量的地方之前——App.create 就会读配置开关。
    compat_legacy.aliasLegacyToNew();
    app.noteMainEntry();
    const backing = std.heap.page_allocator;
    // 传 init.io：启动时读一次 zfly.ini（没有就全用默认值）
    const a = try app.App.create(backing, init.io);
    defer a.destroy(backing);

    // 配色验收 / 跟随系统外观：
    //   ZFLY_DEMO_THEME=light|dark   直接换框架预设板
    //   ZFLY_DEMO_FOLLOW=1           跟随系统「应用外观」（系统改深浅会自动跟）
    {
        var tbuf: [16]u8 = undefined;
        const t = envStr("ZFLY_DEMO_THEME", &tbuf);
        if (std.mem.eql(u8, t, "light")) {
            a.setDarkMode(false);
            std.debug.print("[demo] 强制浅色板\n", .{});
        } else if (std.mem.eql(u8, t, "dark")) {
            a.setDarkMode(true);
            std.debug.print("[demo] 强制暗色板\n", .{});
        }
        if (app.envOn("ZFLY_DEMO_FOLLOW")) a.followSystemTheme();
    }

    // 单实例验收：ZFLY_DEMO_SINGLE=1 时同名只允许一个实例，
    // 第二个会把第一个提到前台然后直接退出（不要建第二套窗口/交换链）。
    // 默认不开：`ZFLY_DEMO_MULTI` 的多窗口验收需要同进程两个 App，
    // 而单实例是按进程算的，两者不冲突；但连开两个进程复现问题时会互相踢。
    if (app.envOn("ZFLY_DEMO_SINGLE")) {
        if (!a.claimSingleInstance("zfly-demo")) {
            std.debug.print("[demo] 已有实例在跑，本次退出\n", .{});
            return;
        }
    }

    // 原生文件对话框验收：
    //   ZFLY_DEMO_PICK=1          弹「打开文件」（新式 IFileDialog）
    //   ZFLY_DEMO_PICK_DIR=1      弹「选目录」（FOS_PICKFOLDERS，经典 API 做不到）
    //   ZFLY_DEMO_PICK_LEGACY=1   强制走经典 comdlg32，用于对照
    // 平时不弹，免得启动就先挡一个模态框。
    const want_pick = app.envOn("ZFLY_DEMO_PICK");
    const want_dir = app.envOn("ZFLY_DEMO_PICK_DIR");
    const want_old = app.envOn("ZFLY_DEMO_PICK_LEGACY");
    if (want_pick or want_dir or want_old) {
        var pbuf: [512]u8 = undefined;
        // 可选初始路径：验收「选中后能把路径读回来」时用（不给就空着）
        var init_buf: [512]u16 = undefined;
        var init_utf8: [1024]u8 = undefined;
        var init_path: []const u8 = "";
        {
            const key = std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_DEMO_PICK_FILE");
            const n = win32.GetEnvironmentVariableW(key, &init_buf, init_buf.len);
            if (n > 0 and n < init_buf.len) {
                if (std.unicode.utf16LeToUtf8(&init_utf8, init_buf[0..n])) |ln| {
                    init_path = init_utf8[0..ln];
                } else |_| {}
            }
        }
        if (want_dir) {
            const got = a.askFile(&pbuf, .open, "zfly：选一个目录", &.{}, init_path, "", .{ .folder = true });
            std.debug.print("[demo] askFile(folder) → {s}\n", .{got orelse "(取消)"});
        } else {
            const fs = [_]dialog.Filter{
                .{ .name = "文本 (*.txt)", .pattern = "*.txt" },
                .{ .name = "所有文件", .pattern = "*.*" },
            };
            const got = a.askFile(&pbuf, .open, "zfly：打开文件", &fs, init_path, "txt", .{ .legacy = want_old, .dark = app.envOn("ZFLY_DEMO_PICK_DARK") });
            std.debug.print("[demo] askFile → {s}\n", .{got orelse "(取消)"});
        }
    }

    // 第十九批：多窗口验收页。两个 App、两套后台和交换链，共享 main 里这一个消息泵
    // （`a.run()` 会把注册表里所有 App 的变化一起画）。第二个窗错开 60px，免得完全叠住。
    var b: ?*app.App = null;
    if (app.envOn("ZFLY_DEMO_MULTI")) {
        const second = try app.App.create(backing, init.io);
        b = second;
        var r: win32.RECT = undefined;
        _ = win32.GetWindowRect(second.win.hwnd, &r);
        second.win.moveResize(r.left + 60, r.top + 60, r.right - r.left, r.bottom - r.top);
    }
    defer if (b) |s| s.destroy(backing);

    // 托盘验收：ZFLY_DEMO_TRAY=1 挂一个图标 + 三项菜单。
    // 点「切换深浅色」直接换板（和 ZFLY_DEMO_THEME 同一条路），用来证明菜单选中
    // 的事件真的回到了产品侧；「退出」走正常关窗，不是 ExitProcess。
    if (app.envOn("ZFLY_DEMO_TRAY")) {
        const items = [_]tray.Item{
            .{ .label = "显示主窗口", .cmd = 1 },
            .{ .label = "切换深浅色", .cmd = 2 },
            .{ .sep = true },
            .{ .label = "退出", .cmd = 9 },
        };
        a.setViewHook(.{ .ctx = a, .on_event = demoTrayEvent });
        const ok = a.addTray(.{ .tip = "zfly 托盘验收", .items = &items });
        std.debug.print("[demo] addTray → {}\n", .{ok});
    }

    // 任务栏进度验收：ZFLY_DEMO_TASKBAR=<0..100> 显示百分比进度；
    // ZFLY_DEMO_TASKBAR_STATE=err|paused|indet 换配色/换不定进度。
    {
        var pbuf: [8]u8 = undefined;
        const pv = envStr("ZFLY_DEMO_TASKBAR", &pbuf);
        if (pv.len > 0) {
            const pct = std.fmt.parseInt(u32, pv, 10) catch 0;
            var sbuf: [16]u8 = undefined;
            const st = envStr("ZFLY_DEMO_TASKBAR_STATE", &sbuf);
            if (std.mem.eql(u8, st, "indet")) {
                a.setTaskbarProgress(0, 0);
                a.setTaskbarProgressState(taskbar_mod.ProgressState.indeterminate);
            } else {
                a.setTaskbarProgress(pct, 100);
                if (std.mem.eql(u8, st, "err")) {
                    a.setTaskbarProgressState(taskbar_mod.ProgressState.error_red);
                } else if (std.mem.eql(u8, st, "paused")) {
                    a.setTaskbarProgressState(taskbar_mod.ProgressState.paused);
                }
            }
            std.debug.print("[demo] 任务栏进度 {d}% 状态={s}\n", .{ pct, if (st.len > 0) st else "normal" });
        }
    }

    // 全局热键验收：ZFLY_DEMO_HOTKEY=1 登记 Ctrl+Alt+F9，命中就换一次深浅色
    if (app.envOn("ZFLY_DEMO_HOTKEY")) {
        a.setViewHook(.{ .ctx = a, .on_event = demoTrayEvent });
        const ok = a.registerHotkey(77, hotkey_mod.MOD_CONTROL | hotkey_mod.MOD_ALT, 0x78);
        std.debug.print("[demo] registerHotkey(Ctrl+Alt+F9) → {}\n", .{ok});
    }

    // demo 视图：`ZFLY_DEMO_GRID` 这类验收页由 `demo_view.Demo` 整树接管。
    // 这是「demo 是框架第一个外部消费方」的落地——框架侧不再需要认识这些页。
    // 注意 `setViewHook` 是整体替换、一个 hook 只有一个 ctx：和 TRAY / HOTKEY
    // 同时开时 demo 在这里后装，会盖掉它们的事件回调（验收时分开开）。
    //
    // 逐页拆迁完成后，`app.zig` 里那套老页实现已经删干净，`ZFLY_DEMO_LEGACY`
    // 回退闸也一起撤了——现在只有一条线：页归 demo 画，框架只剩默认视图。
    var demo = demo_view.Demo.init(a);
    if (demo.active()) a.setViewHook(demo.hook());

    try a.run();
}

/// 托盘验收的回调：把事件打出来，并真的动一下界面（否则看不出"事件到了"）。
fn demoTrayEvent(ctx: ?*anyopaque, api: *app.App.ViewApi, ev: *const app.App.Event) bool {
    switch (ev.*) {
        .tray => |t| {
            switch (t) {
                .click => std.debug.print("[demo] tray：左键（框架默认已把窗口提到前台）\n", .{}),
                .command => |cmd| {
                    const a: *app.App = @ptrCast(@alignCast(ctx.?));
                    std.debug.print("[demo] tray：菜单 cmd={d}\n", .{cmd});
                    switch (cmd) {
                        2 => {
                            const now_dark = theme.isDark(a.cfg.theme);
                            a.setDarkMode(!now_dark);
                        },
                        9 => a.win.close(),
                        else => {},
                    }
                    api.requestFrame();
                },
                .menu_closed => std.debug.print("[demo] tray：菜单收起（没选）\n", .{}),
                .balloon_click => std.debug.print("[demo] tray：气泡被点了\n", .{}),
            }
            // 托盘事件一律认领：默认的"把窗口提到前台"由上面自己决定要不要做
            return true;
        },
        .hotkey => |id| {
            const a: *app.App = @ptrCast(@alignCast(ctx.?));
            std.debug.print("[demo] 热键 id={d} → 切换深浅色\n", .{id});
            a.setDarkMode(!theme.isDark(a.cfg.theme));
            api.requestFrame();
            return true;
        },
        else => return false,
    }
}
