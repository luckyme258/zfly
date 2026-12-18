//! IME（输入法）接入：只管"组合串"这一层，候选列表交给输入法自己画。
//!
//! 和 clipboard 一样，这里**不 import window.zig**（那边拖着 dx.zig，会毁掉单独测试，
//! 见踩坑 58）。HWND / POINT 都在本地写一行别名。
//!
//! 坐标这件事有个坑：`ImmSetCompositionWindow` 要**客户区**坐标，
//! `ImmSetCandidateWindow` 按文档要**屏幕**坐标。两套都由调用方算好传进来，
//! 不在这里猜——因为实测才是唯一的判据（见 README M6（四））。

const std = @import("std");
const clipboard = @import("clipboard.zig");

pub const HWND = ?*anyopaque;
pub const HIMC = ?*anyopaque;

pub const POINT = extern struct { x: i32, y: i32 };

pub const WM_IME_SETCONTEXT: u32 = 0x0281;
pub const WM_IME_STARTCOMPOSITION: u32 = 0x010D;
pub const WM_IME_ENDCOMPOSITION: u32 = 0x010E;
pub const WM_IME_COMPOSITION: u32 = 0x010F;
pub const WM_IME_CHAR: u32 = 0x0286;

/// SETCONTEXT 里"让系统自己画组合串"这一位，必须清掉，否则会和我们自绘的叠一层
pub const ISC_SHOWUICOMPOSITIONWINDOW: usize = 0x80000000;

pub const GCS_COMPSTR: u32 = 0x0008;
pub const GCS_RESULTSTR: u32 = 0x0800;

pub const CFS_POINT: u32 = 0x0002;
pub const CFS_CANDIDATEPOS: u32 = 0x0040;

pub const NI_COMPOSITIONSTR: u32 = 0x0015;
pub const CPS_CANCEL: u32 = 0x0004;

/// 一次组合串的 UTF-8 上限：20 个拼音字母 × 4 字节也远用不到
pub const max_comp = 256;

pub const COMPOSITIONFORM = extern struct {
    dwStyle: u32,
    // POINT ptCurrentPos
    x: i32,
    y: i32,
    // RECT rcArea
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
};

pub const CANDIDATEFORM = extern struct {
    dwIndex: u32,
    dwStyle: u32,
    x: i32,
    y: i32,
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
};

extern "imm32" fn ImmGetContext(hwnd: HWND) callconv(.winapi) HIMC;
extern "imm32" fn ImmReleaseContext(hwnd: HWND, himc: HIMC) callconv(.winapi) i32;
extern "imm32" fn ImmGetCompositionStringW(himc: HIMC, index: u32, buf: ?*anyopaque, bytes: u32) callconv(.winapi) i32;
extern "imm32" fn ImmSetCompositionWindow(himc: HIMC, form: *const COMPOSITIONFORM) callconv(.winapi) i32;
extern "imm32" fn ImmSetCandidateWindow(himc: HIMC, form: *const CANDIDATEFORM) callconv(.winapi) i32;
extern "imm32" fn ImmNotifyIME(himc: HIMC, action: u32, index: u32, value: u32) callconv(.winapi) i32;
extern "imm32" fn ImmAssociateContext(hwnd: HWND, himc: HIMC) callconv(.winapi) HIMC;
extern "imm32" fn ImmGetCandidateListW(himc: HIMC, index: u32, list: ?*anyopaque, bytes: u32) callconv(.winapi) u32;

/// 读一段组合串（`kind` = GCS_COMPSTR / GCS_RESULTSTR），写进 out，返回 UTF-8 字节数。
/// 没有内容 / 拿不到上下文都返回 0。
pub fn compString(hwnd: HWND, kind: u32, out: []u8) usize {
    const himc = ImmGetContext(hwnd) orelse return 0;
    defer _ = ImmReleaseContext(hwnd, himc);
    // 先问字节数，再按需要取
    const bytes = ImmGetCompositionStringW(himc, kind, null, 0);
    if (bytes <= 0) return 0;
    var units: [max_comp]u16 = undefined;
    var n: usize = @as(usize, @intCast(bytes)) / 2;
    if (n > units.len) n = units.len;
    const got = ImmGetCompositionStringW(himc, kind, @ptrCast(&units), @intCast(n * 2));
    if (got <= 0) return 0;
    const got_n: usize = @as(usize, @intCast(got)) / 2;
    return clipboard.utf16ToUtf8(units[0..@min(got_n, units.len)], out);
}

/// 告诉输入法"组合串和候选窗该贴在哪"。
/// client 是客户区坐标（给 COMPOSITIONFORM），screen 是屏幕坐标（给 CANDIDATEFORM）。
pub fn place(hwnd: HWND, client_x: i32, client_y: i32, screen_x: i32, screen_y: i32) bool {
    const himc = ImmGetContext(hwnd) orelse return false;
    defer _ = ImmReleaseContext(hwnd, himc);
    const cf = COMPOSITIONFORM{
        .dwStyle = CFS_POINT,
        .x = client_x,
        .y = client_y,
        .left = 0,
        .top = 0,
        .right = 0,
        .bottom = 0,
    };
    const ok_comp = ImmSetCompositionWindow(himc, &cf) != 0;
    const cand = CANDIDATEFORM{
        .dwIndex = 0,
        .dwStyle = CFS_CANDIDATEPOS,
        .x = screen_x,
        .y = screen_y,
        .left = 0,
        .top = 0,
        .right = 0,
        .bottom = 0,
    };
    _ = ImmSetCandidateWindow(himc, &cand);
    return ok_comp;
}

/// 取消当前组合（点击别处、失焦时用）。已上屏的字不动。
pub fn cancel(hwnd: HWND) bool {
    const himc = ImmGetContext(hwnd) orelse return false;
    defer _ = ImmReleaseContext(hwnd, himc);
    return ImmNotifyIME(himc, NI_COMPOSITIONSTR, CPS_CANCEL, 0) != 0;
}

// ---- 第二十三批：候选列表 + 自写输入法（解除系统 IME 关联）----

/// 候选列表头（IMM32 `CANDIDATELIST`）：后面紧跟 dwCount 个 UTF-16 偏移 + 字符串池
pub const CANDIDATELIST = extern struct {
    dwSize: u32,
    dwStyle: u32,
    dwCount: u32,
    dwSelection: u32,
    dwPageStart: u32,
    dwPageSize: u32,
};

pub const max_cand = 32;

/// 解析后的候选视图：offsets 是相对 blob 起点的字节偏移，字符串是 UTF-16LE
pub const Candidates = struct {
    count: usize,
    selection: usize,
    page_start: usize,
    page_size: usize,
    offs: [max_cand]usize = undefined,

    /// 第 i 个候选项的 UTF-16 起始字节偏移
    pub fn off(self: *const Candidates, i: usize) usize {
        return self.offs[i];
    }

    /// 当前页有几个（末尾页可能不满 dwPageSize）
    pub fn pageLen(self: *const Candidates) usize {
        if (self.count == 0) return 0;
        const rest = self.count - self.page_start;
        return @min(rest, if (self.page_size == 0) self.count else self.page_size);
    }
};

/// 纯解析：给一段 CANDIDATELIST blob（UTF-16 字符串），算出各候选的偏移。
/// 拆出来是为了能单测——cur 机器上没输入法在组合时，拿不到真 blob。
pub fn parseCandidates(blob: []const u8) ?Candidates {
    if (blob.len < @sizeOf(CANDIDATELIST)) return null;
    // 不 cast 指针：blob 的基址不保证 4 字节对齐（App 里的 out 是 [N]u8）
    const count: usize = std.mem.readInt(u32, blob[8..12], .little);
    if (count > max_cand) return null;
    const table_start = @sizeOf(CANDIDATELIST);
    const table_end = table_start + count * 4;
    if (blob.len < table_end) return null;
    var c = Candidates{
        .count = count,
        .selection = @intCast(std.mem.readInt(u32, blob[12..16], .little)),
        .page_start = @intCast(std.mem.readInt(u32, blob[16..20], .little)),
        .page_size = @intCast(std.mem.readInt(u32, blob[20..24], .little)),
    };
    for (0..count) |i| {
        const off = std.mem.readInt(u32, blob[table_start + i * 4 ..][0..4], .little);
        if (off >= blob.len) return null;
        c.offs[i] = @intCast(off);
    }
    return c;
}

/// 读一次候选列表（组合态里才有内容）。返回的是原始 blob 写进 out 的字节数，
/// 调用方再 `parseCandidates(out[0..n])`；拿不到上下文 / 没候选都返回 0。
pub fn candidatesRaw(hwnd: HWND, out: []u8) usize {
    const himc = ImmGetContext(hwnd) orelse return 0;
    defer _ = ImmReleaseContext(hwnd, himc);
    const n = ImmGetCandidateListW(himc, 0, null, 0);
    if (n == 0 or n > out.len) return 0;
    const got = ImmGetCandidateListW(himc, 0, @ptrCast(out.ptr), n);
    return @intCast(got);
}

/// 把候选 blob 里第 i 个 UTF-16 串转成 UTF-8（截到 out 的长度），返回字节数。
pub fn candString(blob: []const u8, c: *const Candidates, i: usize, out: []u8) usize {
    if (i >= c.count) return 0;
    const start = c.offs[i];
    // 下一个候选的起点就是本串的终点；最后一个走 blob 末尾
    const end = if (i + 1 < c.count) c.offs[i + 1] else blob.len;
    if (start >= end or end > blob.len) return 0;
    // 逐个读 u16（不自作主张把 u8 片转成 u16 片：基址对齐不保证）
    var units: [max_comp]u16 = undefined;
    var n: usize = 0;
    var p = start;
    while (p + 1 < end and n < units.len) : (p += 2) {
        const u = std.mem.readInt(u16, blob[p..][0..2], .little);
        if (u == 0) break;
        units[n] = u;
        n += 1;
    }
    return clipboard.utf16ToUtf8(units[0..n], out);
}

/// 解除系统输入法关联（自写输入法模式）：返回原来的 HIMC，窗口销毁时要还回去。
pub fn detachIme(hwnd: HWND) HIMC {
    return ImmAssociateContext(hwnd, null);
}

/// 还回系统输入法关联（传 null = 保持解除状态）
pub fn attachIme(hwnd: HWND, himc: HIMC) void {
    _ = ImmAssociateContext(hwnd, himc);
}

// ---- 组合状态机：纯逻辑，单独可测 ----
//
// 为什么要有它：IME 提交有两种写法——正规的 `GCS_RESULTSTR`，以及老式输入法
// 直接发的 `WM_IME_CHAR`（`DefWindowProc` 会把它再转成 `WM_CHAR`，那就双写了）。
// 我们要么从 RESULTSTR 拿、要么从 IME_CHAR 拿，两者**只能生效一个**。

pub const CharAction = enum { insert, swallow };

pub const State = struct {
    /// 正在组合
    composing: bool = false,
    /// 已经从 RESULTSTR 取走并插入了：下一个 WM_IME_CHAR 是重复的，要吞
    suppress: bool = false,

    pub fn start(self: *State) void {
        self.composing = true;
        self.suppress = false;
    }

    /// 提交时调用。`inserted_bytes == 0` 表示没插进去，那就别抑制——
    /// 否则"只发 WM_IME_CHAR"的输入法会一个字都进不来
    pub fn commit(self: *State, inserted_bytes: usize) void {
        self.composing = false;
        self.suppress = inserted_bytes > 0;
    }

    pub fn end(self: *State) void {
        self.composing = false;
    }

    pub fn cancel(self: *State) void {
        self.composing = false;
        self.suppress = false;
    }

    pub fn onImeChar(self: *State) CharAction {
        if (self.suppress) {
            self.suppress = false;
            return .swallow;
        }
        return .insert;
    }
};

test "未组合时 IME_CHAR 正常插入" {
    var st = State{};
    try std.testing.expectEqual(CharAction.insert, st.onImeChar());
}

test "提交后第一个 IME_CHAR 被吞，之后恢复" {
    var st = State{};
    st.start();
    st.commit(4);
    try std.testing.expectEqual(CharAction.swallow, st.onImeChar());
    try std.testing.expectEqual(CharAction.insert, st.onImeChar());
    try std.testing.expect(!st.composing);
}

test "没插进去就不抑制" {
    var st = State{};
    st.start();
    st.commit(0);
    try std.testing.expectEqual(CharAction.insert, st.onImeChar());
}

test "取消后不残留抑制位" {
    var st = State{};
    st.start();
    st.commit(3);
    st.cancel();
    try std.testing.expectEqual(CharAction.insert, st.onImeChar());
}

/// 造一段 CANDIDATELIST blob：头 24 字节 + count*4 偏移 + UTF-16LE 字符串池
fn buildCandBlob(buf: []u8, strs: []const []const u8, selection: u32) usize {
    const n = strs.len;
    const table_start = @sizeOf(CANDIDATELIST);
    std.mem.writeInt(u32, buf[0..4], 0, .little); // dwSize 占位
    std.mem.writeInt(u32, buf[4..8], 0, .little); // style
    std.mem.writeInt(u32, buf[8..12], @intCast(n), .little);
    std.mem.writeInt(u32, buf[12..16], selection, .little);
    std.mem.writeInt(u32, buf[16..20], 0, .little); // pageStart
    std.mem.writeInt(u32, buf[20..24], @intCast(n), .little); // pageSize
    var cur = table_start + n * 4;
    var wbuf: [64]u16 = undefined;
    for (strs, 0..) |t, i| {
        std.mem.writeInt(u32, buf[table_start + i * 4 ..][0..4], @intCast(cur), .little);
        const wn = std.unicode.utf8ToUtf16Le(&wbuf, t) catch unreachable;
        for (0..wn) |k| {
            std.mem.writeInt(u16, buf[cur + k * 2 ..][0..2], wbuf[k], .little);
        }
        cur += wn * 2;
    }
    return cur;
}

test "候选列表：解析头/偏移，字符串按项取出" {
    var blob: [256]u8 = undefined;
    const strs = [_][]const u8{ "a", "bb", "ccc" };
    const len = buildCandBlob(&blob, &strs, 1);
    const c = parseCandidates(blob[0..len]) orelse return error.ParseFailed;
    try std.testing.expectEqual(@as(usize, 3), c.count);
    try std.testing.expectEqual(@as(usize, 1), c.selection);
    try std.testing.expectEqual(@as(usize, 3), c.pageLen());

    var out: [32]u8 = undefined;
    const n0 = candString(blob[0..len], &c, 0, &out);
    try std.testing.expectEqualStrings("a", out[0..n0]);
    const n2 = candString(blob[0..len], &c, 2, &out);
    try std.testing.expectEqualStrings("ccc", out[0..n2]);
}

test "候选列表：count 超上限/偏移越界一律判失败" {
    var blob: [256]u8 = undefined;
    const strs = [_][]const u8{"x"};
    const len = buildCandBlob(&blob, &strs, 0);
    std.mem.writeInt(u32, blob[8..12], 999, .little);
    try std.testing.expectEqual(@as(?Candidates, null), parseCandidates(blob[0..len]));

    const len2 = buildCandBlob(&blob, &strs, 0);
    std.mem.writeInt(u32, blob[24..28], 0xFFFF, .little);
    try std.testing.expectEqual(@as(?Candidates, null), parseCandidates(blob[0..len2]));
}
