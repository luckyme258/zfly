//! 文字层：字形栅格化 + 图集烘焙 + 排版。
//!
//! 字形来源是 GDI 的 GetGlyphOutline(GGO_GRAY8_BITMAP)——真正的 8 位灰度。
//! （不用 IDWriteGlyphRunAnalysis：它在 GDI 渲染模式下只吐 CLEARTYPE_3x1，
//! 三通道平均会把笔画横向抹掉约 1/3 像素。）
//!
//! 质量策略（对应「苹果渲染思路」的档 1）：
//!   1. 超采样：按 4 倍字号建 HFONT，取 4x 灰度再 4x4 box 平均回逻辑像素。
//!      GDI 的字体引擎在 4x 尺寸下的 hinting/网格适配被平均掉，缩回来接近
//!      「不做 hinting 的覆盖率」，这是最省事的一次质量跃升。
//!   2. 分相位：把 pen 的水平小数部分量化成 1/4 像素，4 个相位各烘一份位图。
//!      采样窗口的 4x 起点跟着相位平移，所以字形内容已经包含亚像素渲染，
//!      顶点还留在整数像素上（1:1 采样、永不插值）。
//!   3. gamma：早期没有 sRGB 后缓冲，明暗混合发生在 sRGB 数值空间里，50% 覆盖率
//!      上屏偏细，于是拿 pow(0.78) 提亮当补丁。M5 后期（#29）后缓冲换成
//!      *_UNORM_SRGB、颜色在线性空间混合，覆盖率本身就是线性量，补丁已撤。
const std = @import("std");
const win32 = @import("../win32/window.zig");
const atlas = @import("../d3d11_backend/atlas.zig");
const backend_mod = @import("../d3d11_backend/backend.zig");
const raster = @import("raster.zig");
const Quad = backend_mod.Quad;

const POINT = extern struct { x: i32, y: i32 };

/// GLYPHMETRICS
/// GDI SIZE（GetTextExtentPoint32W 的出参）
const GdiSize = extern struct { cx: i32, cy: i32 };

const GlyphMetrics = extern struct {
    blackBoxX: u32,
    blackBoxY: u32,
    origin: POINT,
    cellIncX: i16,
    cellIncY: i16,
};

const Fixed = extern struct { fract: u16, value: i16 };
/// MAT2：字形变换矩阵，用单位矩阵
const Mat2 = extern struct { eM11: Fixed, eM12: Fixed, eM21: Fixed, eM22: Fixed };

const LogFont = extern struct {
    height: i32,
    width: i32,
    escapement: i32,
    orientation: i32,
    weight: i32,
    italic: u8,
    underline: u8,
    strike_out: u8,
    char_set: u8,
    out_precision: u8,
    clip_precision: u8,
    quality: u8,
    pitch_and_family: u8,
    face_name: [32]u16,
};

/// TEXTMETRICW
const TextMetrics = extern struct {
    height: i32,
    ascent: i32,
    descent: i32,
    internal_leading: i32,
    external_leading: i32,
    ave_char_width: i32,
    max_char_width: i32,
    weight: i32,
    overhang: i32,
    digitized_aspect_x: i32,
    digitized_aspect_y: i32,
    first_char: u16,
    last_char: u16,
    default_char: u16,
    break_char: u16,
    italic: u8,
    underlined: u8,
    struck_out: u8,
    pitch_and_family: u8,
    char_set: u8,
};

comptime {
    std.debug.assert(@sizeOf(GlyphMetrics) == 20);
    std.debug.assert(@sizeOf(LogFont) == 92);
    std.debug.assert(@sizeOf(TextMetrics) == 60);
}

const GGO_GRAY8_BITMAP: u32 = 6;
/// 只要度量、不要位图（不走光栅化）
const GGO_METRICS: u32 = 0;
/// TrueType 原生轮廓：字体单位、**未 hinting**（P3 的首选入口）
const GGO_NATIVE: u32 = 11;
/// 带曲线结构的轮廓（设备单位）。GGO_NATIVE 被驱动拒绝时的兜底
const GGO_BEZIER: u32 = 3;
const ANTIALIASED_QUALITY: u8 = 4;
const DEFAULT_CHARSET: u8 = 1;

/// 超采样倍数。4x 同时换来 1/4 像素的相位精度：想把 pen 的小数部分做成
/// 4 个相位，采样网格的步长就得是 1/4 像素。
const SS: u32 = 4;
const SSF: f32 = 4.0;

/// 字号量化：落到 1/4 像素（正好是超采样 SS=4 的一个采样点）。
/// 旧版量化到整像素，125% / 175% 这类非整数 DPI 下字号只能 round 到邻档，
/// 标题与正文的相对档差被压掉（12→15 和 13→16 只差 1px），观感就是「字号跳档」。
/// 改用 1/4 像素粒度后绝大多数 size_px 都能精确表示；s=1.00 时与原值完全等价，无回归。
inline fn sizeQ4(size_px: f32) u16 {
    return @intFromFloat(@max(4.0, @round(size_px * 4.0)));
}
/// 水平相位档数（= 1/4 像素）
const PHASES: u32 = 4;

extern "gdi32" fn CreateCompatibleDC(dc: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "gdi32" fn CreateFontIndirectW(lf: *const LogFont) callconv(.winapi) ?*anyopaque;
extern "gdi32" fn SelectObject(dc: ?*anyopaque, obj: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "gdi32" fn GetGlyphOutlineW(dc: ?*anyopaque, ch: u32, format: u32, gm: *GlyphMetrics, cb: u32, buf: ?*anyopaque, mat: *const Mat2) callconv(.winapi) u32;
extern "gdi32" fn GetTextExtentPoint32W(dc: ?*anyopaque, s: [*]const u16, c: i32, out: *GdiSize) callconv(.winapi) i32;
extern "gdi32" fn GetTextMetricsW(dc: ?*anyopaque, tm: *TextMetrics) callconv(.winapi) i32;
extern "gdi32" fn GetOutlineTextMetricsW(dc: ?*anyopaque, cb: u32, otm: ?*anyopaque) callconv(.winapi) u32;
extern "gdi32" fn DeleteObject(obj: ?*anyopaque) callconv(.winapi) i32;
extern "gdi32" fn DeleteDC(dc: ?*anyopaque) callconv(.winapi) i32;

const identity = Mat2{
    .eM11 = .{ .fract = 0, .value = 1 },
    .eM12 = .{ .fract = 0, .value = 0 },
    .eM21 = .{ .fract = 0, .value = 0 },
    .eM22 = .{ .fract = 0, .value = 1 },
};

/// 取字体 em 方框（字体单位）。取不到就按 TrueType 的默认 2048 折。
/// 只读 OUTLINETEXTMETRIC 的头部字段（到 otmEMSquare 为止），后面那堆字符串指针不碰。
fn otmEmSquare(dc: ?*anyopaque) f32 {
    const OtmHead = extern struct {
        size: u32,
        tm: TextMetrics,
        filler: u8,
        panose: [10]u8,
        fs_selection: u32,
        fs_type: u32,
        char_slope_rise: i32,
        char_slope_run: i32,
        italic_angle: i32,
        em_square: u32,
        ascent: i32,
    };
    const need = GetOutlineTextMetricsW(dc, 0, null);
    if (need == 0 or need > 8192) return 2048.0;
    var buf: [8192]u8 align(8) = undefined;
    if (GetOutlineTextMetricsW(dc, need, &buf) == 0) return 2048.0;
    const head: *const OtmHead = @ptrCast(@alignCast(&buf));
    const em = head.em_square;
    if (em < 128 or em > 65536) return 2048.0;
    return @floatFromInt(em);
}

/// 光栅化路线（P3 用 `.outline`）
pub const Raster = enum {
    /// 老路：4x 尺寸建 HFONT + GGO_GRAY8 灰度位图 + 4x4 box 平均
    gdi,
    /// P3：GGO_NATIVE 未 hinting 轮廓 + 自绘扫描线覆盖率（连续覆盖、无 0..64 量化）
    outline,
    /// C1：1x 尺寸建 HFONT + GGO_GRAY8 灰度位图，**直接用，不缩放不平均**。
    /// GDI 在小字号上本来就会做网格适配，所以这一档拿到的就是"按最终像素画好"的字形：
    /// 笔画落在像素格上，不会像 4x 超采样那样被盒平均摊出一圈灰边。
    /// 代价：advance/left 都是整数像素，亚像素相位失效（phase 参数被忽略）。
    hinted,
    /// ClearType 3x1：P3 的未 hinting 轮廓 + 横向 1/3 像素**三通道**覆盖率
    /// （`raster.rasterizeCt`），图集里 RGB 存三通道权重、采样走 per-channel 混合。
    /// 只做最小档：整数落位（相位恒 0）+ 不透明底。上屏链路见 backend 的 `ps_ct`。
    ct,
};

pub const FontEntry = struct {
    hfont: ?*anyopaque,
    tm: TextMetrics,
    size: u16,
    /// 字体单位的 em 方框（TrueType 常见 2048、CFF 常见 1000）。
    /// GGO_NATIVE 的轮廓坐标是字体单位，换算成像素要用它。建字体时取一次。
    em: f32 = 0,
    /// 这一档字号专属的 DC（字体建好就 Select 进去，之后永不更换）。
    /// 实测：同一张 DC 上在 14/56 两档之间来回切，每次 GetGlyphOutline 要 1.9 ms；
    /// 一直用同一档只要 0.13–0.32 ms。我们一页里混着 12/13/15/18 四档，
    /// 逐字切换正好命中这条慢路径，改成「一档一条 DC」就没有切换了。
    dc: ?*anyopaque = null,

    /// 度量都出自 4x 字体，对外按逻辑像素折算
    pub fn lineHeight(self: FontEntry) f32 {
        const v = self.tm.height + self.tm.external_leading;
        return @as(f32, @floatFromInt(v)) / SSF;
    }
    pub fn ascent(self: FontEntry) f32 {
        return self.ascentSs() / SSF;
    }
    /// 4x 尺度的 ascent 原值（字形 top 要跟 4x 的 origin.y 配对算）
    pub fn ascentSs(self: FontEntry) f32 {
        return @floatFromInt(self.tm.ascent);
    }
};

const FontKey = struct { weight: u16, size: u16, fam: u8 = 0 }; // size = 1/4 像素单位（sizeQ4），fam = 字体槽
const GlyphKey = struct { weight: u16, size: u16, cp: u32, phase: u8, fam: u8 = 0 };
/// 量宽的键：和 `GlyphKey` 差一个 `phase`（advance 与亚像素相位无关）。
/// 单独一张表的意义在于它**不参与图集淘汰**：字形块被挤掉了，宽度还在——
/// 排版不该因为"图集满了"而改宽度（那会让整行重排、行高塌掉，见 #25）。
const AdvKey = struct { weight: u16, size: u16, cp: u32, fam: u8 = 0 };

pub const Glyph = struct {
    region: atlas.Region = .{ .u0 = 0, .v0 = 0, .u1 = 0, .v1 = 0, .w = 0, .h = 0 },
    advance: f32 = 0,
    /// 黑盒左边界相对 pen 的偏移，已按 1/4 像素网格取整 → 整数像素
    left: f32 = 0,
    top: f32 = 0,
    /// 字形顶端相对"整行基线"的整数偏移。同一行所有字共用一条基线，
    /// 各自再按这个整数偏移落位，行内就不会出现某个字被单独顶 1px（#33）
    dy: i32 = 0,
    /// 最后一次被用到的帧号（LRU 依据，见 evictColdest）
    last_frame: u32 = 0,
    /// 这块位图是不是三通道（ClearType 3x1）。true 时 quad 必须走 ct 混合分支，
    /// 拿普通白字那条路画会得到 alpha=0（整块不画）。
    ct: bool = false,
};

pub const Text = struct {
    dc: ?*anyopaque,
    sheet: *atlas.Sheet,
    backend: *backend_mod.Backend,
    fonts: std.AutoHashMap(FontKey, FontEntry),
    /// hinted 档专用的 1x 字体表。与 `fonts`（4x 字体）分开存：
    /// 同一个 FontKey 下两者的 lf.height 差 4 倍，混在一起会串味。
    fonts1x: std.AutoHashMap(FontKey, FontEntry),
    cache: std.AutoHashMap(GlyphKey, Glyph),
    /// 量宽缓存：advance 只跟 (字重, 字号, 码位, 字族) 有关，和相位无关。
    /// 为什么必须有它：`measure` / `measureImpl` / `ellipsize` 都在**布局期**逐码点要宽度，
    /// 以前那条路径 miss 时调 `glyph()` 会连位图一起烘 —— 一批新标题进视口，
    /// 布局期一帧烘几百个字，实测 588ms（外部接入方 issue #5）。
    /// 现在布局期只查这张表，miss 才走一次 GGO_METRICS（不烘位图）。
    adv_cache: std.AutoHashMap(AdvKey, f32),
    /// measureText 结果缓存。滚动 / 静止时文本、字号、可用宽度全不变，
    /// 每帧布局却仍逐码点重算一遍——这层缓存把重复的量宽直接短路。
    /// key = FNV(内容 + size + weight + max_w)，[w, h]。
    measure_cache: std.AutoHashMap(u64, [2]f32),
    /// 富文本节点的高度缓存。rich.layout 每帧要跑两次（量高一次、绘制一次），
    /// 量高那次在这里短路；key 由 scene 侧按「内容 + runs + 字号 + 宽」算。
    rich_h_cache: std.AutoHashMap(u64, f32),
    backing: std.mem.Allocator,
    gamma: [256]u8 = undefined,
    /// sRGB 编码表（线性 → 屏幕编码），只给 ClearType 三通道用（见 `buildSrgbEnc`）
    srgb_enc: [256]u8 = undefined,
    /// 覆盖率 gamma 的指数。1.0 = 恒等（旧行为）。
    /// 为什么要有它：后缓冲是 sRGB、混合在线性空间发生，而 Windows（GDI / DirectWrite）
    /// 是在 sRGB 空间把字形覆盖率和底色混起来的。同一份覆盖率在两种空间里出来的
    /// 亮度差得很远——深底亮字 50% 覆盖率，线性混合是 sRGB≈0.74、系统是≈0.52。
    /// 直接拿覆盖率当 alpha，边缘就比系统亮三四成，整行字看起来"发雾"。
    /// 极性不同，曲线也分两档（产品侧实测值，不是理论值）：
    ///   深底亮字（dark UI）：指数 0.7，把中间覆盖率提成实笔；
    ///   浅底暗字（light UI）：指数 0.55，把覆盖率提亮。
    /// 两边都是**小于 1** 的方向。深色主题传 e > 1 会把 13px 字芯压断（#20 实测），
    /// 产品侧取值与依据见 zfly 的 `App.applyTextGamma`。
    gamma_exp: f32 = 1.0,
    /// 字干加粗（stem darkening）：小字号给细笔画补一点覆盖率，`a' = a + k·(1-a)`。
    /// 苹果 / FreeType 都这么做——gamma 压暗边缘之后笔画会变瘦，靠它把字重补回来。
    /// k 随字号线性衰减：13px 给满，22px 归零。
    ///
    /// **默认 0（关）**：真机 A/B 过一版，`a + k(1-a)` 会把覆盖率那圈很淡的尾巴一起抬起来，
    /// 笔画没变实、整字反而更雾——它抬的是"整体 alpha"，不是"字干"。要做对得用膨胀
    /// （在 4x 网格上向外多采一格，边缘还是陡的），那是 P2 的事，先用 0 别留副作用。
    stem_darken: f32 = 0.0,
    /// 软膨胀（P2）：在 4x 灰度场上先把墨迹往外涨一格，再降采样。
    /// 和 `stem_darken` 的区别是关键：那个是在"平均之后的 alpha"上抬亮，抬的是整格很淡的
    /// 尾巴 → 只会更雾；这个是在"平均之前的 4x 场"上把边界挪 1/4 像素，降采样后
    /// 边缘依旧是陡的，笔画变实、不发光。
    /// 取值是权重：采样点取 `max(自己, t·8邻域最大)`。0.45 量级把 13px 的 1px 字干
    /// 加回约 15% 的墨量，正好补 gamma 2.0 压掉的字重。
    /// 已知边界：只在字形黑盒内部生效（黑盒外要扩输出窗口，会破坏 left/dy 的整数对齐）。
    stem_dilate: f32 = 0.0,
    /// 光栅化路线。产品侧默认 GDI；文字对比页的 P3 块用 `.outline`。
    raster: Raster = .gdi,
    /// 轮廓外扩（P3 专用的字干加粗）：沿外法线把轮廓推这么多逻辑像素。
    /// 和 `stem_dilate` 的区别：那个是"在覆盖率场上涨"，这个是"改几何再重新算覆盖率"，
    /// 所以边缘依旧是干净的抗锯齿，不会发光。
    stem_expand: f32 = 0.0,
    /// P3 单位标定的临时诊断开关（`ZFLY_TEXT_P3DBG=1`，只打前几个字）
    dbg_p3: bool = false,
    dbg_p3_n: u32 = 0,
    /// 逐字形自检（`ZFLY_TEXTDUMP=1`）：每个字形第一次被画出来时打一行
    /// 「光栅 w×h / quad w×h / 落点是否整数 / 采样档」。
    /// 为什么要它：判断"字变糊了没有"一直在靠人眼看对比图——同一个字号、同一份字形缓存，
    /// 换个截图方式结论就反了（见 README「用截图判断字形锐度」）。这里把糊的**结构性前提**
    /// 打成断言：光栅和 quad 尺寸必须相等（不等就是要放大/缩小，只能靠过滤补，边缘必然发软）、
    /// 落点必须是整数（半像素落点会重采样整张位图）、1:1 时 linear 采样等价于点采样。
    /// 上游判回归：跑一次看 `quad≠光栅` 和 `非整数` 两个计数是不是 0（外部接入方 issue #2 P-05）。
    text_dump: bool = false,
    dump_rows: u32 = 0,
    dump_nonint: u32 = 0,
    dump_mismatch: u32 = 0,
    /// 已经打过行的字形（只在 dump 开启时写入）
    dump_seen: std.AutoHashMap(GlyphKey, void),
    atlas_full: bool = false,
    glyphs_baked: u32 = 0,
    phases_baked: u32 = 0,
    /// 当前帧号：字形按这个粒度做 LRU，帧内用过的块绝不被淘汰（#25）
    frame_tag: u32 = 0,
    /// 淘汰过的块数 / 丢过的字形数（诊断用）
    evicted: u32 = 0,
    bake_fail: u32 = 0,
    /// 降级档：图集实在装不下时放弃亚像素相位（只烘相位 0，面积需求降到 1/4）。
    /// 默认 1024 图集根本走不到，是给"小图集 / 大字量"兜底的最后一级台阶。
    no_phases: bool = false,
    /// 本帧还剩几次"放不下"的配额（每帧重置）：配额用完就不再尝试烘焙，
    /// 免得一帧里反复淘汰 + 重烘，把帧时间拖成几百毫秒
    frame_fail_left: u8 = 8,
    /// 每帧烘焙预算（微秒，0 = 不限）。布局期不再烘字之后，冷内容进视口要烘的字
    /// 就全落在绘制那一帧上——600ms 的尖峰在这儿被摊开：超预算的字形这一帧不画
    /// （位置照走，`advance` 已经算好），下一帧接着来。
    /// 6ms 是按 60fps 反推的：一帧 16.7ms，文字占三分之一，其余留给建树/提交/呈现。
    bake_budget_us: u32 = 6000,
    /// 本帧烘焙已花时间（微秒，`beginFrame` 清零）
    bake_spent_us: u64 = 0,
    /// 本帧因为预算用尽而没画的字形数（>0 表示这帧缺字，App 要再要一帧）
    bake_skipped: u32 = 0,
    /// 缺字归因（诊断，每帧清零）。为什么要单独记：`bake_skipped` 只覆盖「预算用尽」一种，
    /// 而字形发不出来还有四条路——图集腾不出地方（走 `bake_fail`）、字体拿不到、
    /// GDI 取不出位图、临时缓冲分配失败。后三条以前都是**静默 return null**：
    /// 字没出来、也没有任何计数，App 因此不知道该再要一帧，画面就永久缺那几个字
    ///（外部接入方 issue #13：英文模式偶发首帧按钮无字、帧停在 #3）。
    miss_starve: u32 = 0,
    miss_font: u32 = 0,
    miss_gdi: u32 = 0,
    miss_alloc: u32 = 0,
    /// 预算真正卡住过几帧（诊断用，只增不清）
    bake_budget_hits: u32 = 0,
    /// 本帧因为预算被跳过、因而这一帧没画全的文字行矩形。
    /// 上层每帧取走并记到**下一帧**的脏区里：节点快照比的是文字哈希，
    /// "这一帧少画了几个字、下一帧补上了"在快照里看不见，不记就永远不重画。
    budget_dirty: [32][4]f32 = undefined,
    budget_dirty_n: usize = 0,
    /// 攒批账本：一帧内新烘的区域先记在这里，出帧前统一上传（#26）
    pending: [128]atlas.Region = undefined,
    pending_n: usize = 0,
    /// 本轮统计：上传了几次、共多少字节、其中多少是字形本身（日志用）
    uploads: u32 = 0,
    upload_bytes: u64 = 0,
    glyph_bytes: u64 = 0,

    /// 字体槽（角色化）：0 = 默认/正文，1..3 可绑到具体字号，做「标题一套、正文一套」。
    /// 存定长 buffer 是为了 LOGFONT 的 face_name 拷贝不用临时分配；64 字节够放任何家族名。
    families: [4][64]u8 = .{ @splat(0), @splat(0), @splat(0), @splat(0) },
    family_len: [4]u8 = @splat(0),
    /// 断行自证：把每一行的字节区间和宽度打到 stderr（`--dump-wrap` 打开，默认关）
    dump_wrap: bool = false,
    /// 槽覆盖的字号区间（lo = 0 表示不绑定，落回默认族）。
    /// 用区间而不是单档：一个「标题」槽要同时吃 24/19/16 几档字号。
    slot_lo: [4]f32 = .{ 0, 0, 0, 0 },
    slot_hi: [4]f32 = .{ 0, 0, 0, 0 },

    // ---- 首次字形成本分段计时（探针；`ZFLY_BENCH=1` 时由 app 置 bench）----
    // 目的只有一个：把「一个新字形贵在哪」拆成 GDI 取轮廓 / 4x4 超采样 / 分配+blit+上传 三段，
    // 拿数字再决定改哪段。默认 false 且全 0，不开不进热路径。
    bench: bool = false,
    tb_gdi_ns: u64 = 0,
    tb_gdi1_ns: u64 = 0,
    tb_gdi2_ns: u64 = 0,
    tb_gdi_max_ns: u64 = 0,
    tb_ss_ns: u64 = 0,
    tb_rest_ns: u64 = 0,
    tb_glyphs: u32 = 0,
    tb_phases: u32 = 0,
    // 按码点分类的 GDI 耗时（判「汉字是否走了慢路径」）
    tb_ascii_ns: u64 = 0,
    tb_ascii_n: u32 = 0,
    tb_cjk_ns: u64 = 0,
    tb_cjk_n: u32 = 0,
    // 同一批烘焙的「线程 CPU 时间」：墙钟在本机被别的进程占满时会虚高几十倍，
    // CPU 时间才是真干了多少活，两个数一起看才知道是在等还是在算
    tb_cpu_start: u64 = 0,

    const DEFAULT_FAMILY = "Microsoft YaHei UI";
    const fallback_family = "Segoe UI";

    pub fn init(backing: std.mem.Allocator, sheet: *atlas.Sheet, backend: *backend_mod.Backend) !Text {
        const dc = CreateCompatibleDC(null);
        if (dc == null) return error.CompatibleDc;
        var self = Text{
            .dc = dc,
            .sheet = sheet,
            .backend = backend,
            .fonts = std.AutoHashMap(FontKey, FontEntry).init(backing),
            .fonts1x = std.AutoHashMap(FontKey, FontEntry).init(backing),
            .cache = std.AutoHashMap(GlyphKey, Glyph).init(backing),
            .adv_cache = std.AutoHashMap(AdvKey, f32).init(backing),
            .measure_cache = std.AutoHashMap(u64, [2]f32).init(backing),
            .rich_h_cache = std.AutoHashMap(u64, f32).init(backing),
            .dump_seen = std.AutoHashMap(GlyphKey, void).init(backing),
            .backing = backing,
        };
        // 覆盖率 gamma 表：sRGB 后缓冲 + 线性混合之后，覆盖率必须按 gamma 折一次，
        // 才能拿到"和系统在 sRGB 空间混出来一样"的观感（见 `gamma_exp` 的注释）。
        // 默认 1.0 = 恒等；产品侧按主题极性调 `setGamma`。
        self.rebuildGamma();
        self.buildSrgbEnc();
        @memcpy(self.families[0][0..DEFAULT_FAMILY.len], DEFAULT_FAMILY);
        self.family_len[0] = DEFAULT_FAMILY.len;
        {
            var buf: [16]u16 = undefined;
            const key = std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_TEXT_P3DBG");
            if (win32.GetEnvironmentVariableW(key, &buf, buf.len) > 0 and buf[0] == '1') self.dbg_p3 = true;
        }
        // 每帧烘焙预算（毫秒）。`ZFLY_TEXT_BUDGET=0` = 不限（退回旧行为：一帧全烤完）。
        {
            var buf: [16]u16 = undefined;
            const key = std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_TEXT_BUDGET");
            const n = win32.GetEnvironmentVariableW(key, &buf, buf.len);
            if (n > 0 and n < buf.len) {
                var v: u32 = 0;
                var digits = true;
                for (buf[0..n]) |c| {
                    if (c < '0' or c > '9') {
                        digits = false;
                        break;
                    }
                    v = v *| 10 +| (c - '0');
                }
                if (digits) {
                    self.bake_budget_us = v * 1000;
                    std.debug.print("[text] 每帧烘焙预算 = {d} ms（0 = 不限）\n", .{v});
                }
            }
        }
        // 逐字形自检（`ZFLY_TEXTDUMP=1`），见 `text_dump` 的注释
        {
            var buf: [16]u16 = undefined;
            const key = std.unicode.utf8ToUtf16LeStringLiteral("ZFLY_TEXTDUMP");
            if (win32.GetEnvironmentVariableW(key, &buf, buf.len) > 0 and buf[0] == '1') {
                self.text_dump = true;
                std.debug.print("[textdump] 逐字形自检开启：raster 与 quad 必须相等、落点必须是整数\n", .{});
            }
        }
        return self;
    }

    /// 按当前 `gamma_exp` 重建 256 项覆盖率表（幂函数 + 四舍五入到 8 位）。
    fn rebuildGamma(self: *Text) void {
        const e = self.gamma_exp;
        if (@abs(e - 1.0) < 0.001) {
            for (&self.gamma, 0..) |*slot, i| slot.* = @intCast(i);
            return;
        }
        var i: u32 = 0;
        while (i < 256) : (i += 1) {
            const a = @as(f32, @floatFromInt(i)) / 255.0;
            const v = std.math.pow(f32, a, e) * 255.0;
            self.gamma[i] = @intFromFloat(@min(255.0, @round(v)));
        }
    }

    /// sRGB 编码表（线性 → 屏幕编码）。只给 ClearType 三通道用：
    /// 图集纹理是 `R8G8B8A8_UNORM_SRGB`，采样时硬件会把 RGB 反解码回线性，
    /// 所以烘焙期必须先编码一次，否则三通道权重被多压一层 gamma，整行字发淡。
    /// alpha 通道不参与 sRGB 解码，所以灰度路（覆盖率存在 alpha）不需要它。
    fn buildSrgbEnc(self: *Text) void {
        var i: u32 = 0;
        while (i < 256) : (i += 1) {
            const l = @as(f32, @floatFromInt(i)) / 255.0;
            const s = if (l <= 0.0031308) l * 12.92 else 1.055 * std.math.pow(f32, l, 1.0 / 2.4) - 0.055;
            self.srgb_enc[i] = @intFromFloat(@round(std.math.clamp(s, 0.0, 1.0) * 255.0));
        }
    }

    /// 字干加粗系数：13px 及以下给满，22px 起归零，中间线性过渡。
    /// 只影响烘焙出来的覆盖率，不影响排版宽度。
    fn darkenK(self: *Text, size_px: f32) f32 {
        const k = self.stem_darken;
        if (k <= 0) return 0;
        const t = (22.0 - size_px) / 9.0;
        return k * std.math.clamp(t, 0, 1);
    }

    /// 系统字体/度量变了（`WM_FONTCHANGE`、`WM_SETTINGCHANGE(WindowMetrics)`）时调用：
    /// 字体族没变，但同一族在系统里"长"变了（比如换了系统字体缩放），所以
    /// 字体句柄、度量缓存、已烘字形必须整批作废重来。
    ///
    /// 不换族也能重来：`families[]` 只是名字，这里只丢句柄与缓存。
    pub fn refreshFonts(self: *Text) void {
        const freed_font = self.clearFonts();
        const freed = self.invalidateGlyphs();
        self.measure_cache.clearRetainingCapacity();
        self.rich_h_cache.clearRetainingCapacity();
        std.debug.print("[text] 系统字体变更：作废字体 {d} 个、字形 {d} 个\n", .{ freed_font, freed });
    }

    /// 换覆盖率 gamma。已经烘进图集的字形是按旧曲线烘的，必须整批作废重烘
    /// （返回被释放的块数，方便日志确认"真的重烘了"）。
    ///
    /// **硬规矩**：深色主题（深底亮字）不要传 `exp > 1`。这个指数是为了让覆盖率
    /// 像系统那样在 sRGB 空间混字，方向是"提笔"；e = 2.0 实测把 13px 字芯压成断笔，
    /// 产品侧用 0.7（见 `App.applyTextGamma` 那一节的实测数字）。
    pub fn setGamma(self: *Text, exp: f32) void {
        const e = std.math.clamp(exp, 0.2, 4.0);
        if (@abs(e - self.gamma_exp) < 0.001) return;
        self.gamma_exp = e;
        self.rebuildGamma();
        const freed = self.invalidateGlyphs();
        std.debug.print("[text] 覆盖率 gamma = {d:.2}，作废字形 {d} 个\n", .{ e, freed });
    }

    /// 某个槽的字体族（产品侧读出来做选择器回显）；槽没设就是默认族
    pub fn familyName(self: *const Text) []const u8 {
        return self.famName(0);
    }

    /// 任意槽的族名
    pub fn familyOf(self: *const Text, slot: u8) []const u8 {
        return self.famName(if (slot < 4) slot else 0);
    }

    fn famName(self: *const Text, fam: u8) []const u8 {
        const n = self.family_len[fam];
        if (n == 0) return DEFAULT_FAMILY;
        return self.families[fam][0..n];
    }

    /// 按字号找字体槽：绑过字号区间的槽优先命中，其余落回 0 号（默认族）。
    fn famForSize(self: *const Text, size_px: f32) u8 {
        var s: u8 = 1;
        while (s < 4) : (s += 1) {
            const lo = self.slot_lo[s];
            if (lo <= 0) continue;
            const hi = self.slot_hi[s];
            if (size_px >= lo - 0.3 and size_px <= hi + 0.3) return s;
        }
        return 0;
    }

    /// 释放所有字体句柄（专属 DC 一起关）。换族时必须做：
    /// 旧族的 LOGFONT 句柄再选进新族，字号/度量都会错位。
    fn clearFonts(self: *Text) u32 {
        var n: u32 = 0;
        var it = self.fonts.iterator();
        while (it.next()) |e| {
            const f = e.value_ptr.*;
            _ = DeleteObject(f.hfont);
            if (f.dc) |d| _ = DeleteDC(d);
            n += 1;
        }
        self.fonts.clearRetainingCapacity();
        var it1 = self.fonts1x.iterator();
        while (it1.next()) |e| {
            const f = e.value_ptr.*;
            _ = DeleteObject(f.hfont);
            if (f.dc) |d| _ = DeleteDC(d);
            n += 1;
        }
        self.fonts1x.clearRetainingCapacity();
        return n;
    }

    /// 换字体族（0 号槽 = 全局默认）。已烘字形、字体句柄、度量缓存全部作废：
    /// 换族之后 advance / 行高 / 字宽都变了，留着旧缓存就是排版错乱。
    pub fn setFamily(self: *Text, name: []const u8) void {
        self.setFamilyFor(0, name);
    }

    /// 换某个槽的字体族（角色化：标题槽 / 代码槽 …）
    pub fn setFamilyFor(self: *Text, slot: u8, name: []const u8) void {
        if (name.len == 0 or slot >= 4) return;
        const cap = self.families[slot].len - 1;
        const n = @min(name.len, cap);
        if (n == self.family_len[slot] and std.mem.eql(u8, self.families[slot][0..n], name[0..n])) return;
        @memcpy(self.families[slot][0..n], name[0..n]);
        self.family_len[slot] = @intCast(n);
        self.families[slot][n] = 0;
        const freed_font = self.clearFonts();
        const freed = self.invalidateGlyphs();
        self.measure_cache.clearRetainingCapacity();
        self.rich_h_cache.clearRetainingCapacity();
        std.debug.print("[text] 字体槽{d} = {s}（换掉字体句柄 {d} 个 / 作废字形 {d} 个）\n", .{ slot, name[0..n], freed_font, freed });
    }

    /// 把某个槽绑到一段字号区间（lo <= 0 = 解绑）。绑完要重排：同一段字的度量可能换族了。
    pub fn bindSlotRange(self: *Text, slot: u8, lo: f32, hi: f32) void {
        if (slot == 0 or slot >= 4) return;
        const l: f32 = if (lo <= 0) 0 else lo;
        const h: f32 = if (hi <= 0) l else hi;
        if (@abs(self.slot_lo[slot] - l) < 0.01 and @abs(self.slot_hi[slot] - h) < 0.01) return;
        self.slot_lo[slot] = l;
        self.slot_hi[slot] = h;
        const freed_font = self.clearFonts();
        const freed = self.invalidateGlyphs();
        self.measure_cache.clearRetainingCapacity();
        self.rich_h_cache.clearRetainingCapacity();
        std.debug.print("[text] 槽{d} 绑定字号 [{d:.1}, {d:.1}]（换掉字体句柄 {d} / 字形 {d}）\n", .{ slot, l, h, freed_font, freed });
    }

    /// 换字干加粗强度（同样要作废已烘字形）
    pub fn setStemDarken(self: *Text, k: f32) void {
        const v = std.math.clamp(k, 0, 0.4);
        if (@abs(v - self.stem_darken) < 0.001) return;
        self.stem_darken = v;
        const freed = self.invalidateGlyphs();
        std.debug.print("[text] 字干加粗 = {d:.3}，作废字形 {d} 个\n", .{ v, freed });
    }

    /// 换 4x 场软膨胀强度（P2；同样要作废已烘字形）
    pub fn setDilate(self: *Text, t: f32) void {
        const v = std.math.clamp(t, 0, 1.0);
        if (@abs(v - self.stem_dilate) < 0.001) return;
        self.stem_dilate = v;
        const freed = self.invalidateGlyphs();
        std.debug.print("[text] 4x 场软膨胀 = {d:.3}，作废字形 {d} 个\n", .{ v, freed });
    }

    /// 换光栅化路线（作废已烘字形：两种路线烘出来的位图不是一回事）
    pub fn setRaster(self: *Text, r: Raster) void {
        if (self.raster == r) return;
        self.raster = r;
        const freed = self.invalidateGlyphs();
        std.debug.print("[text] 光栅路线 = {s}，作废字形 {d} 个\n", .{ @tagName(r), freed });
    }

    /// 换轮廓外扩量（P3 的字干加粗；作废已烘字形）
    pub fn setExpand(self: *Text, px: f32) void {
        const v = std.math.clamp(px, 0, 0.6);
        if (@abs(v - self.stem_expand) < 0.001) return;
        self.stem_expand = v;
        const freed = self.invalidateGlyphs();
        std.debug.print("[text] 轮廓外扩 = {d:.3}px，作废字形 {d} 个\n", .{ v, freed });
    }

    /// 按字号给外扩量（`stem_expand` 是 13px 及以下的满值）：
    /// 细笔画在小字号上是真问题，字号一大笔画本身就够粗，再往外扩只会显得"肉"。
    /// 13px 及以下给满，22px 及以上归零，中间按 (22-s)/9 的 0.7 次幂衰减
    /// （17px 大约剩 0.7 倍）。苹果的加粗补偿也是按字号收缩的，这里对齐那个思路。
    fn expandFor(self: *const Text, size_px: f32) f32 {
        const full: f32 = 13.0;
        const zero: f32 = 22.0;
        if (size_px <= full) return self.stem_expand;
        if (size_px >= zero) return 0.0;
        const t = (zero - size_px) / (zero - full);
        return self.stem_expand * std.math.pow(f32, t, 0.7);
    }

    fn invalidateGlyphs(self: *Text) u32 {
        var it = self.cache.iterator();
        var n: u32 = 0;
        while (it.next()) |e| {
            const g = e.value_ptr.*;
            if (g.region.w > 0 and g.region.h > 0) {
                self.sheet.release(g.region.x, g.region.y, @intFromFloat(g.region.w), @intFromFloat(g.region.h));
            }
            n += 1;
        }
        self.cache.clearRetainingCapacity();
        // 量宽也一起作废：换族 / 换字号区间之后同一码位的 advance 会变
        self.adv_cache.clearRetainingCapacity();
        return n;
    }

    pub fn deinit(self: *Text) void {
        // 探针：只在 ZFLY_BENCH=1 时打，数字用来决定优化哪一段
        if (self.bench and self.tb_phases > 0) {
            const ms = struct {
                fn f(ns: u64) f64 {
                    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
                }
            }.f;
            const per = struct {
                fn f(ns: u64, n: u32) f64 {
                    if (n == 0) return 0;
                    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(n)) / 1_000_000.0;
                }
            }.f;
            std.debug.print("[textbench] 新烘 {d} 次（其中相位0 {d} 个）：GDI {d:.1} ms / 超采样 {d:.1} ms / 分配+blit+上传 {d:.1} ms\n", .{
                self.tb_phases, self.tb_glyphs, ms(self.tb_gdi_ns), ms(self.tb_ss_ns), ms(self.tb_rest_ns),
            });
            std.debug.print("[textbench] 均每次：GDI {d:.3} ms / 超采样 {d:.3} ms / 其余 {d:.3} ms\n", .{
                per(self.tb_gdi_ns, self.tb_phases), per(self.tb_ss_ns, self.tb_phases), per(self.tb_rest_ns, self.tb_phases),
            });
            std.debug.print("[textbench] GDI 拆开：问大小 {d:.1} ms / 取位图 {d:.1} ms / 单次最坏 {d:.3} ms\n", .{
                ms(self.tb_gdi1_ns), ms(self.tb_gdi2_ns), ms(self.tb_gdi_max_ns),
            });
            std.debug.print("[textbench] 按码点：ASCII {d} 次共 {d:.1} ms / 非 ASCII {d} 次共 {d:.1} ms\n", .{
                self.tb_ascii_n, ms(self.tb_ascii_ns), self.tb_cjk_n, ms(self.tb_cjk_ns),
            });
            const cpu_end = win32.threadCpuNs();
            std.debug.print("[textbench] 墙钟合计 {d:.1} ms / 线程 CPU 合计 {d:.1} ms（CPU 才是真干的活）\n", .{
                ms(self.tb_gdi_ns + self.tb_ss_ns + self.tb_rest_ns), ms(cpu_end -| self.tb_cpu_start),
            });
        }
        var it = self.fonts.valueIterator();
        while (it.next()) |f| {
            if (f.dc) |fdc| _ = DeleteDC(fdc);
            if (f.hfont) |h| _ = DeleteObject(h);
        }
        self.fonts.deinit();
        var it1x = self.fonts1x.valueIterator();
        while (it1x.next()) |f| {
            if (f.dc) |fdc| _ = DeleteDC(fdc);
            if (f.hfont) |h| _ = DeleteObject(h);
        }
        self.fonts1x.deinit();
        self.cache.deinit();
        self.adv_cache.deinit();
        self.measure_cache.deinit();
        self.rich_h_cache.deinit();
        self.dump_seen.deinit();
        if (self.dc) |dc| _ = DeleteDC(dc);
    }

    /// 取（必要时创建）某个字重的 4x 字体句柄。字号按整数逻辑像素量化，
    /// 保证同一段文字只有一个字体实例，也保证字形与 advance 出自同一份度量。
    fn font(self: *Text, weight: u16, size_px: f32) ?*FontEntry {
        const size_q4: u16 = sizeQ4(size_px);
        const key = FontKey{ .weight = weight, .size = size_q4, .fam = self.famForSize(size_px) };
        if (self.fonts.getPtr(key)) |f| {
            // 专属 DC 里字体一直选着，这里不用再 SelectObject，也就没有字号切换
            return f;
        }

        var lf = std.mem.zeroes(LogFont);
        // size_q4 是 1/4 像素单位，乘 SS(4) 再除 4 正好回到"4 倍超采样下的整像素高度"
        lf.height = -@as(i32, @intCast(@divExact(@as(u32, size_q4) * SS, 4)));
        lf.weight = @intCast(weight);
        lf.quality = ANTIALIASED_QUALITY;
        lf.char_set = DEFAULT_CHARSET;
        const name = self.famName(self.famForSize(size_px));
        for (name, 0..) |ch, i| lf.face_name[i] = ch;

        // 这一档的专属 DC：建不出来就退回共享 dc（行为与从前一致，只是慢）
        const own_dc = CreateCompatibleDC(null);
        const dc = own_dc orelse self.dc;

        var hfont = CreateFontIndirectW(&lf);
        if (hfont) |h| {
            _ = SelectObject(dc, h);
            var tm: TextMetrics = undefined;
            if (GetTextMetricsW(dc, &tm) == 0) {
                _ = DeleteObject(h);
                hfont = null;
            } else {
                const em_sq = otmEmSquare(dc);
                if (own_dc) |d| {
                    self.fonts.put(key, .{ .hfont = h, .tm = tm, .size = size_q4, .dc = d, .em = em_sq }) catch {};
                } else {
                    self.fonts.put(key, .{ .hfont = h, .tm = tm, .size = size_q4, .em = em_sq }) catch {};
                }
                if (self.fonts.getPtr(key)) |f| return f;
            }
        }
        // 家族名不可用时退回系统默认 UI 字体
        var lf2 = lf;
        for (fallback_family, 0..) |ch, i| lf2.face_name[i] = ch;
        for (fallback_family.len..32) |i| lf2.face_name[i] = 0;
        const h2 = CreateFontIndirectW(&lf2) orelse {
            if (own_dc) |d| _ = DeleteDC(d);
            return null;
        };
        _ = SelectObject(dc, h2);
        var tm2: TextMetrics = undefined;
        if (GetTextMetricsW(dc, &tm2) == 0) {
            _ = DeleteObject(h2);
            if (own_dc) |d| _ = DeleteDC(d);
            return null;
        }
        if (own_dc) |d| {
            self.fonts.put(key, .{ .hfont = h2, .tm = tm2, .size = size_q4, .dc = d, .em = otmEmSquare(dc) }) catch {};
        } else {
            self.fonts.put(key, .{ .hfont = h2, .tm = tm2, .size = size_q4, .em = otmEmSquare(dc) }) catch {};
        }
        if (self.fonts.getPtr(key)) |f| return f;
        return null;
    }

    /// 1:1 尺寸的字体句柄（hinted 档专用）。
    ///
    /// 和 `font()` 的唯一区别：字号**不打 4 倍**。于是 GDI 交给我们的 GGO_GRAY8 位图
    /// 就是最终像素，不需要 4x4 盒平均 —— 那圈灰边正是盒平均摊出来的。
    /// 已知代价：GDI 的逻辑字号只能取整像素，size_q4 不是 4 的倍数时按最近的整像素取
    /// （125%/175% 这类非整数 DPI 下会损失一点字号精度，但换来的是网格适配）。
    fn font1x(self: *Text, weight: u16, size_px: f32) ?*FontEntry {
        const size_q4: u16 = sizeQ4(size_px);
        const key = FontKey{ .weight = weight, .size = size_q4, .fam = self.famForSize(size_px) };
        if (self.fonts1x.getPtr(key)) |f| return f;

        const px_f: f32 = @as(f32, @floatFromInt(size_q4)) / 4.0;
        const px: i32 = @max(1, @as(i32, @intFromFloat(@round(px_f))));

        var lf = std.mem.zeroes(LogFont);
        lf.height = -px;
        lf.weight = @intCast(weight);
        lf.quality = ANTIALIASED_QUALITY;
        lf.char_set = DEFAULT_CHARSET;
        for (self.famName(self.famForSize(size_px)), 0..) |ch, i| lf.face_name[i] = ch;

        const own_dc = CreateCompatibleDC(null);
        const dc = own_dc orelse self.dc;

        var hfont = CreateFontIndirectW(&lf);
        if (hfont == null) {
            var lf2 = lf;
            for (fallback_family, 0..) |ch, i| lf2.face_name[i] = ch;
            for (fallback_family.len..32) |i| lf2.face_name[i] = 0;
            hfont = CreateFontIndirectW(&lf2);
        }
        const h = hfont orelse {
            if (own_dc) |d| _ = DeleteDC(d);
            return null;
        };
        _ = SelectObject(dc, h);
        var tm: TextMetrics = undefined;
        if (GetTextMetricsW(dc, &tm) == 0) {
            _ = DeleteObject(h);
            if (own_dc) |d| _ = DeleteDC(d);
            return null;
        }
        self.fonts1x.put(key, .{ .hfont = h, .tm = tm, .size = size_q4, .dc = own_dc, .em = otmEmSquare(dc) }) catch {};
        return self.fonts1x.getPtr(key);
    }

    pub fn lineHeight(self: *Text, weight: u16, size_px: f32) f32 {
        const f = self.font(weight, size_px) orelse return size_px * 1.3;
        return f.lineHeight();
    }

    /// 行高按整数像素取整（#33）：行高是 19.5 这种半像素值时，逐行累加再各自吸附
    /// 会让相邻行间距在 19/20 之间摆 —— 看着就是"行距在抖"。取整之后每行间距恒定，
    /// 代价是整体高度可能差 0.5 px，但恒定比"精确"更不像毛病。
    pub fn lineHeightI(self: *Text, weight: u16, size_px: f32) i32 {
        const lh = self.lineHeight(weight, size_px);
        if (lh <= 1.0) return 1;
        return @intFromFloat(@round(lh));
    }

    pub fn ascent(self: *Text, weight: u16, size_px: f32) f32 {
        const f = self.font(weight, size_px) orelse return size_px;
        return f.ascent();
    }

    /// 每帧开头调一次（app.drawFrame 里）：给 LRU 打帧号。
    /// 帧号粒度足够：字形在以帧为单位的窗口里冷热分明，没必要按调用次数记。
    pub fn beginFrame(self: *Text) void {
        self.frame_tag +%= 1;
        if (self.frame_tag == 0) self.frame_tag = 1;
        self.frame_fail_left = 8;
        self.bake_spent_us = 0;
        self.bake_skipped = 0;
        self.miss_starve = 0;
        self.miss_font = 0;
        self.miss_gdi = 0;
        self.miss_alloc = 0;
    }

    /// 这一帧有多少字**没画出来**，按原因合并计数（预算那份单独在 `bake_skipped`）。
    /// App 侧拿它决定「要不要再要一帧」和打日志；归一化在这里做，别让产品各自拼。
    pub fn missingGlyphs(self: *const Text) u32 {
        return self.miss_starve + self.miss_font + self.miss_gdi + self.miss_alloc;
    }

    /// 本帧是否还有字形因预算被跳过（App 据此再要一帧，把剩下的字烤完）。
    /// 注意别拿 `bake_fail` 判断：那个是"图集装不下"，再要一帧也烤不出来，会死循环。
    pub fn bakePending(self: *const Text) bool {
        return self.bake_skipped > 0;
    }

    /// 每帧烘焙预算（微秒，0 = 不限）。产品侧滚动密集时可以调小到 3000 保帧率，
    /// 静态页面可以调到 0 一次烤完。
    pub fn setBakeBudgetUs(self: *Text, us: u32) void {
        self.bake_budget_us = us;
    }

    /// 取走"这一帧因预算没画全的行矩形"（取完清空）。上层要把它记到下一帧的脏区里：
    /// 这一帧这些字还没烤出来，同帧重画没用，得等字烤好那一帧再盖一遍。
    pub fn takeBudgetDirty(self: *Text) []const [4]f32 {
        const s = self.budget_dirty[0..self.budget_dirty_n];
        self.budget_dirty_n = 0;
        return s;
    }

    fn markBudgetDirty(self: *Text, x: f32, y: f32, w: f32, h: f32) void {
        if (w <= 0 or h <= 0) return;
        // 表满就并进最后一条：宁可多画一块，也不能漏（漏就是残影）
        if (self.budget_dirty_n < self.budget_dirty.len) {
            self.budget_dirty[self.budget_dirty_n] = .{ x, y, w, h };
            self.budget_dirty_n += 1;
        } else {
            const e = &self.budget_dirty[self.budget_dirty.len - 1];
            const x1 = @max(e[0] + e[2], x + w);
            const y1 = @max(e[1] + e[3], y + h);
            e[0] = @min(e[0], x);
            e[1] = @min(e[1], y);
            e[2] = x1 - e[0];
            e[3] = y1 - e[1];
        }
    }

    /// 量宽：布局期唯一的宽度来源。**不烘位图**（miss 时只问一次 GGO_METRICS）。
    /// 命中顺序：量宽表 → 已烘字形（顺带把宽度抄进表） → GGO_METRICS。
    fn advance(self: *Text, weight: u16, size_px: f32, cp: u32) f32 {
        const key = AdvKey{ .weight = weight, .size = sizeQ4(size_px), .cp = cp, .fam = self.famForSize(size_px) };
        if (self.adv_cache.get(key)) |w| return w;
        // 已经烘过的字直接抄：同一份 GDI 度量，不重复问
        const gkey = GlyphKey{ .weight = weight, .size = key.size, .cp = cp, .phase = 0, .fam = key.fam };
        const w = if (self.cache.get(gkey)) |g| g.advance else self.advanceOnly(weight, size_px, cp);
        self.adv_cache.put(key, w) catch {};
        return w;
    }

    /// 烘焙前的预算闸：本帧已经花超了就别再开新的（这一帧缺字，下一帧接着烤）。
    /// `bake_budget_us == 0` = 不限，退回旧行为。
    fn bakeGate(self: *Text) bool {
        if (self.bake_budget_us == 0) return true;
        if (self.bake_spent_us < self.bake_budget_us) return true;
        self.bake_skipped += 1;
        self.bake_budget_hits += 1;
        return false;
    }

    /// 记一笔烘焙耗时（微秒）。用 `defer` 调，任何返回路径都记上。
    fn bakeSpent(self: *Text, t0: u64) void {
        self.bake_spent_us +%= (win32.nowNs() -% t0) / 1000;
    }

    /// 只问 advance，不烘位图（GGO_METRICS 不走光栅化，微秒级）。
    /// 图集装不下时排版还得照常算：一个字形发不出来如果让它 advance 变 0，
    /// 整行宽度就偏了，严重时 label 高度塌成 0、整棵布局跟着塌 —— 比少画几个字严重得多（#25）
    fn advanceOnly(self: *Text, weight: u16, size_px: f32, cp: u32) f32 {
        // hinted 档：量宽也走 1x 字体。排版和绘制必须出自同一份度量，
        // 否则布局按 1/4 像素算、绘制按整像素落，字距会一格一格地漂。
        if (self.raster == .hinted) {
            const f1 = self.font1x(weight, size_px) orelse return 0;
            const dc1 = f1.dc orelse self.dc;
            var gm1: GlyphMetrics = undefined;
            if (GetGlyphOutlineW(dc1, cp, GGO_METRICS, &gm1, 0, null, &identity) == 0xFFFF_FFFF) {
                // 主字体里没有这个码位（"…"这种就是）：绘制时会走系统字体链接画出来，
                // 宽度必须也按链接后的量。GGO 给不了，就问 GetTextExtentPoint32W——
                // 它和绘制走同一条 font linking，量出来才是屏幕上那个宽度。
                return advanceLinked(dc1, cp, 1.0);
            }
            return @floatFromInt(@as(i32, gm1.cellIncX));
        }
        const f = self.font(weight, size_px) orelse return 0;
        const dc = f.dc orelse self.dc;
        var gm: GlyphMetrics = undefined;
        if (GetGlyphOutlineW(dc, cp, GGO_METRICS, &gm, 0, null, &identity) == 0xFFFF_FFFF) {
            return advanceLinked(dc, cp, 1.0 / SSF);
        }
        return @as(f32, @floatFromInt(@as(i32, gm.cellIncX))) / SSF;
    }

    /// 单个码位的宽度，走 GetTextExtentPoint32W（含字体链接的兜底字体）。
    /// `div` 把度量换算回布局单位：hinted 档是 1x（div=1），4x 超采样档要除 SSF。
    fn advanceLinked(dc: ?*anyopaque, cp: u32, div: f32) f32 {
        var buf: [2]u16 = undefined;
        var n: i32 = 1;
        if (cp < 0x10000) {
            buf[0] = @intCast(cp);
        } else {
            const v = cp - 0x10000;
            buf[0] = @intCast(0xD800 + (v >> 10));
            buf[1] = @intCast(0xDC00 + (v & 0x3FF));
            n = 2;
        }
        var sz = GdiSize{ .cx = 0, .cy = 0 };
        if (GetTextExtentPoint32W(dc, &buf, n, &sz) == 0) return 0;
        return @as(f32, @floatFromInt(sz.cx)) / div;
    }

    /// P3：GGO_NATIVE 轮廓（字体单位、未 hinting）+ 自绘扫描线覆盖率。
    /// 和 GDI 那条路的关键差别：
    ///   1. 没有 grid-fit —— 笔画宽度是轮廓真值，不会在 4x 尺寸下被 GDI 重写；
    ///   2. 覆盖率是连续算出来的（横向解析面积、纵向 16 条子扫描线），没有 0..64 量化；
    ///   3. 相位依然是 1/4 像素，但这里是"整条轮廓平移 1/4 px 再光栅"，不是采样窗口平移，
    ///      所以相位之间只有位置差、没有量化差。
    fn glyphOutline(self: *Text, weight: u16, cp: u32, size_px: f32, phase: u32) ?Glyph {
        const size_q4: u16 = sizeQ4(size_px);
        const key = GlyphKey{ .weight = weight, .size = size_q4, .cp = cp, .phase = @intCast(phase), .fam = self.famForSize(size_px) };
        if (self.cache.getPtr(key)) |hit| {
            hit.last_frame = self.frame_tag;
            return hit.*;
        }
        if (self.frame_fail_left == 0) return null;
        if (!self.bakeGate()) return null;
        const bt0 = win32.nowNs();
        defer self.bakeSpent(bt0);

        const f = self.font(weight, size_px) orelse return null;
        const dc = f.dc orelse self.dc;

        var gm: GlyphMetrics = undefined;
        var tb_t: u64 = 0;
        if (self.bench) tb_t = win32.nowNs();
        if (GetGlyphOutlineW(dc, cp, GGO_METRICS, &gm, 0, null, &identity) == 0xFFFF_FFFF) return null;
        var g = Glyph{ .advance = @as(f32, @floatFromInt(@as(i32, gm.cellIncX))) / SSF };

        // 空白（空格之类）：只记 advance，不用光栅化
        // 空白（空格之类）：只记 advance，不用光栅化
        // 先要 GGO_NATIVE（字体单位、未 hinting，最理想）；MS YaHei 的驱动直接拒绝
        // （返回 GDI_ERROR），退回 GGO_BEZIER —— 它给的是 4x 设备单位的轮廓，
        // 一样带曲线结构，只是坐标已经被缩放到 4x 字号。
        var scale: f32 = 0;
        var fmt: u32 = GGO_NATIVE;
        var need = GetGlyphOutlineW(dc, cp, GGO_NATIVE, &gm, 0, null, &identity);
        if (need == 0xFFFF_FFFF) {
            fmt = GGO_BEZIER;
            need = GetGlyphOutlineW(dc, cp, GGO_BEZIER, &gm, 0, null, &identity);
            scale = 1.0 / SSF; // 4x 设备单位 → 逻辑像素
        } else {
            scale = size_px / (if (f.em > 0) f.em else 2048.0); // 字体单位 → 逻辑像素
        }
        if (self.dbg_p3 and self.dbg_p3_n < 4) {
            self.dbg_p3_n += 1;
            std.debug.print("[p3] cp={d} fmt={d} need={d} 黑盒={d}x{d} scale={d:.4}\n", .{ cp, fmt, need, gm.blackBoxX, gm.blackBoxY, scale });
        }
        if (need == 0xFFFF_FFFF or need == 0 or gm.blackBoxX == 0 or gm.blackBoxY == 0) {
            g.last_frame = self.frame_tag;
            self.cache.put(key, g) catch {};
            return g;
        }

        const raw = self.backing.alloc(u8, need) catch return null;
        defer self.backing.free(raw);
        @memset(raw, 0);
        if (GetGlyphOutlineW(dc, cp, fmt, &gm, need, raw.ptr, &identity) == 0xFFFF_FFFF) return null;
        if (self.bench) {
            const d = win32.nowNs() - tb_t;
            self.tb_gdi_ns += @intCast(d);
            self.tb_gdi2_ns += @intCast(d);
            if (d > self.tb_gdi_max_ns) self.tb_gdi_max_ns = d;
            tb_t = win32.nowNs();
        }

        const shift = @as(f32, @floatFromInt(phase)) / @as(f32, @floatFromInt(PHASES));

        // ---- ClearType 3x1：横向 1/3 像素三通道覆盖率（最小档：整数落位 + 不透明底）----
        if (self.raster == .ct) {
            const bm = raster.rasterizeCt(raw, scale, 0, self.expandFor(size_px)) catch return null;
            defer std.heap.page_allocator.free(bm.rgb);
            if (bm.w == 0 or bm.h == 0) return null;
            const block = self.allocGlyphBlock(bm.w, bm.h) orelse return null;
            // 每通道先过同一张 gamma 表（和灰度路同一口径：sRGB 混合 vs 线性混合的补偿），
            // 再按 sRGB 编码一次（图集是 UNORM_SRGB，采样时硬件会反解码，不编码就少一层亮度）
            const tmp = self.backing.alloc(u8, @as(usize, bm.w) * bm.h * 3) catch return null;
            defer self.backing.free(tmp);
            for (bm.rgb, 0..) |c, i| tmp[i] = self.srgb_enc[self.gamma[c]];
            self.sheet.blitRGB(block, bm.w, bm.h, tmp);
            const region = self.sheet.regionAt(block.x, block.y, block.w, block.h);
            self.queueUpload(region);
            self.phases_baked += 1;
            self.glyphs_baked += 1;
            if (self.bench) self.tb_glyphs += 1;
            g.region = region;
            g.left = @floatFromInt(bm.left);
            g.dy = -bm.top;
            g.ct = true;
            g.last_frame = self.frame_tag;
            self.cache.put(key, g) catch {};
            return g;
        }

        const bm = raster.rasterize(raw, scale, shift, self.expandFor(size_px)) catch return null;
        if (self.bench) {
            const now = win32.nowNs();
            self.tb_ss_ns += @intCast(now - tb_t);
            tb_t = now;
        }
        defer std.heap.page_allocator.free(bm.alpha);
        if (bm.w == 0 or bm.h == 0) return null;

        const block = self.allocGlyphBlock(bm.w, bm.h) orelse return null;
        // 覆盖率也过同一张 gamma 表：P1 的结论（线性混合 vs sRGB 混合）对这条路同样成立
        const tmp = self.backing.alloc(u8, @as(usize, bm.w) * bm.h) catch return null;
        defer self.backing.free(tmp);
        for (bm.alpha, 0..) |a, i| tmp[i] = self.gamma[a];

        self.sheet.blit(block, bm.w, bm.h, tmp, .{ 1, 1, 1 });
        const region = self.sheet.regionAt(block.x, block.y, block.w, block.h);
        self.queueUpload(region);
        self.phases_baked += 1;
        if (phase == 0) self.glyphs_baked += 1;
        if (self.bench) {
            const now = win32.nowNs();
            self.tb_rest_ns += @intCast(now - tb_t);
            self.tb_phases += 1;
            if (phase == 0) self.tb_glyphs += 1;
        }

        g.region = region;
        g.left = @floatFromInt(bm.left);
        // 和 GDI 那条路同一个口径：dy 是"相对基线向下为正"，所以取上边界再翻号
        g.dy = -bm.top;
        g.last_frame = self.frame_tag;
        self.cache.put(key, g) catch {};
        return g;
    }

    /// 取字形（按相位烘焙）。位图缩放、相位采样、gamma 都在烘焙时一次做完。
    fn glyph(self: *Text, weight: u16, cp: u32, size_px: f32, phase: u32) ?Glyph {
        // C1：1x 网格适配灰度，直接出图（相位在 hinted 档无意义，按 0 处理）
        if (self.raster == .hinted) return self.glyphHinted(weight, cp, size_px);
        // P3：走未 hinting 轮廓自绘（缓存键一样，实例不同 → 互不干扰）
        if (self.raster == .outline) return self.glyphOutline(weight, cp, size_px, phase);
        // ClearType 3x1：同一份轮廓几何，但横向按 1/3 像素出三通道；
        // 只做整数落位（相位恒 0），多相位图集等拿到消费方"相位实际命中率"再定
        if (self.raster == .ct) return self.glyphOutline(weight, cp, size_px, 0);
        // 降级档里不再烘相位 1..3：同一份字形的显存需求立刻降到 1/4
        if (self.no_phases and phase != 0) return self.glyph(weight, cp, size_px, 0);
        const size_q4: u16 = sizeQ4(size_px);
        const key = GlyphKey{ .weight = weight, .size = size_q4, .cp = cp, .phase = @intCast(phase), .fam = self.famForSize(size_px) };
        if (self.cache.getPtr(key)) |hit| {
            hit.last_frame = self.frame_tag;
            return hit.*;
        }
        // 这一帧已经判定"装不下"了就不再烘新的：栅格化一个字形要 GDI 跑一趟 + 4x4 超采样，
        // 明明放不下还烘一遍再扔掉，一帧能白烧几百毫秒。已经烘好的照常用（在上面就返回了）。
        if (self.frame_fail_left == 0) return null;
        // 预算闸：这一帧的烘字配额（默认 6ms）用完了就先不画，下一帧接着来。
        // 位置已经按 `advance` 摆好，所以缺的只是像素，不是排版——
        // 这是"滚动时不再一顿一顿"的关键：把一帧 600ms 摊成几十帧 6ms。
        if (!self.bakeGate()) return null;
        const bt0 = win32.nowNs();
        defer self.bakeSpent(bt0);

        const f = self.font(weight, size_px) orelse return null;
        const dc = f.dc orelse self.dc;

        var gm: GlyphMetrics = undefined;
        // 分段计时探针：开着才有开销
        var tb_t: u64 = 0;
        if (self.bench) tb_t = win32.nowNs();
        // 先问大小，再按大小要数据（GDI 的经典两趟调用）。
        // 试过「一趟拿 scratch 直接要位图」（想省掉重复光栅化）：实测无收益——
        // 说明这一趟并不重复光栅化，成本是每调用一次的固定开销。
        const need = GetGlyphOutlineW(dc, cp, GGO_GRAY8_BITMAP, &gm, 0, null, &identity);
        if (self.bench) {
            const d = win32.nowNs() - tb_t;
            self.tb_gdi_ns += @intCast(d);
            self.tb_gdi1_ns += @intCast(d);
            // 按码点分类记一笔：看慢是不是集中在汉字（GDI 字体链接 / 回退路径）
            if (cp < 0x80) {
                self.tb_ascii_ns += d;
                self.tb_ascii_n += 1;
            } else {
                self.tb_cjk_ns += d;
                self.tb_cjk_n += 1;
            }
            if (d > self.tb_gdi_max_ns) self.tb_gdi_max_ns = d;
        }
        if (need == 0xFFFF_FFFF) return null;

        const org_x: i32 = gm.origin.x;
        const org_y: i32 = gm.origin.y;

        // 黑盒左边界按逻辑像素格取整：left 必须是整数，否则 quad 又落到半像素上
        const left: i32 = @divFloor(org_x, @as(i32, SS));

        var g = Glyph{
            .advance = @as(f32, @floatFromInt(@as(i32, gm.cellIncX))) / SSF,
            .left = @floatFromInt(left),
            // GDI 的 origin.y 是「字形顶端到基线（向上为正）」
            .top = (f.ascentSs() - @as(f32, @floatFromInt(org_y))) / SSF,
        };
        // 顶端相对基线取整：同一行的字共用一条整数基线，各自偏移也取整，
        // 行内相对位置就是恒定的（以前每字各自 snap(top)，会出现整行里某个字差 1px）
        g.dy = @intFromFloat(@round(g.top - f.ascent()));

        const w4: u32 = gm.blackBoxX;
        const h4: u32 = gm.blackBoxY;
        if (w4 > 0 and h4 > 0 and need > 0) {
            const stride: usize = (@as(usize, w4) + 3) / 4 * 4;
            const raw = self.backing.alloc(u8, need) catch return null;
            defer self.backing.free(raw);
            @memset(raw, 0);
            if (self.bench) tb_t = win32.nowNs();
            if (GetGlyphOutlineW(dc, cp, GGO_GRAY8_BITMAP, &gm, need, raw.ptr, &identity) == 0xFFFF_FFFF) return null;
            if (self.bench) {
                const d = win32.nowNs() - tb_t;
                self.tb_gdi_ns += @intCast(d);
                self.tb_gdi2_ns += @intCast(d);
                if (d > self.tb_gdi_max_ns) self.tb_gdi_max_ns = d;
            }

            // 采样窗口的 4x 起点：相位 p 把网格往左挪 p 个 4x 像素，
            // 等价于把字形内容往右平移 p/4 逻辑像素。k0 可以是负的（= 黑盒左侧空白）。
            const p: i32 = @intCast(phase);
            const k0: i32 = left * @as(i32, SS) - p - org_x;

            const w4i: i32 = @intCast(w4);
            const ow: u32 = @intCast(@max(1, @divTrunc(w4i - k0 + @as(i32, SS) - 1, @as(i32, SS))));
            const oh: u32 = (h4 + SS - 1) / SS;

            const out = self.backing.alloc(u8, @as(usize, ow) * oh) catch return null;
            defer self.backing.free(out);

            const h4i: i32 = @intCast(h4);
            const dk = self.darkenK(size_px);
            const dl = self.stem_dilate;

            // 软膨胀（P2）：四周各留 1 格空白把 4x 灰度场拷出来，再按
            //   v = max(v, t · 8 邻域最大)
            // 把墨迹往外"涨"一个 4x 像素（= 1/4 逻辑像素）。必须在 4x4 降采样**之前**做：
            // 降采样之后再去抬 alpha，抬的是整格很淡的尾巴 → 只剩发雾（那是试错的第一版）。
            // 空白边是必须的，否则字形最外圈采样不到"外面是空的"，边界那一条涨不出去。
            var src: []const u8 = raw;
            var src_stride: usize = stride;
            var src_off: usize = 0;
            var dil_buf: []u8 = &.{};
            var tmp_buf: []u8 = &.{};
            defer if (dil_buf.len > 0) self.backing.free(dil_buf);
            defer if (tmp_buf.len > 0) self.backing.free(tmp_buf);
            if (dl > 0 and w4 > 1 and h4 > 1) {
                const pw: usize = w4 + 2;
                const ph: usize = h4 + 2;
                dil_buf = self.backing.alloc(u8, pw * ph) catch return null;
                tmp_buf = self.backing.alloc(u8, pw * ph) catch return null;
                @memset(dil_buf, 0);
                var yy: usize = 0;
                while (yy < h4) : (yy += 1) {
                    @memcpy(dil_buf[(yy + 1) * pw + 1 ..][0..w4], raw[yy * stride ..][0..w4]);
                }
                // 一边写一边读会被自己刚写的值污染，先拷一份当源
                @memcpy(tmp_buf, dil_buf);
                yy = 0;
                while (yy < ph) : (yy += 1) {
                    var xx: usize = 0;
                    while (xx < pw) : (xx += 1) {
                        const ci = yy * pw + xx;
                        var best: u8 = tmp_buf[ci];
                        var ny: isize = -1;
                        while (ny <= 1) : (ny += 1) {
                            const ry: isize = @as(isize, @intCast(yy)) + ny;
                            if (ry < 0 or ry >= @as(isize, @intCast(ph))) continue;
                            var nx: isize = -1;
                            while (nx <= 1) : (nx += 1) {
                                const rx: isize = @as(isize, @intCast(xx)) + nx;
                                if (rx < 0 or rx >= @as(isize, @intCast(pw))) continue;
                                best = @max(best, tmp_buf[@as(usize, @intCast(ry)) * pw + @as(usize, @intCast(rx))]);
                            }
                        }
                        const grown = @as(f32, @floatFromInt(best)) * dl;
                        if (grown > @as(f32, @floatFromInt(tmp_buf[ci]))) {
                            dil_buf[ci] = @intFromFloat(@min(255.0, grown));
                        }
                    }
                }
                src = dil_buf;
                src_stride = pw;
                src_off = 1;
            }

            if (self.bench) tb_t = win32.nowNs();
            var oy: u32 = 0;
            while (oy < oh) : (oy += 1) {
                var ox: u32 = 0;
                while (ox < ow) : (ox += 1) {
                    var sum: u32 = 0;
                    var cnt: u32 = 0;
                    var dy: i32 = 0;
                    while (dy < @as(i32, SS)) : (dy += 1) {
                        const ky: i32 = @as(i32, @intCast(oy)) * @as(i32, SS) + dy;
                        if (ky < 0 or ky >= h4i) continue;
                        var dx: i32 = 0;
                        while (dx < @as(i32, SS)) : (dx += 1) {
                            const kx: i32 = k0 + @as(i32, @intCast(ox)) * @as(i32, SS) + dx;
                            if (kx < 0 or kx >= w4i) continue;
                            const sy: usize = @intCast(ky + @as(i32, @intCast(src_off)));
                            const sx: usize = @intCast(kx + @as(i32, @intCast(src_off)));
                            sum += src[sy * src_stride + sx];
                            cnt += 1;
                        }
                    }
                    // GGO_GRAY8 原值 0..64；box 平均后换到 0..255 再查 gamma 表
                    const cov: u32 = if (cnt == 0) 0 else (sum * 255) / (cnt * 64);
                    var a = self.gamma[@min(255, cov)];
                    // 字干加粗：小字号补一点覆盖率（大字号不补，免得糊）
                    if (dk > 0) {
                        const add = @as(f32, @floatFromInt(255 - @as(u32, a))) * dk;
                        a = @intFromFloat(@min(255.0, @as(f32, @floatFromInt(a)) + add));
                    }
                    out[@as(usize, oy) * ow + ox] = a;
                }
            }

            if (self.bench) {
                const now = win32.nowNs();
                self.tb_ss_ns += @intCast(now - tb_t);
                tb_t = now;
            }
            const block = self.allocGlyphBlock(ow, oh) orelse {
                if (phase != 0) {
                    // 图集紧张时先放弃亚像素精度，退回相位 0
                    return self.glyph(weight, cp, size_px, 0);
                }
                // 淘汰到没有可淘汰的块还放不下：只有"本帧要显示的字形总量超过图集"才会走到这
                self.atlas_full = true;
                self.bake_fail += 1;
                if (self.bake_fail == 1) {
                    std.debug.print("[warn] 图集放不下 {d}x{d} 的字形（已用 {d} 块，淘汰过 {d} 块），本帧有字被丢弃\n", .{ ow, oh, self.cache.count(), self.evicted });
                }
                return null;
            };
            self.sheet.blit(block, ow, oh, out, .{ 1, 1, 1 });
            const region = self.sheet.regionAt(block.x, block.y, block.w, block.h);
            self.queueUpload(region);
            if (phase == 0) self.glyphs_baked += 1;
            self.phases_baked += 1;
            if (self.bench) {
                const now = win32.nowNs();
                self.tb_rest_ns += @intCast(now - tb_t);
                self.tb_phases += 1;
                if (phase == 0) self.tb_glyphs += 1;
            }
            g.region = region;
        }

        g.last_frame = self.frame_tag;
        self.cache.put(key, g) catch {};
        return g;
    }

    /// C1 档：1x 网格适配灰度位图，**直接用**。
    ///
    /// 和老 GDI 路（4x + 盒平均）的差别只有两点，但两点都关键：
    ///   1. 字体按最终像素建，GDI 的网格适配生效 → 笔画落在像素格上；
    ///   2. 不做 4x4 降采样 → 没有那圈被平均出来的灰边。
    /// 覆盖率仍是 GGO_GRAY8 的 0..64 量化，换算到 0..255 后过同一张 gamma 表，
    /// 这样和现有主题的观感校准保持一致（换档不会突然"变亮/变暗"）。
    fn glyphHinted(self: *Text, weight: u16, cp: u32, size_px: f32) ?Glyph {
        const size_q4: u16 = sizeQ4(size_px);
        const key = GlyphKey{ .weight = weight, .size = size_q4, .cp = cp, .phase = 0, .fam = self.famForSize(size_px) };
        if (self.cache.getPtr(key)) |hit| {
            hit.last_frame = self.frame_tag;
            return hit.*;
        }
        if (self.frame_fail_left == 0) {
            self.miss_starve += 1;
            return null;
        }
        // 预算闸（同 `glyph`）：hinted 档是产品默认档，冷内容进视口时全靠它把尖峰摊开
        if (!self.bakeGate()) return null;
        const bt0 = win32.nowNs();
        defer self.bakeSpent(bt0);

        const f = self.font1x(weight, size_px) orelse {
            self.miss_font += 1;
            return null;
        };
        const dc = f.dc orelse self.dc;

        var gm: GlyphMetrics = undefined;
        var tb_t: u64 = 0;
        if (self.bench) tb_t = win32.nowNs();
        const need = GetGlyphOutlineW(dc, cp, GGO_GRAY8_BITMAP, &gm, 0, null, &identity);
        if (self.bench) {
            const d = win32.nowNs() - tb_t;
            self.tb_gdi_ns += @intCast(d);
            self.tb_gdi1_ns += @intCast(d);
            if (cp < 0x80) {
                self.tb_ascii_ns += d;
                self.tb_ascii_n += 1;
            } else {
                self.tb_cjk_ns += d;
                self.tb_cjk_n += 1;
            }
            if (d > self.tb_gdi_max_ns) self.tb_gdi_max_ns = d;
        }
        if (need == 0xFFFF_FFFF) {
            self.miss_gdi += 1;
            return null;
        }

        var g = Glyph{
            // 1x 字体：cellIncX / origin 已经是逻辑像素，不再除 SSF
            .advance = @floatFromInt(@as(i32, gm.cellIncX)),
            .left = @floatFromInt(gm.origin.x),
            .top = @floatFromInt(f.tm.ascent - gm.origin.y),
        };
        // 同一行共用整数基线，各字按自身整数偏移落位（与 4x 路同口径）
        g.dy = -gm.origin.y;

        const gw: u32 = gm.blackBoxX;
        const gh: u32 = gm.blackBoxY;
        if (gw > 0 and gh > 0 and need > 0) {
            const stride: usize = (@as(usize, gw) + 3) / 4 * 4;
            const raw = self.backing.alloc(u8, need) catch {
                self.miss_alloc += 1;
                return null;
            };
            defer self.backing.free(raw);
            @memset(raw, 0);
            if (self.bench) tb_t = win32.nowNs();
            if (GetGlyphOutlineW(dc, cp, GGO_GRAY8_BITMAP, &gm, need, raw.ptr, &identity) == 0xFFFF_FFFF) {
                self.miss_gdi += 1;
                return null;
            }
            if (self.bench) {
                const d = win32.nowNs() - tb_t;
                self.tb_gdi_ns += @intCast(d);
                self.tb_gdi2_ns += @intCast(d);
                if (d > self.tb_gdi_max_ns) self.tb_gdi_max_ns = d;
            }

            if (self.bench) tb_t = win32.nowNs();
            // 这里没有盒平均：一进一出，每个像素就是最终覆盖率
            const out = self.backing.alloc(u8, @as(usize, gw) * gh) catch {
                self.miss_alloc += 1;
                return null;
            };
            defer self.backing.free(out);
            var oy: usize = 0;
            while (oy < gh) : (oy += 1) {
                var ox: usize = 0;
                while (ox < gw) : (ox += 1) {
                    // GGO_GRAY8 原值 0..64 → 0..255 再查 gamma 表
                    const cov: u32 = (@as(u32, raw[oy * stride + ox]) * 255) / 64;
                    out[oy * gw + ox] = self.gamma[@min(255, cov)];
                }
            }

            const block = self.allocGlyphBlock(gw, gh) orelse {
                self.atlas_full = true;
                self.bake_fail += 1;
                return null;
            };
            self.sheet.blit(block, gw, gh, out, .{ 1, 1, 1 });
            const region = self.sheet.regionAt(block.x, block.y, block.w, block.h);
            self.queueUpload(region);
            self.glyphs_baked += 1;
            self.phases_baked += 1;
            if (self.bench) {
                const now = win32.nowNs();
                self.tb_rest_ns += @intCast(now - tb_t);
                self.tb_phases += 1;
                self.tb_glyphs += 1;
            }
            g.region = region;
        }

        g.last_frame = self.frame_tag;
        self.cache.put(key, g) catch {};
        return g;
    }

    /// 给一张字形位图找块地方（#25）：先正常分配，满了就淘汰冷块再试。
    ///
    /// 两个硬约束：
    ///   1. 只淘汰"换出来的空洞装得下这次请求"的块。这样腾出的地一定能用上，
    ///      不会为了塞一个小字把整排大块拆成碎片，也不会把整张图集搅成豆腐渣。
    ///   2. 每帧允许的失败次数有限（frame_fail_left）。真到"这一帧的字形总量
    ///      超过图集"这种死局，就地丢几个字，别每帧重烘几百次拖死帧时间。
    fn allocGlyphBlock(self: *Text, w: u32, h: u32) ?atlas.Rect {
        if (self.sheet.allocBlock(w, h)) |r| return r;
        if (self.frame_fail_left == 0) return null;

        var tries: u32 = 0;
        while (tries < 64) : (tries += 1) {
            if (!self.evictFit(w, h)) break;
            if (self.sheet.allocBlock(w, h)) |r| return r;
        }

        // 淘汰不出能用的洞：先降到「只烘相位 0」这一档再试（面积需求 1/4）。
        // 已经在降级档里还放不下，才真的丢这个字。
        if (!self.no_phases) {
            self.no_phases = true;
            std.debug.print("[warn] 图集不够用（已用 {d}/{d} KB，淘汰 {d} 块）：放弃亚像素相位，文字会略糙但不会缺字\n", .{ self.sheet.used_px / 1024, self.sheet.capacityPx() / 1024, self.evicted });
            if (self.sheet.allocBlock(w, h)) |r| return r;
        }
        self.frame_fail_left -= 1;
        return null;
    }

    /// 淘汰一块尺寸够用的冷块（w/h 都不小于请求），优先最久没用过的，
    /// 同冷度里优先面积最小的（把大块留着给大字号）。
    ///
    /// 本次帧号用过的块一律不动：这一帧已经发出去的 quad 还指着它的 uv，
    /// 现在把它盖掉就是当场花屏。
    fn evictFit(self: *Text, w: u32, h: u32) bool {
        var key: ?GlyphKey = null;
        var best_frame: u32 = std.math.maxInt(u32);
        var best_area: u64 = std.math.maxInt(u64);
        var best_rank: u32 = 0;
        var it = self.cache.iterator();
        while (it.next()) |e| {
            const g = e.value_ptr.*;
            const rw = regionW(g.region);
            const rh = regionH(g.region);
            if (rw < w or rh < h) continue;
            if (g.last_frame == self.frame_tag) continue;
            const area = @as(u64, rw) * rh;
            // 冷度优先，其次面积，最后：非零相位先扔（那是可选的质量，相位 0 是底座）
            const rank: u32 = if (e.key_ptr.phase == 0) 1 else 0;
            const better = g.last_frame < best_frame or
                (g.last_frame == best_frame and (area < best_area or (area == best_area and rank < best_rank)));
            if (key == null or better) {
                key = e.key_ptr.*;
                best_frame = g.last_frame;
                best_area = area;
                best_rank = rank;
            }
        }
        const k = key orelse return false;
        const g = self.cache.get(k) orelse return false;
        self.sheet.release(g.region.x, g.region.y, regionW(g.region), regionH(g.region));
        _ = self.cache.remove(k);
        self.evicted += 1;
        return true;
    }

    /// 记账：新烘的一块先排队，不立刻上传（队列满了就先把前面的冲刷掉，绝不丢块）
    fn queueUpload(self: *Text, r: atlas.Region) void {
        if (self.pending_n >= self.pending.len) self.flushAtlas();
        self.glyph_bytes += @as(u64, regionW(r)) * regionH(r) * 4;
        self.pending[self.pending_n] = r;
        self.pending_n += 1;
    }

    /// 把攒下的字形区域交上去（每帧一次，app 在 render 之前调）。
    ///
    /// 字形按 shelf 打包：同一排的字顶边相同、只是高度不同。所以排序后按「行带」合并，
    /// 把同一 y、水平间隙 <= 4 的块并成一条横条，一排只发一次 UpdateSubresource。
    /// 源指针直接指图集内存（自带行距），既不用给每块单独拷一份 RGBA 补丁，也不额外占内存。
    pub fn flushAtlas(self: *Text) void {
        if (self.pending_n == 0) return;
        const sheet = self.sheet;
        const pitch = sheet.width * 4;
        const list = self.pending[0..self.pending_n];
        std.sort.pdq(atlas.Region, list, {}, lessYthenX);

        var i: usize = 0;
        while (i < list.len) {
            const gx0 = list[i].x;
            const gy = list[i].y;
            var gx1 = gx0 + regionW(list[i]);
            var gh = regionH(list[i]);
            var j = i + 1;
            while (j < list.len) : (j += 1) {
                const r = list[j];
                if (r.y != gy) break;
                if (r.x > gx1 + 4) break; // 中间空得太多就不合，别把大片 padding 也算进去
                gx1 = @max(gx1, r.x + regionW(r));
                gh = @max(gh, regionH(r));
            }
            const start = (@as(usize, gy) * sheet.width + gx0) * 4;
            self.backend.updateAtlasRegionPitched(gx0, gy, gx1 - gx0, gh, sheet.pixels[start..].ptr, pitch);
            self.uploads += 1;
            self.upload_bytes += @as(u64, gx1 - gx0) * gh * 4;
            i = j;
        }
        self.pending_n = 0;
    }

    fn lessYthenX(_: void, a: atlas.Region, b: atlas.Region) bool {
        if (a.y != b.y) return a.y < b.y;
        return a.x < b.x;
    }

    fn regionW(r: atlas.Region) u32 {
        return @intFromFloat(r.w);
    }

    fn regionH(r: atlas.Region) u32 {
        return @intFromFloat(r.h);
    }

    /// pen 的水平小数部分 → 相位档 + 该字形的整数起点
    fn penPhase(self: *const Text, pen_x: f32) struct { x: f32, phase: u32 } {
        // ClearType 3x1：三通道覆盖率是"贴在像素列上"的，落点必须取整去相位。
        // 半像素落位等于把三条子像素列整体错开 1/3，色边会和格子打架（还会被 linear 拉糊）。
        // 只吸附落位，不动 advance：字距仍是小数累积，排版宽度不变。
        if (self.raster == .ct) return .{ .x = snap(pen_x), .phase = 0 };
        const base = @floor(pen_x);
        var frac = pen_x - base;
        if (frac < 0) frac = 0;
        var ph: u32 = @intFromFloat(@floor(frac * @as(f32, PHASES) + 0.5));
        if (ph >= PHASES) {
            ph = 0;
            return .{ .x = base + 1, .phase = 0 };
        }
        return .{ .x = base, .phase = ph };
    }

    /// 只量宽度（**不烘位图**：布局期不该出像素，见 issue #5）。
    /// 宽度来源是 `advance` 的缓存链；这里以前逐码点调 `glyph()`，miss 一次就连
    /// GGO_GRAY8 位图一起烘——一批新标题进视口，布局期一帧能烘几百个字，588ms。
    pub fn measure(self: *Text, text: []const u8, size_px: f32, weight: u16) f32 {
        var w: f32 = 0;
        var i: usize = 0;
        while (nextCodepoint(text, &i)) |cp| {
            if (cp == '\n') break;
            if (cp == '\r' or cp == '\t') continue;
            w += self.advance(weight, size_px, cp);
        }
        return w;
    }

    /// 不产生图元的多行测量：返回 (最宽行, 总高)。折行规则与 drawText 完全一致。
    /// 按像素宽度截断，尾部补「…」。最长前缀用真度量找，不做字节切——
    /// 中文按字节硬切会切出半个字，英文会把单词劈成两截还看不出。
    /// 返回的切片归调用方（一般就是帧 arena）；放得下时原样返回入参，不复制。
    pub fn ellipsize(self: *Text, alloc: std.mem.Allocator, str: []const u8, size_px: f32, weight: u16, max_w: f32) ![]const u8 {
        if (max_w <= 0 or str.len == 0) return str;
        if (self.measure(str, size_px, weight) <= max_w) return str;
        const dots_w = self.measure("…", size_px, weight);
        const budget = max_w - dots_w;
        if (budget <= 0) return "…";
        var best: usize = 0;
        var i: usize = 0;
        while (i < str.len) {
            const n = std.unicode.utf8ByteSequenceLength(str[i]) catch 1;
            const e = @min(str.len, i + n);
            if (self.measure(str[0..e], size_px, weight) > budget) break;
            best = e;
            i = e;
        }
        const out = try alloc.alloc(u8, best + "…".len);
        @memcpy(out[0..best], str[0..best]);
        @memcpy(out[best..], "…");
        return out;
    }
    /// 多行截断：最多 `max_rows` 行，最后一行以「…」收尾。
    /// 折行规则与 `measureText` / `drawText` 一致（码点累加 + 制表'\n'硬换行），
    /// 所以"能画几行就截几行"，不会出现省略号落在裁切区外面看不见。
    /// 放得下时原样返回入参，不复制。
    pub fn ellipsizeLines(self: *Text, alloc: std.mem.Allocator, str: []const u8, size_px: f32, weight: u16, max_w: f32, max_rows: usize) ![]const u8 {
        if (max_rows == 0 or max_w <= 0 or str.len == 0) return str;
        var pen: f32 = 0;
        var line_start: usize = 0;
        var lines: usize = 1;
        var i: usize = 0;
        while (i < str.len) {
            const at = i;
            const cp = nextCodepoint(str, &i) orelse break;
            if (cp == '\n') {
                if (lines == max_rows) return self.cutLine(alloc, str, line_start, at, size_px, weight, max_w);
                lines += 1;
                pen = 0;
                line_start = i;
                continue;
            }
            if (cp == '\r') continue;
            const adv = self.advance(weight, size_px, cp);
            if (pen + adv > max_w and pen > 0) {
                if (lines == max_rows) return self.cutLine(alloc, str, line_start, at, size_px, weight, max_w);
                lines += 1;
                pen = adv;
                line_start = at;
                continue;
            }
            pen += adv;
        }
        return str;
    }

    /// 把 `str[0..a]` 原样留下，末尾补上被截断那一行的 `ellipsize` 结果（保证带「…」）。
    fn cutLine(self: *Text, alloc: std.mem.Allocator, str: []const u8, a: usize, b: usize, size_px: f32, weight: u16, max_w: f32) ![]const u8 {
        const dots = "…";
        const budget = max_w - self.measure(dots, size_px, weight);
        if (budget <= 0) return str[0..a];
        const body = try self.ellipsize(alloc, str[a..b], size_px, weight, budget);
        const has_dots = std.mem.endsWith(u8, body, dots);
        const tail_len = body.len + (if (has_dots) @as(usize, 0) else dots.len);
        const out = try alloc.alloc(u8, a + tail_len);
        @memcpy(out[0..a], str[0..a]);
        @memcpy(out[a .. a + body.len], body);
        if (!has_dots) @memcpy(out[a + body.len ..][0..dots.len], dots);
        return out;
    }

    /// 一行在源文本里的字节区间（供应用层登记命中区，折行后的链接靠它算位置）
    pub const LineRange = struct { from: usize, to: usize };

    /// 量尺寸的返回值
    pub const Measure = struct { w: f32, h: f32 };

    pub fn measureText(self: *Text, text: []const u8, size_px: f32, weight: u16, max_w: f32) Measure {
        return self.measureImpl(text, size_px, weight, max_w, null, null);
    }

    /// 按折行规则返回每行的字节区间，返回写入条数；与 drawText 的断点严格一致。
    /// out 传 null 只量尺寸（可走缓存），传切片就逐行记录（不走缓存）。
    pub fn lineRanges(self: *Text, text: []const u8, size_px: f32, weight: u16, max_w: f32, out: []LineRange) usize {
        var cnt: usize = 0;
        _ = self.measureImpl(text, size_px, weight, max_w, out, &cnt);
        return @min(cnt, out.len);
    }

    fn measureImpl(self: *Text, text: []const u8, size_px: f32, weight: u16, max_w: f32, out_ranges: ?[]LineRange, out_n: ?*usize) Measure {
        const key = measureKey(text, size_px, weight, max_w);
        if (out_ranges == null) {
            if (self.measure_cache.get(key)) |hit| return .{ .w = hit[0], .h = hit[1] };
        }
        var n_lines_out: usize = 0;
        var row_from: usize = 0;
        // 与 drawText 用同一个按整数取整的行高：量出来几行、画出来就几行
        const lh: f32 = @floatFromInt(self.lineHeightI(weight, size_px));
        var pen_x: f32 = 0;
        var line_w: f32 = 0;
        var lines: f32 = 1;
        var i: usize = 0;
        // 整词断行：记住当前 ASCII 词在本行内的起点。没有空格也要能整词下移
        // （「支持UAC2直通」这种中英直接相连的写法，靠空格回退是回不去的）
        var w_i: usize = 0;
        var w_pen: f32 = 0;
        var w_live = false;
        // 行尾禁则（避尾）：记住上一字的位置，遇到「（」正好压在行末时把它一起搬走
        var p_i: usize = 0;
        var p_pen: f32 = 0;
        var p_live = false;
        var p_open = false;
        while (true) {
            const c_i = i;
            const c_pen = pen_x;
            const cp = nextCodepoint(text, &i) orelse break;
            if (cp == '\n') {
                if (out_ranges) |o_| if (n_lines_out < o_.len) {
                    o_[n_lines_out] = .{ .from = row_from, .to = c_i };
                    n_lines_out += 1;
                };
                row_from = i;
                line_w = @max(line_w, pen_x);
                pen_x = 0;
                lines += 1;
                w_live = false;
                p_live = false;
                p_open = false;
                continue;
            }
            if (cp == '\r') continue;
            // 折行判定只要宽度：走 advance（不烘字）。以前这里调 `glyph()`，
            // 于是"量一遍尺寸"等于"把整段文字烘一遍"——这是 588ms 的来源。
            const adv = self.advance(weight, size_px, cp);
            if (max_w > 0 and pen_x + adv > max_w and pen_x > 0 and !noLineStart(cp)) {
                // 断点先试着往回让：开括号不许留在行末，ASCII 词不许劈两半
                var back: ?struct { i: usize, w: f32 } = null;
                if (p_open and p_live and p_pen > 0.01) {
                    back = .{ .i = p_i, .w = p_pen };
                } else if (isWordChar(cp) and w_live and w_pen > 0.01) {
                    back = .{ .i = w_i, .w = w_pen };
                }
                const line_end = if (back) |b| b.i else c_i;
                if (out_ranges) |o_| if (n_lines_out < o_.len) {
                    o_[n_lines_out] = .{ .from = row_from, .to = line_end };
                    n_lines_out += 1;
                };
                row_from = line_end;
                line_w = @max(line_w, if (back) |b| b.w else pen_x);
                pen_x = 0;
                lines += 1;
                w_live = false;
                p_live = false;
                p_open = false;
                if (back) |b| {
                    i = b.i;
                    continue;
                }
                if (cp == ' ') continue;
            }
            pen_x += adv;
            if (isWordChar(cp)) {
                if (!w_live) {
                    w_i = c_i;
                    w_pen = c_pen;
                    w_live = true;
                }
            } else {
                w_live = false;
            }
            p_i = c_i;
            p_pen = c_pen;
            p_live = true;
            p_open = isLineEndForbidden(cp);
            // 行首一个字就超宽时也要能落地（否则会死循环在同一个字上）
            if (max_w > 0 and pen_x > max_w and pen_x <= adv) {
                if (out_ranges) |o_| if (n_lines_out < o_.len) {
                    o_[n_lines_out] = .{ .from = row_from, .to = i };
                    n_lines_out += 1;
                };
                row_from = i;
                line_w = @max(line_w, pen_x);
                pen_x = 0;
                lines += 1;
                w_live = false;
                p_live = false;
                p_open = false;
            }
        }
        line_w = @max(line_w, pen_x);
        if (out_ranges) |o_| if (n_lines_out < o_.len) {
            o_[n_lines_out] = .{ .from = row_from, .to = text.len };
            n_lines_out += 1;
        };
        if (out_n) |pn| pn.* = n_lines_out;
        const out = [2]f32{ line_w, lines * lh };
        if (out_ranges == null) {
            if (self.measure_cache.count() > 2048) self.measure_cache.clearRetainingCapacity();
            self.measure_cache.put(key, out) catch {};
        }
        return .{ .w = out[0], .h = out[1] };
    }

    /// measureText 的缓存键：内容 + 字号 + 字重 + 可用宽度。
    /// 只用 FNV-1a，不做加密；碰撞概率对几百个字符串可以忽略。
    fn measureKey(text: []const u8, size_px: f32, weight: u16, max_w: f32) u64 {
        var h: u64 = 0xcbf29ce484222325;
        for (text) |b| {
            h ^= b;
            h *%= 0x100000001b3;
        }
        const tail = [_]u32{ @as(u32, @bitCast(size_px)), @as(u32, @bitCast(max_w)), weight };
        for (tail) |t| {
            h ^= t;
            h *%= 0x100000001b3;
        }
        return h;
    }

    /// 单行绘制，返回实际宽度。max_w > 0 时超宽就截断。
    /// 逐字形自检（P-05）：每个 (字重, 字号, 码位, 相位, 字族) 只打一次，全局上限 200 行。
    /// 数字全部取自**实际入队的 quad**，不是重组一遍理论值——要能证伪才有用。
    fn dumpGlyph(self: *Text, cp: u32, size_px: f32, weight: u16, phase: u32, g: Glyph, x: f32, y: f32) void {
        const dump_max: u32 = 200;
        if (!self.text_dump or self.dump_rows >= dump_max) return;
        const key = GlyphKey{
            .weight = weight,
            .size = sizeQ4(size_px),
            .cp = cp,
            .phase = @intCast(phase & 0xFF),
            .fam = self.famForSize(size_px),
        };
        if (self.dump_seen.contains(key)) return;
        self.dump_seen.put(key, {}) catch return;
        self.dump_rows += 1;
        const rw = g.region.w;
        const rh = g.region.h;
        const x_int = x == @floor(x);
        const y_int = y == @floor(y);
        if (!x_int or !y_int) self.dump_nonint += 1;
        std.debug.print("[textdump] U+{X:0>4} size={d:.1} gen={s} raster={d}x{d} quad={d}x{d} at=({d:.2},{d:.2}) int={s} filter=linear\n", .{
            cp,
            size_px,
            if (self.raster == .gdi) "gdi" else @tagName(self.raster),
            rw,
            rh,
            rw,
            rh,
            x,
            y,
            if (x_int and y_int) "ok" else "NO",
        });
        if (self.dump_rows >= dump_max) {
            std.debug.print("[textdump] 到上限 {d} 行：落点非整数 {d}，quad≠光栅 {d}\n", .{ dump_max, self.dump_nonint, self.dump_mismatch });
        }
    }

    pub fn drawLine(
        self: *Text,
        quads: []Quad,
        n: *usize,
        text: []const u8,
        x0: f32,
        y0: f32,
        size_px: f32,
        color: [4]f32,
        max_w: f32,
        weight: u16,
    ) f32 {
        var pen_x = x0;
        var i: usize = 0;
        var cut = false;
        const skip0 = self.bake_skipped;
        // 单行也有基线：先吸附基线，再按各字的整数 dy 落位（不再逐字 snap top）
        const base = snap(y0 + self.ascent(weight, size_px));
        while (nextCodepoint(text, &i)) |cp| {
            if (cp == '\n') break;
            if (cp == '\r' or cp == '\t') continue;
            const ph = self.penPhase(pen_x);
            const g = self.glyph(weight, cp, size_px, ph.phase) orelse {
                // 这个字这次没画出来（图集满 / 这帧烘焙预算用尽）：位置照走，只是不画，
                // 别让后面的字挤过来——宽度来自 `advance`，和烤没烤出来无关
                pen_x += self.advance(weight, size_px, cp);
                continue;
            };
            if (max_w > 0 and pen_x + g.advance > x0 + max_w) {
                cut = true;
                break;
            }
            if (g.region.w > 0 and n.* < quads.len) {
                quads[n.*] = .{
                    .x = ph.x + g.left,
                    .y = base + @as(f32, @floatFromInt(g.dy)),
                    .w = g.region.w,
                    .h = g.region.h,
                    .color = color,
                    .uv = .{ g.region.u0, g.region.v0, g.region.u1, g.region.v1 },
                    .ct = g.ct,
                };
                self.dumpGlyph(cp, size_px, weight, ph.phase, g, quads[n.*].x, quads[n.*].y);
                n.* += 1;
            }
            pen_x += g.advance;
        }
        // 截断时补一个省略号：塞不下就算了，别把省略号自己排到框外
        if (cut) {
            const el = self.glyph(weight, '…', size_px, 0) orelse return pen_x - x0;
            if (max_w > 0 and pen_x + el.advance > x0 + max_w) return pen_x - x0;
            const ph = self.penPhase(pen_x);
            const g = if (ph.phase == 0) el else (self.glyph(weight, '…', size_px, ph.phase) orelse el);
            if (g.region.w > 0 and n.* < quads.len) {
                quads[n.*] = .{
                    .x = ph.x + g.left,
                    .y = base + @as(f32, @floatFromInt(g.dy)),
                    .w = g.region.w,
                    .h = g.region.h,
                    .color = color,
                    .uv = .{ g.region.u0, g.region.v0, g.region.u1, g.region.v1 },
                    .ct = g.ct,
                };
                self.dumpGlyph('…', size_px, weight, ph.phase, g, quads[n.*].x, quads[n.*].y);
                n.* += 1;
            }
            pen_x += g.advance;
        }
        // 这一行有字因为预算没画出来：把整行矩形记下来，让上层下一帧再盖一遍。
        // 只记"预算跳过"那种（会补上的），图集装不下那种不记——那永远补不上，记了就每帧重画
        if (self.bake_skipped != skip0) {
            const lh: f32 = @floatFromInt(self.lineHeightI(weight, size_px));
            self.markBudgetDirty(x0, y0, if (max_w > 0) @max(max_w, pen_x - x0) else pen_x - x0, lh);
        }
        return pen_x - x0;
    }

    /// 多行绘制（自动折行 + 中文避头点），返回占用高度。
    pub fn drawText(
        self: *Text,
        quads: []Quad,
        n: *usize,
        text: []const u8,
        x0: f32,
        y0: f32,
        size_px: f32,
        color: [4]f32,
        max_w: f32,
        weight: u16,
    ) f32 {
        const lh: f32 = @floatFromInt(self.lineHeightI(weight, size_px));
        var pen_x = x0;
        var line_top = y0;
        // 每条线的基线：吸附一次之后只按整数行高往前走，
        // 于是相邻行间距恒定，不会在 19/20 之间摆（#33）
        var base = snap(y0 + self.ascent(weight, size_px));
        var i: usize = 0;
        // 断点处的状态：整词下移 / 把行末开括号搬走时都要回退到这里
        var w_i: usize = 0;
        var w_pen: f32 = 0;
        var w_n: usize = 0;
        var w_live = false;
        var p_i: usize = 0;
        var p_pen: f32 = 0;
        var p_n: usize = 0;
        var p_live = false;
        var p_open = false;
        // 断行自证：每行结束把字节区间和宽度打出来（`--dump-wrap`）
        var row_from: usize = 0;
        const dump = self.dump_wrap;
        const skip0 = self.bake_skipped;
        while (true) {
            const c_i = i;
            const c_pen = pen_x;
            const c_n = n.*;
            const cp = nextCodepoint(text, &i) orelse break;
            if (cp == '\n') {
                if (dump) dumpRow(text, row_from, c_i, pen_x - x0, size_px);
                row_from = i;
                pen_x = x0;
                line_top += lh;
                base += lh;
                w_live = false;
                p_live = false;
                p_open = false;
                continue;
            }
            if (cp == '\r') continue;
            // 先用 advance 判断折行：advance 与相位无关，拿相位 0 的字形只为量宽度
            const g0_opt = self.glyph(weight, cp, size_px, 0);
            const adv0 = if (g0_opt) |g0| g0.advance else self.advance(weight, size_px, cp);
            if (max_w > 0 and pen_x + adv0 > x0 + max_w and pen_x > x0 and !noLineStart(cp)) {
                var back: ?struct { i: usize, n: usize } = null;
                if (p_open and p_live and p_pen > x0 + 0.01) {
                    back = .{ .i = p_i, .n = p_n };
                } else if (isWordChar(cp) and w_live and w_pen > x0 + 0.01) {
                    back = .{ .i = w_i, .n = w_n };
                }
                // 这一行到此为止：要回退时结束位置是回退点，不是当前这个字
                const line_end = if (back) |b| b.i else c_i;
                if (dump) dumpRow(text, row_from, line_end, pen_x - x0, size_px);
                row_from = line_end;
                pen_x = x0;
                line_top += lh;
                base += lh;
                w_live = false;
                p_live = false;
                p_open = false;
                if (back) |b| {
                    // 回到新行行首重新排，图元和笔位一起退回去
                    i = b.i;
                    n.* = b.n;
                    continue;
                }
                if (cp == ' ') continue;
            }
            const g0 = g0_opt orelse {
                // 这个字烘不出来：位置照走，只是不画（后面的字不能挤过来）
                pen_x += adv0;
                continue;
            };
            // 折行后 pen_x 变了，相位必须重算，否则字会画到上一行的位置
            const ph = self.penPhase(pen_x);
            const g = if (ph.phase == 0) g0 else (self.glyph(weight, cp, size_px, ph.phase) orelse g0);
            if (g.region.w > 0 and n.* < quads.len) {
                quads[n.*] = .{
                    .x = ph.x + g.left,
                    .y = base + @as(f32, @floatFromInt(g.dy)),
                    .w = g.region.w,
                    .h = g.region.h,
                    .color = color,
                    .uv = .{ g.region.u0, g.region.v0, g.region.u1, g.region.v1 },
                    .ct = g.ct,
                };
                self.dumpGlyph(cp, size_px, weight, ph.phase, g, quads[n.*].x, quads[n.*].y);
                n.* += 1;
            }
            pen_x += g.advance;
            if (isWordChar(cp)) {
                if (!w_live) {
                    w_i = c_i;
                    w_pen = c_pen;
                    w_n = c_n;
                    w_live = true;
                }
            } else {
                w_live = false;
            }
            p_i = c_i;
            p_pen = c_pen;
            p_n = c_n;
            p_live = true;
            p_open = isLineEndForbidden(cp);
        }
        if (dump and row_from < text.len) dumpRow(text, row_from, text.len, pen_x - x0, size_px);
        // 整段有没有字被预算掐掉：有就把整块矩形记下来（下一帧盖上，多行时按块最省事）
        if (self.bake_skipped != skip0) {
            const hh = line_top - y0 + lh;
            self.markBudgetDirty(x0, y0, if (max_w > 0) @max(max_w, pen_x - x0) else pen_x - x0, hh);
        }
        return line_top - y0 + lh;
    }
};

/// 打一行断行结果（`--dump-wrap` 开时）：字节区间、宽度、行首尾几个字。
/// 目的是让「断在哪」变成可核对的数字，而不是靠人眼看截图猜
fn dumpRow(src: []const u8, from: usize, to: usize, w: f32, size_px: f32) void {
    if (to > src.len or from > to) {
        std.debug.print("[wrap] bytes {d}..{d} w={d:.1} size={d:.0}\n", .{ from, to, w, size_px });
        return;
    }
    if (to - from <= 160) {
        // 短行整行打出来，核断点最省事
        std.debug.print("[wrap] bytes {d}..{d} w={d:.1} size={d:.0} line=\"{s}\"\n", .{ from, to, w, size_px, src[from..to] });
        return;
    }
    const head_end = @min(to, from + 27);
    const head = src[from..head_end];
    const tail = if (to > from + 27) src[@max(from + 15, to - 15)..to] else "";
    std.debug.print("[wrap] bytes {d}..{d} w={d:.1} size={d:.0} head=\"{s}\" tail=\"{s}\"\n", .{ from, to, w, size_px, head, tail });
}

/// 吸附到整数像素：字形是 1:1 贴图，顶点落在半像素上时 linear 采样会把整张图拉糊
fn snap(v: f32) f32 {
    return @floor(v + 0.5);
}

/// 行首禁则（避头点）
fn noLineStart(cp: u32) bool {
    return switch (cp) {
        '，', '。', '、', '；', '：', '？', '！', '）', '】', '》', '」', '』', '”', '’' => true,
        ',', '.', ';', ':', '?', '!', ')', ']', '}' => true,
        else => false,
    };
}

/// 行尾禁则（避尾）：开括号、开引号不许停在行末，要跟后面的字一起走
fn isLineEndForbidden(cp: u32) bool {
    return switch (cp) {
        '（', '《', '「', '『', '【', '“', '‘', '〈', '〔' => true,
        '(', '[', '{' => true,
        else => false,
    };
}

/// 拉丁字母/数字/连字符这类「不能从中间劈开」的字符
fn isWordChar(cp: u32) bool {
    return switch (cp) {
        'a'...'z', 'A'...'Z', '0'...'9', '\'', '-', '_' => true,
        else => false,
    };
}

/// 逐个解码 UTF-8（0.17 的 Utf8Iterator 不暴露字节游标，自己走）
fn nextCodepoint(text: []const u8, i: *usize) ?u32 {
    if (i.* >= text.len) return null;
    const len: usize = std.unicode.utf8ByteSequenceLength(text[i.*]) catch {
        i.* += 1;
        return null;
    };
    if (i.* + len > text.len) {
        i.* = text.len;
        return null;
    }
    const cp = std.unicode.utf8Decode(text[i.* .. i.* + len]) catch {
        i.* += len;
        return null;
    };
    i.* += len;
    return @as(u32, cp);
}
