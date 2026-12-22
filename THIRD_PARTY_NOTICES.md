# Third-Party Notices

本仓库随源码分发的第三方代码列在这里。它们不在业务代码路径上，但会作为独立编译单元
或 translate-c 输入参与构建，所以授权必须说清楚。

仓库自身代码见 [LICENSE](LICENSE)。以下组件各自适用其原文授权，与本仓库无关。

## stb_image v2.34

- 位置：`src/third_party/stb/` —— `stb_image.h`、`stb_c.h`、`stb_impl.c`
- 上游：<https://github.com/nothings/stb>
- 授权：**Public Domain**。作者 Sean Barrett 声明为公有领域，无附加条件；
  上游同时提供 MIT 作为备选，本项目按 public domain 使用。
- 改动：
  - `stb_image.h` 保持上游原样，不改一行。
  - `stb_c.h` 是本仓库写的声明头（只有函数原型），供 translate-c 翻成 Zig 模块 `stb`。
  - `stb_impl.c` 是本仓库写的唯一编译单元，内容只有宏配置：仅 PNG/JPEG、仅内存解码、
    关 HDR 与浮点接口、关断言。不碰上游算法。

## QR Code generator library (C)

- 位置：`src/third_party/qrcodegen.c`、`src/third_party/qrcodegen.h`
- 上游：<https://www.nayuki.io/page/qr-code-generator-library>
- 授权：**MIT**，Copyright (c) Project Nayuki
- 改动：无，两个文件保持上游原样。

## libmpv（运行时可选项，本仓库不分发）

- 位置：`src/player/libmpv.zig`、`libmpv_player.zig` 只是**调用方**，通过
  `LoadLibraryW` 运行时加载；`libmpv-2.dll` 不在本仓库，也不在任何 release 附件里，
  由使用者自备（`ZFLY_LIBMPV_DLL` 指定路径，或放在 exe 旁边）。
- 上游：<https://github.com/mpv-player/mpv>（库形式即 libmpv）
- 授权：mpv **默认以 GPLv2+ 发布**；只有用 `-Dgpl=false` 构建才是 **LGPLv2.1+**。
  Windows 上常见的第三方构建（shinchiro、zhongfly）都是 GPLv2+，跑
  `mpv.exe --version`，看 `List of enabled features` 里有没有 `gpl` 即可确认。
- 与本项目的关系：本项目自身是 MPL-2.0（文件级 copyleft）。mpv 在运行时经
  `LoadLibraryW` 独立加载，属于聚合而非链接，两边授权各管各的；MPL-2.0 另外允许
  以 GPL / LGPL / AGPL 作为二级许可再分发，因此与 mpv 的 GPLv2+ 或 LGPLv2.1+ 都
  能共存。若分发时把 DLL 一并打包，仍需附上 mpv 的授权文本并提供源码获取方式。
- 为什么不放进仓库：`libmpv-2.dll` 的体积远超本项目"单文件约 1 MB"的目标，框架本身
  保持零依赖，扩展由使用者按需接入。

## 维护约定

- `src/third_party/` 只放**未经修改**的上游源码；本仓库自己的适配层不放这里。
- 升级上游时按顺序做：换文件 → 更新本文的版本号与改动说明 → 跑 `zig build check`。
- `stb_impl.c` 里那段"坑 80"的注释不要删。它记录了为什么必须链 libc：
  换回 kernel32 进程堆后 `stbi_load_from_memory` 会一律返回 NULL，而错误信息只有
  一句 `outofmem`，排查代价远超省下的构建时间。

## English summary

Third-party code distributed with this repository:

| Component | Location | License | Modified |
| --- | --- | --- | --- |
| stb_image v2.34 | `src/third_party/stb/stb_image.h` | Public Domain | No |
| stb adapter | `src/third_party/stb/stb_c.h`, `stb_impl.c` | same as this project | Written here |
| QR Code generator (C) | `src/third_party/qrcodegen.{c,h}` | MIT, Project Nayuki | No |
| libmpv (optional, not shipped) | called from `src/player/` at runtime | GPLv2+ default, LGPLv2.1+ with `-Dgpl=false` | No — supplied by the user |

Only unmodified upstream sources live under `src/third_party/`. When upgrading a
component, replace the files, update this document, then run `zig build check`.
