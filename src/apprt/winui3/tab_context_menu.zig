/// Tab right-click context menu for setting/clearing per-tab project/role labels
/// and resetting the elapsed-time counter.
const std = @import("std");
const Allocator = std.mem.Allocator;
const com = @import("com.zig");
const gen = @import("com_generated.zig");
const winrt = @import("winrt.zig");
const input_runtime = @import("input_runtime.zig");

const log = std.log.scoped(.winui3);

const VK_RETURN: i32 = 0x0D;
const VK_ESCAPE: i32 = 0x1B;

/// 8 distinct, muted-bright accent colors (ARGB) so tabs sharing a project/role
/// label automatically get the same top-strip color.
const ROLE_PALETTE = [_]u32{
    0xFF3A7AFE, // blue
    0xFF2EA080, // teal
    0xFF9A5CE6, // purple
    0xFFE8873A, // orange
    0xFF2CB5D8, // cyan
    0xFFD95B96, // rose
    0xFF6AB04C, // green
    0xFFE0B43C, // amber
};

/// Deterministic accent color for a non-empty project/role label (0 when empty).
pub fn accentColorForLabel(label: []const u8) u32 {
    const trimmed = std.mem.trim(u8, label, " \t\r\n");
    if (trimmed.len == 0) return 0;
    var hash: u32 = 2166136261;
    for (trimmed) |b| {
        hash ^= b;
        hash *%= 16777619;
    }
    return ROLE_PALETTE[hash % ROLE_PALETTE.len];
}

/// Format "<label> (<elapsed>)" for display in a TabViewItem header.
/// Under 1 hour: "Ghostty改修 (12m)". 1 hour or more: "Ghostty改修 (1h05m)".
pub fn formatPinnedLabelWithElapsed(buf: []u8, label: []const u8, elapsed_sec: u64) ![:0]const u8 {
    const total_min = elapsed_sec / 60;
    const hours = total_min / 60;
    const mins = total_min % 60;
    if (hours > 0) {
        return std.fmt.bufPrintZ(buf, "{s} ({d}h{d:0>2}m)", .{ label, hours, mins });
    }
    return std.fmt.bufPrintZ(buf, "{s} ({d}m)", .{ label, mins });
}

pub fn TabActionContext(comptime AppType: type) type {
    return struct {
        app: *AppType,
        tab_id: u64,
    };
}

pub fn InlineRenameContext(comptime AppType: type) type {
    return struct {
        app: *AppType,
        tab_id: u64,
        text_box: *com.ITextBox,
        finished: bool = false,
        element: *com.IUIElement,
        key: ?i64 = null,
        lost: ?i64 = null,

        pub fn dispose(self: *@This()) void {
            self.finished = true;
            if (self.key) |token| self.element.RemoveKeyDown(token) catch {};
            if (self.lost) |token| self.element.RemoveLostFocus(token) catch {};
            self.element.release();
            self.text_box.release();
            self.app.core_app.alloc.destroy(self);
        }

        fn finish(self: *@This(), commit: bool) void {
            if (self.finished) return;
            self.finished = true;
            defer self.dispose();

            const surface = self.app.findSurfaceByTabId(self.tab_id) orelse return;
            surface.rename_context = null;
            if (surface.closed) return;
            surface.is_renaming_label = false;

            if (commit) {
                const alloc = self.app.core_app.alloc;
                if (self.text_box.Text()) |text_h| {
                    defer if (text_h) |h| winrt.deleteHString(@ptrCast(h));
                    const utf16 = winrt.hstringSliceRaw(text_h);
                    if (std.unicode.utf16LeToUtf8Alloc(alloc, utf16)) |utf8| {
                        defer alloc.free(utf8);
                        surface.setPinnedLabel(utf8);
                    } else |_| {
                        surface.refreshTabHeaderNow();
                    }
                } else |_| {
                    surface.refreshTabHeaderNow();
                }
            } else {
                surface.refreshTabHeaderNow();
            }
            if (self.app.activeSurface() == surface) input_runtime.focusKeyboardTarget(self.app);
        }
    };
}

/// Attach a WinUI3 MenuFlyout (ContextFlyout) to a TabViewItem so users can
/// right-click any tab to set/clear its project/role label or reset its timer.
pub fn attach(app: anytype, surface: anytype, tvi_inspectable: *winrt.IInspectable) void {
    surface.menu_context = .{ .app = app, .tab_id = surface.tab_id };
    attachImpl(app, &surface.menu_context.?, tvi_inspectable) catch |err| {
        log.warn("tab_context_menu: attach failed for tab_id={}: {}", .{ surface.tab_id, err });
    };
}

fn attachImpl(app: anytype, ctx: anytype, tvi_inspectable: *winrt.IInspectable) !void {
    const AppType = @TypeOf(app.*);
    const Ctx = TabActionContext(AppType);
    const alloc = app.core_app.alloc;

    const flyout_class = try winrt.hstring("Microsoft.UI.Xaml.Controls.MenuFlyout");
    defer winrt.deleteHString(flyout_class);
    const flyout_insp = try winrt.activateInstance(flyout_class);
    defer _ = flyout_insp.release();
    const flyout = try flyout_insp.queryInterface(com.IMenuFlyout);
    defer flyout.release();
    const items = try flyout.Items();
    defer items.release();

    const Handler = gen.RoutedEventHandlerImpl(Ctx, *const fn (*Ctx, ?*anyopaque, ?*anyopaque) void);

    const onRename = struct {
        fn f(c: *Ctx, _: ?*anyopaque, _: ?*anyopaque) void {
            beginInlineRename(c.app, c.tab_id);
        }
    }.f;
    const onResetTimer = struct {
        fn f(c: *Ctx, _: ?*anyopaque, _: ?*anyopaque) void {
            const s = c.app.findSurfaceByTabId(c.tab_id) orelse return;
            if (!s.closed) s.resetElapsedTimer();
        }
    }.f;
    const onClear = struct {
        fn f(c: *Ctx, _: ?*anyopaque, _: ?*anyopaque) void {
            const s = c.app.findSurfaceByTabId(c.tab_id) orelse return;
            if (!s.closed) s.setPinnedLabel(null);
        }
    }.f;

    try addMenuItem(alloc, items, "案件名を設定...", Handler, ctx, &onRename);
    try addMenuItem(alloc, items, "タイマーをリセット", Handler, ctx, &onResetTimer);
    try addMenuItem(alloc, items, "案件名を解除", Handler, ctx, &onClear);

    const ui = try tvi_inspectable.queryInterface(com.IUIElement);
    defer ui.release();
    try ui.SetContextFlyout(@ptrCast(flyout_insp));
}

fn addMenuItem(
    alloc: Allocator,
    items: *com.IVector,
    label_utf8: []const u8,
    comptime Handler: type,
    ctx: anytype,
    comptime cb: anytype,
) !void {
    const class_name = try winrt.hstring("Microsoft.UI.Xaml.Controls.MenuFlyoutItem");
    defer winrt.deleteHString(class_name);
    const item_insp = try winrt.activateInstance(class_name);
    defer _ = item_insp.release();
    const menu_item = try item_insp.queryInterface(com.IMenuFlyoutItem);
    defer menu_item.release();

    const text = try winrt.hstringRuntime(alloc, label_utf8);
    defer winrt.deleteHString(text);
    try menu_item.SetText(text);

    const handler = try Handler.createWithIid(alloc, ctx, cb, &com.IID_RoutedEventHandler);
    defer handler.release();
    var token: i64 = 0;
    try menu_item.Click(handler.comPtr(), &token);
    try items.append(@ptrCast(item_insp));
}

fn beginInlineRename(app: anytype, tab_id: u64) void {
    beginInlineRenameImpl(app, tab_id) catch |err| {
        log.warn("tab_context_menu: beginInlineRename failed tab_id={}: {}", .{ tab_id, err });
        if (app.findSurfaceByTabId(tab_id)) |s| {
            s.is_renaming_label = false;
            s.refreshTabHeaderNow();
        }
    };
}

fn beginInlineRenameImpl(app: anytype, tab_id: u64) !void {
    const AppType = @TypeOf(app.*);
    const RenameCtx = InlineRenameContext(AppType);
    const alloc = app.core_app.alloc;

    const surface = app.findSurfaceByTabId(tab_id) orelse return;
    if (surface.closed or surface.is_renaming_label) return;
    for (app.surfaces.items, 0..) |candidate, idx| {
        if (candidate == surface and idx != app.active_surface_idx) {
            const tv = app.tab_view orelse return;
            try tv.SetSelectedIndex(@intCast(idx));
            break;
        }
    }
    if (app.activeSurface() != surface) return;
    const tvi_insp = surface.tab_view_item_inspectable orelse return;

    const tb_class = try winrt.hstring("Microsoft.UI.Xaml.Controls.TextBox");
    defer winrt.deleteHString(tb_class);
    const tb_insp = try winrt.activateInstance(tb_class);
    defer _ = tb_insp.release();

    const tb = try tb_insp.queryInterface(com.ITextBox);
    defer tb.release();

    if (tb_insp.queryInterface(com.IFrameworkElement)) |fe| {
        defer fe.release();
        fe.SetWidth(140.0) catch {};
    } else |_| {}

    const initial_text = surface.pinned_label orelse "";
    const init_hstr = try winrt.hstringRuntime(alloc, initial_text);
    defer winrt.deleteHString(init_hstr);
    try tb.SetText(init_hstr);

    const tb_ue = try tb_insp.queryInterface(com.IUIElement);
    defer tb_ue.release();
    const tvi = try tvi_insp.queryInterface(com.ITabViewItem);
    defer tvi.release();
    const ctx = try alloc.create(RenameCtx);
    _ = tb.lpVtbl.AddRef(@ptrCast(tb));
    _ = tb_ue.lpVtbl.AddRef(@ptrCast(tb_ue));
    ctx.* = .{
        .app = app,
        .tab_id = tab_id,
        .text_box = tb,
        .element = tb_ue,
    };

    errdefer if (surface.rename_context == ctx) surface.cancelRename();
    surface.rename_context = ctx;
    const KeyDelegate = gen.KeyEventHandlerImpl(RenameCtx, *const fn (*RenameCtx, ?*anyopaque, ?*anyopaque) void);
    const LostFocusDelegate = gen.RoutedEventHandlerImpl(RenameCtx, *const fn (*RenameCtx, ?*anyopaque, ?*anyopaque) void);

    const onKeyDown = struct {
        fn f(c: *RenameCtx, _: ?*anyopaque, args: ?*anyopaque) void {
            const ea: *com.IKeyRoutedEventArgs = @ptrCast(@alignCast(args orelse return));
            if ((ea.OriginalKey() catch return) == 0xe5) return; // VK_PROCESSKEY
            const vk = ea.Key() catch return;
            if (vk == VK_RETURN) {
                ea.SetHandled(true) catch {};
                c.finish(true);
            } else if (vk == VK_ESCAPE) {
                ea.SetHandled(true) catch {};
                c.finish(false);
            }
        }
    }.f;

    const onLostFocus = struct {
        fn f(c: *RenameCtx, _: ?*anyopaque, _: ?*anyopaque) void {
            c.finish(true);
        }
    }.f;

    const key_handler = try KeyDelegate.createWithIid(alloc, ctx, &onKeyDown, &com.IID_KeyEventHandler);
    defer key_handler.release();
    ctx.key = try tb_ue.AddKeyDown(key_handler.comPtr());

    const lost_handler = try LostFocusDelegate.createWithIid(alloc, ctx, &onLostFocus, &com.IID_RoutedEventHandler);
    defer lost_handler.release();
    ctx.lost = try tb_ue.AddLostFocus(lost_handler.comPtr());

    surface.is_renaming_label = true;

    try tvi.SetHeader(@ptrCast(tb_insp));

    if (!try tb_ue.focus(com.FocusState.Programmatic)) return error.FocusFailed;
    tb.SelectAll() catch {};
}

test "formatPinnedLabelWithElapsed formats minutes and hours" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("Ghostty改修 (0m)", try formatPinnedLabelWithElapsed(&buf, "Ghostty改修", 0));
    try std.testing.expectEqualStrings("Ghostty改修 (0m)", try formatPinnedLabelWithElapsed(&buf, "Ghostty改修", 59));
    try std.testing.expectEqualStrings("Ghostty改修 (12m)", try formatPinnedLabelWithElapsed(&buf, "Ghostty改修", 12 * 60 + 30));
    try std.testing.expectEqualStrings("Ghostty改修 (1h00m)", try formatPinnedLabelWithElapsed(&buf, "Ghostty改修", 3600));
    try std.testing.expectEqualStrings("Ghostty改修 (2h05m)", try formatPinnedLabelWithElapsed(&buf, "Ghostty改修", 2 * 3600 + 5 * 60));
}

test "accentColorForLabel is deterministic and returns 0 for blank" {
    try std.testing.expectEqual(@as(u32, 0), accentColorForLabel(""));
    try std.testing.expectEqual(@as(u32, 0), accentColorForLabel("   "));
    const c1 = accentColorForLabel("Ghostty改修");
    const c2 = accentColorForLabel("  Ghostty改修 ");
    try std.testing.expect(c1 != 0);
    try std.testing.expectEqual(c1, c2);
}
