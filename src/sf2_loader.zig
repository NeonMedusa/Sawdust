//! SF2 音色库**后台加载**（读盘 + 解析都放 worker 线程）。
//!
//! 为什么需要它：一本 GM 字库常有 200–450 MB，`readFileAlloc` + 解析在 UI 线程要
//! 0.2–1 s（机械盘更久）——点一下音色就卡一下。这里把它挪到线程里，UI 每帧 `poll()`
//! 一次看结果（`Job.state`），加载期间界面照常响应。
//!
//! **所有权/线程约定**：
//! - `Job.allocator` / `Bank` 的 arena 用的都是**调用方给的分配器**（生产 = `init.gpa`
//!   = `std.heap.smp_allocator`，线程安全）。这样解析出来的 `Bank` 与同步路径**完全同构**，
//!   可以直接交给 `sf2.Cache`（它的 `allocator.destroy(bank)` 与这里的 `create` 一致）。
//! - `Job` 本身由调用方创建/销毁（`deinit` 释放它持有的两个字符串，**不含 bank**）。
//! - 一次只跑一个（`App.sf2_job` 非空 = 忙）。
const std = @import("std");
const sf2 = @import("sf2.zig");

pub const Fail = enum(u8) { none, read, parse, oom, cancelled };

pub const Job = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// 绝对路径（Job 拥有）
    path: []u8,
    /// 缓存键（Job 拥有；成功后由 `sf2.Cache.keep` 自己 dupe 一份）
    key: []u8,
    /// 发起时目标乐器的 uid（回来时用来校验“目标还在、还没被别的库占住”）
    inst_uid: u32,

    state: std.atomic.Value(State) = .init(.running),
    cancel: std.atomic.Value(bool) = .init(false),
    /// 成功时的解析结果（调用方接管）
    bank: ?*sf2.Bank = null,
    fail: Fail = .none,
    err_buf: [64]u8 = @splat(0),
    err_len: usize = 0,

    pub const State = enum(u8) { running, done };

    /// 起 worker 线程；失败（线程资源）→ null，调用方自行回退
    pub fn spawn(self: *Job) ?std.Thread {
        return std.Thread.spawn(.{}, run, .{self}) catch null;
    }

    /// 实际干活（线程入口；测试/无线程兜底也直接调）
    pub fn run(self: *Job) void {
        defer self.state.store(.done, .release);
        if (self.cancel.load(.acquire)) {
            self.fail = .cancelled;
            return;
        }
        const data = std.Io.Dir.cwd().readFileAlloc(self.io, self.path, self.allocator, .unlimited) catch |e| {
            self.fail = .read;
            self.setErr(@errorName(e));
            return;
        };
        // S1 零拷贝：成功后文件缓冲由 Bank 接管（`samples` 是它的视图），不再在这里 free
        var handed_off = false;
        defer if (!handed_off) self.allocator.free(data);
        if (self.cancel.load(.acquire)) {
            self.fail = .cancelled;
            return;
        }
        var parsed = sf2.parseOwned(self.allocator, data) catch |e| {
            self.fail = .parse;
            self.setErr(@errorName(e));
            return;
        };
        handed_off = true; // 从这行起 `parsed`（Bank）拥有缓冲，任何失败路径由 `parsed.deinit()` 释放
        const box = self.allocator.create(sf2.Bank) catch {
            parsed.deinit();
            self.fail = .oom;
            self.setErr("OutOfMemory");
            return;
        };
        box.* = parsed;
        self.bank = box;
    }

    fn setErr(self: *Job, name: []const u8) void {
        const n = @min(name.len, self.err_buf.len);
        @memcpy(self.err_buf[0..n], name[0..n]);
        self.err_len = n;
    }

    /// 失败原因（error 名；`Fail.none` 时为空）
    pub fn errName(self: *const Job) []const u8 {
        return self.err_buf[0..self.err_len];
    }

    /// 释放 Job 自己持有的字符串（**不碰 bank**——成功结果的所有权已交给调用方）
    pub fn deinit(self: *Job) void {
        self.allocator.free(self.path);
        self.allocator.free(self.key);
    }
};

// ───────────────────────────── 测试 ─────────────────────────────

const testing = std.testing;

test "sf2_loader: 后台加载真实文件——结果与同步路径同构（Key 可用、program 数一致）" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // 用 `testFixture` 造一本最小的合法字体写到临时文件
    const fx = try sf2.testFixture(a);
    defer a.free(fx);
    try tmp.dir.writeFile(io, .{ .sub_path = "tiny.sf2", .data = fx });

    const path = try tmp.dir.realPathFileAlloc(io, "tiny.sf2", a);
    defer a.free(path);
    const path_copy = try a.dupe(u8, path);
    const key_copy = try a.dupe(u8, "k|1|2");

    const job = try a.create(Job);
    job.* = .{ .allocator = a, .io = io, .path = path_copy, .key = key_copy, .inst_uid = 7 };
    const th = job.spawn() orelse return error.SkipZigTest;
    th.join(); // 测试里同步等

    defer {
        if (job.bank) |b| {
            b.deinit();
            a.destroy(b);
        }
        job.deinit();
        a.destroy(job);
    }
    try testing.expectEqual(Job.State.done, job.state.load(.acquire));
    try testing.expectEqual(Fail.none, job.fail);
    const bank = job.bank orelse return error.TestUnexpectedResult;
    // 与直接 `sf2.parse` 一致（同一个 fixture）
    var direct = try sf2.parse(a, fx);
    defer direct.deinit();
    try testing.expectEqual(direct.programs.len, bank.programs.len);
    try testing.expectEqual(direct.samples.len, bank.samples.len);
    try testing.expect(bank.samples.len > 0);
}

test "sf2_loader: 文件不存在 → Fail.read（不 panic、带 error 名）" {
    const a = testing.allocator;
    const job = try a.create(Job);
    job.* = .{
        .allocator = a,
        .io = testing.io,
        .path = try a.dupe(u8, "no_such_file_sf2_test.sf2"),
        .key = try a.dupe(u8, "k"),
        .inst_uid = 1,
    };
    defer {
        job.deinit();
        a.destroy(job);
    }
    job.run(); // 直接跑（不开线程）
    try testing.expectEqual(Job.State.done, job.state.load(.acquire));
    try testing.expectEqual(Fail.read, job.fail);
    try testing.expect(job.errName().len > 0);
    try testing.expectEqual(@as(?*sf2.Bank, null), job.bank);
}
