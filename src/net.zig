//! 进程边界那一头的第一个真连接：HTTP。引擎是 **WinHTTP**，不是 `std.http.Client`。
//!
//! 为什么换（探针实测结论）：
//!   1) 证书与 TLS 栈走系统，不用 ca_bundle、不用编译期 rescan，体积零增量（链接系统 dll）；
//!   2) https 全链路在一次真实请求里跑通（HTTP 200、Range 抽验回真 `ftyp iso5`）；
//!   3) 视频直链常带非 443 端口（如 `:8082`），必须自己拆 host:port——这件事 std.http
//!      也得做，WinHTTP 只是把 TLS 那段替掉了。
//!
//! 因此 `src/main.zig` 里的 `std_options.http_disable_tls = true` **继续保留**，
//! 语义从「因为不用 TLS 所以关」变成「TLS 交给系统栈、std 的 TLS 不要编进来」。
//!
//! 明确不做（现在）：gzip。本实现**不发 Accept-Encoding**，对端对不带该头的请求回明文
//! （实测 API 与图片 CDN 都如此）。真要支持压缩再补解压，别在这儿装作支持。
//!
//! 线程模型：一个进程级 session，串行用。当前调用方（demo 面板与外部视图）都在主线程
//! 同步跑，不进帧、不并发，所以没有加锁的必要。以后要上并发再谈。

const std = @import("std");

const HINTERNET = ?*anyopaque;

extern "winhttp" fn WinHttpOpen(pwszUserAgent: ?[*:0]const u16, dwAccessType: u32, pwszProxyName: ?[*:0]const u16, pwszProxyBypass: ?[*:0]const u16, dwFlags: u32) callconv(.winapi) HINTERNET;
extern "winhttp" fn WinHttpConnect(hSession: HINTERNET, pswzServerName: [*:0]const u16, nServerPort: u16, dwReserved: u32) callconv(.winapi) HINTERNET;
extern "winhttp" fn WinHttpOpenRequest(hConnect: HINTERNET, pwszVerb: ?[*:0]const u16, pwszObjectName: ?[*:0]const u16, pwszVersion: ?[*:0]const u16, pwszReferrer: ?[*:0]const u16, ppwszAcceptTypes: ?[*]?[*:0]const u16, dwFlags: u32) callconv(.winapi) HINTERNET;
extern "winhttp" fn WinHttpSetTimeouts(hInternet: HINTERNET, resolve: i32, connect: i32, send: i32, receive: i32) callconv(.winapi) i32;
extern "winhttp" fn WinHttpSendRequest(hRequest: HINTERNET, lpszHeaders: ?[*]const u16, dwHeadersLength: u32, lpOptional: ?*anyopaque, dwOptionalLength: u32, dwTotalLength: u32, dwContext: usize) callconv(.winapi) i32;
extern "winhttp" fn WinHttpReceiveResponse(hRequest: HINTERNET, lpReserved: ?*anyopaque) callconv(.winapi) i32;
extern "winhttp" fn WinHttpQueryHeaders(hRequest: HINTERNET, dwInfoLevel: u32, pwszName: ?[*:0]const u16, lpBuffer: ?*anyopaque, lpdwBufferLength: *u32, lpdwIndex: ?*u32) callconv(.winapi) i32;
extern "winhttp" fn WinHttpReadData(hRequest: HINTERNET, lpBuffer: ?*anyopaque, dwNumberOfBytesToRead: u32, lpdwNumberOfBytesRead: *u32) callconv(.winapi) i32;
extern "winhttp" fn WinHttpSetOption(hInternet: HINTERNET, dwOption: u32, lpBuffer: ?*anyopaque, dwBufferLength: u32) callconv(.winapi) i32;
extern "winhttp" fn WinHttpCloseHandle(hInternet: HINTERNET) callconv(.winapi) void;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;

const WINHTTP_ACCESS_TYPE_DEFAULT_PROXY: u32 = 0;
const WINHTTP_FLAG_SECURE: u32 = 0x00800000;
const WINHTTP_QUERY_STATUS_CODE: u32 = 19;
const WINHTTP_QUERY_RAW_HEADERS_CRLF: u32 = 22;
const WINHTTP_QUERY_FLAG_NUMBER: u32 = 0x20000000;
const WINHTTP_OPTION_DISABLE_FEATURE: u32 = 109;
const WINHTTP_DISABLE_COOKIES: u32 = 0x00000001;

/// 带浏览器习惯的 UA：某些 CDN 对空 UA 直接 403。
pub const ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";

pub const Error = error{
    /// URL 不是 `http(s)://host[:port]/path` 形态
    BadUrl,
    /// WinHTTP 报了没进映射表的错
    WinHttpFailed,
    Timeout,
    NameNotResolved,
    ConnectionRefused,
    /// 证书 / 协议握手失败。不会因为「没 ca_bundle」而出现，那是 std 的毛病
    SecureFailure,
    /// `fetchBytes` 兼容层专用：拿到了响应但不是 200
    HttpStatus,
    /// URL / 头部里有非 UTF-8 文本（转 UTF-16 失败）
    InvalidText,
    /// `Method.custom` 里的 verb 不是全大写 ASCII（或长度超过 32）
    InvalidVerb,
    OutOfMemory,
};

/// 请求方法。常用 verb 有枚举值保证编译期检查，罕见 verb 走 `custom`。
///
/// 为什么不是封闭枚举：verb 本身是开放集合（WebDAV 的 `PROPFIND`/`MKCOL`、
/// 各家 API 的自定义动作）。`WinHttpOpenRequest` 收任意 verb，限制只在这一层，
/// 所以封闭枚举只会把"再造一份 HTTP 客户端"的成本摊给每个消费方。
pub const Method = union(enum) {
    get,
    post,
    put,
    patch,
    delete,
    head,
    options,
    /// 罕见 verb：必须是**全大写 ASCII**（允许 `-`），长度 1–32。
    /// 小写/非 ASCII/超长会被 `verbString` 拒掉——WinHTTP 对这类 verb 是静默失败，早报错好过线上猜。
    custom: []const u8,

    /// 映射成线上 verb 字符串。`custom` 非法时返回 `error.InvalidVerb`。
    pub fn verbString(self: Method) error{InvalidVerb}![]const u8 {
        return switch (self) {
            .get => "GET",
            .post => "POST",
            .put => "PUT",
            .patch => "PATCH",
            .delete => "DELETE",
            .head => "HEAD",
            .options => "OPTIONS",
            .custom => |s| blk: {
                if (s.len == 0 or s.len > 32) return error.InvalidVerb;
                for (s) |c| {
                    if (c == '-') continue;
                    if (c < 'A' or c > 'Z') return error.InvalidVerb;
                }
                break :blk s;
            },
        };
    }
};

pub const Request = struct {
    method: Method = .get,
    url: []const u8,
    /// 每条自带完整 `Name: value`（不带结尾换行也行，这里会补 `\r\n`）
    headers: []const []const u8 = &.{},
    body: ?[]const u8 = null,
    /// 读到这个上限就停（防手滑把 50MB 的 m4s 拉进内存）
    max_bytes: usize = 32 << 20,
    /// 连接建立后的读超时
    timeout_ms: u32 = 30_000,
    /// 读中断也交半截：`true` 时读到中途失败（读超时、对端 reset）不再报错，
    /// 把已经读到的字节连同 status 一起返回，并把 `Response.truncated` 置位。
    ///
    /// 适用场景：上游把 body 发完却不关连接（CDN / 反向代理后面很常见），
    /// 字节已经到齐、读却一直挂着直到超时。这种响应少几个尾部字节的 HTML 照样能解析，
    /// 直接报错等于整页作废。**二进制内容别开**：半截 JPEG/WebP 解不出来，宁可冷却后重试。
    partial_ok: bool = false,
};

pub const Response = struct {
    status: u16,
    /// 调用方 `alloc.free`
    body: []u8,
    /// 所有 `Set-Cookie` 的值（每条一行，CRLF 结尾）；空串 = 响应没带 cookie。
    /// 调用方 `alloc.free`。为什么放在这里而不是直接进 jar：
    /// net 层不该知道域名/路径规则，解析和入库留给 cookie 层。
    set_cookie: []u8 = &.{},
    /// `body` 没读完：读中断被 `Request.partial_ok` 吞掉，或撞到 `max_bytes` 上限。
    /// 为 `true` 时别把 `body` 当成完整内容——要么按半截解析，要么当失败处理。
    truncated: bool = false,
    /// `X-RateLimit-Limit`（0 = 响应没带，比如非 GitHub 站点）
    rate_limit: i64 = 0,
    /// `X-RateLimit-Remaining`：额度还剩几次
    rate_remaining: i64 = 0,
    /// `X-RateLimit-Reset`（Unix 秒）
    rate_reset: i64 = 0,
    /// `Link` 头里有没有 `rel="next"`：有就说明还能翻页。
    /// 只给布尔而不是整条 Link：翻页要的页码由调用方自己数，解析整条 URL 反而更容易错。
    has_next_page: bool = false,
};

// ---------- 底层小工具 ----------

/// 响应头里几个"每个 REST 客户端都要用"的值，零分配地攒着
const RateHint = struct {
    limit: i64 = 0,
    remaining: i64 = 0,
    reset: i64 = 0,
    has_next: bool = false,
};

/// `name: value` 这一行里取出 value（大小写不敏感）；不是这个头就 null
fn headerValue(line: []const u8, name: []const u8) ?[]const u8 {
    if (line.len <= name.len) return null;
    if (line[name.len] != ':') return null;
    if (!std.ascii.eqlIgnoreCase(line[0..name.len], name)) return null;
    return std.mem.trim(u8, line[name.len + 1 ..], " ");
}

fn parseIntOr0(s: []const u8) i64 {
    return std.fmt.parseInt(i64, s, 10) catch 0;
}

fn mapErr(code: u32) Error {
    return switch (code) {
        12002 => error.Timeout, // ERROR_WINHTTP_TIMEOUT
        12007 => error.NameNotResolved, // ERROR_WINHTTP_NAME_NOT_RESOLVED
        12029 => error.ConnectionRefused, // ERROR_WINHTTP_CANNOT_CONNECT
        12037, 12038, 12044, 12157, 12175 => error.SecureFailure, // 证书/协议/加密相关
        12152, 12156, 12167 => error.SecureFailure, // 无效服务端响应 / 重定向到非安全地址
        else => error.WinHttpFailed,
    };
}

fn toW(alloc: std.mem.Allocator, s: []const u8) error{ OutOfMemory, InvalidText }![:0]u16 {
    const buf = try alloc.alloc(u16, s.len + 1);
    const n = std.unicode.utf8ToUtf16Le(buf, s) catch {
        alloc.free(buf);
        return error.InvalidText;
    };
    buf[n] = 0;
    return buf[0..n :0];
}

/// `toW` 的对称释放：返回的 `[:0]u16` 长度**不含**结尾的 0，
/// 而真实分配是 `len + 1` 个 u16。直接 `alloc.free(w)` 会按 `len` 个元素算字节数，
/// Debug 下的 SafeAllocator 会当场报 `free of invalid memory`（ReleaseFast 只是悄悄记账错）。
fn freeW(alloc: std.mem.Allocator, w: [:0]u16) void {
    alloc.free(w.ptr[0 .. w.len + 1]);
}

const Parsed = struct {
    host: []const u8,
    port: u16,
    path: []const u8,
    secure: bool,
};

fn parseUrl(url: []const u8) Error!Parsed {
    var rest = url;
    var secure = true;
    if (std.mem.startsWith(u8, rest, "https://")) {
        rest = rest[8..];
        secure = true;
    } else if (std.mem.startsWith(u8, rest, "http://")) {
        rest = rest[7..];
        secure = false;
    } else return error.BadUrl;

    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return error.BadUrl;
    if (slash == 0) return error.BadUrl;
    const authority = rest[0..slash];
    if (authority.len == 0) return error.BadUrl;

    var host = authority;
    var port: u16 = if (secure) 443 else 80;
    // mcdn 直链会带 `:8082`，必须拆；否则 WinHttpConnect 收到 "host:port" 会直接失败
    if (std.mem.lastIndexOfScalar(u8, authority, ':')) |ci| {
        if (ci == 0) return error.BadUrl;
        host = authority[0..ci];
        port = std.fmt.parseInt(u16, authority[ci + 1 ..], 10) catch port;
    }
    if (host.len == 0) return error.BadUrl;
    return .{ .host = host, .port = port, .path = rest[slash..], .secure = secure };
}

// ---------- Session ----------

pub const Session = struct {
    alloc: std.mem.Allocator,
    h: HINTERNET,
    ua_w: [:0]u16,

    /// `initWith` 的开关。默认值与 `init` 的历史行为逐项相同，不传就是老样子。
    pub const Options = struct {
        /// 让 WinHTTP 自己维护 cookie jar（默认开）。
        ///
        /// 关掉的两个真实理由：
        ///   1) 消费方自己会写 `Cookie:` 头，jar 再把同一批 cookie 加一遍 → 服务端收到重复
        ///      cookie，有的直接 401。关掉 jar 才能"常驻一个 Session + 手写头"。
        ///   2) 这个 Session 是跨 host 共用一个句柄的，jar 也就跨 host 共用——多站点客户端
        ///      的 cookie 会串。要严格隔离就得关 jar 自己做。
        auto_cookie: bool = true,
    };

    pub fn init(alloc: std.mem.Allocator) !Session {
        return initWith(alloc, .{});
    }

    pub fn initWith(alloc: std.mem.Allocator, opts: Options) !Session {
        const ua_w = try toW(alloc, ua);
        const h = WinHttpOpen(ua_w.ptr, WINHTTP_ACCESS_TYPE_DEFAULT_PROXY, null, null, 0) orelse {
            freeW(alloc, ua_w);
            return error.WinHttpFailed;
        };
        if (!opts.auto_cookie) {
            // 失败不致命：最坏就是 jar 还开着，行为退回老样子，别把建会话搞崩
            var feat: u32 = WINHTTP_DISABLE_COOKIES;
            _ = WinHttpSetOption(h, WINHTTP_OPTION_DISABLE_FEATURE, &feat, @sizeOf(u32));
        }
        // 解析 / 连接 / 发送 用一份宽松默认，读超时按请求覆盖
        _ = WinHttpSetTimeouts(h, 15_000, 15_000, 15_000, 30_000);
        return .{ .alloc = alloc, .h = h, .ua_w = ua_w };
    }

    pub fn deinit(self: *Session) void {
        WinHttpCloseHandle(self.h);
        freeW(self.alloc, self.ua_w);
    }

    /// 一次请求，body 全量读进内存（调用方 free）。任何状态码都算成功返回，由调用方判断。
    pub fn request(self: *Session, alloc: std.mem.Allocator, req: Request) Error!Response {
        const u = try parseUrl(req.url);

        const host_w = try toW(alloc, u.host);
        defer freeW(alloc, host_w);
        const path_w = try toW(alloc, u.path);
        defer freeW(alloc, path_w);

        const conn = WinHttpConnect(self.h, host_w.ptr, u.port, 0) orelse return mapErr(GetLastError());
        defer WinHttpCloseHandle(conn);

        const verb_name = req.method.verbString() catch return error.InvalidVerb;
        const verb_w = try toW(alloc, verb_name);
        defer freeW(alloc, verb_w);

        const flags: u32 = if (u.secure) WINHTTP_FLAG_SECURE else 0;
        const hr = WinHttpOpenRequest(conn, verb_w.ptr, path_w.ptr, null, null, null, flags) orelse return mapErr(GetLastError());
        defer WinHttpCloseHandle(hr);

        _ = WinHttpSetTimeouts(hr, 15_000, 15_000, 15_000, @intCast(req.timeout_ms));

        var hdr: std.ArrayList(u8) = .empty;
        defer hdr.deinit(alloc);
        for (req.headers) |line| {
            try hdr.appendSlice(alloc, line);
            if (!std.mem.endsWith(u8, line, "\r\n")) try hdr.appendSlice(alloc, "\r\n");
        }
        const hdr_w: ?[:0]u16 = if (hdr.items.len > 0) try toW(alloc, hdr.items) else null;
        defer if (hdr_w) |h| freeW(alloc, h);

        const body_len: u32 = if (req.body) |b| @intCast(b.len) else 0;
        const body_ptr: ?*anyopaque = if (req.body) |b| @ptrCast(@constCast(b.ptr)) else null;

        if (WinHttpSendRequest(
            hr,
            if (hdr_w) |h| h.ptr else null,
            if (hdr_w) |h| @intCast(h.len) else 0,
            body_ptr,
            body_len,
            body_len,
            0,
        ) == 0) return mapErr(GetLastError());

        if (WinHttpReceiveResponse(hr, null) == 0) return mapErr(GetLastError());

        var status: u32 = 0;
        var slen: u32 = 4;
        _ = WinHttpQueryHeaders(hr, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, null, &status, &slen, null);

        // Set-Cookie：WinHTTP 不提供逐条枚举的便捷口，取原始头自己扫行。
        // 缓冲不够时 blen 会返回所需长度，再分配一次取全。
        //
        // !! 坑：`WINHTTP_QUERY_RAW_HEADERS_CRLF` 返回的是 **UTF-16LE**，
        // 一个 ASCII 字符占 2 字节（`H\0T\0T\0P\0`）。早期版本直接按字节拆
        // `\r\n`，于是 `set-cookie:` 永远匹配不上——明明响应 code=0 成功，
        // 却一条 cookie 都取不到。这里统一降成 ASCII（header 名/值都是 ASCII，
        // 非 ASCII 一律替换成 '?'，不影响 cookie 解析）。
        var rl: RateHint = .{};
        var sc: std.ArrayList(u8) = .empty;
        {
            var buf: [16 * 1024]u8 = undefined;
            var blen: u32 = buf.len;
            var idx: u32 = 0;
            const ok = WinHttpQueryHeaders(hr, WINHTTP_QUERY_RAW_HEADERS_CRLF, null, &buf, &blen, &idx);
            var raw: ?[]u8 = null;
            defer if (raw) |r| alloc.free(r);
            var src: []const u8 = &.{};
            if (ok != 0 and blen <= buf.len) {
                src = buf[0..@min(blen, buf.len)];
            } else if (blen > buf.len) {
                raw = alloc.alloc(u8, blen) catch null;
                if (raw) |r| {
                    var blen2: u32 = @intCast(r.len);
                    if (WinHttpQueryHeaders(hr, WINHTTP_QUERY_RAW_HEADERS_CRLF, null, r.ptr, &blen2, &idx) != 0) {
                        src = r[0..@min(blen2, r.len)];
                    }
                }
            }
            // UTF-16LE → ASCII（逐 u16 取低字节，避免 bytesAsSlice 的对齐陷阱）
            var text_buf: [16 * 1024]u8 = undefined;
            var n: usize = 0;
            var i: usize = 0;
            while (i + 1 < src.len and n < text_buf.len) : (i += 2) {
                const cu: u16 = @as(u16, src[i]) | (@as(u16, src[i + 1]) << 8);
                if (cu == 0) break; // UTF-16 结束符
                text_buf[n] = if (cu < 0x80) @intCast(cu) else '?';
                n += 1;
            }
            const text = text_buf[0..n];
            var lines = std.mem.splitSequence(u8, text, "\r\n");
            while (lines.next()) |line| {
                // 顺手抓三样每个 REST 客户端都要用的头（零分配，塞进固定字段）
                if (line.len > 0) {
                    if (headerValue(line, "x-ratelimit-limit")) |v| rl.limit = parseIntOr0(v);
                    if (headerValue(line, "x-ratelimit-remaining")) |v| rl.remaining = parseIntOr0(v);
                    if (headerValue(line, "x-ratelimit-reset")) |v| rl.reset = parseIntOr0(v);
                    if (headerValue(line, "link")) |v| {
                        if (std.mem.indexOf(u8, v, "rel=\"next\"") != null) rl.has_next = true;
                    }
                }

                const prefix = "set-cookie:";
                if (line.len <= prefix.len) continue;
                if (!std.ascii.eqlIgnoreCase(line[0..prefix.len], prefix)) continue;
                const v = std.mem.trim(u8, line[prefix.len..], " ");
                if (v.len == 0) continue;
                try sc.appendSlice(alloc, v);
                try sc.appendSlice(alloc, "\r\n");
            }
        }

        var out: std.ArrayList(u8) = .empty;
        var truncated = false;
        var chunk: [64 * 1024]u8 = undefined;
        while (out.items.len < req.max_bytes) {
            var read: u32 = 0;
            if (WinHttpReadData(hr, &chunk, chunk.len, &read) == 0) {
                // 半截也算数：只在调用方明确允许、且手上已经有字节时才吞掉这个错
                if (req.partial_ok and out.items.len > 0) {
                    truncated = true;
                    break;
                }
                return mapErr(GetLastError());
            }
            if (read == 0) break;
            const take = @min(read, req.max_bytes - out.items.len);
            try out.appendSlice(alloc, chunk[0..take]);
            if (take < read) truncated = true;
        }
        // 交给调用方的必须是**精确长度**的切片：ArrayList 的 `items` 容量常大于长度，
        // 直接 `alloc.free(items)` 在 Debug 的 SafeAllocator 下会报
        // `free of invalid memory`（ReleaseFast 只是静默记错账）。
        return .{
            .status = @intCast(@min(status, 65_535)),
            .body = try out.toOwnedSlice(alloc),
            .set_cookie = try sc.toOwnedSlice(alloc),
            .rate_limit = rl.limit,
            .rate_remaining = rl.remaining,
            .rate_reset = rl.reset,
            .has_next_page = rl.has_next,
            .truncated = truncated,
        };
    }
};

// ---------- 进程级 session（串行复用） ----------

var g_session: ?Session = null;

pub fn globalSession() !*Session {
    if (g_session == null) {
        g_session = try Session.init(std.heap.page_allocator);
    }
    return &g_session.?;
}

/// 兼容层：老调用点（app.zig 四处）用的就是这个。
/// `io` 保留是为了不惊动调用方；本实现不需要它。
pub fn fetchBytes(io: std.Io, alloc: std.mem.Allocator, url: []const u8) Error![]u8 {
    _ = io;
    const sess = globalSession() catch |e| return e;
    const r = try sess.request(alloc, .{ .url = url });
    if (r.set_cookie.len > 0) alloc.free(r.set_cookie);
    if (r.status != 200) {
        alloc.free(r.body);
        return error.HttpStatus;
    }
    return r.body;
}

test "Method.verbString：常用 verb 直通，custom 只收大写 ASCII" {
    const t = std.testing;
    try t.expectEqualStrings("GET", try (Method{ .get = {} }).verbString());
    try t.expectEqualStrings("POST", try (Method{ .post = {} }).verbString());
    try t.expectEqualStrings("PATCH", try (Method{ .patch = {} }).verbString());
    try t.expectEqualStrings("DELETE", try (Method{ .delete = {} }).verbString());
    // 罕见 verb 有路可走：WebDAV 与 UPnP 都靠这条，不用再来改框架
    try t.expectEqualStrings("PROPFIND", try (Method{ .custom = "PROPFIND" }).verbString());
    try t.expectEqualStrings("M-SEARCH", try (Method{ .custom = "M-SEARCH" }).verbString());
    // 非法输入必须早报错：WinHTTP 对怪 verb 是静默失败，留给线上猜最难查
    try t.expectError(error.InvalidVerb, (Method{ .custom = "delete" }).verbString());
    try t.expectError(error.InvalidVerb, (Method{ .custom = "" }).verbString());
    try t.expectError(error.InvalidVerb, (Method{ .custom = "VERYLONGVERBVERYLONGVERBVERYLONGV" }).verbString());
}
