//! In-memory black-box flight recorder for WinUI3 (`ghostty-win`).
//!
//! Zero heap allocations in the hot path: fixed 512-slot ring buffer indexed by
//! a monotonic atomic counter. Records critical lifecycle, resize, COM, and
//! D3D11 events in memory with nanosecond timestamps and flushes them to
//! `%USERPROFILE%\.ghostty-win\crash\<unix_secs>-flight.log` on fatal VEH
//! exceptions or watchdog stalls.
const std = @import("std");
const builtin = @import("builtin");

pub const CAPACITY: usize = 512;

pub const EventKind = enum(u8) {
    empty = 0,
    wm_size,
    on_size_changed,
    flush_size,
    d3d11_resize,
    d3d11_device_lost,
    com_error,
    ui_stall,
    veh_exception,
    tab_open,
    tab_close,
    window_close,
};

pub const Entry = struct {
    ts_ns: i64 = 0,
    kind: EventKind = .empty,
    a: u64 = 0,
    b: u64 = 0,
};

pub const Ring = struct {
    write_seq: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    entries: [CAPACITY]Entry = [_]Entry{.{}} ** CAPACITY,

    pub fn recordAt(self: *Ring, ts_ns: i64, kind: EventKind, a: u64, b: u64) void {
        const seq = self.write_seq.fetchAdd(1, .monotonic);
        const idx = seq % CAPACITY;
        self.entries[idx] = .{
            .ts_ns = ts_ns,
            .kind = kind,
            .a = a,
            .b = b,
        };
    }

    pub fn record(self: *Ring, kind: EventKind, a: u64, b: u64) void {
        const ts: i64 = @truncate(std.time.nanoTimestamp());
        self.recordAt(ts, kind, a, b);
    }

    /// Snapshot entries in chronological order (oldest -> newest) into `out`.
    pub fn snapshot(self: *const Ring, out: *[CAPACITY]Entry) usize {
        const total = self.write_seq.load(.acquire);
        const count = @min(total, CAPACITY);
        const start = if (total > CAPACITY) total - CAPACITY else 0;
        for (0..count) |i| {
            out[i] = self.entries[(start + i) % CAPACITY];
        }
        return count;
    }

    pub fn formatSnapshot(self: *const Ring, reason: []const u8, writer: anytype) !void {
        var buf: [CAPACITY]Entry = undefined;
        const count = self.snapshot(&buf);
        try writer.print("# ghostty-win flight recorder dump reason={s} entries={d}\n", .{ reason, count });
        for (buf[0..count]) |e| {
            if (e.kind == .empty) continue;
            try writer.print("{d}\t{s}\ta=0x{x}\tb=0x{x}\n", .{ e.ts_ns, @tagName(e.kind), e.a, e.b });
        }
    }
};

var global_ring: Ring = .{};

pub fn record(kind: EventKind, a: u64, b: u64) void {
    global_ring.record(kind, a, b);
}

pub fn dumpToCrashDir(reason: []const u8) void {
    var path_buf: [512]u8 = undefined;
    var env_buf: [384]u8 = undefined;
    const home = getUserProfileBuf(&env_buf) orelse return;
    const crash_dir = std.fmt.bufPrint(&path_buf, "{s}\\.ghostty-win\\crash", .{home}) catch return;
    std.fs.cwd().makePath(crash_dir) catch {};

    const now_s = std.time.timestamp();
    var file_path_buf: [512]u8 = undefined;
    const file_path = std.fmt.bufPrint(&file_path_buf, "{s}\\{d}-flight.log", .{ crash_dir, now_s }) catch return;

    const file = std.fs.createFileAbsolute(file_path, .{ .truncate = true }) catch return;
    defer file.close();
    var out_buf: [32 * 1024]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&out_buf);
    global_ring.formatSnapshot(reason, fbs.writer()) catch {};
    _ = file.writeAll(fbs.getWritten()) catch {};
}

fn getUserProfileBuf(buf: []u8) ?[]const u8 {
    if (comptime builtin.os.tag != .windows) return null;
    const val = std.process.getEnvVarOwned(std.heap.page_allocator, "USERPROFILE") catch return null;
    defer std.heap.page_allocator.free(val);
    if (val.len > buf.len) return null;
    @memcpy(buf[0..val.len], val);
    return buf[0..val.len];
}

test "flight_recorder: ring wraps cleanly and preserves chronological order" {
    var r: Ring = .{};
    for (0..(CAPACITY + 17)) |i| {
        r.recordAt(@intCast(1000 + i), .wm_size, i, i * 2);
    }
    var out: [CAPACITY]Entry = undefined;
    const n = r.snapshot(&out);
    try std.testing.expectEqual(CAPACITY, n);
    try std.testing.expectEqual(@as(u64, 17), out[0].a);
    try std.testing.expectEqual(@as(u64, CAPACITY + 16), out[CAPACITY - 1].a);
}

test "flight_recorder: formatSnapshot emits header and tab-separated rows" {
    var r: Ring = .{};
    r.recordAt(42, .d3d11_device_lost, 0x887A0005, 1);
    r.recordAt(99, .ui_stall, 3200, 0);
    var text_buf: [512]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&text_buf);
    try r.formatSnapshot("test_dump", fbs.writer());
    const out = fbs.getWritten();
    try std.testing.expect(std.mem.indexOf(u8, out, "reason=test_dump entries=2") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "d3d11_device_lost\ta=0x887a0005\tb=0x1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "ui_stall\ta=0xc80\tb=0x0") != null);
}
