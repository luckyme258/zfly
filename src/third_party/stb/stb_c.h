// translate-c 的输入：只给 stb_image 的**声明**，不要实现。
//
// 0.17 已移除 `@cImport` 内置（编译报 `invalid builtin function: '@cImport'`），
// 正确做法是在 build.zig 里加一个 translate-c 步骤生成绑定模块，
// decode.zig 写 `const c = @import("stb");`。这个头就是那一步的 root。
//
// 宏必须和 stb_impl.c 完全一致：两处都只看到 PNG/JPEG，声明集合才是同一个。
// 少了任何一条，translate-c 会把别家格式的函数也翻译出来（虽然用不到，但会误导）。
#ifndef ZFLY_STB_H
#define ZFLY_STB_H

#define STBI_ONLY_PNG
#define STBI_ONLY_JPEG
#define STBI_NO_STDIO
#define STBI_NO_HDR
#define STBI_NO_LINEAR
#define STBI_NO_FAILURE_STRINGS
#define STBI_ASSERT(x) ((void)0)

#include "stb_image.h"

#endif // ZFLY_STB_H
