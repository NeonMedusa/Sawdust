//! **音色库（.sf2）数据层**：扫描配置（`soundfonts.json`）+ 元数据缓存
//! （`soundfonts_cache.json`）。与 `plugin_db.zig`（VST3）平级、互不干扰。
//!
//! 设计要点（见 `docs/sf2.md` §9）：
//! - **一个 `.sf2` 文件 = 一个音色库**；库里是音色（preset = bank + program + 名字）；
//! - 扫描**只读元数据**（`sf2.parseMeta`：RIFF 头 + INFO + sdta 子块头 + pdta），
//!   绝不全量加载采样数据（一本 400 MB 的字体只读几 KB～几 MB）；
//! - **不需要独立进程**（VST3 那个 worker 是为了隔离插件崩溃），但扫描要**分帧增量**做
//!   （`Scan.step`），否则首扫多本大字体时 UI 会顿；
//! - 缓存按 `(size, mtime)` 判新旧：文件变了才重新解析；
//! - 文件消失的条目由 `Cache.dropMissing` 剔掉（否则预设面板会列出点不开的库）。

const std = @import("std");
const builtin = @import("builtin");
const sf2 = @import("sf2.zig");

pub const cache_file = "soundfonts_cache.json";
/// **扫描缓存（`soundfonts_cache.json`）的格式号**——与“解析器版本”无关，全项目只有一份解析器。
///
/// 语义：缓存文件里的号 **不等于** 这个值 → 当作空缓存丢弃重扫（缓存是纯派生数据，丢了只是重扫一次）。
/// SF2 支持**尚未发布** → 目前没有任何“别人的旧缓存”需要靠升号兼容：开发期改了解析器
/// （影响 `parseMeta` 输出）**直接删掉 `data/soundfonts_cache.json` 重扫**即可，不要靠加号区分。
/// 发布后则应改为升号，否则用户的旧缓存会与新解析器不一致 → 指纹对不上 → 自愈失效。
pub const cache_version: u32 = 1;
/// 只认这个后缀（大小写不敏感）
pub const font_ext = ".sf2";
/// 目录递归深度上限——防止用户手滑加了整个盘（每本都要读元数据）
pub const max_depth: usize = 5;

/// 记录 `.sf2` 路径在磁盘上是否存在（绝对/相对都吃）
pub fn pathAlive(io: std.Io, p: []const u8) bool {
    if (p.len == 0) return false;
    if (std.fs.path.isAbsolute(p)) {
        std.Io.Dir.accessAbsolute(io, p, .{}) catch return false;
    } else {
        std.Io.Dir.cwd().access(io, p, .{}) catch return false;
    }
    return true;
}

fn hasFontExt(name: []const u8) bool {
    if (name.len <= font_ext.len) return false;
    const tail = name[name.len - font_ext.len ..];
    return std.ascii.eqlIgnoreCase(tail, font_ext);
}

// ───────────────────────────── 元数据缓存 ─────────────────────────────

test "soundfont_db: metaSig 与 program 顺序无关（扫描侧排序 vs Bank 的 phdr 顺序）" {
    const a = Program{ .bank = 0, .preset = 121, .name = "Breath Noise" };
    const b = Program{ .bank = 0, .preset = 40, .name = "Don's Solo Violin" };
    const c = Program{ .bank = 8, .preset = 24, .name = "Ukulele" };
    const fwd = [_]Program{ a, b, c };
    const rev = [_]Program{ c, a, b };
    try std.testing.expectEqual(metaSigPrograms(&fwd), metaSigPrograms(&rev));
    // 少一项 / 改一项 必须变
    try std.testing.expect(metaSigPrograms(&fwd) != metaSigPrograms(fwd[0..2]));
    const d = Program{ .bank = 0, .preset = 40, .name = "Don's Solo Violin 2" };
    try std.testing.expect(metaSigPrograms(&fwd) != metaSigPrograms(&[_]Program{ a, d, c }));
}

/// 库里的一个音色（preset）
pub const Program = struct {
    bank: u16 = 0,
    preset: u16 = 0,
    name: []const u8 = "",
};

/// 元数据指纹的**唯一实现**：每个 program 的 `(bank, preset, name)`。
///
/// ⚠ **与顺序无关**（可交换混合）：扫描侧（`loadFontMeta`）会按 `(bank,preset)` **排序**，
/// 而 `Bank` 保留 phdr 原顺序——按顺序哈希会导致**同一本字体两边指纹不同**，自愈永远对不上（实测过）。
/// 泛型是为了两个来源能算出**同一个值**：
/// ① 扫描缓存里的 `Font.programs`（`soundfont_db.Program`）；
/// ② 已解析的 `Bank.programs`（`sf2.Program`，含用「浏览…」打开、未入库的字体）。
/// **故意不包含 `INAM`**：`Bank` 侧不保存库名，含了就对不上。
pub fn metaSigPrograms(programs: anytype) u64 {
    var acc: u64 = 0x243F6A8885A308D3;
    var nb: [4]u8 = undefined;
    for (programs) |p| {
        var h = std.hash.Wyhash.init(0);
        std.mem.writeInt(u16, nb[0..2], p.bank, .little);
        std.mem.writeInt(u16, nb[2..4], p.preset, .little);
        h.update(&nb);
        h.update(p.name);
        // 加法混合 + 奇数因子：交换律成立（顺序无关），且不会因为某一项哈希为 0 而丢失
        acc = acc +% (h.final() | 1) *% 0x9E3779B97F4A7C15;
    }
    return acc;
}

/// 扫描缓存侧的指纹（与 `Bank` 侧同值）
pub fn metaSig(f: *const Font) u64 {
    return metaSigPrograms(f.programs);
}

/// 一本音色库
pub const Font = struct {
    /// 路径（扫描时发现的原样：绝对或相对 cwd）
    path: []const u8 = "",
    /// 库名（INFO 的 `INAM`，取不到 = 文件名去扩展名）
    name: []const u8 = "",
    programs: []Program = &.{},
    n_samples: usize = 0,
    has_sm24: bool = false,
    sample_rate: u32 = 0,
    size: u64 = 0,
    /// 文件修改时间（纳秒；与 `size` 一起判新旧）
    mtime: i64 = 0,
    /// 解析成功？false → 结果列表里显示错误行
    ok: bool = true,
    err: []const u8 = "",

    pub fn findProgram(self: *const Font, bank: u16, preset: u16) ?usize {
        for (self.programs, 0..) |p, i| {
            if (p.bank == bank and p.preset == preset) return i;
        }
        return null;
    }
};

pub const Cache = struct {
    arena: std.heap.ArenaAllocator,
    fonts: []Font = &.{},
    /// 上次扫描完成时间（unix 秒；0 = 从未）
    scanned_at: i64 = 0,

    fn alloc(self: *Cache) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn deinit(self: *Cache) void {
        self.fonts = &.{};
        self.arena.deinit();
    }

    pub fn okCount(self: *const Cache) usize {
        var n: usize = 0;
        for (self.fonts) |f| {
            if (f.ok) n += 1;
        }
        return n;
    }

    pub fn errCount(self: *const Cache) usize {
        return self.fonts.len - self.okCount();
    }

    /// 按路径找库（Windows 上**大小写不敏感**——路径来自存档/用户输入，大小写/分隔符写法不一致很常见）
    pub fn find(self: *const Cache, path: []const u8) ?*const Font {
        for (self.fonts, 0..) |*f, i| {
            const hit = if (builtin.os.tag == .windows)
                std.ascii.eqlIgnoreCase(f.path, path)
            else
                std.mem.eql(u8, f.path, path);
            if (hit) return &self.fonts[i];
        }
        return null;
    }

    /// 深拷一本库（字符串/音色全部分到本缓存 arena）
    pub fn dupeFont(self: *Cache, src: Font) Font {
        const al = self.alloc();
        var out = Font{
            .path = al.dupe(u8, src.path) catch "",
            .name = al.dupe(u8, src.name) catch "",
            .n_samples = src.n_samples,
            .has_sm24 = src.has_sm24,
            .sample_rate = src.sample_rate,
            .size = src.size,
            .mtime = src.mtime,
            .ok = src.ok,
            .err = al.dupe(u8, src.err) catch "",
        };
        const ps = al.alloc(Program, src.programs.len) catch return out;
        for (src.programs, 0..) |p, i| {
            ps[i] = .{ .bank = p.bank, .preset = p.preset, .name = al.dupe(u8, p.name) catch "" };
        }
        out.programs = ps;
        return out;
    }

    /// 整体替换（扫描收尾时调）
    pub fn setFonts(self: *Cache, list: []const Font) void {
        const al = self.alloc();
        const out = al.alloc(Font, list.len) catch return;
        for (list, 0..) |f, i| out[i] = self.dupeFont(f);
        self.fonts = out;
    }

    /// 剔掉**已从磁盘消失**的库。返回剔掉数量。
    pub fn dropMissing(self: *Cache, io: std.Io) usize {
        var kept: usize = 0;
        for (self.fonts) |f| {
            if (!pathAlive(io, f.path)) continue;
            self.fonts[kept] = f;
            kept += 1;
        }
        const dropped = self.fonts.len - kept;
        if (dropped > 0) self.fonts = self.fonts[0..kept];
        return dropped;
    }

    const DiskProgram = struct {
        bank: u16 = 0,
        preset: u16 = 0,
        name: []const u8 = "",
    };
    const DiskFont = struct {
        path: []const u8 = "",
        name: []const u8 = "",
        programs: []const DiskProgram = &.{},
        n_samples: usize = 0,
        has_sm24: bool = false,
        sample_rate: u32 = 0,
        size: u64 = 0,
        mtime: i64 = 0,
        ok: bool = true,
        err: []const u8 = "",
    };
    const DiskCache = struct {
        version: u32 = 1,
        scanned_at: i64 = 0,
        fonts: []const DiskFont = &.{},
    };

    /// 原子写缓存
    pub fn save(self: *const Cache, io: std.Io, data_root: []const u8) !void {
        std.Io.Dir.cwd().createDirPath(io, data_root) catch return error.IoFailure;
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const dfonts = sa.alloc(DiskFont, self.fonts.len) catch return error.OutOfMemory;
        for (self.fonts, 0..) |f, i| {
            const dps = sa.alloc(DiskProgram, f.programs.len) catch return error.OutOfMemory;
            for (f.programs, 0..) |p, j| dps[j] = .{ .bank = p.bank, .preset = p.preset, .name = p.name };
            dfonts[i] = .{
                .path = f.path,
                .name = f.name,
                .programs = dps,
                .n_samples = f.n_samples,
                .has_sm24 = f.has_sm24,
                .sample_rate = f.sample_rate,
                .size = f.size,
                .mtime = f.mtime,
                .ok = f.ok,
                .err = f.err,
            };
        }
        const json = std.json.Stringify.valueAlloc(sa, DiskCache{
            .version = cache_version,
            .scanned_at = self.scanned_at,
            .fonts = dfonts,
        }, .{ .whitespace = .indent_2 }) catch return error.OutOfMemory;

        var path_buf: [1024]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ data_root, cache_file }) catch return error.NameTooLong;
        var tmp_buf: [1024]u8 = undefined;
        const tmp_path = std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{path}) catch return error.NameTooLong;
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_path, .data = json }) catch return error.IoFailure;
        const cwd = std.Io.Dir.cwd();
        cwd.rename(tmp_path, cwd, path, io) catch {
            cwd.deleteFile(io, tmp_path) catch {};
            return error.IoFailure;
        };
    }

    /// 读缓存；缺失/损坏 → null（调用方当"从未扫描"）。
    pub fn load(io: std.Io, backing: std.mem.Allocator, data_root: []const u8) ?Cache {
        var path_buf: [1024]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ data_root, cache_file }) catch return null;
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, backing, .unlimited) catch return null;
        defer backing.free(data);
        const parsed = std.json.parseFromSlice(DiskCache, backing, data, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return null;
        defer parsed.deinit();
        if (parsed.value.version != cache_version) return null;

        var c = Cache{ .arena = std.heap.ArenaAllocator.init(backing) };
        const al = c.alloc();
        c.scanned_at = parsed.value.scanned_at;
        const fonts = al.alloc(Font, parsed.value.fonts.len) catch return null;
        for (parsed.value.fonts, 0..) |df, i| {
            const ps = al.alloc(Program, df.programs.len) catch return null;
            for (df.programs, 0..) |dp, j| {
                ps[j] = .{
                    .bank = dp.bank,
                    .preset = dp.preset,
                    .name = al.dupe(u8, dp.name) catch "",
                };
            }
            fonts[i] = .{
                .path = al.dupe(u8, df.path) catch "",
                .name = al.dupe(u8, df.name) catch "",
                .programs = ps,
                .n_samples = df.n_samples,
                .has_sm24 = df.has_sm24,
                .sample_rate = df.sample_rate,
                .size = df.size,
                .mtime = df.mtime,
                .ok = df.ok,
                .err = al.dupe(u8, df.err) catch "",
            };
        }
        c.fonts = fonts;
        return c;
    }
};

// ───────────────────────────── 发现 + 增量扫描 ─────────────────────────────

/// 递归收集目录下的 `.sf2`（深度上限 `max_depth`；符号链接不跟）
pub fn discoverFolder(io: std.Io, allocator: std.mem.Allocator, root: []const u8, out: *std.ArrayListUnmanaged([]u8)) void {
    var buf: [1024]u8 = undefined;
    const root_z = std.fmt.bufPrint(&buf, "{s}", .{root}) catch return;
    const cwd = std.Io.Dir.cwd();
    const dir = if (std.fs.path.isAbsolute(root_z))
        std.Io.Dir.openDirAbsolute(io, root_z, .{ .iterate = true })
    else
        cwd.openDir(io, root_z, .{ .iterate = true });
    const d = dir catch return;
    defer d.close(io);
    descend(io, allocator, d, root_z, 0, out);
}

fn descend(
    io: std.Io,
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,
    dir_path: []const u8,
    depth: usize,
    out: *std.ArrayListUnmanaged([]u8),
) void {
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind == .sym_link) continue; // 不跟符号链接（防环）
        var nb: [1024]u8 = undefined;
        const full = std.fmt.bufPrint(&nb, "{s}/{s}", .{ dir_path, entry.name }) catch continue;
        switch (entry.kind) {
            .directory => {
                if (depth + 1 > max_depth) continue;
                const sub = if (std.fs.path.isAbsolute(full))
                    std.Io.Dir.openDirAbsolute(io, full, .{ .iterate = true })
                else
                    std.Io.Dir.cwd().openDir(io, full, .{ .iterate = true });
                if (sub) |sd| {
                    defer sd.close(io);
                    descend(io, allocator, sd, full, depth + 1, out);
                } else |_| {}
            },
            .file => {
                if (!hasFontExt(entry.name)) continue;
                const dup = allocator.dupe(u8, full) catch continue;
                out.append(allocator, dup) catch allocator.free(dup);
            },
            else => {},
        }
    }
}

/// 读一本字体的元数据（**只读几段**，见 `sf2.parseMeta`）
pub fn loadFontMeta(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !Font {
    const cwd = std.Io.Dir.cwd();
    const file = if (std.fs.path.isAbsolute(path))
        try std.Io.Dir.openFileAbsolute(io, path, .{})
    else
        try cwd.openFile(io, path, .{});
    defer file.close(io);
    const st = try file.stat(io);

    const Ctx = struct {
        file: std.Io.File,
        io: std.Io,
        fn read(ctx: *anyopaque, buf: []u8, off: u64) usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.file.readPositionalAll(self.io, buf, off) catch 0;
        }
    };
    var ctx = Ctx{ .file = file, .io = io };
    const src = sf2.Src{ .read_at = Ctx.read, .ctx = &ctx, .size = st.size };

    var fallback: [256]u8 = undefined;
    const base = std.fs.path.basename(path);
    const stem = if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| base[0..dot] else base;
    const fb = std.fmt.bufPrint(&fallback, "{s}", .{stem}) catch "SoundFont";

    var meta = sf2.parseMeta(allocator, src, fb) catch |e| {
        return .{
            .path = try allocator.dupe(u8, path),
            .name = try allocator.dupe(u8, fb),
            .size = st.size,
            .mtime = @intCast(st.mtime.nanoseconds),
            .ok = false,
            .err = try allocator.dupe(u8, @errorName(e)),
        };
    };
    defer meta.deinit(allocator);

    const programs = try allocator.alloc(Program, meta.programs.len);
    var made: usize = 0;
    errdefer {
        for (programs[0..made]) |p| allocator.free(p.name);
        allocator.free(programs);
    }
    for (meta.programs, 0..) |p, i| {
        programs[i] = .{
            .bank = p.bank,
            .preset = p.preset,
            .name = try allocator.dupe(u8, p.name),
        };
        made += 1;
    }
    // 音色按 (bank, program) 排序，面板/列表稳定可预期
    std.mem.sort(Program, programs, {}, struct {
        fn less(_: void, a: Program, b: Program) bool {
            if (a.bank != b.bank) return a.bank < b.bank;
            return a.preset < b.preset;
        }
    }.less);

    return .{
        .path = try allocator.dupe(u8, path),
        .name = try allocator.dupe(u8, meta.name),
        .programs = programs,
        .n_samples = meta.n_sample_headers,
        .has_sm24 = meta.has_sm24,
        .sample_rate = meta.sample_rate,
        .size = st.size,
        .mtime = @intCast(st.mtime.nanoseconds),
    };
}

/// 释放一本库里的动态内存（`loadFontMeta` 的产物，用同一个 allocator）
pub fn freeFont(allocator: std.mem.Allocator, f: *Font) void {
    if (f.path.len > 0) allocator.free(f.path);
    if (f.name.len > 0) allocator.free(f.name);
    for (f.programs) |p| allocator.free(p.name);
    if (f.programs.len > 0) allocator.free(f.programs);
    if (f.err.len > 0) allocator.free(f.err);
    f.* = .{};
}

/// 一次扫描的**增量状态机**（main 每帧推进一步，避免首扫卡 UI）。
pub const Scan = struct {
    /// 待解析的字体路径（发现阶段一次性填好；纯目录遍历，很快）
    queue: std.ArrayListUnmanaged([]u8) = .empty,
    /// 下一个要解析的下标
    next: usize = 0,
    /// 解析结果（成功/失败都在里面）
    fonts: std.ArrayListUnmanaged(Font) = .empty,
    /// 上次缓存（用来跳过未变化的字体：size/mtime 相同就不重解析）
    prev: ?*const Cache = null,
    /// 跳过的数量（缓存命中）
    reused: usize = 0,

    pub fn deinit(self: *Scan, allocator: std.mem.Allocator) void {
        for (self.queue.items) |p| allocator.free(p);
        self.queue.deinit(allocator);
        for (self.fonts.items) |*f| freeFont(allocator, f);
        self.fonts.deinit(allocator);
        self.* = .{};
    }

    pub fn total(self: *const Scan) usize {
        return self.queue.items.len;
    }
    pub fn done(self: *const Scan) usize {
        return self.next;
    }
    /// 解析至多 `budget` 本（0/负数 = 一本）。返回是否还有剩余。
    pub fn step(self: *Scan, io: std.Io, allocator: std.mem.Allocator, budget: usize) bool {
        const n = @max(1, budget);
        var k: usize = 0;
        while (k < n and self.next < self.queue.items.len) : (k += 1) {
            const path = self.queue.items[self.next];
            self.next += 1;
            // 缓存命中：文件没变（size + mtime 相同）→ 直接复用，不重读
            if (self.prev) |pc| {
                if (pc.find(path)) |old| {
                    if (old.ok) {
                        if (fileStat(io, path)) |st| {
                            if (st.size == old.size and @as(i64, @intCast(st.mtime.nanoseconds)) == old.mtime) {
                                if (cloneOwned(allocator, old)) |copy| {
                                    self.fonts.append(allocator, copy) catch freeFont(allocator, @constCast(&copy));
                                    self.reused += 1;
                                }
                                continue;
                            }
                        }
                    }
                }
            }
            const f = loadFontMeta(io, allocator, path) catch |e| Font{
                .path = allocator.dupe(u8, path) catch "",
                .name = allocator.dupe(u8, std.fs.path.basename(path)) catch "",
                .ok = false,
                .err = allocator.dupe(u8, @errorName(e)) catch "",
            };
            self.fonts.append(allocator, f) catch freeFont(allocator, @constCast(&f));
        }
        return self.next < self.queue.items.len;
    }
};

/// 深拷一本库（用调用方的 allocator；失败 → null）
fn cloneOwned(allocator: std.mem.Allocator, old: *const Font) ?Font {
    var out = Font{
        .path = allocator.dupe(u8, old.path) catch return null,
        .name = allocator.dupe(u8, old.name) catch return null,
        .n_samples = old.n_samples,
        .has_sm24 = old.has_sm24,
        .sample_rate = old.sample_rate,
        .size = old.size,
        .mtime = old.mtime,
        .ok = old.ok,
        .err = allocator.dupe(u8, old.err) catch "",
    };
    const ps = allocator.alloc(Program, old.programs.len) catch return null;
    for (old.programs, 0..) |p, i| {
        ps[i] = .{ .bank = p.bank, .preset = p.preset, .name = allocator.dupe(u8, p.name) catch "" };
    }
    out.programs = ps;
    return out;
}

fn fileStat(io: std.Io, path: []const u8) ?struct { size: u64, mtime: @import("std").Io.Timestamp } {
    const file = if (std.fs.path.isAbsolute(path))
        std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null
    else
        std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    const st = file.stat(io) catch return null;
    return .{ .size = st.size, .mtime = st.mtime };
}

/// 发现全部候选：**插件管理器里的同一套文件夹/单文件**（一套"资源目录"，不再单开配置）。
/// 文件夹递归找 `.sf2`（深度上限），单文件里只取 `.sf2`（`.vst3` 由 VST3 扫描自己收）；
/// 去重 + 按路径排序。
pub fn discoverAll(io: std.Io, allocator: std.mem.Allocator, folders: anytype, files: anytype, out: *std.ArrayListUnmanaged([]u8)) void {
    for (folders) |f| {
        if (!f.enabled or f.path.len == 0) continue;
        discoverFolder(io, allocator, f.path, out);
    }
    for (files) |p| {
        if (p.len == 0 or !hasFontExt(std.fs.path.basename(p))) continue;
        const dup = allocator.dupe(u8, p) catch continue;
        out.append(allocator, dup) catch allocator.free(dup);
    }
    // 去重（同一本可能既在目录里又被单文件加了）+ 排序
    var w: usize = 0;
    outer: for (out.items, 0..) |p, i| {
        for (out.items[0..w]) |q| {
            if (std.ascii.eqlIgnoreCase(p, q)) {
                allocator.free(p);
                continue :outer;
            }
        }
        _ = i;
        out.items[w] = p;
        w += 1;
    }
    out.shrinkRetainingCapacity(w);
    std.mem.sort([]u8, out.items, {}, struct {
        fn less(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
}

// ───────────────────────────── 测试 ─────────────────────────────

test "soundfont_db: 写一个最小 .sf2 到临时目录 → 扫描 → 缓存往返" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.dir.close(io);
    // 相对 cwd 的临时目录（与 plugin_db 的测试同一惯例）
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);

    // 用 sf2 测试夹具生成一个真文件（最小合法音源）
    const bytes = try sf2_test_fixture(a);
    defer a.free(bytes);
    var pbuf: [1024]u8 = undefined;
    const fpath = std.fmt.bufPrint(&pbuf, "{s}/Piano.sf2", .{root}) catch return error.TestUnexpectedResult;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = fpath, .data = bytes }) catch return error.SkipZigTest;

    // 用和 VST3 同一套配置结构（这里只用一个文件夹条目）
    const Folder = struct { path: []const u8, enabled: bool = true };
    const folders = [_]Folder{.{ .path = root }};
    const files = [_][]const u8{};

    var paths: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (paths.items) |p| a.free(p);
        paths.deinit(a);
    }
    discoverAll(io, a, &folders, &files, &paths);
    try std.testing.expectEqual(@as(usize, 1), paths.items.len);

    var scan = Scan{};
    defer scan.deinit(a);
    scan.queue = paths; // 接管
    paths = .empty;
    while (scan.step(io, a, 4)) {}
    try std.testing.expectEqual(@as(usize, 1), scan.fonts.items.len);
    const f0 = scan.fonts.items[0];
    try std.testing.expect(f0.ok);
    try std.testing.expectEqualStrings("Test Bank", f0.name);
    try std.testing.expect(f0.programs.len >= 1);
    try std.testing.expectEqual(@as(u32, 44100), f0.sample_rate);

    // 进缓存 → 存盘 → 读回
    var cache = Cache{ .arena = std.heap.ArenaAllocator.init(a) };
    defer cache.deinit();
    cache.setFonts(scan.fonts.items);
    cache.scanned_at = 12345;
    try std.testing.expectEqual(@as(usize, 1), cache.fonts.len);
    try std.testing.expectEqualStrings("Test Bank", cache.find(f0.path).?.name);
    // 第二遍：缓存命中（size/mtime 没变 → 不重解析）
    var scan2 = Scan{ .prev = &cache };
    defer scan2.deinit(a);
    scan2.queue = .empty;
    try scan2.queue.append(a, try a.dupe(u8, f0.path));
    while (scan2.step(io, a, 4)) {}
    try std.testing.expectEqual(@as(usize, 1), scan2.reused);
    try std.testing.expectEqualStrings("Test Bank", scan2.fonts.items[0].name);
}

test "soundfont_db: 真实大字体——元数据解析必须很快（`SAWDUST_SF2_SMOKE=<path>`）" {
    // 回归点：**扫描绝不能读采样数据**。一本 400+ MB 的字体，parseMeta 只读 RIFF 头 +
    // INFO + sdta 子块头 + pdta（几 KB～几 MB）——耗时应当是毫秒级，不是秒级。
    const path_z = std.c.getenv("SAWDUST_SF2_SMOKE") orelse return;
    const path = std.mem.span(path_z);
    const io = std.testing.io;
    const a = std.testing.allocator;

    const t0 = @import("std").Io.Timestamp.now(std.testing.io, .awake).nanoseconds;
    var f = try loadFontMeta(io, a, path);
    defer freeFont(a, &f);
    const ns = @import("std").Io.Timestamp.now(std.testing.io, .awake).nanoseconds - t0;

    std.debug.print("soundfont_db: '{s}' {d} 音色 · {d} 采样 · {s} · {d:.1} MB → 元数据 {d:.1} ms\n", .{
        f.name,
        f.programs.len,
        f.n_samples,
        if (f.has_sm24) "24-bit" else "16-bit",
        @as(f64, @floatFromInt(f.size)) / (1024.0 * 1024.0),
        @as(f64, @floatFromInt(ns)) / 1e6,
    });
    try std.testing.expect(f.ok);
    try std.testing.expect(f.programs.len > 0);
    // 每个音色名都不能是空指针/野指针（深拷进 arena 后仍然可读）
    for (f.programs) |p| {
        _ = p.name.len;
        _ = p.bank;
    }
    // 毫秒级（阈值放宽到 500 ms，只抓“整文件读了”这类回归）
    try std.testing.expect(@as(f64, @floatFromInt(ns)) / 1e6 < 500.0);
}

/// 生成最小合法 `.sf2`（复用 `sf2.zig` 里的测试夹具思路：这里只造 INFO+sdta+pdta 骨架）
fn sf2_test_fixture(a: std.mem.Allocator) ![]u8 {
    return @import("sf2.zig").testFixture(a);
}
