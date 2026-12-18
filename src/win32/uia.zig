const std = @import("std");

/// 第二十批：最小可用的无障碍（MSAA / IAccessible）。
///
/// 为什么不直接上 UIA 的 COM provider：UIA 客户端（NVDA 新版）会**先**试 UIA，
/// 拿不到再退回 MSAA；而 MSAA 只要一个 `IAccessible` 对象 + `WM_GETOBJECT` 就通了，
/// 不需要注册 provider、不需要 `UiaHostProviderFromHwnd` 之外的一整套 IRawElementProvider。
/// 先把这条路走通，屏幕阅读器就能读出"窗口叫什么、里面有几个控件、当前焦点是谁"。
///
/// 这里刻意不 import app：对象只认一个 `Host` 回调表，
/// 这样本文件可以单测（假 Host），app 侧只是喂数据。
pub const HRESULT = i32;
pub const S_OK: HRESULT = 0;
pub const S_FALSE: HRESULT = 1;
pub const E_NOTIMPL: HRESULT = @bitCast(@as(u32, 0x80004001));
pub const E_NOINTERFACE: HRESULT = @bitCast(@as(u32, 0x80004002));
pub const E_INVALIDARG: HRESULT = @bitCast(@as(u32, 0x80070057));
pub const E_FAIL: HRESULT = @bitCast(@as(u32, 0x80004005));

pub const BSTR = ?[*]u16;
pub const LPCOLESTR = ?[*:0]const u16;

pub const GUID = extern struct {
    d1: u32,
    d2: u16,
    d3: u16,
    d4: [8]u8,
};

/// {618736E0-3C3D-11CF-810C-00AA00389B71}
pub const IID_IAccessible = GUID{
    .d1 = 0x618736E0,
    .d2 = 0x3C3D,
    .d3 = 0x11CF,
    .d4 = .{ 0x81, 0x0C, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71 },
};

/// {00000000-0000-0000-C000-000000000046}：COM 封送的第一步就是问 IUnknown，
/// 只认 IAccessible 会让 LresultFromObject 拿不到可封送的指针。
pub const IID_IUnknown = GUID{
    .d1 = 0,
    .d2 = 0,
    .d3 = 0,
    .d4 = .{ 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 },
};

/// {00020400-0000-0000-C000-000000000046}：IAccessible 是 **dual** 接口，
/// 系统那套封送（以及 PowerShell / 脚本的晚绑定）走的是 IDispatch 那一支。
/// QI 不认它，跨进程就只能拿回一个不能调用的裸指针。
pub const IID_IDispatch = GUID{
    .d1 = 0x00020400,
    .d2 = 0,
    .d3 = 0,
    .d4 = .{ 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 },
};

fn guidEq(a: *const GUID, b: GUID) bool {
    return a.d1 == b.d1 and a.d2 == b.d2 and a.d3 == b.d3 and std.mem.eql(u8, &a.d4, &b.d4);
}

/// VARIANT 在 x64 上是 24 字节：8 字节头（vt + 3 个保留 WORD）+ 16 字节联合。
/// 手写这一份是为了 VT_BSTR / VT_I4 / VT_BOOL 三种最常用的取值能对上偏移（8）。
pub const VARIANT = extern struct {
    vt: u16 = 0,
    r1: u16 = 0,
    r2: u16 = 0,
    r3: u16 = 0,
    val: extern union {
        ll: i64,
        l: i32,
        b: i16,
        p: ?*anyopaque,
    } = .{ .ll = 0 },
    tail: u64 = 0,
};

pub const VT_EMPTY: u16 = 0;
pub const VT_I4: u16 = 3;
pub const VT_BSTR: u16 = 8;
pub const VT_DISPATCH: u16 = 9;
pub const VT_BOOL: u16 = 11;

pub const CHILDID_SELF: i32 = 0;
pub const OBJID_CLIENT: i32 = -4;
/// 同一个值，按 LPARAM 的无符号位模式写（本项目里 LPARAM 是 usize，
/// 直接和 -4 比永远不等）
pub const OBJID_CLIENT_U: usize = 0xFFFFFFFC;
pub const WM_GETOBJECT: u32 = 0x003D;

pub const ROLE_SYSTEM_PANE: u32 = 0x00000010;
pub const ROLE_SYSTEM_LIST: u32 = 0x00000021;
pub const ROLE_SYSTEM_LISTITEM: u32 = 0x00000022;
pub const ROLE_SYSTEM_TEXT: u32 = 0x0000002A;
pub const ROLE_SYSTEM_PUSHBUTTON: u32 = 0x0000002B;
pub const ROLE_SYSTEM_CHECKBUTTON: u32 = 0x0000002C;

pub const STATE_SYSTEM_SELECTED: u32 = 0x00000002;
pub const STATE_SYSTEM_FOCUSED: u32 = 0x00000004;
pub const STATE_SYSTEM_FOCUSABLE: u32 = 0x00100000;
pub const STATE_SYSTEM_OFFSCREEN: u32 = 0x00010000;
pub const STATE_SYSTEM_INVISIBLE: u32 = 0x00008000;

extern "oleaut32" fn SysAllocStringLen(str: [*]const u16, len: u32) callconv(.winapi) BSTR;
extern "oleaut32" fn SysFreeString(b: BSTR) callconv(.winapi) void;
extern "oleacc" fn LresultFromObject(classid: *const GUID, w_param: usize, punk: *anyopaque) callconv(.winapi) isize;
extern "user32" fn NotifyWinEvent(event: u32, hwnd: ?*anyopaque, id_object: i32, id_child: i32) callconv(.winapi) void;

/// 第二十一批：把"焦点变了"推给读屏。读屏靠这个才知道要不要重新念。
pub const EVENT_OBJECT_FOCUS: u32 = 0x8005;
pub const EVENT_OBJECT_STATECHANGE: u32 = 0x800A;
pub const EVENT_OBJECT_LOCATIONCHANGE: u32 = 0x800B;

/// hwnd 传窗口，id_object 固定 OBJID_CLIENT，id_child 是 1 起的 child id（0 = 整个客户区）
pub fn notifyFocus(hwnd: ?*anyopaque, child: i32) void {
    NotifyWinEvent(EVENT_OBJECT_FOCUS, hwnd, OBJID_CLIENT, if (child < 0) 0 else child + 1);
}

pub fn notifyState(hwnd: ?*anyopaque, child: i32) void {
    NotifyWinEvent(EVENT_OBJECT_STATECHANGE, hwnd, OBJID_CLIENT, if (child < 0) 0 else child + 1);
}

/// Host 回调表：uia 只管 COM 形状，语义全由宿主给。
/// 名字一律 UTF-8 进出（host 负责转 UTF-16），坐标一律**屏幕**像素。
pub const Host = struct {
    ctx: *anyopaque,
    /// 子控件个数（root 自己不算）
    count: *const fn (ctx: *anyopaque) i32,
    /// child < 0 表示 root；返回写进 out 的 UTF-8 字节数（0 = 没名字）
    name: *const fn (ctx: *anyopaque, child: i32, out: [*]u8, cap: usize) usize,
    role: *const fn (ctx: *anyopaque, child: i32) u32,
    state: *const fn (ctx: *anyopaque, child: i32) u32,
    /// 屏幕像素矩形；out = [x, y, w, h]，返回 false 表示这一格没几何（离线/未布局）
    rect: *const fn (ctx: *anyopaque, child: i32, out: *[4]i32) bool,
    /// 当前焦点所在的 child（没有 = -1）
    focus: *const fn (ctx: *anyopaque) i32,
    /// 把焦点挪到第 child 个（MSAA 的 accSelect / 读屏"跳到这个控件"）
    focusChild: *const fn (ctx: *anyopaque, child: i32) void,
    /// 默认动作（回车/读屏"激活"）：鼠标点击同一套代码
    activate: *const fn (ctx: *anyopaque, child: i32) void,
    /// 第二十二批：控件值（输入框的文字）。返回写进 out 的字节数（0 = 没值）。
    /// null = 这个宿主不支持值语义，accValue 就老实返回空串。
    value: ?*const fn (ctx: *anyopaque, child: i32, out: [*]u8, cap: usize) usize = null,
};

const Vtbl = extern struct {
    QueryInterface: *const fn (*Obj, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*Obj) callconv(.winapi) u32,
    Release: *const fn (*Obj) callconv(.winapi) u32,

    GetTypeInfoCount: *const fn (*Obj, *u32) callconv(.winapi) HRESULT,
    GetTypeInfo: *const fn (*Obj, u32, u32, *?*anyopaque) callconv(.winapi) HRESULT,
    GetIDsOfNames: *const fn (*Obj, *const GUID, **const u16, u32, u32, *i32) callconv(.winapi) HRESULT,
    Invoke: *const fn (*Obj, i32, *const GUID, u32, u16, *VARIANT, *VARIANT, *?*anyopaque, *u32) callconv(.winapi) HRESULT,

    get_accParent: *const fn (*Obj, *VARIANT) callconv(.winapi) HRESULT,
    get_accChildCount: *const fn (*Obj, *i32) callconv(.winapi) HRESULT,
    get_accChild: *const fn (*Obj, VARIANT, *?*anyopaque) callconv(.winapi) HRESULT,
    get_accName: *const fn (*Obj, VARIANT, *BSTR) callconv(.winapi) HRESULT,
    get_accValue: *const fn (*Obj, VARIANT, *BSTR) callconv(.winapi) HRESULT,
    get_accDescription: *const fn (*Obj, VARIANT, *BSTR) callconv(.winapi) HRESULT,
    get_accRole: *const fn (*Obj, VARIANT, *VARIANT) callconv(.winapi) HRESULT,
    get_accState: *const fn (*Obj, VARIANT, *VARIANT) callconv(.winapi) HRESULT,
    get_accHelp: *const fn (*Obj, VARIANT, *BSTR) callconv(.winapi) HRESULT,
    get_accHelpTopic: *const fn (*Obj, *BSTR, VARIANT, *i32) callconv(.winapi) HRESULT,
    get_accKeyboardShortcut: *const fn (*Obj, VARIANT, *BSTR) callconv(.winapi) HRESULT,
    get_accFocus: *const fn (*Obj, *VARIANT) callconv(.winapi) HRESULT,
    get_accSelection: *const fn (*Obj, *VARIANT) callconv(.winapi) HRESULT,
    get_accDefaultAction: *const fn (*Obj, VARIANT, *BSTR) callconv(.winapi) HRESULT,
    accSelect: *const fn (*Obj, i32, VARIANT) callconv(.winapi) HRESULT,
    accLocation: *const fn (*Obj, *i32, *i32, *i32, *i32, VARIANT) callconv(.winapi) HRESULT,
    accNavigate: *const fn (*Obj, i32, VARIANT, *VARIANT) callconv(.winapi) HRESULT,
    accHitTest: *const fn (*Obj, i32, i32, *VARIANT) callconv(.winapi) HRESULT,
    accDoDefaultAction: *const fn (*Obj, VARIANT) callconv(.winapi) HRESULT,
    put_accName: *const fn (*Obj, VARIANT, BSTR) callconv(.winapi) HRESULT,
    put_accValue: *const fn (*Obj, VARIANT, BSTR) callconv(.winapi) HRESULT,
};

pub const Obj = struct {
    vtbl: *const Vtbl,
    refs: u32,
    host: Host,
    /// -1 = 窗口客户区（root），>=0 = 第 child 个可聚焦控件
    child: i32,
    /// root 缓存下来的子对象；子对象不再往下挂
    kids: [128]?*Obj = undefined,
    kind: u8 = 0, // 0 = root, 1 = child
};

fn utf16FromBytes(bytes: []const u8) ?[*]u16 {
    if (bytes.len == 0) return null;
    var wbuf: [512]u16 = undefined;
    const wn = std.unicode.utf8ToUtf16Le(&wbuf, bytes) catch return null;
    return SysAllocStringLen(&wbuf, @intCast(wn));
}

fn utf16From(host: Host, child: i32, tmp: *[512]u8) ?[*]u16 {
    const n = host.name(host.ctx, child, tmp, tmp.len);
    if (n == 0) return null;
    return utf16FromBytes(tmp[0..n]);
}

fn setI4(dst: *VARIANT, v: i32) void {
    dst.* = .{ .vt = VT_I4 };
    dst.val = .{ .l = v };
}

fn setObj(dst: *VARIANT, p: *anyopaque) void {
    dst.* = .{ .vt = VT_DISPATCH };
    dst.val = .{ .p = p };
}

/// varChild(VARIANT) → 0 表示 self，1..count 表示第 n 个（MSAA 从 1 开始）
fn childIndex(v: VARIANT) i32 {
    if (v.vt != VT_I4) return -1;
    return v.val.l;
}

fn qi(self: *Obj, iid: *const GUID, out: *?*anyopaque) callconv(.winapi) HRESULT {
    if (!guidEq(iid, IID_IAccessible) and !guidEq(iid, IID_IUnknown) and !guidEq(iid, IID_IDispatch)) {
        out.* = null;
        return E_NOINTERFACE;
    }
    out.* = @ptrCast(self);
    _ = self.vtbl.AddRef(self);
    return S_OK;
}

fn addRef(self: *Obj) callconv(.winapi) u32 {
    self.refs += 1;
    return self.refs;
}

fn release(self: *Obj) callconv(.winapi) u32 {
    if (self.refs > 0) self.refs -= 1;
    return self.refs;
}

fn tiCount(_: *Obj, out: *u32) callconv(.winapi) HRESULT {
    out.* = 0;
    return S_OK;
}

fn tiGet(_: *Obj, _: u32, _: u32, _: *?*anyopaque) callconv(.winapi) HRESULT {
    return E_NOTIMPL;
}

fn idsOfNames(_: *Obj, _: *const GUID, _: **const u16, _: u32, _: u32, _: *i32) callconv(.winapi) HRESULT {
    return E_NOTIMPL;
}

fn invoke(_: *Obj, _: i32, _: *const GUID, _: u32, _: u16, _: *VARIANT, _: *VARIANT, _: *?*anyopaque, _: *u32) callconv(.winapi) HRESULT {
    return E_NOTIMPL;
}

fn accParent(_: *Obj, out: *VARIANT) callconv(.winapi) HRESULT {
    out.* = .{ .vt = VT_EMPTY };
    return S_OK;
}

fn accChildCount(self: *Obj, out: *i32) callconv(.winapi) HRESULT {
    out.* = if (self.kind == 0) self.host.count(self.host.ctx) else 0;
    return S_OK;
}

fn accChild(self: *Obj, var_child: VARIANT, out: *?*anyopaque) callconv(.winapi) HRESULT {
    out.* = null;
    if (self.kind != 0) return E_INVALIDARG;
    const idx = childIndex(var_child) - 1;
    if (idx < 0 or idx >= @as(i32, @intCast(self.kids.len))) return E_INVALIDARG;
    if (idx >= self.host.count(self.host.ctx)) return E_INVALIDARG;
    const slot = &self.kids[@intCast(idx)];
    if (slot.* == null) {
        const p = std.heap.page_allocator.create(Obj) catch return E_FAIL;
        p.* = .{
            .vtbl = self.vtbl,
            .refs = 1,
            .host = self.host,
            .child = idx,
            .kind = 1,
        };
        slot.* = p;
    }
    out.* = @ptrCast(slot.*.?);
    return S_OK;
}

fn accName(self: *Obj, var_child: VARIANT, out: *BSTR) callconv(.winapi) HRESULT {
    out.* = null;
    const own = if (self.kind == 0) CHILDID_SELF else self.child + 1;
    const req = childIndex(var_child);
    if (req != CHILDID_SELF and req != own) {
        // 问到子对象的名字：转给缓存里那个子对象
        var p: ?*anyopaque = null;
        if (accChild(self, var_child, &p) != S_OK) return S_OK;
        const sub: *Obj = @ptrCast(@alignCast(p.?));
        return accName(sub, .{ .vt = VT_I4 }, out);
    }
    var tmp: [512]u8 = undefined;
    const target: i32 = if (self.kind == 0) -1 else self.child;
    out.* = utf16From(self.host, target, &tmp);
    return S_OK;
}

fn accValue(self: *Obj, var_child: VARIANT, out: *BSTR) callconv(.winapi) HRESULT {
    out.* = null;
    const vf = self.host.value orelse return S_OK; // 宿主不支持值语义 → 空
    const own = if (self.kind == 0) CHILDID_SELF else self.child + 1;
    const req = childIndex(var_child);
    if (req != CHILDID_SELF and req != own) {
        var p: ?*anyopaque = null;
        if (accChild(self, var_child, &p) != S_OK) return S_OK;
        const sub: *Obj = @ptrCast(@alignCast(p.?));
        return accValue(sub, .{ .vt = VT_I4 }, out);
    }
    var tmp: [512]u8 = undefined;
    const target: i32 = if (self.kind == 0) -1 else self.child;
    const n = vf(self.host.ctx, target, &tmp, tmp.len);
    if (n == 0) return S_OK;
    out.* = utf16FromBytes(tmp[0..n]);
    return S_OK;
}

fn accDescription(self: *Obj, _: VARIANT, out: *BSTR) callconv(.winapi) HRESULT {
    out.* = null;
    _ = self;
    return S_OK;
}

fn accRole(self: *Obj, var_child: VARIANT, out: *VARIANT) callconv(.winapi) HRESULT {
    const target: i32 = if (self.kind == 0) -1 else self.child;
    const req = childIndex(var_child);
    var role: u32 = ROLE_SYSTEM_PANE;
    if (req == CHILDID_SELF or req == target + 1) {
        role = self.host.role(self.host.ctx, target);
    } else {
        role = self.host.role(self.host.ctx, req - 1);
    }
    setI4(out, @intCast(role));
    return S_OK;
}

fn accState(self: *Obj, var_child: VARIANT, out: *VARIANT) callconv(.winapi) HRESULT {
    const target: i32 = if (self.kind == 0) -1 else self.child;
    const req = childIndex(var_child);
    const which: i32 = if (req == CHILDID_SELF or req == target + 1) target else req - 1;
    setI4(out, @intCast(self.host.state(self.host.ctx, which)));
    return S_OK;
}

fn accHelp(_: *Obj, _: VARIANT, out: *BSTR) callconv(.winapi) HRESULT {
    out.* = null;
    return S_OK;
}

fn accHelpTopic(_: *Obj, out_help: *BSTR, _: VARIANT, out_topic: *i32) callconv(.winapi) HRESULT {
    out_help.* = null;
    out_topic.* = 0;
    return S_OK;
}

fn accShortcut(_: *Obj, _: VARIANT, out: *BSTR) callconv(.winapi) HRESULT {
    out.* = null;
    return S_OK;
}

fn accFocus(self: *Obj, out: *VARIANT) callconv(.winapi) HRESULT {
    const f = self.host.focus(self.host.ctx);
    if (f < 0) {
        out.* = .{ .vt = VT_EMPTY };
    } else {
        setI4(out, f + 1);
    }
    return S_OK;
}

fn accSelection(self: *Obj, out: *VARIANT) callconv(.winapi) HRESULT {
    return accFocus(self, out);
}

fn accDefaultAction(self: *Obj, var_child: VARIANT, out: *BSTR) callconv(.winapi) HRESULT {
    out.* = null;
    const target: i32 = if (self.kind == 0) -1 else self.child;
    if (target < 0) return S_OK;
    const req = childIndex(var_child);
    if (req != CHILDID_SELF and req != target + 1) return S_OK;
    var wbuf: [8]u16 = undefined;
    // "打开" = 0x6253 0x5F00
    wbuf[0] = 0x6253;
    wbuf[1] = 0x5F00;
    out.* = SysAllocStringLen(&wbuf, 2);
    return S_OK;
}

fn accSelectFn(self: *Obj, flags: i32, var_child: VARIANT) callconv(.winapi) HRESULT {
    // SELFLAG_TAKEFOCUS = 1 / TAKESELECTION = 2：本框架的"选中"就是焦点，
    // 其它位（EXTENDRANGE / ADDSELECTION）没做，也不假装做了。
    if (flags & 0x0003 == 0) return S_OK;
    const target: i32 = if (self.kind == 0) -1 else self.child;
    const req = childIndex(var_child);
    const which: i32 = if (req == CHILDID_SELF or req == target + 1) target else req - 1;
    if (which < 0) return S_OK;
    self.host.focusChild(self.host.ctx, which);
    return S_OK;
}

fn accLocationFn(self: *Obj, x: *i32, y: *i32, w: *i32, h: *i32, var_child: VARIANT) callconv(.winapi) HRESULT {
    const target: i32 = if (self.kind == 0) -1 else self.child;
    const req = childIndex(var_child);
    const which: i32 = if (req == CHILDID_SELF or req == target + 1) target else req - 1;
    var r: [4]i32 = .{ 0, 0, 0, 0 };
    if (!self.host.rect(self.host.ctx, which, &r)) {
        x.* = 0;
        y.* = 0;
        w.* = 0;
        h.* = 0;
        return S_FALSE;
    }
    x.* = r[0];
    y.* = r[1];
    w.* = r[2];
    h.* = r[3];
    return S_OK;
}

fn accNavigate(_: *Obj, _: i32, _: VARIANT, out: *VARIANT) callconv(.winapi) HRESULT {
    out.* = .{ .vt = VT_EMPTY };
    return S_OK;
}

fn accHitTest(self: *Obj, x: i32, y: i32, out: *VARIANT) callconv(.winapi) HRESULT {
    const n = self.host.count(self.host.ctx);
    var i: i32 = 0;
    while (i < n) : (i += 1) {
        var r: [4]i32 = .{ 0, 0, 0, 0 };
        if (!self.host.rect(self.host.ctx, i, &r)) continue;
        if (x >= r[0] and x < r[0] + r[2] and y >= r[1] and y < r[1] + r[3]) {
            setI4(out, i + 1);
            return S_OK;
        }
    }
    // 落在客户区但不在任何控件上 → 报自己，屏幕阅读器读窗口名
    var r: [4]i32 = .{ 0, 0, 0, 0 };
    if (self.host.rect(self.host.ctx, -1, &r) and x >= r[0] and x < r[0] + r[2] and y >= r[1] and y < r[1] + r[3]) {
        setI4(out, CHILDID_SELF);
        return S_OK;
    }
    out.* = .{ .vt = VT_EMPTY };
    return S_FALSE;
}

fn accDoDefaultAction(self: *Obj, var_child: VARIANT) callconv(.winapi) HRESULT {
    const target: i32 = if (self.kind == 0) -1 else self.child;
    const req = childIndex(var_child);
    const which: i32 = if (req == CHILDID_SELF or req == target + 1) target else req - 1;
    if (which < 0) return S_OK;
    self.host.activate(self.host.ctx, which);
    return S_OK;
}

fn putName(_: *Obj, _: VARIANT, _: BSTR) callconv(.winapi) HRESULT {
    return E_NOTIMPL;
}

fn putValue(_: *Obj, _: VARIANT, _: BSTR) callconv(.winapi) HRESULT {
    return E_NOTIMPL;
}

const g_vtbl: Vtbl = .{
    .QueryInterface = qi,
    .AddRef = addRef,
    .Release = release,
    .GetTypeInfoCount = tiCount,
    .GetTypeInfo = tiGet,
    .GetIDsOfNames = idsOfNames,
    .Invoke = invoke,
    .get_accParent = accParent,
    .get_accChildCount = accChildCount,
    .get_accChild = accChild,
    .get_accName = accName,
    .get_accValue = accValue,
    .get_accDescription = accDescription,
    .get_accRole = accRole,
    .get_accState = accState,
    .get_accHelp = accHelp,
    .get_accHelpTopic = accHelpTopic,
    .get_accKeyboardShortcut = accShortcut,
    .get_accFocus = accFocus,
    .get_accSelection = accSelection,
    .get_accDefaultAction = accDefaultAction,
    .accSelect = accSelectFn,
    .accLocation = accLocationFn,
    .accNavigate = accNavigate,
    .accHitTest = accHitTest,
    .accDoDefaultAction = accDoDefaultAction,
    .put_accName = putName,
    .put_accValue = putValue,
};

/// 造一个 root 对象（每个窗口一个，建一次长期持有）
pub fn createRoot(host: Host) *Obj {
    const p = std.heap.page_allocator.create(Obj) catch @panic("uia: 分配 root 失败");
    p.* = .{ .vtbl = &g_vtbl, .refs = 1, .host = host, .child = -1, .kind = 0 };
    for (&p.kids) |*slot| slot.* = null;
    return p;
}

pub fn dropRoot(p: *Obj) void {
    for (&p.kids) |*slot| {
        if (slot.*) |k| std.heap.page_allocator.destroy(k);
        slot.* = null;
    }
    std.heap.page_allocator.destroy(p);
}

/// WM_GETOBJECT 的返回值：交给 oleacc 包成 LRESULT。失败时退 E_FAIL 的 LRESULT。
pub fn expose(root: *Obj, w_param: usize) isize {
    const r = LresultFromObject(&IID_IAccessible, w_param, @ptrCast(root));
    if (r == 0) return -1;
    return r;
}

pub fn freeStr(b: BSTR) void {
    if (b) |p| SysFreeString(p);
}

// ---------------------------------------------------------------------------
// 测试：假 Host 把 root / child 两条路径都走一遍（不碰 COM，直接调 vtable 函数）
// ---------------------------------------------------------------------------

const FakeHost = struct {
    var count_calls: u32 = 0;
    var activated: i32 = -9;
    fn count(_: *anyopaque) i32 {
        count_calls += 1;
        return 2;
    }
    fn name(_: *anyopaque, child: i32, out: [*]u8, cap: usize) usize {
        const s = if (child < 0) "窗口" else if (child == 0) "跑" else "输入";
        if (s.len > cap) return 0;
        @memcpy(out[0..s.len], s);
        return s.len;
    }
    fn role(_: *anyopaque, child: i32) u32 {
        return if (child < 0) ROLE_SYSTEM_PANE else ROLE_SYSTEM_PUSHBUTTON;
    }
    fn state(_: *anyopaque, child: i32) u32 {
        var s: u32 = STATE_SYSTEM_FOCUSABLE;
        if (child == 0) s |= STATE_SYSTEM_FOCUSED;
        return s;
    }
    fn rect(_: *anyopaque, child: i32, out: *[4]i32) bool {
        if (child < 0) {
            out.* = .{ 0, 0, 1000, 800 };
            return true;
        }
        if (child == 0) {
            out.* = .{ 100, 100, 120, 32 };
            return true;
        }
        out.* = .{ 100, 300, 400, 32 };
        return true;
    }
    fn focus(_: *anyopaque) i32 {
        return 0;
    }
    fn focusChild(_: *anyopaque, child: i32) void {
        activated = child;
    }
    fn activate(_: *anyopaque, child: i32) void {
        activated = child;
    }
    fn host() Host {
        return .{
            .ctx = @ptrCast(&count_calls),
            .count = count,
            .name = name,
            .role = role,
            .state = state,
            .rect = rect,
            .focus = focus,
            .focusChild = focusChild,
            .activate = activate,
        };
    }
};

test "root：名字/角色/子数/焦点都报得出来" {
    const root = createRoot(FakeHost.host());
    defer dropRoot(root);

    var b: BSTR = null;
    try std.testing.expectEqual(S_OK, accName(root, .{ .vt = VT_I4 }, &b));
    try std.testing.expect(b != null);
    var n: usize = 0;
    while (b.?[n] != 0) n += 1;
    try std.testing.expectEqual(@as(usize, 2), n); // "窗口" 两个 UTF-16 码元
    try std.testing.expectEqual(@as(u16, 0x7A97), b.?[0]);
    freeStr(b);

    var cnt: i32 = 0;
    try std.testing.expectEqual(S_OK, accChildCount(root, &cnt));
    try std.testing.expectEqual(@as(i32, 2), cnt);

    var v = VARIANT{};
    try std.testing.expectEqual(S_OK, accRole(root, .{ .vt = VT_I4 }, &v));
    try std.testing.expectEqual(VT_I4, v.vt);
    try std.testing.expectEqual(@as(i32, @intCast(ROLE_SYSTEM_PANE)), v.val.l);

    try std.testing.expectEqual(S_OK, accRole(root, .{ .vt = VT_I4, .val = .{ .l = 1 } }, &v));
    try std.testing.expectEqual(@as(i32, @intCast(ROLE_SYSTEM_PUSHBUTTON)), v.val.l);

    try std.testing.expectEqual(S_OK, accState(root, .{ .vt = VT_I4, .val = .{ .l = 1 } }, &v));
    try std.testing.expectEqual(@as(i32, @intCast(STATE_SYSTEM_FOCUSABLE | STATE_SYSTEM_FOCUSED)), v.val.l);

    try std.testing.expectEqual(S_OK, accFocus(root, &v));
    try std.testing.expectEqual(@as(i32, 1), v.val.l); // MSAA 的 child id 从 1 开始
}

test "child：缓存的对象、定位、默认动作" {
    const root = createRoot(FakeHost.host());
    defer dropRoot(root);

    var p: ?*anyopaque = null;
    try std.testing.expectEqual(S_OK, accChild(root, .{ .vt = VT_I4, .val = .{ .l = 2 } }, &p));
    try std.testing.expect(p != null);
    const sub: *Obj = @ptrCast(@alignCast(p.?));
    try std.testing.expectEqual(@as(i32, 1), sub.child);

    // 同一个 child 问到第二次必须是**同一个**对象（缓存不能每次造新）
    var p2: ?*anyopaque = null;
    try std.testing.expectEqual(S_OK, accChild(root, .{ .vt = VT_I4, .val = .{ .l = 2 } }, &p2));
    try std.testing.expectEqual(@as(?*anyopaque, p), p2);

    var x: i32 = 0;
    var y: i32 = 0;
    var w: i32 = 0;
    var h: i32 = 0;
    try std.testing.expectEqual(S_OK, accLocationFn(sub, &x, &y, &w, &h, .{ .vt = VT_I4 }));
    try std.testing.expectEqual(@as(i32, 100), x);
    try std.testing.expectEqual(@as(i32, 300), y);

    try std.testing.expectEqual(S_OK, accDoDefaultAction(sub, .{ .vt = VT_I4 }));
    try std.testing.expectEqual(@as(i32, 1), FakeHost.activated);

    var hit = VARIANT{};
    try std.testing.expectEqual(S_OK, accHitTest(root, 150, 310, &hit));
    try std.testing.expectEqual(@as(i32, 2), hit.val.l);
}

test "越界的 child 一律 E_INVALIDARG，不崩" {
    const root = createRoot(FakeHost.host());
    defer dropRoot(root);
    var p: ?*anyopaque = @ptrFromInt(0xdead);
    try std.testing.expectEqual(E_INVALIDARG, accChild(root, .{ .vt = VT_I4, .val = .{ .l = 0 } }, &p));
    try std.testing.expect(p == null);
    try std.testing.expectEqual(E_INVALIDARG, accChild(root, .{ .vt = VT_I4, .val = .{ .l = 3 } }, &p));
    try std.testing.expectEqual(E_INVALIDARG, accChild(root, .{ .vt = VT_I4, .val = .{ .l = 999 } }, &p));
}
