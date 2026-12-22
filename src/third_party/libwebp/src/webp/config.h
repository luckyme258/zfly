// libwebp 自己那份 config.h 是 CMake/autoconf 生成出来的，上游仓库里没有。
// 我们只要"纯 C 解码"这一种形态，所以这份手写版刻意保持**几乎全空**：
//
//   * 定义了 `HAVE_CONFIG_H` 之后，`dsp/cpu.h` 的
//     `(!defined(HAVE_CONFIG_H) || defined(WEBP_HAVE_SSE2))` 变成"看 WEBP_HAVE_SSE2"，
//     我们**不定义**它，于是就得到 WEBP_USE_SSE2 未定义 → dsp 一律走纯 C 实现，
//     不会去引用 alpha_processing_sse2.c / dec_sse2.c 那些没编进来的符号（首轮就是这么撞的）。
//   * 同理不定义 WEBP_USE_THREAD → thread_utils 退回无线程路径，解码在主线程/工作线程里同步跑完。
//
// 想开 SIMD 的话，正确做法是把对应的 *_sse2.c 一起编进来并给它们单独加 -msse2，
// 而不是在这里塞 `#define WEBP_HAVE_SSE2 0`（那是"定义"，会让上面的 defined() 判真）。
#ifndef WEBP_CONFIG_H_
#define WEBP_CONFIG_H_

#endif  // WEBP_CONFIG_H_
