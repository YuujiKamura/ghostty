const std = @import("std");
const log = std.log.scoped(.web_cdp);
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const Edge = enum { right, bottom };
pub const Method = enum {
    @"Page.captureScreenshot",
    @"Input.dispatchMouseEvent",
    @"Input.dispatchKeyEvent",
    @"Input.insertText",
    @"Page.getLayoutMetrics",
};

pub const Request = struct {
    tab: []const u8,
    edge: Edge,
    method: Method,
    params: []u8,
};

pub fn parse(allocator: Allocator, wire: []const u8) !Request {
    var fields = std.mem.splitScalar(u8, wire, '|');
    if (!eql(u8, fields.next().?, "WEB_CDP")) return error.cdp_usage;
    const tab = fields.next() orelse return error.cdp_usage;
    const stable_id = std.mem.startsWith(u8, tab, "id=");
    const selector = if (stable_id) tab[3..] else tab;
    const digits = if (stable_id and std.mem.startsWith(u8, selector, "t_")) selector[2..] else selector;
    if (digits.len == 0) return error.cdp_invalid_tab;
    for (digits) |digit| {
        if (!std.ascii.isDigit(digit)) return error.cdp_invalid_tab;
    }
    _ = std.fmt.parseInt(u64, digits, 10) catch return error.cdp_invalid_tab;
    const edge = std.meta.stringToEnum(Edge, fields.next() orelse return error.cdp_usage) orelse return error.cdp_invalid_edge;
    const method = std.meta.stringToEnum(Method, fields.next() orelse return error.cdp_usage) orelse return error.cdp_method_not_allowed;
    const encoded = fields.next() orelse return error.cdp_usage;
    if (fields.next() != null) return error.cdp_usage;
    // Leave room for the command fields in the named pipe's 64 KiB reader.
    if (encoded.len > 60 * 1024) return error.cdp_params_too_large;
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(encoded) catch return error.cdp_invalid_base64;
    const params = try allocator.alloc(u8, size);
    errdefer allocator.free(params);
    decoder.decode(params, encoded) catch return error.cdp_invalid_base64;
    const value = std.json.parseFromSlice(std.json.Value, allocator, params, .{ .allocate = .alloc_if_needed }) catch return error.cdp_invalid_json;
    defer value.deinit();
    if (value.value != .object) return error.cdp_invalid_json;
    return .{ .tab = tab, .edge = edge, .method = method, .params = params };
}

pub fn originHost(source: []const u8) ?[]const u8 {
    const uri = std.Uri.parse(source) catch return null;
    const https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    if (!https and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) return null;
    if (uri.user != null or uri.password != null) return null;
    const host = uri.host orelse return null;
    const name = switch (host) {
        inline else => |value| value,
    };
    for ([_][]const u8{ "localhost", "127.0.0.1" }) |allowed| {
        if (std.ascii.eqlIgnoreCase(name, allowed)) return allowed;
    }
    if (https and std.ascii.eqlIgnoreCase(name, "docs.google.com")) return "docs.google.com";
    return null;
}

pub const limit = 16;
pub const max_bytes = 32 * 1024 * 1024;
pub const ttl_ms = 60_000;

pub const Work = struct {
    tab: u64,
    edge: Edge,
    method: Method,
    params: []u8,
    deadline: i64,
};

pub const Result = union(enum) {
    ok: []u8,
    err: []const u8,
    hresult: i32,
};

pub const Table = struct {
    mutex: std.Thread.Mutex = .{},
    entries: [limit]?Entry = @splat(null),
    next_id: usize = 1,
    bytes: usize = 0,

    const Entry = struct {
        id: usize,
        expires: i64,
        work: ?Work,
        result: ?Result = null,
    };

    fn drop(self: *Table, entry: *?Entry, allocator: Allocator) void {
        const value = entry.* orelse return;
        if (value.work) |work| allocator.free(work.params);
        if (value.result) |result| {
            if (result == .ok) {
                self.bytes -= result.ok.len;
                allocator.free(result.ok);
            }
        }
        entry.* = null;
    }

    fn expire(self: *Table, allocator: Allocator, now: i64) void {
        for (&self.entries) |*entry| {
            if (entry.* != null and entry.*.?.expires <= now) self.drop(entry, allocator);
        }
    }

    pub fn sweep(self: *Table, allocator: Allocator, now: i64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.expire(allocator, now);
    }

    fn oldestResult(self: *Table) ?*?Entry {
        var oldest: ?*?Entry = null;
        for (&self.entries) |*slot| {
            const entry = slot.* orelse continue;
            if (entry.result == null) continue;
            if (oldest == null or entry.id < oldest.?.*.?.id) oldest = slot;
        }
        return oldest;
    }

    pub fn submit(self: *Table, allocator: Allocator, now: i64, tab: u64, request: Request) !usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.expire(allocator, now);
        const slot = for (&self.entries) |*entry| {
            if (entry.* == null) break entry;
        } else self.oldestResult() orelse return error.cdp_jobs_full;
        self.drop(slot, allocator);
        const id = self.next_id;
        self.next_id += 1;
        const deadline = now + ttl_ms;
        slot.* = .{ .id = id, .expires = deadline, .work = .{
            .tab = tab,
            .edge = request.edge,
            .method = request.method,
            .params = request.params,
            .deadline = deadline,
        } };
        return id;
    }

    fn find(self: *Table, id: usize) ?*?Entry {
        for (&self.entries) |*slot| {
            if (slot.* != null and slot.*.?.id == id) return slot;
        }
        return null;
    }

    pub fn take(self: *Table, allocator: Allocator, id: usize, now: i64) ?Work {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.expire(allocator, now);
        const entry = self.find(id) orelse return null;
        const work = entry.*.?.work;
        entry.*.?.work = null;
        return work;
    }

    pub fn finish(self: *Table, allocator: Allocator, id: usize, now: i64, result: Result) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.expire(allocator, now);
        const slot = self.find(id) orelse {
            if (result == .ok) allocator.free(result.ok);
            return;
        };
        if (result == .ok) {
            if (result.ok.len > max_bytes) {
                allocator.free(result.ok);
                slot.*.?.result = .{ .err = "cdp_result_too_large" };
                return;
            }
            while (self.bytes + result.ok.len > max_bytes) self.drop(self.oldestResult().?, allocator);
            self.bytes += result.ok.len;
        }
        slot.*.?.result = result;
        slot.*.?.expires = now + ttl_ms;
    }

    pub fn discard(self: *Table, allocator: Allocator, id: usize) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.find(id)) |slot| self.drop(slot, allocator);
    }

    pub const Poll = union(enum) { missing, pending, done: Result };

    pub fn poll(self: *Table, allocator: Allocator, id: usize, now: i64) Poll {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.expire(allocator, now);
        const slot = self.find(id) orelse return .missing;
        const result = slot.*.?.result orelse return .pending;
        if (result == .ok) self.bytes -= result.ok.len;
        slot.* = null;
        return .{ .done = result };
    }

    pub fn clear(self: *Table, allocator: Allocator) void {
        for (&self.entries) |*slot| self.drop(slot, allocator);
    }
};

pub fn audit(tab: u64, method: Method, id: usize, host: []const u8, result: Result) void {
    switch (result) {
        .ok => log.info("WEB_CDP method={s} tab={d} origin={s} job={d} ok", .{ @tagName(method), tab, host, id }),
        .err => |reason| log.info("WEB_CDP method={s} tab={d} origin={s} job={d} err={s}", .{ @tagName(method), tab, host, id, reason }),
        .hresult => |hr| log.info("WEB_CDP method={s} tab={d} origin={s} job={d} err=0x{x:0>8}", .{ @tagName(method), tab, host, id, @as(u32, @bitCast(hr)) }),
    }
}

test "web_cdp rejects malformed request fields" {
    const cases = .{
        .{ "WEB_CDP", error.cdp_usage },
        .{ "WEB_CDP||right|Page.captureScreenshot|e30=", error.cdp_invalid_tab },
        .{ "WEB_CDP|id=t_wrong|right|Page.captureScreenshot|e30=", error.cdp_invalid_tab },
        .{ "WEB_CDP|0|left|Page.captureScreenshot|e30=", error.cdp_invalid_edge },
        .{ "WEB_CDP|0|right||e30=", error.cdp_method_not_allowed },
        .{ "WEB_CDP|0|right|Page.captureScreenshot|bad!", error.cdp_invalid_base64 },
        .{ "WEB_CDP|0|right|Page.captureScreenshot|W10=", error.cdp_invalid_json },
        .{ "WEB_CDP|0|right|Page.captureScreenshot|ew==", error.cdp_invalid_json },
        .{ "WEB_CDP|0|right|Page.captureScreenshot|e30=|extra", error.cdp_usage },
        .{ "WEB_CDP|0|right|Page.captureScreenshot|" ++ "A" ** (60 * 1024 + 1), error.cdp_params_too_large },
    };
    inline for (cases) |case| try std.testing.expectError(case[1], parse(std.testing.allocator, case[0]));
}

test "web_cdp method and origin matrix" {
    const origins = [_]struct { url: []const u8, allowed: bool }{
        .{ .url = "https://docs.google.com/presentation/d/test", .allowed = true },
        .{ .url = "http://docs.google.com/presentation/d/test", .allowed = false },
        .{ .url = "https://DOCS.GOOGLE.COM/", .allowed = true },
        .{ .url = "http://localhost:8080/", .allowed = true },
        .{ .url = "https://localhost/", .allowed = true },
        .{ .url = "http://127.0.0.1:8080/", .allowed = true },
        .{ .url = "https://127.0.0.1/", .allowed = true },
        .{ .url = "https://docs.google.com.evil.com/", .allowed = false },
        .{ .url = "https://evil.com/?docs.google.com", .allowed = false },
        .{ .url = "https://docs.google.com@evil.com/", .allowed = false },
        .{ .url = "https://evil.com@docs.google.com/", .allowed = false },
        .{ .url = "https://docs%2egoogle.com/", .allowed = false },
        .{ .url = "file://localhost/file", .allowed = false },
    };
    const allocator = std.testing.allocator;
    const allowed = std.meta.fieldNames(Method);
    const denied = &[_][]const u8{ "Runtime.evaluate", "Network.getCookies", "Storage.getCookies", "Page.navigate" };
    for ([_][]const []const u8{ allowed, denied }, 0..) |methods, group| {
        for (methods) |method| {
            for (origins) |origin| {
                const wire = try std.fmt.allocPrint(allocator, "WEB_CDP|id=t_001|bottom|{s}|e30=", .{method});
                defer allocator.free(wire);
                if (parse(allocator, wire)) |request| {
                    defer allocator.free(request.params);
                    try std.testing.expectEqualStrings("{}", request.params);
                    try std.testing.expectEqual(Edge.bottom, request.edge);
                    try std.testing.expectEqualStrings(method, @tagName(request.method));
                    try std.testing.expectEqual(group == 0 and origin.allowed, originHost(origin.url) != null);
                } else |err| {
                    try std.testing.expectEqual(error.cdp_method_not_allowed, err);
                    try std.testing.expectEqual(@as(usize, 1), group);
                }
            }
        }
    }
}

fn submitTestWork(table: *Table, now: i64) !usize {
    const allocator = std.testing.allocator;
    const request = try parse(allocator, "WEB_CDP|0|right|Page.captureScreenshot|e30=");
    errdefer allocator.free(request.params);
    return table.submit(allocator, now, 1, request);
}

test "web_cdp jobs are pending until ready and results are consumed once" {
    const allocator = std.testing.allocator;
    var table: Table = .{};
    defer table.clear(allocator);
    const ok = try submitTestWork(&table, 0);
    const failed = try submitTestWork(&table, 0);
    try std.testing.expect(table.poll(allocator, ok, 0) == .pending);
    allocator.free(table.take(allocator, ok, 1).?.params);
    allocator.free(table.take(allocator, failed, 1).?.params);
    table.finish(allocator, ok, 2, .{ .ok = try allocator.dupe(u8, "{}") });
    table.finish(allocator, failed, 2, .{ .hresult = -1 });
    const response = table.poll(allocator, ok, 3).done.ok;
    defer allocator.free(response);
    try std.testing.expectEqualStrings("{}", response);
    try std.testing.expect(table.poll(allocator, ok, 3) == .missing);
    try std.testing.expectEqual(@as(i32, -1), table.poll(allocator, failed, 3).done.hresult);
}

test "web_cdp job count is bounded and the oldest completed job is evicted" {
    const allocator = std.testing.allocator;
    var table: Table = .{};
    defer table.clear(allocator);
    var ids: [limit]usize = undefined;
    for (&ids) |*id| id.* = try submitTestWork(&table, 0);
    try std.testing.expectError(error.cdp_jobs_full, submitTestWork(&table, 0));
    allocator.free(table.take(allocator, ids[0], 1).?.params);
    table.finish(allocator, ids[0], 1, .{ .err = "failed" });
    const replacement = try submitTestWork(&table, 2);
    try std.testing.expect(table.poll(allocator, ids[0], 2) == .missing);
    try std.testing.expect(table.poll(allocator, replacement, 2) == .pending);
    try std.testing.expect(table.poll(allocator, ids[1], ttl_ms) == .missing);
    try std.testing.expect(table.poll(allocator, replacement, ttl_ms + 2) == .missing);
}

test "web_cdp result byte cap and completion expiry" {
    const allocator = std.testing.allocator;
    var table: Table = .{};
    defer table.clear(allocator);
    const old = try submitTestWork(&table, 0);
    const new = try submitTestWork(&table, 0);
    allocator.free(table.take(allocator, old, 1).?.params);
    allocator.free(table.take(allocator, new, 1).?.params);
    table.finish(allocator, old, 1, .{ .ok = try allocator.alloc(u8, 1) });
    table.finish(allocator, new, 2, .{ .ok = try allocator.alloc(u8, max_bytes) });
    try std.testing.expectEqual(@as(usize, max_bytes), table.bytes);
    try std.testing.expect(table.poll(allocator, old, 2) == .missing);
    table.sweep(allocator, ttl_ms + 1);
    try std.testing.expectEqual(@as(usize, max_bytes), table.bytes);
    table.sweep(allocator, ttl_ms + 2);
    try std.testing.expectEqual(@as(usize, 0), table.bytes);
}
