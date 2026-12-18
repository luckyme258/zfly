//! 文本编辑内核（纯逻辑，不碰 Win32、不碰 D3D11，可在无窗测试里跑）。
//!
//! 存储是 UTF-8 字节缓冲 + 字节偏移光标。所有移动/删除都走"码点边界"，
//! 所以中文、emoji 都不会被切成半个字节。选区用 anchor + cursor 两个偏移表示：
//! `anchor == null` 表示没有选区（光标是单点）。
//!
//! 这一层只管"文本和光标该是什么状态"，宽度、点击落点、绘制都在上层算——
//! 因为字宽依赖 DirectWrite，而这里要能在 `zig build test` 里跑。
//!
//! == 多行（第一步：纯逻辑）==
//! 多行**没有引入行表**：`\n` 就是一个普通字节，存在同一个扁平缓冲里。
//! 这样 insert / backspace / delete / 选区跨行全部天然成立，老代码一行都不用改；
//! 行只是"按 `\n` 切出来的读视图"，按需扫描（缓冲最多 4 KB，O(n) 扫描完全够）。
//!
//! 上下移动保持"列"用的是**码点列**，不是像素列：逻辑层拿不到字宽。
//! 中文每字一个码点、视觉宽度却是 ASCII 的两倍，所以码点列在混排下会左右偏一点；
//! 要做到像素级对齐，得等 UI 层把 DirectWrite 的测量回调注入进来（第二步）。

const std = @import("std");

/// 缓冲容量（由 512 抬到 4 KB）。`Editor` 是值类型，容量直接决定结构大小：
/// 4 KB 对单个输入框（含多行正文）够用，也不会让 App 结构大得离谱。
pub const capacity = 4096;

/// UTF-8 首字节对应的码点字节数
fn utf8Len(b: u8) usize {
    if (b < 0x80) return 1;
    if (b & 0xE0 == 0xC0) return 2;
    if (b & 0xF0 == 0xE0) return 3;
    if (b & 0xF8 == 0xF0) return 4;
    return 1; // 非法首字节：当单字节处理，不崩
}

/// i 之前那个码点的起始偏移（i 必须落在边界上）
fn prevIndex(s: []const u8, i: usize) usize {
    if (i == 0) return 0;
    var p = i - 1;
    while (p > 0 and (s[p] & 0xC0) == 0x80) p -= 1;
    return p;
}

/// i 之后那个码点的起始偏移（夹到 len）
pub fn nextIndex(s: []const u8, i: usize) usize {
    if (i >= s.len) return s.len;
    const n = i + utf8Len(s[i]);
    return if (n > s.len) s.len else n;
}

pub const Range = struct { lo: usize, hi: usize };

/// 双击选词用：字符分类。Windows / MyGo 的通行规则是"连续同类字符算一个词"，
/// 这里只分三类足够用：空白、词字（ASCII 字母数字下划线）、汉字；其余（标点）自成一段。
pub const CharClass = enum { space, word, cjk, other };

pub fn classOf(cp: u21) CharClass {
    if (cp == ' ' or cp == '\t' or cp == '\n' or cp == '\r') return .space;
    if (cp < 0x80) {
        const c: u8 = @intCast(cp);
        const word = (c >= '0' and c <= '9') or (c >= 'a' and c <= 'z') or
            (c >= 'A' and c <= 'Z') or c == '_';
        return if (word) .word else .other;
    }
    // 基本区 + 扩展 A + 兼容汉字 + 常用全角空白之外的 CJK，够覆盖中文正文
    if ((cp >= 0x4E00 and cp <= 0x9FFF) or (cp >= 0x3400 and cp <= 0x4DBF) or
        (cp >= 0xF900 and cp <= 0xFAFF)) return .cjk;
    return .other;
}

/// 双击 `at` 处的字符，返回它所在"词"的范围。
/// 空白处双击返回空选区（lo == hi == at），跟系统行为一致。
pub fn wordRangeAt(s: []const u8, at: usize) Range {
    const len = s.len;
    var p = @min(at, len);
    // at 万一落在多字节字符中间（续字节 0b10xxxxxx）：退到码点边界再判词
    while (p > 0 and p < len and (s[p] & 0xC0) == 0x80) p -= 1;
    // at == len 时看最后一个字符
    const probe = if (p >= len) prevIndex(s, len) else p;
    const seq_len = if (probe < len) utf8Len(s[probe]) else 1;
    const end_probe = @min(len, probe + seq_len);
    const cp = std.unicode.utf8Decode(s[probe..end_probe]) catch 0xFFFD;
    const cls = classOf(cp);
    if (cls == .space) return .{ .lo = p, .hi = p };

    var lo: usize = probe;
    while (lo > 0) {
        const q = prevIndex(s, lo);
        const qe = @min(len, q + utf8Len(s[q]));
        const cq = std.unicode.utf8Decode(s[q..qe]) catch 0xFFFD;
        if (classOf(cq) != cls) break;
        lo = q;
    }
    var hi: usize = end_probe;
    while (hi < len) {
        const n = nextIndex(s, hi);
        const cq = std.unicode.utf8Decode(s[hi..n]) catch 0xFFFD;
        if (classOf(cq) != cls) break;
        hi = n;
    }
    return .{ .lo = lo, .hi = hi };
}

/// 一行在缓冲里的位置。`end` 指向该行最后一个字节之后（不含 `\n`）。
pub const Line = struct { start: usize, end: usize, index: usize };

// ---- 撤销 / 重做：定长"差量"历史，值类型自带，不碰分配器 ----
//
// 不存快照（一份快照就是 4 KB，32 步就是 128 KB），只存"这一步删了什么、插了什么"。
// 代价是单步能记的字节数有上限（`undo_step`）：连续打字、连续退格、选中替换这些
// 常态操作都装得下；一次粘贴超过上限的整段文本记不住，这时**清空历史**——
// 宁可告诉调用方"撤不回去了"，也不留一段假历史让 undo 把文档改成别的样子。
pub const undo_depth = 32;
pub const undo_step = 24;

pub const EditKind = enum { insert, delete };

const UndoRec = struct {
    at: usize = 0,
    del_len: u8 = 0,
    ins_len: u8 = 0,
    kind: EditKind = .insert,
    del: [undo_step]u8 = undefined,
    ins: [undo_step]u8 = undefined,
};

/// 撤销栈。`pos` 左边是"可以 undo"的记录，右边是"可以 redo"的记录。
pub const History = struct {
    recs: [undo_depth]UndoRec = undefined,
    len: u8 = 0,
    pos: u8 = 0,
    /// 上一条记录还允许和下一步合并（连续打字 / 连续退格）。
    /// 任何光标移动、选区变化、撤销重做都会把它打断。
    merge: bool = false,

    pub fn clear(self: *History) void {
        self.len = 0;
        self.pos = 0;
        self.merge = false;
    }

    pub fn canUndo(self: *const History) bool {
        return self.pos > 0;
    }

    pub fn canRedo(self: *const History) bool {
        return self.pos < self.len;
    }

    /// 落一条新记录（会先丢掉 redo 那一段）
    fn push(self: *History, r: UndoRec) void {
        if (self.pos < self.len) self.len = self.pos;
        if (self.len == undo_depth) {
            // 满了：丢掉最老的一条，整体左移
            var i: usize = 1;
            while (i < undo_depth) : (i += 1) self.recs[i - 1] = self.recs[i];
            self.len = undo_depth - 1;
            self.pos = undo_depth - 1;
        }
        self.recs[self.len] = r;
        self.len += 1;
        self.pos = self.len;
        self.merge = true;
    }

    fn top(self: *History) ?*UndoRec {
        if (self.pos == 0) return null;
        return &self.recs[self.pos - 1];
    }
};

pub const Editor = struct {
    buf: [capacity]u8 = undefined,
    len: usize = 0,
    /// 光标：字节偏移，恒落在码点边界上
    cursor: usize = 0,
    /// 选区起点；null = 没有选区
    anchor: ?usize = null,
    /// 多行开关。false（默认）时行为与旧单行版本完全一致：
    /// Enter 不换行、Home/End 是全文首尾、上下键无效。
    multiline: bool = false,
    /// 撤销/重做历史（定长，跟着 Editor 一起存，不需要释放）
    hist: History = .{},

    pub fn init() Editor {
        return .{};
    }

    pub fn text(self: *const Editor) []const u8 {
        return self.buf[0..self.len];
    }

    /// 当前选区（anchor 与 cursor 不重合才有）
    pub fn selection(self: *const Editor) ?Range {
        const a = self.anchor orelse return null;
        if (a == self.cursor) return null;
        return .{ .lo = @min(a, self.cursor), .hi = @max(a, self.cursor) };
    }

    fn clampToBoundary(self: *const Editor, i: usize) usize {
        var p = @min(i, self.len);
        // 退到最近的码点边界（只可能是"向前退"）
        while (p > 0 and (self.buf[p] & 0xC0) == 0x80) p -= 1;
        return p;
    }

    pub fn setCursor(self: *Editor, i: usize, keep_anchor: bool) void {
        const p = self.clampToBoundary(i);
        // 光标真的挪了位就断一次合并；同一位置反复设（拖拽、逐帧同步）不算
        if (p != self.cursor) self.hist.merge = false;
        self.cursor = p;
        if (!keep_anchor) self.anchor = null;
    }

    /// 拖拽扩选：第一次扩的时候把 anchor 钉在"原来的光标"上，之后只动 cursor。
    /// 注意 `setCursor(i, true)` 只是**保留**已有 anchor，不会替你建一个——
    /// 鼠标拖拽从"没有选区"开始，必须走这个入口，否则永远选不中。
    pub fn setCursorExtending(self: *Editor, i: usize) void {
        if (self.anchor == null) self.anchor = self.cursor;
        self.setCursor(i, true);
    }

    /// 直接框出一段选区（双击选词用）：anchor 钉在 lo、光标落在 hi。
    pub fn setSelection(self: *Editor, lo: usize, hi: usize) void {
        const a = self.clampToBoundary(@min(lo, hi));
        const b = self.clampToBoundary(@max(lo, hi));
        if (a != self.anchor or b != self.cursor) self.hist.merge = false;
        if (a == b) {
            self.anchor = null;
            self.cursor = b;
            return;
        }
        self.anchor = a;
        self.cursor = b;
    }

    pub fn setText(self: *Editor, s: []const u8) void {
        const n = @min(s.len, capacity);
        @memcpy(self.buf[0..n], s[0..n]);
        self.len = n;
        self.cursor = n;
        self.anchor = null;
        // 换整段内容属于"另一份文档"，旧历史拿来撤销只会串味
        self.hist.clear();
    }

    fn deleteRange(self: *Editor, lo: usize, hi: usize) void {
        const a = @min(lo, hi);
        const b = @max(lo, hi);
        if (a >= b) return;
        const tail = self.len - b;
        std.mem.copyForwards(u8, self.buf[a .. a + tail], self.buf[b..self.len]);
        self.len = a + tail;
        self.cursor = a;
        self.anchor = null;
    }

    /// 插入一段 UTF-8（已过 IME 的结果、粘贴、普通按键都走这里）。
    /// 有选区就先删选区。超出容量的部分直接截掉——不静默吞掉整段，也不越界。
    /// 返回**实际写进去的字节数**：调用方要报告"到底进了多少"就得靠它，
    /// 不能用入参长度冒充（粘贴时那就是在撒谎）。
    pub fn insert(self: *Editor, s: []const u8) usize {
        // 选区内容先抄下来：这一步撤销时要把它们原样放回去
        var sel_del: [undo_step]u8 = undefined;
        var sel_len: usize = 0;
        var sel_at: usize = 0;
        var had_sel = false;
        if (self.selection()) |r| {
            had_sel = true;
            sel_at = r.lo;
            sel_len = r.hi - r.lo;
            if (sel_len <= undo_step) @memcpy(sel_del[0..sel_len], self.buf[r.lo..r.hi]);
            self.deleteRange(r.lo, r.hi);
        }
        // 落点要合法：截断可能在码点中间，退到边界
        const at = self.clampToBoundary(self.cursor);
        const room = capacity - self.len;
        // 只保留能完整放下的最后一段（不切半个码点）
        var n = @min(s.len, room);
        while (n > 0 and n < s.len and (s[n] & 0xC0) == 0x80) n -= 1;
        const tail = self.len - at;
        std.mem.copyBackwards(u8, self.buf[at + n .. at + n + tail], self.buf[at..self.len]);
        @memcpy(self.buf[at .. at + n], s[0..n]);
        self.len += n;
        self.cursor = at + n;
        self.anchor = null;
        if (had_sel) {
            if (sel_len <= undo_step) {
                self.record(.none, sel_at, sel_del[0..sel_len], s[0..n]);
            } else {
                self.hist.clear();
            }
        } else if (n > 0) {
            self.record(.insert, at, &.{}, s[0..n]);
        }
        return n;
    }

    /// 退格：删光标前一个码点（有选区就删选区）。
    /// 多行下如果光标前正好是 `\n`，删掉它就是两行合并——不需要特殊分支。
    pub fn backspace(self: *Editor) void {
        if (self.selection()) |r| {
            const n = r.hi - r.lo;
            if (n > undo_step) {
                self.deleteRange(r.lo, r.hi);
                self.hist.clear();
                return;
            }
            var d: [undo_step]u8 = undefined;
            @memcpy(d[0..n], self.buf[r.lo..r.hi]);
            self.deleteRange(r.lo, r.hi);
            self.record(.none, r.lo, d[0..n], &.{});
            return;
        }
        if (self.cursor == 0) return;
        const p = prevIndex(self.buf[0..self.len], self.cursor);
        const n = self.cursor - p;
        if (n > undo_step) {
            self.deleteRange(p, self.cursor);
            self.hist.clear();
            return;
        }
        var d: [undo_step]u8 = undefined;
        @memcpy(d[0..n], self.buf[p..self.cursor]);
        self.deleteRange(p, self.cursor);
        self.record(.back, p, d[0..n], &.{});
    }

    /// Delete：删光标后一个码点（有选区就删选区）
    pub fn delete(self: *Editor) void {
        if (self.selection()) |r| {
            const n = r.hi - r.lo;
            if (n > undo_step) {
                self.deleteRange(r.lo, r.hi);
                self.hist.clear();
                return;
            }
            var d: [undo_step]u8 = undefined;
            @memcpy(d[0..n], self.buf[r.lo..r.hi]);
            self.deleteRange(r.lo, r.hi);
            self.record(.none, r.lo, d[0..n], &.{});
            return;
        }
        if (self.cursor >= self.len) return;
        const n = nextIndex(self.buf[0..self.len], self.cursor);
        const cnt = n - self.cursor;
        if (cnt > undo_step) {
            self.deleteRange(self.cursor, n);
            self.hist.clear();
            return;
        }
        var d: [undo_step]u8 = undefined;
        @memcpy(d[0..cnt], self.buf[self.cursor..n]);
        const at = self.cursor;
        self.deleteRange(self.cursor, n);
        self.record(.del, at, d[0..cnt], &.{});
    }

    /// 设光标并处理 anchor。extend=true 时如果没有 anchor 就把当前位置记成起点。
    fn moveTo(self: *Editor, off: usize, extend: bool) void {
        // 光标一动，上一段连续输入就到此为止（否则"打两个字、挪走、再打"会并成一步）
        self.hist.merge = false;
        if (extend) {
            if (self.anchor == null) self.anchor = self.cursor;
        } else {
            self.anchor = null;
        }
        self.cursor = self.clampToBoundary(off);
    }

    pub fn left(self: *Editor, extend: bool) void {
        if (!extend) {
            if (self.selection()) |r| {
                self.moveTo(r.lo, false);
                return;
            }
        }
        self.moveTo(prevIndex(self.buf[0..self.len], self.cursor), extend);
    }

    pub fn right(self: *Editor, extend: bool) void {
        if (!extend) {
            if (self.selection()) |r| {
                self.moveTo(r.hi, false);
                return;
            }
        }
        self.moveTo(nextIndex(self.buf[0..self.len], self.cursor), extend);
    }

    /// 单行：全文首；多行：当前行首
    pub fn home(self: *Editor, extend: bool) void {
        if (self.multiline) return self.lineHome(extend);
        self.moveTo(0, extend);
    }

    /// 单行：全文尾；多行：当前行尾
    pub fn end(self: *Editor, extend: bool) void {
        if (self.multiline) return self.lineEndKey(extend);
        self.moveTo(self.len, extend);
    }

    pub fn selectAll(self: *Editor) void {
        self.hist.merge = false;
        self.anchor = 0;
        self.cursor = self.len;
    }

    /// 删掉当前选区，光标落到选区头部（剪切用）
    pub fn deleteSelection(self: *Editor) void {
        const r = self.selection() orelse return;
        const n = r.hi - r.lo;
        if (n > undo_step) {
            self.deleteRange(r.lo, r.hi);
            self.hist.clear();
            return;
        }
        var d: [undo_step]u8 = undefined;
        @memcpy(d[0..n], self.buf[r.lo..r.hi]);
        self.deleteRange(r.lo, r.hi);
        self.record(.none, r.lo, d[0..n], &.{});
    }

    // ---- 撤销 / 重做 ----

    /// 缓冲区手术：在 `at` 处删掉 `remove` 字节再插入 `ins`。
    /// 不碰光标、不记历史——undo/redo 靠它把文档搬回原样。
    fn splice(self: *Editor, at: usize, remove: usize, ins: []const u8) void {
        const a = @min(at, self.len);
        const rem = @min(remove, self.len - a);
        const tail = self.len - a - rem;
        std.mem.copyForwards(u8, self.buf[a .. a + tail], self.buf[a + rem .. a + rem + tail]);
        self.len = a + tail;
        const room = capacity - self.len;
        var n = @min(ins.len, room);
        while (n > 0 and n < ins.len and (ins[n] & 0xC0) == 0x80) n -= 1;
        std.mem.copyBackwards(u8, self.buf[a + n .. a + n + tail], self.buf[a .. a + tail]);
        @memcpy(self.buf[a .. a + n], ins[0..n]);
        self.len += n;
    }

    /// 合并策略：连续打字往右长（insert）、连续退格往左长（back）、
    /// 连续 Delete 原地往右长（del）、不合并（none，例如选区替换）。
    const MergeMode = enum { insert, back, del, none };

    fn record(self: *Editor, mode: MergeMode, at: usize, del: []const u8, ins: []const u8) void {
        if (del.len > undo_step or ins.len > undo_step) {
            // 记不住就不装：整段历史作废，撤销不会把文档改成第三种样子
            self.hist.clear();
            return;
        }
        if (mode != .none and self.hist.merge) {
            if (self.hist.top()) |t| {
                const add_del: u8 = @intCast(del.len);
                const add_ins: u8 = @intCast(ins.len);
                switch (mode) {
                    .insert => if (t.kind == .insert and t.del_len == 0 and t.at + t.ins_len == at and
                        @as(usize, t.ins_len) + ins.len <= undo_step)
                    {
                        @memcpy(t.ins[t.ins_len .. t.ins_len + add_ins], ins);
                        t.ins_len += add_ins;
                        return;
                    },
                    // 退格：新删的那段紧贴在旧记录左边，整块往前挪
                    .back => if (t.kind == .delete and t.ins_len == 0 and t.at == at + del.len and
                        @as(usize, t.del_len) + del.len <= undo_step)
                    {
                        var i: usize = t.del_len;
                        while (i > 0) : (i -= 1) t.del[i - 1 + add_del] = t.del[i - 1];
                        @memcpy(t.del[0..add_del], del);
                        t.del_len += add_del;
                        t.at = at;
                        return;
                    },
                    // Delete 键：删的位置不变，新删的接在旧记录右边
                    .del => if (t.kind == .delete and t.ins_len == 0 and t.at == at and
                        @as(usize, t.del_len) + del.len <= undo_step)
                    {
                        @memcpy(t.del[t.del_len .. t.del_len + add_del], del);
                        t.del_len += add_del;
                        return;
                    },
                    .none => {},
                }
            }
        }
        var r = UndoRec{ .at = at, .kind = if (del.len > 0 and ins.len == 0) .delete else .insert };
        r.del_len = @intCast(del.len);
        r.ins_len = @intCast(ins.len);
        if (del.len > 0) @memcpy(r.del[0..del.len], del);
        if (ins.len > 0) @memcpy(r.ins[0..ins.len], ins);
        self.hist.push(r);
        self.hist.merge = mode != .none;
    }

    pub fn canUndo(self: *const Editor) bool {
        return self.hist.canUndo();
    }

    pub fn canRedo(self: *const Editor) bool {
        return self.hist.canRedo();
    }

    pub fn clearUndo(self: *Editor) void {
        self.hist.clear();
    }

    /// 撤一步。返回 false = 没得撤（或历史已失配、刚被作废）。
    pub fn undo(self: *Editor) bool {
        const t = self.hist.top() orelse return false;
        if (t.at > self.len or t.at + t.ins_len > self.len) {
            self.hist.clear();
            return false;
        }
        if (!std.mem.eql(u8, self.buf[t.at .. t.at + t.ins_len], t.ins[0..t.ins_len])) {
            self.hist.clear();
            return false;
        }
        self.splice(t.at, t.ins_len, t.del[0..t.del_len]);
        self.cursor = t.at + t.del_len;
        self.anchor = null;
        self.hist.pos -= 1;
        self.hist.merge = false;
        return true;
    }

    /// 重做一步。返回 false = 没得重做。
    pub fn redo(self: *Editor) bool {
        if (self.hist.pos >= self.hist.len) return false;
        const t = &self.hist.recs[self.hist.pos];
        if (t.at > self.len or t.at + t.del_len > self.len) {
            self.hist.clear();
            return false;
        }
        if (!std.mem.eql(u8, self.buf[t.at .. t.at + t.del_len], t.del[0..t.del_len])) {
            self.hist.clear();
            return false;
        }
        self.splice(t.at, t.del_len, t.ins[0..t.ins_len]);
        self.cursor = t.at + t.ins_len;
        self.anchor = null;
        self.hist.pos += 1;
        self.hist.merge = false;
        return true;
    }

    pub fn isEmpty(self: *const Editor) bool {
        return self.len == 0;
    }

    // ---------------------------------------------------------------- 行模型
    // 全部按需扫描，不维护行表。保证"改一个字节"永远不需要同步任何索引。

    /// off 所在行的起始偏移（不含前导 `\n`）
    fn lineStartOf(self: *const Editor, off: usize) usize {
        var i = @min(off, self.len);
        while (i > 0) : (i -= 1) {
            if (self.buf[i - 1] == '\n') return i;
        }
        return 0;
    }

    /// off 所在行的结束偏移（指向 `\n` 或 len）
    fn lineEndOf(self: *const Editor, off: usize) usize {
        var i = @min(off, self.len);
        while (i < self.len) : (i += 1) {
            if (self.buf[i] == '\n') return i;
        }
        return self.len;
    }

    pub fn lineOf(self: *const Editor, off: usize) Line {
        const s = self.lineStartOf(off);
        const e = self.lineEndOf(off);
        var idx: usize = 0;
        var i: usize = 0;
        while (i < s) : (i += 1) {
            if (self.buf[i] == '\n') idx += 1;
        }
        return .{ .start = s, .end = e, .index = idx };
    }

    /// 行数。空文本算 1 行（光标总在一行上），末尾有 `\n` 会多出一个空行。
    pub fn lineCount(self: *const Editor) usize {
        var n: usize = 1;
        for (self.buf[0..self.len]) |ch| {
            if (ch == '\n') n += 1;
        }
        return n;
    }

    /// off 在它所在行里的码点列（0 起）
    fn colOf(self: *const Editor, off: usize) usize {
        const s = self.lineStartOf(off);
        var col: usize = 0;
        var i = s;
        while (i < off) : (col += 1) {
            i = nextIndex(self.buf[0..self.len], i);
        }
        return col;
    }

    /// 某行里第 col 个码点的偏移；不足 col 就夹到行尾
    fn offsetAtCol(self: *const Editor, line_start: usize, line_end: usize, col: usize) usize {
        var i = line_start;
        var c: usize = 0;
        while (c < col and i < line_end) : (c += 1) {
            i = nextIndex(self.buf[0..self.len], i);
        }
        return i;
    }

    /// 第 index 行的起始偏移（越界夹到最后一行的起点）
    pub fn lineStart(self: *const Editor, index: usize) usize {
        var s: usize = 0;
        var idx: usize = 0;
        while (idx < index) : (idx += 1) {
            const le = self.lineEndOf(s);
            if (le >= self.len) return le;
            s = le + 1;
        }
        return s;
    }

    pub fn lineHome(self: *Editor, extend: bool) void {
        self.moveTo(self.lineStartOf(self.cursor), extend);
    }

    pub fn lineEndKey(self: *Editor, extend: bool) void {
        self.moveTo(self.lineEndOf(self.cursor), extend);
    }

    /// 上下移动（多行才有意义）。列偏好用码点列；到首行/末行就停在行首/行尾。
    fn vertical(self: *Editor, going_up: bool, extend: bool) void {
        if (!self.multiline) return;
        const cur = self.lineOf(self.cursor);
        if (going_up and cur.index == 0) {
            self.moveTo(cur.start, extend);
            return;
        }
        if (!going_up and cur.end >= self.len) {
            self.moveTo(cur.end, extend);
            return;
        }
        const target_index = if (going_up) cur.index - 1 else cur.index + 1;
        const ts = self.lineStart(target_index);
        const te = self.lineEndOf(ts);
        self.moveTo(self.offsetAtCol(ts, te, self.colOf(self.cursor)), extend);
    }

    pub fn up(self: *Editor, extend: bool) void {
        self.vertical(true, extend);
    }

    pub fn down(self: *Editor, extend: bool) void {
        self.vertical(false, extend);
    }

    /// 多行下 Enter 插入换行；单行返回 0（调用方据此判断"该提交了"）。
    /// 返回值与 `insert` 同义：实际写进去的字节数。
    pub fn insertNewline(self: *Editor) usize {
        if (!self.multiline) return 0;
        return self.insert("\n");
    }

    // ---- 视觉行（软换行）：编辑器不认识字体，量字由调用方注入 ----
    /// 量字回调：给一段字节，返回像素宽度。ctx 由调用方自己解释
    /// （界面上传 `*Text` 的度量器，测试里用一个假计数器）。
    pub const MeasureFn = *const fn (ctx: ?*anyopaque, bytes: []const u8) f32;

    /// 折行需要的全部外部信息。逻辑层不依赖 DirectWrite，只认这几个数。
    pub const Metrics = struct {
        ctx: ?*anyopaque = null,
        measure: MeasureFn,
        line_height: f32 = 18,
    };

    pub const VisualLine = struct { start: usize, end: usize, index: usize };

    /// 逐条吐视觉行（软换行之后"屏幕上的一行"）。每个逻辑行至少吐一条，
    /// 所以空文档、连续 `\n`、末尾 `\n` 都有对应的空行（光标站得上去）。
    pub const VisualIter = struct {
        ed: *const Editor,
        max_w: f32,
        mx: Metrics,
        pos: usize = 0,
        index: usize = 0,
        /// 当前逻辑行是否已经吐过至少一条（防止同一逻辑行被算成两行）
        emitted: bool = false,
        finished: bool = false,

        pub fn next(self: *VisualIter) ?VisualLine {
            if (self.finished) return null;
            const src = self.ed.text();
            if (self.pos >= src.len) {
                // 收尾：只有"文档以 `\n` 结尾"或"空文档"才补那条空行
                // （普通文本吃完最后一行就该结束，否则每条文本都会多出行）
                const needs_tail = src.len == 0 or src[src.len - 1] == '\n';
                if (self.emitted or !needs_tail) {
                    self.finished = true;
                    return null;
                }
                self.emitted = true;
                const v = VisualLine{ .start = self.pos, .end = self.pos, .index = self.index };
                self.index += 1;
                return v;
            }
            // 当前逻辑行终点（不含 `\n`）
            var le = self.pos;
            while (le < src.len and src[le] != '\n') le += 1;

            var chunk_end = le;
            // 快路径：整行放得下就不折；放不下才逐码点贪心
            if (le > self.pos and self.max_w > 0 and
                self.mx.measure(self.mx.ctx, src[self.pos..le]) > self.max_w)
            {
                var i = self.pos;
                var w: f32 = 0;
                while (i < le) {
                    const nxt = nextIndex(src, i);
                    const cw = self.mx.measure(self.mx.ctx, src[i..nxt]);
                    // 至少吃一个码点，避免 max_w 小于单字宽时死循环
                    if (i > self.pos and w + cw > self.max_w) break;
                    w += cw;
                    i = nxt;
                }
                chunk_end = i;
            }
            const v = VisualLine{ .start = self.pos, .end = chunk_end, .index = self.index };
            self.index += 1;
            if (chunk_end >= le) {
                // 吃完整个逻辑行：跨过 `\n`，下一条是新的逻辑行
                self.pos = if (chunk_end < src.len) chunk_end + 1 else chunk_end;
                self.emitted = false;
            } else {
                self.pos = chunk_end;
                self.emitted = true;
            }
            return v;
        }
    };

    pub fn visualIter(self: *const Editor, max_w: f32, mx: Metrics) VisualIter {
        return .{ .ed = self, .max_w = max_w, .mx = mx };
    }

    pub fn visualLineCount(self: *const Editor, max_w: f32, mx: Metrics) usize {
        var it = self.visualIter(max_w, mx);
        var n: usize = 0;
        while (it.next()) |_| n += 1;
        return n;
    }

    /// 内容需要多高（视觉行数 × 行高）。界面用它撑输入框高度。
    pub fn preferredHeight(self: *const Editor, max_w: f32, mx: Metrics) f32 {
        return @as(f32, @floatFromInt(self.visualLineCount(max_w, mx))) * mx.line_height;
    }

    /// 光标落在第几条视觉行、行内 x 偏移（像素）。界面靠它在正确的行画竖条。
    pub const Caret = struct { index: usize, x: f32 };

    pub fn visualCaret(self: *const Editor, max_w: f32, mx: Metrics) Caret {
        const src = self.text();
        var it = self.visualIter(max_w, mx);
        var last: Caret = .{ .index = 0, .x = 0 };
        while (it.next()) |v| {
            const upto = @min(self.cursor, v.end);
            last = .{
                .index = v.index,
                .x = mx.measure(mx.ctx, src[v.start..@max(v.start, upto)]),
            };
            if (self.cursor < v.end) return last;
            if (self.cursor == v.end) {
                // 逻辑行尾 / 折行点：折行点归下一行（光标落到行首更符合手感）
                if (v.end >= src.len or src[v.end] == '\n') return last;
            }
        }
        return last;
    }

    // ---- 视觉行的上下移动：软换行之后按"屏上那一行"走 ----

    /// 在第 [start,stop) 段里找离 want 最近的码点边界（**像素级**，不是码点列）。
    /// 走到第一个"超过 want"的断点就停：它和前一个断点里更近的那个胜出。
    /// 参数名不能叫 `end` —— 会遮蔽 `pub fn end`（坑 82 第三次）。
    fn offsetAtX(self: *const Editor, start: usize, stop: usize, want: f32, mx: Metrics) usize {
        const src = self.text();
        var best = start;
        var best_d = if (want < 0) -want else want;
        var i = start;
        var x: f32 = 0;
        while (i < stop) {
            const nxt = nextIndex(src, i);
            x += mx.measure(mx.ctx, src[i..nxt]);
            i = nxt;
            const d = if (x < want) want - x else x - want;
            if (d < best_d) {
                best = i;
                best_d = d;
            }
            if (x >= want) break;
        }
        return best;
    }

    /// 上移一条视觉行。逻辑行的 `up` 在长行折行后会一次跳过整段折行，
    /// 这里改成逐视觉行，且列用像素保持（混排下不会左右偏）。
    pub fn upVisual(self: *Editor, extend: bool, max_w: f32, mx: Metrics) void {
        self.verticalVisual(true, extend, max_w, mx);
    }

    /// 下移一条视觉行
    pub fn downVisual(self: *Editor, extend: bool, max_w: f32, mx: Metrics) void {
        self.verticalVisual(false, extend, max_w, mx);
    }

    fn verticalVisual(self: *Editor, going_up: bool, extend: bool, max_w: f32, mx: Metrics) void {
        if (!self.multiline) return;
        const src = self.text();

        // 一次遍历同时拿到「上一行 / 当前行 / 下一行」。折行点（cursor == v.end
        // 且后面不是 '\n'）归下一行，与 visualCaret 用同一条规则。
        var it = self.visualIter(max_w, mx);
        var prev: ?VisualLine = null;
        var cur: ?VisualLine = null;
        var nxt: ?VisualLine = null;
        while (it.next()) |v| {
            if (cur == null) {
                const at_break = self.cursor == v.end and v.end < src.len and src[v.end] != '\n';
                if (self.cursor >= v.start and self.cursor <= v.end and !at_break) {
                    cur = v;
                    continue;
                }
                prev = v;
            } else {
                nxt = v;
                break;
            }
        }
        if (cur == null) {
            cur = prev orelse return;
            prev = null;
        }
        const c = cur.?;
        const upto = @min(self.cursor, c.end);
        const want = mx.measure(mx.ctx, src[c.start..@max(c.start, upto)]);

        const target = if (going_up) prev else nxt;
        if (target == null) {
            // 第一条再上 = 行首；最后一条再下 = 行尾
            self.moveTo(if (going_up) c.start else c.end, extend);
            return;
        }
        self.moveTo(self.offsetAtX(target.?.start, target.?.end, want, mx), extend);
    }

    /// 自测用：把状态摊成一行字（测试里比这个字符串）
    pub fn debugStr(self: *const Editor, out: []u8) []const u8 {
        const sel = self.selection();
        if (sel) |r| {
            return std.fmt.bufPrint(out, "sel[{d},{d}] cur={d} \"{s}\"", .{ r.lo, r.hi, self.cursor, self.text() }) catch "?";
        }
        return std.fmt.bufPrint(out, "cur={d} \"{s}\"", .{ self.cursor, self.text() }) catch "?";
    }
};

// ---- 单测（`zig build test` 会一起跑，不需要窗口）----

test "ascii 插入与退格" {
    var e = Editor.init();
    _ = e.insert("abc");
    try std.testing.expectEqualStrings("abc", e.text());
    try std.testing.expectEqual(@as(usize, 3), e.cursor);
    e.backspace();
    try std.testing.expectEqualStrings("ab", e.text());
}

test "中文按码点移动与删除" {
    var e = Editor.init();
    _ = e.insert("中a文");
    // "中"=3B "a"=1B "文"=3B
    try std.testing.expectEqual(@as(usize, 7), e.len);
    e.cursor = 3; // 在 "中" 后面
    e.left(false);
    try std.testing.expectEqual(@as(usize, 0), e.cursor);
    e.right(false);
    try std.testing.expectEqual(@as(usize, 3), e.cursor);
    e.backspace(); // 删 "中"
    try std.testing.expectEqualStrings("a文", e.text());
    e.cursor = 1;
    e.delete(); // 删 "文"
    try std.testing.expectEqualStrings("a", e.text());
}

test "选区替换" {
    var e = Editor.init();
    _ = e.insert("hello world");
    e.anchor = 6;
    e.cursor = 11;
    _ = e.insert("z");
    try std.testing.expectEqualStrings("hello z", e.text());
    try std.testing.expectEqual(@as(usize, 7), e.cursor);
}

test "shift 扩选与方向键收拢" {
    var e = Editor.init();
    _ = e.insert("abcd");
    e.home(false);
    e.right(true);
    e.right(true);
    const r = e.selection() orelse return error.NoSel;
    try std.testing.expectEqual(@as(usize, 2), r.hi);
    e.left(false); // 无 shift：收拢到选区头部
    try std.testing.expectEqual(@as(usize, 0), e.cursor);
    try std.testing.expect(e.selection() == null);
}

test "容量边界不会写出界、也不切半个码点" {
    var e = Editor.init();
    _ = e.insert("中"); // 3B
    var i: usize = 0;
    while (i < capacity / 3 + 10) : (i += 1) _ = e.insert("中");
    try std.testing.expect(e.len <= capacity);
    try std.testing.expectEqual(@as(usize, 0), e.len % 3);
}

test "setText 与 selectAll" {
    var e = Editor.init();
    e.setText("中文");
    try std.testing.expectEqual(@as(usize, 6), e.cursor);
    e.selectAll();
    const r = e.selection() orelse return error.NoSel;
    try std.testing.expectEqual(@as(usize, 0), r.lo);
    try std.testing.expectEqual(@as(usize, 6), r.hi);
}

test "setCursorExtending：第一次扩选才建 anchor，之后只拖 cursor" {
    var e = Editor.init();
    e.setText("abcdef");
    e.setCursor(2, false);
    try std.testing.expect(e.selection() == null);
    e.setCursorExtending(4);
    const r = e.selection() orelse return error.NoSel;
    try std.testing.expectEqual(@as(usize, 2), r.lo);
    try std.testing.expectEqual(@as(usize, 4), r.hi);
    // 往回拖：anchor 不动，选区反向
    e.setCursorExtending(0);
    const r2 = e.selection() orelse return error.NoSel;
    try std.testing.expectEqual(@as(usize, 0), r2.lo);
    try std.testing.expectEqual(@as(usize, 2), r2.hi);
}

test "setSelection：直接框一段（含反序与退到码点边界）" {
    var e = Editor.init();
    e.setText("hello 中文");
    e.setSelection(6, 9); // 中
    const r = e.selection() orelse return error.NoSel;
    try std.testing.expectEqual(@as(usize, 6), r.lo);
    try std.testing.expectEqual(@as(usize, 9), r.hi);
    // 反序传参：仍然 lo < hi
    e.setSelection(9, 6);
    const r2 = e.selection() orelse return error.NoSel;
    try std.testing.expectEqual(@as(usize, 6), r2.lo);
    try std.testing.expectEqual(@as(usize, 9), r2.hi);
    // 落在汉字中间：退到码点边界，不劈开一个字符
    e.setSelection(7, 9);
    const r3 = e.selection() orelse return error.NoSel;
    try std.testing.expectEqual(@as(usize, 6), r3.lo);
    try std.testing.expectEqual(@as(usize, 9), r3.hi);
    // 空区间 = 无选区
    e.setSelection(4, 4);
    try std.testing.expect(e.selection() == null);
}

test "wordRangeAt：英文按词、标点自成一段" {
    const s = "hello, world";
    // 落在 hello 里
    try std.testing.expectEqual(Range{ .lo = 0, .hi = 5 }, wordRangeAt(s, 2));
    // 落在逗号上：逗号自己一段
    try std.testing.expectEqual(Range{ .lo = 5, .hi = 6 }, wordRangeAt(s, 5));
    // 落在 world 里
    try std.testing.expectEqual(Range{ .lo = 7, .hi = 12 }, wordRangeAt(s, 9));
    // 空白上：空选区（lo == hi）
    const sp = wordRangeAt(s, 6);
    try std.testing.expectEqual(sp.lo, sp.hi);
}

test "wordRangeAt：中文连成一个词，中英混排各归各的" {
    const zh = "第十三个南京";
    try std.testing.expectEqual(Range{ .lo = 0, .hi = 18 }, wordRangeAt(zh, 7));
    const mix = "abc中文";
    try std.testing.expectEqual(Range{ .lo = 0, .hi = 3 }, wordRangeAt(mix, 1));
    try std.testing.expectEqual(Range{ .lo = 3, .hi = 9 }, wordRangeAt(mix, 4));
    // 落在末尾（at == len）看最后一个字符
    try std.testing.expectEqual(Range{ .lo = 3, .hi = 9 }, wordRangeAt(mix, 9));
}

// ---- 多行（第一步）----

test "多行：行数与 lineOf" {
    var e = Editor.init();
    e.multiline = true;
    _ = e.insert("ab\ncd\nefg");
    try std.testing.expectEqual(@as(usize, 3), e.lineCount());

    const l0 = e.lineOf(0);
    try std.testing.expectEqual(@as(usize, 0), l0.start);
    try std.testing.expectEqual(@as(usize, 2), l0.end);
    try std.testing.expectEqual(@as(usize, 0), l0.index);

    // 光标落在 '\n' 上，算前一行
    const l1 = e.lineOf(3);
    try std.testing.expectEqual(@as(usize, 3), l1.start);
    try std.testing.expectEqual(@as(usize, 5), l1.end);
    try std.testing.expectEqual(@as(usize, 1), l1.index);

    const l2 = e.lineOf(e.len);
    try std.testing.expectEqual(@as(usize, 6), l2.start);
    try std.testing.expectEqual(@as(usize, 9), l2.end);
}

test "多行：Enter 换行，单行模式下不换行" {
    var e = Editor.init();
    _ = e.insert("ab");
    // 单行：Enter 不换行，返回 0（调用方据此提交）
    try std.testing.expectEqual(@as(usize, 0), e.insertNewline());
    try std.testing.expectEqualStrings("ab", e.text());

    e.multiline = true;
    try std.testing.expectEqual(@as(usize, 1), e.insertNewline());
    try std.testing.expectEqualStrings("ab\n", e.text());
    try std.testing.expectEqual(@as(usize, 2), e.lineCount());
}

test "多行：上下移动保持列（含中文）" {
    var e = Editor.init();
    e.multiline = true;
    _ = e.insert("abc\n中文字符\nxy");
    // 第一行第 2 个码点（偏移 2）→ 下移到第二行同样第 2 个码点：2 个中文字 = 6 字节 → 偏移 4+6=10
    e.setCursor(2, false);
    e.down(false);
    try std.testing.expectEqual(@as(usize, 10), e.cursor);
    // 再下移到第三行（只有 2 个码点），列 2 夹到行尾
    e.down(false);
    try std.testing.expectEqual(@as(usize, e.len), e.cursor);
    // 回到第二行：列仍是 2
    e.up(false);
    try std.testing.expectEqual(@as(usize, 10), e.cursor);
}

test "多行：行首行尾与首末行边界" {
    var e = Editor.init();
    e.multiline = true;
    _ = e.insert("ab\ncde");
    e.setCursor(4, false); // 第二行第 1 个码点
    e.home(false); // 多行 Home = 行首
    try std.testing.expectEqual(@as(usize, 3), e.cursor);
    e.end(false); // 多行 End = 行尾
    try std.testing.expectEqual(@as(usize, 6), e.cursor);
    // 末行再按下：停在行尾不动
    e.down(false);
    try std.testing.expectEqual(@as(usize, 6), e.cursor);
    // 首行再按上：停在行首
    e.setCursor(1, false);
    e.up(false);
    try std.testing.expectEqual(@as(usize, 0), e.cursor);
}

test "多行：退格跨行合并" {
    var e = Editor.init();
    e.multiline = true;
    _ = e.insert("ab\ncd");
    try std.testing.expectEqual(@as(usize, 2), e.lineCount());
    // 光标移到第二行行首（偏移 3，紧跟在 '\n' 后面），退格删的就是那个 '\n'
    e.setCursor(3, false);
    e.backspace(); // 两行合并成 "abcd"
    try std.testing.expectEqualStrings("abcd", e.text());
    try std.testing.expectEqual(@as(usize, 1), e.lineCount());
    try std.testing.expectEqual(@as(usize, 2), e.cursor);
}

test "多行：跨行选区整体删除" {
    var e = Editor.init();
    e.multiline = true;
    _ = e.insert("ab\ncd\nef");
    // 偏移：0=a 1=b 2=\n 3=c 4=d 5=\n 6=e 7=f
    e.anchor = 1; // 'b' 之前
    e.cursor = 7; // 'f' 之前 —— 删 [1,7) = "b\ncd\ne"
    const r = e.selection() orelse return error.NoSel;
    try std.testing.expectEqual(@as(usize, 1), r.lo);
    try std.testing.expectEqual(@as(usize, 7), r.hi);
    e.deleteSelection();
    try std.testing.expectEqualStrings("af", e.text());
    try std.testing.expectEqual(@as(usize, 1), e.cursor);
}

// ---- 视觉行（软换行，第二步的逻辑底座）----

/// 假度量器：每个码点固定 10 px（不管中英文），只用来验证折行位置
fn fakeMeasure(ctx: ?*anyopaque, bytes: []const u8) f32 {
    _ = ctx;
    var n: usize = 0;
    for (bytes) |b| {
        if (b & 0xC0 != 0x80) n += 1; // 只数首字节
    }
    return @as(f32, @floatFromInt(n)) * 10;
}

const fake_mx = Editor.Metrics{ .measure = fakeMeasure, .line_height = 18 };

test "视觉行：短行不折、长行按贪心折" {
    var e = Editor.init();
    _ = e.insert("abc");
    try std.testing.expectEqual(@as(usize, 1), e.visualLineCount(100, fake_mx));

    var e2 = Editor.init();
    _ = e2.insert("abcdefghij"); // 10 码点 = 100 px
    // max_w = 35：每行 3 个码点（30 px），第 4 个会 40 > 35
    try std.testing.expectEqual(@as(usize, 4), e2.visualLineCount(35, fake_mx));

    var it = e2.visualIter(35, fake_mx);
    const v0 = it.next().?;
    try std.testing.expectEqual(@as(usize, 0), v0.start);
    try std.testing.expectEqual(@as(usize, 3), v0.end);
    const v3 = blk: {
        var v = v0;
        while (it.next()) |nx| v = nx;
        break :blk v;
    };
    try std.testing.expectEqual(@as(usize, 9), v3.start);
    try std.testing.expectEqual(@as(usize, 10), v3.end);
    try std.testing.expectEqual(@as(usize, 3), v3.index);
    try std.testing.expectEqual(@as(?Editor.VisualLine, null), it.next());
}

test "视觉行：逻辑行边界（末尾换行/连续换行/空文档）" {
    // 末尾有 '\n'：要多出一条空行，光标才能站到新行行首
    var e = Editor.init();
    _ = e.insert("a\n");
    try std.testing.expectEqual(@as(usize, 2), e.visualLineCount(1000, fake_mx));

    // 连续两个 '\n'：三行（"a"、""、"b"）
    var e2 = Editor.init();
    _ = e2.insert("a\n\nb");
    try std.testing.expectEqual(@as(usize, 3), e2.visualLineCount(1000, fake_mx));

    // 空文档：一条空行
    var e3 = Editor.init();
    try std.testing.expectEqual(@as(usize, 1), e3.visualLineCount(1000, fake_mx));
}

test "视觉行：preferredHeight 与 visualCaret" {
    var e = Editor.init();
    _ = e.insert("abcdefghij");
    try std.testing.expectEqual(@as(f32, 4 * 18), e.preferredHeight(35, fake_mx));

    // 光标在第 4 个码点（偏移 4）→ 2 个视觉行里，第 1 行行首第 1 个
    var e2 = Editor.init();
    _ = e2.insert("abcdefghij");
    e2.setCursor(4, false);
    const c = e2.visualCaret(35, fake_mx);
    try std.testing.expectEqual(@as(usize, 1), c.index);
    try std.testing.expectEqual(@as(f32, 10), c.x);

    // 折行点上的光标归下一行行首
    e2.setCursor(3, false);
    const c2 = e2.visualCaret(35, fake_mx);
    try std.testing.expectEqual(@as(usize, 1), c2.index);
    try std.testing.expectEqual(@as(f32, 0), c2.x);

    // 行尾光标（逻辑行末）留在本行末尾
    e2.setCursor(10, false);
    const c3 = e2.visualCaret(35, fake_mx);
    try std.testing.expectEqual(@as(usize, 3), c3.index);
    try std.testing.expectEqual(@as(f32, 10), c3.x);
}

// ---- 视觉行上下移动的单测（全部等宽 10px / ASCII 10 + 非 ASCII 20 两个假度量器）----

fn fakeW10(_: ?*anyopaque, bytes: []const u8) f32 {
    var n: usize = 0;
    for (bytes) |b| {
        if (b & 0xC0 != 0x80) n += 1;
    }
    return @as(f32, @floatFromInt(n)) * 10;
}

fn fakeWmix(_: ?*anyopaque, bytes: []const u8) f32 {
    var w: f32 = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] & 0x80 != 0) {
            w += 20;
            i += 3;
        } else {
            w += 10;
            i += 1;
        }
    }
    return w;
}

const mx10 = Editor.Metrics{ .measure = fakeW10, .line_height = 18 };
const mxmix = Editor.Metrics{ .measure = fakeWmix, .line_height = 18 };

test "视觉行上下：软换行后逐行走，不再一次跨整段" {
    var e = Editor.init();
    e.multiline = true;
    _ = e.insert("abcdefghi");
    // 30px 宽 = 每行 3 个码点，共 3 条视觉行 [0,3) [3,6) [6,9)
    e.cursor = 1;
    e.downVisual(false, 30, mx10);
    try std.testing.expectEqual(@as(usize, 4), e.cursor);
    e.downVisual(false, 30, mx10);
    try std.testing.expectEqual(@as(usize, 7), e.cursor);
    e.downVisual(false, 30, mx10);
    try std.testing.expectEqual(@as(usize, 9), e.cursor); // 最后一条再下 = 行尾
    // 从行尾（x=30）往上：落点是上一行的行尾（同列语义），不是行内 x=10
    e.upVisual(false, 30, mx10);
    try std.testing.expectEqual(@as(usize, 6), e.cursor);
    e.upVisual(false, 30, mx10);
    try std.testing.expectEqual(@as(usize, 3), e.cursor);
    // 行内中间列往返一致
    e.cursor = 1;
    e.downVisual(false, 30, mx10);
    try std.testing.expectEqual(@as(usize, 4), e.cursor);
    e.upVisual(false, 30, mx10);
    try std.testing.expectEqual(@as(usize, 1), e.cursor);
}

test "视觉行上下：跨逻辑行与行首行尾边界" {
    var e = Editor.init();
    e.multiline = true;
    _ = e.insert("ab\ncd");
    // 宽度足够不折行：两条视觉行 [0,2) [3,5)
    e.cursor = 1;
    e.downVisual(false, 100, mx10);
    try std.testing.expectEqual(@as(usize, 4), e.cursor);
    e.cursor = 4;
    e.downVisual(false, 100, mx10);
    try std.testing.expectEqual(@as(usize, 5), e.cursor); // 最后一条再下 = 行尾
    e.cursor = 4;
    e.upVisual(false, 100, mx10);
    try std.testing.expectEqual(@as(usize, 1), e.cursor);
    e.upVisual(false, 100, mx10);
    try std.testing.expectEqual(@as(usize, 0), e.cursor); // 首行再上 = 行首
    e.cursor = 5;
    e.downVisual(false, 100, mx10);
    try std.testing.expectEqual(@as(usize, 5), e.cursor); // 已经是末行行尾，不动
}

test "视觉行上下：列按像素保持，不是码点列" {
    var e = Editor.init();
    e.multiline = true;
    _ = e.insert("ab中"); // a=10 b=10 中=20
    // max_w=35 → 行1 "ab"(20)，行2 "中"(20)
    e.cursor = 1; // a 之后，x=10
    e.downVisual(false, 35, mxmix);
    // 码点列会落到「中」之后（5）；像素列 want=10，而「中」占 20 宽 → 停在「中」之前（2）
    try std.testing.expectEqual(@as(usize, 2), e.cursor);
}

test "视觉行上下：shift 扩选区保留 anchor" {
    var e = Editor.init();
    e.multiline = true;
    _ = e.insert("abcdefghi");
    e.cursor = 1;
    e.downVisual(true, 30, mx10);
    try std.testing.expectEqual(@as(usize, 1), e.anchor.?);
    try std.testing.expectEqual(@as(usize, 4), e.cursor);
}

test "视觉行上下：单行模式不动光标" {
    var e = Editor.init();
    _ = e.insert("abcdef");
    e.cursor = 1;
    e.downVisual(false, 30, mx10);
    try std.testing.expectEqual(@as(usize, 1), e.cursor);
}
// ---- 撤销 / 重做 ----

test "undo：连续打字合成一步，一次全撤" {
    var e = Editor.init();
    _ = e.insert("a");
    _ = e.insert("b");
    _ = e.insert("c");
    try std.testing.expectEqualStrings("abc", e.text());
    try std.testing.expect(e.canUndo());
    try std.testing.expect(e.undo());
    try std.testing.expectEqualStrings("", e.text());
    try std.testing.expectEqual(@as(usize, 0), e.cursor);
    try std.testing.expect(!e.canUndo());
    try std.testing.expect(e.canRedo());
}

test "redo：撤完能原样改回来" {
    var e = Editor.init();
    _ = e.insert("abc");
    _ = e.undo();
    try std.testing.expect(e.redo());
    try std.testing.expectEqualStrings("abc", e.text());
    try std.testing.expectEqual(@as(usize, 3), e.cursor);
    try std.testing.expect(!e.canRedo());
}

test "undo：连续退格合成一步，撤回来是整段" {
    var e = Editor.init();
    _ = e.insert("abcd");
    e.backspace();
    e.backspace();
    try std.testing.expectEqualStrings("ab", e.text());
    try std.testing.expect(e.undo());
    try std.testing.expectEqualStrings("abcd", e.text());
    try std.testing.expectEqual(@as(usize, 4), e.cursor);
    try std.testing.expect(e.undo());
    try std.testing.expectEqualStrings("", e.text());
}

test "undo：Delete 键连续删也合成一步" {
    var e = Editor.init();
    _ = e.insert("abcd");
    e.cursor = 0;
    e.delete();
    e.delete();
    try std.testing.expectEqualStrings("cd", e.text());
    try std.testing.expect(e.undo());
    try std.testing.expectEqualStrings("abcd", e.text());
}

test "undo：光标移动切断合并，两段各自撤" {
    var e = Editor.init();
    _ = e.insert("ab");
    e.left(false); // 挪一下
    _ = e.insert("X");
    try std.testing.expectEqualStrings("aXb", e.text());
    try std.testing.expect(e.undo());
    try std.testing.expectEqualStrings("ab", e.text());
    try std.testing.expect(e.undo());
    try std.testing.expectEqualStrings("", e.text());
}

test "undo：选中替换后能原样放回" {
    var e = Editor.init();
    _ = e.insert("hello");
    e.selectAll();
    _ = e.insert("hi");
    try std.testing.expectEqualStrings("hi", e.text());
    try std.testing.expect(e.undo());
    try std.testing.expectEqualStrings("hello", e.text());
    try std.testing.expectEqual(@as(usize, 5), e.cursor);
}

test "undo：中文按码点边界回滚" {
    var e = Editor.init();
    _ = e.insert("中文");
    e.backspace(); // 删 "文"
    try std.testing.expectEqualStrings("中", e.text());
    try std.testing.expect(e.undo());
    try std.testing.expectEqualStrings("中文", e.text());
}

test "redo 段被新编辑丢掉" {
    var e = Editor.init();
    _ = e.insert("ab");
    _ = e.undo();
    try std.testing.expect(e.canRedo());
    _ = e.insert("z");
    try std.testing.expect(!e.canRedo());
    try std.testing.expectEqualStrings("z", e.text());
    try std.testing.expect(e.undo());
    try std.testing.expectEqualStrings("", e.text());
}

test "单步超过 undo_step：不装，历史作废" {
    var e = Editor.init();
    _ = e.insert("ab");
    var big: [undo_step + 1]u8 = @splat('x');
    _ = e.insert(&big);
    try std.testing.expect(!e.canUndo());
    try std.testing.expectEqual(@as(usize, 2 + undo_step + 1), e.len);
    try std.testing.expectEqualStrings("ab", e.text()[0..2]);
}

test "深度上限：超出 undo_depth 步挤掉最老的" {
    var e = Editor.init();
    var i: usize = 0;
    while (i < undo_depth + 2) : (i += 1) {
        _ = e.insert("a");
        e.left(false); // 挪一下再回来：强制断开合并，每步各自成一条记录
        e.right(false);
    }
    var n: usize = 0;
    while (e.undo()) : (n += 1) {}
    try std.testing.expectEqual(@as(usize, undo_depth), n);
}

test "setText 清历史：换文档不会撤回到上一份内容" {
    var e = Editor.init();
    _ = e.insert("abc");
    e.setText("xyz");
    try std.testing.expect(!e.canUndo());
    try std.testing.expectEqualStrings("xyz", e.text());
}
