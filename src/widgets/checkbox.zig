//! 勾选框（Checkbox）：一个圆角小方块 + 一段文案，支持 off/on/mixed 三态。
//!
//! 规格照 MyGo `ui/coreCheckbox` / `checkboxFace` / `CheckState` 搬过来：
//! - 方块边长 `Space(4)` = 16、圆角 `Space(1)` = 4、与文案间距 `Space(2)` = 8
//! - 三态编码照 MyGo 的 `checked`（1=off 2=on 3=mixed）
//! - **偏差**：MyGo 的勾是 22%/52% → 42%/71% → 78%/31% 三点折线，zfly 现在没有
//!   线段图元（Kind 只有 box/image/text/spacer），所以 on 画成"实心块 + 内白块"，
//!   mixed 画成"横向白条"。等 scene 加了 path 再换回折线，外观差异只在这一处。
//!
//! 和 Button/Toggle 同一套口径：纯函数、不持状态、不吞事件；点击由调用方在
//! `click(id)` 里自己翻转。`disabled` 时不给 `hit_id`，点不到。

const std = @import("std");
const scene = @import("../scene/scene.zig");
const layout = @import("../layout/layout.zig");

const Node = scene.Node;

pub const CheckState = enum(u2) { off = 1, on = 2, mixed = 3 };

pub const Style = struct {
    /// 方块边长（MyGo `Space(4)`）
    size: f32 = 16,
    radius: f32 = 4,
    /// 未选中：透明底 + 1px 描边
    edge: [4]f32 = .{ 0.40, 0.40, 0.44, 1 },
    edge_hot: [4]f32 = .{ 0.58, 0.58, 0.63, 1 },
    /// 选中：强调色实心
    fill: [4]f32 = .{ 0.35, 0.62, 1.0, 1 },
    fill_hot: ?[4]f32 = null,
    /// on 的内白块 / mixed 的白条
    mark: [4]f32 = .{ 1, 1, 1, 1 },
    /// 白块相对方块的内缩
    mark_pad: f32 = 3.5,
    label: [4]f32 = .{ 0.92, 0.92, 0.94, 1 },
    gap: f32 = 8,
    font_size: f32 = 13,
    weight: u16 = 400,
    dim: f32 = 0.45,
};

pub const Look = struct {
    size: f32,
    radius: f32,
    bg: [4]f32,
    edge: [4]f32,
    edge_w: f32,
    mark: [4]f32,
    mark_pad: f32,
    gap: f32,
    font_size: f32,
    weight: u16,
    label: [4]f32,
    clickable: bool,
};

pub const Checkbox = struct {
    id: u32,
    label: ?[]const u8 = null,
    /// 第二十二批：读屏念的名字。表格里的勾选框没有可见 label（文件名画在格子外），
    /// 但它对读屏必须有个名字；这个字段只进无障碍，不画。
    a11y_name: ?[]const u8 = null,
    state: CheckState = .off,
    disabled: bool = false,
    style: Style = .{},

    /// 状态位：勾上 = CHECKED(0x10)，半选 = MIXED(0x20)；读屏靠这两位报"已选/半选"
    pub fn a11yState(self: Checkbox) u32 {
        return switch (self.state) {
            .off => 0,
            .on => 0x00000010,
            .mixed => 0x00000020,
        };
    }

    pub fn resolve(self: Checkbox, hot: bool, s: f32) Look {
        const st = self.style;
        const size = st.size * s;
        const radius = st.radius * s;
        const gap = st.gap * s;
        const font = st.font_size * s;
        const mark_pad = st.mark_pad * s;

        if (self.disabled) {
            const on = self.state != .off;
            return .{
                .size = size,
                .radius = radius,
                .bg = if (on) dim(st.fill, st.dim) else .{ 0, 0, 0, 0 },
                .edge = dim(st.edge, st.dim),
                .edge_w = if (on) 0 else 1 * s,
                .mark = dim(st.mark, st.dim),
                .mark_pad = mark_pad,
                .gap = gap,
                .font_size = font,
                .weight = st.weight,
                .label = dim(st.label, st.dim),
                .clickable = false,
            };
        }

        const on = self.state != .off;
        var fill = st.fill;
        if (hot) {
            if (st.fill_hot) |h| fill = h;
        }
        return .{
            .size = size,
            .radius = radius,
            .bg = if (on) fill else .{ 0, 0, 0, 0 },
            .edge = if (hot) st.edge_hot else st.edge,
            .edge_w = if (on) 0 else 1 * s,
            .mark = st.mark,
            .mark_pad = mark_pad,
            .gap = gap,
            .font_size = font,
            .weight = st.weight,
            .label = st.label,
            .clickable = true,
        };
    }

    pub fn draw(self: Checkbox, sc: *scene.Scene, parent: ?*Node, api: anytype, s: f32) !*Node {
        const hot = if (api.hover()) |h| h == self.id else false;
        return self.drawWith(sc, parent, hot, s);
    }

    pub fn drawWith(self: Checkbox, sc: *scene.Scene, parent: ?*Node, hot: bool, s: f32) !*Node {
        const lk = self.resolve(hot, s);
        // 行宽**贴着内容**，不跟着父级 stretch 撑满：焦点环是照节点矩形画的，
        // 撑满的行会让环横贯整个面板（MyGo 的环贴的就是控件自身盒子）。
        var row_w: f32 = lk.size;
        if (self.label) |txt| row_w = lk.size + lk.gap + sc.text.measure(txt, lk.font_size, lk.weight);
        const row = try sc.box(parent, .{
            .axis = .row,
            .width = row_w,
            .gap = lk.gap,
            .cross_align = .center,
        }, .{ 0, 0, 0, 0 }, 0);
        if (lk.clickable) row.hit_id = self.id;
        row.tabbable = true;
        // 无障碍语义：0x2C = ROLE_SYSTEM_CHECKBUTTON（读屏报"复选框"）
        row.role = 0x0000002C;
        // 第二十二批：名字（可见 label 是子节点文字，容器自己为空；表格里连 label 都没有，
        // 靠 a11y_name 从外面塞进来）+ 勾选状态位
        if (self.label) |txt| {
            row.text = txt;
        } else if (self.a11y_name) |nm| {
            row.text = nm;
        }
        row.a11y_state = self.a11yState();

        const box = try sc.box(row, .{
            .axis = .row,
            .width = lk.size,
            .height = lk.size,
            .main_align = .center,
            .cross_align = .center,
        }, lk.bg, lk.radius);
        if (lk.edge_w > 0) _ = box.outline(lk.edge_w, lk.edge);

        switch (self.state) {
            .off => {},
            // 勾：真机验证过 `✓`（U+2713）在 DirectWrite 下有字，就画字形。
            // MyGo 是 22%/52%→42%/71%→78%/31% 的三点折线，我们没有线段图元，
            // 但字形反而更接近原生观感，等 path 落地也不一定要换回去。
            .on => {
                _ = try sc.label(box, .{}, "✓", lk.size * 0.78, lk.mark, 700, false);
            },
            // 混合态：横向白条（"全选"框的半选）
            .mixed => {
                const w = @max(2, lk.size - lk.mark_pad * 2);
                const h = @max(1.5, 2 * s);
                _ = try sc.box(box, .{ .width = w, .height = h }, lk.mark, h / 2);
            },
        }

        if (self.label) |txt| {
            _ = try sc.label(row, .{}, txt, lk.font_size, lk.label, lk.weight, false);
        }
        return row;
    }
};

fn dim(c: [4]f32, k: f32) [4]f32 {
    return .{ c[0] * k, c[1] * k, c[2] * k, c[3] * k };
}

test "checkbox.resolve：三态取不同外观，禁用不可点" {
    const cb = Checkbox{ .id = 1, .state = .on };
    const on = cb.resolve(false, 1.0);
    try std.testing.expectEqual(cb.style.fill, on.bg);
    try std.testing.expectEqual(@as(f32, 0), on.edge_w);
    try std.testing.expect(on.clickable);

    const off = (Checkbox{ .id = 1 }).resolve(false, 1.0);
    try std.testing.expectEqual(@as(f32, 0), off.bg[3]);
    try std.testing.expectEqual(@as(f32, 1), off.edge_w);

    const mixed = (Checkbox{ .id = 1, .state = .mixed }).resolve(false, 1.0);
    try std.testing.expectEqual(cb.style.fill, mixed.bg);

    const d = (Checkbox{ .id = 1, .state = .on, .disabled = true }).resolve(true, 1.0);
    try std.testing.expect(!d.clickable);
    try std.testing.expect(d.mark[0] < 1.0);
}

test "checkbox.resolve：缩放只作用在尺寸上" {
    const lk = (Checkbox{ .id = 1 }).resolve(false, 2.0);
    try std.testing.expectEqual(@as(f32, 32), lk.size);
    try std.testing.expectEqual(@as(f32, 8), lk.radius);
    try std.testing.expectEqual(@as(f32, 16), lk.gap);
}

test "checkbox.draw 能被引用" {
    _ = Checkbox.draw;
    _ = Checkbox.drawWith;
}

test "checkbox.a11yState：勾上报 CHECKED(0x10)，半选报 MIXED(0x20)，关着报 0" {
    try std.testing.expectEqual(@as(u32, 0), (Checkbox{ .id = 1 }).a11yState());
    try std.testing.expectEqual(@as(u32, 0x10), (Checkbox{ .id = 1, .state = .on }).a11yState());
    try std.testing.expectEqual(@as(u32, 0x20), (Checkbox{ .id = 1, .state = .mixed }).a11yState());
}
