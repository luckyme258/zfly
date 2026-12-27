// 自证：一个「消费方形状」的最小可执行目标。
//
// 它只做一件事——`addImport("zfly", 门面 module)`，**不手抄 7 个系统库名**。
// 只要这一段能编译 + 链接通过，就说明门面 module 上挂的 `linkSystemLibrary`
// 真的传播到了最终链接命令，真消费方（将来用 `dep.module("zfly-ui")`）也就同样不用抄。
//
// 这里刻意只**取符号地址**、不执行：不开窗口、不建 D3D 设备、不碰桌面会话，
// 所以可以安全地放进 `zig build check`，跑完不留任何进程。
//
// 它同时兼「公共接口面」的门禁：门面里被改成私有、或者签名变了，
// 这里立刻红。新加能力就往下面补一行，成本几乎为零。
const std = @import("std");
const zfly = @import("zfly");

pub fn main(init: std.process.Init) !void {
    _ = init;

    // 取真实实现的地址：强迫链接器去解析这些符号（Windows 下对应 d3d11/dxgi/d3dcompiler_47/
    // imm32/user32/gdi32/dwmapi 的导入表项）。这些库没链上，这里就是链接错误。
    std.mem.doNotOptimizeAway(&zfly.App.create);
    std.mem.doNotOptimizeAway(&zfly.App.run);
    std.mem.doNotOptimizeAway(&zfly.App.destroy);
    std.mem.doNotOptimizeAway(&zfly.Editor);

    // 解码层（PGN/JPEG → RGBA8）与后台解码器
    std.mem.doNotOptimizeAway(&zfly.decodeRGBA8);
    std.mem.doNotOptimizeAway(&zfly.peekImageSize);
    std.mem.doNotOptimizeAway(&zfly.decodeAsync.Decoder.init);
    std.mem.doNotOptimizeAway(&zfly.decodeAsync.Decoder.submit);

    // 视图注入点（两个每帧回调 + 取回这一帧的句柄）
    std.mem.doNotOptimizeAway(&zfly.App.setViewHook);
    std.mem.doNotOptimizeAway(&zfly.App.requestFrame);
    std.mem.doNotOptimizeAway(&zfly.ViewApi.requestFrame);
    // 类型本身也要在门面上可见：消费方要写 `fn(ctx: ?*anyopaque, api: *zfly.ViewApi)`
    _ = zfly.ViewHook;
    _ = zfly.ViewApi;
    // 事件回流 + 外部定时器
    _ = zfly.Event;
    std.mem.doNotOptimizeAway(&zfly.App.setTimer);
    std.mem.doNotOptimizeAway(&zfly.App.killTimer);

    // 外部视图文本输入（编辑器绑定 + 焦点 + 光标）
    std.mem.doNotOptimizeAway(&zfly.ViewApi.editBind);
    std.mem.doNotOptimizeAway(&zfly.ViewApi.editFocus);
    std.mem.doNotOptimizeAway(&zfly.ViewApi.editFocused);
    std.mem.doNotOptimizeAway(&zfly.ViewApi.editText);
    std.mem.doNotOptimizeAway(&zfly.ViewApi.editSetText);
    std.mem.doNotOptimizeAway(&zfly.ViewApi.editCaret);
    std.mem.doNotOptimizeAway(&zfly.ViewApi.caretOn);

    // 框架能力：HTTP / JSON / 图片填充 / 文字测量（外置产品层要用）
    _ = zfly.net;
    _ = zfly.json;
    _ = zfly.imageFit;
    _ = zfly.Text;

    // net 的对外面：verb 开放 + 会话 cookie 开关（#26/#27）
    std.mem.doNotOptimizeAway(&zfly.net.Method.verbString);
    std.mem.doNotOptimizeAway(&zfly.net.Session.init);
    std.mem.doNotOptimizeAway(&zfly.net.Session.initWith);
    _ = zfly.net.Session.Options;

    // netWorker 的对外面：结果落袋后主动叫醒 UI（#28）
    _ = zfly.netWorker.wake_msg;
    _ = @offsetOf(zfly.netWorker.Worker, "wake_hwnd");
    std.mem.doNotOptimizeAway(&zfly.ViewApi.wakeHwnd);

    // libmpv 扩展路径的对外面：属性读写 + 创建口额外选项（#21）、目标尺寸与宽高比（#24）
    std.mem.doNotOptimizeAway(&zfly.libmpvPlayer.Player.setProperty);
    std.mem.doNotOptimizeAway(&zfly.libmpvPlayer.Player.getProperty);
    std.mem.doNotOptimizeAway(&zfly.libmpvPlayer.Player.getPropertyF64);
    std.mem.doNotOptimizeAway(&zfly.libmpvPlayer.Player.setTargetSize);
    std.mem.doNotOptimizeAway(&zfly.libmpvPlayer.Player.clearTargetSize);
    std.mem.doNotOptimizeAway(&zfly.libmpvPlayer.Player.aspect);
    _ = zfly.libmpvPlayer.Options;

    std.debug.print("[sim] link ok: version={s}\n", .{zfly.version});
}
