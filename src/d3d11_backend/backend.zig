//! D3D11 批渲染后端
//! M0：一块 DEFAULT 顶点缓冲 + 一次 UpdateSubresource + 一次 Draw。
//! M1：DYNAMIC 顶点缓冲池（Map/Unmap 多段轮转）、SDF 圆角矩形 + 纹理 atlas 采样、
//!     持久 canvas 渲染目标 + 后缓冲回传 + scissor 脏区域重绘。
const std = @import("std");
const dx = @import("dx.zig");
const win32 = @import("../win32/window.zig");

/// `ZFLY_TEX_MIPS=<1..8>`：外部纹理的 mip 上限。缩略图页面（卡片 150px 宽、
/// 原图 1382px）用 4 级就够，设 4 能省掉四分之三的 CPU 缩图与一半显存。
/// 只在第一次建纹理时读一次环境变量，之后走缓存。
extern "kernel32" fn GetEnvironmentVariableW(name: [*:0]const u16, buf: [*]u16, size: u32) callconv(.winapi) u32;
// 探针存图用：后端没有 `std.Io`（帧内不该做堆分配/异步 IO），直接走这三个 Win32。
extern "kernel32" fn CreateFileW(path: [*:0]const u16, access: u32, share: u32, sa: ?*anyopaque, disp: u32, flags: u32, tmpl: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn WriteFile(h: *anyopaque, buf: [*]const u8, n: u32, written: *u32, ov: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(h: *anyopaque) callconv(.winapi) i32;
extern "kernel32" fn CreateDirectoryW(path: [*:0]const u16, sa: ?*anyopaque) callconv(.winapi) i32;

var g_mip_cap: u32 = 0; // 0 = 还没读过

fn mipCapFromEnv() u32 {
    if (g_mip_cap != 0) return g_mip_cap;
    g_mip_cap = 8;
    var buf: [16]u16 = undefined;
    const key = std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_TEX_MIPS");
    const n = GetEnvironmentVariableW(key, &buf, buf.len);
    if (n > 0 and n < buf.len) {
        var v: u32 = 0;
        for (buf[0..n]) |c| {
            if (c < '0' or c > '9') break;
            v = v * 10 + (c - '0');
        }
        if (v >= 1) g_mip_cap = @min(v, 8);
    }
    return g_mip_cap;
}

/// 池容量上限：`ZFLY_TEX_POOL` 可覆盖（1..max_image_textures），默认 default_image_limit。
/// 只在 init 读一次；之后产品调 setImageLimit 以产品为准。
fn poolLimitFromEnv() u16 {
    var buf: [16]u16 = undefined;
    const key = std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_TEX_POOL");
    const n = GetEnvironmentVariableW(key, &buf, buf.len);
    if (n == 0 or n >= buf.len) return default_image_limit;
    var v: u32 = 0;
    for (buf[0..n]) |c| {
        if (c < '0' or c > '9') break;
        v = v * 10 + (c - '0');
    }
    if (v == 0) return default_image_limit;
    return @intCast(std.math.clamp(v, 1, max_image_textures));
}

/// 72 字节顶点：像素坐标先算成 NDC；uv 只表示图集采样位置，corner 表示本顶点在四边形里的
/// 归一化位置（0/1）。二者必须分开——早期版本拿 uv 兼职当 corner，纯色块四角 uv 都是 0.5，
/// 片元里 local 恒为 0，SDF 永远判在内部，看起来“圆角没生效”。
///
/// M4 起多带一个 clip（像素矩形 x0,y0,x1,y1）：滚动容器要裁子树，而 D3D11 的 scissor
/// 一个 pass 只能设一个矩形，跟脏区抢同一个状态。所以裁剪下沉到 PS 里 discard，
/// 图元自己的裁剪矩形跟着顶点走，脏区 scissor 保持独立。clip = 0,0,0,0 表示不裁。
/// M5 起再加两样（合起来还是零额外 draw call、零额外图元，只在片元里多几条 ALU）：
/// - color2：垂直渐变的第二个颜色。corner.y 随顶点插值 0→1，天然就是渐变参数，
///   所以"顶栏高光、按钮上亮下暗"不用多画任何东西。
/// - border_w / border_col：描边。SDF 本来就是带符号距离，把同一张距离场再往里推
///   border_w 就是内层轮廓，两者之差就是环——一个 quad 出边框，边缘依旧是抗锯齿的。
///   border_col 用 R8G8B8A8_UNORM 装（4 字节），片元里直接当 float4 用，省 12 字节。
pub const Vertex = extern struct {
    pos: [2]f32, // NDC
    uv: [2]f32, // 0..1（图集空间；纯色块填 0.5）
    corner: [2]f32, // 0..1 四边形角参数
    ext: [2]f32, // 半宽半高（像素）
    radius: f32, // 圆角半径（像素）
    color: [4]f32, // 渐变起点（上）
    tex: f32, // >0.5 走纹理采样
    clip: [4]f32, // 像素裁剪矩形 x0,y0,x1,y1（0,0,0,0 = 不裁）
    color2: [4]f32, // 渐变终点（下）；与 color 相同 = 纯色
    border_w: f32, // 描边宽度（像素）；0 = 不描边
    border_col: u32, // 描边色，0xAARRGGBB 打包（R 在最低字节）
};

comptime {
    std.debug.assert(@sizeOf(Vertex) == 96);
}

/// [4]f32 → 0xAARRGGBB（内存字节序 R,G,B,A，正好对上 R8G8B8A8_UNORM）
pub fn packRGBA(c: [4]f32) u32 {
    const r: u32 = @intFromFloat(@round(std.math.clamp(c[0], 0, 1) * 255.0));
    const g: u32 = @intFromFloat(@round(std.math.clamp(c[1], 0, 1) * 255.0));
    const b: u32 = @intFromFloat(@round(std.math.clamp(c[2], 0, 1) * 255.0));
    const a: u32 = @intFromFloat(@round(std.math.clamp(c[3], 0, 1) * 255.0));
    return r | (g << 8) | (b << 16) | (a << 24);
}

pub const Quad = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    color: [4]f32,
    radius: f32 = 0,
    /// atlas 的 u0,v0,u1,v1；为 null 表示纯色块
    uv: ?[4]f32 = null,
    /// 像素裁剪矩形（滚动容器的视口）；null 表示不裁
    clip: ?[4]f32 = null,
    /// 垂直渐变的下端颜色；null = 纯色（等价于 color2 = color）
    color2: ?[4]f32 = null,
    /// 描边宽度（像素）+ 描边色；0 表示不描边
    border_w: f32 = 0,
    border_col: [4]f32 = .{ 0, 0, 0, 0 },
    /// 外部纹理槽位（createTextureRGBA8 返回的 TexId）；0 = 不走外部纹理
    tex: u16 = 0,
    /// 三通道覆盖率（ClearType 3x1）：图集 RGB 存的是逐通道权重，必须走 per-channel 混合。
    /// 置位后这一撮 quad 会切成独立的一段（换混合态 + 换 PS），所以别在同色字形之间乱插。
    ct: bool = false,
};

/// 外部全彩纹理槽位号：有效值 1..image_limit，0 保留给"没有外部纹理"
pub const TexId = u16;
/// 池的**物理**上限（编译期数组维度）。运行时上限 image_limit 不超过它。
/// 256 × (两个指针 + 1 字节倒计时) ≈ 4 KB，值得按最坏情况一次开够。
pub const max_image_textures: u16 = 256;
/// 运行时默认上限：卡片墙一屏 40~60 张是常态，翻页瞬间新旧两屏并存，
/// 64 只剩个位数余量（原来就是这个坑）。128 够放两屏，超了还能调。
pub const default_image_limit: u16 = 128;

const dirty_mod = @import("../dirty.zig");
/// 脏区集合（定义在 src/dirty.zig：scene 收集，这里消费）
pub const DirtySet = dirty_mod.Set;

const batch_count = 2; // 顶点缓冲池：两段轮转，避免同帧 DISCARD 同一块
/// flip 模型交换链的缓冲数量（>=2；3 段可避免 Present 等待）
const swap_buffer_count: u32 = 3;
const batch_vertices: u32 = 4096; // 单块 vbuf 容量：4096×96 ≈ 393 KB（两块共 ≈786 KB，原来是 3.1 MB）
/// 单帧图元硬上限。顶点暂存区按它分配，和 vbuf 容量解耦 —— 超了就多切几段 Draw
const max_quads: u32 = 5460;
/// `quad_tex` 的高位：这一撮 quad 是三通道覆盖率（ClearType 3x1），要走独立混合态 + ps_ct。
/// 低位仍然是原来的纹理编码（0 纯色 / 1 图集 / 2+n 外部槽）。
const ct_bit: u16 = 0x8000;

pub const Stats = struct {
    quads: u32 = 0,
    vertices: u32 = 0,
    batches: u32 = 0,
    /// 本帧脏区块数（1 = 整屏或合并后只剩一块）
    dirty_rects: u32 = 0,
    /// 本帧脏区总像素（多块时比包围盒面积诚实）
    dirty_px: i64 = 0,
    dirty_x: i32 = 0,
    dirty_y: i32 = 0,
    dirty_w: i32 = 0,
    dirty_h: i32 = 0,
    full: bool = true,
    /// 本帧从 canvas 回传到后台缓冲的字节数（局部帧只算脏区）
    copy_bytes: u64 = 0,
};

const shader_src =
    \\Texture2D atlas : register(t0);
    \\SamplerState samp : register(s0);
    \\// 外部全彩纹理：一次只能绑一张（SM5.0 不能动态索引跨槽 SRV），按批切换
    \\Texture2D img : register(t1);
    \\SamplerState imgsamp : register(s1);
    \\
    \\struct VSIn {
    \\    float2 pos : POSITION;
    \\    float2 uv  : TEXCOORD0;
    \\    float2 corner : TEXCOORD1;
    \\    float2 ext : TEXCOORD2;
    \\    float  radius : TEXCOORD3;
    \\    float4 col : COLOR0;
    \\    float  tex : TEXCOORD4;
    \\    float4 clip : TEXCOORD5;
    \\    float4 col2 : TEXCOORD6;
    \\    float  border_w : TEXCOORD7;
    \\    float4 border_col : COLOR1;
    \\};
    \\
    \\struct VSOut {
    \\    float4 pos : SV_Position;
    \\    float2 uv  : TEXCOORD0;
    \\    float2 local : TEXCOORD1;
    \\    float2 ext : TEXCOORD2;
    \\    float  radius : TEXCOORD3;
    \\    float  gy : TEXCOORD4;
    \\    float4 col : COLOR0;
    \\    float4 col2 : TEXCOORD5;
    \\    float  tex : TEXCOORD6;
    \\    float4 clip : TEXCOORD7;
    \\    float  border_w : TEXCOORD8;
    \\    float4 border_col : COLOR1;
    \\};
    \\
    \\// 作者给的色值一律是 sRGB 编码（调色板、theme 里的数字都是屏幕观感值），
    \\// 顶点着色器里转成线性，混合才在线性空间发生（这是 sRGB 后缓冲的正解）。
    \\float3 srgb2lin(float3 c)
    \\{
    \\    return c <= 0.04045f ? c / 12.92f : pow((c + 0.055f) / 1.055f, 2.4f);
    \\}
    \\
    \\VSOut vs_main(VSIn i)
    \\{
    \\    VSOut o;
    \\    o.pos = float4(i.pos, 0.0f, 1.0f);
    \\    o.uv = i.uv;
    \\    o.local = (i.corner * 2.0f - 1.0f) * i.ext;
    \\    o.ext = i.ext;
    \\    o.radius = i.radius;
    \\    // corner.y 上下两端是 0 / 1，插值出来就是天然的渐变参数（不用额外顶点属性）
    \\    o.gy = i.corner.y;
    \\    o.col = float4(srgb2lin(i.col.rgb), i.col.a);
    \\    o.col2 = float4(srgb2lin(i.col2.rgb), i.col2.a);
    \\    o.tex = i.tex;
    \\    o.clip = i.clip;
    \\    o.border_w = i.border_w;
    \\    o.border_col = float4(srgb2lin(i.border_col.rgb), i.border_col.a);
    \\    return o;
    \\}
    \\
    \\float sdRoundBox(float2 p, float2 b, float r)
    \\{
    \\    float2 q = abs(p) - b + r;
    \\    return min(max(q.x, q.y), 0.0f) + length(max(q, 0.0f)) - r;
    \\}
    \\
    \\float4 ps_main(VSOut i) : SV_Target
    \\{
    \\    // 滚动容器裁剪：scissor 每个 pass 只有一个，跟脏区冲突，所以裁剪在这里丢弃片元
    \\    if (i.clip.z > i.clip.x &&
    \\        (i.pos.x < i.clip.x || i.pos.x >= i.clip.z ||
    \\         i.pos.y < i.clip.y || i.pos.y >= i.clip.w)) discard;
    \\
    \\    float4 c = lerp(i.col, i.col2, saturate(i.gy));
    \\
    \\    // 图集采样且无圆角（字形、整张图标）自身已经带抗锯齿/透明边，再乘一层 SDF
    \\    // 覆盖率会把边缘各削掉半个像素（表现为字整体偏细发虚）。所以只对纯色块
    \\    // 和真的要做圆角的图元走 SDF，其余覆盖率恒为 1。
    \\    float cov = 1.0f;
    \\    float d = 0.0f;
    \\    if (i.tex <= 0.5f || i.radius > 0.0f) {
    \\        d = sdRoundBox(i.local, i.ext, i.radius);
    \\        cov = saturate(0.5f - d);
    \\    }
    \\    if (i.tex > 1.5f) {
    \\        c *= img.Sample(imgsamp, i.uv);
    \\    } else if (i.tex > 0.5f) {
    \\        c *= atlas.Sample(samp, i.uv);
    \\    }
    \\
    \\    if (i.tex <= 0.5f && i.border_w > 0.0f) {
    \\        // 描边：把同一张距离场再往里推 border_w，两层覆盖率之差就是环。
    \\        // 填充与描边各自带 alpha，按覆盖率合成后再输出（直通 alpha 混合下才是对的），
    \\        // 所以"只画边框、不填充"（col.a = 0）也成立。
    \\        float inner = saturate(0.5f - (d + i.border_w));
    \\        float a_fill = c.a * inner;
    \\        float a_ring = i.border_col.a * (cov - inner);
    \\        float a_all = a_fill + a_ring;
    \\        if (a_all > 1e-5f) {
    \\            c.rgb = (c.rgb * a_fill + i.border_col.rgb * a_ring) / a_all;
    \\        }
    \\        c.a = a_all;
    \\        return c;
    \\    }
    \\
    \\    c.a *= cov;
    \\    return c;
    \\}
;

fn rel(obj: ?*anyopaque) void {
    if (obj) |o| dx.releaseUnknown(o);
}

/// ClearType 3x1 的像素着色器：**双源输出**（SV_Target0 = 墨色，SV_Target1 = 三通道覆盖率）。
///
/// 为什么必须双源：我们要的是逐通道的
///     out.rgb = ink.rgb * cov.rgb + dst.rgb * (1 - cov.rgb)
/// 单通道 alpha 混合只能给出 `dst * (1 - a)`，a 是标量，横向三条子像素列压不进一个数。
/// 双源下把覆盖率当混合因子（SRC1_COLOR / INV_SRC1_COLOR），公式正好对上，
/// 而且不需要把颜色乘进去（换成 INV_SRC_COLOR 那条路只在纯白字时成立，深色字会整块不压暗）。
///
/// 只用在不透明底上：alpha 通道走 ZERO/ONE，底色的 a 一个字节都不动。
pub const shader_ct_src =
    \\Texture2D atlas : register(t0);
    \\SamplerState samp : register(s0);
    \\
    \\struct VSOut {
    \\    float4 pos : SV_Position;
    \\    float2 uv  : TEXCOORD0;
    \\    float2 local : TEXCOORD1;
    \\    float2 ext : TEXCOORD2;
    \\    float  radius : TEXCOORD3;
    \\    float  gy : TEXCOORD4;
    \\    float4 col : COLOR0;
    \\    float4 col2 : TEXCOORD5;
    \\    float  tex : TEXCOORD6;
    \\    float4 clip : TEXCOORD7;
    \\    float  border_w : TEXCOORD8;
    \\    float4 border_col : COLOR1;
    \\};
    \\
    \\struct CtOut {
    \\    float4 color : SV_Target0;
    \\    float4 mask  : SV_Target1;
    \\};
    \\
    \\CtOut ps_ct(VSOut i)
    \\{
    \\    // 滚动容器裁剪：和 ps_main 同一套规则（scissor 每 pass 只有一个，跟脏区冲突）
    \\    if (i.clip.z > i.clip.x &&
    \\        (i.pos.x < i.clip.x || i.pos.x >= i.clip.z ||
    \\         i.pos.y < i.clip.y || i.pos.y >= i.clip.w)) discard;
    \\
    \\    // 图集 RGB 就是三通道覆盖率（烘焙期已过 gamma + sRGB 编码，采样时硬件反解码）
    \\    float3 cov = atlas.Sample(samp, i.uv).rgb;
    \\    CtOut o;
    \\    o.color = float4(i.col.rgb, 1.0f);
    \\    o.mask = float4(cov, 1.0f);
    \\    return o;
    \\}
;

/// 写一个 quad 的 6 个顶点（两个三角形，顺序固定：左上、右上、左下 / 右上、右下、左下）。
/// 顶点只在这里造，渐变/描边/裁剪都靠顶点属性带下去，片元不再需要任何 per-quad 常量。
fn emitQuad(
    dst: [*]Vertex,
    l: f32,
    t: f32,
    r: f32,
    b: f32,
    uvv: [4]f32,
    texf: f32,
    c0: [4]f32,
    c1: [4]f32,
    rad: f32,
    ex: f32,
    ey: f32,
    cl: [4]f32,
    bw: f32,
    bc: u32,
) void {
    const e = [2]f32{ ex, ey };
    const c00: [2]f32 = .{ 0, 0 };
    const c10: [2]f32 = .{ 1, 0 };
    const c01: [2]f32 = .{ 0, 1 };
    const c11: [2]f32 = .{ 1, 1 };
    dst[0] = .{ .pos = .{ l, t }, .uv = .{ uvv[0], uvv[1] }, .corner = c00, .ext = e, .radius = rad, .color = c0, .tex = texf, .clip = cl, .color2 = c1, .border_w = bw, .border_col = bc };
    dst[1] = .{ .pos = .{ r, t }, .uv = .{ uvv[2], uvv[1] }, .corner = c10, .ext = e, .radius = rad, .color = c0, .tex = texf, .clip = cl, .color2 = c1, .border_w = bw, .border_col = bc };
    dst[2] = .{ .pos = .{ l, b }, .uv = .{ uvv[0], uvv[3] }, .corner = c01, .ext = e, .radius = rad, .color = c0, .tex = texf, .clip = cl, .color2 = c1, .border_w = bw, .border_col = bc };
    dst[3] = .{ .pos = .{ r, t }, .uv = .{ uvv[2], uvv[1] }, .corner = c10, .ext = e, .radius = rad, .color = c0, .tex = texf, .clip = cl, .color2 = c1, .border_w = bw, .border_col = bc };
    dst[4] = .{ .pos = .{ r, b }, .uv = .{ uvv[2], uvv[3] }, .corner = c11, .ext = e, .radius = rad, .color = c0, .tex = texf, .clip = cl, .color2 = c1, .border_w = bw, .border_col = bc };
    dst[5] = .{ .pos = .{ l, b }, .uv = .{ uvv[0], uvv[3] }, .corner = c01, .ext = e, .radius = rad, .color = c0, .tex = texf, .clip = cl, .color2 = c1, .border_w = bw, .border_col = bc };
}

fn u8of(v: f32) u8 {
    const c = std.math.clamp(v, 0.0, 1.0);
    return @intFromFloat(c * 255.0 + 0.5);
}

/// 探针 3 的统计结果（清底回读：off 必须为 0）
const ProbeStat = struct {
    total: u32 = 0,
    off: u32 = 0,
    fx: i32 = -1,
    fy: i32 = -1,
    worst_row: i32 = -1,
    worst_row_off: u32 = 0,
};

/// A/B 自检里"软差异"的上限：三通道最大差 ≤ 这个值只算噪声。
/// 同一画面连画两遍就差 3 个单位（取整/位移），所以门槛压在 8；
/// 真漏掉一块内容动辄差几十上百，不会被误分到软档里。
const cov_soft_max: i32 = 8;

pub const Backend = struct {
    device: *dx.Device,
    context: *dx.Context,
    swap: *dx.SwapChain,
    /// 建交换链用的窗口句柄。重建时还得拿它再建一遍，所以要自己留一份。
    hwnd: dx.HWND = null,
    /// 上一次 Present 的 HRESULT（0 = 成功）。诊断"画面不动"时先看这个。
    last_present_hr: dx.HRESULT = 0,
    /// 设备丢了（Present 报 DXGI_ERROR_DEVICE_REMOVED/RESET/HUNG）：
    /// 绘制已经不可能继续，调用方该调 `recreate`。
    lost: bool = false,
    /// 已经拆掉而且没重建起来：所有字段都不可用，`render` 直接空转，`deinit` 不重复拆。
    dead: bool = false,
    /// 重建次数（日志里对得上"第几次"）
    rebuilds: u32 = 0,

    // 交换链后台缓冲纹理（只用来接收 canvas 的 CopySubresourceRegion）。
    // 三个都留一份引用：flip 模型每 Present 一次，"当前缓冲"就转到下一个，
    // 长持有 GetBuffer(0) 等于永远往同一个缓冲里画，Present 轮到的却是别的 —— 那才是黑屏的根。
    back_texs: [swap_buffer_count]?*anyopaque = .{ null, null, null },
    /// 是否走上了 flip 交换链（false = 老 DISCARD 兜底，那种模型每帧内容都不保留，必须整屏拷）
    flip: bool = false,
    // 持久画布：真正被绘制的地方，Present 后内容仍然保留
    canvas: ?*anyopaque = null,
    canvas_rtv: ?*dx.RenderTargetView = null,

    vs: *dx.VertexShader,
    ps: *dx.PixelShader,
    layout: *dx.InputLayout,
    rs_scissor: *dx.RasterizerState,
    rs_no_scissor: *dx.RasterizerState,
    blend: *dx.BlendState,
    /// ClearType 3x1 的 per-channel 混合态（双源：SRC1_COLOR / INV_SRC1_COLOR）。
    /// 与 `ps_ct` 成对出现：两个都在才能画三通道字，任一缺就整体降级（`ctSupported`）。
    blend_ct: ?*dx.BlendState = null,
    ps_ct: ?*dx.PixelShader = null,
    sampler: *dx.SamplerState,
    atlas_tex: ?*anyopaque = null,
    atlas_srv: ?*dx.ShaderResourceView = null,
    /// 外部全彩纹理：线性采样 + clamp，与图集的字形采样配置分开
    image_sampler: ?*dx.SamplerState = null,
    image_tex: [max_image_textures]?*anyopaque = @splat(null),
    image_srv: [max_image_textures]?*dx.ShaderResourceView = @splat(null),
    /// 每槽的延迟释放倒计时（帧）：0 = 未排队。三缓冲下 SRV 可能还被在飞帧采样
    image_countdown: [max_image_textures]u8 = @splat(0),
    /// 池的运行时上限（1..max_image_textures）：找槽只在 [0, image_limit) 里找。
    /// 调小不会抢走在用的槽，它们照样由 tickImageReleases 正常释放。
    image_limit: u16 = default_image_limit,
    /// 外部纹理的 mip 链上限（级数，含 level0）。0 = 未设，按 `ZFLY_TEX_MIPS` 或默认 8；
    /// 缩略图（卡片 150px 宽）用不到那么深，设 4 能省掉四分之三的 CPU 缩图。
    tex_mip_cap: u32 = 0,
    /// 本帧每个 quad 的纹理编码（0 纯色 / 1 图集 / 2+n 外部第 n 槽）
    quad_tex: [max_quads]u16 = undefined,

    vbufs: [batch_count]*dx.Buffer,
    /// 常驻顶点暂存区（一次性分配，多段缓冲的唯一“源”）
    scratch: []Vertex,
    width: u32,
    height: u32,
    stats: Stats = .{},
    /// canvas 是否已经完整画过一次（false 时第一帧必须整屏渲染）
    canvas_full: bool = false,
    /// 后缓冲是否还没被完整喂过一次（新建 / resize / 整屏重画之后）
    /// 三块后缓冲每帧一起同步，内容始终一致，所以只用一份账本。
    buf_full: bool = true,
    /// 自上次呈现以来累积的脏区（三块后缓冲共用一份）
    buf_dirty: DirtySet = undefined,
    /// resize 之后还要强制整屏同步几帧。ResizeBuffers 换出来的新缓冲是黑的，
    /// 而窗口系统在拖动边框时连发几次 WM_SIZE，最后一帧容易落在"刚换完缓冲、
    /// 整屏那次还没同步进去"的空档上 —— 多补几帧整屏把空档盖掉（坑 51）。
    resync: u8 = 0,
    /// 实验开关（`ZFLY_BLIT_DIRTY=1`）：同步后缓冲时只拷本帧脏区包围盒而不是整屏。
    /// 默认关。开着的风险是 flip 模型下其余区域可能停在旧画面（见下方注释），
    /// 所以要配截图验残影，不能只看耗时。
    blit_dirty: bool = false,
    /// 实验开关（`ZFLY_PAINT_PROBE=1|2`，只对部分重绘生效）：
    ///   1 = 清底画成品红、并且一个图元都不装。整块变品红 = 清到位了；
    ///       还有旧内容露出来 = 那块根本没被清到（几何/坐标系对不上）。
    ///   2 = 正常清底 + 正常装图元，但把纹理编码全部摁成 0（只出纯色）。
    ///       残影消失 = 嫌疑在图集采样（uv/图集重排），没消失 = 嫌疑在图元本身。
    paint_probe: u32 = 0,
    /// 探针 3 用的整幅 staging（清底后回读用它，1×1 那个太慢）。首次用到才建。
    probe_stage: ?*anyopaque = null,
    /// `ZFLY_DIRTY_CHECK=1`：A/B 自检。部分重绘那帧整幅存一份（A），下一帧强制整屏重绘（B），
    /// 两张逐像素比 —— 落在 A 帧脏区外的差异就是"部分重绘漏掉的像素"，残影到底怪谁由它说话。
    cov_check: bool = false,
    cov_a: []u8 = &.{},
    cov_a_dirty: DirtySet = .{},
    cov_a_valid: bool = false,
    cov_a_frame: u32 = 0,
    /// Present 失败的报警计数（只报前几次，避免刷屏）
    warn_present: u32 = 0,
    // ---- 分段计时（ZFLY_BENCH=1 时 app 侧置 bench_on；render 内填后三段）----
    // 目的：把"一帧到底贵在哪"拆开，而不是靠感觉。默认全 false/0，不开就没开销。
    bench_on: bool = false,
    /// 顶点装配 + Map/memcpy/Draw（不含 blit）
    bench_draw_ns: u64 = 0,
    /// canvas 整屏拷进当前后缓冲（CopySubresourceRegion）
    bench_blit_ns: u64 = 0,
    /// Present 返回耗时（含 flip 排队/等待）
    bench_present_ns: u64 = 0,
    /// GetBuffer 失败的报警计数（静默 continue 会让人以为"画面怎么不动了"）
    warn_buffer: u32 = 0,
    /// 读回自检用的 1×1 staging 纹理（只在启动 / resize 后各用一次）
    staging: ?*anyopaque = null,
    /// 这轮自检还没跑过（新建、resize 之后都要重跑一次）
    verify_due: bool = true,

    pub fn init(hwnd: dx.HWND, width: u32, height: u32) !Backend {
        const levels = [_]u32{ dx.D3D_FEATURE_LEVEL_11_0, dx.D3D_FEATURE_LEVEL_10_0 };

        var swap: ?*dx.SwapChain = null;
        var device: ?*dx.Device = null;
        var context: ?*dx.Context = null;
        var feature_level: u32 = 0;

        // 先建设备（不带交换链），再单独建 flip 模型交换链
        var hr = dx.D3D11CreateDevice(null, dx.D3D_DRIVER_TYPE_HARDWARE, null, 0, &levels, levels.len, dx.D3D11_SDK_VERSION, &device, &feature_level, &context);
        if (!dx.succeeded(hr)) {
            hr = dx.D3D11CreateDevice(null, dx.D3D_DRIVER_TYPE_WARP, null, 0, &levels, levels.len, dx.D3D11_SDK_VERSION, &device, &feature_level, &context);
        }
        if (!dx.succeeded(hr)) {
            std.debug.print("D3D11CreateDevice failed: 0x{x}\n", .{@as(u32, @bitCast(hr))});
            return error.CreateDeviceFailed;
        }

        var flip_desc: dx.SwapChainDesc1 = .{
            .width = width,
            .height = height,
            .format = dx.DXGI_FORMAT_R8G8B8A8_UNORM,
            .stereo = 0,
            .sample_count = 1,
            .sample_quality = 0,
            .buffer_usage = dx.DXGI_USAGE_RENDER_TARGET_OUTPUT,
            .buffer_count = swap_buffer_count,
            // 先试 NONE：窗口和缓冲同尺寸时完全没有缩放这一步。失败再退回 STRETCH
            .scaling = dx.DXGI_SCALING_NONE,
            .swap_effect = dx.DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL,
            .alpha_mode = dx.DXGI_ALPHA_MODE_IGNORE,
            .flags = 0,
        };

        // 交换链这里只能是 R8G8B8A8_UNORM。实测这台机器（AMD HD 7480D 老驱动）
        // 对 flip 模型 + 任何 sRGB 交换链格式一律回 DXGI_ERROR_INVALID_CALL，
        // 4 种格式 × 2 种 scaling × 2 种 swap_effect 全试过（见 docs 坑 39）。
        // 所以 sRGB 放在自己的 canvas 上：渲染目标是 sRGB，混合在线性空间发生，
        // 回传只是把 sRGB 编码好的同一套字节搬进 UNORM 后缓冲，不做格式转换。

        // IDXGIFactory2::CreateSwapChainForHwnd —— Win10 上唯一推荐的呈现路径
        var factory_raw: ?*anyopaque = null;
        var flip_ok = false;
        hr = dx.CreateDXGIFactory2(0, &dx.IID_IDXGIFactory2, &factory_raw);
        if (dx.succeeded(hr) and factory_raw != null) {
            const f: *dx.Factory2 = @ptrCast(@alignCast(factory_raw.?));
            hr = f.vtbl.CreateSwapChainForHwnd(f, @ptrCast(device.?), hwnd, &flip_desc, null, null, &swap);
            flip_ok = dx.succeeded(hr) and swap != null;
            if (!flip_ok) {
                // 有些驱动/远程桌面不接受 SCALING_NONE，退回 STRETCH 再来一次
                std.debug.print("CreateSwapChainForHwnd(scaling=none) failed: 0x{x}\n", .{@as(u32, @bitCast(hr))});
                flip_desc.scaling = dx.DXGI_SCALING_STRETCH;
                hr = f.vtbl.CreateSwapChainForHwnd(f, @ptrCast(device.?), hwnd, &flip_desc, null, null, &swap);
                flip_ok = dx.succeeded(hr) and swap != null;
                if (flip_ok) std.debug.print("swapchain: 回退 SCALING_STRETCH\n", .{});
            }
            _ = f.vtbl.Release(f);
            if (!flip_ok) std.debug.print("CreateSwapChainForHwnd(flip) failed: 0x{x}\n", .{@as(u32, @bitCast(hr))});
        } else {
            std.debug.print("CreateDXGIFactory2 failed: 0x{x}\n", .{@as(u32, @bitCast(hr))});
        }

        // 老路径兜底：Win7/异常环境下退回 DISCARD 交换链
        if (!flip_ok) {
            if (device) |d| d.release();
            if (context) |c| c.release();
            const legacy: dx.SwapChainDesc = .{
                .buffer_desc = .{
                    .width = width,
                    .height = height,
                    .refresh_num = 0,
                    .refresh_den = 0,
                    .format = dx.DXGI_FORMAT_R8G8B8A8_UNORM,
                    .scanline_ordering = 0,
                    .scaling = 0,
                },
                .sample_desc = .{ .count = 1, .quality = 0 },
                .buffer_usage = dx.DXGI_USAGE_RENDER_TARGET_OUTPUT,
                .buffer_count = 2,
                .output_window = hwnd,
                .windowed = 1,
                .swap_effect = dx.DXGI_SWAP_EFFECT_DISCARD,
                .flags = 0,
            };
            hr = dx.D3D11CreateDeviceAndSwapChain(null, dx.D3D_DRIVER_TYPE_HARDWARE, null, 0, &levels, levels.len, dx.D3D11_SDK_VERSION, &legacy, &swap, &device, &feature_level, &context);
            if (!dx.succeeded(hr)) {
                hr = dx.D3D11CreateDeviceAndSwapChain(null, dx.D3D_DRIVER_TYPE_WARP, null, 0, &levels, levels.len, dx.D3D11_SDK_VERSION, &legacy, &swap, &device, &feature_level, &context);
            }
            if (!dx.succeeded(hr) or swap == null) {
                std.debug.print("legacy swapchain failed: 0x{x}\n", .{@as(u32, @bitCast(hr))});
                return error.CreateSwapChainFailed;
            }
        }

        const scratch = try std.heap.page_allocator.alloc(Vertex, max_quads * 6 + 6);

        var b = Backend{
            .device = device.?,
            .context = context.?,
            .swap = swap.?,
            .hwnd = hwnd,
            .vs = undefined,
            .ps = undefined,
            .layout = undefined,
            .rs_scissor = undefined,
            .rs_no_scissor = undefined,
            .blend = undefined,
            .sampler = undefined,
            .vbufs = undefined,
            .scratch = scratch,
            .width = width,
            .height = height,
            .flip = flip_ok,
            .image_limit = poolLimitFromEnv(),
        };

        try b.createPipeline();
        try b.createSurfaces(width, height);
        // createSurfaces 已经把 canvas_full / buf_full 全部按"缺内容"重置了
        std.debug.print("[tex] 纹理池上限 {d}（物理上限 {d}，ZFLY_TEX_POOL 可覆盖）\n", .{ b.image_limit, max_image_textures });
        return b;
    }

    pub fn deinit(self: *Backend) void {
        // 拆过一次（或者重建没建起来）就不能再拆：下面的指针已经全是野的。
        if (self.dead) return;
        self.dead = true;
        self.destroySurfaces();
        if (self.atlas_srv) |s| {
            dx.releaseUnknown(@ptrCast(s));
            self.atlas_srv = null;
        }
        rel(self.atlas_tex);
        self.atlas_tex = null;
        for (&self.image_srv) |*s| {
            if (s.*) |v| dx.releaseUnknown(@ptrCast(v));
            s.* = null;
        }
        for (&self.image_tex) |*h| {
            rel(h.*);
            h.* = null;
        }
        if (self.image_sampler) |s| {
            dx.releaseUnknown(@ptrCast(s));
            self.image_sampler = null;
        }
        for (&self.vbufs) |vb| dx.releaseUnknown(@ptrCast(vb));
        dx.releaseUnknown(@ptrCast(self.layout));
        dx.releaseUnknown(@ptrCast(self.rs_scissor));
        dx.releaseUnknown(@ptrCast(self.rs_no_scissor));
        dx.releaseUnknown(@ptrCast(self.blend));
        if (self.blend_ct) |b| dx.releaseUnknown(@ptrCast(b));
        self.blend_ct = null;
        if (self.ps_ct) |p| dx.releaseUnknown(@ptrCast(p));
        self.ps_ct = null;
        dx.releaseUnknown(@ptrCast(self.sampler));
        dx.releaseUnknown(@ptrCast(self.vs));
        dx.releaseUnknown(@ptrCast(self.ps));
        self.swap.release();
        self.context.release();
        self.device.release();
        std.heap.page_allocator.free(self.scratch);
    }

    /// 三通道（ClearType 3x1）上屏是否可用：PS 和双源混合态都在才算。
    /// 老驱动不认双源混合时两者会是 null，文本层据此退回灰度档，不能烤了三通道却画不出去。
    pub fn ctSupported(self: *const Backend) bool {
        return self.ps_ct != null and self.blend_ct != null;
    }

    /// 设备丢了没有（Present 或取后缓冲时报过 DXGI_ERROR_DEVICE_*）。
    pub fn deviceLost(self: *const Backend) bool {
        return self.lost;
    }

    /// 已经不可用（重建失败或已销毁）：调用方必须停止绘制。
    pub fn isDead(self: *const Backend) bool {
        return self.dead;
    }

    /// 问驱动"设备为什么没了"。只在已经判定丢失之后调用 —— 它本身不影响绘制，
    /// 但它的返回值才是日志里该记的那一条（REMOVED / RESET / HUNG / 驱动内部错）。
    pub fn removedReason(self: *Backend) dx.HRESULT {
        return self.device.vtbl.GetDeviceRemovedReason(self.device);
    }

    /// 整条管线重建：把旧设备上的一切放掉，拿同一个窗口重新建设备 + 交换链 + 管线。
    /// 成功返回后：
    ///   - 图集和外部纹理在 GPU 上都是空的（图集要调用方重传，纹理槽位的 TexId 全部失效）；
    ///   - canvas / 后缓冲都是新的，下一帧会整屏重画（`canvas_full = false`）。
    /// 失败则 `isDead()` 为真，调用方只能停画（下次启动再来）。
    pub fn recreate(self: *Backend) !void {
        const hwnd = self.hwnd;
        const w = self.width;
        const h = self.height;
        const bench = self.bench_on;
        const blit = self.blit_dirty;
        const cap = self.tex_mip_cap;
        const n = self.rebuilds + 1;

        self.deinit(); // deinit 会把 dead 置真，保证失败时不会再被拆第二次
        var nb = Backend.init(hwnd, w, h) catch |e| {
            std.debug.print("[gpu] 设备重建失败：{s}（停止绘制，需重启程序）\n", .{@errorName(e)});
            return e;
        };
        nb.bench_on = bench;
        nb.blit_dirty = blit;
        nb.tex_mip_cap = cap;
        nb.rebuilds = n;
        // 旧对象已经被 deinit 释放，这里就地换成新的一整套（地址不变，
        // 所以外面 Text 里存的 `*Backend` 依然有效）。
        self.* = nb;
        std.debug.print("[gpu] 设备已重建（第 {d} 次）：{d}x{d}，图集与外部纹理需重传\n", .{ n, w, h });
    }

    fn destroySurfaces(self: *Backend) void {
        if (self.canvas_rtv) |r| {
            r.release();
            self.canvas_rtv = null;
        }
        rel(self.canvas);
        self.canvas = null;
        // flip 模型：三个缓冲的引用全部放掉，ResizeBuffers 才能开工。
        // 老 DISCARD 模型只有一个有效缓冲，其余的本来就是 null
        for (&self.back_texs) |*t| {
            rel(t.*);
            t.* = null;
        }
    }

    /// 后台缓冲纹理 + 持久画布（同尺寸；像素格式一个是 sRGB、一个是 UNORM，
    /// 所以只能 CopySubresourceRegion（跨格式合法），不能用 CopyResource —— 坑 50）
    fn createSurfaces(self: *Backend, w: u32, h: u32) !void {
        // 新缓冲内容未定义：canvas 还没画过，后缓冲也缺一次整屏内容
        self.canvas_full = false;
        self.buf_full = true;
        self.buf_dirty = .{};
        self.buf_dirty.reset();
        // 拿到每个后备缓冲：取证存在、随即放掉（不能留长期引用，见 render 里的说明）
        const nbuf: u32 = if (self.flip) swap_buffer_count else 1;
        var i: u32 = 0;
        while (i < nbuf) : (i += 1) {
            var tex: ?*anyopaque = null;
            const hr = self.swap.vtbl.GetBuffer(self.swap, i, &dx.IID_ID3D11Texture2D, &tex);
            if (!dx.succeeded(hr) or tex == null) return error.GetBufferFailed;
            rel(tex);
        }

        const tdesc: dx.Texture2DDesc = .{
            .width = w,
            .height = h,
            .mip_levels = 1,
            .array_size = 1,
            // canvas 是 sRGB 渲染目标：片元输出线性值，硬件编码成 sRGB 存，
            // 混合因此发生在线性空间。交换链本身只能是非 sRGB（这台驱动不接受
            // sRGB 交换链），所以回传那一步只是搬同一套字节，不再做格式转换。
            .format = dx.DXGI_FORMAT_R8G8B8A8_UNORM_SRGB,
            .sample_count = 1,
            .sample_quality = 0,
            .usage = dx.D3D11_USAGE_DEFAULT,
            .bind_flags = dx.D3D11_BIND_RENDER_TARGET | dx.D3D11_BIND_SHADER_RESOURCE,
            .cpu_access_flags = 0,
            .misc_flags = 0,
        };
        var cv: ?*dx.Texture2D = null;
        var hr = self.device.vtbl.CreateTexture2D(self.device, &tdesc, null, &cv);
        if (!dx.succeeded(hr) or cv == null) return error.CreateCanvasFailed;
        self.canvas = @ptrCast(cv.?);

        var rtv: ?*dx.RenderTargetView = null;
        hr = self.device.vtbl.CreateRenderTargetView(self.device, @ptrCast(cv.?), null, &rtv);
        if (!dx.succeeded(hr) or rtv == null) return error.CreateRtvFailed;
        self.canvas_rtv = rtv;

        // 1×1 staging：自检时把某个像素搬过来读。与尺寸无关，建一次就够。
        // 格式用 UNORM —— 与 canvas 的 _SRGB 同属 R8G8B8A8 家族，跨过来合法（同坑 50 的反面）。
        if (self.staging == null) {
            const sdesc: dx.Texture2DDesc = .{
                .width = 1,
                .height = 1,
                .mip_levels = 1,
                .array_size = 1,
                .format = dx.DXGI_FORMAT_R8G8B8A8_UNORM,
                .sample_count = 1,
                .sample_quality = 0,
                .usage = dx.D3D11_USAGE_STAGING,
                .bind_flags = 0,
                .cpu_access_flags = dx.D3D11_CPU_ACCESS_READ,
                .misc_flags = 0,
            };
            var st: ?*dx.Texture2D = null;
            const sh = self.device.vtbl.CreateTexture2D(self.device, &sdesc, null, &st);
            if (!dx.succeeded(sh) or st == null) {
                std.debug.print("[verify] staging create failed: hr=0x{x}（自检关闭，不影响渲染）\n", .{@as(u32, @bitCast(sh))});
            } else {
                self.staging = @ptrCast(st.?);
            }
        }
        // 换了后缓冲 / 换了 canvas，自检要重做一次
        self.verify_due = true;
    }

    /// 从 src 的 (x,y) 抠 1 个像素搬到 1×1 staging，读回 RGBA 字节。
    /// 返回 null = 拷贝或映射失败（不当作校验通过，宁可报出来）
    fn readPixel(self: *Backend, src: *anyopaque, x: u32, y: u32) ?[4]u8 {
        const stg = self.staging orelse return null;
        const box = dx.Box{ .left = x, .top = y, .front = 0, .right = x + 1, .bottom = y + 1, .back = 1 };
        self.context.vtbl.CopySubresourceRegion(self.context, stg, 0, 0, 0, 0, src, 0, @ptrCast(&box));
        var m: dx.MappedSubresource = undefined;
        const hr = self.context.vtbl.Map(self.context, stg, 0, dx.D3D11_MAP_READ, 0, &m);
        if (!dx.succeeded(hr) or m.data == null) return null;
        const p: [*]const u8 = @ptrCast(m.data.?);
        const out: [4]u8 = .{ p[0], p[1], p[2], p[3] };
        self.context.vtbl.UnMap(self.context, stg, 0);
        return out;
    }

    /// 启动 / resize 后跑一次：把后缓冲上的几个点读回来，和 canvas 的同一点比字节。
    /// 这是唯一能抓「Present 成功、拷贝空转」的手段 —— GetLastPresentCount 抓不到（坑 52）。
    /// 不一致就打印并自愈（标回整屏重拷），所以别让它悄悄过。
    fn verifySurfaces(self: *Backend) void {
        if (!self.flip) {
            self.verify_due = false;
            return;
        }
        if (!self.canvas_full or self.buf_full) return; // 还没同步过，比没有意义
        const canvas = self.canvas orelse return;
        if (self.staging == null) {
            self.verify_due = false;
            return;
        }

        // 三点：左上角（纯背景）、中部偏右（一般压着文字/控件）、右下角（背景）
        const pts = [_][2]u32{
            .{ 8, 8 },
            .{ @max(1, self.width * 3 / 4), @max(1, self.height / 2) },
            .{ self.width -| 9, self.height -| 9 },
        };
        var mismatched: u32 = 0;
        var read_fail: u32 = 0;
        var first_msg_x: u32 = 0;
        var first_msg_y: u32 = 0;
        var first_back = [4]u8{ 0, 0, 0, 0 };
        var first_cv = [4]u8{ 0, 0, 0, 0 };
        // 只验"最后拿到的那块"：这台驱动（HD 7480D）的 flip 链只让"当前那块"
        // 后缓冲收下写入，其余块的 CopySubresourceRegion 静默作废（坑 53）。
        // 无窗测试（zig build test）证明同样的拷贝在普通纹理上三块全成 ——
        // 所以问题在交换链，不在我们的 API 用法。验这一块正好验的是被呈现那块。
        const verify_buf: u32 = (if (self.flip) swap_buffer_count else 1) - 1;

        var braw: ?*anyopaque = null;
        const h = self.swap.vtbl.GetBuffer(self.swap, verify_buf, &dx.IID_ID3D11Texture2D, &braw);
        if (!dx.succeeded(h) or braw == null) {
            if (self.warn_buffer < 3) {
                self.warn_buffer += 1;
                std.debug.print("[swap] GetBuffer({d}) failed: hr=0x{x}\n", .{ verify_buf, @as(u32, @bitCast(h)) });
            }
            return;
        }
        const back = braw.?;
        for (pts) |pt| {
            const a = self.readPixel(back, pt[0], pt[1]) orelse {
                read_fail += 1;
                continue;
            };
            const b = self.readPixel(canvas, pt[0], pt[1]) orelse {
                read_fail += 1;
                continue;
            };
            if (a[0] != b[0] or a[1] != b[1] or a[2] != b[2] or a[3] != b[3]) {
                if (mismatched == 0) {
                    first_msg_x = pt[0];
                    first_msg_y = pt[1];
                    first_back = a;
                    first_cv = b;
                }
                mismatched += 1;
            }
        }
        rel(back);

        if (mismatched == 0 and read_fail == 0) {
            std.debug.print("[verify] ok: buf={d} points={d} 字节一致\n", .{ verify_buf, pts.len });
            self.verify_due = false;
            return;
        }
        if (mismatched > 0) {
            std.debug.print("[verify] 不一致: n={d} 首个在 ({d},{d}) back=({d},{d},{d},{d}) canvas=({d},{d},{d},{d}) → 整屏重拷自愈\n", .{
                mismatched, first_msg_x, first_msg_y, first_back[0], first_back[1], first_back[2], first_back[3], first_cv[0], first_cv[1], first_cv[2], first_cv[3],
            });
            self.buf_full = true;
            self.resync = 3;
            self.verify_due = false;
            return;
        }
        std.debug.print("[verify] 读回失败: n={d}（staging/Map 不通，跳过比对）\n", .{read_fail});
        self.verify_due = false;
    }

    fn createPipeline(self: *Backend) !void {
        const vs_blob = dx.compileBlob(shader_src, "vs_main", "vs_5_0", dx.compile_flags_strict) orelse return error.CompileVsFailed;
        defer vs_blob.release();
        const ps_blob = dx.compileBlob(shader_src, "ps_main", "ps_5_0", dx.compile_flags_strict) orelse return error.CompilePsFailed;
        defer ps_blob.release();

        var vs: ?*dx.VertexShader = null;
        var hr = self.device.vtbl.CreateVertexShader(self.device, vs_blob.ptr(), vs_blob.len(), null, &vs);
        if (!dx.succeeded(hr)) return error.CreateVsFailed;
        self.vs = vs.?;

        var ps: ?*dx.PixelShader = null;
        hr = self.device.vtbl.CreatePixelShader(self.device, ps_blob.ptr(), ps_blob.len(), null, &ps);
        if (!dx.succeeded(hr)) return error.CreatePsFailed;
        self.ps = ps.?;

        // ClearType 三通道的 PS：编译/创建失败**不算致命**——老驱动不认双源混合时
        // 整个程序还得能开。失败就留 null，`ctSupported()` 为 false，文本层退回灰度档。
        {
            if (dx.compileBlob(shader_ct_src, "ps_ct", "ps_5_0", dx.compile_flags_strict)) |ct_blob| {
                defer ct_blob.release();
                var psc: ?*dx.PixelShader = null;
                const hrc = self.device.vtbl.CreatePixelShader(self.device, ct_blob.ptr(), ct_blob.len(), null, &psc);
                if (dx.succeeded(hrc)) {
                    self.ps_ct = psc;
                } else {
                    std.debug.print("[warn] ps_ct 创建失败（hr=0x{x}）：ClearType 三通道关闭，文字退回灰度档\n", .{@as(u32, @bitCast(hrc))});
                }
            } else {
                std.debug.print("[warn] ps_ct 编译失败：ClearType 三通道关闭，文字退回灰度档\n", .{});
            }
        }

        const stride: u32 = @sizeOf(Vertex);
        const elems = [_]dx.InputElementDesc{
            .{ .semantic_name = "POSITION", .semantic_index = 0, .format = dx.DXGI_FORMAT_R32G32_FLOAT, .input_slot = 0, .aligned_byte_offset = 0, .input_slot_class = dx.D3D11_INPUT_PER_VERTEX_DATA, .instance_data_step_rate = 0 },
            .{ .semantic_name = "TEXCOORD", .semantic_index = 0, .format = dx.DXGI_FORMAT_R32G32_FLOAT, .input_slot = 0, .aligned_byte_offset = 8, .input_slot_class = dx.D3D11_INPUT_PER_VERTEX_DATA, .instance_data_step_rate = 0 },
            .{ .semantic_name = "TEXCOORD", .semantic_index = 1, .format = dx.DXGI_FORMAT_R32G32_FLOAT, .input_slot = 0, .aligned_byte_offset = 16, .input_slot_class = dx.D3D11_INPUT_PER_VERTEX_DATA, .instance_data_step_rate = 0 },
            .{ .semantic_name = "TEXCOORD", .semantic_index = 2, .format = dx.DXGI_FORMAT_R32G32_FLOAT, .input_slot = 0, .aligned_byte_offset = 24, .input_slot_class = dx.D3D11_INPUT_PER_VERTEX_DATA, .instance_data_step_rate = 0 },
            .{ .semantic_name = "TEXCOORD", .semantic_index = 3, .format = dx.DXGI_FORMAT_R32_FLOAT, .input_slot = 0, .aligned_byte_offset = 32, .input_slot_class = dx.D3D11_INPUT_PER_VERTEX_DATA, .instance_data_step_rate = 0 },
            .{ .semantic_name = "COLOR", .semantic_index = 0, .format = dx.DXGI_FORMAT_R32G32B32A32_FLOAT, .input_slot = 0, .aligned_byte_offset = 36, .input_slot_class = dx.D3D11_INPUT_PER_VERTEX_DATA, .instance_data_step_rate = 0 },
            .{ .semantic_name = "TEXCOORD", .semantic_index = 4, .format = dx.DXGI_FORMAT_R32_FLOAT, .input_slot = 0, .aligned_byte_offset = 52, .input_slot_class = dx.D3D11_INPUT_PER_VERTEX_DATA, .instance_data_step_rate = 0 },
            .{ .semantic_name = "TEXCOORD", .semantic_index = 5, .format = dx.DXGI_FORMAT_R32G32B32A32_FLOAT, .input_slot = 0, .aligned_byte_offset = 56, .input_slot_class = dx.D3D11_INPUT_PER_VERTEX_DATA, .instance_data_step_rate = 0 },
            .{ .semantic_name = "TEXCOORD", .semantic_index = 6, .format = dx.DXGI_FORMAT_R32G32B32A32_FLOAT, .input_slot = 0, .aligned_byte_offset = 72, .input_slot_class = dx.D3D11_INPUT_PER_VERTEX_DATA, .instance_data_step_rate = 0 },
            .{ .semantic_name = "TEXCOORD", .semantic_index = 7, .format = dx.DXGI_FORMAT_R32_FLOAT, .input_slot = 0, .aligned_byte_offset = 88, .input_slot_class = dx.D3D11_INPUT_PER_VERTEX_DATA, .instance_data_step_rate = 0 },
            // 描边色用 UNORM 装 4 字节：片元里拿到就是 float4，顶点少占 12 字节
            .{ .semantic_name = "COLOR", .semantic_index = 1, .format = dx.DXGI_FORMAT_R8G8B8A8_UNORM, .input_slot = 0, .aligned_byte_offset = 92, .input_slot_class = dx.D3D11_INPUT_PER_VERTEX_DATA, .instance_data_step_rate = 0 },
        };
        var layout: ?*dx.InputLayout = null;
        hr = self.device.vtbl.CreateInputLayout(self.device, &elems, elems.len, vs_blob.ptr(), vs_blob.len(), &layout);
        if (!dx.succeeded(hr)) return error.CreateLayoutFailed;
        self.layout = layout.?;

        // 两个光栅化状态：脏区绘制要开 scissor，全量绘制关掉
        const base: dx.RasterizerDesc = .{
            .fill_mode = dx.FILL_SOLID,
            .cull_mode = dx.CULL_NONE,
            .front_counter_clockwise = 0,
            .depth_bias = 0,
            .depth_bias_clamp = 0,
            .slope_scaled_depth_bias = 0,
            .depth_clip_enable = 1,
            .scissor_enable = 0,
            .multisample_enable = 0,
            .antialiased_line_enable = 0,
        };
        var rs: ?*dx.RasterizerState = null;
        hr = self.device.vtbl.CreateRasterizerState(self.device, &base, &rs);
        if (!dx.succeeded(hr)) return error.CreateRasterizerFailed;
        self.rs_no_scissor = rs.?;

        var rs_on = base;
        rs_on.scissor_enable = 1;
        var rs2: ?*dx.RasterizerState = null;
        hr = self.device.vtbl.CreateRasterizerState(self.device, &rs_on, &rs2);
        if (!dx.succeeded(hr)) return error.CreateRasterizerFailed;
        self.rs_scissor = rs2.?;

        // alpha 混合：SDF 抗锯齿边缘要能和背景叠合
        var bdesc: dx.BlendDesc = std.mem.zeroes(dx.BlendDesc);
        bdesc.alpha_to_coverage_enable = 0;
        bdesc.independent_blend_enable = 0;
        for (&bdesc.render_target) |*rt| {
            rt.blend_enable = 1;
            rt.src_blend = dx.D3D11_BLEND_SRC_ALPHA;
            rt.dest_blend = dx.D3D11_BLEND_INV_SRC_ALPHA;
            rt.blend_op = dx.D3D11_BLEND_OP_ADD;
            rt.src_blend_alpha = dx.D3D11_BLEND_ONE;
            rt.dest_blend_alpha = dx.D3D11_BLEND_INV_SRC_ALPHA;
            rt.blend_op_alpha = dx.D3D11_BLEND_OP_ADD;
            rt.render_target_write_mask = @intCast(dx.D3D11_COLOR_WRITE_ENABLE_ALL);
        }
        var blend: ?*dx.BlendState = null;
        hr = self.device.vtbl.CreateBlendState(self.device, &bdesc, &blend);
        if (!dx.succeeded(hr)) return error.CreateBlendFailed;
        self.blend = blend.?;

        // ClearType 三通道的混合态：把 PS 的第二个输出（SV_Target1 = 覆盖率）当混合因子，
        //   out.rgb = ink.rgb * cov.rgb + dst.rgb * (1 - cov.rgb)
        // alpha 用 ZERO/ONE 原样保住底色（三通道字只允许画在不透明底上）。
        // 与 ps_ct 成对：任一失败就不置位，`ctSupported()` 判 false。
        if (self.ps_ct != null) {
            var cbd: dx.BlendDesc = std.mem.zeroes(dx.BlendDesc);
            cbd.alpha_to_coverage_enable = 0;
            cbd.independent_blend_enable = 0;
            for (&cbd.render_target) |*rt| {
                rt.blend_enable = 1;
                rt.src_blend = dx.D3D11_BLEND_SRC1_COLOR;
                rt.dest_blend = dx.D3D11_BLEND_INV_SRC1_COLOR;
                rt.blend_op = dx.D3D11_BLEND_OP_ADD;
                rt.src_blend_alpha = dx.D3D11_BLEND_ZERO;
                rt.dest_blend_alpha = dx.D3D11_BLEND_ONE;
                rt.blend_op_alpha = dx.D3D11_BLEND_OP_ADD;
                rt.render_target_write_mask = @intCast(dx.D3D11_COLOR_WRITE_ENABLE_ALL);
            }
            var cblend: ?*dx.BlendState = null;
            const hrc = self.device.vtbl.CreateBlendState(self.device, &cbd, &cblend);
            if (dx.succeeded(hrc)) {
                self.blend_ct = cblend;
            } else {
                std.debug.print("[warn] ct 混合态创建失败（hr=0x{x}）：ClearType 三通道关闭\n", .{@as(u32, @bitCast(hrc))});
                self.ps_ct = null;
            }
        }

        const sdesc: dx.SamplerDesc = .{
            .filter = dx.D3D11_FILTER_MIN_MAG_MIP_LINEAR,
            .address_u = dx.D3D11_TEXTURE_ADDRESS_CLAMP,
            .address_v = dx.D3D11_TEXTURE_ADDRESS_CLAMP,
            .address_w = dx.D3D11_TEXTURE_ADDRESS_CLAMP,
            .mip_lod_bias = 0,
            .max_anisotropy = 1,
            .comparison_func = dx.D3D11_COMPARISON_ALWAYS,
            .border_color = .{ 0, 0, 0, 0 },
            .min_lod = 0,
            .max_lod = 3.402823466e+38,
        };
        var samp: ?*dx.SamplerState = null;
        hr = self.device.vtbl.CreateSamplerState(self.device, &sdesc, &samp);
        if (!dx.succeeded(hr)) return error.CreateSamplerFailed;
        self.sampler = samp.?;

        // 外部纹理（全彩图片）：同样线性 + clamp 的独立采样器（s1），
        // 与图集的字形采样分开，将来图集改过滤方式不会波及图片
        var isamp: ?*dx.SamplerState = null;
        hr = self.device.vtbl.CreateSamplerState(self.device, &sdesc, &isamp);
        if (!dx.succeeded(hr)) return error.CreateSamplerFailed;
        self.image_sampler = isamp.?;

        // DYNAMIC 顶点缓冲池：CPU 只写不读，Map(WRITE_DISCARD) 是唯一正确用法
        const bd: dx.BufferDesc = .{
            .byte_width = batch_vertices * stride,
            .usage = dx.D3D11_USAGE_DYNAMIC,
            .bind_flags = dx.D3D11_BIND_VERTEX_BUFFER,
            .cpu_access_flags = dx.D3D11_CPU_ACCESS_WRITE,
            .misc_flags = 0,
            .structure_byte_stride = 0,
        };
        for (&self.vbufs) |*slot| {
            var vb: ?*dx.Buffer = null;
            hr = self.device.vtbl.CreateBuffer(self.device, &bd, null, &vb);
            if (!dx.succeeded(hr) or vb == null) return error.CreateBufferFailed;
            slot.* = vb.?;
        }
    }

    /// 找一个能立刻用的槽：既没有活纹理、也没在延迟释放。
    /// 满返回 null —— 调用方决定是报错还是等下一帧。
    fn allocImageSlot(self: *Backend) ?usize {
        var slot: usize = 0;
        const lim: usize = self.image_limit;
        while (slot < lim) : (slot += 1) {
            // 正在延迟释放的槽不抢：它的 SRV 可能还被在飞帧采样
            if (self.image_tex[slot] == null and self.image_countdown[slot] == 0) return slot;
        }
        return null;
    }

    /// 池的运行时上限（1..max_image_textures）。
    pub fn setImageLimit(self: *Backend, n: u16) void {
        self.image_limit = std.math.clamp(n, 1, max_image_textures);
    }

    /// 纹理池状态。产品靠它决定"这一屏还要不要继续塞图"，
    /// 而不用等 createTexture 报 TexturePoolFull 再猜。
    pub const PoolStat = struct {
        /// 运行时上限
        limit: u16 = 0,
        /// 活着、可以画的槽
        used: u16 = 0,
        /// 已请求释放、还在等那 2 帧的槽
        pending_free: u16 = 0,
        /// 这一帧立刻能分配的槽
        free_ready: u16 = 0,
    };

    pub fn texturePool(self: *const Backend) PoolStat {
        return poolStatOf(self.image_limit, &self.image_tex, &self.image_countdown);
    }

    /// 纯函数版本：只看两个数组 + 上限，不碰设备，单测直接喂假数据。
    fn poolStatOf(limit: u16, tex: []const ?*anyopaque, countdown: []const u8) PoolStat {
        var st = PoolStat{ .limit = limit };
        var i: usize = 0;
        while (i < limit) : (i += 1) {
            if (tex[i] != null) {
                if (countdown[i] != 0) st.pending_free += 1 else st.used += 1;
            } else if (countdown[i] == 0) {
                st.free_ready += 1;
            }
        }
        return st;
    }

    /// 上传程序化生成的图集（DEFAULT 纹理 + UpdateSubresource 一次整块写）
    /// 建一张全彩 RGBA8 外部纹理：像素按行主序、sRGB 编码，纹理用 _UNORM_SRGB，
    /// 采样时硬件自动转线性（与图集走同一条线性混合管线）。
    /// 返回 TexId（1..image_limit），池满明确报 error.TexturePoolFull。
    pub fn createTextureRGBA8(self: *Backend, w: u32, h: u32, pixels: []const u8) !TexId {
        if (w == 0 or h == 0) return error.InvalidSize;
        if (pixels.len != @as(usize, w) * @as(usize, h) * 4) return error.PixelSizeMismatch;
        const slot = self.allocImageSlot() orelse return error.TexturePoolFull;

        // mip 链长度：够缩到 1px，但不无限（512 只到 8 级，省内存也够用）
        var levels: u32 = 1;
        {
            var m: u32 = @max(w, h);
            while (m > 1 and levels < 8) : (m >>= 1) levels += 1;
        }
        // 缩略图用途（卡片 150px）只需要前 3~4 级：再往下每级都是 CPU 逐像素缩图 + 一次
        // UpdateSubresource，白烧时间和显存。上限可由产品（setTexMipCap）或环境变量收窄。
        const cap = if (self.tex_mip_cap != 0) self.tex_mip_cap else mipCapFromEnv();
        if (levels > cap) levels = cap;
        const desc = dx.Texture2DDesc{
            .width = w,
            .height = h,
            .mip_levels = levels,
            .array_size = 1,
            .format = dx.DXGI_FORMAT_R8G8B8A8_UNORM_SRGB,
            .sample_count = 1,
            .sample_quality = 0,
            .usage = dx.D3D11_USAGE_DEFAULT,
            .bind_flags = dx.D3D11_BIND_SHADER_RESOURCE,
            .cpu_access_flags = 0,
            .misc_flags = 0,
        };
        var tex: ?*dx.Texture2D = null;
        const hr = self.device.vtbl.CreateTexture2D(self.device, &desc, null, &tex);
        if (!dx.succeeded(hr) or tex == null) return error.CreateTextureFailed;

        // CPU 侧逐级 2x2 box 生成 mip：这张老卡缩到 100px 时靠硬件只采 4 个点会抖
        const tmp = std.heap.page_allocator;
        var cur: []const u8 = pixels;
        var cur_w: u32 = w;
        var cur_h: u32 = h;
        var owned: ?[]u8 = null;
        var lvl: u32 = 0;
        var ok = true;
        while (lvl < levels) : (lvl += 1) {
            self.context.vtbl.UpdateSubresource(self.context, @ptrCast(tex.?), lvl, null, @ptrCast(cur.ptr), cur_w * 4, cur_w * cur_h * 4);
            if (lvl + 1 >= levels) break;
            const nw: u32 = @max(cur_w / 2, 1);
            const nh: u32 = @max(cur_h / 2, 1);
            const dst = tmp.alloc(u8, @intCast(@as(usize, nw) * @as(usize, nh) * 4)) catch {
                ok = false;
                break;
            };
            var y: u32 = 0;
            while (y < nh) : (y += 1) {
                var x: u32 = 0;
                while (x < nw) : (x += 1) {
                    const x0 = x * 2;
                    const y0 = y * 2;
                    const x1 = @min(x0 + 1, cur_w - 1);
                    const y1 = @min(y0 + 1, cur_h - 1);
                    var ch: u32 = 0;
                    while (ch < 4) : (ch += 1) {
                        const sum: u32 = @as(u32, cur[(y0 * cur_w + x0) * 4 + ch]) +
                            @as(u32, cur[(y0 * cur_w + x1) * 4 + ch]) +
                            @as(u32, cur[(y1 * cur_w + x0) * 4 + ch]) +
                            @as(u32, cur[(y1 * cur_w + x1) * 4 + ch]);
                        dst[(y * nw + x) * 4 + ch] = @intCast(sum / 4);
                    }
                }
            }
            if (owned) |o| tmp.free(o);
            owned = dst;
            cur = dst;
            cur_w = nw;
            cur_h = nh;
        }
        if (owned) |o| tmp.free(o);
        if (!ok) {
            rel(@ptrCast(tex.?));
            return error.MipAllocFailed;
        }

        var srv: ?*dx.ShaderResourceView = null;
        const hr2 = self.device.vtbl.CreateShaderResourceView(self.device, @ptrCast(tex.?), null, &srv);
        if (!dx.succeeded(hr2) or srv == null) {
            rel(@ptrCast(tex.?));
            return error.CreateSrvFailed;
        }
        self.image_tex[slot] = tex.?;
        self.image_srv[slot] = srv.?;
        return @intCast(slot + 1);
    }

    /// 释放外部纹理。真正回收延后 2 帧：三缓冲下本帧刚提交的 batch
    /// 可能还在 GPU 队列里引用这个 SRV，立刻放会 use-after-free（坑 69）。
    pub fn releaseTexture(self: *Backend, id: TexId) void {
        if (id == 0 or id > max_image_textures) return;
        const slot: usize = id - 1;
        if (self.image_tex[slot] == null) return;
        if (self.image_countdown[slot] == 0) self.image_countdown[slot] = 2;
    }

    /// D3D11_SRV_DIMENSION_TEXTURE2D。dx.zig 只翻译了本框架用到的那部分，
    /// 这里补一个常量，别让 SRV 描述结构靠猜。
    const srv_dim_texture2d: u32 = 4;

    /// SRV 描述（D3D11_SHADER_RESOURCE_VIEW_DESC 的 Texture2D 分支）。
    /// C 里是个 union，Texture2D 只占 8 字节（MostDetailedMip + MipLevels），
    /// 结构总长 16 字节，与 C ABI 一致。
    const SrvDesc2D = extern struct {
        format: u32,
        view_dimension: u32,
        most_detailed_mip: u32,
        mip_levels: u32,
    };

    /// 把一张**现成的** ID3D11Texture2D 接进外部纹理槽位池，返回 UI 侧用的 TexId。
    ///
    /// 只建 SRV、不拷贝像素 —— 视频/摄像头这类每帧被对方重画的纹理走这条路，
    /// 拷贝一次 1080p 就是 8 MB，受不了。
    /// 所有权约定：调用方的这一份引用交给池子，之后由 `releaseTexture` 负责释放，
    /// 调用方**不要**再自己 Release。
    pub fn adoptTexture(self: *Backend, tex: *dx.Texture2D) !TexId {
        const slot = self.allocImageSlot() orelse return error.TexturePoolFull;

        // 纹理是 _UNORM（mpv 不收 sRGB），采样侧用 _SRGB 覆盖把它线性化，
        // 和图片走同一条管线。老驱动若不接受这个覆盖，退回 _UNORM（颜色略平，但能出画）。
        var srv: ?*dx.ShaderResourceView = null;
        var desc = SrvDesc2D{
            .format = dx.DXGI_FORMAT_R8G8B8A8_UNORM_SRGB,
            .view_dimension = srv_dim_texture2d,
            .most_detailed_mip = 0,
            .mip_levels = 1,
        };
        var hr = self.device.vtbl.CreateShaderResourceView(self.device, @ptrCast(tex), @ptrCast(&desc), &srv);
        if (!dx.succeeded(hr) or srv == null) {
            desc.format = dx.DXGI_FORMAT_R8G8B8A8_UNORM;
            srv = null;
            hr = self.device.vtbl.CreateShaderResourceView(self.device, @ptrCast(tex), @ptrCast(&desc), &srv);
            if (!dx.succeeded(hr) or srv == null) return error.CreateSrvFailed;
        }
        self.image_tex[slot] = @ptrCast(tex);
        self.image_srv[slot] = srv.?;
        return @intCast(slot + 1);
    }

    /// 给"外部渲染源"（libmpv / 摄像头 / 自绘离屏）现开一张可写的渲染目标。
    /// DEFAULT + RT|SRV、单 mip、无 MSAA —— mpv 的 D3D11 FBO 只收这种纹理，
    /// 且明确不接受 sRGB 格式，所以像素格式用 _UNORM，sRGB 由采样侧 SRV 覆盖。
    pub fn createVideoTarget(self: *Backend, w: u32, h: u32) !*dx.Texture2D {
        if (w == 0 or h == 0) return error.InvalidSize;
        const desc = dx.Texture2DDesc{
            .width = w,
            .height = h,
            .mip_levels = 1,
            .array_size = 1,
            .format = dx.DXGI_FORMAT_R8G8B8A8_UNORM,
            .sample_count = 1,
            .sample_quality = 0,
            .usage = dx.D3D11_USAGE_DEFAULT,
            .bind_flags = dx.D3D11_BIND_RENDER_TARGET | dx.D3D11_BIND_SHADER_RESOURCE,
            .cpu_access_flags = 0,
            .misc_flags = 0,
        };
        var tex: ?*dx.Texture2D = null;
        const hr = self.device.vtbl.CreateTexture2D(self.device, &desc, null, &tex);
        if (!dx.succeeded(hr) or tex == null) return error.CreateTextureFailed;
        return tex.?;
    }

    /// 外部渲染源要拿到框架的 D3D11 设备（mpv_render_context_create 用）。
    /// 设备是 `flags = 0` 建的，没有 SINGLETHREADED，所以 d3d11va 硬解可用。
    pub fn rawDevice(self: *Backend) *dx.Device {
        return self.device;
    }

    /// 每帧末尾推一档延迟释放队列（在 Present 之后调用）
    fn tickImageReleases(self: *Backend) void {
        for (&self.image_countdown, 0..) |*c, i| {
            if (c.* == 0) continue;
            c.* -= 1;
            if (c.* != 0) continue;
            if (self.image_srv[i]) |s| {
                dx.releaseUnknown(@ptrCast(s));
                self.image_srv[i] = null;
            }
            rel(self.image_tex[i]);
            self.image_tex[i] = null;
        }
    }

    pub fn setAtlas(self: *Backend, width: u32, height: u32, pixels: []const u8) !void {
        const tdesc: dx.Texture2DDesc = .{
            .width = width,
            .height = height,
            .mip_levels = 1,
            .array_size = 1,
            // sRGB：采样时硬件自动线性化，图集里存的仍是我们按 sRGB 画的颜色
            .format = dx.DXGI_FORMAT_R8G8B8A8_UNORM_SRGB,
            .sample_count = 1,
            .sample_quality = 0,
            .usage = dx.D3D11_USAGE_DEFAULT,
            .bind_flags = dx.D3D11_BIND_SHADER_RESOURCE,
            .cpu_access_flags = 0,
            .misc_flags = 0,
        };
        const srd: dx.SubresourceData = .{
            .sys_mem = @ptrCast(pixels.ptr),
            .sys_mem_pitch = width * 4,
            .sys_mem_slice_pitch = width * height * 4,
        };
        var tex: ?*dx.Texture2D = null;
        var hr = self.device.vtbl.CreateTexture2D(self.device, &tdesc, &srd, &tex);
        if (!dx.succeeded(hr) or tex == null) return error.CreateAtlasFailed;
        self.atlas_tex = @ptrCast(tex.?);

        var srv: ?*dx.ShaderResourceView = null;
        hr = self.device.vtbl.CreateShaderResourceView(self.device, @ptrCast(tex.?), null, &srv);
        if (!dx.succeeded(hr) or srv == null) return error.CreateSrvFailed;
        self.atlas_srv = srv;

        const ctx = self.context;
        ctx.vtbl.PSSetShaderResources(ctx, 0, 1, &self.atlas_srv);
        ctx.vtbl.PSSetSamplers(ctx, 0, 1, &self.sampler);
    }

    /// 往已有图集里贴一块（字形烘进图集后只上传那一块，不整张重传）
    pub fn updateAtlasRegion(self: *Backend, x: u32, y: u32, w: u32, h: u32, pixels: []const u8) void {
        self.updateAtlasRegionPitched(x, y, w, h, pixels, w * 4);
    }

    /// 同上，但源数据可以带着自己的行距（直接指图集内存，省一次逐像素拷贝）。
    /// `pixels` 必须指向这块区域的左上角像素，`pitch` 是整行字节数。
    pub fn updateAtlasRegionPitched(self: *Backend, x: u32, y: u32, w: u32, h: u32, pixels: [*]const u8, pitch: u32) void {
        const tex = self.atlas_tex orelse return;
        if (w == 0 or h == 0) return;
        const box = dx.Box{
            .left = x,
            .top = y,
            .front = 0,
            .right = x + w,
            .bottom = y + h,
            .back = 1,
        };
        const ctx = self.context;
        ctx.vtbl.UpdateSubresource(
            ctx,
            tex,
            0,
            @ptrCast(&box),
            @ptrCast(pixels),
            pitch,
            pitch * h,
        );
    }

    pub fn resize(self: *Backend, w: u32, h: u32) void {
        if (w == 0 or h == 0) return;
        self.width = w;
        self.height = h;
        self.destroySurfaces(); // ResizeBuffers 前必须放掉所有引用
        const hrr = self.swap.vtbl.ResizeBuffers(self.swap, 0, w, h, dx.DXGI_FORMAT_R8G8B8A8_UNORM, 0);
        if (!dx.succeeded(hrr)) {
            std.debug.print("ResizeBuffers failed hr=0x{x}\n", .{@as(u32, @bitCast(hrr))});
            return;
        }
        self.createSurfaces(w, h) catch |e| std.debug.print("recreate surfaces failed: {s}\n", .{@errorName(e)});
        // 拖动边框时 WM_SIZE 连发，每次都得真 resize（否则内容被 DWM 拉伸、露糊）。
        // canvas 尺寸变了必须重画一次，这一帧躲不掉；但"再补两帧整屏"可以等
        // 拖动结束（WM_EXITSIZEMOVE → requestResync）—— 那两帧只需重拷不需重画。
        self.resync = 1;
    }

    /// DXGI 记的 Present 次数（只证明"提交过"，不证明"内容对"，见坑 52）
    pub fn presentCount(self: *const Backend) u32 {
        return self.swap.lastPresentCount();
    }

    /// 拖动结束 / 其他"画面稳定了"的时机：补一次完整的整屏重拷（不重画）。
    pub fn requestResync(self: *Backend, n: u8) void {
        const cur = self.resync;
        const want = if (cur > n) cur else n;
        self.resync = want;
        if (self.flip) self.buf_full = true;
    }

    /// 还有缓冲（或 canvas 本身）没被完整画过：这期间不能"没变化就不出帧"，
    /// 否则那块缓冲一直是空白/旧画面
    pub fn needsFull(self: *const Backend) bool {
        if (!self.canvas_full) return true;
        if (self.resync > 0) return true;
        return self.buf_full;
    }

    /// sRGB 观感值 → 线性。和着色器里 srgb2lin 逐字同一公式，
    /// 清屏色走这一遍才不会在 sRGB 目标上双编码。
    fn srgb2lin(c: f32) f32 {
        return if (c <= 0.04045) c / 12.92 else std.math.pow(f32, (c + 0.055) / 1.055, 2.4);
    }

    /// 一帧：逐块脏区 scissor 清底 → 装配顶点 → 分段 Draw 进 canvas，
    /// 再把 canvas 内容同步进每一块后缓冲 → Present
    /// `ZFLY_COV_DUMP=1`：A/B 自检时把三张图落到 `_scratch\cov\`（见 `dumpCovImages`）。
    /// 只在第一次问的时候读环境，值不是 1 就一直关着。
    var g_cov_dump: u8 = 255; // 255 = 还没读过
    var g_cov_dump_n: u32 = 0;
    fn covDumpFromEnv() bool {
        if (g_cov_dump == 255) {
            g_cov_dump = 0;
            var buf: [16]u16 = undefined;
            const key = std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_COV_DUMP");
            if (GetEnvironmentVariableW(key, &buf, buf.len) > 0 and buf[0] == '1') g_cov_dump = 1;
        }
        return g_cov_dump == 1;
    }

    /// 32 位 BMP（BI_RGB，自下而上）。不用 PNG 是为了不引编码器：
    /// 探针产物只要人能看、能算，BMP 的代价是多占几 MB 磁盘。
    fn writeBgraBmp(path: []const u8, w: usize, h: usize, rgba: []const u8) void {
        var wbuf: [512]u16 = undefined;
        const n = std.unicode.utf8ToUtf16Le(&wbuf, path) catch return;
        if (n + 1 >= wbuf.len) return;
        wbuf[n] = 0;
        const f = CreateFileW(@ptrCast(&wbuf), 0x40000000, 1, null, 2, 0x80, null) orelse return;
        if (@intFromPtr(f) == std.math.maxInt(usize)) return; // INVALID_HANDLE_VALUE
        defer _ = CloseHandle(f);
        const row_bytes = w * 4;
        const img_size = row_bytes * h;
        var hdr: [54]u8 = @splat(0);
        hdr[0] = 'B';
        hdr[1] = 'M';
        std.mem.writeInt(u32, hdr[2..6], @intCast(54 + img_size), .little);
        std.mem.writeInt(u32, hdr[10..14], 54, .little);
        std.mem.writeInt(u32, hdr[14..18], 40, .little);
        std.mem.writeInt(i32, hdr[18..22], @intCast(w), .little);
        std.mem.writeInt(i32, hdr[22..26], @intCast(h), .little); // 正高度 = 自下而上
        std.mem.writeInt(u16, hdr[26..28], 1, .little);
        std.mem.writeInt(u16, hdr[28..30], 32, .little);
        std.mem.writeInt(u32, hdr[30..34], 0, .little); // BI_RGB
        std.mem.writeInt(u32, hdr[34..38], @intCast(img_size), .little);
        var written: u32 = 0;
        _ = WriteFile(f, &hdr, hdr.len, &written, null);
        const page = std.heap.page_allocator;
        const row = page.alloc(u8, row_bytes) catch return;
        defer page.free(row);
        var y: usize = 0;
        while (y < h) : (y += 1) {
            const src = rgba[(h - 1 - y) * row_bytes ..][0..row_bytes];
            var x: usize = 0;
            while (x < w) : (x += 1) {
                row[x * 4 + 0] = src[x * 4 + 2]; // B
                row[x * 4 + 1] = src[x * 4 + 1]; // G
                row[x * 4 + 2] = src[x * 4 + 0]; // R
                row[x * 4 + 3] = 255;
            }
            _ = WriteFile(f, row.ptr, @intCast(row_bytes), &written, null);
        }
    }

    /// A/B 自检第 1 步（`ZFLY_DIRTY_CHECK=1`）：把这一帧"部分重绘"的结果整幅存下来，
    /// 同时记下这帧用的脏区。下一帧会被强制整屏重绘，两次结果一比就知道漏了哪些像素。
    pub fn probeGrabA(self: *Backend, dirty: *const DirtySet, frame: u32) void {
        self.cov_a_frame = frame;
        const canvas = self.canvas orelse return;
        const stg = self.probeStage() orelse return;
        const w: usize = self.width;
        const h: usize = self.height;
        const n = w * h * 4;
        if (self.cov_a.len != n) {
            if (self.cov_a.len > 0) std.heap.page_allocator.free(self.cov_a);
            self.cov_a = std.heap.page_allocator.alloc(u8, n) catch return;
        }
        const box = dx.Box{ .left = 0, .top = 0, .front = 0, .right = @intCast(w), .bottom = @intCast(h), .back = 1 };
        self.context.vtbl.CopySubresourceRegion(self.context, stg, 0, 0, 0, 0, canvas, 0, @ptrCast(&box));
        var m: dx.MappedSubresource = undefined;
        const hr = self.context.vtbl.Map(self.context, stg, 0, dx.D3D11_MAP_READ, 0, &m);
        if (!dx.succeeded(hr) or m.data == null) return;
        const base: [*]const u8 = @ptrCast(m.data.?);
        const pitch: usize = m.row_pitch;
        var y: usize = 0;
        while (y < h) : (y += 1) {
            const row = base + y * pitch;
            @memcpy(self.cov_a[y * w * 4 ..][0 .. w * 4], row[0 .. w * 4]);
        }
        self.context.vtbl.UnMap(self.context, stg, 0);
        self.cov_a_dirty = dirty.*;
        self.cov_a_valid = true;
    }

    /// `ZFLY_COV_DUMP=1`：把 A/B 自检的三张图落盘到 `_scratch\cov\`：
    ///   `Na.bmp` 部分重绘那一帧（A）、`Nb.bmp` 紧接着的整屏重绘（B）、
    ///   `Nd.bmp` 差异图（红=硬差异 >cov_soft_max、蓝=噪声级差异、灰=脏区内的正常变化）。
    /// 为什么要图而不只是 ASCII 地形图：地形图一格 16px，分不清"旧数字残影"和
    /// "整条带压根没重画"，也没法跟消费方给的截图逐像素对齐位置（#9）。
    fn dumpCovImages(self: *Backend, stamp: u32) void {
        const canvas = self.canvas orelse return;
        const w: usize = self.width;
        const h: usize = self.height;
        if (self.cov_a.len != w * h * 4) return;
        const stg = self.probeStage() orelse return;
        const page = std.heap.page_allocator;
        const nb = page.alloc(u8, w * h * 4) catch return;
        defer page.free(nb);
        const nd = page.alloc(u8, w * h * 4) catch return;
        defer page.free(nd);
        const box = dx.Box{ .left = 0, .top = 0, .front = 0, .right = @intCast(w), .bottom = @intCast(h), .back = 1 };
        self.context.vtbl.CopySubresourceRegion(self.context, stg, 0, 0, 0, 0, canvas, 0, @ptrCast(&box));
        var m: dx.MappedSubresource = undefined;
        const hr = self.context.vtbl.Map(self.context, stg, 0, dx.D3D11_MAP_READ, 0, &m);
        if (!dx.succeeded(hr) or m.data == null) return;
        const base: [*]const u8 = @ptrCast(m.data.?);
        const pitch: usize = m.row_pitch;
        var y: usize = 0;
        while (y < h) : (y += 1) {
            @memcpy(nb[y * w * 4 ..][0 .. w * 4], (base + y * pitch)[0 .. w * 4]);
        }
        self.context.vtbl.UnMap(self.context, stg, 0);

        // 差异图：把"看得见的差"放大到能看，同时把脏区内的变化压成灰，
        // 免得每帧一大片正常滚动都被当成问题。
        y = 0;
        while (y < h) : (y += 1) {
            var x: usize = 0;
            while (x < w) : (x += 1) {
                const p = nb[(y * w + x) * 4 ..][0..4];
                const q = self.cov_a[(y * w + x) * 4 ..][0..4];
                const d0 = @abs(@as(i32, p[0]) - @as(i32, q[0]));
                const d1 = @abs(@as(i32, p[1]) - @as(i32, q[1]));
                const d2 = @abs(@as(i32, p[2]) - @as(i32, q[2]));
                const dmax = @max(d0, @max(d1, d2));
                var inside = false;
                var ri: usize = 0;
                while (ri < self.cov_a_dirty.count) : (ri += 1) {
                    const r = self.cov_a_dirty.rects[ri];
                    if (@as(i64, @intCast(x)) >= r.x0 and @as(i64, @intCast(x)) < r.x1 and
                        @as(i64, @intCast(y)) >= r.y0 and @as(i64, @intCast(y)) < r.y1)
                    {
                        inside = true;
                        break;
                    }
                }
                const o = nd[(y * w + x) * 4 ..][0..4];
                o[3] = 255;
                if (inside) {
                    // 脏区内：局部帧和整屏帧本该逐像素相等，不等就是"该画的地方也没画对"。
                    // 用绿色标出来，和"漏画"的红/蓝分开看。
                    o[0] = 0;
                    o[1] = if (dmax <= 2) 20 else @intCast(@min(255, dmax * 12));
                    o[2] = 0;
                } else if (dmax <= 2) {
                    o[0] = 0;
                    o[1] = 0;
                    o[2] = 0;
                } else if (dmax <= cov_soft_max) {
                    o[0] = 0;
                    o[1] = 0;
                    o[2] = @intCast(@min(255, dmax * 12));
                } else {
                    o[0] = @intCast(@min(255, dmax * 12));
                    o[1] = 0;
                    o[2] = 0;
                }
            }
        }

        _ = CreateDirectoryW(@ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("_scratch")), null);
        _ = CreateDirectoryW(@ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("_scratch\\cov")), null);
        var pa: [64]u8 = undefined;
        var pb: [64]u8 = undefined;
        var pd: [64]u8 = undefined;
        const na = std.fmt.bufPrint(&pa, "_scratch\\cov\\f{d}a.bmp", .{stamp}) catch return;
        const nbb = std.fmt.bufPrint(&pb, "_scratch\\cov\\f{d}b.bmp", .{stamp}) catch return;
        const ndd = std.fmt.bufPrint(&pd, "_scratch\\cov\\f{d}d.bmp", .{stamp}) catch return;
        writeBgraBmp(na, w, h, self.cov_a);
        writeBgraBmp(nbb, w, h, nb);
        writeBgraBmp(ndd, w, h, nd);
        std.debug.print("[cov] 存图 {s} / {s} / {s}（{d}x{d}）\n", .{ na, nbb, ndd, w, h });
    }

    /// A/B 自检第 2 步：整屏重绘之后和 A 逐像素比。
    ///   - 差异落在 A 帧的脏区里 → 本该变，不算问题；
    ///   - 差异落在脏区外 → **部分重绘漏掉的像素**，也就是 #9 说的残影本体。
    /// 这一对数字能直接判定"是脏区算漏"还是"脏区没错、清底/拷贝那边有鬼"。
    pub fn probeDiffA(self: *Backend) void {
        if (!self.cov_a_valid) return;
        self.cov_a_valid = false;
        const canvas = self.canvas orelse return;
        const stg = self.probeStage() orelse return;
        const w: usize = self.width;
        const h: usize = self.height;
        if (self.cov_a.len != w * h * 4) return;
        const box = dx.Box{ .left = 0, .top = 0, .front = 0, .right = @intCast(w), .bottom = @intCast(h), .back = 1 };
        self.context.vtbl.CopySubresourceRegion(self.context, stg, 0, 0, 0, 0, canvas, 0, @ptrCast(&box));
        var m: dx.MappedSubresource = undefined;
        const hr = self.context.vtbl.Map(self.context, stg, 0, dx.D3D11_MAP_READ, 0, &m);
        if (!dx.succeeded(hr) or m.data == null) return;
        const base: [*]const u8 = @ptrCast(m.data.?);
        const pitch: usize = m.row_pitch;

        var diff_in: u32 = 0;
        var diff_out: u32 = 0;
        // 脏区外的差异分两档：每通道都 ≤ 8 的算"噪声"（取整 / 1px 位移 / 混合次序），
        // 超过 8 的才算"真的漏画了一块内容"。实测同一画面重绘两遍就有一片 3 单位的
        // 差异，不分开的话 missed 会被噪声撑到几万，真信号（几百）直接看不见。
        var diff_soft: u32 = 0;
        var diff_hard: u32 = 0;
        var bx0: i32 = -1;
        var by0: i32 = -1;
        var bx1: i32 = 0;
        var by1: i32 = 0;
        var hx0: i32 = -1;
        var hy0: i32 = -1;
        var hx1: i32 = 0;
        var hy1: i32 = 0;
        // 脏区**内**的差异包围盒：局部帧和整屏帧本该在这里逐像素相等，
        // 不相等说明"该画的那块也没画对"，和漏画是两回事，得分开看。
        var ix0: i32 = -1;
        var iy0: i32 = -1;
        var ix1: i32 = 0;
        var iy1: i32 = 0;
        var worst_row: i32 = -1;
        var worst_row_n: u32 = 0;
        var fx: i32 = -1;
        var fy: i32 = -1;
        var fa = [4]u8{ 0, 0, 0, 0 };
        var fb = [4]u8{ 0, 0, 0, 0 };
        var y: usize = 0;
        while (y < h) : (y += 1) {
            const row = base + y * pitch;
            const arow = self.cov_a.ptr + y * w * 4;
            var row_out: u32 = 0;
            var x: usize = 0;
            while (x < w) : (x += 1) {
                const p = row + x * 4;
                const q = arow + x * 4;
                const d0 = @abs(@as(i32, p[0]) - @as(i32, q[0]));
                const d1 = @abs(@as(i32, p[1]) - @as(i32, q[1]));
                const d2 = @abs(@as(i32, p[2]) - @as(i32, q[2]));
                const dmax = @max(d0, @max(d1, d2));
                if (dmax <= 2) continue;
                var inside = false;
                var ri: usize = 0;
                while (ri < self.cov_a_dirty.count) : (ri += 1) {
                    const r = self.cov_a_dirty.rects[ri];
                    if (@as(i64, @intCast(x)) >= r.x0 and @as(i64, @intCast(x)) < r.x1 and
                        @as(i64, @intCast(y)) >= r.y0 and @as(i64, @intCast(y)) < r.y1)
                    {
                        inside = true;
                        break;
                    }
                }
                if (inside) {
                    diff_in += 1;
                    const xin: i32 = @intCast(x);
                    const yin: i32 = @intCast(y);
                    if (ix0 < 0 or xin < ix0) ix0 = xin;
                    if (iy0 < 0 or yin < iy0) iy0 = yin;
                    if (xin > ix1) ix1 = xin;
                    if (yin > iy1) iy1 = yin;
                    continue;
                }
                diff_out += 1;
                row_out += 1;
                const xi: i32 = @intCast(x);
                const yi: i32 = @intCast(y);
                if (dmax <= cov_soft_max) {
                    diff_soft += 1;
                    if (bx0 < 0 or xi < bx0) bx0 = xi;
                    if (by0 < 0 or yi < by0) by0 = yi;
                    if (xi > bx1) bx1 = xi;
                    if (yi > by1) by1 = yi;
                    continue;
                }
                diff_hard += 1;
                if (hx0 < 0 or xi < hx0) hx0 = xi;
                if (hy0 < 0 or yi < hy0) hy0 = yi;
                if (xi > hx1) hx1 = xi;
                if (yi > hy1) hy1 = yi;
                if (fx < 0) {
                    fx = xi;
                    fy = yi;
                    fa = .{ q[0], q[1], q[2], q[3] };
                    fb = .{ p[0], p[1], p[2], p[3] };
                }
            }
            if (row_out > worst_row_n) {
                worst_row_n = row_out;
                worst_row = @intCast(y);
            }
        }
        self.context.vtbl.UnMap(self.context, stg, 0);
        if (covDumpFromEnv()) {
            g_cov_dump_n += 1;
            self.dumpCovImages(g_cov_dump_n);
            var ri: usize = 0;
            while (ri < self.cov_a_dirty.count) : (ri += 1) {
                const r = self.cov_a_dirty.rects[ri];
                std.debug.print("[cov] #{d} 脏区[{d}] = ({d},{d}) {d}x{d}\n", .{ self.cov_a_frame, ri, r.x0, r.y0, r.x1 - r.x0, r.y1 - r.y0 });
            }
        }
        std.debug.print("[cov] #{d} A/B 差异 in_dirty={d} missed={d}（硬={d} 软={d}）脏区={d}块 内bbox=({d},{d} {d}x{d}) 硬bbox=({d},{d} {d}x{d}) 软bbox=({d},{d} {d}x{d}) 最脏行 y={d} 行内={d} 硬首处=({d},{d}) A=({d},{d},{d}) B=({d},{d},{d})\n", .{
            self.cov_a_frame,       diff_in,                diff_out,               diff_hard,              diff_soft,              self.cov_a_dirty.count,
            ix0,                    iy0,                    @max(0, ix1 - ix0 + 1), @max(0, iy1 - iy0 + 1), hx0,                    hy0,
            @max(0, hx1 - hx0 + 1), @max(0, hy1 - hy0 + 1), bx0,                    by0,                    @max(0, bx1 - bx0 + 1), @max(0, by1 - by0 + 1),
            worst_row,              worst_row_n,            fx,                     fy,                     fa[0],                  fa[1],
            fa[2],                  fb[0],                  fb[1],                  fb[2],
        });
        // 漏像素的地形图（每格 16×16）：'#' 满、'+' 过半、':' 零星、'.' 空。
        // 形状是判据：文字状的碎块 = 旧字没盖到；整条带 = 那块压根没重画。
        if (diff_out > 0) {
            const cw: usize = 16;
            const cols = (w + cw - 1) / cw;
            const rows = (h + cw - 1) / cw;
            const grid = std.heap.page_allocator.alloc(u32, cols * rows) catch return;
            defer std.heap.page_allocator.free(grid);
            @memset(grid, 0);
            // 原地图要按格计数，前面那趟只算了总量，所以再搬一次重扫（探针帧不心疼这一次拷贝）
            const stg2 = self.probeStage() orelse return;
            const box2 = dx.Box{ .left = 0, .top = 0, .front = 0, .right = @intCast(w), .bottom = @intCast(h), .back = 1 };
            self.context.vtbl.CopySubresourceRegion(self.context, stg2, 0, 0, 0, 0, canvas, 0, @ptrCast(&box2));
            var m2: dx.MappedSubresource = undefined;
            const hr2 = self.context.vtbl.Map(self.context, stg2, 0, dx.D3D11_MAP_READ, 0, &m2);
            if (dx.succeeded(hr2) and m2.data != null) {
                const b2: [*]const u8 = @ptrCast(m2.data.?);
                const p2: usize = m2.row_pitch;
                var y2: usize = 0;
                while (y2 < h) : (y2 += 1) {
                    const row2 = b2 + y2 * p2;
                    const arow2 = self.cov_a.ptr + y2 * w * 4;
                    var x2: usize = 0;
                    while (x2 < w) : (x2 += 1) {
                        const pp = row2 + x2 * 4;
                        const qq = arow2 + x2 * 4;
                        const e0 = @abs(@as(i32, pp[0]) - @as(i32, qq[0]));
                        const e1 = @abs(@as(i32, pp[1]) - @as(i32, qq[1]));
                        const e2 = @abs(@as(i32, pp[2]) - @as(i32, qq[2]));
                        if (e0 <= 2 and e1 <= 2 and e2 <= 2) continue;
                        var inside2 = false;
                        var rj: usize = 0;
                        while (rj < self.cov_a_dirty.count) : (rj += 1) {
                            const rr = self.cov_a_dirty.rects[rj];
                            if (@as(i64, @intCast(x2)) >= rr.x0 and @as(i64, @intCast(x2)) < rr.x1 and
                                @as(i64, @intCast(y2)) >= rr.y0 and @as(i64, @intCast(y2)) < rr.y1)
                            {
                                inside2 = true;
                                break;
                            }
                        }
                        if (inside2) continue;
                        grid[(y2 / cw) * cols + (x2 / cw)] += 1;
                    }
                }
                self.context.vtbl.UnMap(self.context, stg2, 0);
                std.debug.print("[cov] 地形图（每格 {d}px）:\n", .{cw});
                var gy: usize = 0;
                while (gy < rows) : (gy += 1) {
                    var line: [220]u8 = undefined;
                    var ln: usize = 0;
                    var gx: usize = 0;
                    while (gx < cols and ln < line.len) : (gx += 1) {
                        const c = grid[gy * cols + gx];
                        line[ln] = if (c == 0) '.' else if (c > cw * cw / 2) '#' else if (c > cw * cw / 8) '+' else ':';
                        ln += 1;
                    }
                    std.debug.print("      {s}\n", .{line[0..ln]});
                }
            }
        }
    }

    /// 探针 3 的整幅 staging：和 canvas 同尺寸、UNORM（同坑 50 的合法跨格式方向）
    fn probeStage(self: *Backend) ?*anyopaque {
        if (self.probe_stage) |s| return s;
        const sdesc: dx.Texture2DDesc = .{
            .width = self.width,
            .height = self.height,
            .mip_levels = 1,
            .array_size = 1,
            .format = dx.DXGI_FORMAT_R8G8B8A8_UNORM,
            .sample_count = 1,
            .sample_quality = 0,
            .usage = dx.D3D11_USAGE_STAGING,
            .bind_flags = 0,
            .cpu_access_flags = dx.D3D11_CPU_ACCESS_READ,
            .misc_flags = 0,
        };
        var st: ?*dx.Texture2D = null;
        const hr = self.device.vtbl.CreateTexture2D(self.device, &sdesc, null, &st);
        if (!dx.succeeded(hr) or st == null) {
            std.debug.print("[paint] 整幅 staging 建失败 hr=0x{x}\n", .{@as(u32, @bitCast(hr))});
            return null;
        }
        self.probe_stage = @ptrCast(st.?);
        return self.probe_stage;
    }

    /// 探针 3：把 canvas 整幅搬到 staging，逐像素统计某块里"和给定底色不一致"的点。
    /// 用在"只清底、不装图元"的帧上：off 必须为 0；不为 0 就是这块压根没被清到。
    fn scanBlockOff(self: *Backend, x0: i32, y0: i32, x1: i32, y1: i32, ref: [4]u8) ProbeStat {
        var res = ProbeStat{};
        const canvas = self.canvas orelse return res;
        const stg = self.probeStage() orelse return res;
        const w: i32 = @intCast(self.width);
        const h: i32 = @intCast(self.height);
        const cx0 = @max(0, @min(x0, w));
        const cy0 = @max(0, @min(y0, h));
        const cx1 = @max(cx0, @min(x1, w));
        const cy1 = @max(cy0, @min(y1, h));
        if (cx1 <= cx0 or cy1 <= cy0) return res;
        const box = dx.Box{ .left = 0, .top = 0, .front = 0, .right = @intCast(w), .bottom = @intCast(h), .back = 1 };
        self.context.vtbl.CopySubresourceRegion(self.context, stg, 0, 0, 0, 0, canvas, 0, @ptrCast(&box));
        var m: dx.MappedSubresource = undefined;
        const hr = self.context.vtbl.Map(self.context, stg, 0, dx.D3D11_MAP_READ, 0, &m);
        if (!dx.succeeded(hr) or m.data == null) return res;
        const base: [*]const u8 = @ptrCast(m.data.?);
        const pitch: usize = m.row_pitch;
        var y: i32 = cy0;
        while (y < cy1) : (y += 1) {
            const row = base + @as(usize, @intCast(y)) * pitch;
            var row_off: u32 = 0;
            var x: i32 = cx0;
            while (x < cx1) : (x += 1) {
                const p = row + @as(usize, @intCast(x)) * 4;
                const d0 = @abs(@as(i32, p[0]) - @as(i32, ref[0]));
                const d1 = @abs(@as(i32, p[1]) - @as(i32, ref[1]));
                const d2 = @abs(@as(i32, p[2]) - @as(i32, ref[2]));
                res.total += 1;
                if (d0 > 3 or d1 > 3 or d2 > 3) {
                    res.off += 1;
                    row_off += 1;
                    if (res.fx < 0) {
                        res.fx = x;
                        res.fy = y;
                    }
                }
            }
            if (row_off > res.worst_row_off) {
                res.worst_row_off = row_off;
                res.worst_row = y;
            }
        }
        self.context.vtbl.UnMap(self.context, stg, 0);
        return res;
    }

    pub fn render(self: *Backend, quads: []const Quad, clear: [4]f32, dirty: *const DirtySet) void {
        // 设备已经不可用：什么都别碰（字段全是野指针），等调用方重建或退出
        if (self.dead) return;
        const rtv = self.canvas_rtv orelse return;
        const canvas = self.canvas orelse return;
        // 不问 GetCurrentBackBufferIndex（这台机器的驱动恒回 0，见坑 49/50），
        // 也不自己数：三块后缓冲每帧一起补齐，轮到哪块呈现都是完整画面。
        const ctx = self.context;
        const tb0: u64 = if (self.bench_on) win32.nowNs() else 0;

        // canvas 是 sRGB 渲染目标，ClearRenderTargetView 会把入参再编码一次：
        // 直接喂 sRGB 观感值等于双编码，整屏会发灰（详情页换页时暴露的就是这个）。
        // 清屏色先转线性，和顶点着色器里的 srgb2lin 同一口径。
        var clr_lin = [4]f32{ srgb2lin(clear[0]), srgb2lin(clear[1]), srgb2lin(clear[2]), clear[3] };

        const wpx: f32 = @floatFromInt(self.width);
        const hpx: f32 = @floatFromInt(self.height);
        const sw: i32 = @intCast(self.width);
        const sh: i32 = @intCast(self.height);

        const vp: dx.Viewport = .{
            .top_left_x = 0,
            .top_left_y = 0,
            .width = wpx,
            .height = hpx,
            .min_depth = 0,
            .max_depth = 1,
        };
        ctx.vtbl.OMSetRenderTargets(ctx, 1, &rtv, null);
        ctx.vtbl.RSSetViewports(ctx, 1, &vp);
        ctx.vtbl.OMSetBlendState(ctx, self.blend, null, 0xFFFFFFFF);
        ctx.vtbl.IASetInputLayout(ctx, self.layout);
        ctx.vtbl.IASetPrimitiveTopology(ctx, dx.D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        ctx.vtbl.VSSetShader(ctx, self.vs, null, 0);
        ctx.vtbl.PSSetShader(ctx, self.ps, null, 0);
        // 图集常驻 t0；外部纹理只借 t1，按 batch 切换（SM5.0 不能动态索引跨槽 SRV）
        if (self.atlas_srv) |a| {
            var s: ?*dx.ShaderResourceView = a;
            ctx.vtbl.PSSetShaderResources(ctx, 0, 1, &s);
        }
        if (self.image_sampler) |s0| {
            var s: ?*dx.SamplerState = s0;
            ctx.vtbl.PSSetSamplers(ctx, 1, 1, &s);
        }

        // 「重画」和「重拷」是两件事，别混在一个 force_full 里：
        //   need_repaint —— canvas 本身要重画（新建 / resize 换了 canvas / 整屏变化）；
        //   full_sync    —— canvas 内容有效，只是后缓冲还得再整屏同步一遍（resync 补帧）。
        // resize 后 canvas 换了、必须重画一次，但后面补的那几帧 canvas 已经是对的，
        // 只重拷就够了 —— 在这台双核机上一帧整屏重画 3 ms 量级，白画两次不值（坑 51）。
        const need_repaint = !self.canvas_full or !self.flip or dirty.full;
        const full_sync = need_repaint or self.resync > 0;
        if (need_repaint) self.canvas_full = true;
        if (full_sync and self.flip) self.buf_full = true;
        // 需要整屏：need_repaint，或者块数多到"分开清+分开拷"已经不划算了
        const n_src: usize = if (need_repaint) 1 else if (self.resync > 0) 0 else dirty.count;
        var vi_total: usize = 0;
        var nq_total: u32 = 0;
        var batches: u32 = 0;
        var copy_bytes: u64 = 0;
        var serial: usize = 0;
        var order: u32 = 0;

        while (order < n_src) : (order += 1) {
            const src: dirty_mod.Rect = if (need_repaint) .{ .x0 = 0, .y0 = 0, .x1 = sw, .y1 = sh } else dirty.rects[order];
            const clip: dx.ScissorRect = .{
                .left = @max(0, src.x0),
                .top = @max(0, src.y0),
                .right = @min(sw, src.x1),
                .bottom = @min(sh, src.y1),
            };
            if (clip.right <= clip.left or clip.bottom <= clip.top) continue;

            const is_full = clip.left == 0 and clip.top == 0 and clip.right == sw and clip.bottom == sh;

            // ---- 顶点装配：只装和这块脏区相交的图元 ----
            var vi: usize = 0;
            var nq: u32 = 0;
            const cx0: f32 = @floatFromInt(clip.left);
            const cy0: f32 = @floatFromInt(clip.top);
            const cx1: f32 = @floatFromInt(clip.right);
            const cy1: f32 = @floatFromInt(clip.bottom);

            if (max_quads > 0) {
                if (!is_full) {
                    // 部分重绘不能 ClearRenderTargetView（它不受 scissor 约束，会整屏清掉），
                    // 先在 scissor 内铺一块全屏底色 quad 把这块刷回底色
                    const cc: [4]f32 = if (self.paint_probe == 1) .{ 1, 0, 1, 1 } else clear;
                    // ex/ey 必须是像素半宽半高：PS 的 SDF 覆盖率 cov = saturate(0.5 - d)，
                    // 传 0.5 会让 d 在整屏范围内只落到 -0.5..0，cov 变成 0.5~1 的渐变，
                    // 于是这块"清底"实际是半透明涂抹，旧内容在没被图元盖住的缝里留成残影。
                    emitQuad(self.scratch.ptr, -1, 1, 1, -1, .{ 0.5, 0.5, 0.5, 0.5 }, 0, cc, cc, 0, wpx * 0.5, hpx * 0.5, .{ 0, 0, 0, 0 }, 0, 0);
                    vi = 6;
                    nq = 1;
                    self.quad_tex[0] = 0;
                }
            }

            for (quads) |q| {
                if (nq >= max_quads) break;
                // 探针 1/3：只清底、不装图元
                if (self.paint_probe == 1 or self.paint_probe == 3) continue;
                if (!is_full) {
                    if (q.x + q.w <= cx0 or q.x >= cx1 or q.y + q.h <= cy0 or q.y >= cy1) continue;
                }
                const extent: f32 = if (q.radius > 0) @min(@min(q.w, q.h) * 0.5, q.radius) else 0;
                const uvv = q.uv orelse .{ 0.5, 0.5, 0.5, 0.5 };
                // 纹理编码：0 纯色、1 图集、2+n 外部第 n 槽（外部纹理优先于 uv）
                const tex_enc: u16 = if (self.paint_probe == 2) 0 else if (q.tex != 0) q.tex + 1 else if (q.uv != null) 1 else 0;
                const texf: f32 = @floatFromInt(tex_enc);
                // 三通道字打上高位标记：它要走独立的混合态 + ps_ct，编码值本身仍是"图集"
                const is_ct = q.ct and self.blend_ct != null and self.ps_ct != null;
                if (nq < max_quads) self.quad_tex[nq] = tex_enc | (if (is_ct) ct_bit else 0);
                const l: f32 = (q.x / wpx) * 2.0 - 1.0;
                const t: f32 = 1.0 - (q.y / hpx) * 2.0;
                const r: f32 = ((q.x + q.w) / wpx) * 2.0 - 1.0;
                const b: f32 = 1.0 - ((q.y + q.h) / hpx) * 2.0;
                const ex = q.w * 0.5;
                const ey = q.h * 0.5;
                // 描边只对纯色块有意义（图集图元本身自带边缘）
                const bw: f32 = if (q.uv == null) q.border_w else 0;
                const bc: u32 = if (bw > 0) packRGBA(q.border_col) else 0;
                emitQuad(
                    self.scratch.ptr + vi,
                    l,
                    t,
                    r,
                    b,
                    uvv,
                    texf,
                    q.color,
                    q.color2 orelse q.color,
                    extent,
                    ex,
                    ey,
                    q.clip orelse .{ 0, 0, 0, 0 },
                    bw,
                    bc,
                );
                vi += 6;
                nq += 1;
            }

            // ---- 提交这一段 ----
            if (is_full) {
                ctx.vtbl.RSSetState(ctx, self.rs_no_scissor);
                ctx.vtbl.ClearRenderTargetView(ctx, rtv, &clr_lin);
            } else {
                ctx.vtbl.RSSetState(ctx, self.rs_scissor);
                ctx.vtbl.RSSetScissorRects(ctx, 1, &clip);
            }
            // 每段开头复位成常规档：混合态与 PS 在段循环外只设过一次，
            // 上一段尾部如果停在 ct 档（最后一批是三通道字），这里不复位就会把整段带歪
            ctx.vtbl.OMSetBlendState(ctx, self.blend, null, 0xFFFFFFFF);
            ctx.vtbl.PSSetShader(ctx, self.ps, null, 0);

            if (vi > 0) {
                const stride: u32 = @sizeOf(Vertex);
                const offset: u32 = 0;
                // vbuf 单块 4096 顶点：切段必须取 6 的整数倍，否则跨块时三角形被切开
                const chunk_cap: u32 = batch_vertices - (batch_vertices % 6);

                var qi: u32 = 0;
                var off: usize = 0;
                var cur_key: u16 = 0; // 当前 t1 的绑定：0 = 空（纯色和图集都走 t0，不用切）
                // 当前是不是三通道段：混合态和 PS 都跟着它走，所以它也是分段键的一部分
                var cur_ct: bool = false;
                while (qi < nq) {
                    const raw: u16 = self.quad_tex[qi];
                    const is_ct: bool = (raw & ct_bit) != 0;
                    const enc: u16 = raw & ~ct_bit;
                    // 分组键只认"外部纹理槽"：纯色(0) 与图集(1) 共用 t0，不能拆成两个 batch
                    const key: u16 = if (enc >= 2) enc else 0;
                    var qj: u32 = qi + 1;
                    while (qj < nq) : (qj += 1) {
                        const r2 = self.quad_tex[qj];
                        if (((r2 & ct_bit) != 0) != is_ct) break;
                        const e2: u16 = r2 & ~ct_bit;
                        if ((if (e2 >= 2) e2 else 0) != key) break;
                    }

                    // 三通道段：换混合态 + 换 PS（两者必须成对切，双源混合对着普通 PS 是未定义行为）
                    if (is_ct != cur_ct) {
                        if (is_ct) {
                            ctx.vtbl.OMSetBlendState(ctx, self.blend_ct, null, 0xFFFFFFFF);
                            ctx.vtbl.PSSetShader(ctx, self.ps_ct, null, 0);
                        } else {
                            ctx.vtbl.OMSetBlendState(ctx, self.blend, null, 0xFFFFFFFF);
                            ctx.vtbl.PSSetShader(ctx, self.ps, null, 0);
                        }
                        cur_ct = is_ct;
                    }

                    if (key != cur_key) {
                        var bind_srv: ?*dx.ShaderResourceView = null;
                        if (key >= 2) {
                            bind_srv = self.image_srv[key - 2];
                            if (bind_srv == null) {
                                // 槽刚好在这帧被回收：这一撮 quad 直接跳过，别画到空 SRV
                                off += @as(usize, qj - qi) * 6;
                                qi = qj;
                                continue;
                            }
                        }
                        // enc < 2 时 bind_srv 为 null：解绑 t1，图集继续走 t0
                        ctx.vtbl.PSSetShaderResources(ctx, 1, 1, &bind_srv);
                        cur_key = key;
                    }

                    var left: u32 = (qj - qi) * 6;
                    while (left > 0) {
                        const chunk: u32 = @min(left, chunk_cap);
                        const vb = self.vbufs[serial % batch_count];
                        serial += 1;

                        var mapped: dx.MappedSubresource = undefined;
                        const hr = ctx.vtbl.Map(ctx, @ptrCast(vb), 0, dx.D3D11_MAP_WRITE_DISCARD, 0, &mapped);
                        if (!dx.succeeded(hr) or mapped.data == null) return;
                        const dst: [*]Vertex = @ptrCast(@alignCast(mapped.data.?));
                        @memcpy(dst[0..chunk], self.scratch[off .. off + chunk]);
                        ctx.vtbl.UnMap(ctx, @ptrCast(vb), 0);

                        ctx.vtbl.IASetVertexBuffers(ctx, 0, 1, &vb, &stride, &offset);
                        ctx.vtbl.Draw(ctx, chunk, 0);
                        off += chunk;
                        left -= chunk;
                        batches += 1;
                    }
                    qi = qj;
                }
            }

            vi_total += vi;
            nq_total += nq;
        }
        const tb_draw: u64 = if (self.bench_on) win32.nowNs() else 0;

        // ---- 同步到当前后缓冲 ----
        // flip 模型 Present 的是整幅缓冲，而每次只往"当前那块"回传本帧脏区，
        // 其余两块就停在更早的画面上 —— 轮到它们呈现时就是滚动后的满屏重影。
        // ---- 同步到后缓冲 ----
        // 这里放弃"脏区补丁"，改成每帧整屏拷一次，原因有两条，都是这台机器实测出来的：
        //   1. flip 交换链 Present 之后，后缓冲那块的内容不可复用（补丁打在上一层
        //      画面上，第二轮呈现时就是"只剩刚补的那一小块"，实测整屏除 HUD 全黑）；
        //   2. 三块里只有"当前那块"真收下写入，另外两块静默作废（坑 53）。
        // 两条合起来只剩一个可行解：每帧把 canvas 整屏拷进当前块。
        // 代价是一次 1100×720 的 blit（约 3 MB，实测 render +1.3 ms），
        // 换来的是任何帧、任何块、任何时机都对 —— 比猜测轮转便宜。
        // 整屏同步只能走 CopySubresourceRegion：canvas 是 _SRGB、后缓冲是 UNORM，
        // CopyResource 要求两边格式完全一致，跨 sRGB 会静默失败（坑 50）。
        const n_blit: u32 = 1;

        // 实验：只拷本帧脏区包围盒（`ZFLY_BLIT_DIRTY=1`）。整屏那段的前提是
        // "后缓冲跨帧不可复用"，这里就是拿实验去证它。
        // 2026-12-10 实测结论：**证不了省，反而证死了**。开着滚一轮再截图，
        // 右侧整片变黑、顶部还挂着上一帧 HUD 的一行 —— 脏区以外确实没有内容，
        // 后缓冲就是不复用。对照组（整屏）同一脚本下画面完全正常。
        // 耗时上也没占便宜：脏区版 blit 446 µs，整屏版 169 µs（区域小了反而更贵，
        // 老驱动上非整幅的 CopySubresourceRegion 走的是另一条路径）。
        // 所以开关默认关，留在这里只是为了将来换机器 / 换驱动时一键复测。
        const blit_box: dx.Box = blk: {
            if (self.blit_dirty and !full_sync and !self.buf_full and dirty.count > 0) {
                var bb = dirty.rects[0];
                var ri: usize = 1;
                while (ri < dirty.count) : (ri += 1) bb = bb.mergeWith(dirty.rects[ri]);
                const x0: i32 = @min(@max(bb.x0, 0), sw);
                const y0: i32 = @min(@max(bb.y0, 0), sh);
                const x1: i32 = @min(@max(bb.x1, x0), sw);
                const y1: i32 = @min(@max(bb.y1, y0), sh);
                if (x1 > x0 and y1 > y0) {
                    break :blk dx.Box{ .left = @intCast(x0), .top = @intCast(y0), .front = 0, .right = @intCast(x1), .bottom = @intCast(y1), .back = 1 };
                }
            }
            break :blk dx.Box{ .left = 0, .top = 0, .front = 0, .right = @intCast(sw), .bottom = @intCast(sh), .back = 1 };
        };
        const blit_px: u64 = @as(u64, @intCast(blit_box.right - blit_box.left)) * @as(u64, @intCast(blit_box.bottom - blit_box.top));
        // 拷贝前必须把 canvas 从 RTV 解绑：D3D11 规范里"读一个仍绑定为输出的资源"
        // 是未定义行为，这台老驱动对它的处理可能是"部分块被吞"——正好对得上
        // verify 看到的现象（一块有内容、两块全 0）。
        ctx.vtbl.OMSetRenderTargets(ctx, 0, null, null);
        var bi: u32 = 0;
        while (bi < n_blit) : (bi += 1) {
            var braw: ?*anyopaque = null;
            const hrb = self.swap.vtbl.GetBuffer(self.swap, bi, &dx.IID_ID3D11Texture2D, &braw);
            if (!dx.succeeded(hrb) or braw == null) {
                if (dx.deviceLostHr(hrb)) self.lost = true;
                // 别静默吞掉：画面"不动了"时这是第一嫌疑人
                if (self.warn_buffer < 3) {
                    self.warn_buffer += 1;
                    std.debug.print("[swap] GetBuffer({d}) failed: hr=0x{x}\n", .{ bi, @as(u32, @bitCast(hrb)) });
                }
                continue;
            }
            const back = braw.?;
            _ = ctx.vtbl.CopySubresourceRegion(ctx, back, 0, 0, 0, 0, canvas, 0, @ptrCast(&blit_box));
            copy_bytes += blit_px * 4;
            rel(back); // Present 前必须放掉所有后缓冲引用
        }
        self.buf_full = false;
        self.buf_dirty.reset();

        const tb_blit: u64 = if (self.bench_on) win32.nowNs() else 0;
        const hr_present = self.swap.vtbl.Present(self.swap, 1, 0);
        if (self.bench_on) {
            self.bench_draw_ns = tb_draw - tb0;
            self.bench_blit_ns = tb_blit - tb_draw;
            self.bench_present_ns = win32.nowNs() - tb_blit;
        }
        if (self.resync > 0) self.resync -= 1;
        // 延迟 2 帧的纹理回收队列：Present 之后推一档，2 帧前的 SRV 才算真没人用了
        self.tickImageReleases();
        if (!dx.succeeded(hr_present) and self.warn_present < 3) {
            self.warn_present += 1;
            std.debug.print("[swap] present failed: hr=0x{x}\n", .{@as(u32, @bitCast(hr_present))});
        }
        // 设备丢失只认 DXGI 那几个码：`hr_present` 失败也可能只是这一帧的参数问题，
        // 那种情况下重建设备纯属白折腾，还会把整张图集重传一遍。
        self.last_present_hr = hr_present;
        if (dx.deviceLostHr(hr_present)) {
            self.lost = true;
            std.debug.print("[gpu] Present 报设备丢失 hr=0x{x}\n", .{@as(u32, @bitCast(hr_present))});
        }

        // 启动 / resize 后的一次性自检：读回几个像素和后缓冲对账（不符就自愈）
        if (self.verify_due) self.verifySurfaces();

        // 探针 3：清底回读。这一帧只清底、没装图元，所以块内每个像素都该是底色；
        // 不一致的那些就是"上一帧留下来的像素"，也就是 #9 的残影本体。
        if (self.paint_probe == 3 and !need_repaint and dirty.count > 0 and !dirty.full) {
            const ref: [4]u8 = .{ u8of(clear[0]), u8of(clear[1]), u8of(clear[2]), 255 };
            var ri: usize = 0;
            while (ri < dirty.count) : (ri += 1) {
                const rr = dirty.rects[ri];
                const st = self.scanBlockOff(rr.x0, rr.y0, rr.x1, rr.y1, ref);
                if (st.total == 0) continue;
                const pct: f64 = 100.0 * @as(f64, @floatFromInt(st.off)) / @as(f64, @floatFromInt(st.total));
                std.debug.print("[paint] blk{d} ({d},{d} {d}x{d}) off={d}/{d} ({d:.2}%) 首处=({d},{d}) 最脏行 y={d} off={d}\n", .{
                    ri, rr.x0, rr.y0, rr.w(), rr.h(), st.off, st.total, pct, st.fx, st.fy, st.worst_row, st.worst_row_off,
                });
            }
        }

        const bb = if (dirty.full) dirty_mod.Rect{ .x0 = 0, .y0 = 0, .x1 = sw, .y1 = sh } else dirty.bounds();
        self.stats = .{
            .quads = nq_total,
            .vertices = @intCast(vi_total),
            .batches = batches,
            .dirty_rects = if (dirty.full) 1 else @intCast(dirty.count),
            .dirty_px = if (dirty.full) @as(i64, sw) * @as(i64, sh) else dirty.pixelCount(),
            .dirty_x = bb.x0,
            .dirty_y = bb.y0,
            .dirty_w = bb.w(),
            .dirty_h = bb.h(),
            .full = dirty.full,
            .copy_bytes = copy_bytes,
        };
    }
};

test "releaseTexture 延迟 2 帧才真正释放" {
    // 只测延迟回收状态机：真建一张纹理 + SRV 塞进池里，确认 countdown 走完才清槽。
    // 提前释放 = 三缓冲下本帧刚提交的 batch 还在 GPU 队列里引用这个 SRV（坑 69）。
    var dev: ?*dx.Device = null;
    var ctx: ?*dx.Context = null;
    var fl: u32 = 0;
    const levels = [_]u32{dx.D3D_FEATURE_LEVEL_11_0};
    var hr = dx.D3D11CreateDevice(null, dx.D3D_DRIVER_TYPE_HARDWARE, null, 0, &levels, levels.len, dx.D3D11_SDK_VERSION, &dev, &fl, &ctx);
    if (!dx.succeeded(hr)) {
        hr = dx.D3D11CreateDevice(null, dx.D3D_DRIVER_TYPE_WARP, null, 0, &levels, levels.len, dx.D3D11_SDK_VERSION, &dev, &fl, &ctx);
    }
    if (!dx.succeeded(hr) or dev == null or ctx == null) return error.SkipZigTest;
    defer {
        _ = ctx.?.vtbl.Release(ctx.?);
        _ = dev.?.vtbl.Release(dev.?);
    }

    const desc = dx.Texture2DDesc{
        .width = 1,
        .height = 1,
        .mip_levels = 1,
        .array_size = 1,
        .format = dx.DXGI_FORMAT_R8G8B8A8_UNORM,
        .sample_count = 1,
        .sample_quality = 0,
        .usage = dx.D3D11_USAGE_DEFAULT,
        .bind_flags = dx.D3D11_BIND_SHADER_RESOURCE,
        .cpu_access_flags = 0,
        .misc_flags = 0,
    };
    var tex: ?*dx.Texture2D = null;
    const hr2 = dev.?.vtbl.CreateTexture2D(dev.?, &desc, null, &tex);
    if (!dx.succeeded(hr2) or tex == null) return error.CreateTextureFailed;
    var srv: ?*dx.ShaderResourceView = null;
    const hr3 = dev.?.vtbl.CreateShaderResourceView(dev.?, @ptrCast(tex.?), null, &srv);
    if (!dx.succeeded(hr3) or srv == null) return error.CreateSrvFailed;

    var b: Backend = undefined;
    b.image_tex = @splat(null);
    b.image_srv = @splat(null);
    b.image_countdown = @splat(0);
    b.image_tex[0] = tex.?;
    b.image_srv[0] = srv.?;

    b.releaseTexture(1);
    try std.testing.expectEqual(@as(u8, 2), b.image_countdown[0]);
    try std.testing.expect(b.image_tex[0] != null);

    b.tickImageReleases();
    try std.testing.expectEqual(@as(u8, 1), b.image_countdown[0]);
    try std.testing.expect(b.image_tex[0] != null);

    b.tickImageReleases();
    try std.testing.expectEqual(@as(u8, 0), b.image_countdown[0]);
    try std.testing.expect(b.image_tex[0] == null);
    try std.testing.expect(b.image_srv[0] == null);
}

test "池状态：used / pending_free / free_ready 互斥且加起来等于上限" {
    // 产品靠这四个数决定"这屏还能不能再塞图"，数错一个就会白回滚或者空转等帧。
    var tex: [8]?*anyopaque = @splat(null);
    var cd: [8]u8 = @splat(0);

    tex[0] = @ptrFromInt(0x1000); // 活着、可画
    tex[1] = @ptrFromInt(0x2000); // 活着
    tex[2] = @ptrFromInt(0x3000); // 已排队释放，还在等那 2 帧
    cd[2] = 2;
    // 槽 3 空但倒计时没走完：既不算 used，也还不算 free_ready
    cd[3] = 1;

    const st = Backend.poolStatOf(8, &tex, &cd);
    try std.testing.expectEqual(@as(u16, 8), st.limit);
    try std.testing.expectEqual(@as(u16, 2), st.used);
    try std.testing.expectEqual(@as(u16, 1), st.pending_free);
    try std.testing.expectEqual(@as(u16, 4), st.free_ready); // 4,5,6,7
    try std.testing.expectEqual(@as(u16, 8), st.used + st.pending_free + st.free_ready + 1); // +1 = 槽 3 在途

    // 上限 2 时只看前两个槽：后面的活着也不算进池子
    const st2 = Backend.poolStatOf(2, &tex, &cd);
    try std.testing.expectEqual(@as(u16, 2), st2.used);
    try std.testing.expectEqual(@as(u16, 0), st2.pending_free);
    try std.testing.expectEqual(@as(u16, 0), st2.free_ready);
}

test "setImageLimit 夹在 1..max_image_textures，且不搬动在用的槽" {
    var b: Backend = undefined;
    b.image_tex = @splat(null);
    b.image_countdown = @splat(0);
    b.image_limit = default_image_limit;

    b.setImageLimit(0);
    try std.testing.expectEqual(@as(u16, 1), b.image_limit);
    b.setImageLimit(9999);
    try std.testing.expectEqual(max_image_textures, b.image_limit);

    // 缩到 1 时，编号 5 的活槽照样能被 releaseTexture 认出来
    b.image_limit = 1;
    b.image_tex[4] = @ptrFromInt(0x5000);
    b.releaseTexture(5);
    try std.testing.expectEqual(@as(u8, 2), b.image_countdown[4]);
}

test "deviceLostHr 只认 DXGI 的设备级错误" {
    // 这张表是"要不要重建整条管线"的唯一判据，错一个就会在普通调用失败时
    // 白拆一次设备（图集重传、纹理全废），代价很高。
    const removed = [_]dx.HRESULT{
        dx.DXGI_ERROR_DEVICE_REMOVED,
        dx.DXGI_ERROR_DEVICE_RESET,
        dx.DXGI_ERROR_DEVICE_HUNG,
        dx.DXGI_ERROR_DRIVER_INTERNAL_ERROR,
    };
    for (removed) |hr| try std.testing.expect(dx.deviceLostHr(hr));

    // 这几个都是"这次调用不行"，不是"设备没了"
    const local = [_]dx.HRESULT{
        0, // S_OK
        1, // S_FALSE
        @bitCast(@as(u32, 0x80070057)), // E_INVALIDARG
        @bitCast(@as(u32, 0x887A0001)), // DXGI_ERROR_INVALID_CALL
        @bitCast(@as(u32, 0x887A0004)), // DXGI_ERROR_UNSUPPORTED
    };
    for (local) |hr| try std.testing.expect(!dx.deviceLostHr(hr));
}

test "deinit 幂等：拆过一次就不再拆第二次" {
    // 重建失败时 `recreate` 已经把对象拆了但没建起来，App 的 destroy 还会再调
    // 一次 deinit —— 那里必须是无操作，否则就是对着野指针 release。
    // 这里只验状态机：拿一个"已标记 dead"的壳，deinit 不能碰里面任何指针。
    var b: Backend = undefined;
    b.dead = true;
    b.device = @ptrFromInt(0x1000);
    b.context = @ptrFromInt(0x2000);
    b.swap = @ptrFromInt(0x3000);
    b.deinit(); // 真去 release 会立刻崩
    try std.testing.expect(b.dead);
}
