//! Android stub: VST3 host is desktop-only. Same names/signatures, no-op bodies.
const std = @import("std");
pub const pluginterfaces = struct {
    pub const vst = struct {
        pub const ivstevents = @import("vst_stub.zig").ivstevents;
    };
    pub const base = struct {
        pub const ipluginbase = struct {
            pub const IPluginBase = opaque {};
            pub const IBStream = opaque {};
        };
        pub const iunknown = struct {
            pub const FUnknown = opaque {};
        };
    };
};
pub const ivstevents = struct {
    pub const Event = extern struct {
        busIndex: i32 = 0,
        sampleOffset: i32 = 0,
        ppqPosition: f64 = 0,
        flags: u16 = 0,
        type: u16 = 0,
        data: Data = .{ .noteOn = .{} },
        pub const NoteOn = extern struct { channel: i16 = 0, pitch: i16 = 0, tuning: f32 = 0, velocity: f32 = 0, length: i32 = 0, noteId: i32 = -1 };
        pub const NoteOff = extern struct { channel: i16 = 0, pitch: i16 = 0, velocity: f32 = 0, noteId: i32 = -1 };
        pub const Data = extern union {
            noteOn: NoteOn,
            noteOff: NoteOff,
            polyPressure: extern struct { channel: i16 = 0, pitch: i16 = 0, pressure: f32 = 0 },
            data: [16]u8,
        };
        pub const EventTypes = enum(u16) { kNoteOnEvent = 0, kNoteOffEvent = 1 };
    };
};
pub const kLatencyChanged: i32 = 1 << 3;
pub const kDirtyRestartFlags: i32 = 0x1 | 0x4 | 0x10 | 0x200;
pub const HostTime = struct {
    playing: bool = false,
    tempo: f32 = 120,
    time_num: i32 = 4,
    time_den: i32 = 4,
    abs_samples: u64 = 0,
    ppq: f64 = 0,
};
pub const ParamEdit = struct { id: u32 = 0, value: f64 = 0 };
pub const EditEventKind = enum { begin, perform, end };
pub const EditEvent = struct { kind: EditEventKind = .perform, id: u32 = 0, value: f64 = 0 };
pub const EditClipRect = struct { x: i32 = 0, y: i32 = 0, w: i32 = 0, h: i32 = 0 };
pub const EditorResult = enum { opened, failed, no_editor };
pub const EditorPresentInfo = struct { hwnd: ?*anyopaque = null, x: i32 = 0, y: i32 = 0, w: i32 = 0, h: i32 = 0 };
pub const Role = enum { instrument, effect };
pub const StateBlobs = struct {
    comp: []u8 = &.{},
    ctrl: []u8 = &.{},
    pub fn deinit(self: StateBlobs, allocator: std.mem.Allocator) void {
        if (self.comp.len > 0) allocator.free(self.comp);
        if (self.ctrl.len > 0) allocator.free(self.ctrl);
    }
};
pub const tuid = struct {
    pub const TUID = struct { data: [16]u8 = @splat(0) };
    pub fn zero() TUID {
        return .{};
    }
    pub fn toString(t: TUID, buf: *[32]u8) []const u8 {
        _ = t;
        return buf[0..0];
    }
};
pub const ModuleClass = struct {
    cid: [16]u8 = @splat(0),
    name_: []const u8 = "",
    vendor_: []const u8 = "",
    version_: []const u8 = "",
    category_: []const u8 = "",
    sub_: []const u8 = "",
    pub fn category(self: *const ModuleClass) []const u8 {
        return self.category_;
    }
    pub fn subCategories(self: *const ModuleClass) []const u8 {
        return self.sub_;
    }
    pub fn isInstrument(self: *const ModuleClass) bool {
        _ = self;
        return false;
    }
    pub fn name(self: *const ModuleClass) []const u8 {
        return self.name_;
    }
    pub fn vendor(self: *const ModuleClass) []const u8 {
        return self.vendor_;
    }
    pub fn version(self: *const ModuleClass) []const u8 {
        return self.version_;
    }
    pub fn isAudioEffect(self: *const ModuleClass) bool {
        _ = self;
        return false;
    }
};
pub const Scan = struct {
    classes: []ModuleClass = &.{},
    len: usize = 0,
    pub fn slice(self: *const Scan) []const ModuleClass {
        _ = self;
        return &.{};
    }
};
pub const Candidate = struct {
    cid: [16]u8 = @splat(0),
    name: []const u8 = "",
    vendor: []const u8 = "",
    version: []const u8 = "",
    category: []const u8 = "",
    sub: []const u8 = "",
    path: []const u8 = "",
};
pub const ParamMeta = struct {
    id: u32 = 0,
    title: []const u8 = "",
    unit: []const u8 = "",
    default_norm: f64 = 0,
    steps: i32 = 0,
    step_count: i32 = 0,
    flags: u32 = 0,
    pub fn name(self: *const ParamMeta) []const u8 {
        return self.title;
    }
    pub fn units(self: *const ParamMeta) []const u8 {
        return self.unit;
    }
};
pub const Plugin = struct {
    params: []const ParamMeta = &.{},
    cid: [16]u8 = @splat(0),
    name_buf: [128]u8 = @splat(0),
    name_len: usize = 0,
    vendor_buf: [128]u8 = @splat(0),
    vendor_len: usize = 0,
    latency: i32 = 0,
    restart_flags: i32 = 0,
    restart_grace: i32 = 0,
    dirty_seq: u64 = 0,
    in_changes: u32 = 0,
    last_state_hash: u64 = 0,
    hash_armed: bool = false,
    hash_tick: u32 = 0,
    out_bus_count: usize = 0,
    out_chan_counts: []const usize = &.{},
    out_main_index: usize = 0,
    out_ptrs: []const []const []const f32 = &.{},
    editor_no_ui: bool = true,
    view: ?*anyopaque = null,
    editor_hwnd: ?*anyopaque = null,
    editor_shown: bool = false,
    editor_w: i32 = 0,
    editor_h: i32 = 0,
    editor_fail_wait: i32 = 0,
    handler_obj: ?*anyopaque = null,

    allocator: std.mem.Allocator = undefined,
    param_cache: []f64 = &.{},
    param_cache_valid: bool = false,
    pub fn name(self: *const Plugin) []const u8 {
        _ = self;
        return "";
    }
    pub fn vendor(self: *const Plugin) []const u8 {
        _ = self;
        return "";
    }
    pub fn cidHex(self: *const Plugin, buf: *[32]u8) []const u8 {
        _ = self;
        return buf[0..0];
    }
    pub fn editorOpen(self: *const Plugin) bool {
        _ = self;
        return false;
    }
    pub fn paramCount(self: *const Plugin) usize {
        _ = self;
        return 0;
    }
    pub fn setParamHost(self: *Plugin, idx: usize, norm: f64) void {
        _ = self;
        _ = idx;
        _ = norm;
    }
    pub fn noteUserTakeover(self: *Plugin) void {
        _ = self;
    }
    pub fn queueAuto(self: *Plugin, param_id: u32, v0: f64, v1: f64) void {
        _ = self;
        _ = param_id;
        _ = v0;
        _ = v1;
    }
    pub fn clearAuto(self: *Plugin) void {
        _ = self;
    }
    pub fn paramNorm(self: *const Plugin, idx: usize) f64 {
        _ = self;
        _ = idx;
        return 0;
    }
    pub fn paramText(self: *const Plugin, idx: usize, buf: []u8) []const u8 {
        _ = self;
        _ = idx;
        return buf[0..0];
    }
    pub fn paramTextValue(self: *const Plugin, idx: usize, value: f64, buf: []u8) []const u8 {
        _ = self;
        _ = idx;
        _ = value;
        return buf[0..0];
    }
    pub fn pollEditorEdit(self: *Plugin) ?ParamEdit {
        _ = self;
        return null;
    }
    pub fn recordEditEvent(self: *Plugin, kind: EditEventKind, id: u32, value: f64) void {
        _ = self;
        _ = kind;
        _ = id;
        _ = value;
    }
    pub fn recordEditorEdit(self: *Plugin, id: u32, value: f64) void {
        _ = self;
        _ = id;
        _ = value;
    }
    pub fn drainEditEvents(self: *Plugin, out: []EditEvent) usize {
        _ = self;
        _ = out;
        return 0;
    }
    pub fn drainEditorEdits(self: *Plugin, out: []ParamEdit) usize {
        _ = self;
        _ = out;
        return 0;
    }
    pub fn takeEditOverflow(self: *Plugin) bool {
        _ = self;
        return false;
    }
    pub fn refreshParamCache(self: *Plugin) void {
        _ = self;
    }
    pub fn cacheGet(self: *const Plugin, idx: usize) ?f64 {
        _ = self;
        _ = idx;
        return null;
    }
    pub fn cacheSet(self: *Plugin, idx: usize, v: f64) void {
        _ = self;
        _ = idx;
        _ = v;
    }
    pub fn findParamIndex(self: *const Plugin, id: u32) ?usize {
        _ = self;
        _ = id;
        return null;
    }
    pub fn setParamById(self: *Plugin, id: u32, norm: f64) bool {
        _ = self;
        _ = id;
        _ = norm;
        return false;
    }
    pub fn takeRestartFlags(self: *Plugin) i32 {
        _ = self;
        return 0;
    }
    pub fn takeDirtyNotice(self: *Plugin) bool {
        _ = self;
        return false;
    }
    pub fn takeOpenEditorRequest(self: *Plugin) bool {
        _ = self;
        return false;
    }
    pub fn sampleStateHash(self: *Plugin, allocator: std.mem.Allocator) ?u64 {
        _ = self;
        _ = allocator;
        return null;
    }
    pub fn refreshLatency(self: *Plugin) void {
        _ = self;
    }
    pub fn captureState(self: *Plugin, allocator: std.mem.Allocator) StateBlobs {
        _ = self;
        _ = allocator;
        return .{};
    }
    pub fn restoreState(self: *Plugin, comp: []const u8, ctrl: []const u8) void {
        _ = self;
        _ = comp;
        _ = ctrl;
    }
    pub fn openEditor(self: *Plugin, parent: ?*anyopaque) EditorResult {
        _ = self;
        _ = parent;
        return .failed;
    }
    pub fn hideEditor(self: *Plugin) void {
        _ = self;
    }
    pub fn takeUserClosedEditor(self: *Plugin) ?*anyopaque {
        _ = self;
        return null;
    }
    pub fn queryPitchParam(self: *Plugin, ch: u8) void {
        _ = self;
        _ = ch;
    }
    pub fn pitchParamId(self: *const Plugin) ?u32 {
        _ = self;
        return null;
    }
    pub fn maybeQueryPitchParam(self: *Plugin, ch: u8) void {
        _ = self;
        _ = ch;
    }
    pub fn markEditorHidden(self: *Plugin) void {
        _ = self;
    }
    pub fn showEditorAt(self: *Plugin, x: i32, y: i32) void {
        _ = self;
        _ = x;
        _ = y;
    }
    pub fn editorHandle(self: *const Plugin) ?*anyopaque {
        _ = self;
        return null;
    }
    pub fn syncEditorRect(self: *Plugin, x: i32, y: i32) void {
        _ = self;
        _ = x;
        _ = y;
    }
    pub fn editorPresentInfo(self: *const Plugin) ?EditorPresentInfo {
        _ = self;
        return null;
    }
    pub fn setEditorEnabled(self: *Plugin, enabled: bool) void {
        _ = self;
        _ = enabled;
    }
    pub fn setEditorClip(self: *Plugin, covers: []const EditClipRect) void {
        _ = self;
        _ = covers;
    }
    pub fn destroyEditor(self: *Plugin) void {
        _ = self;
    }
    pub fn process(self: *Plugin, buf: []f32, frames: u32) void {
        _ = self;
        _ = buf;
        _ = frames;
    }
    pub fn processWithHost(self: *Plugin, buf: []f32, frames: u32, host: HostTime) void {
        _ = self;
        _ = buf;
        _ = frames;
        _ = host;
    }
    pub fn processInstrument(self: *Plugin, buf: []f32, frames: u32, events: []const ivstevents.Event, host: HostTime) void {
        _ = self;
        _ = buf;
        _ = frames;
        _ = events;
        _ = host;
    }
};
pub fn pumpEditorEvents() usize {
    return 0;
}
pub fn editorVisible(pl: *const Plugin) bool {
    _ = pl;
    return false;
}
pub fn scanModule(path: [:0]const u8) !Scan {
    _ = path;
    return .{};
}
pub fn discover(io: anytype, allocator: std.mem.Allocator, root: anytype, out: anytype) !void {
    _ = io;
    _ = allocator;
    _ = root;
    _ = out;
}
pub fn dumpBuses(path: [:0]const u8) !void {
    _ = path;
}
pub fn freeCandidates(allocator: std.mem.Allocator, list: anytype) void {
    _ = allocator;
    _ = list;
}
pub fn loadPlugin(allocator: std.mem.Allocator, path: [:0]const u8, sample_rate: f64, max_block: u32, role: Role) !*Plugin {
    _ = allocator;
    _ = path;
    _ = sample_rate;
    _ = max_block;
    _ = role;
    return error.Unsupported;
}
pub fn loadEffect(allocator: std.mem.Allocator, path: [:0]const u8, sample_rate: f64, max_block: u32) !*Plugin {
    _ = allocator;
    _ = path;
    _ = sample_rate;
    _ = max_block;
    return error.Unsupported;
}
pub fn unloadPlugin(allocator: std.mem.Allocator, pl: *Plugin) void {
    _ = allocator;
    _ = pl;
}
