//! 公共 API 的**实例化自检**：逼编译器把 `ViewApi` 每个公开方法体都真分析一遍。
//!
//! 为什么单挑 `ViewApi`：它的宿主是**类型擦除**的（`host: ?*anyopaque`），
//! 框架自己的代码一个都调不到它 —— 方法体在框架 exe 里永远不会被实例化，
//! Zig 的惰性分析就整段不看。于是「字段改了名 / 结构挪了层 / 内部路径写错」
//! 这类问题在 `zig build` 里**完全看不出来**，要等第一个真实消费方调到才炸。
//!
//! 真撞过：`ViewApi.bench()` 写的是 `hostApp().bench_on`，而 `bench_on` 早被搬进了
//! `Stat` 子结构。245 个测试全绿，第一个真实消费方接进来时经门面一调就报
//! `no field named 'bench_on'`（修在 `d0addf9`）。测试覆盖不住这一段 ——
//! 测试只走框架自己走过的路，而这条路框架自己不走。
//!
//! 做法：`if (never()) { ... }` 里把所有方法都调一遍。
//! `never()` 是 `noinline` 且读一个可变全局，编译器证明不了它是 false，
//! 所以分支**必须**做语义分析（已实测：故意写错字段会立刻报错并指向本文件）。
//! 分支永不执行，`undefined` 的实例不会被解引用，运行时零开销。
//!
//! 维护义务：`ViewApi` 加方法、删方法、改签名，都得同步改下面的 `api_methods`
//! 清单和调用清单。名字对不上时本文件会编译失败 —— 那是提醒，不是故障。

const std = @import("std");
const app_mod = @import("app.zig");
const shell = @import("win32/shell.zig");

const App = app_mod.App;
const ViewApi = app_mod.App.ViewApi;

/// 永远为 false，但编译器证明不了。
/// 一旦被折叠成 comptime false，`if` 分支就整段不分析了，这个自检会变成空壳 ——
/// 所以必须是 `noinline` + 读一个可变全局，不能写成 `const never = false`。
var never_flag: bool = false;
noinline fn never() bool {
    return never_flag;
}

/// 调用清单里出现的名字，必须与 `ViewApi` 的**公开声明**一一对应。
///
/// 走 `@typeInfo(...).@"struct".decl_names` 双向核对：Zig 0.17 的 `Struct` 类型信息
/// 里已经没有 `decls` 了（只剩名字），但 `decl_names` 正好**只含 pub 声明**、
/// 不含私有项（已实测），够用。
///
/// 为什么不靠人记：加方法的人不会想到这个文件。让编译器在数量对不上时报错，
/// 比在文档里写一句"记得同步"有用得多。
const api_methods = [_][:0]const u8{
    // 回填指认
    "markSidebar",
    "markList",
    "markMenuButton",
    "markEditBox",
    // 框架状态（只读）
    "size",
    "cfg",
    "cfgMut",
    "hover",
    "pressed",
    "focused",
    "focusVisible",
    "setFocus",
    "text",
    "textVariant",
    "bench",
    "selfDraw",
    // 写回框架状态
    "scrollPtr",
    "markFullRedraw",
    "markDirtyRect",
    // 纹理
    "createTexture",
    "releaseTexture",
    "setTexMipCap",
    // 帧调度
    "requestFrame",
    "wake",
    "wakeHwnd",
    // 输入框
    "editBind",
    "editFocus",
    "editFocused",
    "editText",
    "editSetText",
    "editCaret",
    "caretOn",
    // 尺寸换算 / 定时器
    "px",
    "setTimer",
    "killTimer",
};

comptime {
    // 34×34 的两两比对会超掉默认 1000 条反向分支配额（已撞）。
    @setEvalBranchQuota(20000);
    const names = @typeInfo(ViewApi).@"struct".decl_names;
    if (names.len != api_methods.len) {
        @compileError("ViewApi 的公开声明数与 api_inst.zig 清单不一致 —— 是不是加/删了方法？补完清单再编。");
    }
    for (names) |n| {
        var found = false;
        for (api_methods) |m| {
            if (std.mem.eql(u8, n, m)) {
                found = true;
                break;
            }
        }
        if (!found) @compileError("api_inst.zig 清单里没有 ViewApi." ++ n ++ "，补上它的调用再编。");
    }
}

test "ViewApi：全部公开方法可实例化" {
    // 只为拿一个 `*ViewApi` 供调用表达式使用。分支不执行，这里的内容不会被读到。
    var holder: ViewApi = undefined;
    const api: *ViewApi = &holder;

    if (never()) {
        // ---- 回填指认（整树接管时用，只写不读）----
        api.markSidebar(null, null, 0, 0);
        api.markList(null, null);
        api.markMenuButton(null);
        api.markEditBox(null);

        // ---- 框架状态（只读）----
        _ = api.size();
        _ = api.cfg();
        _ = api.cfgMut();
        _ = api.hover();
        _ = api.pressed();
        _ = api.focused();
        _ = api.focusVisible();
        api.setFocus(null, false);
        _ = api.text();
        _ = api.textVariant(0);
        _ = api.bench();
        _ = api.selfDraw();

        // ---- 写回框架状态 ----
        _ = api.scrollPtr();
        api.markFullRedraw();
        api.markDirtyRect(0, 0, 0, 0);

        // ---- 纹理 ----
        _ = api.createTexture(1, 1, "") catch {};
        api.releaseTexture(0);
        api.setTexMipCap(0);

        // ---- 帧调度 ----
        api.requestFrame();
        api.wake();
        _ = api.wakeHwnd();

        // ---- 输入框 ----
        _ = api.editBind(0);
        api.editFocus(null);
        _ = api.editFocused();
        _ = api.editText(0);
        api.editSetText(0, "");
        api.editCaret(0, 0);
        _ = api.caretOn();

        // ---- 尺寸换算 / 定时器 ----
        _ = api.px(0);
        _ = api.setTimer(0);
        api.killTimer(0);
    }

    // 分支没执行，证明 `never()` 确实拦住了 —— 否则上面 `undefined` 的实例早该崩。
    try std.testing.expect(!never());
}

// 全仓**零调用**的 8 个公开方法。
//
// 它们和 `bench()` 完全同构：没有任何调用点 → 方法体从未被实例化 → 编译器从来不看。
// 里面有 bug 的话，`zig build check` 也全绿。这不是推测：2026-12-18 对
// `App` 38 个 + 门面工具模块 108 个公开函数做了全量调用点统计（146 个），
// 再把"框架内零调用"的 19 个拿真实消费方交叉核对 —— 11 个是那边在重度使用的
// 真 API（`json.intOf` 68 处、`json.strOf` 66 处…），剩下就是这 8 个两边都没人调。
//
// 其余函数不进来：只要有一处调用点，方法体就被实例化过、被检查过。
// 加进来只增加维护负担，不会多发现任何问题。
//
// 维护义务：哪个方法的调用点被删光了，把它挪进来；哪个被接上线了，可以从这儿删
// （留着也无害，只是多一行不执行的分支）。
test "App / shell：零调用方法可实例化" {
    var holder: App = undefined;
    const a: *App = &holder;

    if (never()) {
        // 窗口图标 / 多屏居中
        a.setWindowIconPath("");
        a.centerOnMonitorAt(0, 0);

        // 托盘：底层 tray.zig 的 11 个函数都在用，App 上这层中转没人走
        _ = a.setTrayTip("");
        _ = a.trayBalloon("", "", 0);

        // 任务栏：同上
        a.clearTaskbarProgress();
        _ = a.setTaskbarOverlay("", "");
        _ = a.updateThumbButtons(&.{});

        // 交给系统打开路径（同模块的 open 有 10 处外部调用，这个包装没有）
        _ = shell.openPath("");
    }

    try std.testing.expect(!never());
}
