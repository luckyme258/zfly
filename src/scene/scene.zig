//! Scene：声明式视图树的载体 + 布局入口 + 图元展开 + 跨帧 Diff。
//!
//! 数据流：状态 → view（app 里声明 scene）→ layout（layout.zig 算 rect）
//!        → flatten（节点展开成 Quad）→ diff（与上一帧快照比对出脏区）→ 后端提交。
//!
//! Diff 只用于**决定重绘范围**：这一版仍每帧全量布局（微秒级），
//! 但"哪些像素变了"不再由手写代码标记，而是由场景快照算出来。
const std = @import("std");
const layout = @import("../layout/layout.zig");
const text_mod = @import("../dwrite_text/text.zig");
const backend_mod = @import("../d3d11_backend/backend.zig");
const diff_mod = @import("diff.zig");
const rich = @import("rich.zig");
const Quad = backend_mod.Quad;

/// 节点类型 + 快照 + Diff 都在 diff.zig（纯逻辑，可以在无窗环境单测）
pub const Kind = diff_mod.Kind;
pub const Diff = diff_mod.Diff;
pub const diff = diff_mod.diff;
/// 诊断开关（`ZFLY_DIFF_WHY=1`）：差异逐条归因到具体字段
pub const diff_mod_pub = diff_mod;

pub const Node = struct {
    box: layout.Box = .{},
    kind: Kind = .box,
    color: [4]f32 = .{ 0, 0, 0, 0 },
    /// 垂直渐变的下端颜色；null = 纯色
    color2: ?[4]f32 = null,
    /// 描边（像素宽 + 颜色）：SDF 里一个 quad 就能出来，边缘照样抗锯齿
    border_w: f32 = 0,
    border_col: [4]f32 = .{ 0, 0, 0, 0 },
    radius: f32 = 0,
    uv: [4]f32 = .{ 0, 0, 0, 0 },
    /// 外部纹理槽位（backend 的 TexId；0 = 不采样，走图集/纯色）
    tex_id: u16 = 0,
    text: []const u8 = "",
    /// 这一条文字改用另一个 Text 实例画（同一个图集、另一套覆盖率管线）。
    /// 文字渲染管线对比页要用：四个块并排显示"同一句字、不同烘焙参数"，
    /// 各实例自带内存字形缓存，图集是共用的。
    text_alt: ?*text_mod.Text = null,
    text_size: f32 = 0,
    weight: u16 = 400,
    text_color: [4]f32 = .{ 0.87, 0.90, 0.95, 1 },
    text_center: bool = false,
    wrap: bool = true,
    /// 行内富文本：空 = 整段一套样式（走老的 drawText/drawLine）
    runs: []const rich.Run = &.{},
    hit_id: ?u32 = null,
    /// 第二十批（无障碍）：这个节点对屏幕阅读器是什么东西（Win32 的 ROLE_SYSTEM_*）。
    /// 0 = 没标（按普通面板报）。只有**能被聚焦/能按**的控件才值得标。
    role: u32 = 0,
    /// 第二十二批：控件自己知道的**状态位**（MSAA STATE_SYSTEM_*：选中/勾上/半选）。
    /// Acc 层的 accState 只补 focusable/focused，控件语义位在这里累计。
    a11y_state: u32 = 0,
    /// 是不是 Tab 停靠点（焦点链按建树顺序走这些节点）。
    /// 只有"整块参与键盘"的节点才标：列表/表格的行不标（整张表是一个停靠点，
    /// 行内还用 ↑↓ 走），否则一次 Tab 会把 5000 行全过一遍。
    tabbable: bool = false,
    /// 跨帧身份（diff 用）：打了 key 的节点按 key 配对，兄弟增删不会让脏区整屏化。
    /// 只有"会出现/消失的节点"需要打（组合串容器、菜单、列表行），静态节点一律留 null。
    key: ?u32 = null,
    /// 交互角色的语义 id（hover / press 用它而不是坐标）
    kids: std.ArrayListUnmanaged(*layout.Box) = .empty,
    /// 裁剪子树到自身矩形（滚动容器的视口）
    clips: bool = false,
    /// 子树纵向偏移：内容上移 = 正值（滚动条往下拉）
    scroll_y: f32 = 0,
    /// 横向滚动偏移（第十七批补：滚动容器原来只有竖向）。clips 容器专用。
    scroll_x: f32 = 0,
    /// 浮层根：不参与父级 flex 流，单独布局后平移到 (ox, oy)，
    /// 展开时排在所有普通节点之后（= 画在最上层），不受父级裁剪影响
    overlay: bool = false,
    ox: f32 = 0,
    oy: f32 = 0,

    /// 垂直渐变：上端 top、下端 bottom（同色即等价于纯色）
    pub fn gradient(self: *Node, top: [4]f32, bottom: [4]f32) *Node {
        self.color = top;
        self.color2 = bottom;
        return self;
    }

    /// 描边：w 像素、颜色 c。可以只描边不填充（把 color 的 alpha 留 0）
    pub fn outline(self: *Node, w: f32, c: [4]f32) *Node {
        self.border_w = w;
        self.border_col = c;
        return self;
    }

    /// 填充 + 1px 描边：面板"高光边"的最短写法
    pub fn panel(self: *Node, bg: [4]f32, edge: [4]f32) *Node {
        self.color = bg;
        self.border_w = 1;
        self.border_col = edge;
        return self;
    }

    /// 给节点一个跨帧身份：diff 会按 key 而不是"兄弟位置"配对它。
    /// 只在"这帧可能有、下帧可能没有"的节点上用，静态节点不需要。
    pub fn keyed(self: *Node, k: u32) *Node {
        self.key = k;
        return self;
    }

    /// 让这个节点可点击：命中测试命中它就返回 `id`。
    /// （`keyed` 管的是跨帧 diff 身份，管不了命中，两件事分开。）
    pub fn interactive(self: *Node, id: u32) *Node {
        self.hit_id = id;
        return self;
    }

    /// 标记成 Tab 停靠点（可点击 + 参与 Tab 顺序）。一般跟 `interactive` 连着用：
    /// `_ = (try sc.box(...)).interactive(id).tabStop();`
    pub fn tabStop(self: *Node) *Node {
        self.tabbable = true;
        return self;
    }
};

/// 每帧一棵树，节点从帧 arena 分配
pub const Scene = struct {
    /// 兼容既有调用：`scene.Scene.Snap`（定义在 diff.zig）
    pub const Snap = diff_mod.Snap;

    arena: std.mem.Allocator,
    text: *text_mod.Text,
    root: *Node = undefined,
    node_count: usize = 0,
    /// 本帧所有节点（建树顺序）。布局求解之后要按 hit_id 反查矩形
    /// （焦点环、后续的锚点浮层都要这个），所以顺手记一份。
    nodes: std.ArrayListUnmanaged(*Node) = .empty,
    /// 浮层根列表：按加入顺序决定 z 序（后加的压在上面）
    overlays: std.ArrayListUnmanaged(*Node) = .empty,
    /// 实心图元（box）的整体不透明度倍数：1.0 全不透明。
    /// 注意它只让"面板透出自己的底"，透不到桌面（那是呈现架构的事）。
    box_alpha: f32 = 1.0,

    pub fn init(arena: std.mem.Allocator, text: *text_mod.Text) !Scene {
        var s = Scene{ .arena = arena, .text = text };
        const root = try s.newNode();
        root.box.style = .{ .axis = .column, .cross_align = .stretch };
        s.root = root;
        return s;
    }

    /// **公开测量入口**：量一段纯文本在给定宽度下占多高（像素）。
    ///
    /// 用途是"先算高、再建节点"——不定高列表要在建树前知道每行多高，才能
    /// 自己维护前缀和交给 `vlist.offsets`。立即模式下没有这个入口，这个顺序转不起来。
    ///
    /// - `size_px`、`max_w` 都是**像素**，不是 DIP：调用方自己乘 `api.scale`。
    /// - `max_w = 0` 表示不折行（按单行量）。
    /// - 与 `scene.label` 走同一条测量路径（`Text.measureText`），同一段文本、
    ///   同一字号字宽下结果一致，不会出现"量出来 300、画出来 320"。
    /// - 命中 `measure_cache`，重复量同一段是亚微秒级；**内容变了就全 miss**
    ///   （键含内容），流式追加的代价实测见 `docs/排错手册.md`。
    pub fn measureText(self: *Scene, text: []const u8, size_px: f32, weight: u16, max_w: f32) text_mod.Measure {
        return self.text.measureText(text, size_px, weight, max_w);
    }

    fn newNode(self: *Scene) !*Node {
        const n = try self.arena.create(Node);
        n.* = .{};
        self.node_count += 1;
        self.nodes.append(self.arena, n) catch {};
        return n;
    }

    /// 按 hit_id 找节点（布局求解之后才有意义：`box.rect` 那时才是绝对值）。
    pub fn findByHit(self: *Scene, id: u32) ?*Node {
        for (self.nodes.items) |n| {
            if (n.hit_id) |h| {
                if (h == id) return n;
            }
        }
        return null;
    }

    /// 收集 Tab 停靠点（建树顺序 = DOM 顺序，浮层节点自然排在后面）。
    /// 用调用方给的定长缓冲，收集不下的直接丢掉尾巴——焦点链宁可少几个，
    /// 也不能为了它每帧分配。
    pub fn collectTabStops(self: *Scene, buf: []u32) []u32 {
        var n: usize = 0;
        for (self.nodes.items) |node| {
            if (n >= buf.len) break;
            if (!node.tabbable) continue;
            const id = node.hit_id orelse continue;
            buf[n] = id;
            n += 1;
        }
        return buf[0..n];
    }

    /// 落在给定矩形内的第一段文字（无障碍要名字：按钮/勾选框的文字是子节点）。
    /// 用"包含"判断而不是真的爬子树，因为 nodes 是平表、顺序就是建树顺序，
    /// 子节点一定排在自己的容器后面；容器内的文字不会跑到别人格子里。
    pub fn textInside(self: *Scene, r: layout.Rect) []const u8 {
        for (self.nodes.items) |n| {
            if (n.text.len == 0) continue;
            const b = n.box.rect;
            if (b.w <= 0 or b.h <= 0) continue;
            const eps: f32 = 1.5;
            if (b.x >= r.x - eps and b.y >= r.y - eps and
                b.x + b.w <= r.x + r.w + eps and b.y + b.h <= r.y + r.h + eps) return n.text;
        }
        return "";
    }

    fn attach(self: *Scene, parent: ?*Node, n: *Node) !*Node {
        if (parent) |p| try p.kids.append(self.arena, &n.box);
        return n;
    }

    pub fn box(self: *Scene, parent: ?*Node, style: layout.Style, color: [4]f32, radius: f32) !*Node {
        const n = try self.newNode();
        n.kind = .box;
        n.box.style = style;
        n.color = color;
        n.radius = radius;
        return self.attach(parent, n);
    }

    pub fn image(self: *Scene, parent: ?*Node, style: layout.Style, uv: [4]f32) !*Node {
        const n = try self.newNode();
        n.kind = .image;
        n.box.style = style;
        n.uv = uv;
        n.color = .{ 1, 1, 1, 1 };
        n.box.intrinsic = .{ .w = style.width orelse 0, .h = style.height orelse 0 };
        return self.attach(parent, n);
    }

    /// 外部纹理图元（全彩图片）：tex 是 backend 的 TexId，uv 为 0..1 贴图坐标
    pub fn imageTex(self: *Scene, parent: ?*Node, style: layout.Style, tex: u16, uv: [4]f32) !*Node {
        const n = try self.image(parent, style, uv);
        n.tex_id = tex;
        return n;
    }

    pub fn label(
        self: *Scene,
        parent: ?*Node,
        style: layout.Style,
        str: []const u8,
        size_px: f32,
        color: [4]f32,
        weight: u16,
        wrap: bool,
    ) !*Node {
        const n = try self.newNode();
        n.kind = .text;
        n.box.style = style;
        // 契约：label 拥有自己的字符串副本。调用方可以随便传栈上缓冲、临时的
        // bufPrint 结果，帧与帧之间不会悬空（以前传栈内存会渲染成一片豆腐块）。
        // 副本落在帧 arena 上，随每帧 reset，不会无界增长。
        n.text = try self.arena.dupe(u8, str);
        n.text_size = size_px;
        n.weight = weight;
        n.text_color = color;
        n.wrap = wrap;
        n.box.measure = textMeasure;
        n.box.ctx = self.text;
        const single_w = self.text.measure(str, size_px, weight);
        n.box.intrinsic = .{ .w = single_w, .h = @floatFromInt(self.text.lineHeightI(weight, size_px)) };
        return self.attach(parent, n);
    }

    /// 行内富文本：在 label 的基础上挂 runs，intrinsic 改按富文本排版重算，
    /// 高度测量也换成 rich 版（否则折行后的实际行数和 label 量出来的对不上）。
    pub fn richLabel(
        self: *Scene,
        parent: ?*Node,
        style: layout.Style,
        str: []const u8,
        size_px: f32,
        color: [4]f32,
        weight: u16,
        runs: []const rich.Run,
        wrap: bool,
    ) !*Node {
        const n = try self.label(parent, style, str, size_px, color, weight, wrap);
        if (runs.len == 0) return n;
        n.runs = runs;
        n.box.ctx = self;
        n.box.measure = textMeasureRich;
        const spec = rich.Spec{
            .text = str,
            .base_size = size_px,
            .base_weight = weight,
            .runs = runs,
            .max_w = if (wrap and style.width != null) style.width.? else 0,
        };
        const lay = try rich.layout(self.arena, spec, meterOf(self.text));
        n.box.intrinsic = .{ .w = lay.width, .h = lay.height };
        return n;
    }

    pub fn spacer(self: *Scene, parent: ?*Node, grow: f32) !*Node {
        const n = try self.newNode();
        n.kind = .spacer;
        // 注意：宽高必须留 null。写 0 的话叶子节点会走 `st.height orelse force_h`，
        // 显式的 0 会把 grow 分配到的空间吞掉（row 轴能长、column 轴永远 0 高）。
        n.box.style = .{ .grow = grow };
        return self.attach(parent, n);
    }

    /// 新建一个浮层根：固定在 (x, y) 的一块 w×h 画布，内部照常走 flex。
    /// 浮层不参与任何父容器的布局与裁剪 —— 它是独立的一棵树。
    pub fn layer(
        self: *Scene,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        color: [4]f32,
        radius: f32,
    ) !*Node {
        const n = try self.newNode();
        n.kind = .box;
        n.overlay = true;
        n.ox = x;
        n.oy = y;
        n.color = color;
        n.radius = radius;
        n.box.style = .{ .axis = .column, .width = w, .height = h, .cross_align = .stretch };
        try self.overlays.append(self.arena, n);
        return n;
    }

    fn fill(self: *Scene, n: *Node) void {
        n.box.children = n.kids.items;
        for (n.kids.items) |b| {
            const c: *Node = @fieldParentPtr("box", b);
            self.fill(c);
        }
    }

    /// 第一步收尾：固化子树切片 → 布局普通树。
    /// 浮层要等这一步之后才能建（它得知道锚点节点的真实矩形）。
    pub fn solveRoot(self: *Scene, view_w: f32, view_h: f32) void {
        self.fill(self.root);
        self.root.box.style.width = view_w;
        self.root.box.style.height = view_h;
        layout.solve(&self.root.box, view_w);
    }

    /// 第二步收尾：浮层各自布局，再整体平移到锚点位置。
    pub fn solveOverlays(self: *Scene, view_w: f32) void {
        for (self.overlays.items) |ov| self.solveOverlayOne(ov, view_w);
    }

    /// 单独求解一个浮层。给"布局完了才发现要加一层"的场景用
    /// （焦点环就是：控件的矩形要等浮层求解之后才知道）。
    pub fn solveOverlayOne(self: *Scene, ov: *Node, view_w: f32) void {
        self.fill(ov);
        const w = ov.box.style.width orelse view_w;
        layout.solve(&ov.box, w);
        shiftSelf(ov, ov.ox, ov.oy);
    }

    /// 展开成图元列表（树序 = z 序；浮层整块排在最后 = 压在最上层）
    pub fn flatten(self: *Scene, quads: []Quad, n: *usize) void {
        self.walk(self.root, quads, n, 0, 0, null);
        for (self.overlays.items) |ov| self.walk(ov, quads, n, 0, 0, null);
    }

    /// 子树内容的纵向包围高（相对节点自身 top），滚动夹紧用
    pub fn contentHeight(node: *Node) f32 {
        var max_y: f32 = 0;
        for (node.kids.items) |b| {
            const c: *Node = @fieldParentPtr("box", b);
            max_y = @max(max_y, c.box.rect.y + c.box.rect.h - node.box.rect.y);
        }
        return max_y;
    }

    fn walk(self: *Scene, node: *Node, quads: []Quad, n: *usize, dx: f32, dy: f32, clip_in: ?[4]f32) void {
        const base = node.box.rect;
        const r = layout.Rect{ .x = base.x + dx, .y = base.y + dy, .w = base.w, .h = base.h };
        // 本节点自己是不是裁剪容器：子树的光标要跟着它的 scroll_y 走
        const child_dx = dx - node.scroll_x;
        const child_dy = dy - node.scroll_y;
        var clip = clip_in;
        if (node.clips) {
            const own = [4]f32{ r.x, r.y, r.x + r.w, r.y + r.h };
            clip = if (clip) |c| intersect(c, own) else own;
        }
        const start = n.*;
        switch (node.kind) {
            .box => {
                // 只描边不填充也是合法的：填充 alpha 为 0 但有边，就得吐 quad
                const visible = node.color[3] > 0 or (node.border_w > 0 and node.border_col[3] > 0);
                if (visible and r.w > 0.5 and r.h > 0.5 and n.* < quads.len) {
                    quads[n.*] = .{
                        .x = r.x,
                        .y = r.y,
                        .w = r.w,
                        .h = r.h,
                        .color = .{ node.color[0], node.color[1], node.color[2], node.color[3] * self.box_alpha },
                        .radius = node.radius,
                        .border_w = node.border_w,
                        .border_col = node.border_col,
                    };
                    if (node.color2) |c2| {
                        quads[n.*].color2 = .{ c2[0], c2[1], c2[2], c2[3] * self.box_alpha };
                    }
                    n.* += 1;
                }
            },
            .image => {
                if (n.* < quads.len) {
                    quads[n.*] = .{
                        .x = r.x,
                        .y = r.y,
                        .w = r.w,
                        .h = r.h,
                        .color = node.color,
                        .uv = node.uv,
                        .tex = node.tex_id,
                    };
                    n.* += 1;
                }
            },
            .text => {
                if (node.text.len == 0) return;
                const tx = node.text_alt orelse self.text;
                if (node.runs.len > 0) {
                    self.drawRich(node, r, quads, n) catch {};
                } else if (node.wrap) {
                    _ = tx.drawText(quads, n, node.text, r.x, r.y, node.text_size, node.text_color, r.w, node.weight);
                } else {
                    const lw = tx.measure(node.text, node.text_size, node.weight);
                    const tx0 = if (node.text_center) r.x + (r.w - lw) * 0.5 else r.x;
                    _ = tx.drawLine(quads, n, node.text, tx0, r.y, node.text_size, node.text_color, 0, node.weight);
                }
            },
            .spacer => {},
        }
        // 新出的图元继承当前裁剪矩形（文本一次吐很多个 quad，统一在这里贴）
        if (clip) |c| {
            for (quads[start..n.*]) |*q| q.clip = c;
        }
        for (node.kids.items) |b| {
            const c: *Node = @fieldParentPtr("box", b);
            self.walk(c, quads, n, child_dx, child_dy, clip);
        }
    }

    /// 按 run 排版后逐片段绘制。灰底/下划线是文字 quad 之前追加的纯色 quad，
    /// 同一个节点、同一段 quad 序里先底后字，天然同层。
    fn drawRich(self: *Scene, node: *Node, r: layout.Rect, quads: []Quad, n: *usize) !void {
        const spec = rich.Spec{
            .text = node.text,
            .base_size = node.text_size,
            .base_weight = node.weight,
            .runs = node.runs,
            .max_w = if (node.wrap) r.w else 0,
        };
        const lay = try rich.layout(self.arena, spec, meterOf(self.text));

        // 每行的行顶（行高逐行累加，行高取的是该行最大）
        const tops = try self.arena.alloc(f32, lay.lines);
        var acc: f32 = r.y;
        for (0..lay.lines) |k| {
            tops[k] = acc;
            acc += lay.line_h[k];
        }

        for (lay.items) |it| {
            const li = it.line;
            if (li >= lay.lines) continue;
            const lt = tops[li];
            const lh = lay.line_h[li];
            // 统一基线：本行所有 run 都朝这一条整数基线对齐（行高取最大 ascent 的直接结果）
            const bl = @floor(lt + lay.line_ascent[li] + 0.5);
            const st = if (it.run < node.runs.len) node.runs[it.run].style else rich.Style{};
            const size = rich.effSize(spec, it.run);
            const weight = rich.effWeight(spec, it.run);
            const color = if (st.color[3] > 0) st.color else node.text_color;
            const bx = r.x + it.x;

            if (st.bg[3] > 0 and n.* < quads.len) {
                quads[n.*] = .{
                    .x = bx - 2,
                    .y = lt,
                    .w = it.w + 4,
                    .h = lh,
                    .color = st.bg,
                    .radius = 3,
                };
                n.* += 1;
            }
            if (st.underline and n.* < quads.len) {
                quads[n.*] = .{ .x = bx, .y = bl + 2, .w = it.w, .h = 1.5, .color = color };
                n.* += 1;
            }
            // drawLine 内部 base = snap(y0 + ascent)：传 y0 = bl - ascent 就把基线钉死在 bl
            const asc_run = self.text.ascent(weight, size);
            _ = self.text.drawLine(quads, n, node.text[it.from..it.to], bx, bl - asc_run, size, color, 0, weight);
        }
    }

    // ---- 快照（Diff 本身在 diff.zig）----

    pub fn snapshot(self: *Scene, out: *std.ArrayListUnmanaged(Snap), alloc: std.mem.Allocator) !void {
        out.clearRetainingCapacity();
        try self.snapWalk(self.root, out, alloc, 0, 0, null);
        for (self.overlays.items) |ov| try self.snapWalk(ov, out, alloc, 0, 0, null);
    }

    fn snapWalk(self: *Scene, node: *Node, out: *std.ArrayListUnmanaged(Snap), alloc: std.mem.Allocator, dx: f32, dy: f32, clip_in: ?[4]f32) !void {
        const base = node.box.rect;
        const r = layout.Rect{ .x = base.x + dx, .y = base.y + dy, .w = base.w, .h = base.h };
        var clip = clip_in;
        if (node.clips) {
            const own = [4]f32{ r.x, r.y, r.x + r.w, r.y + r.h };
            clip = if (clip) |c| intersect(c, own) else own;
        }
        try out.append(alloc, .{
            .rect = r,
            .kind = node.kind,
            .color = node.color,
            .color2 = node.color2,
            .radius = node.radius,
            .border_w = node.border_w,
            .border_col = node.border_col,
            .uv = node.uv,
            .tex = node.tex_id,
            // runs 摘要折进同一个 hash：runs 变了但文字没变，也必须判成"变了"（否则不重绘）
            .text_hash = if (node.text.len > 0) std.hash.Wyhash.hash(0, node.text) ^ runsHash(node.runs) else 0,
            .text_size = node.text_size,
            .hit_id = node.hit_id,
            .clip = clip,
            .key = node.key,
        });
        const child_dx = dx - node.scroll_x;
        const child_dy = dy - node.scroll_y;
        for (node.kids.items) |b| {
            const c: *Node = @fieldParentPtr("box", b);
            try self.snapWalk(c, out, alloc, child_dx, child_dy, clip);
        }
    }
};

/// 把整棵子树按 (dx, dy) 平移：浮层先按局部坐标布局，再整体挪到锚点位置
fn shiftSelf(n: *Node, dx: f32, dy: f32) void {
    n.box.rect.x += dx;
    n.box.rect.y += dy;
    for (n.kids.items) |b| {
        const c: *Node = @fieldParentPtr("box", b);
        shiftSelf(c, dx, dy);
    }
}

/// 裁剪矩形求交（嵌套滚动容器用）
fn intersect(a: [4]f32, b: [4]f32) [4]f32 {
    return .{ @max(a[0], b[0]), @max(a[1], b[1]), @min(a[2], b[2]), @min(a[3], b[3]) };
}

pub fn unionRect(a: layout.Rect, b: layout.Rect) layout.Rect {
    if (a.w <= 0 and a.h <= 0) return b;
    if (b.w <= 0 and b.h <= 0) return a;
    const x0 = @min(a.x, b.x);
    const y0 = @min(a.y, b.y);
    const x1 = @max(a.x + a.w, b.x + b.w);
    const y1 = @max(a.y + a.h, b.y + b.h);
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

fn textMeasure(ctx: ?*anyopaque, box: *layout.Box, max_w: f32) f32 {
    const t: *text_mod.Text = @ptrCast(@alignCast(ctx.?));
    const node: *Node = @fieldParentPtr("box", box);
    const m = t.measureText(node.text, node.text_size, node.weight, if (node.wrap) max_w else 0);
    return m.h;
}

/// 富文本节点的高度测量：走 rich 排版（折行点可能落在 run 边界，和整段测量不一样）
fn textMeasureRich(ctx: ?*anyopaque, box: *layout.Box, max_w: f32) f32 {
    const self: *Scene = @ptrCast(@alignCast(ctx.?));
    const node: *Node = @fieldParentPtr("box", box);
    const mw: f32 = if (node.wrap) max_w else 0;
    const key = richKey(node, mw);
    if (self.text.rich_h_cache.get(key)) |h| return h;
    const spec = rich.Spec{
        .text = node.text,
        .base_size = node.text_size,
        .base_weight = node.weight,
        .runs = node.runs,
        .max_w = mw,
    };
    const lay = rich.layout(self.arena, spec, meterOf(self.text)) catch return 0;
    // 富文本每帧要排两次（量高一次、绘制一次），这里把量高那次的结果留住
    if (self.text.rich_h_cache.count() > 512) self.text.rich_h_cache.clearRetainingCapacity();
    self.text.rich_h_cache.put(key, lay.height) catch {};
    return lay.height;
}

/// 富文本量高的缓存键：内容 + runs（区间与影响折行的样式）+ 基础字号/字重 + 可用宽。
/// 颜色、底色不参与折行，不进键（否则键变长而命中率不变）。
fn richKey(node: *Node, max_w: f32) u64 {
    const P: u64 = 0x100000001b3;
    var h: u64 = 0xcbf29ce484222325;
    for (node.text) |b| {
        h ^= b;
        h *%= P;
    }
    for (node.runs) |r| {
        h ^= @as(u64, r.from);
        h *%= P;
        h ^= @as(u64, r.to);
        h *%= P;
        h ^= @as(u64, r.style.weight);
        h *%= P;
        h ^= @as(u64, @as(u32, @bitCast(r.style.size)));
        h *%= P;
        h ^= @as(u64, @intFromBool(r.style.underline));
        h *%= P;
    }
    h ^= @as(u64, @as(u32, @bitCast(node.text_size)));
    h *%= P;
    h ^= @as(u64, node.weight);
    h *%= P;
    h ^= @as(u64, @as(u32, @bitCast(max_w)));
    h *%= P;
    return h;
}

/// rich 层要的三个回调（注意它收 size/weight，text.zig 是 weight/size，这里做转换）
fn rbMeasure(ctx: ?*anyopaque, bytes: []const u8, size: f32, weight: u16) f32 {
    const t: *text_mod.Text = @ptrCast(@alignCast(ctx.?));
    return t.measure(bytes, size, weight);
}

fn rbAscent(ctx: ?*anyopaque, size: f32, weight: u16) f32 {
    const t: *text_mod.Text = @ptrCast(@alignCast(ctx.?));
    return t.ascent(weight, size);
}

fn rbLineHeight(ctx: ?*anyopaque, size: f32, weight: u16) i32 {
    const t: *text_mod.Text = @ptrCast(@alignCast(ctx.?));
    return t.lineHeightI(weight, size);
}

fn meterOf(t: *text_mod.Text) rich.Meter {
    return .{ .ctx = t, .measure = rbMeasure, .ascent = rbAscent, .line_height = rbLineHeight };
}

/// runs 的内容摘要（快照身份用）。空 runs 返回 0，不影响纯文本节点（text_hash 保持原值）。
fn runsHash(runs: []const rich.Run) u64 {
    if (runs.len == 0) return 0;
    var h: u64 = 0x243f6a8885a308d3;
    for (runs) |r| {
        h = mix(h, r.from);
        h = mix(h, r.to);
        h = mix(h, @as(u64, r.style.weight));
        h = mix(h, f32bits(r.style.size));
        for (r.style.color) |c| h = mix(h, f32bits(c));
        for (r.style.bg) |c| h = mix(h, f32bits(c));
        h = mix(h, @intFromBool(r.style.underline));
    }
    return h;
}

fn mix(seed: u64, v: u64) u64 {
    var x = seed ^ v;
    x = x *% 0x100000001b3;
    x ^= x >> 29;
    return x;
}

fn f32bits(v: f32) u64 {
    return @as(u64, @as(u32, @bitCast(v)));
}

test "runsHash：样式变了 hash 就变，空 runs 仍是 0" {
    const base = [_]rich.Run{.{ .from = 0, .to = 3, .style = .{} }};
    const bold = [_]rich.Run{.{ .from = 0, .to = 3, .style = .{ .weight = 700 } }};
    const link = [_]rich.Run{.{ .from = 0, .to = 3, .style = .{ .underline = true, .color = .{ 0.4, 0.6, 1, 1 } } }};
    const empty: []const rich.Run = &.{};
    try std.testing.expectEqual(@as(u64, 0), runsHash(empty));
    try std.testing.expect(runsHash(&base) != runsHash(&bold));
    try std.testing.expect(runsHash(&bold) != runsHash(&link));
    try std.testing.expectEqual(runsHash(&link), runsHash(&link));
}
