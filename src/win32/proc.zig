//! 子进程 + Job Object（拉外部播放器用）
//!
//! 为什么不是 `std.process.spawn`：0.17 的 spawn 拿不到「先挂起、再塞进 Job、最后放行」
//! 这个顺序，而 mpv 一旦在 assign 之前跑起来，家长此刻死掉孩子就逃逸成孤儿。
//! 这里走 CreateProcessW 原语，把竞态从根上灭掉。
//!
//! 四条踩过的坑，改代码前先看：
//!   1) `lpApplicationName` 必须是**裸路径**。带引号 → err=123 ERROR_INVALID_NAME。
//!      只有 `lpCommandLine` 里的 argv 才需要引号。
//!   2) `CREATE_BREAKAWAY_FROM_JOB` 可能被外层 Job 策略拒（err=1223 ERROR_CANCELED，
//!      或 5 ERROR_ACCESS_DENIED——任务计划程序 `/ru ... /it` 实测回 5），此时必须
//!      **去掉它重试**，否则整个派生失败。#17：判据不枚举错误码，任何失败都退一次。
//!   3) Job 的 LimitInfo 结构体布局必须与 winnt.h 逐字一致（64/144 字节），
//!      偏一个字段位 `SetInformationJobObject` 就静默失败。见下方 comptime 断言。
//!   4) 被拉起的程序对未知选项未必宽容（mpv 是直接 fatal 退出），这层只管派生，
//!      选项对不对由调用方负责。

const std = @import("std");

pub const HANDLE = ?*anyopaque;

extern "kernel32" fn CreateJobObjectW(lpJobAttributes: ?*anyopaque, lpName: ?[*:0]const u16) callconv(.winapi) HANDLE;
extern "kernel32" fn SetInformationJobObject(hJob: HANDLE, infoClass: u32, info: *anyopaque, len: u32) callconv(.winapi) i32;
extern "kernel32" fn AssignProcessToJobObject(hJob: HANDLE, hProcess: HANDLE) callconv(.winapi) i32;
extern "kernel32" fn IsProcessInJob(hProcess: HANDLE, hJob: HANDLE, result: *i32) callconv(.winapi) i32;
extern "kernel32" fn OpenProcess(access: u32, inherit: i32, pid: u32) callconv(.winapi) HANDLE;
extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) i32;
extern "kernel32" fn GetExitCodeProcess(h: HANDLE, code: *u32) callconv(.winapi) i32;
extern "kernel32" fn TerminateProcess(h: HANDLE, code: u32) callconv(.winapi) i32;
extern "kernel32" fn WaitForSingleObject(h: HANDLE, ms: u32) callconv(.winapi) u32;
extern "kernel32" fn CreateProcessW(
    lpApplicationName: ?[*:0]const u16,
    lpCommandLine: ?[*:0]u16,
    lpProcessAttributes: ?*anyopaque,
    lpThreadAttributes: ?*anyopaque,
    bInheritHandles: i32,
    dwCreationFlags: u32,
    lpEnvironment: ?*anyopaque,
    lpCurrentDirectory: ?[*:0]const u16,
    lpStartupInfo: *STARTUPINFO,
    lpProcessInformation: *PROCESS_INFORMATION,
) callconv(.winapi) i32;
extern "kernel32" fn ResumeThread(hThread: HANDLE) callconv(.winapi) u32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;

/// 与 winnt.h 的 STARTUPINFOW 逐字对齐（104 字节，x64）
pub const STARTUPINFO = extern struct {
    cb: u32,
    lpReserved: ?[*:0]const u16,
    lpDesktop: ?[*:0]const u16,
    lpTitle: ?[*:0]const u16,
    dwX: u32,
    dwY: u32,
    dwXSize: u32,
    dwYSize: u32,
    dwXCountChars: u32,
    dwYCountChars: u32,
    dwFillAttribute: u32,
    dwFlags: u32,
    wShowWindow: u16,
    cbReserved2: u16,
    lpReserved2: ?*anyopaque,
    hStdInput: HANDLE,
    hStdOutput: HANDLE,
    hStdError: HANDLE,
};

/// 与 winnt.h 的 PROCESS_INFORMATION 逐字对齐（24 字节，x64）
pub const PROCESS_INFORMATION = extern struct {
    hProcess: HANDLE,
    hThread: HANDLE,
    dwProcessId: u32,
    dwThreadId: u32,
};

const BasicLimitInfo = extern struct {
    PerProcessUserTimeLimit: i64,
    PerJobUserTimeLimit: i64,
    LimitFlags: u32,
    MinimumWorkingSetSize: usize,
    MaximumWorkingSetSize: usize,
    ActiveProcessLimit: u32,
    Affinity: usize,
    PriorityClass: u32,
    SchedulingClass: u32,
};
const IoCounters = extern struct {
    ReadOperationCount: u64,
    WriteOperationCount: u64,
    OtherOperationCount: u64,
    ReadTransferCount: u64,
    WriteTransferCount: u64,
    OtherTransferCount: u64,
};
const ExtendedLimitInfo = extern struct {
    BasicLimitInformation: BasicLimitInfo,
    IoInfo: IoCounters,
    ProcessMemoryLimit: usize,
    JobMemoryLimit: usize,
    PeakProcessMemoryUsed: usize,
    PeakJobMemoryUsed: usize,
};

comptime {
    // 布局偏了就静默失败，宁可在编译期红
    std.debug.assert(@sizeOf(STARTUPINFO) == 104);
    std.debug.assert(@sizeOf(PROCESS_INFORMATION) == 24);
    std.debug.assert(@sizeOf(BasicLimitInfo) == 64);
    std.debug.assert(@sizeOf(ExtendedLimitInfo) == 144);
}

pub const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: u32 = 0x0000_2000;
const JOB_OBJECT_EXTENDED_LIMIT_INFORMATION: u32 = 9;
const CREATE_SUSPENDED: u32 = 0x0000_0004;
const CREATE_BREAKAWAY_FROM_JOB: u32 = 0x0100_0000;
const CREATE_UNICODE_ENVIRONMENT: u32 = 0x0000_0400;

const WAIT_OBJECT_0: u32 = 0;
const WAIT_TIMEOUT: u32 = 258;
const STILL_ACTIVE: u32 = 259;

pub const PROCESS_SET_QUOTA: u32 = 0x0100;
pub const PROCESS_TERMINATE: u32 = 0x0001;
pub const PROCESS_QUERY_INFORMATION: u32 = 0x0400;

pub const Error = error{
    JobCreateFailed,
    JobLimitFailed,
    SpawnFailed,
    NotAttached,
};

/// 一个 Job Object：把子进程关进笼子，本进程一死（哪怕是被硬杀），成员连带死。
/// 一个播放器实例复用一个 Job 即可，不必每次播放重建。
pub const Job = struct {
    h: HANDLE,

    pub fn create() Error!Job {
        const h = CreateJobObjectW(null, null) orelse return error.JobCreateFailed;
        var info: ExtendedLimitInfo = std.mem.zeroes(ExtendedLimitInfo);
        info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (SetInformationJobObject(h, JOB_OBJECT_EXTENDED_LIMIT_INFORMATION, &info, @sizeOf(ExtendedLimitInfo)) == 0) {
            _ = CloseHandle(h);
            return error.JobLimitFailed;
        }
        return .{ .h = h };
    }

    /// 按 PID 收编（spawn 后才知道 pid 的路径用这个；更推荐 spawn 时直接挂）
    pub fn assignPid(self: Job, pid: u32) bool {
        const hp = OpenProcess(PROCESS_SET_QUOTA | PROCESS_TERMINATE | PROCESS_QUERY_INFORMATION, 0, pid) orelse return false;
        defer _ = CloseHandle(hp);
        return self.assignHandle(hp);
    }

    pub fn assignHandle(self: Job, hProcess: HANDLE) bool {
        if (AssignProcessToJobObject(self.h, hProcess) == 0) return false;
        var in_job: i32 = 0;
        if (IsProcessInJob(hProcess, self.h, &in_job) == 0) return false;
        return in_job != 0;
    }

    /// 关句柄 = 杀掉所有成员（KILL_ON_JOB_CLOSE 的语义）
    pub fn deinit(self: Job) void {
        _ = CloseHandle(self.h);
    }
};

pub const Options = struct {
    /// 工作目录（mpv 的 --log-file 相对路径以它为准），空则继承本进程
    cwd: ?[]const u8 = null,
    /// 挂进这个 Job：挂起 → assign → resume，竞态为零
    job: ?Job = null,
    /// 允许脱离外层 Job。被策略拒时自动去掉重试
    breakaway: bool = true,
};

pub const Child = struct {
    process: HANDLE,
    pid: u32,
    /// 是否成功挂进 Job（false 时只是「没进笼子」，照样能播）
    attached: bool,

    pub fn alive(self: Child) bool {
        var code: u32 = 0;
        if (GetExitCodeProcess(self.process, &code) == 0) return false;
        return code == STILL_ACTIVE;
    }

    pub fn exitCode(self: Child) ?u32 {
        var code: u32 = 0;
        if (GetExitCodeProcess(self.process, &code) == 0) return null;
        if (code == STILL_ACTIVE) return null;
        return code;
    }

    /// 等它自己退出。返回 true = 已退出
    pub fn waitMs(self: Child, ms: u32) bool {
        return WaitForSingleObject(self.process, ms) == WAIT_OBJECT_0;
    }

    /// 立即杀（Stop 的语义：不留缓冲、不等优雅退出）
    pub fn kill(self: Child) void {
        if (!self.alive()) return;
        _ = TerminateProcess(self.process, 1);
        _ = WaitForSingleObject(self.process, 500);
    }

    pub fn deinit(self: Child) void {
        _ = CloseHandle(self.process);
    }
};

/// 一条 argv 里的参数加引号。Windows 拆 argv 的规则：含空格才必须加引号，
/// 内部双引号前面加反斜杠。这里一律加引号，最省心也最不会错。
pub fn appendQuoted(alloc: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(alloc, '"');
    for (s) |ch| {
        if (ch == '"') try out.append(alloc, '\\');
        try out.append(alloc, ch);
    }
    try out.append(alloc, '"');
}

fn toUtf16Z(alloc: std.mem.Allocator, s: []const u8) ![:0]u16 {
    const buf = try alloc.alloc(u16, s.len + 1);
    const n = std.unicode.utf8ToUtf16Le(buf[0..s.len], s) catch return error.SpawnFailed;
    buf[n] = 0;
    return buf[0..n :0];
}

/// 把 argv 拼成一条 UTF-16 命令行（每个元素独立引号）
pub fn commandLine(alloc: std.mem.Allocator, argv: []const []const u8) ![:0]u16 {
    var out: std.ArrayList(u8) = .empty;
    for (argv, 0..) |a, i| {
        if (i > 0) try out.append(alloc, ' ');
        try appendQuoted(alloc, &out, a);
    }
    return toUtf16Z(alloc, out.items);
}

/// 派生一个子进程。argv[0] 当作可执行文件路径（裸路径，交给 lpApplicationName）。
///
/// 持有一个 Job 时顺序是：CreateProcessW(SUSPENDED) → Assign → ResumeThread，
/// 所以在「派生」到「收编」之间不存在窗口期。
pub fn spawn(alloc: std.mem.Allocator, argv: []const []const u8, opts: Options) Error!Child {
    if (argv.len == 0) return error.SpawnFailed;

    const cmd = commandLine(alloc, argv) catch return error.SpawnFailed;
    const app = toUtf16Z(alloc, argv[0]) catch return error.SpawnFailed;
    const cwd_z: ?[:0]u16 = if (opts.cwd) |d| (toUtf16Z(alloc, d) catch return error.SpawnFailed) else null;

    var si: STARTUPINFO = std.mem.zeroes(STARTUPINFO);
    si.cb = @sizeOf(STARTUPINFO);
    var pi: PROCESS_INFORMATION = std.mem.zeroes(PROCESS_INFORMATION);

    var flags: u32 = CREATE_SUSPENDED | CREATE_UNICODE_ENVIRONMENT;
    if (opts.breakaway) flags |= CREATE_BREAKAWAY_FROM_JOB;

    var ok = CreateProcessW(app.ptr, cmd.ptr, null, null, 0, flags, null, if (cwd_z) |c| c.ptr else null, &si, &pi);
    if (ok == 0 and opts.breakaway) {
        // BREAKAWAY 表达的是"想脱离"，不是"必须脱离"：外层 Job 拒绝时去掉这位重试一次，
        // 退化成"继承父 Job"完全可接受。判据故意不枚举错误码——同一个拒绝在不同宿主上
        // 至少见过两种：1223 ERROR_CANCELED（文档口径）、5 ERROR_ACCESS_DENIED
        // （任务计划程序 /ru ... /it 起的交互会话任务实测），启动器实现还可能回别的。
        const first = GetLastError();
        flags &= ~CREATE_BREAKAWAY_FROM_JOB;
        ok = CreateProcessW(app.ptr, cmd.ptr, null, null, 0, flags, null, if (cwd_z) |c| c.ptr else null, &si, &pi);
        if (ok != 0) {
            std.debug.print("[proc] BREAKAWAY 被拒 (err={d})，已退化为继承父 Job\n", .{first});
        }
    }
    if (ok == 0) {
        // 唯一出口留一行真错误码：不然上层分不清是 utf8→utf16、命令行拼接还是
        // CreateProcessW 回 0，三种来源长得一模一样。
        std.debug.print("[proc] CreateProcessW 失败 err={d} argv0={s}\n", .{ GetLastError(), argv[0] });
        return error.SpawnFailed;
    }

    // 顺序不能反：此刻子进程还挂在 SUSPENDED，先收编再放行，中间没有窗口期
    var attached = false;
    if (opts.job) |job| {
        attached = job.assignHandle(pi.hProcess);
        if (!attached) {
            std.debug.print("[proc] 挂进 Job 失败（pid={d}），继续放行但不设防\n", .{pi.dwProcessId});
        }
    }

    // 放行。线程句柄随后就没用了，我们要的只是「进程」
    _ = ResumeThread(pi.hThread);
    _ = CloseHandle(pi.hThread);

    return .{ .process = pi.hProcess, .pid = pi.dwProcessId, .attached = attached };
}

test "commandLine：含空格必加引号，内部引号转义" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const z = try commandLine(a, &[_][]const u8{ "mpv.exe", "--audio-file=C:\\a b\\x.m4a", "https://x/y.m4s?a=1" });
    var buf: [512]u8 = undefined;
    const n = try std.unicode.utf16LeToUtf8(&buf, z);
    const s = buf[0..n];
    try std.testing.expectEqualStrings("\"mpv.exe\" \"--audio-file=C:\\a b\\x.m4a\" \"https://x/y.m4s?a=1\"", s);
}

test "commandLine：参数里的双引号前加反斜杠" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const z = try commandLine(a, &[_][]const u8{ "a", "he said \"hi\"" });
    var buf: [512]u8 = undefined;
    const n = try std.unicode.utf16LeToUtf8(&buf, z);
    const s = buf[0..n];
    try std.testing.expectEqualStrings("\"a\" \"he said \\\"hi\\\"\"", s);
}

test "commandLine：中文标题按 UTF-16 正确编码" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const z = try commandLine(a, &[_][]const u8{ "mpv", "--title=卡卡西·带土" });
    // 标题 6 个汉字 + 中点，UTF-16 每字 1 code unit
    try std.testing.expect(z.len > "--title=".len);
    var buf: [512]u8 = undefined;
    const n = try std.unicode.utf16LeToUtf8(&buf, z);
    const s = buf[0..n];
    try std.testing.expectEqualStrings("\"mpv\" \"--title=卡卡西·带土\"", s);
}
