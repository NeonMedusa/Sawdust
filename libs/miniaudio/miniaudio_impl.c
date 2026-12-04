/* miniaudio 实现单元：只在这一个 .c 里定义 IMPLEMENTATION 宏。
   音频 I/O（WASAPI / ALSA / CoreAudio 等由 miniaudio 自动选择）。

   **Ogg Vorbis 解码**：miniaudio 自己**不带** Vorbis 解码器——它的 `ma_decoder` 只在
   `STB_VORBIS_INCLUDE_STB_VORBIS_H` 这个宏被定义时才编进 Vorbis 后端。所以这里以
   **header-only** 方式包含 stb_vorbis（只要声明，避免它的实现段那批短宏污染 windows.h
   等系统头），实现放在单独的 `libs/stb/stb_vorbis_impl.c`（公有领域）。

   注：`.opus` 仍然**不支持**（要 libopus，不是单头文件能解决）——
   `filedialog.audio_filter` 与 `main.isAudioPath` 都已把它摘掉。 */
#define MINIAUDIO_IMPLEMENTATION
#define STB_VORBIS_HEADER_ONLY
#include "stb_vorbis.c"
#undef STB_VORBIS_HEADER_ONLY
#include "miniaudio.h"
