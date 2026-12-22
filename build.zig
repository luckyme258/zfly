const std = @import("std");

/// 库要求消费方链的 8 个系统 DLL。这个清单是**唯一出处**：
/// 自家 exe 和导出的门面 module 都从这里取，不在几个地方各抄一遍。
/// `d3dcompiler_47`（运行时 shader 编译）和 `imm32`（IME）最容易漏，
/// 漏了的表现不是编译错，而是链接时 undefined symbol / 运行时 CreateDevice 失败。
/// `winhttp` 是 net.zig 的引擎（自带 TLS，2026-12 换掉 std.http.Client 时加的）。
pub const win32_libs = [_][]const u8{
    "user32",
    "gdi32",
    "d3d11",
    "dxgi",
    "dwmapi",
    "d3dcompiler_47",
    "imm32",
    "winhttp",
    // 第十六批：原生打开/保存对话框（comdlg32）与拖放收文件（shell32）
    "comdlg32",
    "shell32",
    "oleacc",
    "oleaut32",
    "ole32",
    // 系统外观（AppsUseLightTheme）读注册表
    "advapi32",
    // DPAPI：token 加密落盘（CryptProtectData/CryptUnprotectData）
    "crypt32",
};

/// 把 7 个系统库链到某个 module 上。
///
/// 走的是 `Module.linkSystemLibrary`：链接需求记在 module 上，
/// 任何最终把该 module 拉进编译图的 artifact 都会带上这些库，
/// 所以消费方不需要再手抄一遍库名（验收口径）。
pub fn link(mod: *std.Build.Module) void {
    for (win32_libs) |name| mod.linkSystemLibrary(name, .{});
}

/// stb_image 的唯一编译单元。C 源 + include 路径 + kernel32 必须挂在**每一个**
/// 会用到解码的 module 上——exe（main.zig → app.zig）、门面（消费方）、tests，三处各自是独立编译单元，
/// 挂少一处就在链接期缺 `stbi_load_from_memory`（不是编译错，是 undefined symbol）。
/// `-w` 是因为 stb 在 clang 下会喷一批 C99/C11 风格警告，属于上游写法，不看也不改。
///
/// 为什么还要 translate-c：0.17 已经把 `@cImport` 移除（写它会报
/// `invalid builtin function: '@cImport'`）。Zig 侧要拿 C 声明，只能走构建图里的
/// translate-c 步骤：把 `src/third_party/stb/stb_c.h`（只有声明、没有实现）翻成一个模块，
/// 名字固定 `stb`，`decode.zig` 里就是 `const c = @import("stb");`。
/// 它翻的是头文件、不产代码，所以不会和 stb_impl.c 的实现重复。
pub fn addImageDecode(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    /// `-Dwebp` 的取值，由 `build()` 取一次再传下来：同一个 option 在 Build 里
    /// 只能声明一次，各调用点自己取会直接 panic（"option declared twice"）。
    webp_on: bool,
) void {
    mod.addCSourceFile(.{ .file = b.path("src/third_party/stb/stb_impl.c"), .flags = &.{"-w"} });
    mod.addIncludePath(b.path("src/third_party/stb"));
    // 不链 CRT 时 C 编译单元没有标准头搜索路径，但 stb 要 <string.h>/<math.h>/<limits.h> 的**声明**。
    // 借 Zig 自带那份 mingw 头（只用声明，实现不进链接），路径从构建图的 zig_lib 派生，不硬编码安装位置。
    // <stdlib.h> 走 mingw 头；stb 的分配器已改回 libc malloc（见 stb_impl.c 里坑 80 那段记录）。
    const mingw_inc = std.Build.LazyPath.zig_lib.join(b.allocator, "libc/include/any-windows-any") catch @panic("OOM");
    const mingw_hdr = std.Build.LazyPath.zig_lib.join(b.allocator, "libc/mingw/include") catch @panic("OOM");
    mod.addIncludePath(mingw_inc);
    // 再补 mingw 自己的那几个头（_mingw.h 等宏定义在这）。
    mod.addIncludePath(mingw_hdr);

    // 声明模块（translate-c）。link_libc = false 和 stb_impl.c 保持同一口径：不拉整套 mingw libc。
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/third_party/stb/stb_c.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    tc.addIncludePath(b.path("src/third_party/stb"));
    tc.addIncludePath(mingw_inc);
    tc.addIncludePath(mingw_hdr);
    mod.addImport("stb", tc.createModule());

    // 必须开 link_libc（坑 80 的结论）：stb 的分配走标准 malloc/free/realloc。
    // 曾为了省构建时间把分配钩子接到 kernel32 进程堆，结果 PNG 解码一律静默 "outofmem"，
    // 换成 libc 后 34 条测试全过、业务代码一行未改。首次现编整套 mingw libc 约 8 分钟，
    // 之后命中 .zig-cache 就是秒级，这笔一次性成本值得付。
    mod.link_libc = true;
    mod.linkSystemLibrary("kernel32", .{});

    // ---- libwebp（可选，默认开）----
    // 为什么必须外挂一份：stb_image 根本没有 WebP 解码器（`STBI_ONLY_WEBP` 是个不存在的
    // 宏，写了也是空转）。图床常在 Cloudflare 后面把图转成 RIFF/WEBP，URL 却还写着 .jpg，
    // 不解 WebP 就是整站灰底。
    // 代价不便宜：ReleaseSmall 实测 +1.16 MiB。所以做成构建期开关——不显示 WebP 的项目
    // `-Dwebp=false` 之后这 30 个 .c 一个都不编，链接期也拿不到那个符号。
    const webp_opts = b.addOptions();
    webp_opts.addOption(bool, "webp", webp_on);
    mod.addOptions("zfly_options", webp_opts);
    if (webp_on) addWebp(b, mod);
}

/// 解码用的 WebP 实现（libwebp，BSD-3）。只在 `-Dwebp=true`（默认）时挂上来，
/// 关掉时这个函数根本不被调用，源码不进编译单元。
/// Zig 侧口子是 `src/image/webp.zig` 里的三个 extern，C 侧是 `webp_shim.c`；
/// 不走 translate-c —— libwebp 的公开 API 是解码配置结构体加联合体，翻过来很难读。
pub fn addWebp(b: *std.Build, mod: *std.Build.Module) void {
    const root = "src/third_party/libwebp";
    const files = [_][]const u8{
        // dec（VP8 有损 + VP8L 无损）
        "src/dec/alpha_dec.c",
        "src/dec/buffer_dec.c",
        "src/dec/frame_dec.c",
        "src/dec/idec_dec.c",
        "src/dec/io_dec.c",
        "src/dec/quant_dec.c",
        "src/dec/tree_dec.c",
        "src/dec/vp8_dec.c",
        "src/dec/vp8l_dec.c",
        "src/dec/webp_dec.c",
        // dsp（纯 C 实现，SIMD 变体一律不带）
        "src/dsp/alpha_processing.c",
        "src/dsp/cost.c",
        "src/dsp/cpu.c",
        "src/dsp/dec.c",
        "src/dsp/dec_clip_tables.c",
        "src/dsp/filters.c",
        "src/dsp/lossless.c",
        "src/dsp/rescaler.c",
        "src/dsp/upsampling.c",
        "src/dsp/yuv.c",
        // utils
        "src/utils/bit_reader_utils.c",
        "src/utils/color_cache_utils.c",
        "src/utils/filters_utils.c",
        "src/utils/huffman_utils.c",
        "src/utils/palette.c",
        "src/utils/quant_levels_dec_utils.c",
        "src/utils/random_utils.c",
        "src/utils/rescaler_utils.c",
        "src/utils/thread_utils.c",
        "src/utils/utils.c",
    };
    for (files) |f| {
        const path = b.pathJoin(&.{ root, f });
        mod.addCSourceFile(.{ .file = b.path(path), .flags = &.{ "-w", "-DHAVE_CONFIG_H" } });
    }
    mod.addCSourceFile(.{ .file = b.path(root ++ "/webp_shim.c"), .flags = &.{ "-w", "-DHAVE_CONFIG_H" } });
    mod.addIncludePath(b.path(root));
    mod.addIncludePath(b.path(root ++ "/src"));
}

/// 二维码：Nayuki 的 qrcodegen C 版（MIT，纯 C，零依赖）。
/// 与 stb 同一套打法：C 源挂在每个消费 module 上 + translate-c 出声明模块 `qrgen`。
/// 为什么要 C 版而不是自己写：二维码编码要处理 40 个版本 × 4 档纠错 × 8 种掩码，
/// 这属于"算对了也看不出错"的活，直接引上游更靠谱。
pub fn addQrGen(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) void {
    mod.addCSourceFile(.{ .file = b.path("src/third_party/qrcodegen.c"), .flags = &.{"-w"} });
    mod.addIncludePath(b.path("src/third_party"));

    const mingw_inc = std.Build.LazyPath.zig_lib.join(b.allocator, "libc/include/any-windows-any") catch @panic("OOM");
    const mingw_hdr = std.Build.LazyPath.zig_lib.join(b.allocator, "libc/mingw/include") catch @panic("OOM");
    mod.addIncludePath(mingw_inc);
    mod.addIncludePath(mingw_hdr);

    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/third_party/qrcodegen.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    tc.addIncludePath(b.path("src/third_party"));
    tc.addIncludePath(mingw_inc);
    tc.addIncludePath(mingw_hdr);
    mod.addImport("qrgen", tc.createModule());

    mod.link_libc = true;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu },
    });
    const optimize = b.standardOptimizeOption(.{
        .preferred_optimize_mode = .ReleaseSmall,
    });
    const console = b.option(bool, "console", "保留控制台窗口（调试日志可见）") orelse true;
    // WebP 解码（libwebp，BSD-3）。只在这里声明一次，门面 / exe / tests / release 共用同一个值。
    const webp_on = b.option(bool, "webp", "WebP 解码（libwebp，ReleaseSmall 实测 +1.16 MiB）") orelse true;

    const exe = b.addExecutable(.{
        .name = "zfly",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    link(exe.root_module);
    addImageDecode(b, exe.root_module, target, optimize, webp_on);
    addQrGen(b, exe.root_module, target, optimize);
    if (!console) exe.subsystem = .windows;

    b.installArtifact(exe);

    // ---- 对外模块 ----
    // 消费方 `b.dependency("zfly")` / 自家 `createModule` 拿到的是这个模块，
    // 根是门面 `src/zfly.zig`（只做 re-export，见该文件头注释：为什么不是直接指 app.zig）。
    //
    // 模块名不能叫 "zfly"：0.17 会把包名（= build.zig.zon 的 .name，这里是 `zfly`）自动注册成
    // 一个模块放进包的模块表，再 addModule 同名会 panic（已撞过一次）。
    // 模块名与消费方 import 名无关：消费方可以 `addImport("zfly", dep.module("zfly-ui"))`。
    const facade = b.addModule("zfly-ui", .{
        .root_source_file = b.path("src/zfly.zig"),
        .target = target,
        .optimize = optimize,
    });
    // 7 个系统库挂在门面 module 上，消费方 addImport 之后**不用再链库**。
    link(facade);
    addImageDecode(b, facade, target, optimize, webp_on);
    addQrGen(b, facade, target, optimize);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "构建并运行 zfly");
    run_step.dependOn(&run_cmd.step);

    // ---- 无窗口测试：不需要 HWND、不需要桌面会话，CI 可跑 ----
    // 只覆盖"离屏渲染 + 拷贝 + 读回"这一层；交换链/flip/输入仍需真窗口验。
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/offscreen_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    // 把 build.zig.zon 本身作为匿名模块引进去。
    // zon 语法就是 `.{}` 表达式，`@import("build_zon")` 直接得到结构体，字段能在 comptime 取。
    // 这条路径比 `@embedFile("../build.zig.zon")` 强：后者越出模块包目录会被 Zig 拒绝
    // （embed of file outside package path，已撞），而匿名 import 走的是构建图，不越界。
    tests.root_module.addAnonymousImport("build_zon", .{
        .root_source_file = b.path("build.zig.zon"),
        .target = target,
        .optimize = optimize,
    });
    tests.root_module.linkSystemLibrary("d3d11", .{});
    tests.root_module.linkSystemLibrary("dxgi", .{});
    tests.root_module.linkSystemLibrary("d3dcompiler_47", .{});
    // 纯逻辑用例不会真调剪贴板 API，但 extern 声明要能找到符号
    tests.root_module.linkSystemLibrary("user32", .{});
    tests.root_module.linkSystemLibrary("kernel32", .{});
    tests.root_module.linkSystemLibrary("imm32", .{});
    // net.zig 的 extern 声明在 (app.zig -> net.zig) 这条图上，测试也会把它拉进来
    tests.root_module.linkSystemLibrary("winhttp", .{});
    // 第十六批：dialog.zig / drop.zig 的 extern 同样要能解析
    tests.root_module.linkSystemLibrary("comdlg32", .{});
    tests.root_module.linkSystemLibrary("shell32", .{});
    // 无障碍（MSAA）——oleacc 出 LresultFromObject，oleaut32 出 BSTR
    tests.root_module.linkSystemLibrary("oleacc", .{});
    tests.root_module.linkSystemLibrary("oleaut32", .{});
    // 系统外观读注册表（RegGetValueW）
    tests.root_module.linkSystemLibrary("advapi32", .{});
    tests.root_module.linkSystemLibrary("crypt32", .{});
    addImageDecode(b, tests.root_module, target, optimize, webp_on);
    addQrGen(b, tests.root_module, target, optimize);
    const run_tests = b.addRunArtifact(tests);
    // 测试必须每次都真跑：默认 run step 可缓存，改过源码又"命中缓存"会给出假绿的结论。
    // 这条也是坑 81 的诊断手段（否则看到的永远是 cached，无法判断 listen 模式到底过没过）。
    run_tests.has_side_effects = true;
    const test_step = b.step("test", "无窗口渲染测试（不开窗口）");
    test_step.dependOn(&run_tests.step);

    // ---- 收尾一键检查：无窗测试 + 链接自证 + Release 出包 + 打印体积 ----
    // 2026-12 起上 CI（.github/workflows/ci.yml 跑同一条 check）：文档闸、fmt 闸、
    // 243 个无窗测试都是静态或 offscreen 能跑的，云端兜得住；本地 shell 环境会漂、
    // PATH 不全时闸会静默失效，靠自觉不够。驱动行为这类只有本机看得见的，仍靠这里跑。
    const rel = b.addExecutable(.{
        .name = "zfly-release",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = .ReleaseSmall,
        }),
    });
    link(rel.root_module);
    // app.zig 的门面导出里带 decode（图片解码是框架能力），release 这块同样要挂 stb，
    // 否则纯链接期缺 stbi_load_from_memory / 缺 stb 模块
    addImageDecode(b, rel.root_module, target, .ReleaseSmall, webp_on);
    addQrGen(b, rel.root_module, target, .ReleaseSmall);
    rel.subsystem = .windows; // 发布形态无控制台
    const rel_install = b.addInstallArtifact(rel, .{});
    // 用 cmd 取体积：内置 for 会给精确字节数。写绝对路径——PATH 里不一定有 System32
    const size_cmd = b.addSystemCommand(&.{
        "C:\\Windows\\System32\\cmd.exe", "/c", "for %F in (zig-out\\bin\\zfly-release.exe) do @echo %~zF B",
    });
    size_cmd.step.dependOn(&rel_install.step);

    // 自证：只 import 门面、不手抄库名，能否链接通过。
    // 只编译不运行（不 install、不进 run），所以不会开窗口。
    const sim = b.addExecutable(.{
        .name = "sim-consumer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/sim_consumer.zig"),
            .target = target,
            .optimize = .Debug,
        }),
    });
    sim.root_module.addImport("zfly", facade); // 唯一的「消费方动作」，一行
    // 门面里 app.zig 现在会 import qr（登录页），C 源同样要挂在消费方的编译单元上
    addQrGen(b, sim.root_module, target, .Debug);

    // libmpv **扩展形态**的验收页：视频渲进框架纹理（`zig build mpv-demo`）。
    // 不自动跑：缺 libmpv-2.dll 时会直接退出，别让它卡在 `zig build check` 里。
    const mvd = b.addExecutable(.{
        .name = "mpv-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/mpv_demo.zig"),
            .target = target,
            .optimize = .Debug,
        }),
    });
    mvd.root_module.addImport("zfly", facade);
    // 注意：**不要**再给这个 module 挂 qrcodegen/stb 的 C 源 —— 门面 module 已经挂了，
    // 再挂一遍就是同一份 .obj 链接两次（lld-link 报 duplicate symbol，实测撞过）。
    const mvd_install = b.addInstallArtifact(mvd, .{});
    const mvd_step = b.step("mpv-demo", "出 libmpv 验收页（zig-out/bin/mpv-demo.exe，需自备 libmpv-2.dll）");
    mvd_step.dependOn(&mvd_install.step);

    const check_step = b.step("check", "收尾一键：无窗测试 + 链接自证 + Release 出包 + 打印体积 + 文档闸");
    check_step.dependOn(&run_tests.step);
    check_step.dependOn(&sim.step);
    check_step.dependOn(&size_cmd.step);

    // 文档闸：中英三对结构一致、文档里写的 `zig build <step>` 真的存在、QUICKSTART 的最小程序
    // 和 examples/hello 没有漂移。这三项之前只有 CI 和 publish 在跑，本地 `zig build check`
    // 漏了 —— 本地全绿、推上去才红就是这么来的。
    // 脚本不在就跳过：只镜像了 src 的消费方仓没有这个脚本，不该因为少一项文档检查而整条红。
    // 无条件挂：原先这里用 `b.root.root_dir.handle.access(b.graph.io, ...)` 探测脚本在不在，
    // 但 configure 阶段拿不到可靠 IO，探测恒失败 → 整段静默跳过，`zig build check` 一路绿。
    // 2026-12 才发现（#15 第 5 条：文档闸是空转的）。现在脚本就在仓里，直接跑；
    // 将来若真有不带脚本的镜像仓，让它红出来，而不是悄悄少一道闸。
    const docs_cmd = b.addSystemCommand(&.{
        "powershell", "-NoProfile",           "-ExecutionPolicy", "Bypass",
        "-File",      "tools/check-docs.ps1",
    });
    docs_cmd.setCwd(b.path("."));
    check_step.dependOn(&docs_cmd.step);

    // 格式闸：zig fmt --check 一个文件都不许放过。
    // 没有这闸时 29 个文件（占 82 个源文件的 35%）长期不合规，谁顺手改一行就
    // 整文件重排，diff 里真改动和排版改动混在一起，review 形同失效。
    // 用 b.graph.zig_exe 而不是裸 "zig"：PATH 里未必有 zig，但正在跑的这个一定在。
    const fmt_cmd = b.addSystemCommand(&.{ b.graph.zig_exe, "fmt", "--check", "src", "build.zig" });
    fmt_cmd.setCwd(b.path("."));
    check_step.dependOn(&fmt_cmd.step);

    // examples 只有对外仓有（开发仓不带示例工程），同样按存在与否决定挂不挂。
    const ex_blk = blk: {
        b.root.root_dir.handle.access(b.graph.io, "examples", .{}) catch break :blk false;
        break :blk true;
    };
    if (ex_blk) {
        const fmt_ex = b.addSystemCommand(&.{ b.graph.zig_exe, "fmt", "--check", "examples" });
        fmt_ex.setCwd(b.path("."));
        check_step.dependOn(&fmt_ex.step);
    }

    // ---- 读侧：frame.jsonl 报告器（纯文本，不建窗、不碰 D3D）----
    // `zig build rec`      : 开记录器跑一遍 zfly（ZFLY_RECORD=1）
    // `zig build report`   : 读 _scratch/frame.jsonl 出摘要 + 判据结论
    const rep = b.addExecutable(.{
        .name = "flight-report",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/flight_report.zig"),
            .target = target,
            .optimize = .Debug,
        }),
    });
    const rep_install = b.addInstallArtifact(rep, .{});
    const rep_run = b.addRunArtifact(rep);
    // `zig build report -Dpath=<frame.jsonl>`：不传就读默认的 _scratch/frame.jsonl
    // （0.17 的 Build 已经没有 `b.args` 了，只能走 -D 选项）
    rep_run.addArg(b.option([]const u8, "path", "frame.jsonl 路径") orelse "_scratch/frame.jsonl");
    rep_run.step.dependOn(&rep_install.step);
    const report_step = b.step("report", "读 _scratch/frame.jsonl：帧摘要 + 异常 + verdict");
    report_step.dependOn(&rep_run.step);

    // ---- 发布到公开仓：`zig build publish` ----
    // build.zig 会被镜像到公开仓，但负责发布的脚本不会被。所以先看脚本在不在：
    // 开发仓里存在 → 挂这个 step；公开仓里没有 → 那边根本不会出现这个 step，
    // 免得公开仓里留一个一跑就报"找不到文件"的命令。
    const has_publish = blk: {
        const script_rel = if (b.root.sub_path.len == 0)
            "tools/publish.ps1"
        else
            std.fs.path.join(b.allocator, &.{ b.root.sub_path, "tools/publish.ps1" }) catch break :blk false;
        b.root.root_dir.handle.access(b.graph.io, script_rel, .{}) catch break :blk false;
        break :blk true;
    };
    if (has_publish) {
        const pub_cmd = b.addSystemCommand(&.{
            "powershell", "-NoProfile",        "-ExecutionPolicy", "Bypass",
            "-File",      "tools/publish.ps1",
        });
        pub_cmd.setCwd(b.path("."));
        const pub_step = b.step("publish", "镜像同步到 zfly 并推送（跑 tools/publish.ps1，八段检查）");
        pub_step.dependOn(&pub_cmd.step);
    }

    // ---- 下游回归闸：`zig build check-downstream` ----
    // 对外接口的稳定性靠这个兜：改完 源仓 跑一遍，下游任一项红就说明这次改动是破坏性的。
    // 和上面 publish 一样先探脚本在不在——镜像到对外发布仓时没有这个脚本，
    // 就不会留一个一跑就报错的 step。
    const has_downstream = blk: {
        const script_rel = if (b.root.sub_path.len == 0)
            "tools/check-downstream.ps1"
        else
            std.fs.path.join(b.allocator, &.{ b.root.sub_path, "tools/check-downstream.ps1" }) catch break :blk false;
        b.root.root_dir.handle.access(b.graph.io, script_rel, .{}) catch break :blk false;
        break :blk true;
    };
    if (has_downstream) {
        const ds_cmd = b.addSystemCommand(&.{
            "powershell", "-NoProfile",                 "-ExecutionPolicy", "Bypass",
            "-File",      "tools/check-downstream.ps1",
        });
        ds_cmd.setCwd(b.path("."));
        const ds_step = b.step("check-downstream", "下游回归：消费仓编译与测试一旦断裂立刻失败");
        ds_step.dependOn(&ds_cmd.step);
    }
}
