const std = @import("std");
const winrt = @import("winrt.zig");
const gen = @import("com_generated.zig");
const jobs = @import("web_cdp.zig");
const Allocator = std.mem.Allocator;
const HSTRING = winrt.HSTRING;
const HRESULT = i32;

// Windows App SDK 1.6.250108002 Microsoft.UI.Xaml.winmd.
pub const IWebView2 = extern struct {
    pub const IID = winrt.GUID{ .data1 = 0x2b2c76c2, .data2 = 0x997c, .data3 = 0x5069, .data4 = .{ 0xa8, 0xf0, 0x9b, 0x84, 0xcd, 0x7e, 0x62, 0x4b } };
    vtable: *const extern struct {
        inspectable: [6]usize,
        getCore: *const fn (*IWebView2, *?*Core) callconv(.winapi) HRESULT,
    },

    pub fn release(self: *IWebView2) void {
        _ = asInspectable(self).release();
    }
};

// Microsoft.Web.WebView2.Core.winmd from WebView2 SDK 1.0.2651.64.
// The getter and method are slots 7 and 54 of the default interface.
const Core = extern struct {
    vtable: *const extern struct {
        inspectable_and_settings: [7]usize,
        getSource: *const fn (*Core, *?HSTRING) callconv(.winapi) HRESULT,
        between_source_and_call: [46]usize,
        call: *const fn (*Core, HSTRING, HSTRING, *?*AsyncString) callconv(.winapi) HRESULT,
    },
};

// Windows.Foundation.IAsyncOperation<String>.
const AsyncString = extern struct {
    vtable: *const extern struct {
        inspectable: [6]usize,
        completed_accessors: [2]usize,
        getResults: *const fn (*AsyncString, *?HSTRING) callconv(.winapi) HRESULT,
    },
};

fn asInspectable(ptr: anytype) *winrt.IInspectable {
    return @ptrCast(ptr);
}

fn currentHost(core: *Core, allocator: Allocator) ?[]const u8 {
    var source: ?HSTRING = null;
    if (core.vtable.getSource(core, &source) < 0) return null;
    const handle = source orelse return null;
    defer winrt.deleteHString(handle);
    const utf8 = std.unicode.utf16LeToUtf8Alloc(allocator, winrt.hstringSliceRaw(handle)) catch return null;
    defer allocator.free(utf8);
    return jobs.originHost(utf8);
}

pub const Operation = struct {
    core: *Core,
    async_op: *AsyncString,
    info: *gen.IAsyncInfo,
    host: []const u8,
    id: usize,
    tab: u64,
    method: jobs.Method,
    deadline: i64,

    pub fn poll(self: Operation, allocator: Allocator) ?jobs.Result {
        var status: i32 = 0;
        const status_hr = self.info.lpVtbl.Status(self.info, &status);
        if (status_hr < 0) return .{ .hresult = status_hr };
        switch (status) {
            gen.AsyncStatus.Started => return null,
            gen.AsyncStatus.Completed => {
                const host = currentHost(self.core, allocator) orelse return .{ .err = "cdp_origin_not_allowed" };
                if (!std.mem.eql(u8, host, self.host)) return .{ .err = "cdp_origin_not_allowed" };
                var value: ?HSTRING = null;
                const hr = self.async_op.vtable.getResults(self.async_op, &value);
                if (hr < 0) return .{ .hresult = hr };
                const handle = value orelse return .{ .err = "cdp_empty_result" };
                defer winrt.deleteHString(handle);
                const utf16 = winrt.hstringSliceRaw(handle);
                if (utf16.len > jobs.max_bytes) return .{ .err = "cdp_result_too_large" };
                const utf8 = std.unicode.utf16LeToUtf8Alloc(allocator, utf16) catch return .{ .err = "cdp_result_encoding" };
                return .{ .ok = utf8 };
            },
            gen.AsyncStatus.Error => {
                // The metadata projection represents the ErrorCode value as
                // opaque; its ABI is a 32-bit HRESULT output.
                const getError: *const fn (*anyopaque, *HRESULT) callconv(.winapi) HRESULT = @ptrCast(self.info.lpVtbl.ErrorCode);
                var result_hr: HRESULT = 0;
                const hr = getError(self.info, &result_hr);
                return .{ .hresult = if (hr < 0) hr else result_hr };
            },
            else => return .{ .err = "cdp_canceled" },
        }
    }

    pub fn release(self: Operation, cancel: bool) void {
        if (cancel) self.info.cancel() catch {};
        self.info.release();
        _ = asInspectable(self.async_op).release();
        _ = asInspectable(self.core).release();
    }
};

pub const Start = union(enum) { active: Operation, failed: jobs.Result };

pub fn start(view: *IWebView2, allocator: Allocator, id: usize, work: jobs.Work, host: *[]const u8) Start {
    var core_ptr: ?*Core = null;
    const core_hr = view.vtable.getCore(view, &core_ptr);
    if (core_hr < 0) return .{ .failed = .{ .hresult = core_hr } };
    const core = core_ptr orelse return .{ .failed = .{ .err = "cdp_webview_not_ready" } };
    var keep_core = false;
    defer if (!keep_core) {
        _ = asInspectable(core).release();
    };

    const method = winrt.hstringRuntime(allocator, @tagName(work.method)) catch return .{ .failed = .{ .err = "cdp_method_encoding" } };
    defer winrt.deleteHString(method);
    const params = winrt.hstringRuntime(allocator, work.params) catch return .{ .failed = .{ .err = "cdp_params_encoding" } };
    defer winrt.deleteHString(params);
    host.* = currentHost(core, allocator) orelse return .{ .failed = .{ .err = "cdp_origin_not_allowed" } };

    var async_ptr: ?*AsyncString = null;
    const hr = core.vtable.call(core, method, params, &async_ptr);
    if (hr < 0) return .{ .failed = .{ .hresult = hr } };
    const async_op = async_ptr orelse return .{ .failed = .{ .err = "cdp_no_operation" } };
    const info = asInspectable(async_op).queryInterface(gen.IAsyncInfo) catch {
        _ = asInspectable(async_op).release();
        return .{ .failed = .{ .err = "cdp_no_async_info" } };
    };
    keep_core = true;
    return .{ .active = .{
        .core = core,
        .async_op = async_op,
        .info = info,
        .host = host.*,
        .id = id,
        .tab = work.tab,
        .method = work.method,
        .deadline = work.deadline,
    } };
}
