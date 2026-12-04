# src/testdata —— 回归夹具（**别随手删**）

为什么这些**二进制**要进仓库：Vorbis / MP3 都需要**编码器**才能生成，而我们只 vendored 了
**解码器**（stb_vorbis / miniaudio 的 dr_mp3）——测试里造不出来（WAV 夹具相反：全是测试现造的）。
所以这里放的是"能代表真实世界的极小样本"：测试用 `@embedFile` 把它们编进测试二进制
（**不依赖工作目录、不依赖文件是否存在**），写进 `tmp/` 再走真实的探测/解码路径。

| 文件 | 内容 | 大小 | 用在 |
|---|---|---|---|
| `tiny_vorbis.ogg` | Ogg Vorbis，1 s / 440 Hz / 单声道 / **8 kHz** / `-q:a 0` | 3.3 KB | `audio_import: Ogg Vorbis 能探测到时长` |
| `tiny_vbr.mp3` | MP3 **VBR（带 Xing）**，1 s / 440 Hz / 单声道 / **44.1 kHz** / `-q:a 0` | 10 KB | `audio_import: 头声明长度 > 实际长度时仍能导入` |

## 它们各守什么（删了会怎样）

### `tiny_vorbis.ogg` → 守"构建配置里 Vorbis 后端还在"

- **没有测试的症状**：编译通过、全部测试绿、程序正常启动，但 `.ogg` 拖进来导入失败，
  而文件对话框 / `main.isAudioPath` 仍然写着支持 ogg——**静默丢功能**。
- 会踩坏的动作：升 miniaudio、改 `libs/miniaudio/miniaudio_impl.c`、动 `build.zig` 的 C 源列表、
  把 `libs/stb/stb_vorbis_impl.c` 当"死代码"删掉（miniaudio 头里明明写着支持 Ogg，
  看着就像多余的——`MA_HAS_VORBIS` 只在 `#ifdef STB_VORBIS_INCLUDE_STB_VORBIS_H` 里才生效）。
- 失败时怎么查：
  1. `build.zig` 里还有没有 `libs/stb/stb_vorbis_impl.c` 这个 C 源；
  2. `libs/miniaudio/miniaudio_impl.c` 是否还 `#define STB_VORBIS_INCLUDE_STB_VORBIS_H`；
  3. `audio_import.probeFile` 的 `total == 0` 分支是否还在调 `oggFrames()`
     （miniaudio 的 `ma_decoder_get_length_in_pcm_frames` 对 Vorbis **恒返回 0**）。
- **另外**：`docs/pitfalls.md`「引擎帧 vs 采样帧」用这个文件当**复现素材**——
  8 kHz 才会让"片段只响 1/6"现形（44.1 kHz 的 mp3 只短 8%，藏得住）。

### `tiny_vbr.mp3` → 守"读到末尾（`MA_AT_END`）不算解码失败"

- VBR 的 Xing/Info 帧数只是**估计值**，实际数据常常比它短；测试会**在内存里把 Xing 帧数 +1000**
  再存一份假的，两个文件都必须能解出来（改过的那个不能因为"声明长"就凭空补数据）。
- 会踩坏的动作：重构 `decodeInto` 的错误处理（`rc != MA_SUCCESS → .decode_failed` 看起来很"干净"）、
  升 miniaudio、换解码器。
- **没有测试的症状**：只有**部分** VBR 文件导入报"解码失败或内存不足"——当初就是用户的一首
  Michael Jackson 报出来的，别人一辈子碰不到。

## 失效时会不会只是"一条测试变红、看不出为什么"？

不会——两条测试都在失败路径上打印**诊断**（`testdataHint()`），直接列出排查步骤。
已实测过：把 `libs/miniaudio/miniaudio_impl.c` 里的 `STB_VORBIS_HEADER_ONLY` 那三行注掉
（= 模拟“把 stb_vorbis 当死代码删了”），结果是——

```
549 pass, 6 skip, 1 fail（恰好只有 Ogg 那条变红）
[夹具诊断] ogg 夹具探测失败（本测试守的是“构建配置里 Vorbis 后端还在”）
  - `build.zig` 里还有 `libs/stb/stb_vorbis_impl.c` 这个 C 源吗？
  - `libs/miniaudio/miniaudio_impl.c` 是否还 #define STB_VORBIS_INCLUDE_STB_VORBIS_H？
  - `probeFile` 的 `total == 0` 分支是否还在调 `oggFrames()`？
```

## 重新生成（只在确实要换夹具时）

```sh
# ogg：1 s / 440 Hz / 单声道 / 8 kHz
ffmpeg -f lavfi -i "sine=frequency=440:duration=1" -ar 8000 -ac 1 -c:a libvorbis -q:a 0 tiny_vorbis.ogg

# mp3：1 s / 440 Hz / 单声道 / 44.1 kHz，**必须是 VBR（带 Xing）**——
# 用固定码率（-b:a 128k）不会写 Xing 帧数，测试的前置断言（flags & 1）会失败
ffmpeg -f lavfi -i "sine=frequency=440:duration=1" -ar 44100 -ac 1 -c:a libmp3lame -q:a 0 tiny_vbr.mp3
```

保持**极小**（几 KB）。哪天涨到几百 KB，就该重新想想这条测试是不是放错了地方。

## 删除判据（别凭"已经实测过了"删）

只有这三种情况值得动：

1. **不再用 miniaudio 解 Ogg/MP3**（换后端）→ 夹具要**换**，不是删：新后端同样需要等价样本；
2. 夹具开始**变脆**：每次库升级都要重新生成 / 开始依赖设备或网络 / 跑得明显变慢；
3. 仓库立下"测试不碰第三方解码器"的硬规矩——目前显然不成立（连 VST3 夹具 DLL 都留着）。

反过来，"功能我已经实测可用了"**不是**删除理由：这两条测试守的是**静默失效**
（编译通过、测试全绿、功能没了），触发事件是依赖升级和"清理死代码"，
恰恰是"今天实测过"帮不上忙的那类改动。
