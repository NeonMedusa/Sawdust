# Sawdust 开发踩坑记录

> 面向 AI/开发者：这些都是**真实踩过**的坑（有的一次就中，有的反复中）。
> 改代码前扫一眼，能省几轮调试。

## Zig 0.16 的 API 变更

### `build.zig`：编译选项挂在 **Module** 上，不在 `Compile` 上

```zig
// ✗ Zig 0.16 里不存在（会报 no field or member function named 'addIncludePath'）
exe.addIncludePath(...);
exe.linkSystemLibrary("user32");
exe.linkLibC();

// ✓ 正确写法
exe.root_module.addIncludePath(b.path("libs/stb"));
exe.root_module.addCSourceFile(.{ .file = ..., .flags = &.{"-std=c99"} });
exe.root_module.linkSystemLibrary("user32", .{});
exe.root_module.link_libc = true;   // 注意是字段赋值，不是函数调用
```

### `build.zig.zon`：新建包必须用 Zig 给出的 fingerprint

```
error: invalid fingerprint: 0x1a2b3c4d5e6f7a8b; if this is a new or forked package,
use this value: 0xb20f998bcb46ed2a
```
直接抄报错里给的值。

### `std.mem.trimRight` 不存在 → 用 `trimEnd`

（`trimLeft` 同理应为 `trimStart`）

### `@max`/`@min` 会**窄化结果类型**；`@abs` 返回无符号

两个都属“看起来无害、编译报错莫名其妙”的类型陷阱：

```zig
const r_in: i32 = 7;
const r = @max(2, r_in);       // ✗ r 的类型是 u3（按操作数范围推导）
var dy: i32 = -r + 1;          // error: negation of type 'u31'
const r: i32 = @max(2, r_in);  // ✓ 显式标注目标类型

var dy: i32 = -3;
const a = @abs(dy);            // ✗ a 的类型是 u32
const a: i32 = @intCast(@abs(dy)); // ✓ 或先转再算
```
**教训**：`@max`/`@min`/`@abs` 的结果类型由**操作数范围**推导（不是
“与操作数同类型”）——与 `i32` 变量混算前一律显式标类型。

### `@intFromFloat` 是**向零截断**——负值四舍五入不能用 `+ 0.5`

```zig
// ✗ 只对非负数是四舍五入；负数向零截断：
//   -5.0 + 0.5 = -4.5 → 截成 -4（差 1）
const pw: i32 = @intFromFloat(v + 0.5);

// ✓ 用 @round（远离零取整）：-4.5 → -5
const pw: i32 = @intFromFloat(@round(v));
```

**实测症状**：某推子（-5..5）拉到 -5，松手后显示 **-4**——每帧从存储
重读，负值读回总是 +1；拖动中因位移持续写回 -5 而“看不出问题”。
**教训**：任何“f32 存值 → 每帧读回 `i32` 喂控件”的模式，取整必须用
`@round`（本项目已封装 `Ui.roundF`）——`+ 0.5` 的写法只适用于确定
非负的值域（0..100 的百分比等）。

## Win32 互操作

### `Sleep` 的精度陷阱：默认粒度 ≈ 15.6ms，会把帧率腰斩

症状：主循环写 `sleep(16ms)`（名义 60fps），实际**只有 ~35fps**，UI 不流畅、操作滞后。

根因：Windows 默认计时器粒度 ≈ 15.6ms——`Sleep(16)` 会被系统“向上取整”
到下一个节拍，实测睡成 **~26ms**（有时 31ms）。

```zig
// ✗ 依赖默认精度：sleep(8ms) 实测 ~15.6ms、sleep(16ms) 实测 ~26ms
std.Io.sleep(io, .fromMilliseconds(16), .awake) catch {};

// ✓ ① 提高系统计时器精度（init 一次；deinit 配对恢复）
_ = timeBeginPeriod(1);   // winmm；实测 sleep(8.33ms) → 8.9ms
// ✓ ② 帧预算：睡“帧开始 + 预算 - 已耗时”，而非固定尾部睡眠
const frame_budget_ns: i64 = 8_333_333; // 120fps
while (true) {
    const t0 = nowNs();
    defer {
        const remain = frame_budget_ns - (nowNs() - t0);
        if (remain > 0) std.Io.sleep(io, .fromNanoseconds(remain), .awake) catch {};
    }
    // ... 本帧工作 ...
}
```

**为什么不能只用固定尾部睡眠**：帧时长 = 渲染耗时 + 睡眠时长（两者叠加）——
渲染变重（大工程、多浮动窗口）时帧率随内容浮动；帧预算则是“睡剩余部分”，
总帧时长恒定（渲染耗时被扣掉）。

**实测数据**（本机，Debug 构建）：
| 写法 | 平均帧时长 | 有效帧率 |
|---|---|---|
| 尾部 `sleep(16ms)`（修复前） | 28239us | **35.4 fps** |
| `timeBeginPeriod(1)` + 帧预算 8.33ms | 8785us | **113.8 fps** |

**连带坑：按帧计数的时长逻辑**。帧率可变后，“N 帧 ≈ M 秒”的换算全错
（如 toast 180 帧：60fps ≈ 3s → 120fps 变 1.5s）。修法：改用**时间**（纳秒），
每帧传实际流逝时间递减：`tickToast(dt_ns)`。

### `CreateDIBSection` 的内存**不能用 allocator.free**

```zig
// ✗ 段错误（非法释放）
self.allocator.free(self.fb.pixels);

// ✓ 那块内存属于 GDI，由 DeleteObject(hbitmap) 释放
_ = DeleteObject(@ptrCast(hbitmap));
```
**症状**：程序退出时 `Segmentation fault at address 0x...`（exit code 3）。

### `init` 不要"按值返回 + 内部取址"

```zig
// ✗ 危险：WndProc 里存的 &self 在返回值拷贝后悬垂 → 段错误
pub fn init(...) !WindowsWindow {
    var self = WindowsWindow{...};
    _ = SetWindowLongPtrW(hwnd, GWLP_USERDATA, @intFromPtr(&self));  // ← 悬垂
    return self;
}
var win = try Window.init(...);

// ✓ out-param 风格（地址稳定）
pub fn init(self: *WindowsWindow, ...) !void {
    self.* = WindowsWindow{...};
    _ = SetWindowLongPtrW(hwnd, GWLP_USERDATA, @intFromPtr(self));
}
var win: Window = undefined;
try win.init(...);
```

### 消息参数（`lparam`/`wparam`）需要显式窄化

`lparam: isize` 里打包的鼠标坐标（低/高 16 位）**必须显式转换**，否则编译报
`signed 64-bit int cannot represent all possible signed 64-bit values`：

```zig
fn lowWordSigned(v: u32) i32 {
    const w: u16 = @truncate(v);
    return @as(i16, @bitCast(w));
}
const lp: u32 = @bitCast(@as(i32, @truncate(lparam)));
```

### 窗口标题含中文要转 UTF-16

`CreateWindowExW` 接收宽字符，用 `std.unicode.utf8ToUtf16Le` 转换后传指针。

### 系统光标常量（`IDC_*`）是**奇数地址**，不能当 `[*:0]const u16`

```zig
// ✗ 编译报错：pointer type '[*:0]const u16' requires aligned address
const IDC_SIZENS: [*:0]const u16 = @ptrFromInt(32645); // 奇数！
LoadCursorW(null, IDC_SIZENS);

// ✓ 用 ?*anyopaque（对齐 1），LoadCursorW 的参数也改成 ?*anyopaque
const IDC_SIZENS: ?*anyopaque = @ptrFromInt(32645);
```

### 鼠标“冻结”拖动（拖推子但光标不动）：`SetCursorPos` 拉回 + 死区

改行高/缩放的推子要求**光标原地不动**（不跟随移动）：

```zig
// 每收到 WM_MOUSEMOVE（且已捕获）：
// 1) 超出死区才累积位移（否则 SetCursorPos 触发的回调会无限循环）
// 2) 拉回锚点：SetCursorPos(anchor_screen)
if (dx > mouse_deadzone or dx < -mouse_deadzone or ...) {
    s.frozen_dy += dy;
    _ = SetCursorPos(s.anchor_screen.x, s.anchor_screen.y);
}
```
- 必须配 `SetCapture`（否则快速拖出窗口丢事件、冻结失效）；
- 隐藏光标：`CreateCursor` 造 1×1 全透明 AND 掩码（`0xFF`）+ `SetCursor`；
- **`WM_SETCURSOR` 必须重设光标句柄**（返回 1），否则系统在移动时改回类默认箭头。

### 中文输入法（IME）：Unicode 窗口下**只需处理 WM_CHAR**

自绘文本输入（重命名等）接中文输入的最简方案：

- **不要**处理 `WM_IME_COMPOSITION`/`GCS_RESULTSTR`——那是 IME-aware
  （自己渲染组合窗）的路线；普通窗口让系统 IME 自己显示组合窗/候选窗
  即可（未处理时系统默认处理）；
- **IME 上屏字符经 `WM_CHAR` 到达**：对 Unicode 窗口，`WM_IME_CHAR`
  与 `WM_CHAR` 完全相同（MSDN 原话）；已上屏的汉字就是一条条 WM_CHAR
  （wParam = UTF-16 code unit）；
- **emoji/特殊符号过滤**：BMP 外字符以**代理对**（两个 WM_CHAR：
  D800-DBFF + DC00-DFFF）到达——丢弃 0xD800-0xDFFF 区间的 code unit
  即可完全排除 emoji；
- 别忘 `ch != 127`（DEL 是控制字符但 ≥ 32，会漏网）。

```zig
WM_CHAR => {
    const ch: u21 = @intCast(wparam & 0xffff);
    if (ch >= 32 and ch != 127 and (ch < 0xD800 or ch > 0xDFFF)) {
        s.pushEvent(.{ .char = ch });
    }
    return 0;
},
```

**教训**：中文输入不必上 `ImmGetContext`/`ImmGetCompositionString`
那套；先查 MSDN 确认“IME 结果怎么到达窗口”，能省一整层自绘组合窗。

### 禁止用 PowerShell 的 Get-Content/Set-Content 改源码！

**实测事故**：用 `Get-Content -Raw` + `.Replace(...)` + `Set-Content` 做
文本替换（想省事改一个小 assert）——整套 UTF-8 中文注释被按 GBK 解码
再写回：大量汉字变 `?`、**换行被吞**，文件彻底损坏（只能 git checkout
恢复后重做全部未提交修改）。

- PowerShell 5.1 的 `Get-Content/Set-Content` 默认用 ANSI（本机 GBK）
  编码，读写 UTF-8 源码必损坏；事故现场是 `powershell -File xxx.ps1`
  （显式调 5.1 子进程）；
- **正确做法**：用编辑器的文本替换（如 edit 工具/IDE），从不整体读写；
- 单文件小改动也不要用 PowerShell——省一分钟，赔一小时。
- （补充：外层 bash 工具本身跑的是 **pwsh 7**（默认 UTF-8 无 BOM）——
  `pwsh` 下的 Get/Set-Content 不会 GBK 乱码；但为一致性，改源码仍统一用
  edit 工具，Append/脚本生成文件仅限 tmp/ 辅助物。）

## 立即式 UI

### 控件 id 步长必须 = 每行控件数（否则跨行撞车）

症状：拖某行的第三个控件，**下一行**的同类控件跟着动（实测：合成器
“功率”推子拖到下一振荡器的“合奏”）。

根因：每行有 3 个控件，但 id 用了步长 2：

```zig
// ✗ oi=0 的三个控件 = 5400/5401/5402；oi=1 的合奏也 = 5402 → 撞车
//   （dragNumber 的 active_id 全局唯一，撞 id 就“串场”）
uni:   5400 + oi * 2
detune: 5401 + oi * 2
power: 5402 + oi * 2   // ← 与下一行 unison 同号

// ✓ 步长 = 每行控件数（3）
uni:   5400 + oi * 3
detune: 5401 + oi * 3
power: 5402 + oi * 3
```

**教训**：`active_id` 是**全应用唯一**的——加控件时先数“每行几个”，
再定步长；**必须查 `ui.zig` 的号段分配表**（不要随手写字面量）。本项目已**四次**撞 id：
调音台 7160 与钢琴卷帘 7100；合成器 5402 与下一行合奏；调音台声像 7200 与钢琴卷帘 PAT 标尺 7200
（点声像旋钮会**跳播放游标**）；**v4 弯音行程控件 5300 与振荡器音量旋钮 5300+oi**。

最后一次的后果最隐蔽：按下时 `dragNumberEx` 设了 `active_id=5300` + `mouse_capture=true`，
而**旋钮的释放路径只清 `active_id`、不清 `mouse_capture`**（旋钮本来不走接收制）→ 下一帧旋钮
先把 `active_id` 抢清，弯音控件自己的清理分支再也进不去 → **`mouse_capture` 永久为真**
→ 主循环每帧隐藏光标 → **鼠标光标长期不可见**。

**防发**：
1. 分配表维护在 `ui.zig` 的 `active_id` 注释；每个窗口尽量用**常量基段** + “段不重叠”单测
   （`view_mixer.zig` 已有）；
2. 新控件用**具名常量** + 编译期断言避开已用区间（`view_synth.id_bend_range` 的 `comptime assert`）；
3. 主循环兜底（**必须在帧末**）：`if (!ui.mouse_down) ui.mouse_capture = false;`——
   捕获必须伴随按住，任何控件的清理遗漏都不会再让光标卡死；
   放帧首会让松手帧 `frozen_dy` 变 0 → 所有拖拽控件“松手回退”（见下一节事故）。

### 浮动窗口里的控件必须用 `util.hitUI`（裸 `inRect` = 菜单点击穿透）

**症状**：在 VST 参数行右键 → `恢复默认值`，**每点一次就新建并链接一条曲线**。

**根因**：自动化链接窗口的「+ 新曲线并链接」按钮用的是裸 `util.inRect(ui.mouse_x, …)`
——它**不尊重 `ui.input_blocked`**。菜单展开时 main 确实声明了全屏模态层、
`menuIsOpen()` 也把 `vst_auto.menu_open` 计入，但那个按钮压根不看这个标志，
于是“菜单项 + 下方按钮”**同帧都收到这一下点击**。

**规则**：
- 窗口/视图内部的**普通控件**（按钮/行/拖条/标题拖拽/滑块）→ `util.hitUI`（含屏蔽判断）；
- **菜单自己**的项与“点外面关闭”仍用裸 `util.inRect`——它们就是最上层，
  用 `hitUI` 反而会让菜单在自身模态层下失效；
- 新增菜单记得加进 `App.menuIsOpen()`（漏一项 = 整类穿透，
  已有回归测试 `app: menuIsOpen——每种菜单都必须计入`）；下拉菜单也算（`auto_win.pick_open`）。

### 参数表控件 id：每行 stride ≥ 2 + 分段/宿主百万级间距

旧写法“每行隔 1 个号、行内偏移 `+5000`/`+5500`”在**参数超过 ~500** 时必然跨行撞
（插件参数上千甚至上万很常见）；同理，浮窗 / 乐器面板 / 效果器面板三个宿主的基段
若只相差几千，参数上万时也会撞。

**现行（`view_vst_auto.zig`）**：

```zig
const row_stride = 2;                 // 拖动 = row_id，按钮 = row_id + 1
const sec_stride = 1_000_000;         // MIDI / 已链接 / 最近 / 全部 四段
id_base_float / id_base_synth_panel / id_base_fx_panel = 1e9 / 2e9 / 3e9
```

“最近改动”的 id 用**行序号**而不是参数下标（参数下标可能上万，会把 id 挤出本段）。

### 插件窗口抢键盘焦点 → 输入框打不了字（系统“嘟”一声）/ 快捷键失效

**症状**：把乐器换成 VSTi（如 Vital）后，点自动化参数表的搜索框 / 重命名输入框，
**敲键盘没反应**，Windows 发出“无效按键”提示音；必须先点一下主窗口外面再点回来才能输入。

**根因**：键盘只在**主窗口的消息循环**里处理（`WM_KEYDOWN`/`WM_CHAR`）。
- Windows：插件编辑器是**嵌进面板的 `WS_CHILD` 子窗口**，它首次显示时 `SetFocus(自己)`
  （`vst_host.syncEditorRect`）→ 之后的按键全进了插件窗口；
- Linux：插件 UI 是**独立顶层窗口**，点过它之后 X 焦点在那边（同理）。

**修法**：**文本输入框刚打开的那一刻**把焦点抢回主窗口（边沿触发，不是每帧）：

```zig
// main 主循环
if (app.text_input.active and !prev_text_input_active) win.focusMain();
prev_text_input_active = app.text_input.active;
// win.focusMain(): Windows = SetFocus(main_hwnd)；X11 = XSetInputFocus(dpy, win, RevertToParent)
```

副作用：插件编辑器里的输入框在自己被点击时会重新拿到焦点（Windows 点子窗口即聚焦），不受影响。

**同一根因的第二个症状（快捷键也失效）**：编辑器开着时，Ctrl+C / Ctrl+V / Ctrl+S 这些
**不依赖文本输入框的快捷键也全部没反应**——它们同样只在主窗口的 `WM_KEYDOWN` 里识别。
上面那个“输入框打开时才抢”的边沿触发拦不住它：用户只是**用鼠标改音符**，没开输入框。

**通用修法（窗口层，与 VST 无关）**：**鼠标按到主窗口上就把焦点抢回来**。

```zig
// window.zig（Win32）：WM_LBUTTONDOWN / WM_RBUTTONDOWN / WM_MBUTTONDOWN / WM_LBUTTONDBLCLK
fn grabFocusOnClick(hwnd: ?*anyopaque) void {
    if (hwnd == null) return;
    if (GetFocus() == hwnd) return;   // 常态（99% 的点击）：不调系统
    _ = SetFocus(hwnd);
}
// window_x11.zig：ButtonPress（滚轮 4–7 除外）→ self.focusMain()
```

为什么必须手动做（两个容易漏的点）：
1. **主窗口是自绘的**：鼠标按下消息被我们吃掉（`return 0`，不走 `DefWindowProc`），
   而 `DefWindowProc(WM_LBUTTONDOWN)` 正是系统“点窗口 = 拿焦点”的实现；
2. 更关键：**主窗口已经是活动窗口时，再点它自己的客户区不会触发激活**（不会有
   `WM_MOUSEACTIVATE`），于是焦点可以**永久**留在嵌入式插件子窗口上——以前只有
   “关插件 / 点外面再点回来 / 开文本输入框”三条路能把焦点弄回来。

双击也要抢：第二下系统发的是 `WM_LBUTTONDBLCLK`（**不再发** `WM_LBUTTONDOWN`）。
滚轮**不**抢（与 Windows 标准行为一致，也避免滚一下就把插件里的焦点弄丢）。

**实测**（2026-11，Win11 + 用户自己的 VSTi）：编辑器开着 —— 不动它、直接鼠标改音符，
Ctrl+C/V 立即生效；插件界面里的自身控件/文本框照旧正常。

### 面板标题栏右侧的按钮 → 窄窗口时“看不见按钮 + 标题栏拖不动”

**症状**：VST 乐器/效果面板跟着插件尺寸走；插件 UI 很窄时（实测 SFLT ≈130px 宽），
标题栏右侧的 `自动化 / 预设 / 保存为…` **全部不显示**，而且**标题栏右半截拖不动窗口**
（左半截能拖）。宽插件（如 Vital）没这个现象。

**根因（两个独立问题，当时同时存在）**：
1. **判据太苛刻**：每个面板写死一套
   `save_w=62 / menu_w=58 / auto_w=58` + `if (bx0 > x + 180) 才画` → 实际只要 ~190px
   就装得下，却要求面板 `ww > 398`；
2. **拖动死区**：`windowChrome(..., title_right_pad = 160/216/170)` 把标题栏右侧那段**无条件**
   排除在拖动命中之外。按钮没画出来时，那 160px 就成了“既无按钮、也不能拖”的死区
   （面板 `ww < 160` 时更是整条标题栏都拖不动）。

**修法**：
- **把 `▾` 菜单状态计入 `App.menuIsOpen()`**（关键！）。main 在帧首据此声明一个
  **全屏模态层**（`prio = 900, modal = true`）→ 所有更低层（主界面 + 所有浮动窗口）的
  `input_blocked` 自动为 true。漏这一项 = **菜单项点击穿透到它身后的音符/片段/旋钮**
  （实测 bug；VST 面板看似没事，只因插件子窗口被 `overlay_rects` 单独禁用了）。
- 菜单本身用**裸 `inRect`** 命中（`menuPanel`），不受 `input_blocked` 影响，所以它自己始终点得到；
- Esc 键链里也要加一项（先收“最轻的弹层”）；
- `windowChrome` 的拖动命中改成**只排除关闭键 26px**（`title_right_pad` 仅用于**标题文本裁剪**）。
  右侧控件按下时自己会 `ui.active_id = 0`（所有面板都这么写）→ 不需要排他，也不会有死区；
- 三个面板（乐器 / 效果 / 鼓组）共用 `view_util.planChrome`（可单测的纯几何 `planChromeGeom`）：
  宽度**字体实测**，`ww ≥ 关闭区 + 按钮条 + 标题想占的宽(封顶 40) + slack` 就摆三个按钮，
  否则**折叠成一个 `▾`**（紧贴 ✕ 左侧，**永远显示**，宁可盖住标题文本）；点 `▾` 用 `menuPanel`
  出同一组动作。菜单会 `noteOverlayRect` → 插件子窗口被裁掉/禁用 → **点击不穿透**；
- 实测确认后门槛定为**严格按实测宽度**：面板 ≥ `26(关闭区) + 按钮条(≈184) + 40(标题保底)` ≈ **250px**
  就摆三个按钮，否则折叠成一个 `▾`（不再有“故意多算”的调试偏置）；
- ⚠️ `▾` 是**左键**打开的，所以开菜单那一帧必须传 `just_opened = true`（用 `.button` 锚）。
  `menuPanel` 的“点外部关闭”判的是同一个 `ui.mouse_pressed`——不传就是
  **“弹出后立刻消失”**（实测）。右键打开的菜单天然没这问题，所以这处很容易漏。

### 拖拽控件“松手就回退”（真因：捕获在帧首被清 → `frozen_dy` 变 0）

**症状**：参数表里拖任意行（VST 参数 / 乐器音量·声像·音高都算）、以及 BPM/拍号等拖拽数字控件，
**拖的时候值对、插件 UI 也跟着变，一松手就回退到按下时的起始值**。

**真因**：`window.frozenDeltaY()` 的语义是“**未冻结时恒为 0**”。当时为了防“捕获泄漏 → 光标卡死”，
在 main 的**帧首**加了兜底：

```zig
// ✗ 帧首：松手那一帧 mouse_down 已经是 false → 捕获被清 → frozen_dy = 0
if (!ui.mouse_down) ui.mouse_capture = false;
if (ui.mouse_capture) { win.beginMouseCapture(); … } else win.endMouseCapture();
```

拖拽内核（`dragNormV` / `dragNumberEx` / `zoomSquareState` / `dragNumberBpm`）在
`active_id == id` 时会算“总位移 = `frozen_dy - 基点`” → 松手帧拿到 0 → **算出起点值并写回**。

**修法**：兜底挪到**帧末**（`ui.endFrame()` 之后）：

```zig
ui.endFrame();
if (!ui.mouse_down) ui.mouse_capture = false;   // 帧末兜底：既防光标卡死，又保住松手帧的 frozen_dy
```

回归锁：`ui: 拖拽松手帧不得把值拉回起点（dragNormV/zoom 系列共同契约）`。

> 排查过程中顺带修的两个真问题（保留）：
> 1. `render()` 里**同一参数一段内多条消息要合并成一个队列**（很多插件只认第一个），
>    `pend` 环满时**覆盖最后一条**而不是丢新值；
> 2. 参数表读数用 `paramTextValue(我们缓存的值)` 格式化，别只依赖插件当前值。
> 另：曾以为“音高别名身份不匹配”是元凶——它不是，但确实是个隐患，已用
> `migratePitchAliasBindings` 归一（`.vst_param{弯音参数}` → `.pitch_bend`）。

### 快照发布：存“值” = 地址复用 → 音频线程撕裂读（**直接崩进程**）

**症状**：编辑/撤销自动化曲线时偶尔崩在音频回调里——
`snapshot.zig: gatherRaw` → `index out of bounds: index 3366, len 0`，
而 `start_idx` 本不该为空（刚建过的快照）。

**根因**：`snap_slots` 当时存的是 **`Snapshot` 值**，发布给音频的指针是
`&snap_slots[slot]`。连续两次重建（UI 两帧 = 16ms）时，第二次会把**新结构体写回同一地址**；
而音频一个 block 最长 ~85ms，正好能隔在一半——读到“新 `by_start` + 旧 `start_idx`”
的**撕裂状态**（撕裂读不是 UAF，退役 30 帧的保护根本盖不住它）。

**修法**：快照**堆分配**，发布的指针因此永不复用；退役 30 帧后 `deinit + destroy`：

```zig
snap_slots: [2]?*snapshot.Snapshot,
const box = try allocator.create(snapshot.Snapshot);
box.* = built;              // 新地址；旧的那份还在 retired 里活着
```

**双重保险**：`gatherRaw` 开头校验桶/索引池尺寸，不一致就 `return null`
（丢这一段的事件、下次换代重发）——**音频线程永远不能 panic**。

回归锁：`app: 快照连续重建——发布地址不复用`（连建两次 → 旧指针内容不变、新旧都能求值、
30 帧后 retired 清空）。

### `Ui` 上下文必须**跨帧复用**（否则控件"没反应"）
```zig
// ✗ 每帧新建 → active_id / drag_anchor 归零 → 推子"拉不动"
while (...) {
    var ui = Ui.init(...);
}

// ✓ 循环外创建，每帧只更新变化的部分
var ui = Ui.init(...);
while (...) {
    ui.renderer = Renderer.init(&win.fb);   // 帧缓冲可能因 resize 变化
    ui.mouse_x = ...; ui.mouse_down = ...;
    ui.beginFrame(); drawApp(&ui, ...); ui.endFrame();
}
```

### 输入状态也要跨帧保持（鼠标不动时**没有事件**）

```zig
// ✗ 每帧重置 → 鼠标静止时坐标归零 → hover 失效、拖动中断
while (...) {
    var input = InputState{};
    for (events) |ev| { ... }
}

// ✓ 循环外保持；每帧只清"瞬时"标记（pressed/released/wheel）
var input = InputState{};
while (...) {
    input.mouse_pressed = false;
    input.mouse_released = false;
    input.wheel = 0;
    for (events) |ev| { ... }
}
```

### 绘制顺序 = 层叠顺序（覆盖层必须画在被覆盖内容之后）

立即式 UI 里没有 z-order，**后画的盖先画的**。同类 bug 已出现三次：

1. 片段底边描边被行分隔线盖住（`hline` 排在片段之后绘制）；
2. 浮动窗口“点击穿透”（输入分层同理——底层面板先绘制先响应）；
3. 播放游标的竖线被轨道行背景盖住（游标画在轨道行**之前**）。

```zig
// ✗ 游标先画 → 后面的轨道行 fillRect 把竖线盖掉
util.drawCursor(...);
for (轨道行) |row| renderer.fillRect(row_bg);

// ✓ 内容先画、覆盖层最后（游标/描边/浮动 UI 都是“覆盖层”）
for (轨道行) |row| renderer.fillRect(row_bg);
util.drawCursor(...);
```
**教训**：写绘制代码时先问“谁在上面”；覆盖层（游标/选中描边/弹窗/浮动窗口）
统一放到函数**末尾**绘制。调试“某条线/某个元素看不见”先查绘制顺序。

**同类变体：描边会把窄元素“吞掉”**——`strokeRect` 的左右边在 `w <= 2` 时重合，
会完全覆盖填充（宽缩到 1px 的音符被灰色描边包成灰线，与网格难以区分）。
规则：**`w <= 2`（或 `h <= 3`）时不描边**，只留填充色。

## C 库集成

### stb_truetype / miniaudio 的 IMPLEMENTATION 宏只能在一个 `.c` 里定义

```c
/* libs/stb/stb_impl.c */
#define STB_TRUETYPE_IMPLEMENTATION
#include "stb_truetype.h"

/* libs/miniaudio/miniaudio_impl.c */
#define MINIAUDIO_IMPLEMENTATION
#include "miniaudio.h"
```
Zig 侧用 `@cImport({ @cInclude("..."); })`，并在 `build.zig` 里
`addIncludePath` + `addCSourceFile`。

### 测试不要用"假指针"绕过依赖

```zig
// ✗ 会段错误：button() 内部会调用 font.measure() 读字体数据
const fake_font: *Font = @ptrFromInt(@alignOf(Font));

// ✓ 要么构造真字体（需 TTF 文件），要么只测不依赖该组件的路径
```
**教训**：拖动逻辑的单测不需要字体（`slider` 不读 font），**别为了"能编译"塞假指针**。

## UI 逻辑与交互

### 手写“内容高度公式”与实际绘制漂移 → 滚动到不了底

症状：自动化参数表里「最近改动」一变长，「全部参数」被推下去之后，
滚轮滚到底**还差一两条**看不见（用户实测报告）。

机制：滚动界靠**手工维护的内容高度公式**估高，而绘制是**另一段独立代码**——
公式漏算了外层「插件参数」组头的 `sect_h`、MIDI 段折叠/缺失时口径不一致，
只靠一个 `+8` 魔数补偿。两处必然漂移：改布局时没人记得同步公式。

```zig
// ✗ 公式与绘制双份维护：组头/折叠/占位行的口径永远追不上
const vst_h = (sect_h + @max(n_linked, 1) * row_h) + …;
const scroll_max = content_h - list_h;

// ✓ 让绘制循环**自己量出真实高度**，下一帧的滚动界跟实测走
const measured_h = if (t.drawn_h > 0) t.drawn_h else (1 << 30); // 首帧先假设长
const scroll_max = @max(0, measured_h - list_h);
…绘制（视口外**只累计不 break**——break 会把测量截停在视口底）…
t.drawn_h = cy - list_y + t.scroll;   // 画完回填
```

**教训**：凡是“布局公式 + 独立绘制循环”的结构都在等一个漂移 bug。
能**测量**就不要**估算**：绘制循环本身就把高度算出来了（`cy` 的终值），
一帧滞后回填给滚动界即可（内容变化频率是“编辑级”，一帧滞后不可见）。
注意视口剔除只能“跳过绘制”，**不能 break**——否则量出来的高度停在视口底。

### 预览类绘图的“画满 N 个就停”会静默丢内容

症状：播放列表片段预览“只显示单个乐器的音符”（多乐器共用一个大样式时）。

机制：预览循环有 `drawn >= 64 则 break` 的“防卡顿”截断；而音符数组的
顺序是**乐器连续的**（导入/编辑都是逐个乐器追加）——数组靠前的乐器
往往就占满 64 个名额（实测工程：样式 3578 个音符，数组前 64 个**全属
同一个乐器**）→ 其余乐器一个都画不出来。

```zig
// ✗ 静默截断：内容丢失不可见，只有用户能发现“东西没了”
if (drawn >= 64) break; // 预览足够……

// ✓ 全画。循环本就要扫全量数组，每个命中音符只是一次小 fillRect
//（1-8px × 2px，实测 3578 个/帧无感）；真要优化就“同像素列合并”
ui.renderer.fillRect(nx, ny, nw, 2, base);
```

**教训**：渲染层的数量截断 = **静默的正确性损失**（无需报错也无人
察觉，直到用户发现“东西没了”）。除非有实测的硬需求，宁慢勿丢；
优化应选“合并/抽样”这类**不丢语义**的手段。

### 调音台通道编号：全项目统一 **0 起**（含标题显示）

基准（唯一权威：`model.Instrument.mixer` 注释）：`mixer` = 调音台通道
**索引，0 起**；通道 0 = “主通道”，通道 1 = “通道#1”；标尺/机架选择器/
标题一律显示同一编号。

实测 bug：效果器窗口标题的两处（乐器查找 + “CH n”）都误用了 `+ 1`
（把 0 起当 1 起）——打开通道 1（Bass）的 EQ 显示成 **“CH2 · Key”**
（Key 是路由到通道 2 的乐器）；而调音台右区抬头的同一份查找却是对的
——**两处各写一份**导致分叉。

```zig
// ✗ 副本 A（效果器窗口）：把 0 起当 1 起
if (inst.mixer != @as(i32, @intCast(ch)) + 1) continue;
// ✓ 调音台右区（对的那份）——现已提取公用函数防再分叉：
//   model.routedInstrumentNames(insts, ch, buf)
if (inst.mixer != @as(i32, @intCast(ch))) continue;
```

**教训**：同一份数据的多处显示/查找逻辑必须收成**公用函数**（附带
单测钉住基准）；写新显示处先看数据模型注释确认 0/1 起，别凭印象 +1。

### 调音台上下移通道：乐器路由按**通道号**，不跟随通道身份（已修 bug）

- **用户复现**：1 号 = A、2 号 = B，乐器路由到 1 号；把 B 上移与 A 交换后，
  序号变成 1 号 = B、2 号 = A，但乐器**仍走旧通道 A**——不对，它设的是“1 号通道”。
- **根因**：`moveMixerChannel` 交换了两个通道的 `MixerChannel`（名字/推子/效果链），
  然后又**反手把乐器的 `inst.mixer` 也交换**（想“保住路由”）。于是乐器跟着**通道身份**走了。
- **正确语义**：`Instrument.mixer` 是**号（下标）**。交换后号不变，自然改由占住该号的通道处理。
  音频侧本来就是按号查的（`params.instrument_channel[i] = clamp(inst.mixer)` → 按 `ch` 索引
  增益/静音/效果链），所以**只需不重映射**就对了。
- **规则**：单元测试必须同时钉住两件事——① `inst.mixer` 不变；② `mixer_channels_state[号]`
  现在是新占住者的身份（名字/效果链）。只钉①会被“悄悄重建通道”的实现蒙混过关。
  （删除通道是另一回事：删除点是“号位消失”，乐器号仍需要向前补位 —— 见
  `removeMixerChannel`。）

### 帧内“先读后写”：每步缩放都会跳一帧（□ 缩放跳变事故）

```zig
// ✗ drawPlaylist 旧顺序：函数开头捕获 track_h，但缩放块在中间修改它，
//   随后 scroll 已按新行高重算 → 绘制用「旧行高 + 新滚动偏移」
const track_h = app.track_h;          // 读（旧值 44）
ui.zoomSquare(..., &app.track_h);      // 写（→ 43）
app.playlist_scroll = 锚定重算(...);    // 写（新偏移）
// 绘制：track_h=44 + 新偏移 → 每步缩放跳一帧（约 16px）→ 肉眼“上下跳变”

// ✓ 所有读取都在写入之后（捕获局部量放在更新块之后）
const track_h = app.track_h; // 此刻已是本帧最终值
```
**教训**：同一帧内对同一可变状态的**所有读取必须发生在所有写入之后**。
遇到“偶发跳一帧”类闪动，先查“谁在本帧改了这个值、谁又在它之前读了它”。
（同族：splitter“先更新 pos 再绘制”也是这条规则的正面用例。）

### 拖动换算必须用“按下时快照”（时间轴滚动条加速事故）

横向时间轴滚动条：拖动中滑块宽度会变（内容延长 → 滑块变短），
若每帧用“当前滑块宽”重算鼠标→数值映射，拖动会**越拖越快**：

```zig
// ✗ 每帧重算：travel 随拖动变小 → 同样鼠标位移对应越来越大的内容变化
const travel = w - thumbW(content_w.*, ...); // 越来越小
const ns = (desired - x) * max_scroll / travel;

// ✓ 按下时快照，全程用它换算（单调 1:1）
// 在 mouse_pressed 时存 drag_content0 / drag_view_cw0 / drag_start
const travel0s = w - thumbW(self.drag_content0, self.drag_view_cw0, w, min_w);
```
**教训**：任何“拖动改自身的控件”（滚动条、滑块长度会变的控件），
换算基准必须取自**拖动起点**；中途变动的量只能用于绘制，不能用于映射。

### 持久状态必须每帧“贴合真实内容”（行程膨胀事故）

时间轴 `content_w` 是持久值：拖动延长过就一直记着（上限一度高达 756 小节），
后来内容右缘缩回也不会自动收回 → 滑块行程与内容脱钩（"50 小节在滑块半路就过去了"）。

```zig
// ✗ 只设下限：陈旧膨胀永远收不回
if (content_w.* < lo) content_w.* = lo;

// ✓ 每帧双向钳制到 [内容右缘+最小余量, 内容右缘+最大余量]
if (content_w.* < lo) content_w.* = lo;
if (content_w.* > hi) content_w.* = hi;
```
**教训**：凡是“用户可拖大、又应该随内容变化收回”的持久量，
每帧必须按**真实内容重新定界**（而不是只在变小时手动修正）。
同族：滚动位置也必须跟着钳制，否则会滞留在内容之外。

### 快速连点只响一下：`WM_LBUTTONDBLCLK` 吞掉了第二次 `WM_LBUTTONDOWN`

**Windows 行为**：双击时间窗（系统设置，默认 ~500ms）内的第二次按下，
系统**不发** `WM_LBUTTONDOWN`，只发 `WM_LBUTTONDBLCLK`。

```zig
// ✗ 只发双击事件：快速连点的第二下“没有按下” → 琴键不发声
WM_LBUTTONDBLCLK => s.pushEvent(.{ .mouse_double = ... });

// ✓ 双击 = 第二次按下，同时发一条 mouse_down（否则任何“每下都要响应”的交互被吞）
WM_LBUTTONDBLCLK => {
    s.pushEvent(.{ .mouse_down = .{ ..., .button = .left } });
    s.pushEvent(.{ .mouse_double = ... });
},
```
**副作用核对**：双击帧会同时带 `mouse_pressed` + `mouse_double`，
各处双击处理需 early-return（如播放列表片段双击 → openPiano 后 return），
否则单击逻辑会跟着执行（同位置重复操作多为幂等/被重叠检测拦住，但不要依赖运气）。

### 拖动/按住类交互必须用 `mouse_pressed`（否则拖窗口会误触划过的东西）

琴键试听/按钮类“点击”只看 `mouse_pressed`；若用 `mouse_down` 判断：
拖动其它窗口（机架/合成器）时，鼠标滑过琴键就会不断满足条件 → 误发声。

```zig
// ✗ 每帧都成立 → 拖动窗口划过的琴键全被“按响”
if (in_keys and ui.mouse_down) { ... }

// ✓ 只响应按下的那一帧；且需处理“按住滑奏”（active_id 标记本控件）
if (in_keys and ui.mouse_pressed and !over_other_drag) { ui.active_id = 6000; ... }
else if (ui.active_id == 6000) { /* 滑动换音 / 松开释音 */ }
```
**同族**：推子（slider/knob）的正确写法——`hovered and mouse_pressed` 进入拖动、
之后用 `active_id` 延续；与本次修琴键试听是同一模式。

### 菜单开关：打开它的那次点击不能被自己的“点外部关闭”吃掉

```zig
// 帧内次序：先按钮后菜单（菜单在按钮下方）
if (hovered and ui.mouse_pressed) open.* = !open.*;  // ① 点击按钮 → 打开
// ...同帧稍后...
if (ui.mouse_pressed and !inRect(mouse, 菜单区)) open.* = false;  // ② 鼠标在按钮上 → 立即关闭
```
**表现**：菜单展开后**闪一下消失**（只存活一帧）。
**修法**：把“本帧是否点了按钮”传给菜单，那一帧**跳过外部关闭判断**：
`if (!skip_close and ui.mouse_pressed and !inRect(...)) open.* = false;`

#### “按钮 → 下拉菜单”三件套（踩过两遍的完整清单）

同一套交互我在不同地方写了两遍，**两遍各踩一个坑**——这类控件有
三个必须同时做对的点：

1. **跳过开启帧的“点外部关闭”**（上面那一条：菜单闪一下消失）；
2. **位置只在开启帧快照，之后固定**——若每帧取鼠标位置：
   菜单会跟着鼠标跑（“钓竿上的胡萝卜”，永远点不到）；
   ```zig
   // ✗ 每帧取鼠标 → 菜单追着鼠标跑
   var mx = ui.mouse_x;
   // ✓ 开启帧快照进状态，之后每帧读状态
   if (just_opened) { st.menu_x = ui.mouse_x; st.menu_y = ui.mouse_y + 6; }
   const mx = st.menu_x;
   ```
3. **“刚打开”标记必须每帧重置**（`menuFrameBegin`）——否则第二帧起
   “点外部关闭”永久失效（菜单再也关不掉）。

**根修法：抽成共享控件**（`view_util.menuButton` / `menuPanel`）——
三件事都已在 helper 内部处理对，每个新下拉菜单不再重复踩坑。
（注：`snapSelector*` / `titleSelector*` 是另一套“锚在按钮上”的选择器，
它们的位置天然固定，不会踩坑 2；但坑 1/3 同样适用。）

### 浮动窗口的“点击穿透”：输入分层必须在帧首决定

立即式 UI 里**绘制顺序 = 事件处理顺序**：底层面板先绘制、先响应。
如果在画完底层之后才设 `input_blocked`，底层已经吃掉本帧点击了 → 点击穿透。

```zig
// ✗ 画完所有面板、最后才画浮动窗口并设屏蔽 → 太晚
// ✓ drawApp 开头（任何控件绘制之前）就定好谁接收点击：
const menu_open = ...;
ui.input_blocked = rack_open and (menu_open or 鼠标在机架矩形内);
drawToolbar(...);   // 此时已被正确屏蔽
drawPlaylist(...);
// 最后画浮动窗口：取消屏蔽（它自己用 inRect 直接坐标命中）
```
**教训**：分层 UI 要分两件事——**视觉绘制顺序**（后画的在上）和
**输入归属**（帧首决定，与绘制顺序解耦）。模态（菜单展开）要全屏屏蔽。

**同类变体**（后续踩到，归入本条）：

1. **屏蔽不能包在别的条件里**（乐器菜单属于钢琴卷帘，但屏蔽包在 `if (rack_open)` 里
   → 机架关闭时菜单点击穿透到琴键）。：屏蔽逻辑的作用域要覆盖**所有使用场景**。
2. **`inRect`（直接坐标）不受 `input_blocked` 影响**：菜单项/浮动窗口用它的控件
   必须**显式判断上层覆盖**（否则上层窗口盖住它时仍会响应）。
   惯例：浮动窗口用 `hitUI`（受屏蔽）；只有“模态菜单项”用 `inRect` + 显式 `covered` 判断。
3. **窗口内部不要无条件重置 `input_blocked`**：浮动窗口绘制时若 `ui.input_blocked = false`，
   会抹掉外层设的“被上层覆盖”屏蔽（应在“菜单展开”时才重置）。

**后续：改用层系统解决（见 `ui.zig` 的 `declare`/`beginLayer`）**——
把“优先级 + 矩形”声明式化，输入屏蔽与绘制裁剪自动处理，不再手写组合逻辑。
注意其**自身副作用**：层矩形外的绘制会被裁掉——窗口阴影、跟随鼠标弹出的
菜单等“故意超界”的绘制要用 `beginLayerNoClip`（或把层矩形声明得足够大）。

### 缩放锚定：屏幕像素与内容像素的换算要区分

横向缩放（Ctrl+滚轮）锚定鼠标下的内容：鼠标处的内容坐标缩放前后必须相同。

```zig
// 错：把“鼠标屏幕偏移”当成“内容偏移”
const cx = scroll + mouse_off;             // ✗ mouse_off 是屏幕像素

// 对：屏幕偏移 ÷ zoom = 内容偏移
const cx = scroll + mouse_off / old_zoom;  // 锚点（内容坐标）
const ns = cx - mouse_off / new_zoom;      // 缩放后鼠标处仍对同一内容
```
**教训**：只要有 zoom 概念，“屏幕像素”与“内容像素”就不能混算；
锚定类逻辑（中心/鼠标）都先换算到内容坐标，算完再换算回去。

### “回收”的时机错了会变成“回弹”（时间轴行程事故）

上一版给行程加了一个“上限 = 内容右缘 + 一屏”的每帧钳制，
想防止膨胀。结果：**拖动中允许超出上限，松手那一帧立刻被钳回** → 用户看到“拖出去、松手弹回来”。

```zig
// ✗ 每帧钳制上限：拖动中超出 → 松手立即回弹
content_w.* = clamp(content_w.*, lo, content_right + one_screen);

// ✓ 拖动中不设上限（只受几何极限限制）；
//    松手后保留；回到左端（scroll == 0 且不在拖动中）才回收
if (self.active_id != id and scroll.* == 0) content_w.* = lo;
```
**教训**：区分“拖动意图”（用户主动拉出来的空间必须保留）和“空闲整理”
（不再需要时才收回）。回收条件要写得**保守**（如“回到原点”），
否则用户会看到自己刚拉出来的东西被系统吃掉。

### “被修改的值” ≠ “控件位置”（第 2 个分隔条偏左事故）

```zig
// ✗ 曾经把 pos 当 x 用：splitter2 的 pos 指向 mid_w，但它的屏幕 x 是
//   left_w + splitter_w + mid_w —— 画到了 x=mid_w 处（严重偏左）
ui.splitterV(2, &app.layout.mid_w, app.layout.mid_w, ...);

// ✓ x（绘制/命中位置）与 pos（被拖动的值）分开传
const sp2_x = app.layout.left_w + splitter_w + app.layout.mid_w;
ui.splitterV(2, &app.layout.mid_w, sp2_x, ...);
```
**教训**：重构删参数时，先问“这个值和控件位置**恰好相等**是不是巧合”。
两个分隔条：第 1 个 `x == pos` 是巧合，第 2 个不是。

### 拉伸手感：量化“增量”而非“边缘位置”

拉伸边缘曾用“鼠标绝对位置 → 最近网格线”吸附，且“最短长度 = 一格”在按下当帧
就把短音符强行拉长——**1/32 音符（3 步）在 1/1 网格下，鼠标一动就顶到小节线**。

后来试过“边缘只吸鼠标已越过的格线”（相对吸附，见分支 experiment/edge-position-snap）：
方向对（真的要走满一格），但边缘与格线的相位不定、且边缘只能落在整格线上，
拉不出“原长 + k×格”（如 1/8 + 1/4 = 3/8 这类非格点长度）。

**采用：“网格 = 长度增减的步长”**（增量式，锚定按下时刻）：

```zig
// 按下时快照：drag_orig_len / drag_down_step（鼠标内容步）
// 每帧：长度 = 原长 + k×格，k = round(位移 / 格)（过半格即换一格、负数对称）
const delta = step_i - drag_down_step;
const new_len = model.trimLenByGrid(drag_orig_len, delta, snap_steps);
// 下限（最小格点）= “原长 − k×格仍 >= 1”的最小值：只剩不足一格时不能再减
const min_len = model.trimMinGridLen(drag_orig_len, snap_steps);
```
**教训**：
- 拖动换算必须用**按下时快照**（同“滚动条加速”条）：以当前值为基准会漂移；
- 量化分两类：“落点吸附”（放置/移动：吸最近格线）与“增量量化”（拉伸：
  以原值为锚、网格作**步长**）——后者手感稳定且允许非格点长度；
- 下限要写成“只剩不足一格不能再减”，而不是“最短 = 一格”（后者会把短音符拉长）。

### 按住期间每帧跳转 = 每帧重触发（标尺游标“响两下”事故）

症状：播放中单击标尺定位，音符快速响两下（按住更久则更多）。

三处标尺拖动都是“按住期间每帧调用 `jumpPlaybackCursor`”——
每帧跳转 = 每帧 `reset`（gen++）→ 音频线程每帧作废 stash + 全声部释音
+ 重新补发“跨位置”音符的 note-on → **每帧一个新音头**；
且每帧重置传输基准让游标视觉上“回弹”（“游标又往左移了一小格”）。

```zig
// ✗ 按住期间每帧跳（重置传输 + gen++ + 重触发）
if (ui.active_id == 7000 and ui.mouse_down) app.jumpPlaybackCursor(step);
// ✓ 去重：只有目标步变化（或按下那一帧 force）才真跳
pub fn jumpPlaybackCursorDrag(self: *App, step: i32, force: bool) void {
    if (!force and step == self.playback.ruler_drag_step) return;
    self.playback.ruler_drag_step = step;
    self.jumpPlaybackCursor(step);
}
```
**教训**：带副作用的“设置”操作在拖动路径上必须**按值去重**（同值重复调用
不能重复产生副作用）；重置传输/作废事件这类重操作尤其如此。

### `defer popClip` 挂到函数末尾 = 裁掉后续绘制

症状：样式列表底部的“＋ 添加样式”按钮看不见。

`defer` 是**函数级**作用域：在函数中部 `pushClip` + `defer popClip`，
裁剪区一直到**函数返回**才恢复——后面画的控件只要不在裁剪区内就全部被裁掉。
更阴的是：**`ui.hit()` 命中判定不检查裁剪区**——于是成了“看不见但可点击”的隐形按钮。

```zig
// ✗ defer 挂到函数末尾：按钮（在裁剪区外）被裁
const saved = ui.renderer.pushClip(x, list_y, w, list_h);
defer ui.renderer.popClip(saved);
...列表...
ui.button(2100, "＋ 添加样式", ..., btn_y, ...); // ← 画不出来

// ✓ 用作用域块：块结束即恢复裁剪（参照 view_rack.zig）
{
    const saved = ui.renderer.pushClip(x, list_y, w, list_h);
    defer ui.renderer.popClip(saved);
    ...列表...
}
...按钮（在块外，正常绘制）...
```

### 传输跳转必须释放已发声的声部（否则音符悬挂）

症状：游标扫到音符一半时拖走，该音符一直响到暂停/停止。

机制：note-off 早已被 lookahead 调度进音频线程的 stash；跳转时 gen 递增
把 stash 整批作废（**正确**——旧事件的时间戳相对新位置全错），
但**漏了释放已经起音的声部**——它永远收不到 off，停在 sustain。

```zig
// ✗ 只作废事件
if (gen != engine.stash_gen) { engine.stash_n = 0; engine.stash_gen = gen; }
// ✓ 播放中的 gen 变化（跳转）还要释放全部声部（进入 release）——
//    **例外**：软切换（保位模式切换，`sched_gen_soft` 置位）不释放，见下条
fn handleGenChange(engine: *Engine, params: *Params, gen: u32, was_playing: bool) void {
    engine.stash_n = 0;
    engine.stash_gen = gen;
    if (was_playing and !params.sched_gen_soft.swap(false, .acq_rel)) releaseAllVoices(engine);
}
```
**教训**：
- “作废未来事件”与“释放已发声声部”是两件事——跳转/改 BPM 这类**位置变化**
  两者都要做（暂停路径已有 transportEdge，别漏跳转）；**位置不变的保位切换
  是例外**——释放会误杀正在响的音符（见下条“软切换”）；
- 修复放在**音频线程内**（与事件触发同线程）——UI 推 all_off 与 gen 存储
  之间有窗口，音频线程可能先消费 all_off、再按新参数误触发旧 gen 事件，
  新声部的 off 随后被作废 → 又悬挂；
- 语义选“进入 release”（同暂停/停止）而非“播完剩余时值”：
  剩余时值的终点在旧时间线上，跳走后没有明确终点。

### 位置不变的传输变化：软切换（作废事件但不释音）

> 设计与全量规则（两个播放域、锚片段、切换映射、幽灵游标）见
> [`docs/song-pat.md`](song-pat.md)；本小节只记这次事故本身。

背景：模式切换（SONG ⇄ PAT）是“保位”设计——游标位置**不变**、只换事件源。
起初走跳转路径（gen 递增 → 音频释放全部声部）：正在响的音符被掐断，随后
`gatherMidOns` 重发 on → **重击**（实测：“切换消音、体感卡”）。

机制：位置不变时，“作废旧事件”仍然必须做（旧事件按旧模式/旧坐标排的），
但“释放声部”**必须不做**——正在响的音符在新模式下就是同一批音符（锚片段
映射），它们的 off 只要**重新排进新时间轴**即可，不需要重击。

```zig
// 软切换：App 在 gen 递增前置位；音频侧单次消费
if (!params.sched_gen_soft.swap(false, .acq_rel)) releaseAllVoices(engine);
// 事件侧（sequencer.switchMode）：
// ① gen 递增作废全部旧事件（stash 清空——不存在新旧坐标混用）；
// ② 游标处差分（旧模式@旧游标 vs 新模式@新游标）：仅旧有 → off@游标；
//    仅新有 → on@游标；**匹配 → 不发事件**（声部保持）；
// ③ 窗口重扫 [新游标+1, 地平线)：匹配实例的 off 自然补上（不悬挂）。
```

**发布顺序**：软标志 → gen 递增/发布 → **最后**入队事件。若先入队再发布 gen，
音频回调恰落在中间会把新事件按“旧代”作废（`schedEventObsolete` 的
`ev.gen != gen`）→ **整段窗口丢失**（比跳转路径的损失严重——那里只丢 mid-on）。

**教训**：
- “作废事件”和“释放声部”可以分开——位置**变**了才需要释放（剩余时值的
  终点在旧时间线上）；位置**不变**时释放是误杀；
- 软标志必须**单次消费**（swap 清位），且每条路径在 gen 递增前写自己的意图
  （跳转/起播写 false——last-writer-wins，不会残留）。

### 兜底释音要收窄到“自己制造的状态”（关视图的 all_off 误杀播放）

症状：播放中连点钢琴窗/播放列表的视图切换按钮 → 每次关窗全体消音 + 体感卡。

机制：`closePiano` 为了修“按住琴键时关窗 → 试听卡音”，推了 `all_off`
（全体释音）兜底——但播放中的声部也被一起掐掉（后续音符到点才恢复）。

修复：只释放**自己制造的状态**——`held_pitch`（试听在按的唯一标记）→
定向 `auditionOff(hp)`；没有在按试听时**零事件**。

**教训**：兜底动作的粒度 = 它要兜的 bug 的粒度。“防试听卡音”只需要释放
试听那一个音；用 all_off 兜底会把无关的播放声部一起误杀。写兜底前先问：
**这个动作自己制造了哪些状态？**（held_pitch 就是那个状态集合。）

### 无条件置位 = 意外暂停设备（历史导航的鼓组池重置）

症状：播放中 Ctrl+Z / 重做**音符编辑**（乐器根本没动）→ 卡一下 + 爆音；
而直接编辑同样内容完全无缝。

机制：`applyHistoryState` 无条件置 `kit_reset`/`kit_gc_pending`（本意“乐器
将被重建”）→ 帧末 `pollCapacityReclaim` 看到标记 → **暂停/恢复音频设备**
（`gcKitPools` 的契约：设备已暂停）→ 设备停/启 = 卡 + 恢复爆音。

修复：只在**乐器数量变化**（真重建 → 下标重排、池不再对应）时置位；原位
更新（数量相同）池仍有效（池 = 纯声部状态，与乐器内容无关）——不置位。
宿主 kit↔非 kit 变化只置 `kit_gc_pending`（帧末清理那一个槽）。

**教训**：
- 标记位的语义要**与真实需要一一对应**——“乐器将被重建”不等于“每次历史
  导航”；无条件置位把“罕见的重建成本”摊给了“最常见的编辑撤销”；
- 帧末的“暂停设备窗口”是重资产：任何会触达它的标记都值得审计一遍触发条件。

### 播放中新增的音符不响：调度水位线只前进不回头

症状：播放状态下，追加到游标**前方**的音符经常不响——鼠标放置、Ctrl+B
克隆、Ctrl+V 粘贴都一样；落在更远处（4 小节外）的反而正常。
（**同源**：播放中改力度/声像也不生效——同一个水位线不回头的问题；
见下方“通用化”。）

机制：序列器用“水位线”（`scheduled_upto`）提前 4 小节 gather 事件——
水位线**只前进**。播放中新增的音符若落在「已扫过但还没播到」的区间
`[游标, 水位线)`，其 on/off 永远不会被 gather 到（下一帧只扫
`[水位线, 水位线+4小节)`）→ 不响。

**通用化（edit_gen 重扫）**：任何“改数据后已扫过窗口里的事件已陈旧”
的编辑都要重扫——新增/移动/删除/**改值**（力度/声像）全适用：

```zig
// rescanForEdit：编辑提交时
sched.edit_gen +%= 1;   // ① 音频线程丢弃 edit_gen < 当前值 的事件（不释音）
// ② 跨游标差分（键 = 音高+乐器，按实例数）：新多 → on@游标；旧多 → off@游标
// ③ 重扫 [游标+1, 水位线)：旧事件已作废，按新数据补齐
```

**音频侧关键**：**不能**清空 stash（有 drain 竞态会丢新事件）——
改为**触发时过滤**（`ev.edit_gen < edit_gen → 跳过，不释放声部`）。

**边界取舍**：步 == 游标 不重发（可能已触发 → 双触发；漏触发 =
单音符一次不响，轻）；正在响的音符改值 → 下次触发生效
（不能改发声中的声部）。

**合并手势（coalesce）的续接也要重扫**：滚轮类手势（`touchGesture`）把整段
滚动合并成一条历史（起手提交 + 静置 1s 钉值）——但**续接的每一滚**也必须
重扫，否则只有第一滚生效，其余要等水位线扫过（实测 bug：“Ctrl+A 后
Alt+滚轮改力度不及时生效”）。判据与提交一致：仅当音符/片段真的变了才重扫
（EQ 旋钮等参数类不重扫——重扫它们有害无益）。

**配套**：重扫事件可能早于已 stash 事件——stash 必须**按步序插入**
（不是追加），否则被挡住、很晚才触发：

```zig
// ✗ @memcpy 追加：补发的 on@16 排在已 stash 的 off@100 之后 → 拖到 100 才响
// ✓ 按步序插入（从尾部往前移位；共用 schedEventLess）
fn stashInsert(engine: *Engine, ev: synth.SchedEvent) void {
    var i: usize = engine.stash_n;
    while (i > 0 and synth.schedEventLess({}, ev, engine.stash[i - 1])) : (i -= 1)
        engine.stash[i] = engine.stash[i - 1];
    engine.stash[i] = ev;
    engine.stash_n += 1;
}
```

**教训**：增量式调度器（水位线/游标类）必须想清楚“**编辑**”这个维度——
数据是活的，水位线是死的。“编辑代 + 触发时过滤 + 按步序插入”
是完整解（不能只靠“补新增”——改值/移动/删除同样需要）。

### 密集窗口丢事件：“截断保护”与扫描顺序矛盾

症状：导入音符密集的多通道 MIDI（实测 13 通道）后从某些位置起播，
**个别通道**“起点在音上→卡音、起点在空位→整段静音”，其他通道正常。

机制：`scheduleRange` 的 gather 缓冲（512）满时，旧实现把水位线推到
“已收集事件的最大步 + 1”——但**扫描是数组序**（≈ note-off 时间序，
非步序），数组靠后的音符可能尚未扫到（它们的步值可能很小）；
水位线一旦越过，这批事件**永久丢失**。哪个通道中招取决于它在
导入后的音符数组位置（实测：数组末尾的通道 98/413 个起始位置丢，
数组开头的 0/104 正常）——所以同一个文件里“只有某几个通道不正常”。

```zig
// ✗ 截断到 max_step：数组靠后的音符（步值可能很小）被跳过
if (n >= evs.len) sched.scheduled_upto = @min(to, max_step + 1);

// ✓ 子区间收敛：完整收集一个子区间才推进水位线；溢出则减半重扫
//（gatherRange 返回“完整/不完整”，scheduleRange 循环切块）
var sub_len = to - cur;
while (true) {
    if (gatherRange(..., cur, cur + sub_len, ...)) { pushAll(); cur += sub_len; break; }
    sub_len = @max(1, @divTrunc(sub_len, 2)); // 对数收敛
}
sched.scheduled_upto = cur;
```

**教训**：任何“部分扫描”的截断逻辑，截断点必须是**扫描进度**（而
不是“已收集元素的最大键”）——两者只有在“扫描序 = 键序”时才等价。
当扫描序与键序不一致时，前者才能保证不丢。

### 编辑重扫的双触发：重发窗口必须从“音频安全界”起

症状：播放中**调 EQ**（概率出现，“不操作就正常”）→ 某个乐器的某个
音**一直响**，直到暂停/停止才停。

机制（三层叠加）：
1. `commitHistory` **无条件**重扫（EQ 与调度事件无关，重扫纯属多余）；
2. UI 游标来自帧首快照，**落后音频线程**（~1–2 个块）；重扫窗口
   `[游标+1, 水位线)` 包含 `(游标, 音频实际位置]` 这些**已被触发**的步；
3. 音频对“已过时”事件**立即触发**（`ev_frame <= cur → fireSched`）——
   重发的 on 在已在响的地方又开一个声部；而 off 只重发一份 → 只释放
   两个声部中的一个 → 另一个永远 sustain。

```zig
// ✗ 从 UI 游标重发：游标落后音频 → 重发“已触发”的 on → 双声部
scheduleRange(sched, queue, ..., cur + 1, watermark);

// ✓ 从**安全界**重发（音频确定没走到的步）：新鲜读 frames_played 估算
//   音频位置 + 余量（≥2 步且 ≥1536 帧）；(游标, 安全界) 的旧副本**不重发**，
//   由音频侧保留触发（丢旧事件时加步号条件：只丢 step >= 安全界的）
const bound = start_step + (frames_played_now - start_frame) / step_frames;
const rescan_from = @max(cur + 1, bound + 1 + margin);
```

配套：
- 音频作废条件 = `旧传输代 OR (旧编辑代 AND step >= 安全界)`——低于安全界
  的旧副本**保留触发**（否则漏 off → 悬挂）；
- UI **先发布安全界、后发布编辑代**（反序会让音频“新代+旧界”丢多了）；
- stash 插入时**按同键去重更旧代副本**（快速连续编辑时多代副本同时存活
  → 双触发）；同代重复保留（同位置同音高的两个音符是合法的）；
- `commitHistory` 只在**音符/片段真变化**时重扫（比较快照，忽略选区）。

**取舍**：`(游标, 安全界)` 内**新增**的音符首次不响（下一遍会响；
≈3 步 ≈ 几十 ms）。比悬挂轻。

**教训**：任何“重发/重扫”机制必须先回答：“接收方**已经处理到**哪里了？”
——从“我以为它没走到的位置”重发，就会重发已生效的事件。权威水位
（本例音频位置）必须由**处理方**提供，且重发起点要与它加安全余量。

**同音高重叠：合成器的 note-off 必须 FIFO**

数据层改为**允许重叠**（与 MIDI 一致）后，合成器的 noteOff 若释放**所有**
同音高声部，重叠时第一个 note-off 会把后一个音也掉（实测断音）。

```zig
// ✗ 释放全部同音高声部（重叠时误杀）
for (state.voices) |*v| {
    if (v.pitch == pitch and ...) v.env_stage = .release;
}
// ✓ 只释放**最早分配**的（start_seq 最小）——MIDI 接收端的标准语义
//   note-off 匹配最早的未释放 note-on（FIFO）
```
**教训**：允许重叠 = 同一音高可同时存在多个声部，“哪个声部响应 off”
必须有明确规则（FIFO）；解析端配对、合成器释放端要用**同一条规则**。

### MIDI 解析：三个必须处理的细节

写 SMF 解析器时最易踩的三个坑（实际文件里全都常见）：

1. **running status**：事件可省略状态字节（沿用上一个）——不处理会解析崩溃；
2. **vel=0 的 note-on = note-off**（导出器省字节的常见写法）；
3. **tick → 步必须逐事件独立换算**（`tick × 24 / tpq`，就近取整）——
   若先算总长再累加，整除误差会累积漂移。

另外：**每个文件自带头块声明分辨率**（tpq，常见 96/192/384/480/960），
没有“统一值”——不能写死 480。SMPTE 时基（division 高位 1）先明确报错。

### 网格分层：覆盖式（细→粗），不能“跳过”

时间轴网格三层（网格/拍/小节）各自有密度门槛（太密就整层不画）。

```zig
// ✗ “网格线遇到拍/小节位置就跳过”——当拍线层因太密被隐藏时，
//   那些位置上的网格线也没人画 → **出现洞**（该有线的地方空白）
if (gridLevel(step_pos, ...) == .step) drawGridLine(...);

// ✓ 绘制顺序 = 细→粗（后画覆盖先画）：任一层隐藏都不留空缺，
//   重合处自然显示更粗的层
drawLayer(... snap_steps, 4.0, ...);   // 网格层
drawLayer(... beat_steps, 6.0, ...);   // 拍线
drawLayer(... steps_per_bar, 3.0, ...); // 小节线
```
**教训**：多个互斥/重叠的绘制层用“分层判断 + 跳过”很容易漏画；
“先画细、后画粗”的覆盖式天然无洞，且不需要层级判定函数。

### 网格分层的“单位”：内容像素 ≠ 屏幕像素

算“已滚过的步数”要用**内容**单位（`scroll_x / step_w`），
不能用屏幕单位（`scroll_x / (step_w × zoom)`）——后者滚动后网格会整体错位。
两个量维度不同时，先问“这个除法在哪个坐标系里”。

### 视觉层次：明暗差距要够大，不能靠线宽硬撑

网格三层曾把颜色挤在 54–62（宽度 8）区间，且**小节线比拍线还暗**——
三层看着糊成一片，只能靠 2px 线宽区分。改后：网格 48、拍线 76、小节 108
（相邻差 ≥ 28），即使全 1px 也一眼可辨。
**教训**：画多层同类元素时，**亮度梯度要拉开**（相邻差 ≥ 20-30），
不能假设用户能分辨 5-10 的亮度差。

### 几何符号字形不可靠：图标要么自绘、要么用纯 ASCII

症状：播放按钮用 “▶”（U+25B6）时显示为**竖长方形**——中文字体
（微软雅黑等）常缺几何符号字形，缺字时 stb_truetype 退回 `.notdef` 方块。
同理“❚”“■”“●”都可能缺（字体覆盖范围不可预测）。

```zig
// ✗ 依赖字体覆盖：缺字形 → 方块（外观随用户字体而异）
if (ui.button(200, if (playing) "❚❚" else "▶", ...)) { ... }
// ✓ 像素级自绘：任何字体下外观一致（见 ui.IconShape / view_util.viewSwitchButton）
if (ui.iconButton(200, if (playing) .pause else .play, ...)) { ... }
```
**教训**：只有**纯 ASCII**（`>` `||`）才能假定字体一定覆盖；
其余符号（箭头/几何图形）一律自绘——而且自绘还顺带解决了“风格不统一”
（不同字体的 ▶ 胖瘦/基线都不一样）。

**同一条规则的正面用法**：省略号 `…`（U+2026）比几何符号常见得多，但仍应**运行时探测**：
`font.advanceLogical(0x2026) > 0` 才用它，否则退回 `"..."`（三个 ASCII 点）。
反正 `…` 和 `...` 在大多数字体下宽度都≈一个字，换着看几乎无差。

### “搜到了宏” ≠ “宏生效了”：条件块里的 `#define`

事故（2026-12，用户反馈“mp3/ogg 导不进来”）：`docs/audio-files.md` 写着
`MA_HAS_VORBIS ✓ 早已编进每个构建`——实际上 miniaudio 里那句
`#define MA_HAS_VORBIS` 包在 `#ifdef STB_VORBIS_INCLUDE_STB_VORBIS_H` 里，
而那个宏**永远没人定义**（miniaudio 自己不带 stb_vorbis）→ 整块被跳过。
`grep MA_HAS_VORBIS` 能搜到 → 误判为“支持”；真实表现是 ogg 导入永远失败，
而 UI 的文件过滤器还写着 `*.ogg;*.opus`。

**教训**：验证“某能力编进去了”只能看**构建产物**或**运行时行为**（打开一个夹具文件），
不能看头文件里有没有那行字；同理，UI 里列出的格式必须是**真测过**的。
进一步：即便能打开，**长度查询**也可能不可用——`ma_decoder_get_length_in_pcm_frames`
对 Vorbis **恒返回 0**（stb_vorbis push 模式），拿到 0 时必须走
`stb_vorbis_stream_length_in_samples`（读末页，瞬时）而不是当成“文件坏了”。

### 定长名字缓冲：**按字节截断会切出非法 UTF-8**

症状：用默认乐器名自动命名曲线（`减法合成器 · 音量` = **25 字节**）
在 24 字节缓冲里被按字节截到 24 → 最后一个汉字只剩 2 字节 → **非法 UTF-8**，
渲染成豆腐/乱码，而且 `utf8Decode` 之后的测量也歪了。

```zig
// ✗ 按字节截：可能停在一个汉字中间
const n = @min(s.len, self.name_buf.len);
// ✓ 按**码点**回退到序列起始字节（continuation = 0b10xxxxxx）
var n: usize = @min(s.len, self.name_buf.len);
if (n < s.len) while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
```

**教训**：任何“定长缓冲 + 用户输入/拼接文本”的地方，截断必须按码点；
并且**存储长度 ≠ 显示长度**——名字存 32 字节（10 汉字），行头列只能装 ~6 字，
显示走 `Ui.labelMiddle`（头…尾，省略号宽度也计入预算）。

### 自绘图标：宽度要**强制奇数**才居中

逐行扫描画的三角/圆，宽度偶数时 `cx - w/2` 会整体偏左半像素：

```zig
// ✗ w=10（偶）→ 左缘占 5px、右缘 4px → 视觉偏左
const wmax = @divTrunc(r * 3, 2);
// ✓ 向上取到奇数：左右对称（|1 强制最低位为 1）
const wmax: i32 = @max(3, (@divTrunc(r * 3, 2) + 1) | 1);
```
**验证手法**：写个临时测试把帧缓冲按像素 dump 成 ASCII（`#`/`.`），
肉眼一瞥就能发现“偏心”——比截图快得多（截图还要窗口在前台、有缩放误差）。

### 时间轴滚动条：缩放下限要含“物理下限”（拖不动事故）

症状：拖主体向右延长行程（滑块被压缩、贴右端）后，拖滑块**左缘**往左
（想扩宽视野）拖不动。

机制：拖边缘的 zoom 下限是 `min(zoom_min, zoom.*)`，而 `zoom_min` 锚在
`timeline_w` 上。当**时间轴短于视口**时 `zoom_min > 1`，而初始 `zoom = 1.0`
本来就低于它 → 下限 = zoom → 想继续缩（扩宽视野）被钳死。
拖出的延长又让 `content_w > timeline_w`——此时真正的下限是
“装下全部内容”（物理下限），比 zoom_min 更宽松。

```zig
// ✗ 下限 = min(zoom_min, zoom.*)——zoom_min 锚在 timeline_w 上，拖出延长后钳死
const new_zoom = clamp(vw / new_view_cw, @min(zoom_min, zoom.*), zoom_max);
// ✓ 加物理下限：view_w / content_w（视野最多扩到装下全部内容 = 滑块满宽）
const zoom_floor = @min(zoom.*, @min(zoom_min, view_w / content_w));
```
**教训**：多个“下限”取**最松的那个**（min）——物理约束（装下全部内容）
永远是真极限；参数约束（zoom_min）若比物理约束更严，说明它漏了场景
（这里漏了“拖出的延长”）。

### 框选与放置/拖动共用 mouse_pressed：当帧双触发

Ctrl+拖框选与“左键按下放置”都看 `ui.mouse_pressed`——框选启动当帧
`note_hit`/`clip_hit` 为 null（框选优先）→ 会先走“空位放置”分支，
多放一个音符/片段。

```zig
// ✗ 框选启动帧也会放置
if (ui.mouse_pressed and in_lane) { ...放置... }
// ✓ 修饰键参与判定（框选手势时禁用放置/拖动）
if (ui.mouse_pressed and in_lane and !ui.mods_ctrl) { ...放置... }
```
**教训**：同一输入事件（mouse_pressed）被多个手势共用时，必须用
**修饰键/优先级**把互斥手势分开——否则当帧会双触发。

### 批量操作：快照要“全量重建”，位移要从快照重算

批量拖动/拉伸选中音符时：
- **快照顺序必须与迭代顺序一致**（都是数组顺序，跳过未选中）；
- **每帧从快照重算**（`新值 = 快照值 + 位移`）而不是累加当前值——
  累加在钳制（如 step >= 0）时会漂移（往回拖回不到原位）；
- **快照重入**：`beginBatchSnap` 必须在**每次按下**时重建
  （否则上一轮的快照污染新手势）。

**教训**：任何“拖动期间每帧更新”的批量变换，都要用“按下时快照 + 相对
位移”的幂等模型（与单音符增量式拉伸同一原则）。

### 数组 append 期间不能迭代原数组（悬空指针）

`cloneSelectedNotesRight` 需要“遍历选中音符 + 向同一数组 append 克隆体”——
直接迭代原数组时 append 可能 realloc → 迭代中的 slice 悬空（读已释放内存）。

```zig
// ✗ 边迭代边 append（realloc → 迭代 slice 悬空）
for (self.notes.items) |nt| { ... self.notes.append(copy) ... }
// ✓ 先收集到临时表，再 append
var to_clone = ArrayList(...);
for (self.notes.items) |nt| { if (nt.selected) try to_clone.append(nt); }
for (to_clone.items) |nt| { try self.notes.append(copy); }
```

### 快照模型里“无变化就早退”会卡住状态

批量拉伸（快照 + 绝对格数 k：`长度 = 快照长 + k×格`）里曾写：

```zig
if (applied == 0) return 0; // ✗ k 从非零变回 0 时不写回 → 卡在上一次的长度
```

实测症状：1/4 网格下拉长两个四分音符到二分音符（k=+1）后，往回拖经过 k=0
**音符不变**（卡在二分音符），再往左拖 k=-1 因“全组不能缩”仍不写回——
**永久卡死**；而且观感上“鼠标超过一格不变、快两格时突然 +2”（值滞后一拍）。

**教训**：快照模型的写回是“状态 = 快照 + 位移”，**k = 0 也是一次有效写回**
（= 还原快照）。“无变化就早退”在这种模型里是错的——它把“无变化”与
“不需要写回”混为一谈。想省一次循环可以比较后写（本实现改成逐项 `!=` 比较），
但**不能跳过写回本身**。

### “无变化”判定的比较面漏字段 = 静默丢历史 + 不置脏（第三例：音符/片段静音）

`commitHistory` 靠 `stateEqualsCurrent` 判“点了没动”来防历史噪音——**它漏比了
`muted`**（音符与片段两个循环都漏）。症状（用户实测报告的遗漏面）：

- 纯切静音（Ctrl+M）→ 判“无变化”→ **不产生历史条目**（无法撤销）
  且**连脏标记都不置**——静音后退出**不弹保存确认**，重开即丢。

这个家族已经三例：① 调 EQ 概率悬挂（重扫相关）；② 调 ADSR 不进历史（漏比
合成器参数）；③ 静音不进历史（漏比 muted）。共同的教训：

> **给“可撤销的编辑”加新字段时，`stateEqualsCurrent` 的比较面必须同步**——
> 漏一个字段，那类编辑就从撤销/脏标记体系里**静默消失**（不报错、测试也可能
> 碰巧绿）。历史快照共享（`shareSeg`）用的是**逐字节比较**，天然不漏字段，
> 不要另写一套“字段枚举”比较。

回归测试：`app: 纯切静音也进历史并置脏（曾被判“无变化”：不可撤销 + 不弹保存确认）`。

### 批量移动的钳制必须“组级”，不能逐音符钳制

症状：斜排的四个音符（step 3/2/1/0）整体左拖撞左墙 → 被“压扁”成一列
（全部 step 0），而不是保持相对间距停在原地。

```zig
// ✗ 逐音符钳制：各自 @max(0, ...) → 左边的一个个被压到 0
const ns = @max(0, snap.step + d_step);
// ✓ 组级钳制：先算组内最小 step → 全组统一的位移下限（保持相对间距）
const d_step_c = @max(d_step, -min_step); // 最左碰到 0 → 全组停
const ns = snap.step + d_step_c;
```

音高/轨道同理（`clamp(d, -min, max_bound - max)`）。
**教训**：多对象整体变换的约束应作用于**整体**（保持相对关系）——
逐个钳制会把“整体平移”退化成“挤压”。判断准则：变换后**相对间距
是否保持**。

**续（键盘粗移）**：组级钳制仍会“部分位移”——粗移（Ctrl：八度/小节）
必须**全有或全无**：完整位移不可行（如最左音在“第一小节第三拍”，左移
一小节会把它压到第一拍）就**整组拒不动**，否则拍位/级数漂移会破坏
强弱拍律动与调内级数（用户约定）。实现：`App.nudgeSelectedNotesExact`
（粗移，拒）vs `App.nudgeSelectedNotes`（细移/拖动，部分钳）。

### 快照式撤销：拖动类操作必须 coalesce，且恢复时清拖动状态

实现撤销/重做时，**拖动类操作每帧都在改数据**（拖动/拉伸/擦除）。若每帧提交
历史 → 一次拖动产生几十条历史（无法使用）；若只在鼠标按下时提交 → 提交的
是拖动**前**的状态（丢最终结果）。

```zig
// ✓ 按下时记“待提交名”，帧末鼠标松开才真正提交（coalesce）
app.history_pending = "移动音符";       // 按下帧
if (app.history_pending) |label| {      // 帧末（主循环）
    if (!ui_input.mouse_down) { app.commitHistory(label); app.history_pending = null; }
}
```

另两个必备细节：
- **恢复快照时必须清拖动状态**（drag_note/drag_clip/batch_* 等）——撤销后
  数据已换，旧拖动下标会指向错误内容（可能越界）；
- **选区不参与历史等价判定**——否则点选/框选会刷屏产生历史条目。

**教训**：快照式撤销的三个坑：拖动 coalesce、恢复时清瞬态、等价判定忽略瞬态。

### 音频效果链路的“陈旧快照”陷阱（频谱分析）

回调里的频谱分析（`analyzeSpectrum`）用滑动窗：每 8 帧抽 1 个样本入窗，
窗长 256。原实现只在“窗写指针恰为 0”时分析——而**块长 % 窗长 通常不整除**，
就此几乎永不触发（实测 bug：测试里频谱恒为 0，UI 背景永远空白）。

```zig
// ✗ 要求块结束时 pos == 0（2400 % 256 = 96 → 永不满足）
if (engine.spec_pos != 0) return;
// ✓ 本块内写过一轮就分析（置 filled_this_block 标记）
var filled = false;
... if (engine.spec_pos == 0) filled = true; ...
if (!filled) return;
```
另：窗内样本必须**按写指针重排**（写指针处 = 最旧样本），否则分析的是错位的窗口。
**教训**：环形缓冲的“写完一轮”判定不能依赖“恰好回到 0”——要显式记标记。

### 频谱幅度必须归一化（2/N）

FFT 幅度未归一化时，任意信号都不会恰好“满刻度”：大幅信号全部撞上限、
柱间无法区分（实测：测试断言恒不成立）。按 `2/N` 归一化后（单幅正弦
= 1.0 → 0dB），-60..0dB 的映射才有意义。

## 音频

### 快照模型的“输入”不止“编辑”：播放域与选中样式也必须重建

> 规则全貌见 [`docs/song-pat.md`](song-pat.md) §4（快照是播放内容的唯一来源）。

**症状**：SONG 模式里样式1 在第 1 小节、样式2 在第 2 小节；双击样式2的片段打开钢琴窗
→ 切到 PAT → 钢琴窗**显示样式2的音符**，但一按播放**响的是样式1**。
（游标定位反而正常——它走 `patOriginClip()` 的锚片段映射，不依赖快照。）

**根因**：pull 模型下音频只读快照（`snapshot.build(…, song_mode, pattern, mutes)`），
而快照只在 `snap_dirty` 时重建；而 `snap_dirty` 只有三个置位点——`commitHistory`（编辑）、`applyHistoryState`（撤销）、`resetHistory`（开工程）。
**切 SONG/PAT 与换样式不是“编辑”**，没人标脏 → 快照还是旧域：
切到 PAT 后从局部第 30 步播，音频却按旧 SONG 时间轴取事件 → 第 30 步正好在第 1 小节
样式1 的片段里 → 听到样式1。

**修法（两层）**：
1. `pollSnapshotRebuild` 记下“这份快照烘的是哪个域/哪个样式”（`snap_mode`/`snap_pattern`），
   **与当前选择不一致就重建**——不靠任何调用点记得标脏，UI 新增入口也不会漏；
2. `switchSongModePreserving` 换域后**当帧就重建**（等帧末重建的话，切换后的头一个
   音频块还是旧域事件）；`openPianoFromClip` 顺带同步 `sel.pattern = c.pattern`，
   让“钢琴窗显示的样式 == 选中样式 == PAT 播放的样式”这个不变量结构性成立。

**教训**：凡是“把数据烘焙进一个结构、之后只读它”的设计（快照/缓存/索引），都要问
**这个结构的输入有哪些**——只要有一个输入变了没触发重建，症状就是“界面是对的、声音是错的”，
而这种 bug 靠看代码极难发现。

### 实时回调的约束

`dataCallback` 运行在**实时线程**：
- ✗ 不能分配内存、不能加锁、不能阻塞；
- ✓ 参数用 `std.atomic.Value` 传递；状态（播放位置）用原子变量回传。

### miniaudio 的日志噪音

Windows 上会打印大量 `SarMMDeviceEnumerator` / `mmwrapper.cpp` 日志——
**这是音频驱动（不是 miniaudio）的输出**，属正常现象。

### `bufPrint` 不能自别名（“@memcpy arguments alias” panic）

症状：打开效果器面板时崩溃（两个乐器都路由到同一通道时必现）：
`thread panic: @memcpy arguments alias`（strip 后无行号，很难定位）。

```zig
// ✗ 增量拼接：第二次时 inst_names 已指向 inst_names_buf
//    → 源与目标同一块内存 → 运行时 panic
if (n > 0) inst_names = std.fmt.bufPrint(&inst_names_buf, "{s}+", .{inst_names}) catch ...;

// ✓ 方案 A：源留在**另一**缓冲（交错使用两个缓冲）
// ✓ 方案 B（本处采用）：**不用增量拼接**——先扫描得到首名与总数，一次成型
var first: ?[]const u8 = null;
var total: usize = 0;
for (items) |it| { if (!match(it)) continue; if (total == 0) first = it.name; total += 1; }
const names = if (total == 1) first.? else
    std.fmt.bufPrint(&buf, "{s} +{d}", .{ first.?, total - 1 }) catch first.?;
```
**教训**：`bufPrint` 的目标只能是“与所有源都无重叠”的缓冲。
“把上次结果接上后缀”这种增量拼接尤其危险（看起来对，第二帧/第二个元素才炸）。
更稳的直觉：**要拼接就先收集再格式化**，别在同一个栈缓冲上反复写读。

## Git / 开发环境（Windows）

### 行尾：全仓库约定 LF；scoop 的 system gitconfig 带 `core.autocrlf=true`

- **scoop 安装的 Git** 在 system 级 gitconfig（`scoop/apps/git/*/etc/gitconfig`）
  写入了 `core.autocrlf = true`——不是“默认值”，是 scoop 带的。它让 git
  双向变形：`git add` 时 CRLF→LF 入库、checkout/restore 时 LF→CRLF 写盘。
- 后果（实测）：工作区混着 CRLF/LF（20+21 个）时，`stash` 往返、
  `read-tree -u`、`restore` 等操作会在行尾层面打架——**stash pop 假冲突**。
- 处理：`git config --global core.autocrlf false` 覆盖它；用
  `git config --show-origin --get-all core.autocrlf` 看各层来源与有效值。
  设置后需**一次性把工作区存量 CRLF 统一成 LF**（从 index/HEAD 重写），
  否则那些文件会立刻显示为“假 modified”，一旦误 `git add` 会把 CRLF 写进库。

### 行尾/假 modified 排查三连（内容、行尾、缓存分开看）

1. `git ls-files --eol <file>` —— i/ 与 w/ 各自的行尾；
2. `git hash-object <file>` vs `git rev-parse :<file>` —— 内容是否真差异；
3. `git cat-file blob :<file> > tmp\b.bin` + `fc /b tmp\b.bin <file>` ——
   字节级铁证（二进制比较务必走 `cmd /c` 重定向；PowerShell 管道会碰编码）。

若 2/3 都一致而 `git status` 仍报 M：是 index 的 **stat 缓存**陈旧，
`git add -u <file>` 刷新即可（内容不变 → staged 为空，只是缓存更新）。

### `restore` 没写盘？touch 一下让 stat 缓存失效

`git restore --worktree`（含 `-c core.autocrlf=false`）可能因 stat 缓存命中
而**跳过写盘**（命令成功、文件行尾/大小原样不动）。把目标文件 mtime 改掉
（`(Get-Item f).LastWriteTime = Get-Date`）再 restore，才会真正重写。

### LoadLibrary 损坏镜像弹**模态**框卡住进程——宿主必须 `SetErrorMode`

扫描/加载插件时 `LoadLibraryA` 一个损坏或 0 字节的“dll”，Windows 会弹
“损坏的映像 (0xc0000020)” **模态**框并**阻塞进程直到用户点击**——扫目录里的
垃圾 dll 时每条垃圾卡一次（实测：测试进程耗时 14s → 43s，系统日志出现
7~8 条弹窗记录）。修复：进程内**首次 LoadLibrary 前**
`SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX)`
（放在 `vst_host.loadModule` 咽喉点——主程序/扫描 worker/测试全覆盖；
子进程继承，worker 也安静）。
事后取证：弹窗文本就在**系统日志 Application Popup（ID 26）**里，
`Get-WinEvent -LogName System | ? ProviderName -match Popup`。

## 坐标界与防护措施（记录备查，暂不追加实现）

> 结论：给逃生门加了 **10k 小节/轨道**的"拖动不出图"护栏之后，
> 实际使用**几乎不可能**跑到数值边界——以下防护**只记录、不再加码**。

### 现有防护（多层，均已生效）

| 层 | 作用 |
|---|---|
| 滚动防溢出帽 `1 << 30`（≈10.7 亿内容像素，两轴控件入口 + 全部滚轮/中键写入点） | **实际可达的最远处**：小节 ≈ 224 万（480px/小节）、轨道 ≈ 890万（120px 行高）~6710 万（16px） |
| 巨图拖动护栏 `util.overhang_map_limit = 10_000` | 地图达 10k（小节/轨道）后：**拖滑块/点击不得再出图**（只允许往回）；滚轮不受限 |
| 缩放防零下限 `1e-9`（锚定）/ `1e-6`（控件入口） | 曾用 `0.01`/`0.001`——几百小节时合法缩放跌破即产生滑块跳变（实测，见手记续48） |
| i64 中间量 | 两轴控件的全部投影/拖动换算（i32 乘法不中途溢出） |
| 显示层最小 1px 线 | 亚像素投影不消失；命中几何同规则 |

### 拖动中切换吸附网格（Alt）→ 必须“重锚”，否则松开就回退

> 本节及以下拖动类案例里的**具体步数**写于 `U = 96`（旧单位）时代，保留作历史证据；
> 现行 `U = 3840`（见 `docs/units-3840.md`），换算乘 40。规则本身与 U 无关。

> **完整设计（不变量 / 状态机 / 八条手势路径 / 手工回归）见 [`drag-snap.md`](drag-snap.md)**。
> 本节只留踩坑过程的“症状 → 原因 → 正确做法”摘要。

症状：按住 Alt 以 1 步网格拖了半天，**松开 Alt（鼠标仍按着）**，片段/音符立刻弹回。

原因：拖动路径**每帧都从按下点重新量化**（`snapRound(step_i - down_step, 当前网格)`）。
网格从 1 变回 24 时，攒下的半格位移被重新四舍五入 → 结果回到格点。

✅ 正确写法：`model.GridRebase`——位移改成**累积式**：
`applied = base + snapRound(raw - anchor, g)`；网格一变，就把“当前已生效的位移”
折进 `base`、锚点移到当前 raw。这样切换网格只影响**之后的**步长，已微调的部分不会丢。

配套细节：**拉伸下限/上限的“判据”锚在“当前值”，不是按下时的快照**：
- 长度下限：`trimFloorLen(cur_len, g, 按住Alt)`（Alt → 1 步；否则从当前长度剥一整格）；
- **左缘加长**：拉不过**硬边界**（时间轴 0 / 内容开头 `offset` / 音频 trim 头），
  **到边界为止、不按网格取整**——取整的话剩余不足一格就永远拉不到“片段开头”（用户实测后推翻过原先的限制）。

为什么必须锚在当前值（实测 bug）：锚在按下时的原长（`drag_orig_len`）会出现——
网格 1/16（6 步）画一个 1/16，Alt 缩到 1/32（3 步），松 Alt 拉宽一格到 9 步（附点），
往回拉时卡在 **6 步**（原长的格点）而不是回到 3 步。改成 `trimMinGridLen(cur=9, g=6) = 3`
就对了；而且因为该下限按定义 ≤ 当前值，**结构上不可能把结果顶回去**（不需要额外的冻结逻辑）。

**还需要“细调记忆”**（曾试过，已回退）：曾经为了“松 Alt 后能回到细调值”在鼠标释放时刻记一个 `fine_lo`，
但这**违背了“≤ 当前网格就拒绝缩短”的判据**：1/16 音符 Alt 缩到 1/96、再拉回 1/16，
松 Alt 后本应**拒绝**再缩（再缩一格 = 0 步），有记忆则会错误地退到 1/96。
正确判据就是 `trimFloorLen(当前长度, 网格, 是否按住 Alt)`，不多不少。

**拖动位移必须用鼠标**像素**位移，不能用“内容步相减”**：
`step_i = (scroll_x + (mouse_x − lane_x)/zoom) / step_px` —— 而横向滚动有**补间**
（`scroll_x` 每帧滑向 `scroll_x_target`）、Ctrl+滚轮还会改 `zoom`。这两种情况下
鼠标不动 `step_i` 也会变，位移会冒出一个假初值。实测症状：“抓右端往左拖，
音符/片段先往右长/拉长，然后才缩”，且难以复现（必须先滚过或缩放过）。
✅ 一律用 `drag_steps = round((mouse_x − drag_down_x) / (step_px · zoom))`。

**被钳住时要“重锚到饱和点”（`GridRebase.settle`）——而且必须保留超额行程**：
长度/位置被下限或上限钳住后，`applied` 会继续累积（超额行程）。
两个错误都能看到：
- 不管它 → 松 Alt 时 `base` 被锁成超额值，之后粗调只能是 `base + k·g`：
  1/16 音符 Alt 缩到 1/96 后超额左拖（`applied` -20）→ 松 Alt 右拖，
  长度只能落在 `-14+6k = 4/10/16…`，永远不是 `1/96 + 1/16 = 7`（“1/16 ± 2”）；
- 直接饱和（丢掉超额行程，曾试过 `forceAt`）→ 鼠标与端点**永久错位**：
  超额左拖再往右拖，端点立刻往右跑，鼠标还在左边（用户：“期望端点尽量跟随鼠标”）。

✅ 正确做法 `settle(raw, g, want, got)`：
- 未钳住：清掉饱和记录；
- 钳住：把量化锚点钉在**饱和点**（首次被钳住时的鼠标位移 = `raw - (want-got)`），
  但 raw 仍无界 → 反向拖时先“走回”超额行程，回到饱和点那一刻端点精确贴着鼠标；
  同时 `base = got`，所以格子仍从“钳住后的真实值”算（不会错位）。
✅ 正确做法（`GridRebase.applied` 两侧**基准不同**）：
- 切到**细调**（按 Alt）：`base = 0, anchor = 0` → 值 = `按下时值 + 鼠标累计位移`（**绝对**，跟手）；
- 切到**粗调**（松 Alt）：`base = 当前值, anchor = 此刻 raw` → 保住细调成果，之后按新网格整格走（**相对**）。

为什么细调必须绝对：两侧都“保当前值 + 锚点挪到此刻”时，切换那一刻鼠标与对象之间
那段**未兑现的子格位移**会在细调下被重算一遍 → 每切一次净赚半格。实测循环：
微左移（粗调量化 0）→ 按 Alt → 右移回按下点（细调 1:1，白赚 +3）→ 松 Alt（保留 +3）
→ 重复… **音符越拖越远离鼠标**。改成“细调回按下点对齐”后，每次按 Alt 都会把对象拉回鼠标下，
净收益永远为 0（模型单测直接跑 10 轮锁定）。
代价（有意）：按 Alt 那一瞬间值会朝鼠标**跳最多半格**——这是“Alt = 跟手”的必然代价。

拉伸与移动（单条/批量/音符/片段）八条路径全部要调 `settle`（钳住）与 `applied`（切网格）。

网格**绘制**不跟 Alt 变（否则线条瞬间变密），只有编辑量化跟。

### 片段预览：“只在变化时写”会让拖回原值时卡住（拉一格不动、拉两格跳两格）

片段拉伸/移动走**预览**（`preview_clip`，拖动期间模型不变）。若写成
`if (新值 != 原值) 写预览`，那么当拖动**正好回到原值**那一帧就**不写** →
屏幕（以及读 `cur` 的判据）停在上一帧的缩小值上；再往外拖一格才“不等于原值”才写，
于是**跳两格**（用户实测：左缘往右拉再拉回，“拉一格不动、拉两格才响应跳两格”）。
✅ 手势进行中**每帧无条件写预览**（等于原值也写）；松手提交时写等价。

**批量拉伸也必须是“步”单位**：`applyClipBatchTrim(delta_steps, grid, fine, left)` /
`applyBatchTrim(delta_steps, grid, fine, left)` —— 参数是**累计位移（步）**，
`fine` = 按住 Alt；内部上限按 `grid`/`fine` 选整格或步级，并同样套冻结规则。
旧的“格数 k + `len = 原长 + k×格`”表达不了半格偏移，一旦中途切网格就会跳——已删除。
副作用（有意）：下限从“最后一个格点”变成 **1 步**（细调能缩得更短）。


轨道跨度 `trackCount()` 是**内容推导**值：`max(128, 内容下缘 + 1 + 3 行留白)`，
往留白行放片段就自动生长。它不是硬上限，**绝不能当 clamp 的上界用**：

- ✗ 批量拖动曾用 `clamp(d_track, -min_track, rows_draw-1-max_track)`：选区最高行靠近内容底部时
  （如 track 999，跨度 1003），一次手势**只能下拖 3 行**（留白量）就被卡住；
- ✗ 单个片段拖动曾用 `clamp(track_i, 0, rows_draw-1)`：同样毛病；
- ✗ `pasteClips` 曾用 `clamp(c.track, 0, track_count-1)`：复制 track 999 后删掉源片段
  （跨度回落 128）再粘贴 → 被拉到 track 127，破坏“粘贴行号不变”的语义。

✅ 正确写法：**只钳下界 0**（不许越过第一行），上方撞 0 时**整组一起停**（同横向 step ≥ 0）；
下方不钳，放下去地图自然生长。横轴的“内容右缘”同理：那里确实有硬上限（i32 像素数学），
但纵向没有——两轴不要照搬同一套 clamp。

### 理论"墙"（现被遮挡、构造数据才可能触及——**不实现防护**）

1. **i32 像素数学**：横向 `timeline_w = (小节+3) × 480` 在 **≈447 万小节**处溢出 i32（滚动帽在 224 万处先拦）；
2. **f32 整数精度墙 2^24 ≈ 1677 万**：步↔像素换算在更大坐标丢整数精度；
3. **字段值域**：`Clip.track/start/len` i32（≈21.4 亿）——UI 完全不可达。

**若将来要硬钳**：参考"第一小节左缘"的语义——把边界当作绝对墙，放置/粘贴/拖动目标一律 clamp。


## 版本纪律：未发布 = 不存在（AI 高频错误）

- **症状**：代码里版本号写着 v4，AI 就自动假设"存在 v4→v5 升级义务"，为两个从未
  发布的内部版本凭空造迁移补丁——而用户手上只有 v1/v2/v3 的真实旧档。
- **规则**：兼容义务的判据 = **发布状态与真实文件**（git 历史 / 发布记录 / 用户夹具），
  不是代码里的版本号。未提交、未发布、无外部文件的版本 = 零兼容义务，可直接改形。
- **完整约定**见 AGENTS.md《版本与兼容纪律》；当前实例见 docs/save-format.md
  《v4 未发布——定型自由度》。

### 存档里的枚举值：读取端必须取模/回退（不靠枚举收窄）

**事实**：`OscParams.waveform` 与 `SavedInstrument.kind` 存的都是**裸整数**
（`u8` / `u32`，可直接原子读写/写 JSON）。这类字段的取值可能来自**旧文件、旧预设、
手改过的 JSON**，所以：

1. **波形**：读取端（`synth.render` / `view_synth`）一律 `% waveform_count`。
   **绝不要直接 `@fromBackingInt(u8)`**——越界枚举在 ReleaseFast 下是未定义行为
   （可能直接干出越界下标）。
2. **乐器类型**：保持 `u32`，未知值落 `else` → 按减法合成器处理。
   **不要**改成枚举去“显式报错”：
   能静默打开 > 报一个用户无法修复的错。

**教训**：增删枚举成员的真正成本不在枚举自己，而在**所有“存档 → 枚举”的入口**——
改动前先 `git grep` 一遍 `.load(.monotonic)` / `importSynth`。
## Linux / X11（WSLg 实测踩坑）

> 背景：Linux 移植（X11 后端 + 自绘选择器 + VST3 宿主）期间的实测教训。
> 症状 → 根因 → 修法，都是踩过才写的。

### X11 后端

- **拖动推子后光标崩溃（BadCursor）**：`XFreeCursor` 被用在了 Pixmap 上。
  → 对应释放函数必须配对（`XFreePixmap`/`XFreeCursor`/`XFree`）；
  光标**惰性建一次**复用；并装**非致命 `XSetErrorHandler`**——Xlib 默认处理协议错误会
  直接 `exit()` 整个进程（插件也会踩，见下）。
- **推子拖动时快时慢/反向**：用 `XWarpPointer` 把指针钉住会与真实 Motion 事件打架。
  → 改为**相邻 Motion 事件的根坐标差累积**（不要主动 warp 指针）。
- **滚轮快 120 倍**：X11 的 Button4/5 是"格"，Windows 的 `WM_MOUSEWHEEL` 是 120 单位。
  → 统一成 ±1/格再乘平台系数，否则速度差两个数量级。
- **Shift 打不出大写/符号**：字符别自己按 keysym 算。
  → 字符输入用 `XLookupString`，VK 映射仍用 **unshifted** keysym。
- **`modifiers()` 每帧 `XQueryPointer` 太贵**：→ 用事件跟踪的 `last_mask`。
- **没有窗口管理器（WSLg）就没人做 click-to-focus**：焦点一直留在宿主窗口，
  内嵌窗口收不到键盘。→ 需要自己 `XSetInputFocus`（在合适的时机，别每次点击都抢）。
- **抓屏全黑**：WSLg（XWayland rootless）下 `xwd` / `import` / `ffmpeg -f x11grab`
  抓 root 或窗口都是黑的。→ 想在 X11 侧"看"画面，只能读**应用自己的 framebuffer**
  （调试选择器"闪一下"就是这么定位的：给路径栏区域算逐帧哈希）。
- **自动化输入**：`xdotool key --window` 的合成事件我们的窗口收不到；
  → 用 `xdotool windowfocus $WID` + `xdotool key`（XTest 真事件）；
  鼠标坐标用 `xdotool mousemove --window $WID x y`（窗口不在根原点，绝对坐标会偏）。

### 即时式 UI 的模态窗（自绘选择器/对话框）

- **整块面板漏画 = "闪一下"**：模态窗的取消/提交逻辑若在"画面板之前"`return`，
  那一帧连暗化层都不画 → 视觉上闪一下。→ **先改状态、画完再执行**取消动作。
- **模态窗点了没反应**：鼠标事件被上层先消费了（即时 UI 先画先得）。
  → 背景 UI 看"空输入"，画模态窗前**恢复真实输入**（背景不可点、模态窗可点）。
- **点击穿透到背景**（例如在选择器上点击却给播放列表放了片段）：同上，必须做输入隔离。
- **方向键/Enter 无效但鼠标正常**：`mouse_pressed` 等在 `endFrame()` 之后被清空，
  绘制顺序错了就永远读不到 → 模态窗必须在 `endFrame()` **之前**画。

### 平台移植纪律

- **Win32 垫片绝不能被运行时调用**：`src/port_win_shims.zig` 只为满足链接器。
  `exeDir()` 这类"看起来跨平台"的工具函数内部调了 `GetModuleFileNameW` 垫片 →
  **Release 下启动即崩**（Debug 凑巧无害）。→ 每个被垫入口都要用 `comptime` 隔开。
- **子进程拿不到 `DISPLAY`**：`std.Io.Threaded` 初始化时若不继承 libc `environ`，
  spawn 出来的 zenity/kdialog 里 `$DISPLAY` 为空 → 对话框静默失败。
  → `port_io.blocking()` 里显式继承 environ（附回归测试）。
- **`std.process.Child`（Zig 0.17）只有阻塞 `wait`**：没有 `tryWait`。
  → 非阻塞回收自己 `waitpid(pid, W.NOHANG)`；回收后把 `child.id` 置空，
  否则后续 `wait/kill` 会二次作用；fd 自己关。
- **`std.Thread.sleep` 在 0.17 不存在** → `std.Io.sleep(io, .fromNanoseconds(n), .awake)`。
- **取自身 exe 路径**：`std.process.executablePath(io, buf)`（= `/proc/self/exe`）。

### XDND 拖放

- 拖源侧必须 `XSetSelectionOwner(XdndSelection)`，否则对方取不到数据；
- `XdndDrop` 里 `XGetWindowProperty` 读 `text/uri-list`，`%XX` 解码；
- 落点用 `XdndPosition` 的根坐标经 `XTranslateCoordinates` 转客户区；
- **任何"没命中落区就静默 return"都会变成用户眼里的"拖进去没反应"** →
  至少给 toast / 走通配兜底。

### VST3 在 Linux

- bundle 内模块位置：`Foo.vst3/Contents/x86_64-linux/Foo.so`（Windows 是 `x86_64-win/Foo.vst3`）；
  裸 `.so` **只有位于 `.vst3` 目录内**才算插件（否则会把 `/usr/lib` 下普通库当插件）。
- 模块加载：Linux 用 `std.DynLib`（`dlopen/dlsym` + `GetPluginFactory`），
  Windows 继续用 `LoadLibraryW`（ANSI 版按代码页解路径，中文名会失败）。
- **永不 `dlclose` 插件模块**（与扫描 worker 的既有纪律一致）：插件后台/GL 线程在卸载后
  继续跑已卸载代码 → segfault。关闭编辑器同理：**只 unmap 不销毁**（`IPlugView` 留着，
  下次重开面板重新 map，更快）。
- **XEmbed**：插件窗口带 `_XEMBED_INFO` 属性说明它走 XEmbed。宿主需要
  `_XEMBED` ClientMessage：`XEMBED_EMBEDDED_NOTIFY`（`data.l[3]` = embedder 窗口）/
  `XEMBED_WINDOW_ACTIVATE` / `XEMBED_FOCUS_IN`，并处理对方的 `XEMBED_REQUEST_FOCUS`。
  （JUCE：`EMBEDDED_NOTIFY` 会触发它 `setParentWindow(data.l[3])`；它**接受合成的
  ButtonPress**——宿主转发点击正是这条路径；它不用 XShape 做点击穿透。）
- 转发合成事件给插件窗口时，`XSendEvent` 的 `event_mask` 用 **0**（投递给窗口所属客户端）；
  用具体掩码会在客户端没选该掩码时冒泡回父窗口 → 形成"转发→回父→再转发"的循环。

### AUR / 构建环境（WSL Arch）

- `makepkg` **不许 root** → 建 `builder` 用户（`sudoers.d` 免密），AUR 助手用它跑。
- `paru-bin` 可能链接了 `libalpm.so.15` 而本机 pacman 7.1 提供 `libalpm.so.16` →
  `error while loading shared libraries`。改用 `yay-bin`（同上风险，实测可用）。
- **AUR 拆分包（split package）的 git 仓库按 `pkgbase` 命名**，
  直接用 pkgname clone 会得到空仓库 → 用助手 `-S <pkgname>`。
- 有些 PKGBUILD 用 `$(xdg-user-dir DOWNLOAD)` 找安装包，而新建用户没有
  `~/.config/user-dirs.dirs` → 回退成 `$HOME` → 找不到文件。写一份 `user-dirs.dirs` 即可。
- 个别插件（如某些商业合成器）**安装包要用户自己登录官网下载**，AUR 只负责装；
  GitHub 上未必有 release。

## 跨平台/工程教训（与平台无关）

- **批量编辑被整体拒绝后，重发必须逐条清点**：只补报错那一条会留下"漏网之鱼"
  （症状：某处行为莫名不生效）。
- **周期量的取样点要贴着消费者**：`frame_dt_ns` 测在错误位置 → 整个动画"全局慢 N 倍"，
  极难从症状反推。
- **拖动类控件的钳制必须在手势尾部**：在每帧绘制开头钳制，会被随后写入的
  "未钳制跟随值"覆盖（症状：拖动时子窗口跑出面板/窗口）。
- **新弹层必须登记进"菜单开着"的判定**（否则层级/输入顺序不对）；
  固定底栏盖住列表时，命中判定要一并避让裁剪矩形（否则"点穿"）。
- **脏标记不要逐点手动 set**（散在几十处，漏一处就是"改了不提示保存"）→
  用状态比较/哈希统一推导。

## 工程流程纪律（构建/改文件）

- **`zig build test` 不分析 UI 代码**：测试只跟测试引用链（`main.zig` / `drawApp` / `view_*`
  的绘制代码不在链上）。→ **动过 `view_*` / `ui.zig` / `main.zig` 的改动，`zig build` 和
  `zig build test` 两个都要跑**（前者抓 UI 编译错、后者抓逻辑）。
- **新增带测试的文件，必须在 `main.zig` 末尾的 `test { _ = @import(...) }` 清单里登记**——
  否则那个文件的用例**静默不执行**（2026-12 实测：给 `view_wave.zig` 加了用例，
  `zig build test` 照样全绿，只因“总数没变”才发现它根本不在清单里）。
  自查办法：新用例跑完看**总数是否 +1**，不要只看“0 failed”。
- **永不用 PowerShell `Set-Content` / shell 重定向写源码**：曾把 `app.zig` 的行尾/切片写坏
  （症状：编译错误一片 + diff 全红）。→ 一律用专用编辑工具做定点替换；
  万一写坏，`git checkout` 回滚重做，别在坏文件上继续打补丁。
- Linux 构建**别把 `zig-out` / `.zig-cache` 放 9p 挂载上**（`/mnt/c`）：
  用 `--cache-dir "$HOME/.cache/sawdust-build"`，二进制再拷到 Linux 侧运行目录。
- **自动化点击测试的前提**：测试窗口必须在**最前**、且**用户没有同时在用鼠标/键盘**。
  否则会出现两类假阴性：① 别的窗口盖住测试窗口 → 点击落到别人身上；
  ② 用户一动鼠标就把 `xdotool mousemove` 摆好的指针抢走 → 拖动序列被扯断。
  → 脚本里先用 `xdotool windowraise/windowfocus`，每个点前用 `getmouselocation` 校验指针位置。
### 插件扫描：一个坏插件不能带走整批（2026-10 实测）

- **症状**：扫描时某个插件让 worker 崩溃，随后**列表里所有插件都消失了**（连之前扫到的也没了）。
- **根因两条**：
  1. 一次 worker 扫**全部**插件 → 崩在第一个（按字母序靠前）时，后面的根本没扫；
  2. 收尾时用本次 JSONL **整体替换**缓存 → 本次 0 条结果就把旧缓存覆盖成空。
- **修法**：
  - **一个插件一个 worker**（崩溃隔离），收尾时若该模块没有 `ok`/`err` 行 → 补一条
    `{"t":"err",...,"error":"WorkerCrashed"}`（管理器里显示"失败"而不是凭空消失），然后**继续下一个**；
  - 结果**累积**后一次性解析，并与旧缓存 `mergeMissingFrom`（同 path 以本次为准、本次没扫到的保留旧的）；
  - `discover()` 修正：**不存在的根路径直接跳过**（旧实现当裸文件 → 缓存里留下
    `/usr/local/lib/vst3`、`~/.vst3` 这类 `LoadLibraryFailed` 幽灵条目）；
    `root` 本身是 `*.vst3` 目录时按 bundle 解析（而不是遍历它的 Contents）。
- **附带**：新增隐藏 CLI **`--scan-plugins`**（启动后立刻跑一次扫描再退出），
  无交互修缓存/做自动化验证都用它。
- **实测**（`/usr/lib/vst3` 里 5 个插件，AIDA-X 在 `getFactoryInfo` 里崩）：
  修前 → 列表全空；修后 → `OB-Xf/Dexed/JC303/Vital` 4 个可用 + AIDA-X 标为 `WorkerCrashed`。
#### 编辑器输入：JUCE 插件为什么"点不动"（2026-10 实测结论）

- JUCE 的 `windowMessageReceive()` 里，**真实核心鼠标事件在 XI2 可用时会被丢弃**
  （`case ButtonPress/Release/Motion: if (!send_event) return;`），它只等 XInput2 版本；
  而 **合成事件（`send_event=1`）的 `ButtonPress` 是被接受的**（注释原文：宿主像系统托盘那样转发点击）。
- 实测：`JC303` 的窗口不吞事件 → 事件落到宿主容器 → 宿主转发**合成**事件 → **能改参数** ✅
  （证明"宿主转发"这条路在本环境可用）。
- `OB-Xf`/`Vital` 的窗口会吞掉真实事件（容器收不到）→ 宿主没机会转发 → **输入死掉**。
  修法：把**插件窗口的 input shape 清空**（`XShapeCombineRectangles(..., ShapeInput, 0 rects)`），
  事件穿透到宿主容器 → 宿主转发合成事件。实测 `OB-Xf` 因此**恢复可点** ✅。
- `Vital`（JUCE + OpenGL 自绘）仍不响应（同法无效）：它的 GL UI 可能还有别的门槛，
  待继续查（源码 `mtytel/vital` 已可获取）。
- ⚠️ **后续修正（重要）**：上面那层"清空输入区 + 转发合成事件"**最终被删掉了**。
  用户手动实测时点到 OB-Xf 里的一个链接按钮，**浏览器被打开**——证明**原生输入本来就是通的**，
  之前"0 条编辑"的结论来自**坏的测量口径**（初始化事件 + 窗口被盖住 + 指针被抢）。
  ⇒ 教训：**先做"删掉这层"的对照，再决定要不要引入复杂度**；自动化点击指标必须先排除
  "初始化事件 / 窗口被遮挡 / 指针争用"。
  （`vst_editor_x11.zig` 现在只剩：容器窗口 + XEmbed 握手 + 非致命 X 错误处理 + 事件抽干。）
- （历史记录）曾尝试的修法：每帧把**插件窗口的 input shape 清空**
  （`XShapeCombineRectangles(..., ShapeInput, 0 rects, ShapeSet)`）→ 真实事件穿透到宿主容器
  → 宿主用 `XSendEvent(mask=0)` 转发**合成**事件（JUCE 接受 `send_event` 的 ButtonPress）。
  - 必须**每帧**做：JUCE 在 `resized()`/可见性变化时会自己重设形状，做成一次性会被覆盖。
  - 实测：`JC303` 18 条、`OB-Xf` 10 条真实参数编辑（修前 `OB-Xf` 60 次密集拖动 = 0）。
- **Vital 仍不行，但原因变了**：它现在**能收到输入**（拖动/滚轮都送到了），
  但它的 GL 线程在 WSLg（MESA `DRI3 error`、纯软件 GL）下**会自己崩**：
  - 对照组（只开窗、完全不点）30~45s 内也崩；
  - 试过 `LIBGL_ALWAYS_SOFTWARE=1`、`GALLIUM_DRIVER=llvmpipe`、`MESA_LOADER_DRIVER_OVERRIDE` 都不解决；
  - ⇒ 结论：**WSLg 软件 GL + Vital 的 GL UI 不稳定**，需要在真 Linux 桌面/真 GPU 上验证。
    宿主侧能做的是：插件编辑器崩溃会带走整个进程（同进程内的插件没有隔离）。
### X11：`XDestroyImage` 会释放 `img->data`（double free 陷阱）

- **症状**：加了原生叠加窗之后，一旦窗口尺寸变化/被回收，进程 `double free or corruption (!prev)` → abort。
- **根因**：`XDestroyImage(img)` **会连 `img->data`（我们传进去的像素缓冲）一起 `free`**。
  代码里"`XDestroyImage(img)` 之后再 `c_allocator.free(pixels)`" = 同一块内存释放两次。
- **规则**：**销毁 XImage 之后绝不能再 free 那块像素内存**；只有在"没有 XImage 时"才自己 free。
  统一收口成一个 `overlayRelease()` 函数（本文件已这么做），并加了回归测试
  「x11: 镜像叠加窗 创建/缩放/隐藏/销毁 不崩溃」。
### 独立插件窗口：用户点"关闭"会把宿主一起打死（已修）

- **症状**：Linux 独立插件 UI 窗口点关闭后，**Sawdust 整个进程也消失了**；终端里先出现
  `X connection to :0 broken`，随后一串 `request=12/15/18/20` 的 BadWindow。
- **根因**：插件窗口现在是**顶层窗口**，窗口管理器提供"关闭"按钮；我们没声明/没处理
  `WM_DELETE_WINDOW` → WM 直接把窗口**销毁** → 插件（JUCE）在已销毁的窗口上继续操作、
  宿主也在 `pump()` 里继续查询它 → 连锁 BadWindow，最后 X 连接被拉断。
- **修法**：
  1. 创建容器窗口时 `XSetWMProtocols(WM_DELETE_WINDOW)` + `XSelectInput(StructureNotifyMask)`；
  2. `pump()` 收到 `WM_DELETE_WINDOW` → **只 `XUnmapWindow`（隐藏）**，绝不让 WM 销毁窗口
     （这是 `hideEditor` 的“软关闭”：用户只是暂时不看，不卸载实例）；
  3. 真收到 `DestroyNotify` → 把该窗口从容器表里摘掉并标 retired，之后不再触碰；
  4. 用 **MapNotify/UnmapNotify 跟踪真实 map 状态**（否则用户关掉后按钮状态不对，
     还会被“自动重新显示”逻辑立刻弹回来）。
### 关掉插件 UI 窗口后"又冒出一个新窗口"（已修，现已连"自动弹窗"一起删掉）

- **症状**：点面板按钮的"关闭"或点窗口自己的 × 之后，插件 UI 窗口消失一瞬又出现一个新的。
- **根因**：Linux 分支的"关旧开新"用的是 `owner != 目标` 判断：用户一关，`owner = null` →
  下一帧这句又把当前插件当成"新目标"，立刻 `showEditorAt()` 把它打开了。
- **当时的修法**：把"**目标**"和"**当前开着的**"分开记（`vst_editor_target` / `vst_editor_owner`）。
- **现行做法（2026-11，用户反馈后）**：**根本不再自动弹窗** —— `vst_editor_target` 已整个删除，
  独立窗口只能由面板顶部「打开插件 UI（独立窗口）」按钮打开（`util.pluginUiToggle`）。
  没有"自动打开"就再没有"自动弹回来"，`owner` 一个字段就够表达开关状态。
### 大数组字段写 `@splat(.{})` → `.rodata` 里白存一份整块镜像（已修，−475 KB）

- **症状**：某提交只加约 1k 行代码，`.text` 仅 +126 KB，`.rodata` 却 +485 KB（398 → 883 KB）。
- **根因**：`Ring.buf: [capacity]T = @splat(.{})` 是**字段默认值**（编译期常量），而
  `App.sched_events = .{}` 用到了它 → 编译器把整块"全默认事件"材料化进 `.rodata`，
  运行时再 memcpy 到 `.bss`。队列容量 4,096→16,384、事件 20→28 B，
  于是 80 KB 的队列变成 **448 KB** 的镜像（符号 `__anon_4795` = 458,776）。
- **修法**：默认值改 `undefined` + 启动时 `zeroed()`；安全依据是 `buf` 只在 `[read, write)` 被读，
  而该区间每格都必然已被 `push` 完整写过。
- **判别**：`.bss` 没涨而 `.rodata` 暴涨、且涨幅 ≈ "元素数 × sizeof" → 就是初值镜像。
- **详记**：口径矩阵、测量命令与检查清单见 `docs/resources.md` §六。

## 简化收尾（Linux 插件 UI 定型后）

定型为"**独立顶层窗口**"之后，前面三套试错方案全部成了死代码，已删除：

| 删除项 | 内容 |
|---|---|
| **镜像叠加窗**整套 | `window_x11.setOverlays/overlayOffset/Overlay`、`OverlayRect` 类型、`app.editor_overlays*`、`main` 里的收集/调用/调试日志（约 200 行） |
| **XShape 裁切** | `vst_editor_x11.setClip/repaintPlugin`、Shape 常量与 extern、`vst_host.setEditorClip` 的 Linux 分支、`clip_union/clip_settle_pending/clip_last_ms` 字段（约 120 行） |
| **诊断探针/实验** | `installXI2Probe`（XI2 投递探针）、`probePointer`、`detachToRoot`（reparent 实验）、`SAWDUST_XI2_PROBE` / `SAWDUST_EDITOR_DETACH` 开关、`build.zig` 里的 `Xi` 链接 |
| 冗余注释 | 两处提到"镜像叠加窗/XShape"的过时注释 |

**保留**（都还在用）：容器窗口 `create/show/move/hide/destroy`、**XEmbed 握手**、
非致命 X 错误处理、`WM_DELETE_WINDOW→隐藏` 与 `DestroyNotify` 安全处理、事件抽干 `pump()`、
`takeUserClosed()`（按钮状态同步）、`editorIsShown`/`setEditorVisible`/`showEditorAt`、
`lastPos`/`rememberPos`（关闭/拆除前记**全局单一**窗口位置，重建时回到同一处）。

规模变化：`vst_editor_x11.zig` **510 → 约 345 行**；`vst_host.zig` 减约 90 行。
验证：Linux **352 pass / 22 skip（374）**、Windows **370 pass / 3 skip（373）**，两端构建通过。

> 过程教训（写下来提醒自己）：用"标记区间批量删除"做重构很容易切掉相邻的类型/函数
> （这次就切掉了 `XEvent`/`Atom`/`setEditorClip` 函数尾部），**每删一块就该立刻编译一次**，
> 而不是一次删完再编。
### `clearRetainingCapacity()` 不是"释放"（插件扫描的内存泄漏）

- **症状**：Windows Debug 跑 `zig build run`，退出时 SafeAllocator 报两处泄漏，都指向插件扫描：
  - `startPluginScan` 的 `scan_mods.append(...)`；
  - `finishPluginScan` 的 `scan_json.appendSlice(...)`。
- **根因两条**：
  1. `clearScanQueue()` 用的是 `clearRetainingCapacity()` —— **只清长度、保留容量**，
     而 `scan_json` 累积的是整批插件 JSONL（可达 MB 级）→ **扫完还一直占着**（正是运行期的无谓常驻内存）；
  2. 扫描途中**退出程序**（或直接关窗）时没人释放队列 → 退出时泄漏。
- **修法**：`clearScanQueue()` 改用 `deinit()` + 置 `.empty`（连同容量一起还给分配器），
  并在 `main` 退出清理处（`killScanWorker` 之后）调用一次。
- **规则**：容器"用完即弃"时用 `deinit()`；只有"马上要复用、且复用规模相当"才用 `clearRetainingCapacity()`。
### Linux 上 `exeDir()` 返回 `"."` → 「单 exe 便携」失效（已修）

- **现象**：Windows 上 `<exe>/data`、`<exe>/data/fonts` 都正常（`GetModuleFileNameW`）；
  Linux 上却变成 `./data`（相对 **CWD**），用户必须"在某个目录里启动"才找得到数据与字体。
- **根因**：`exeDir()` 在非 Windows 直接 `return "."`——当年为修"Linux release 启动即崩"
  （`GetModuleFileNameW` 经垫片被运行时调用）临时加的守卫，一直没补真实现。
- **修法**：非 Windows 用 `std.Io.Dir.readLinkAbsolute(io, "/proc/self/exe", buf)`
  再 `dirname`。（注意 Zig 0.17 没有 `std.posix.readlink`，要用 `Io.Dir.readLinkAbsolute`。）
- **连带**：字体解析顺序重写为「`data/font.txt` → fontconfig → 系统已装字体（按名字逐个试）→ `<exe>/data/fonts/`
  → 任意一种系统字体 → 报错并给安装命令」，`<cwd>/fonts` **取消**。
### VSTi 的 panic（全 128 音高 note-off）**不得与本段真实事件同批**

- **现象**：循环回跳 / 播放中把游标点到 VST 音符开头 → 那个音符**不响**（内置合成器同场景正常，所以一开始误判成调度问题）。
- **诊断线索**：`SAWDUST_SCHED_LOG=1` 时跳转那一下打印 `[vsti-batch] n=129 on=1 off=128` —— note-on 和 panic 的 128 条 off 挤在同一批、同一 `sampleOffset=0`，插件（Vital）会把刚起音的音符立刻关掉。
- **修法**：panic **不塞事件批**，改由渲染路径用**本地数组 + 一次 1 帧的独立 `processInstrument` 调用**冲掉；乐器级与鼓组 VST3 层都要这么做。
  对应地把 `releaseAllVoices` 里的 VSTi 分支改成**置 `instrument_panic` / `kit_layer_panic` 旗标**。
- **注意**：第一版修法"暂存真实事件 → 清批 → panic → 冲 → 恢复"看似正确，实际因为 panic 会**追加**到已有批，把真实事件一起消费掉了（表现为 on 彻底消失）。本地数组方案没有这个陷阱。

### 惰性分配的状态容器：**所有入口都必须走同一个 ensure**

- **现象**：含 VST3 鼓组层的工程，保存后重开 → 该鼓组**完全没有声音**（插件 UI 能开、点钢琴键也没声）；在同一个鼓组里**新加一层 VST** 后，新旧两层立刻都有声。
- **根因**：`engine.kit_vsti[i]` 只在 `App.kitLayerAddVst3()` 里分配（`ensureKitVsti`），
  而**打开工程**的路径只调了 `ensureKitPool` / `ensureKitSampler` → `kitVstiState() orelse continue` 把整层跳过。
- **修法**：把 `ensureKitVsti` 放进**每帧的鼓组同步块**（与另两个 ensure 同处 = 设备暂停窗口），并用"是否含 VST3 层"做守卫避免纯合成器鼓组白占内存。
- **纪律**：这类"惰性分配的运行时状态"（池 / VST 状态 / 采样器）必须**新建、加载、自愈三条路径共用同一个 ensure**；漏一条就会出现"新建能用、重开就哑"。

### 二进制存档：**版本门控字段与 b64 字段的判定，读写两端必须同序**

- **现象**：含 VST3 鼓组层的工程，保存后重开崩溃：`persist.zig: binReadValue → @intCast` "integer does not fit in destination type"。
- **根因**：写端在"版本门控分支"里**也**判了 `isB64TextField`（`plugin_state`/`plugin_state_ctrl` 走 base64），
  读端的同一分支**没有** → 把 b64 当普通字符串读 → 从该字段起整条字节流错位 → 某处 `@intCast` 溢出。
  普通 VST 乐器/效果器的 `plugin_state` 没被版本门控，所以以前从没暴露。
- **修法**：读端的版本门控分支补上 b64 判定（与写端镜像）。
- **纪律**：`binWriteValue` 与 `binReadValue` 的**分支顺序必须逐条对应**；新增"特殊编码字段"时两边一起改。
  另建议：这类不对称靠**往返单测**（`toBinary` → `fromBinary`）兜底，目前该路径无测试覆盖。

### 保存后不要再用 `path`（use-after-free）

- **现象**：`Ctrl+S` 保存已有工程 → 偶发崩溃在 `setToastWith` 的 `bufPrint`（`memcpy` 读到野地址）。
- **根因**：`saveProjectToPath` 里 `app.setProjectPath(path)` 会 **free 旧 `project_path`**，
  而普通保存时 `path` 正指向它；之后 `setToastWith("已保存：{s}", .{path})` 就是读已释放内存。
- **修法**：改用 `app.project_path.?`（app 自己 dupe 的副本）拼提示。
### 共用控件的"每帧状态"必须由**每个调用方**各自设置

- **现象**：横向滚动条改成"点一下移一格"后，在**钢琴卷帘**里切网格（1/16 → 1/1）步长毫无变化，日志也只在播放列表视图里打印。
- **根因**：`ui.scrollbarTimelineEx()` 被**两个视图**共用（`view_playlist` 与 `view_pianoroll`），
  而"一格 = 多少像素"通过 `Ui.scrollbar_nudge` 传入——只给播放列表设了，钢琴卷帘没设，
  于是钢琴卷帘一直用**播放列表上次留下的旧值**（30px），看起来就是"固定步长"。
- **纪律**：给 `Ui` 加"调用方每帧必须设置"的字段时（`scrollbar_nudge`、将来的同类），
  **所有调用点都要一起改**；否则会退化成"跨视图串值"，而且因为值非零、看起来"生效了但不对"，最难查。
- 顺带：诊断日志放在某个视图的 `draw()` 里时，**只在该视图绘制时才会打印**——切到别的视图没输出，不代表值没变。

### 不要为了“隔离 hover”而**改写跨帧持存的输入状态**（`ui_input.mouse_x/y`）

- **症状**：文本框里**点一下就从第一个字符框到击点**；按住拖动时选区一直闪；
  拖选方向全错（改成“应该在框内定位光标”之后，修了两轮都没好）。
- **根因**：输入框打开期间，为了让 hover 不穿到下层，代码把
  `ui_input.mouse_x/y = -100000`（注释写着“挪到屏幕外”）——但 `ui_input` 是
  **跨帧持存**的：它只在**收到 mouse_move 事件**时才被写成真实坐标，而鼠标**不动就没有事件**。
  于是刚按下（鼠标自然不动）的那些帧，拖选逻辑拿到的坐标是 `-100000`：
  `local = -100000 - x + view_off` → `textIndexAtX(px ≤ 0) = 0` → **光标跳到 0**
  ⇒ 锚点（击点）不动、光标回 0 → **选区 = [0, 击点]**；鼠标一动坐标又变真 → 光标回来
  ⇒ 一动一停就是“闪”。
- **修法**：只污染**给 UI 的每帧副本**，不碰持存状态：
  ```zig
  const ui_mx: i32 = if (app.text_input.active) -100000 else ui_input.mouse_x;
  ui.mouse_x = i2l(ui_mx, scale);   // ✓ ui.mouse_x 本来就是每帧重建的
  ```
- **纪律**：`ui_input`（原始输入）与 `ui`（本帧快照）的区别就在这里：
  **想要“本帧视而不见”就改 `ui.*`；改 `ui_input.*` 会持续污染到下一帧**，
  而且只有用户**再次动鼠标**才恢复——这类 bug 的手感症状会全指向错误的控件。

### 控件 id 撞车：不会编译报错，表现却像别的 bug（已加自动检测）

- **症状**：把编辑区左侧按钮换成列表后，**每点一次「乐器音量」，自动化区就矮一截**。
- **根因**：列表项用 `ui.active_id = 7000 + ii`，第 3 项 = **7002** —— 正好是钢琴窗**分割条**的 id。
  分割条看到 `active_id == 自己` → 以为正在拖 → 每帧按陈旧的 `drag_start` 重算 `lane_h` →
  被 clamp 到最小高度。于是一个“看起来像高度算错”的 bug，实际是 id 撞车。
- **规则**：
  1. `active_id` 是**全局唯一命名空间**，必需“跨帧稳定 + 同帧唯一”；
     **不要用运行时自增**（弹窗/列表长度/窗口 z 序一变化，递增 id 整体位移 → 正在拖的控件会变成别人）；
  2. 一律用编译期派生的 id：`ui.claimActive(Ui.idOf("scope", 序号))`；
  3. 认领 `active_id` 走 `ui.claimActive()`：**Debug/ReleaseSafe 下同帧重复 id 会直接 panic 并打印**，
     不用再靠肉眼比对“怎么高度变了”。
  4. **新浮窗先查 `ui.zig` 的号段表再取号**（2026-12 实测又踩了三处：波形窗的标题拖动用了
     `9600`（= 敲击测速窗）、增益旋钮 `9700`（= 插件管理器窗口拖动）、通道框 `9701`（= 导出窗
     的“取消导出”）——拖波形窗会把另两个窗/按钮一起拖动）。
     目前已占用：`9800-9927` = **嵌入式 VST3 面板**（`9800 + slot`，slot ≤ 127）；
     `9930-9935` = 媒体重定位面板；`9940-9947` = 波形窗；98xx 以前别再拿。

## 值轴：一个“中间”只能有一个定义

按**离散刻度**（如 MIDI CC 的 8 的倍数）画横向参考线，同时又按**几何中线**另画一条“中线”，
两者不是同一条线：`64/127 = 50.394%` ≠ `50%`。面板越高差得越多（700px 可用高 ≈ 2.8px），
表现为“点落在一条线上，背后另一条线歪了”。反过来，若值域映射再带 4px 内缩，
0%/100% 到不了面板边缘，整体又会“悬空”。

**规矩**：值 → 像素的映射只有一处（`view_lane.yOf` / `valueOfY`），网格只有一处
（`view_lane.drawValueGrid`），等分用**归一化 1/8**，中线由等分里的 `k==4` 提供、不另画。

## 大文件行区间手术：写入前必须校验，失败就**不要写**

用脚本按行号搬代码块时，`RemoveRange` 成功而 `InsertRange` 抛异常，脚本会**继续执行**
后面的 `WriteAllText` —— 结果是把整段函数**删掉**（本项目实测：`view_lane.draw` 被删，
只能靠残留片段重建）。

规矩：
1. 改动前后都断言标记存在（`if ($idx -lt 0) { throw }`）；
2. **写完再改**：先算出完整的新内容，最后一次性 `WriteAllText`；
3. 复合手术（删+插）尽量用一次 `edit` 工具调用，或多步之间 `git stash`/备份；
4. 无 git 备份的新文件（未提交）尤其危险。

## ArrayList 元素指针：不能跨“可能改表”的调用

`ArrayListUnmanaged(T)` 的 `append` 会 realloc、`orderedRemove` 会搬移、`deinit` 会释放——
拿着 `&items[i]` 或 `try items[i]` 得到的指针，只要中间调用了任何**可能改动该表**的函数
（包括间接调用：右键菜单动作、模态确认、`removeXxx()`），指针就**悬垂**。

实战事故：`view_playlist` 先取 `autoCurve()`（仓库元素裸指针）→ 同一帧里右键删曲线 →
`removeAutoCurve()` 搬移+释放 → 随后 `view_lane.draw(指针)` → **段错误**
（回溯落在 `for (ps, 0..)`，`ps` 已是野内存）。

**规矩**：指针只用在“不会再改表”的短区间；跨过任何可能的增删，**重新解析**一次。
（若要长期持有，存 **id/下标** 而不是指针。）

## 菜单/弹层的绘制层：别画在“被自己屏蔽”的那一层里

菜单展开时惯例做法是把 `App.menuIsOpen()` 算进全屏模态（`prio = 900, modal = true`）——
这样菜单下面的按钮**不会**被同一个 `mouse_pressed` 再点一次。
但 `util.hitUI()` 在 `ui.input_blocked` 时恒返回 false，而窗口层（prio 1..n）**低于** 900：
**把菜单画在窗口层里 → 菜单自己也被屏蔽了，点了没反应**。

**规矩**（参看 `drawBpmCtxMenu` / `view_vst_auto.drawMenu`）：
1. 菜单本体在 `drawApp` 之后、`ui.endFrame()` 之前单独画（此时 `cur_prio = -1`、`input_blocked = false`）；
2. 菜单的打开状态必须加进 `App.menuIsOpen()`，否则会“穿透点到下面的行”；
3. 坐标夹回**屏幕**（不是窗口）——同一份代码可能被浮动窗口和嵌入式面板复用。

### `noteOverlayRect` 只给**菜单/弹层**，**不要登记整个窗口**

`ui.overlay_rects` 有两个用处：① `collectEditorCovers` 拿它裁切 VST 插件**子窗口**；
② `syncEmbeddedEditor` 的输入闸门 `setEditorEnabled(app.modal == null and ui.overlay_n == 0)`——
**只要有任意遮罩登记，插件编辑器就整块被禁用**。

所以"浮动窗口"**不能**整窗登记（实测 bug：一开 VST 参数自动化窗口，插件自己的 GUI 就点不动了）；
窗口之间的遮挡靠 `win_draw_info` 那一套（插件的子窗口会按上层的窗口矩形裁切）。
只有菜单/下拉/输入框这类**瞬时**弹层才登记。

### 用**左键**弹的菜单：必须加“刚打开”标记

“点菜单外 → 收起”通常判 `ui.mouse_pressed`。但若菜单是**左键**点开的，打开它的那一帧
`mouse_pressed` 仍为 true，而鼠标位置在菜单外（按钮上）→ 菜单刚出现就被自己的收起逻辑关掉
（实测：点开瞬间闪一下就没了）。**修法**：`menu_just_opened` 标记，那一帧只画不判。

## 绘制 + 命中写在同一个函数里：**绝不能塞进 `and` 的短路里**

`Ui.toggleSquare` / `splitterV` / `listItem` 这类控件函数**同时**画控件和返回“本帧被点”，
所以调用它们就是**绘制**。写成 `if (a and ui.toggleSquare(...))` 时，`a` 为假就**不画**——
实测 bug：轨道头静音开关写成 `if (in_row and ui.toggleSquare(...))`，
而 `in_row` 只在鼠标位于该行时为真 → **开关变成“鼠标悬停才出现”**（用户报：以前常显）。

**写法**：先无条件调用拿到点击，再门控点击：

```zig
const clicked = ui.toggleSquare(!muted, x, y, sz); // 每帧都画
if (in_row and clicked) { ... }                    // 只门控命中
```

同类：把“画”放在 `if (visible)` 里能省性能，但**可见性必须只由几何/裁剪决定**，
不能由 hover 决定。

## 缩略图/预览的横向坐标：用**绝对步换算**，别用“取整后的宽高按比例分”

片段内的音符预览曾经这么算（`view_playlist` 旧写法）：

```zig
nx = clip_x + trunc(s * clip_w / len); // ✗
```

`clip_w` 是 `round(右端) - round(左端)`，**带 ±0.5px 的取整误差**；`s/len` 再把它按比例
分配给每个音符 → 每个音符的位置都带一点误差，而误差的**符号随左端位置正负摆动**。
U=96 时代每步像素总是整数（无误差）→ 从没暴露；**U=3840 后每步像素变成 0.125 这类值**，
一拖片段左右边缘，整片音符预览就**抖 ±1px**（用户报“片段内音符预览有微小抖动”）。

**规矩**：预览/缩略图里的元素坐标直接用**绝对步**换算（`stepToPx`，与 `clipXW` 同一取整规则），
再用片段矩形**求交裁切**（`previewNoteSpan`）。这样坐标里不包含 `clip_x`/`clip_w`，
拖边缘时**逐像素不变**（已有回归测试：`片段内音符预览——拖左右边缘时逐像素不抖`）。
还有一个附属坑：音符的 `step` 是**样式内**步，必须先换成时间轴步
（`clip.start + (note.step - clip.offset)`）再换算。

## `LaneSet` 的几个"同 ch/inst 空间"查询：**必须显式写 `kind <= 1`**

`LaneSnap.kind`：0 = 音量、1 = 声像、2/3/4 = 插件参数（乐器 / 效果器 / 鼓组层）。
后三种参数的 `ch` 与 `inst` 字段**和音量/声像共用同一套空间**（乐器下标或通道下标），
所以 `contributionSmooth` / `countForChannel` / `baseOf` / `contribution` 里只写
`(l.kind == 1) == pan` 是不够的——`kind >= 2` 的 lane 会被当成"音量"一起叠加
（v2 就是这样：自动化一个 VST 参数会**连带改乐器音量**；v3 加了 FX/鼓组层后影响面更大）。

**规矩**：这几个推子/旋钮查询一律加 `l.kind <= 1`；插件参数走 `collectPluginParams(space, …)`。
回归测试：`audio: 插件参数 lane **不参与**音量/声像叠加`。

## UI 读"音频线程回传的原子量"：**每条传输路径都必须同步它**

`params.play_step`（音频侧步积分器位置）是 UI 画播放游标的**唯一数据源**。
它只在 `audio.renderBlock` 的两个分支块末被写：播放分支（推进后写）、停止分支。
**停止分支曾经不写** → 停止后它一直停在"上一块播放"的位置 → 下次起播的第一帧
UI 读到化石值，游标**在旧位置闪一下**再跳回开头（实测反馈；声音本来就是对的，
因为音频在第一块就用新锚点 `ref_step` 渲染了）。

**规矩**：这类"回传量"（`play_step` / `frames_played` / `sounding_*` / `out_peak`）
在**每条**状态路径上都要发布——尤其是"停止/暂停"这种看起来不需要推进的状态。
另外**起播**侧也要把锚点写进去（`App.togglePlayback` 里那句 `play_step.store(from)`），
否则 UI 会先按旧值画一帧。回归测试：
`audio: 停止态把步位置发布到 play_step` / `app: 起播把步积分器同步到起点`。

**附带教训**：播放/暂停曾经在**工具栏按钮**和**空格键**各写了一份完全相同的代码，
两处一起漏了同一句。现在统一到 `App.togglePlayback()`——传输控制只留一个入口。

## 自绘控件的**命中区**必须覆盖它的**绘制**范围（把手会溢出轨道半格）

`ui.sliderTint` 的把手是 12px 宽、**中心**跟着值走：值 = 0 时把手横跨
`[x−6, x+6]`，值 = 1 时横跨 `[x+w−6, x+w+6]` —— **两端的半截在轨道矩形之外**。
命中区若只写 `hit(x, y, w, h)`，用户把鼠标搁在把手露出的那半截上就会
"看不见 hover、按不动"（实测反馈：滑到最左/最右时响应"偏里"）。

**规矩**：命中区 = 绘制范围（本例：`hit(x−6, y, w+12, h)`），且**绘制与命中共用同一个
常量**（`slider_knob_w` / `slider_knob_h`），否则改宽高时两边又会对不上。
同理检查竖推（`vslider` 的把手高方向）。回归测试：`ui: 平推把手停在两端时，外扩的半截也能按住拖动`。

## "打不开"这类**阻断性**错误必须弹窗——Toast 用户是真看不到

旧 JSON 工程（v1–v5）在 v9 删掉 JSON 通道后确实打不开了，代码里本来也有提示——
但用的是右下角 Toast：**一闪就没**，用户的实际反馈是"程序坏了/文件丢了"，
压根没读到提示里的"用旧版程序转存"。

**规矩**：凡是**用户明确发起了某个动作、结果整件事没做成**（打开工程失败、升级失败、
导入失败），一律用**单按钮模态窗**（`App.setNotice`，`ModalKind.notice`：
标题 + 最多 4 行正文 + 「确定」）。Toast 只留给"做成了/可忽略"的告知
（已保存、已删除、已切换设备）。

顺带两条：
- 失败文案要写**下一步怎么办**（"请用旧版程序 V16–V18 另存为 .saw"），
  而不是只报错因（"NotBinaryProject"）；
- 探针只读**必要字段**：判断"这是不是旧版工程"用 `probeLegacyJsonVersion`
  （`version` + 工程键 `"clips"`/`"notes"`），不要真去解析整个工程——
  字段早就删了，解析"成功"也拿不到迁移所需的历史字段。
回归测试：`main: 打不开的存档 → 弹窗（不是 Toast）：旧 JSON / 非工程 / 版本过新 / 升级失败`。

## 浮动窗口置顶：**只能由一个地方**决定"提升谁"（否则一次点击会提升一串）

**现象**（实测反馈）：点击某个窗口，它自己确实到最上，但它**后方的窗口也跟着跑到第二层**，
原先最前面的那个掉到最底——层次被搅乱，多窗口摆开时很难受。

**成因**：每个窗口在自己的 `draw()` 里各自判 `util.inRect(鼠标) && ui.mouse_pressed` 就
`app.bringToFront`。一次点击 = `mouse_pressed` 只真一帧，但**光标下的所有窗口**都会各自提升，
且按 z 升序（绘制顺序）依次发号 → 最后拿到最大号的是"光标下最上层"的那个（看着没问题），
而**不在光标下**的窗口（包括原先最前面的）没有提升 → 被整体压下去。

```
A(50 前) B(49) C(48)；点 B∩C 的重叠区（不碰 A）
旧：C→51、B→52  ⇒ B(52) 顶、C(51) 第二、A(50) 最底   ← A 白掉一层
新：只提升 B     ⇒ B(51) 顶、A(50) 第二、C(48) 第三   ← 其余层次不变
```

**规矩**：z 序是**全局状态**，提升决策必须**全局唯一**——`main.drawApp` 里统一做：
按 z 升序建窗口表 → `raiseTopmostUnderCursor`（升序遍历取**最后一个**命中 = 最上层）→
只提升那一个 → **立即重排**（本帧就按新顺序声明层/绘制，不闪一帧）。
各窗口的 `draw()` 里**不许**再写"点我就置顶"；"打开即置顶"（新建窗口、按钮打开子窗口）
仍由打开方直接 `bringToFront`（它拿到更大的 z，自然在最上）。

**同一个坑的变体（悬停即置顶，实测于 2026-12）**：媒体重定位面板在自己的 `draw()` 里写了
`if (util.hitUI(矩形)) app.bringToFront(...)`——少了 `ui.mouse_pressed` 判据 → **鼠标扫上去就
跳上来**，其它窗口却是点击才置顶。修法：**直接删掉这一行**（媒体面板早已进 `wins` 表，
点击置顶由 `raiseTopmostUnderCursor` 管）。启示：`hitUI(...)` 是“鼠标在某矩形内”，
**不是点击**；想判点击必须自己加 `ui.mouse_pressed`，而“谁该置顶”根本不该在窗口内部判。

配套：窗口矩形表收敛成一个 `winRectOf(app, kind)`（层声明 / 裁切记录 / 命中判定共用），
避免三处各写一遍 switch 后漏项。回归测试：
`main: 点击窗口只提升最上层——其余窗口层次不变（回归：后方窗口不得被抬到第二层）`。

## 版本门控（`introducedVersion`）漏登记一个字段 = 整个旧档读不了

**事故**：V18 从旧工程升上来的 `.saw`（v8，带鼓组）在 automation 分支打不开，
弹「升级失败：存档无法解析」。逐字段跟踪读位置发现：读 `SavedDrumLayer` 时多读了 1 字节，
之后 `SavedOsc.unison` 变成 3 字节 varint、`waveform` 超 u8 → `CorruptProject`。

**成因**：`introducedVersion()` 按类型分段、段内 `return null`。`SavedDrumLayer` 的第一段
只登记了 v6 的 VST3/采样器字段，就 `return null` 了；**后面**那段给
`SavedEffectSlot or SavedDrumLayer` 登记的 `uid`（v9）永远走不到鼓组层 →
v8 档也去读 `uid` → 多 1 字节 → 全档错位。
**不带鼓组的工程看不见**（该结构只在鼓组层里被读到），所以之前验证的 v5–v8 真档全绿。

**规矩**：
1. **每个类型只留一个分支**，分支内的清单必须完整（含后续版本加的字段）；
   手工分多段时，“段的先后顺序”就是隐形的坑；
2. 给结构体加新字段时，**同一个提交**里补 `introducedVersion` 一行 + 两条测试
   （见下），别指望“往返测试能兜住”——**读写共用同一张表，漏登记是自洽的**，
   往返测试照样绿，只有真旧档（表错、字节对不上）才炸；
3. 真正的回归锁是这两条：
   - `persist: 版本门控——v9 新字段在 v8 档里必须全部跳过`（直接断言 `legacySkip`，
     **字节级不变量**）；
   - `persist: v8 档带鼓组层——读写对称（v9 的 uid 不得进 v8）`（断言旧档读回来的
     `uid == 0`，即“默认值”，而不是“写什么读什么”）。

附带小坑：`legacySkip` 里写 `comptime introducedVersion(...) orelse return false`，
全 comptime 实参的调用（测试里常见）会报
`function called at runtime cannot return value at comptime`——因为 `comptime`
把 `orelse return` 一起包了进去。改成 `comptime (introducedVersion(...) orelse 0)`。

## 右键菜单必须计入 `menuIsOpen()`——漏一项 = 菜单底下的推子会吃掉这次点击

**现象**（实测反馈）：混音台音量推子右键 →「恢复默认值」，**点好几次才生效一次**。

**成因链**（逐帧）：

1. `App.menuIsOpen()` 漏了 `mixer_win.ctx_vol` → `drawApp` 不声明那个全屏模态层 →
   `ui.input_blocked` 保持 false → 菜单底下的**推子 `hit()` 仍然为真**；
2. 点击菜单项那一帧：`ui.draggable` 先跑（推子画在菜单之前）→ 记下 `active_id` 与
   `drag_anchor`（**这一帧不改值**，设计如此）→ 然后菜单项把 `volume = 0.75` ✓；
3. **下一帧**：`active_id` 还挂着、鼠标还压着 → `new_val = rel - drag_anchor`（= 按下点的
   旧值 0.5）≠ 0.75 → 把值**顶回 0.5** ✗ 恢复默认值就"没反应"；
4. 只有当"按下+抬起"落在同一帧（`mouse_down` 已 false → `active_id` 当场清）才生效
   —— 于是表现为"点好多次才成功一次"。

**规矩**：
1. **每种右键菜单都要在 `App.menuIsOpen()` 里登记**（它同时管两件事：
   声明全屏模态层屏蔽下层、以及禁止"点击置顶"抢这一下）；
2. 菜单画在窗口层里的，**画菜单前要 `ui.input_blocked = false`**（菜单本体用裸 `inRect`
   收点击；上方控件已用 `hitUI` 被屏蔽）——漏了就是"菜单点不到"；
3. 本次补登记：`mixer_win.ctx_vol`、`rack.ctx_vol`/`rack.ctx_pan`、`auto_win.ctx_row`；
   `view_rack` / `view_auto_win` 补上对应的 `input_blocked = false`。
4. 回归测试：`app: menuIsOpen——每种菜单都必须计入（漏项会穿透下层）`（已扩到全部菜单字段）。

> 附注：这类"菜单漏登记"的**两种表现**都要能想到——(a) 点菜单同时点到下面的按钮
> （原来的注释只记了这一种）；(b) 下面的**滑条吃了点击并开始拖动，把菜单刚改的值顶回去**
> （本次这种；绝对定位的推子最明显，相对拖动的旋钮要鼠标抖一下才犯）。

## 音量的"基准值"曾经被当成 0（两条弯路，结论见「叠加语义定稿」那节）

**现象**（实测反馈）：给主通道音量链接一条曲线 → 播放**完全没声音**，推子却在跟着曲线跑。

**当时的两条弯路**（都已废弃，保留作历史）：

1. **dB 乘性律**（`gain = faderGain(基准)·10^(…)`）：`faderGain(0) = 0` ⇒ 基准 0 会把曲线乘成 0，
   永远静音；为了"拉到底能到静音"还把向下量程改成 60 dB，越改越绕；
2. **基准缺省 = 跟随静态推子值**（`LaneSnap.has_base` / `App.baseForTarget` / 建绑定播种）：
   解决了"链接曲线会跳音量"，但让"恢复默认值"显示成推子的位置（0.5）令人困惑，
   而且和用户的心智模型相反——他要的是**曲线直接就是推子位置**（最低点 = 静音）。

**最终方案**（见下一条）：位置域叠加 + 基准默认 0 + 深度默认 100%；
新绑定**不播种**、`恢复默认值` = 类型默认 0。相关符号（`has_base` / `default_vol_base` /
`baseForTarget` / `nudgeAutoBase` / `auto_db_span*`）**全部已删除**，别再按它们找代码。

**仍然有效的两条规矩**：
- **一条启用绑定都没有 ⇒ 用静态值**（推子可随便拖，不回弹）；
- 凡是"显示值"和"存储值"可能不同（自动化就是），两者不能混用——
  见「起手写回公式」那条（拖推子爆音的真凶）。


## 拖动时**别每帧改绑定**：位置域反馈环 = 一卡一卡 + 冲到 0/+5 dB

**现象**（实测反馈）：自动化启用后，播放中拖推子 → 声音一卡一卡；松手后音量变成静音
或 +5.0（两个钳制端）。

**成因**：为了让"拖动时推子跟手"，第一版做法是每帧把鼠标增量加到**绑定的基础值**上：
`b.base += (鼠标值 − 合成值)`。而合成值 = `b.base · 10^(0.6Σ)` —— 即**改了基础值，下一帧的
"旧合成值"就跟着变**，于是每帧一个大增量、带着钳制来回撞（一个反馈环），
听觉上就是增益在块边界疯狂跳（卡顿），并且很快撞到 0 或 1 的钳制端。

**规矩**：拖动期间的"手动优先"要做成**无状态的临时屏蔽**（touch），不要变成对数据模型的写入：
- `App.auto_drag_target`（`beginAutoDrag` / `clearAutoDrag`）；
- `autoValueFor` 在屏蔽期间直接返回静态值；
- `publishAutoLane` 在屏蔽期间**跳过**该目标的车道 → 音频用 `channel_gain`/`instrument_gain`
  的静态值（本来就有这条兜底）；
- 松手（`!ui.mouse_down`，在 `drawApp` 开头清）→ 自动化立即接管。
- 拖动只写**静态**值（和没自动化时完全同一条路径），所以不会引入新的写口。

回归测试：`automation: 拖动中「手动接管」——UI 与音频都暂不吃曲线，松手恢复`。

## 自动化的"叠加语义"来回改过三次——定稿是**位置域叠加**

时间线（都是实测反馈驱动，记下来免得再翻烧饼）：

1. **振幅域加性**（最早）：`值 = 基准 + Σ`，锥度还没做 → 同一深度在不同推子位置的实际 dB 变化差很多；
2. **dB 域乘性**（`gain = faderGain(基准)·10^(span/20·Σ)`）：同一深度在任何位置 = 同一 dB 变化，
   但代价是"曲线拉到底 ≠ 静音"：基准 0 会把曲线**乘成 0**（永远静音），
   基准 0.2 拉到底只剩 −20 dB；为救它又把向下量程改成 60 dB，越改越绕；
3. **定稿：位置域加性**（现在）——`值 = clamp(基准 + Σ, 0, 1)`，`gain = faderGain(值)`。

```zig
Σ贡献 = Σ（启用 × 深度 × 极性/反向处理后的曲线值）
基准   = Binding.base orelse Target.defaultBase（音量 = 0、声像 = 0.5、BPM = 0）
值     = clamp(基准 + Σ贡献, 0, 1)     // UI 与音频同一律
```

**用户要的默认映射**（深度 100% / 基础值 0）：曲线最低点 = **静音**、最高点 = **+5 dB**、
中点 = −7 dB；想换映射就改「基础值 / 深度」——这条把"曲线就是推子位置"讲明白了，
比 dB 乘性少一层心智负担，也不会出现"基准 0 把曲线乘没"。

配套（这几条与语义无关、都保留）：
- **一条启用绑定都没有 → 用静态值**（可手动拖，不回弹）；
- **拖动 = 手动接管（touch）**：拖动期间不发布该目标的自动化车道、不碰绑定，
  松手即恢复（详见「拖动时别每帧改绑定」那条）；
- **块边界增益平滑** `smoothChanGain`（τ 8 ms）——防止手动↔自动化切换的爆音；
- 推子读数显示**合成后的有效值**（不是静态值），`formatValue(.db)` 对 ≤ −60 dB 显示"静音"。

## 自动化下拖推子的爆音：**起手写回公式**用错了基准（不是平滑不够）

**现象**（实测反馈，描述本身就是关键线索）：自动化启用、播放中拖推子——
**每次拖动只爆一次**，而且不是在按下的那一刻，是"拖了一小会儿"之后；
爆过这一下，该次拖动后面就干净了；松手推子跳回曲线值那一下另算（用户可接受）。

**根因**：写回静态值用的是

```zig
mc.volume = clamp(mc.volume + (vol - vol_eff), 0, 1);   // ✗
```

`vol` 是**推子的显示值**（自动化下 = 基准 + 曲线），`mc.volume` 是**静态值**——
自动化驱动时两者**差着整条曲线**（例如显示 0.5、静态还是 0.75）。
于是起手第一次位移就把静态值写成 `0.75 + 0.02`，而音频此刻已经从"曲线车道"切到"静态值"
（手动接管）→ 增益从 `faderGain(0.5)` 秒切到 `faderGain(0.77)` = **咔**。
之后每一帧增量都基于同一个显示值累加 → 连续 → 不再爆。松手后车道回来 → 又跳一次（可接受）。
没有自动化时 `vol_eff == mc.volume`，公式恰好等价 → 所以"不开自动化就不爆"。

**正确写法**：写回**推子的显示值本身**（推子已经是"跟鼠标"的绝对位置）：

```zig
mc.volume = app.dragWriteback(vol_tgt, vol);   // = clamp(vol, 0, 1) + 开启手动接管
```

（同一坑在 4 处：混音台通道音量/声像、机架乐器音量/声像——都已改。）

**教训**：
1. "显示值"和"存储值"在自动化下**不是同一个数**——凡是要把显示值写回的地方，
   先问一句"这个基准是显示的还是存储的"；
2. 判断爆音来源时，**爆音的时机**是最强的证据：只在起手爆一次 = 一次性阶跃；周期爆 = 缓冲/调度；连续 = 限幅/削波。
3. `smoothChanGain`（跨块极点，20 ms）不是这个 bug 的解，但它仍留着：抹平**松手**
   和"车道重排/读档/改基准"这类外部阶跃，便宜且无副作用。

回归测试：`automation: 拖动写回 = 推子显示值（起手不能从曲线值跳回旧静态值——爆音根因）`。

## 「已链接但曲线为空」：UI 与音频**必须**同时回落静态值

**现象**（实测反馈）：点「新建曲线并链接」→ 曲线是空的，但 BPM 被钉在 **10 BPM**、
音量推子被钉在**静音**；而音量**实际听感没变**。

**成因**：`view_lane.evalAt` 对空曲线返回 **−1**，注释里写得很清楚——
「−1 = 无 lane（**调用方回落静态值**）」。音频侧遵守了（`publishAutoLane` 里
`points.len == 0 → continue`，不发布车道 ⇒ 用静态值）；**UI 侧没遵守**：
`autoValueFor` 在判断 `v < 0` **之前**就把 `any = true` 并取了基准（音量 0、BPM 0），
于是合成值 = `基准 + 0` → 推子画到 0（静音）、BPM 落到 `bpmFromNorm(0) = bpm_min = 10`。

**修法（两条一起）**：
1. **空曲线 = 不接管**：`autoValueFor` 只在“拿到 `v ≥ 0`”后才置 `any` 并取基准；
   新增 `App.isTargetDriven(target)`（启用 **且** 曲线有点）给绿色标记 / 参数只读 / tempo 接管用——
   “有绑定”（`isTargetBound`）和“在驱动”是两个概念，之前混用了；
2. **新建曲线 = 空曲线**（`addAutoCurveForTarget`）：曾经试过"自动播一个点 = 当前值"，
   但**我们猜不到用户想先在哪画**——自动插的点用户还得倒回去删（用户拍板：不播种）。
   有了第 1 条，"空曲线"本身就是安全状态：链接这一步不改变任何听感。

**规矩**：凡是“返回 −1/空表示没有数据”的契约，**所有调用方**都要显式处理；
一个函数在 UI 和音频各有一份等价实现时（`autoValueFor` vs `publishAutoLane`），
两边对“空数据”的判定必须对拍测试锁在一起。

回归测试：`automation: 空曲线不接管——UI 与音频一致（不跳静音 / BPM 不落到 10）`、
`automation: 新建曲线并链接 → 曲线**为空**、参数不接管（用户自己决定在哪画）`。

## 声像曾经有 **3 套表示**——已在 v9 收敛成 0..1（一个声像域）

**现状（定稿）**：声像在全项目只有 **0..1**（0.5 = 居中）：`model.Note.pan`（f32）、
`MixerChannel/Instrument.pan`、`synth.NoteEvent/SchedEvent.pan`、自动化曲线 Y 轴、
存档字段全都同一个域；显示一律两位小数（`0.50`），右键“输入值…”也输 `0.34`。

**历史（别再退回去）**：通道/乐器显示 `L100…C…R100`、**音符声像显示 `L64…C…R63`**
（MIDI 0..127 直接拿来用）、内部又是 0..1。三套表示之间的换算已经出过真 bug：
MIDI 导入 CC10=64 → `64/127 = 0.5039` → 按 L/R 百分比四舍五入后显示成 **`R1`**——
一个"居中"的音符显示成偏右。

**规矩**：
1. 一个概念只留**一个域**，显示单位可以换（dB / 百分比），但**存储与换算必须唯一**；
2. MIDI 只是**边界换算**：`model.panFromMidi`（64 → **精确 0.5**）/ `model.panToMidi`（0.5 → 64），
   导入 CC10、读旧存档（v5–v8 是 i32 0..127，见 `changed_fields.legacy_scale`）、导出 CC10 全走它们；
3. 旧别名（`L30`/`R30`/`C`）已按用户要求**废弃**：输入只认数字，避免"两套语义并存"。

## UI 缩放（2026-11 重做）：三个值得记下来的坑

**① 滚轮上限用"滚动后的坐标"算 → 滚到底自动回弹**
症状：滚到最底看到最后一行，视图又跳回去一两行。根因是内容总高 `content_h` 用布局后的
`yy` 算，而 `yy` 已被 `-scroll` 偏移过 → `scroll ↑ → yy ↓ → content_h ↓ → 上限 ↓ → 被夹回`。
正确写法：`content_h = (yy - content_top) + scroll + 16`（把偏移加回来，与 scroll 无关）。

**② 裁剪只影响绘制，不影响命中 → 滚到标题栏底下的条目能被点到**
`pushClip` 裁的是画，`hitUI` 判的是坐标。条目滚出可视区后看不见，但点标题栏拖动会连带触发它。
解法（复用文本框 hover 独占那套）：指针不在内容区时，把**这一帧的 `ui.mouse_x/y` 挪到屏外**，
画完恢复。注意别在 `active_id != 0`（拖滑块中）时也禁，否则滑到外面值会甩到端点。

**③ 窗口最小尺寸设得比"逻辑屏幕"还大 → 高缩放下按钮出屏**
`clamp(h, min_h, max(min_h, h - 20))` 在 `h - 20 < min_h` 时会把 `max` 也顶到 `min_h`，
于是窗口比屏幕还高、底栏按钮看不见。修法：`min_h` 必须足够小（设置页 240 / 帮助页 180），
内容区可滚动、底栏固定——两者结合才能在 400% 下仍然可用。

> **变体（“最小宽 = 内容自然宽”）**：帮助窗「关于」页为了让最长那行版权不换行，把
> 最小宽取成三列实测自然宽（约 600+）。直接这么写会重现上面这个坑（缩放后宽出屏幕、
> 右边永远看到不了）→ 实际是 `min(自然宽, max(360, scr_w - 20))`：
> 正常屏幕上正好自然宽、不换行不裁字；屏幕实在小时退化成“装进屏幕、右侧裁点字”。

## Windows：改**分辨率**不会触发 DPI 变化（别再去"修"一次）

用户实测反馈："1080p 改成 4K，程序没变大"。这不是 bug：`GetDpiForWindow` 与
`WM_DPICHANGED` 报的都是**系统缩放百分比**（DPI），不是像素密度；分辨率从 1080p 换到 4K
而缩放仍是 100% 时，DPI 两次都是 96 → 我们算出 1.0，**与所有 Windows 程序一致**
（4K@100% 天生一切很小，要变大就在系统里设缩放）。

运行时跟随该走 `WM_DPICHANGED`（换显示器 / 改缩放 / 改分辨率**若导致 DPI 变**都会来），
`wParam & 0xFFFF` = 新 DPI，`lParam` = 系统建议的新窗口矩形（照它 `SetWindowPos` 以保持逻辑尺寸）。
X11 侧没有这个消息，靠 `RESOURCE_MANAGER` / `_XSETTINGS_SETTINGS` 的 `PropertyNotify`。

## 撤销/读档把乐器“换出 VST3”时必须退役实例（2026-11 用户实测 bug）

- **复现**：新建工程 → 把自带减法合成器换成 Vital → 打开自动化参数表（能看到 Vital 的参数）→
  在操作历史里点回“新建”→ 乐器已经变回减法合成器，**参数表里还是 Vital 的参数**。
- **根因**：`applySavedInstrument` 只处理了“**换插件**”（`si.kind == 2` 且路径变化 → `retirePlugin`），
  没处理“**换走插件**”（存档 kind = 内置合成器 / 鼓组）。于是 `inst.kind` 回到了 `.synth`，
  但 `inst.plugin` 仍指着 Vital：`slotPlugin()`（参数表/面板/同步全靠它）照旧拿到 Vital，
  实例也永不释放（不 `retirePlugin` 就没人管它，音频线程可能还在跑它的 process）。
- **修法**：非 VST3 分支必须先退役 + 清 `plugin_path_len` + 清 pending/失败退避——
  与 UI 路径 `changeInstrumentKind` 同一套清理。
- **测试**：`app: 撤销“换成 VST3”后旧实例必须退役——参数表不得再看到插件参数`
  （`zig-out/bin/zig_vst3_sine_synth.dll`；无插件/非 Windows → skip。故意禁用修复时该用例\.FAIL）。
- **推广（同类不变式）**：任何“把槽位从插件改回非插件”的路径都必须退役实例。
  目前 `changeInstrumentKind` / `relocate*` / `applyVst3Instrument` / 效果链重建（`importMixerChannels`
  整链重建后统一退役旧槽）/ 鼓组层（`importDrumKit` 救援表 + 未用到即退役）都已覆盖。

## 存档：`u64` 字段写不进去（varint 第 10 字节被提前判超限）

- **症状**：给存档加了 `u64` 指纹字段后，某个工程保存一下就读不回来了，报 `VarintOverflow`；
  而且不是每次都坏——跟哈希值有关。
- **根因**：`BinReader.varint()` 的守卫写成 `if (shift >= 56) return VarintOverflow`。
  64 位 varint 需要**最多 10 字节**，第 10 字节在 `shift == 63` 上——旧逻辑把它当溢出。
  于是“最高位为 1”的 `u64`（约一半的哈希值）一律读不回来。
- **修法**：`shift == 63` 那一轮单独处理——只有最低位有效（`b & 0xFE != 0` 才真溢出）。
  向后兼容：已有存档的 varint 都 < 2^63，字节流不变。
- **教训**：**加 `u64` 字段前先把 varint 的边界跑一遍**（写端是标准 LEB128，读端少一位）。

## 媒体路径：绝对为主、相对为辅，但**相对命中必须验指纹**

- 背景（用户拍板）：他经常挑单个 `.saw` 到处放，而采样文件几乎不动 →
  **绝对路径优先**（旧实现是“在工程目录内就存相对”，反而造成“一摞工程就丢音频”）。
- 但**不能只存相对**：整份工程被拷去别处 / 换盘时相对也没用 → 绝对/相对/指纹**三者都要**。
  （v13 起相对只留一种表示：`SavedPathAnchor` 列表的 `project` 项；v12 的 `*_rel` 已删——
  两者是同一份信息的两种存法，留着只会漂移。）
- **相对命中必须过指纹**（`fp` = 文件字节的 xxh3-64）：否则“新位置下同名文件”
  会被悄悄当成原文件（换错采样比“没找到”更可怕）。旧档 `fp = 0` → 无从校验，采信。
- 拼路径要**规范化**（`joinAbs` 消 `..`/`.`）：否则同一个文件会出现
  `C:\a\..\b.wav` 与 `C:\b.wav` 两种字符串，`findAssetByPath` 去重直接失效。

## 导入任务：**必须按目标取消**，且 uid 会被套鼓预设复用

- **症状**（2026-12 实测）：鼓组里还有几个采样在加载，这时换一套套鼓预设 →
  加载完成后那几个垫里是**旧预设的采样**，与当前预设不符。
- **根因两半**：
  1. 删/换层的路径（`importDrumKit` 第 ② 步清空、`kitLayerRemove`/`kitPadRemove`、
     `deinitPadContents`/`deinitDrumKit`、换乐器类型、删乐器）**从不取消导入任务**；
     `Manager` 只有 `cancelStyle`/`cancelAll`，没按鼓组层的入口。
  2. 套鼓预设会**原样复用层的 uid**（`exportDrumKit` 存 `layer.uid`，`importDrumKit` 抄回去），
     而导入任务的寻址键正是 `(instrument_uid, layer_uid)` → 旧 job 跑完就“精准”
     命中了新预设里的那层，把旧采样灌进去；连带把 `fp/file_bytes/dur_ms` 写成**旧文件**的，
     并提前把 `importing` 抹成 false（“导入中 42%”提前消失）。
- **修法**：`Manager.cancelTarget` / `cancelInstrument`（**目标级**：只摘目标，
  `job.targets` 空了才丢/喊停——`enqueue` 会把同路径的多个目标合并成一个 job，
  整 job 取消会误杀共享同一采样的其他目标）；所有删/换层/换预设/换乐器类型的地方都接上；
  `attachAssetToTarget` 再加一道**路径对账**（陈旧结果一律丢弃）。
- **教训**：这类“异步结果落到已经换了身份的目标上”的 bug，光靠“取消”永远漏——
  **结果投递时再验一次身份**（这里的身份就是路径；其它地方可能是 uid/下标）。
  回归测试：`导入取消按目标` / `换套鼓预设` / `陈旧导入结果` / `删样式不误杀`。

## 媒体重定位的匹配：**五条线索的 AND 子集**，不要退回到“优先级阶梯”

- 用户拍板的模型（2026-12 定稿）：**指纹 / 名称 / 尺寸 / 时长 / 后缀** 五个勾选框，
  候选必须**同时满足所有勾上的条件**；用户可以只勾一项（面板会提醒“筛不出东西”）。
- 曾经走过两条弯： ① 硬编码的优先级阶梯（指纹→同名+尺寸→同名）——用户看不出“系统放宽到了哪一档”；
  ② “兜底勾选”（扫描时算不算同名 与 显示时算不算数 用了同一个开关）——同一番意图出现两种状态。
  现在：**勾选一变就对表做一次同步过滤**（几毫秒，不重扫），只有一段匹配代码 →
  “面板里勾选” 与 “按这个状态重扫” 必然一致。
- **缺数据 = 不满足**（不做特判/不跳过）：旧存档没有 `尺寸/时长/指纹`，勾了这几项它们就永远
  匹配不到——行内写清原因并指出“取消勾选即可”。**不要给它开隐式旁路**：
  否则同一组勾选在不同行上语义不同（A 行是 “名称∧尺寸”、B 行只剩 “名称”），用户永远猜不出当前规则。
- **时长存原生毫秒**（`Header.durMs()` = `total_frames * 1000 / native_sr`），不能用引擎帧：
  引擎采样率一变（或用户改采样率）就会差一截。资产侧没有总帧数时用 `frame_count`（引擎帧）
  除**引擎**采样率，两者是同一个量（所以 `App.assetDurMs` 才对）。
- **阶段 ②/③ 按勾选决定跑不跑**：默认（名称+后缀）扫描**基本不读文件内容**——
  这既是对机梳盘用户的保护（不把整个磁盘拖满），也让“扫一下看看”变成零心理负担。

## 扫描线程：**一**个就够，锁只能抱住“表”

- 用户提问促成的决定：机械盘上多线程顺序读 = 磁头乱排队，**整台机器都卡**；SSD 上单线程也够。
- 锁（`MediaRelocate.mutex`，一个自旋锁）**只能抱住表结构的增/改**（微秒级）：
  `probeFile`/`hashFile` 这种读文件的操作**必须在锁外**——否则 UI 切勾选时会等整个文件。
- 用自旋锁而不是 `std.Io.Mutex`：后者的 `lock/unlock` 要 `io` 参数，而单测里的 App 不一定有 io。
  临界区全是微秒级，自旋不会浪费 CPU（等久了会 `Thread.yield()`）。
- 让**UI 只读原子量**画进度（`files_n`/`cursor_n`/`dirs_n`/`skipped_n`），不去抢锁；
  跳跃阶段也靠原子（`scan_stage`）。`stopMediaScan` 会**join** 线程——所以只能从 UI 线程调。

## 置顶浮窗：**必须 `ui.declare()` 自己那层**，否则点击穿透到下层

- **症状**（2026-12 实测）：浮动窗口（当时是媒体重定位面板）打开时，点里面的空白处 / 按钮，
  会在它后面的播放列表、钢琴卷帘里**放片段、放音符**。
- **根因**：窗口用 `beginLayerNoClip(...)` 画在高层，但**帧首少了一句 `declare`**。
  层系统的输入屏蔽（`input_blocked`）只看 **declare 过的层矩形**：没声明 = 下层不知道
  上面盖了东西 → `hitRect`/`hitUI` 照常返回命中。绘制顺序解决不了输入，**两件事要成对写**。
- **修法**：进 `wins` 表（自动得到 prio + declare + 点谁置顶）。**默认就进 `wins`**——
  2026-12 用户拍板：连波形窗都从“永远置顶”改成了普通浮窗（之前它会一直盖住别的窗口）。
- **推广**：新加浮窗时三件事一起做—— ① `wins` 表 ② `declare` 矩形
  ③ `raiseTopmostUnderCursor` 里的命中归属；少任何一件都会出现“看得见但点不中/点穿了”。
  **默认进 `wins`**（点谁置顶）；“永远在最上面”要用户明确认可——目前**没有任何窗口**这么干。
- **另一条同类坑（拖动贴边内容漂移）**：窗口坐标必须**在 `windowChrome` 之前**取值
  （调音台/机架都是这个写法）。`windowChrome` 拖动时把 x/y 写成“鼠标 − 抓取偏移”的
  **未钳制值**，钳制靠下一帧的 `clampWindow`；若先拖完再取，内容用未钳制坐标、
  外壳用钳制前坐标 → **窗口贴边停住，里面的内容还在跟着鼠标跑**（媒体面板实测）。

## 删/改字段时：`removed_fields` / `changed_fields` 登记**没运行时校验**，但没登记就是“打不开别人的档”

- 背景：v13 把 v12 的 `*_rel` 删了（与锚点表的 `project` 项重复）。当时误以为 **v12 未发布**，
  所以连 `removed_fields` 都没登——结果**用户的 V34 工程全部打不开**（`CorruptProject`，
  报在 `SavedDrumLayer.synth` / `SavedInstrument.sf2_path`… 这类“后面才出现的字段”上）。
  实际上 **v12 就是 V34 正式发布版的格式**（`binary_version = 12` 是 V34 引入的）。
- 修法：给三个真 v12 字段加 `removed_fields`（`added_in=12 / removed_in=13`）：
  `SavedDrumLayer.asset_path_rel`（before `fp`）、`SavedAudioStyle.path_rel`（before `name_custom`）、
  `SavedInstrument.sf2_path_rel`（before `kit`）；`binReadRemoved` 新增“字符串只跳过不分配”分支。
- **自己又踩了一次的坑**：第一版把 v13 开发期才存在的 `plugin_path_rel` 也当成 v12 字段登了 →
  读 v12 时**多跳一个字符串** → 错位更靠后（从 `synth` 变成 `sf2_path`）。
  → 新守卫测试 `persist: v12（V34）媒体字段清单——removed_fields 必须刚好补上……`：
  硬编码 v12 字段清单，**多登少登都报错**。
- 心得：**“未发布”不能靠记忆断言**——先在旧 exe / 旧档上验一遍（`Sawdust.exe --check-save=<档>`），
  再动字段。代价：v12 的 `*_rel` **值被丢弃**（只剩绝对路径；失效则进重定位面板）。

## 锚片段是**值快照**：改任何片段几何都必须 `anchorFollow`

- `piano.origin` 存的是片段的**值副本**；`patOriginClip()` 用 `(track,start,len,offset,pattern)`
  在模型里找“同值片段”，找不到 → 退化到**该样式最左片段**。
- 所以只要改了片段的几何又没调 `App.anchorFollow(before, after)`，锚就静默失效：
  白环 + 钢琴窗“窗外暗区” + 循环区域映射一起掉到最左片段。
  已知的坑：拖动/拉伸预览（已有特例）、批量拉伸、Ctrl+Q 量化、以及 v13 的
  **片段随音符自动加长**（用户实测：“在窗外写音符 → 暗区回缩、白环跑到最左片段”）。
- 回归：`app: 片段自动加长时锚快照跟着长（暗区/白环不掉到最左片段）`。

## 鼓组池/状态按**乐器下标**寻址：删乐器要“先销毁当前格 + 三张表同步左移”

- **现象**（2026-12 用户实测）：退出时 SafeAllocator 报
  `leaked … len: 168320`，分配点是 `App.ensureKitPool`。
- **根因**：`gcKitPools` 的“删除位移”分支只把 `kit_chunks` 左移、尾巴置 null——
  被删乐器那格的池指针**直接丢掉、没 destroy**；而退出时 `engine.freeStorage`
  只能释放“还在表里”的，于是漏。另外 `kit_vsti` / `kit_sampler` **根本没位移**，
  删中间的鼓组后剩下的乐器会错拿别人的 VST3/采样器层状态（同一处隐患）。
- **正确顺序**（每次删除位移）：
  1. `destroy` 掉 `idx` 处**三张表**各自的对象（= 被删乐器的）；
  2. 三张表**一起**左移一格（`shiftPtrsLeft`），尾巴置 null。
- **不变式**：`engine.kit_chunks` / `kit_vsti` / `kit_sampler` 的下标 == 乐器存储下标，
  三者**必须同生同灭**；任何“只改一张表”的代码都是 bug。
- **回归**：`app: 鼓组池生命周期——删鼓组乐器要释放它的池（SafeAllocator 泄漏回归）`
  （两个鼓组乐器 → 删第一个 → 第二个的池应左移到 0、第一个的池必须已释放）。

## 音频：**引擎帧** vs **采样帧**——一步算错 = 片段只响 1/6（2026-12 用户实测）

- **复现**：`src/testdata/tiny_vorbis.ogg`（1 s / **8 kHz** / 单声道）拖进播放列表 → 点播放只响
  约 0.17 s 就静音；但同一文件在**波形窗试听**正常，导入**鼓组采样层**也正常。MP3 夹具
  （44.1 kHz）听不出问题。
- **根因**：`audio.clipSpan` 的“可听时长”算错域——
  `tlen_n = tlen × ratio`（采样帧）又被当成**引擎帧**用：
  `tlen_play = tlen_n / speed`。ratio = 原生率/引擎率 = 8000/48000 = 1/6，
  于是片段只播 1/6 就停了（后面的渲染块 `clipSpan` 直接返回 null）。
    - 试听/鼓组采样层不用这条路（它们用 `engFrames()` + `× kr` 自己换域）→ 正常；
    - MP3 夹具 44.1 kHz → ratio 0.919 → **只短 8%**，继续藏了一年多。
- **修法**：可听时长就是 `tlen / speed`（`tlen` 本来就是引擎帧）；`ratio` **只在取样时**乘：
  `step = speed × ratio`（每引擎帧前进多少采样帧）、`pos0 = trim_start × ratio`。
- **顺带修**：`SampleData.engFrames()` 原本是**截断**，f32 的 ratio 让“1 s”变 47999 帧 →
  所有时长端点差一帧；改成 `@round`。
- **测试**：`audio: clipSpan……`（补 ratio 0.5 / 1÷6 的尾段回归）+ 
  `app: 8 kHz 素材的音频片段在 48 kHz 引擎里**响满整段**`（走真路径到播放表行）。
- **推广（不变式）**：`clip.trim_*` / `clip.len` / `style.frames_hint` / `engFrames()`
  全部是**引擎帧域**；只有 `SampleData` 内部的 `frame_count`/`frames` 是**采样帧域**。
  跨域时只有两个地方会出现 `ratio`：取样（`sampleStereoAt` 的 pos/step）与峰值桶换算。

## 钢琴卷帘“重合提亮”：**只算当前乐器**，而且不能要求“完全相同”

- **用户要的效果**（V35 实测）：同一个音高行上有两个音符，**只要水平有重合的那一段就变亮**
  （“多一层墨亮一层”）；**不完全相同也算**（长短不同、起点不同，重合那截亮）。
- **三个曾经踩错的坑**：
  1. 第一版按 `(step,len,pitch)` 数“完全叠住的音符个数”→ 部分重叠的两个音符毫无反应；
     而且计数**扫了整个样式（不分乐器）**→ 别的乐器的同名音符会把当前乐器“点亮”，
     用户一眼就看出来不对。→ 现在只统计 `app.piano.visible_notes`（由 `forEachInWindow`
     按 `app.sel.instrument` 收），所以天然只有当前乐器。
    2. 想用**不透明度**表示力度：本区背景不是纯黑、还有竖向网格线 → 半透明会透出网格，
       读成“发虚/禁用”而不是“力度小”；而且 `fillRect` 会从 memset 快路径降级成逐像素混合。
       → 只用 `render.scaleRgb` 调**亮度**（不动色相），颜色语义（静音灰 / 选中橙 / accent）不变。
    3. **同一个音符被 `forEachInWindow` 返还多次** → 绘制端把“同一颗音符又出现一次”当成
       两颗重叠 → 该音符莫名比同力度的其它音符亮一档（用户实测：“同力度音符在不同位置亮度不同”，
       而且确定没跟其它音符重叠）。根因在**桶索引**：`ensureNoteIndex` 把跨桶长音登记到它覆盖的
       **每个**桶，而 `forEachInWindow` 逐桶扫、不查重 → 同一下标被回调多次。
       → `forEachInWindow` 里加“**只认起始桶**”（`divFloor(n.step, bucket_units) == b`），
       不会漏：窗口重叠判定保证 `start ≥ step_lo - max_len`，起始桶必在 `b0..b1` 内。
       另在提亮处加 `lo.ni == ni → continue` 做防御（上游重复不应变成“重叠”）。
       回归测试：`note_preview: 跨桶长音只被返还**一次**……`（先写成复现失败的版本再修）。
- **实现**（最终形态）：不再“先全画完再补提亮”，而是**按层级画**——走 `draw_order`，
  每颗音符：填充 → 跟**已经画过的（更低层级）**同音高音符求交、重叠段提亮（上下各内缩 1px）
  → 描边（画在提亮后，补回被盖住的自身左右边）→ 音名 → 收进 `visible_notes`。
    - **只认“下层”** → 上层音符的颜色/描边/音名天然盖住下层（用户要求：“在上面的音符
      应该把下面音符的音名盖住，而不是透出来”）。
    - **提亮段上下各内缩 1px**（`ny + 1, kh - 3`）：`strokeRect` 是**向内**画 1px 环，
      不内缩就会把描边行也涂亮 → 那段看着比同一行的其它音符“高”一节（用户实测反馈）。
    - 音名必须**紧跟自己的填充**画（不能最后统一画），否则下层音名会浮到上层音符上面。
- **性能**：候选音符走已有的**桶索引**（`forEachInWindow`，只扫可见步域窗口）；
  一键回扫前先查 `visible_max_end[pitch]`（该音高已画过的最大右端点）——
  连它都没探进来就不可能重叠，**绝大多数音符一次比较就过，不扫**。
  热度循环里只乘 3 个通道（`scaleRgb`），无分配（`visible_notes` 容量跨帧复用）。
  力度→明度是 **comptime 查表**（`vel_bright_lut`，运行时零 `pow`）。
- **参数**：`vel_bright_lo=0.5`（力度 1 也看得见）、`vel_bright_hi=1.1`（用户实测值；
  >1 会让最亮的音符比主题色更亮、各通道截顶后颜色略向白偏）、
  `overlap_bright_step=0.18`、`bright_max=1.35`——约束是
  **`vel_bright_hi + overlap_bright_step ≤ bright_max`**，否则重合提亮被封顶吃掉、等于没有。
  宽度 ≤2px 不调亮度（太细只会显得脏）。
- **测试**：`view_pianoroll.test.pianoroll: 音符亮度……`（力度单调/重合更亮/封顶）、
  `……水平区间求交……`（部分重叠/包含/相等/贴边不相交）、`renderer.test.renderer: scaleRgb……`。

## 效果器状态盒（`FxBox`）：退役时必须**连音频侧发布指针一起摘**

- **现象**（V36 开发期用户实测）：单个实例里反复"打开工程 A → B → A → …"，
  切 3～4 次后**崩在音频线程**：`audio.zig` 的 `switch (box.kind)`，地址是个野指针
  （`0x2830adcb820` 这种）。
- **根因**：`Params.fx_ptrs[ch][slot]` 是 UI 每帧发布给音频线程的裸指针，指向堆上的
  `FxBox`（延迟盒 768KB）。换工程时旧链的盒进了**退役列表**（`retired_fx`，30 帧后销毁），
  但**只退了役、没把发布指针摘掉**：
  1. 新工程的链更短（`effect_count` 变小）→ 那几个槽不再被同步，指针就一直悬着；
  2. 30 帧后盒真销毁（Debug 分配器对大块直接 unmap）；
  3. 再切回去时链又变长——`App.publishChannelParams` 里 `effect_count` 是**先于**逐槽指针/kind 发布的，
     音频线程这一瞬间读到"新长度 + 旧槽"：旧 `effect_kind`（3 = 延迟）配一个**已销毁**的盒 →
     `switch (box.kind)` 段错误。
- **修法（两条一起上）**：
  1. **`App.retireFxStateAt(box, ch, slot)`**：退役前先把 `effect_kind` 置 0、`fx_ptrs` 置 null
     （仅当"当前发布的确实是这个盒"——同类型搬运时同位置可能已经换成新盒）。
     所有退役点都走它：`deinitMixerChannels`（新建/读档重建）、`importMixerChannels` 的旧链清理
     （**打开工程的真实路径**）、`removeEffect`、`syncFxStateForSlot` 的改类型。
  2. `App.publishChannelParams`（每帧由 `main.zig` 对每个通道调一次）的同步顺序：
     **链长最后发布**（变长时先把 `effect_count` 压到 0，
     指针/kind 全部就位后再写回真长度）。平凡帧不写 0，所以不会每帧闪一下干声。
- **不变量（回归测试锁住）**：每个 `(通道, 槽)` 的已发布指针 **要么 null、要么等于该位置当前
  活盒**。测试：`app: 打开工程重建效果链——已发布的盒指针不得指向已退役的盒（切工程崩溃回归）`、
  `app: 新建工程（deinitMixerChannels）同样要摘掉已发布的盒指针`。
  先把不变量写成"会失败的版本"确认能复现（当时的报错：`ch=1 slot=1 pub=(.kind=3) live=null`）。
- **踩坑副产物**：在单测里用 `engine.init` 会真的起 WASAPI 回调线程；测试里再
  `for (0..40) |_| app.reapRetiredFx()` 等于"0 帧内把 30 帧倒计时走完"，会把
  仍在回调里的盒销毁 → 单测自己崩（栈里能看到 `dataCallback`/`ma_worker_thread`）。
  单测走 `Engine{}` + `setCapacity` + `renderSegment`，**不要开设备**。
