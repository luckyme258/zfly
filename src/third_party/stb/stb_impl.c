/*
 * stb_image 的唯一 C 编译单元。
 *
 * 为什么单独一个 .c 而不是在 Zig 侧带 STB_IMAGE_IMPLEMENTATION：
 * translate-c 只翻译**声明**，实现（大量 static 函数体）必须由 C 编译器真编一遍。
 * 所以走 `Module.addCSourceFile`，这里才放 #define IMPLEMENTATION。
 * 头文件靠 `Module.addIncludePath` 指到本目录。
 *
 * == 为什么最终开 link_libc（坑 80 的结论）==
 * 初版为了躲开"构建期现编整套 mingw libc"，把 STBI_MALLOC / STBI_FREE / STBI_REALLOC
 * 指向 kernel32 进程堆（GetProcessHeap + HeapAlloc / HeapFree / HeapReAlloc），
 * 再配一个自造的 stdlib.h 垫片 + 把 STBI_ASSERT 关成空操作，做到零 CRT。
 *
 * 结果：stbi_info_from_memory 能读出正确尺寸，stbi_load_from_memory 一律返回 NULL，
 * failure_reason 只有一句 "outofmem"。同样的字节交给纯 C 侧直接调用**也失败**，
 * 说明不是 Zig 传参问题；而 HeapAlloc 64 字节实测是成功的，说明也不是"内存真的不够"。
 * 换回 libc 的 malloc / free / realloc 后，34 条测试全过，业务代码一行未改。
 *
 * 教训（务必保留这段）：
 *   1. 自定义分配器会把 stb 的真实失败原因压成一句 "outofmem"，几乎无法定位；
 *   2. STBI_ASSERT 关成空操作后，stb 内部的一致性自检全没了，错误更早、更隐蔽地发生；
 *   3. 省下的构建时间是一次性的，暗坑的代价是持续的 —— 不划算。
 * 现在保留 link_libc：首次编 libc 约 8 分钟，之后命中 .zig-cache，秒级。
 */
#include <stdlib.h>

#define STB_IMAGE_IMPLEMENTATION

/* 只留 PNG + JPEG（STBI_ONLY_* 是白名单，未列出的格式整段不编）。
 *
 * WebP 不在这个白名单里，也不该在这里：stb_image 没有 WebP 解码器，
 * 硬写 STBI_ONLY_WEBP 只是定义一个没人读的宏，白名单外照样返回 null。
 * WebP 由 libwebp 负责（third_party/libwebp/webp_shim.c），开关是 -Dwebp。 */
#define STBI_ONLY_PNG
#define STBI_ONLY_JPEG
/* 别再在这里加 STBI_ONLY_WEBP：stb 没这个解码器，加了也不解。 */

/* 不读磁盘，只用内存解码。 */
#define STBI_NO_STDIO
/* 不要 HDR / 浮点接口。 */
#define STBI_NO_HDR
#define STBI_NO_LINEAR

/*
 * 刻意**不**定义 STBI_NO_FAILURE_STRINGS：正是它让上面那轮排查多花了一大截时间。
 * 失败原因字符串在 ReleaseSmall 里也就几 KB，换来的是"出错时能问一句为什么"，值。
 */

/* 断言仍关成空操作：stb 的断言只做内部自检，坏数据路径本身都会返回失败。 */
#define STBI_ASSERT(x) ((void)0)

#include "stb_image.h"
