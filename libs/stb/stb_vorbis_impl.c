/* stb_vorbis 实现单元（公有领域）+ 一个给宿主用的“瞬时取时长”小接口。
 *
 * 为什么**单独一个 TU**（而不是直接 include 进 `miniaudio_impl.c`）：
 * stb_vorbis 的实现段定义了一批短宏（`TRUE`/`FALSE`/`MALLOC`/`FREE`…），
 * 直接塞进 miniaudio 的 TU 会把后者的系统头（Windows 的 `winnt.h` 等）污染掉
 * ——实测报 `expected member name or ';' after declaration specifiers`。
 *
 * miniaudio 那边只需要**声明**（它用 `STB_VORBIS_INCLUDE_STB_VORBIS_H` 作为开关，
 * 见 `libs/miniaudio/miniaudio_impl.c`），实现由本文件提供。
 *
 * `sawdust_ogg_frames_*`：miniaudio 的 `ma_decoder_get_length_in_pcm_frames` 对
 * **Vorbis 恒返回 0**（stb_vorbis 在 push 模式下拿不到总长，miniaudio 文档明写）。
 * 而 `stb_vorbis_stream_length_in_samples()` 会读**末页**直接给出总帧数（瞬时，不解码），
 * 所以 `probeFile` 在 total == 0 时转调这里。
 *
 * 路径宽度：Windows 是 UTF-16（`wchar_t` 2 字节），POSIX 是 UTF-32 → 两个入口，
 * Zig 侧按平台选（与 `src/audio_import.zig` 的 `WideChar` 一致）。 */
#include "stb_vorbis.c"
#include <stdio.h>

/* 打开 + 取总帧数（失败 → -1）；两种路径宽度共用 */
static long long sawdust_ogg_frames_from(FILE *f)
{
    if (!f) return -1;
    int err = 0;
    stb_vorbis *v = stb_vorbis_open_file(f, /*fclose_on_close=*/0, &err, NULL);
    if (!v) return -1;
    unsigned int n = stb_vorbis_stream_length_in_samples(v);
    stb_vorbis_close(v);
    return (long long)n;
}

#ifdef _WIN32
#include <wchar.h>
long long sawdust_ogg_frames_u16(const unsigned short *path)
{
    if (!path) return -1;
    FILE *f = _wfopen((const wchar_t *)path, L"rb");
    if (!f) return -1;
    long long n = sawdust_ogg_frames_from(f);
    fclose(f);
    return n;
}
#else
long long sawdust_ogg_frames_u32(const unsigned int *path)
{
    if (!path) return -1;
    FILE *f = fopen((const char *)path, "rb");
    if (!f) return -1;
    long long n = sawdust_ogg_frames_from(f);
    fclose(f);
    return n;
}
#endif
