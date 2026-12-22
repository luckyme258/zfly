/*
 * libwebp 的极薄外壳：只给 zfly 的解码层开三个口子。
 *
 * 为什么要有这一层：
 *   1) libwebp 的公开 API 是 `WebPDecoderConfig` + 联合体 + `WebPFreeDecBuffer`，
 *      translate-c 翻出来的联合体在 Zig 侧访问起来极其啰嗦，还可能踩到 ABI 细节；
 *   2) 这里顺手把"解码 + 等比缩"合成一次调用，免得 Zig 侧先解全尺寸（2000×3000 = 24 MB）
 *      再自己 box 缩小 —— 缩略图只要 300 宽，没必要付那笔内存和时间。
 *
 * 返回的内存一律自己 malloc，配套 `zfly_webp_free` 归还。不是 libwebp 的内部缓冲，
 * 所以调用方可以一直持有，不必担心 decoder 生命周期。
 *
 * 布局固定：RGBA8 交错、行序自上而下、stride = width * 4（已按行压紧，不留 padding）。
 */
#include <stdlib.h>
#include <string.h>

#include "src/webp/decode.h"

int zfly_webp_info(const unsigned char* data, size_t len, int* w, int* h) {
    if (data == NULL || len == 0) return 0;
    return WebPGetInfo(data, len, w, h);
}

unsigned char* zfly_webp_decode(const unsigned char* data, size_t len,
                                int max_w, int max_h,
                                int* out_w, int* out_h) {
    if (data == NULL || len == 0 || out_w == NULL || out_h == NULL) return NULL;

    WebPDecoderConfig cfg;
    if (!WebPInitDecoderConfig(&cfg)) return NULL;
    if (WebPGetFeatures(data, len, &cfg.input) != VP8_STATUS_OK) return NULL;

    const int iw = cfg.input.width;
    const int ih = cfg.input.height;
    if (iw <= 0 || ih <= 0) return NULL;

    if (max_w > 0 && max_h > 0 && (iw > max_w || ih > max_h)) {
        const double sx = (double)max_w / (double)iw;
        const double sy = (double)max_h / (double)ih;
        const double s = (sx < sy) ? sx : sy;
        int tw = (int)((double)iw * s);
        int th = (int)((double)ih * s);
        if (tw < 1) tw = 1;
        if (th < 1) th = 1;
        cfg.options.use_scaling = 1;
        cfg.options.scaled_width = tw;
        cfg.options.scaled_height = th;
    }

    /* 缩略图不需要花式上采样，省一点时间 */
    cfg.options.no_fancy_upsampling = 1;
    cfg.output.colorspace = MODE_RGBA;

    if (WebPDecode(data, len, &cfg) != VP8_STATUS_OK) return NULL;

    const int ow = cfg.output.width;
    const int oh = cfg.output.height;
    if (ow <= 0 || oh <= 0) {
        WebPFreeDecBuffer(&cfg.output);
        return NULL;
    }

    /* libwebp 的 stride 可能带对齐 padding，这里按行压紧拷一份，Zig 侧就不用管 stride */
    const size_t src_stride = (size_t)cfg.output.u.RGBA.stride;
    const size_t dst_stride = (size_t)ow * 4;
    const size_t total = dst_stride * (size_t)oh;
    unsigned char* out = (unsigned char*)malloc(total);
    if (out != NULL) {
        const unsigned char* src = cfg.output.u.RGBA.rgba;
        int y;
        for (y = 0; y < oh; ++y) {
            memcpy(out + (size_t)y * dst_stride, src + (size_t)y * src_stride, dst_stride);
        }
        *out_w = ow;
        *out_h = oh;
    }
    WebPFreeDecBuffer(&cfg.output);
    return out;
}

void zfly_webp_free(unsigned char* p) {
    free(p);
}
