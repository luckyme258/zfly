//! 可定制层：主题色板 / 尺寸度量 / 滚动条样式。
//!
//! 两条路径：
//! 1. 代码里改 —— `app.App.create` 之后赋 `app.cfg.theme.row = ...`，或自己传一份
//!    `theme.Config` 进去（写自己应用的人走这条）。
//! 2. 不改代码 —— 程序同目录放一个 `zfly.ini`，按 `key=value` 覆盖任意字段，
//!    启动时读一次（终端用户走这条）。
//!
//! 所有长度都是**逻辑像素**（乘 DPI scale 之后才是设备像素），颜色是 `#rrggbb` / `#rrggbbaa`。
const std = @import("std");
const compat_legacy = @import("compat_legacy.zig");

pub const Config = struct {
    theme: Theme = .{},
    metrics: Metrics = .{},
    scroll: ScrollStyle = .{},
    win: WindowCfg = .{},
    /// 窗口标题：Windows 真标题与自绘标题栏共用。产品侧覆盖它（如 `Z HUB`）。
    /// 不进 ini：标题是编译期常量，没有让用户手改的必要，也避免解析器处理字符串。
    title: []const u8 = "zfly",
};

/// 窗口层（标题栏）外观。
/// 系统 caption **不支持透明度**——DWMWA 里没有任何带 alpha 的项；
/// 这里的 alpha 只用于"自定义底色"的占位（0 = 不定制，交给系统/DWM 暗色）。
/// 真要给标题栏做半透明玻璃，得把 caption 收进客户区自己画（见 #37）。
pub const WindowCfg = struct {
    /// 自绘标题栏：把系统 caption 抹掉（WM_NCCALCSIZE），标题栏画进客户区。
    /// 关掉就回到系统标题栏（此时 tb_* 全部无效）。
    ///
    /// 和 `view_hook.takeover` 的关系要留意：接管模式下框架**不画**标题栏（`buildView` 直接 return），
    /// 但顶部 `titlebar_h` 仍按 `HTCAPTION` 命中。产品自己画标题栏就留默认 `true`；不画就必须设
    /// `false`，否则那一条会被当成"看得见界面、点不动"的死区。
    self_draw: bool = true,
    /// 自绘标题栏底色，**支持 alpha**：alpha < 1 会和窗口底色混，
    /// 这是系统 caption 给不了的那部分自由度
    tb_color: [4]f32 = .{ 0.086, 0.098, 0.125, 1 },
    /// 标题文字色
    tb_ink: [4]f32 = .{ 0.55, 0.60, 0.68, 1 },
    /// 三按钮悬停底色
    tb_hover: [4]f32 = .{ 0.20, 0.235, 0.31, 1 },
    /// 关闭按钮悬停底色（红）
    tb_close: [4]f32 = .{ 0.78, 0.22, 0.22, 1 },
    /// 自绘标题栏开启时，系统 caption 就没有意义了；这两项只在 self_draw=false 时用
    caption_dark: bool = true,
    /// 自定义标题栏底色 `#rrggbb`：仅 Win11 22H2(22621)+ 生效，失败自动退回暗色。
    /// 留空（alpha=0）表示不定制。
    caption_color: [4]f32 = .{ 0, 0, 0, 0 },
    /// 自定义标题栏文字色（同上，仅 22H2+）
    caption_text: [4]f32 = .{ 0, 0, 0, 0 },
};

/// 色板。全部 sRGB、线性插值无关（直接喂给着色器当线性值用）。
pub const Theme = struct {
    bg: [4]f32 = .{ 0.055, 0.062, 0.078, 1 }, // 近黑，暗色底
    bar: [4]f32 = .{ 0.086, 0.098, 0.125, 1 },
    card: [4]f32 = .{ 0.11, 0.125, 0.16, 1 },
    row: [4]f32 = .{ 0.13, 0.148, 0.19, 1 },
    row_hover: [4]f32 = .{ 0.20, 0.235, 0.31, 1 },
    focus: [4]f32 = .{ 0.16, 0.30, 0.45, 1 },
    accent: [4]f32 = .{ 0.35, 0.70, 0.98, 1 },
    accent_alt: [4]f32 = .{ 0.98, 0.62, 0.35, 1 },
    border: [4]f32 = .{ 0.22, 0.25, 0.32, 1 },
    ink: [4]f32 = .{ 0.87, 0.90, 0.95, 1 },
    ink_dim: [4]f32 = .{ 0.55, 0.60, 0.68, 1 },
    /// 更淡的字（占位提示）
    ink_faint: [4]f32 = .{ 0.38, 0.42, 0.50, 1 },
    /// 输入框底色 / 聚焦底色（聚焦时略亮一点，配合描边用强调色）
    input_bg: [4]f32 = .{ 0.085, 0.095, 0.12, 1 },
    input_focus: [4]f32 = .{ 0.105, 0.125, 0.17, 1 },
    /// 选区底色：压得比强调色暗，字压在上面仍然清楚
    sel_bg: [4]f32 = .{ 0.20, 0.34, 0.62, 0.92 },
};

/// 布局度量（逻辑像素）+ 字号（逻辑磅值）。
pub const Metrics = struct {
    win_w: f32 = 1100,
    win_h: f32 = 720,
    /// 窗口最小可拖尺寸（WM_GETMINMAXINFO 的 pt_min_track）。
    /// 产品形态差异很大：demo 面板要 760 宽才不挤，天气卡片 360 就够。
    min_w: f32 = 760,
    min_h: f32 = 480,
    topbar_h: f32 = 48,
    /// 自绘标题栏（客户区顶部那一条）
    titlebar_h: f32 = 40,
    tb_pad_l: f32 = 14,
    /// 每个窗口按钮的宽度（高 = titlebar_h）
    tb_btn_w: f32 = 46,
    /// 标题栏文字字号
    size_titlebar: f32 = 12,
    topbar_pad_l: f32 = 16,
    topbar_pad_r: f32 = 12,
    topbar_gap: f32 = 12,
    /// 顶栏左侧强调条的宽度
    accent_bar_w: f32 = 4,
    icon_size: f32 = 28,
    icon_big: f32 = 64,
    sidebar_w: f32 = 320,
    sidebar_gap: f32 = 10,
    list_gap: f32 = 8,
    body_pad: f32 = 16,
    body_gap: f32 = 16,
    card_pad_x: f32 = 24,
    card_pad_y: f32 = 20,
    card_gap: f32 = 14,
    card_radius: f32 = 14,
    row_h: f32 = 44,
    row_gap: f32 = 8,
    row_pad_x: f32 = 12,
    row_gap_inner: f32 = 10,
    row_radius: f32 = 10,
    /// 行左强调条宽（未聚焦 / 聚焦）
    row_bar_w: f32 = 3,
    row_bar_w_focus: f32 = 5,
    row_bar_h: f32 = 24,
    button_w: f32 = 180,
    button_h: f32 = 36,
    button_radius: f32 = 18,
    /// 单行输入框（M6）
    edit_h: f32 = 38,
    edit_pad: f32 = 12,
    edit_radius: f32 = 8,
    /// 光标竖条：宽 / 高（高比字号略大，视觉上像真光标）
    caret_w: f32 = 1.6,
    caret_h: f32 = 18,
    /// 列表视口最小高度
    view_min_h: f32 = 120,
    /// 字号
    size_title: f32 = 15,
    size_caption: f32 = 12,
    size_row: f32 = 13,
    size_card_title: f32 = 18,
    size_body: f32 = 13,
    size_button: f32 = 13,
    /// 实心面板（卡片/行/顶栏/浮层）的整体不透明度：1.0 = 全不透明。
    /// 它是"透出自己的底色"，不是"透出桌面"——后者要换呈现架构（DComp）。
    panel_opacity: f32 = 1.0,
    /// 网格卡片：卡片宽、卡片间距、页面左右留白（逻辑像素）。
    /// 框架 demo 不再用这组格子，但 `zfly.ini` 的 `metrics.*` 会照字段名读，
    /// 所以字段留着给消费方覆盖（改这几个键就算动了口径）。
    wall_card_w: f32 = 150,
    wall_gap: f32 = 18,
    wall_pad_x: f32 = 20,
    /// 大封面框尺寸（逻辑像素）。真实素材多是 16:9 横图，
    /// 这里也按 16:9 给框：cover 裁切下几乎不损失构图（3:4 竖框会裁掉一多半）。
    detail_cover_w: f32 = 430,
    detail_cover_h: f32 = 242,
    /// 字形图集边长（像素，正方形）。默认 1024×1024；
    /// 调小（如 `metrics.atlas_px = 128`）可以用现有界面直接压图集回收路径（#25）
    atlas_px: f32 = 1024,
};

/// 滚动条：宽度、最短长度、最长占比、比例权重、圆角。
pub const ScrollStyle = struct {
    /// 轨道宽（逻辑像素）
    width: f32 = 6,
    /// thumb 最短长度（逻辑像素）
    min_thumb: f32 = 24,
    /// thumb 最长长度 = 视口高 × 该比例（0.45 表示最多占视口 45%）
    max_ratio: f32 = 0.45,
    /// 长度权重：thumb = view_h × (view_h/content_h)^bias。1.0 是"比例真实"，
    /// >1 会把 thumb 压得更短（内容越多越明显）
    bias: f32 = 1.0,
    /// 圆角；0 表示自动取宽度的一半（胶囊）
    radius: f32 = 0,
    /// 轨道底色；全 0 表示不画（默认只在有 accent 的 thumb 上表现）
    track: [4]f32 = .{ 0, 0, 0, 0 },
    /// 滚轮一格滚几行
    wheel_rows: f32 = 3,
};

/// 配置文件名（新名）。0.1.x 起对外叫 zfly。
pub const ini_name = "zfly.ini";

/// 旧名，只在 0.1.x 兼容期读；0.2.0 连同 readIni 里的回落分支一起删。
/// 为什么不自动迁移：readIni 命中旧文件时，writePlacement 会写出一个只含 [Window]
/// 段的新文件，下次启动"新名优先"就把旧文件里的配色/尺寸整份遮蔽了。
/// 兼容期就地继续用旧文件，改名交给 0.2.0 做一次显式迁移。
pub const ini_legacy_name = compat_legacy.ini_legacy_name;

extern "kernel32" fn GetModuleFileNameW(hModule: ?*anyopaque, lpFilename: [*]u16, nSize: u32) callconv(.winapi) u32;

/// 当前 exe 所在目录的绝对路径（UTF-8，末尾不带分隔符）。
/// 0.17 的 std 里已经没有 `getSelfExePath` / `selfExeDirPath`，直接问 kernel32；
/// 框架本来就只面向 Windows，不值得为这一行引一层抽象。
///
/// 公开出去是因为产品侧也要"配置跟着 exe 走"：别自己再敲一遍 kernel32，
/// 更别用当前工作目录——从快捷方式/开始菜单启动时工作目录可能是 System32。
pub fn exeDirPath(allocator: std.mem.Allocator) ?[]u8 {
    var buf: [4096]u16 = undefined;
    const n = GetModuleFileNameW(null, buf[0..].ptr, @intCast(buf.len));
    if (n == 0 or n >= buf.len) return null;
    const wide = buf[0..n];
    var cut = wide.len;
    while (cut > 0 and wide[cut - 1] != '\\' and wide[cut - 1] != '/') cut -= 1;
    if (cut == 0) return null;
    return std.unicode.utf16LeToUtf8Alloc(allocator, wide[0 .. cut - 1]) catch null;
}

/// 在一个目录里按名字读 ini，读不到返回 null。
fn readIniIn(dir: std.Io.Dir, io: std.Io, allocator: std.mem.Allocator, name: []const u8) ?[]u8 {
    if (dir.readFileAlloc(io, name, allocator, .limited(256 * 1024))) |b| {
        std.debug.print("[cfg] {s}：读取成功\n", .{name});
        return b;
    } else |e| switch (e) {
        error.FileNotFound => {},
        else => std.debug.print("[cfg] {s} 读取失败: {s}\n", .{ name, @errorName(e) }),
    }
    return null;
}

/// 命中的 ini：内容 + 实际文件名。
/// 名字必须带出来——兼容期可能读的是旧名，日志再打常量名就会指错文件。
const IniHit = struct { data: []u8, name: []const u8 };

/// 按「程序目录 → 工作目录」找 ini，命中就返回内容，都没有返回 null。
/// 每个位置都是新名优先、旧名回落（兼容期）。
fn readIni(io: std.Io, allocator: std.mem.Allocator) ?IniHit {
    if (exeDirPath(allocator)) |dir_abs| {
        defer allocator.free(dir_abs);
        if (std.Io.Dir.openDirAbsolute(io, dir_abs, .{})) |dir| {
            defer dir.close(io);
            if (readIniIn(dir, io, allocator, ini_name)) |b| return .{ .data = b, .name = ini_name };
            if (readIniIn(dir, io, allocator, ini_legacy_name)) |b| {
                std.debug.print("[cfg] 命中旧名 {s}（程序目录），0.1.x 期间继续就地读写\n", .{ini_legacy_name});
                return .{ .data = b, .name = ini_legacy_name };
            }
        } else |e| {
            std.debug.print("[cfg] 打开程序目录失败（{s}），退回工作目录\n", .{@errorName(e)});
        }
    }
    if (readIniIn(std.Io.Dir.cwd(), io, allocator, ini_name)) |b| return .{ .data = b, .name = ini_name };
    if (readIniIn(std.Io.Dir.cwd(), io, allocator, ini_legacy_name)) |b| {
        std.debug.print("[cfg] 命中旧名 {s}（工作目录），0.1.x 期间继续就地读写\n", .{ini_legacy_name});
        return .{ .data = b, .name = ini_legacy_name };
    }
    std.debug.print("[cfg] 未找到 {s} / {s}（程序目录与工作目录都没有），使用默认主题\n", .{ ini_name, ini_legacy_name });
    return null;
}

/// 读 `zfly.ini`（**程序目录优先** → 当前工作目录），覆盖默认值；兼容期回落旧名。
/// 文件不存在或解析失败都静默退回默认，只在 stderr 打一行说明。
///
/// 顺序为什么反过来了：发布形态下用户是从快捷方式/开始菜单启动的，工作目录可能是
/// `C:\Windows\System32` 或任意位置，ini 放在 exe 旁边却读不到，表现是「配色和尺寸
/// 全变回默认」——这种 bug 现场根本看不出来。开发形态（`zig build run`）工作目录就是
/// 项目根，两种都能命中，所以先试 exe 目录不损失什么。
pub fn load(io: std.Io, allocator: std.mem.Allocator) Config {
    return loadInto(io, allocator, .{});
}

/// 同 `load`，但以 `base` 为起点：ini 里出现的键覆盖 `base`，没出现的保持 `base`。
/// 给产品用——产品把自己的默认值写死在源码里（`createWith(.., io, base)`），
/// 用户的 `zfly.ini` 只覆盖它想改的那几项，不再是"整份配置谁覆盖谁"。
pub fn loadInto(io: std.Io, allocator: std.mem.Allocator, base: Config) Config {
    var cfg: Config = base;
    const hit = readIni(io, allocator) orelse return cfg;
    defer allocator.free(hit.data);
    const buf = hit.data;

    var applied: usize = 0;
    var it = std.mem.splitScalar(u8, buf, '\n');
    while (it.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t\r");
        // 行尾注释（用 ; 或 // 起头没有意义，这里只认行首）
        if (line.len == 0 or line[0] == ';' or line[0] == '#') continue;
        if (line.len > 2 and line[0] == '/' and line[1] == '/') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        var val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        // 去掉值后面的行内注释：找第一个 " ;"
        if (std.mem.indexOf(u8, val, " ;")) |p| val = std.mem.trim(u8, val[0..p], " \t");
        if (key.len == 0 or val.len == 0) continue;
        if (applyKey(&cfg, key, val)) applied += 1 else std.debug.print("[cfg] 未知配置项: {s}\n", .{key});
    }
    std.debug.print("[cfg] {s}: 生效 {d} 项\n", .{ hit.name, applied });
    return cfg;
}

/// key 采用 `结构体名.字段名`（`theme.accent`、`metrics.row_h`、`scroll.max_ratio`），
/// 字段靠反射匹配，所以加字段不用再来改这里。
/// 注意 Zig 0.17 的 `@typeInfo(T).@"struct"` 只有 `field_names` / `field_types`，没有 `fields`。
fn applyKey(cfg: *Config, key: []const u8, val: []const u8) bool {
    // 窗口位置记忆的键由私有配置 API 读写，主题解析器直接忽略，不打未知项告警
    if (std.mem.startsWith(u8, key, "window.")) return true;
    if (strip(key, "theme.")) |name| {
        const c = parseColor(val) orelse return false;
        const info = @typeInfo(Theme).@"struct";
        inline for (info.field_names, info.field_types) |fname, FT| {
            _ = FT;
            if (std.mem.eql(u8, name, fname)) {
                @field(cfg.theme, fname) = c;
                return true;
            }
        }
        return false;
    }
    if (strip(key, "metrics.")) |name| {
        const v = num(val) orelse return false;
        const info = @typeInfo(Metrics).@"struct";
        inline for (info.field_names, info.field_types) |fname, FT| {
            _ = FT;
            if (std.mem.eql(u8, name, fname)) {
                @field(cfg.metrics, fname) = v;
                return true;
            }
        }
        return false;
    }
    if (strip(key, "win.")) |name| {
        const info = @typeInfo(WindowCfg).@"struct";
        inline for (info.field_names, info.field_types) |fname, FT| {
            if (std.mem.eql(u8, name, fname)) {
                if (comptime FT == bool) {
                    const v = std.mem.eql(u8, val, "true") or std.mem.eql(u8, val, "1");
                    @field(cfg.win, fname) = v;
                } else {
                    const c = parseColor(val) orelse return false;
                    @field(cfg.win, fname) = c;
                }
                return true;
            }
        }
        return false;
    }
    if (strip(key, "scroll.")) |name| {
        const info = @typeInfo(ScrollStyle).@"struct";
        inline for (info.field_names, info.field_types) |fname, FT| {
            if (std.mem.eql(u8, name, fname)) {
                if (comptime FT == f32) {
                    const v = num(val) orelse return false;
                    @field(cfg.scroll, fname) = v;
                } else {
                    const c = parseColor(val) orelse return false;
                    @field(cfg.scroll, fname) = c;
                }
                return true;
            }
        }
        return false;
    }
    return false;
}

fn strip(key: []const u8, prefix: []const u8) ?[]const u8 {
    if (key.len <= prefix.len) return null;
    if (!std.mem.eql(u8, key[0..prefix.len], prefix)) return null;
    return key[prefix.len..];
}

fn num(val: []const u8) ?f32 {
    return std.fmt.parseFloat(f32, val) catch null;
}

/// `#rrggbb` 或 `#rrggbbaa`
fn parseColor(s: []const u8) ?[4]f32 {
    if (s.len != 7 and s.len != 9) return null;
    if (s[0] != '#') return null;
    const r = hex2(s[1..3]) orelse return null;
    const g = hex2(s[3..5]) orelse return null;
    const b = hex2(s[5..7]) orelse return null;
    const a: u8 = if (s.len == 9) (hex2(s[7..9]) orelse return null) else 255;
    return .{ @as(f32, @floatFromInt(r)) / 255.0, @as(f32, @floatFromInt(g)) / 255.0, @as(f32, @floatFromInt(b)) / 255.0, @as(f32, @floatFromInt(a)) / 255.0 };
}

fn hex2(s: []const u8) ?u8 {
    const hi = hexDigit(s[0]) orelse return null;
    const lo = hexDigit(s[1]) orelse return null;
    return hi * 16 + lo;
}

fn hexDigit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

// ---- 窗口位置 / 尺寸记忆 ---------------------------------------------
// ini 里 `[Window]` 段存 x / y / w / h；启动 create 时还原，拖动结束 / 关闭时写回。
// 走 kernel32 的私有配置 API：它自己负责合并已有键（主题那批扁平 key 原样保留），
// 不用手搓文本合并。值全是整数，不涉及 ANSI/UTF-8 编码问题。

extern "kernel32" fn GetPrivateProfileIntW(
    lpAppName: [*:0]const u16,
    lpKeyName: [*:0]const u16,
    nDefault: i32,
    lpFileName: [*:0]const u16,
) callconv(.winapi) i32;

extern "kernel32" fn WritePrivateProfileStringW(
    lpAppName: [*:0]const u16,
    lpKeyName: [*:0]const u16,
    lpString: ?[*:0]const u16,
    lpFileName: [*:0]const u16,
) callconv(.winapi) i32;

extern "user32" fn GetSystemMetrics(i32) callconv(.winapi) i32;
/// 主屏工作区（扣任务栏）。定位一律以它为准，SM_CXSCREEN 会把窗口压到任务栏下面。
const SPI_GETWORKAREA: u32 = 0x0030;
extern "user32" fn SystemParametersInfoW(u32, u32, ?*anyopaque, u32) callconv(.winapi) i32;

/// 主屏工作区宽高；取不到退回整屏。x/y 偏移一并返回（多屏拼接时原点可能不是 0）。
fn workArea() [4]i32 {
    const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
    var r: Rect = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    if (SystemParametersInfoW(SPI_GETWORKAREA, 0, &r, 0) == 0) {
        r = .{ .left = 0, .top = 0, .right = GetSystemMetrics(0), .bottom = GetSystemMetrics(1) };
    }
    if (r.right <= r.left or r.bottom <= r.top) {
        r = .{ .left = 0, .top = 0, .right = GetSystemMetrics(0), .bottom = GetSystemMetrics(1) };
    }
    return .{ r.left, r.top, r.right - r.left, r.bottom - r.top };
}

const SM_CXSCREEN: i32 = 0;
const SM_CYSCREEN: i32 = 1;

const win_section = "Window";
const min_track_w: i32 = 240;
const min_track_h: i32 = 160;

/// 还原出来的初始窗口矩形。`present = false` 表示 ini 里没有有效记录，走默认位置。
pub const Placement = struct {
    x: i32 = 100,
    y: i32 = 100,
    w: i32 = 0,
    h: i32 = 0,
    present: bool = false,
};

extern "kernel32" fn GetCurrentDirectoryW(n: u32, buf: [*]u16) callconv(.winapi) u32;
extern "kernel32" fn GetFileAttributesW(name: [*:0]const u16) callconv(.winapi) u32;

const invalid_attrs: u32 = 0xFFFFFFFF;

/// `dir` 下有没有这个名字的文件（探存在用 GetFileAttributesW：不占句柄、不要 io，
/// 写盘路径那几处拿不到 std.Io 也能判断）。
fn existsIn(dir_abs: []const u8, name: []const u8, allocator: std.mem.Allocator) bool {
    const full = std.fmt.allocPrint(allocator, "{s}\\{s}", .{ dir_abs, name }) catch return false;
    defer allocator.free(full);
    const z = utf8ToPathZ(allocator, full) orelse return false;
    defer allocator.free(z);
    return GetFileAttributesW(z.ptr) != invalid_attrs;
}

/// 一个目录里已存在的名字（都没有就 null）。
fn pickExistingName(dir_abs: []const u8, allocator: std.mem.Allocator) ?[]const u8 {
    if (existsIn(dir_abs, ini_name, allocator)) return ini_name;
    if (existsIn(dir_abs, ini_legacy_name, allocator)) return ini_legacy_name;
    return null;
}

/// 热重载要盯的文件（名字 + 指纹）。与 readIni 同一套「程序目录优先 → 工作目录」：
/// 原来只 stat 工作目录，而发布形态真正读的是 exe 旁边那份——盯错文件时改 ini 不生效，
/// 日志还照样报"已开"，属于看不见的失效。
pub const IniStat = struct { name: []const u8 = "", mtime_ns: i128 = 0, size: i64 = -1 };

pub fn statActiveIni(io: std.Io, allocator: std.mem.Allocator) IniStat {
    if (exeDirPath(allocator)) |dir_abs| {
        defer allocator.free(dir_abs);
        if (pickExistingName(dir_abs, allocator)) |name| {
            if (std.Io.Dir.openDirAbsolute(io, dir_abs, .{})) |dir| {
                defer dir.close(io);
                if (dir.statFile(io, name, .{})) |st| {
                    return .{ .name = name, .mtime_ns = @intCast(st.mtime.nanoseconds), .size = @intCast(st.size) };
                } else |_| {}
            } else |_| {}
        }
    }
    inline for (.{ ini_name, ini_legacy_name }) |name| {
        if (std.Io.Dir.cwd().statFile(io, name, .{})) |st| {
            return .{ .name = name, .mtime_ns = @intCast(st.mtime.nanoseconds), .size = @intCast(st.size) };
        } else |_| {}
    }
    return .{};
}

/// 一个目录里该写哪个名字：新名在就新名，旧名在就旧名，都没有按新名建。
/// 这条规则是「读」和「写」共用的唯一口径——两边不一致就会出现
/// "读旧文件、写新文件"，然后新文件只带 [Window] 段把旧配置遮蔽掉。
fn pickIniName(dir_abs: []const u8, allocator: std.mem.Allocator) []const u8 {
    if (existsIn(dir_abs, ini_name, allocator)) return ini_name;
    if (existsIn(dir_abs, ini_legacy_name, allocator)) return ini_legacy_name;
    return ini_name;
}

/// exe 目录下的 ini 绝对路径（发布形态写这里）。
fn exeIniPath(allocator: std.mem.Allocator) ?[]u8 {
    const dir_abs = exeDirPath(allocator) orelse return null;
    defer allocator.free(dir_abs);
    return std.fmt.allocPrint(allocator, "{s}\\{s}", .{ dir_abs, pickIniName(dir_abs, allocator) }) catch null;
}

/// 当前工作目录下的 ini 绝对路径（开发形态；私有配置 API 不认相对路径，
/// 给相对文件名它会去 Windows 目录找，所以必须拼全路径）。
/// 存在哪个名字就写哪个：兼容期旧文件还在时不要另起一份新文件。
fn cwdIniPath(allocator: std.mem.Allocator) ?[]u8 {
    var buf: [4096]u16 = undefined;
    const n = GetCurrentDirectoryW(buf.len, buf[0..].ptr);
    if (n == 0 or n >= buf.len) return null;
    const cwd = std.unicode.utf16LeToUtf8Alloc(allocator, buf[0..n]) catch return null;
    defer allocator.free(cwd);
    return std.fmt.allocPrint(allocator, "{s}\\{s}", .{ cwd, pickIniName(cwd, allocator) }) catch null;
}

/// 解析 ini 路径（与 readIni 同一套「程序目录优先 → 工作目录」），一律返回绝对路径。
fn iniPathUtf8(allocator: std.mem.Allocator, io: ?std.Io) ?[]u8 {
    _ = io; // 选名靠 GetFileAttributesW，不依赖 std.Io
    if (exeDirPath(allocator)) |dir_abs| {
        defer allocator.free(dir_abs);
        // 程序目录里有任一名字的文件就用程序目录；都没有退回工作目录（与 readIni 同序）
        if (existsIn(dir_abs, ini_name, allocator) or existsIn(dir_abs, ini_legacy_name, allocator)) {
            return std.fmt.allocPrint(allocator, "{s}\\{s}", .{ dir_abs, pickIniName(dir_abs, allocator) }) catch null;
        }
    }
    return cwdIniPath(allocator);
}

fn utf8ToPathZ(allocator: std.mem.Allocator, s: []const u8) ?[:0]u16 {
    const buf = allocator.alloc(u16, s.len + 1) catch return null;
    const n = std.unicode.utf8ToUtf16Le(buf[0..s.len], s) catch {
        allocator.free(buf);
        return null;
    };
    buf[n] = 0;
    return buf[0..n :0];
}

/// 把整数格式成宽字符串写进调用方缓冲（不能返回栈上数组的切片——
/// 四次调用会复用同一块栈，四个键会都变成最后一个值）。
fn profileInto(buf: *[32:0]u16, v: i32) void {
    var b: [32]u8 = undefined;
    const txt = std.fmt.bufPrint(&b, "{d}", .{v}) catch "0";
    for (txt, 0..) |c, i| buf[i] = c;
    buf[txt.len] = 0;
}

/// 读 ini 里的窗口矩形；缺记录 / 尺寸过小 / 完全越出主屏都退回默认。
pub fn readPlacement(allocator: std.mem.Allocator, io: ?std.Io) Placement {
    const path_u8 = iniPathUtf8(allocator, io) orelse return .{};
    defer allocator.free(path_u8);
    const path = utf8ToPathZ(allocator, path_u8) orelse return .{};
    defer allocator.free(path);

    const sec = utf8ToPathZ(allocator, win_section) orelse return .{};
    defer allocator.free(sec);
    const kx = utf8ToPathZ(allocator, "window.x") orelse return .{};
    defer allocator.free(kx);
    const ky = utf8ToPathZ(allocator, "window.y") orelse return .{};
    defer allocator.free(ky);
    const kw = utf8ToPathZ(allocator, "window.w") orelse return .{};
    defer allocator.free(kw);
    const kh = utf8ToPathZ(allocator, "window.h") orelse return .{};
    defer allocator.free(kh);

    const w = GetPrivateProfileIntW(sec, kw, 0, path);
    const h = GetPrivateProfileIntW(sec, kh, 0, path);
    if (w < min_track_w or h < min_track_h) return .{};

    const x = GetPrivateProfileIntW(sec, kx, 100, path);
    const y = GetPrivateProfileIntW(sec, ky, 100, path);

    // 这里**只做尺寸的粗筛**，位置一律原样交出去。
    // 为什么不在这一层夹位置：拿到 ini 的时候还不知道窗口会落在哪块屏上，
    // 拿主屏工作区去夹会把"上次开在副屏"的窗口硬拽回主屏（多显示器下这是错的）。
    // 真正的"夹回它自己那块屏"在 `App.create` 里做（`workAreaAt` + `clampToWorkArea`）。
    var ww = w;
    var hh = h;
    if (ww > max_sane_px) ww = max_sane_px;
    if (hh > max_sane_px) hh = max_sane_px;

    return .{ .x = x, .y = y, .w = ww, .h = hh, .present = true };
}

/// 位置记忆的尺寸上限：再大就不像真实窗口了（多半是 ini 被改坏）。
const max_sane_px: i32 = 16384;

/// 把当前窗口矩形写回 ini。最大化 / 最小化不存矩形（下次还原按默认）。
/// 程序目录不可写时自动退回工作目录那份。
pub fn writePlacement(allocator: std.mem.Allocator, x: i32, y: i32, w: i32, h: i32) void {
    if (w < min_track_w or h < min_track_h) return;

    // 先试程序目录（发布形态）；写失败（只读目录）再落工作目录（开发形态）。
    if (exeIniPath(allocator)) |exe_p| {
        defer allocator.free(exe_p);
        if (writeToPath(allocator, exe_p, x, y, w, h)) return;
    }
    if (cwdIniPath(allocator)) |cwd_p| {
        defer allocator.free(cwd_p);
        _ = writeToPath(allocator, cwd_p, x, y, w, h);
    }
}

fn writeToPath(allocator: std.mem.Allocator, path_u8: []const u8, x: i32, y: i32, w: i32, h: i32) bool {
    const path = utf8ToPathZ(allocator, path_u8) orelse return false;
    defer allocator.free(path);
    const sec = utf8ToPathZ(allocator, win_section) orelse return false;
    defer allocator.free(sec);
    const kx = utf8ToPathZ(allocator, "window.x") orelse return false;
    defer allocator.free(kx);
    const ky = utf8ToPathZ(allocator, "window.y") orelse return false;
    defer allocator.free(ky);
    const kw = utf8ToPathZ(allocator, "window.w") orelse return false;
    defer allocator.free(kw);
    const kh = utf8ToPathZ(allocator, "window.h") orelse return false;
    defer allocator.free(kh);

    var vx: [32:0]u16 = undefined;
    var vy: [32:0]u16 = undefined;
    var vw: [32:0]u16 = undefined;
    var vh: [32:0]u16 = undefined;
    profileInto(&vx, x);
    profileInto(&vy, y);
    profileInto(&vw, w);
    profileInto(&vh, h);

    const ok1 = WritePrivateProfileStringW(sec, kx, &vx, path);
    const ok2 = WritePrivateProfileStringW(sec, ky, &vy, path);
    const ok3 = WritePrivateProfileStringW(sec, kw, &vw, path);
    const ok4 = WritePrivateProfileStringW(sec, kh, &vh, path);
    return ok1 != 0 and ok2 != 0 and ok3 != 0 and ok4 != 0;
}

// ---------------------------------------------------------------------------
// 两套预设色板 + 系统外观
// ---------------------------------------------------------------------------

/// 框架的默认暗色板（`Theme{}` 的默认值就是这个）。
pub fn dark() Theme {
    return .{};
}

/// 浅色板。**这不是"把暗色反一下"**：浅底上一味提对比会让描边变成深灰条，
/// 所以按亮底暗字的习惯重新给了一套（bg 近白、card 纯白、描边淡、ink 近黑）。
pub fn light() Theme {
    return .{
        .bg = .{ 0.965, 0.969, 0.976, 1 },
        .bar = .{ 0.929, 0.937, 0.949, 1 },
        .card = .{ 1, 1, 1, 1 },
        .row = .{ 0.949, 0.953, 0.961, 1 },
        .row_hover = .{ 0.898, 0.910, 0.929, 1 },
        .focus = .{ 0.78, 0.86, 0.96, 1 },
        .accent = .{ 0.10, 0.45, 0.82, 1 },
        .accent_alt = .{ 0.85, 0.42, 0.10, 1 },
        .border = .{ 0.78, 0.80, 0.84, 1 },
        .ink = .{ 0.11, 0.13, 0.16, 1 },
        .ink_dim = .{ 0.36, 0.39, 0.44, 1 },
        .ink_faint = .{ 0.55, 0.58, 0.63, 1 },
        .input_bg = .{ 0.988, 0.990, 0.996, 1 },
        .input_focus = .{ 0.973, 0.980, 0.996, 1 },
        .sel_bg = .{ 0.76, 0.86, 0.98, 0.95 },
    };
}

/// 这套配色看起来是不是暗色（判据和文字 gamma 的极性判据一致：字比底亮 = 暗色板）。
pub fn isDark(t: Theme) bool {
    const lum = struct {
        fn f(c: [4]f32) f32 {
            return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2];
        }
    }.f;
    return lum(t.ink) > lum(t.card);
}

const HKEY_CURRENT_USER: usize = @bitCast(@as(isize, -2147483647));
const RRF_RT_REG_DWORD: u32 = 0x0000_0010;

extern "advapi32" fn RegGetValueW(
    usize,
    [*:0]const u16,
    [*:0]const u16,
    u32,
    ?*u32,
    ?*anyopaque,
    *u32,
) callconv(.winapi) i32;

/// 系统的「应用外观」现在是深色吗？读
/// `HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize\AppsUseLightTheme`
/// （0 = 深色，1 = 浅色）。读不到（老系统 / 键被删）返回 null —— 调用方应当保持现状，
/// 不要拿"读不到"当"浅色"。
pub fn systemPrefersDark() ?bool {
    const sub = std.unicode.utf8ToUtf16LeStringLiteral(
        "Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
    );
    const name = std.unicode.utf8ToUtf16LeStringLiteral("AppsUseLightTheme");
    var v: u32 = 0;
    var sz: u32 = @sizeOf(u32);
    const rc = RegGetValueW(HKEY_CURRENT_USER, sub, name, RRF_RT_REG_DWORD, null, &v, &sz);
    if (rc != 0) return null;
    return v == 0;
}

test "theme：浅暗两套板的极性可判" {
    try std.testing.expect(isDark(dark()));
    try std.testing.expect(!isDark(light()));
    // 浅色板的字必须比底暗，暗色板反之；判错了两套板都会变成"灰底灰字"
    try std.testing.expect(light().ink[0] < light().card[0]);
    try std.testing.expect(dark().ink[0] > dark().card[0]);
}

test "配置叠加：ini 只盖出现的键，产品默认值留在原位" {
    // 产品在源码里写死 1184×661（照着某个 Go 版客户端量出来的数字），
    // 用户在 zfly.ini 里只改了高度 —— 宽度必须还是产品的 1184，不是框架默认 1100。
    var base: Config = .{};
    base.metrics.win_w = 1184;
    base.metrics.win_h = 661;
    base.metrics.min_w = 900;
    var cfg: Config = base;
    try std.testing.expect(applyKey(&cfg, "metrics.win_h", "700"));
    try std.testing.expectEqual(@as(f32, 1184), cfg.metrics.win_w);
    try std.testing.expectEqual(@as(f32, 700), cfg.metrics.win_h);
    try std.testing.expectEqual(@as(f32, 900), cfg.metrics.min_w);
    // 不认识的键不能静默改坏 base
    try std.testing.expect(!applyKey(&cfg, "metrics.no_such_field", "1"));
    try std.testing.expectEqual(@as(f32, 1184), cfg.metrics.win_w);
}
