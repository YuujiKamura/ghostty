/// WinUI 3 XAML Islands application runtime for Ghostty — AppHost.
///
/// Windows Terminal architecture: CreateWindowEx + DesktopWindowXamlSource
/// with NonClientIslandWindow for custom titlebar (DWM frame extension).
///
/// Key differences from winui3/App.zig:
///   - No IWindow — uses NonClientIslandWindow (own HWND + XAML Islands)
///   - No subclassing — wndproc is in nonclient_island_window.zig
///   - Window activation via ShowWindow/SetForegroundWindow (not IWindow.activate)
///   - XAML content set via DesktopWindowXamlSource.setContent (not IWindow.SetContent)
const App = @This();

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const windows = std.os.windows;
const build_config = @import("../../build_config.zig");
const apprt = @import("../../apprt.zig");
const CoreApp = @import("../../App.zig");
const CoreSurface = @import("../../Surface.zig");
const configpkg = @import("../../config.zig");
const input = @import("../../input.zig");
const Surface = @import("Surface.zig").Surface(App);
const key = @import("key.zig");
const winrt = @import("winrt.zig");
const bootstrap = @import("bootstrap.zig");
const com = @import("com.zig");
const gen = @import("com_generated.zig");
const os = @import("os.zig");
const com_aggregation = @import("com_aggregation.zig");
const ime = @import("ime.zig");
const tabview_runtime = @import("tabview_runtime.zig");
const profile_menu = @import("profile_menu.zig");
const tab_index = @import("tab_index.zig");
const split_view = @import("split_view.zig");
const tab_slot = @import("tab_slot.zig");
const tab_context_menu = @import("tab_context_menu.zig");
const flight_recorder = @import("flight_recorder.zig");
const session_restore = @import("session_restore.zig");
const renderer_perf = @import("../../renderer/perf.zig");
const tab_manager = @import("tab_manager.zig");
const input_runtime = @import("input_runtime.zig");
const caption_buttons_mod = @import("caption_buttons.zig");
const xaml_helpers = @import("xaml_helpers.zig");
const surface_binding = @import("surface_binding.zig");
const event_handlers = @import("event_handlers.zig");
const control_plane_mod = @import("control_plane.zig");
const ControlPlaneNative = control_plane_mod.ControlPlane;

const nonclient_island_window = @import("nonclient_island_window.zig");
const NonClientIslandWindow = nonclient_island_window.NonClientIslandWindow;
const Tsf = @import("tsf.zig");
const tsf_logic = @import("tsf_logic.zig");
const IpcServer = @import("ipc.zig");
const watchdog_mod = @import("watchdog.zig");
const cascade_detector_mod = @import("cascade_detector.zig");
const open_url = @import("open_url.zig");

/// IME coordinate caching system for Phase 3 stability improvements
const IMECoordinateCache = struct {
    last_cursor_x: u32 = 0,
    last_cursor_y: u32 = 0,
    last_screen_x: i32 = 0,
    last_screen_y: i32 = 0,
    last_ime_pos_x: f64 = 0,
    last_ime_pos_y: f64 = 0,
    last_update_time: i64 = 0,
    cache_valid: bool = false,

    const CACHE_DURATION_MS: i64 = 150; // Cache coordinates for 150ms
    const MIN_POSITION_CHANGE: i32 = 5; // Minimum pixel movement to invalidate
};

const log = std.log.scoped(.winui3);

/// Launch-time window-activation policy controlled by the
/// `KS_NO_ACTIVATE` environment variable. See the long-form comment in
/// `initXaml` step 5 for the rationale; the parser lives at module
/// scope so unit tests can drive it directly without booting the
/// WinUI3 runtime.
pub const NoActivateMode = enum { default, hide, visible };

/// Parse one `KS_NO_ACTIVATE` env-var value into a `NoActivateMode`.
/// Pure function — no I/O, no allocator, no globals — so the unit
/// test below can exhaustively cover the alias matrix:
///
///   `1` / `true` / `hide`            → `.hide`
///   `visible` / `show` / `background`→ `.visible`
///   anything else (incl. `0`, ``)    → `.default`
///
/// All matches are case-insensitive except the literal `1` (the
/// existing UIA suite contract specifies decimal `1`, not `01` or
/// other variants). Unknown values fall back to `.default` rather
/// than failing closed: an operator typo should not make an
/// interactive launch silently invisible.
pub fn parseNoActivateMode(raw: []const u8) NoActivateMode {
    if (std.mem.eql(u8, raw, "1") or
        std.ascii.eqlIgnoreCase(raw, "true") or
        std.ascii.eqlIgnoreCase(raw, "hide"))
    {
        return .hide;
    }
    if (std.ascii.eqlIgnoreCase(raw, "visible") or
        std.ascii.eqlIgnoreCase(raw, "show") or
        std.ascii.eqlIgnoreCase(raw, "background"))
    {
        return .visible;
    }
    return .default;
}

/// Read `KS_NO_ACTIVATE` from the process environment and dispatch
/// through `parseNoActivateMode`. Wraps the I/O so the call site in
/// `initXaml` stays one line; missing env var maps to `.default`.
fn readNoActivateMode(alloc: Allocator) NoActivateMode {
    const raw = std.process.getEnvVarOwned(alloc, "KS_NO_ACTIVATE") catch return .default;
    defer alloc.free(raw);
    return parseNoActivateMode(raw);
}

test "parseNoActivateMode: hide aliases" {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(NoActivateMode.hide, parseNoActivateMode("1"));
    try expectEqual(NoActivateMode.hide, parseNoActivateMode("true"));
    try expectEqual(NoActivateMode.hide, parseNoActivateMode("True"));
    try expectEqual(NoActivateMode.hide, parseNoActivateMode("TRUE"));
    try expectEqual(NoActivateMode.hide, parseNoActivateMode("hide"));
    try expectEqual(NoActivateMode.hide, parseNoActivateMode("Hide"));
    try expectEqual(NoActivateMode.hide, parseNoActivateMode("HIDE"));
}

test "parseNoActivateMode: visible aliases" {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(NoActivateMode.visible, parseNoActivateMode("visible"));
    try expectEqual(NoActivateMode.visible, parseNoActivateMode("Visible"));
    try expectEqual(NoActivateMode.visible, parseNoActivateMode("VISIBLE"));
    try expectEqual(NoActivateMode.visible, parseNoActivateMode("show"));
    try expectEqual(NoActivateMode.visible, parseNoActivateMode("Show"));
    try expectEqual(NoActivateMode.visible, parseNoActivateMode("background"));
    try expectEqual(NoActivateMode.visible, parseNoActivateMode("Background"));
    try expectEqual(NoActivateMode.visible, parseNoActivateMode("BACKGROUND"));
}

test "parseNoActivateMode: unknown values fall back to default" {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(NoActivateMode.default, parseNoActivateMode(""));
    try expectEqual(NoActivateMode.default, parseNoActivateMode("0"));
    try expectEqual(NoActivateMode.default, parseNoActivateMode("false"));
    try expectEqual(NoActivateMode.default, parseNoActivateMode("no"));
    try expectEqual(NoActivateMode.default, parseNoActivateMode("typo"));
    try expectEqual(NoActivateMode.default, parseNoActivateMode("01"));
    try expectEqual(NoActivateMode.default, parseNoActivateMode("2"));
    try expectEqual(NoActivateMode.default, parseNoActivateMode("hidden")); // not "hide"
}

test "parseNoActivateMode: hide and visible never overlap" {
    // Defensive: a typo halfway between the two ("show1") must not
    // accidentally match the `hide` arm via the literal `1` check.
    // The literal `1` is whole-string only.
    const expectEqual = std.testing.expectEqual;
    try expectEqual(NoActivateMode.default, parseNoActivateMode("show1"));
    try expectEqual(NoActivateMode.default, parseNoActivateMode("1show"));
    try expectEqual(NoActivateMode.default, parseNoActivateMode("hide1"));
}

fn postMessageWarn(hwnd: os.HWND, msg: os.UINT, wparam: os.WPARAM, lparam: os.LPARAM, msg_name: []const u8) bool {
    const result = os.PostMessageW(hwnd, msg, wparam, lparam);
    if (result == 0) {
        log.warn("PostMessageW failed msg={s} err={}", .{ msg_name, os.GetLastError() });
        return false;
    }
    return true;
}

/// Timer ID for live resize preview.
const RESIZE_TIMER_ID: usize = 1;
const TAB_CLOSE_POLL_INTERVAL_MS: u32 = 500;
const CLOSE_TAB_POLL_TIMER_ID: usize = 997;
const CLOSE_TAB_TIMER_ID: usize = 998;
const CLOSE_TIMER_ID: usize = 999;
const DUMP_VT_TIMER_ID: usize = 0xDEAD; // for debug VT dumps
const CONTEXT_MENU_NEW_TAB: usize = 1001;
const CONTEXT_MENU_CLOSE_TAB: usize = 1002;
const CONTEXT_MENU_PASTE: usize = 1003;
const CONTEXT_MENU_CLOSE_WINDOW: usize = 1004;
const HEARTBEAT_TIMER_ID: usize = 1000;
const HEARTBEAT_INTERVAL_MS: u32 = 100;
const UI_STALL_THRESHOLD_NS: i128 = 3 * std.time.ns_per_s;
const APPMODEL_ERROR_NO_PACKAGE: i32 = 15700;
const XamlClass = struct {
    const Application = "Microsoft.UI.Xaml.Application";
    const Window = "Microsoft.UI.Xaml.Window";
    const TabView = "Microsoft.UI.Xaml.Controls.TabView";
    const TabViewItem = "Microsoft.UI.Xaml.Controls.TabViewItem";
    const Border = "Microsoft.UI.Xaml.Controls.Border";
    const Grid = "Microsoft.UI.Xaml.Controls.Grid";
    const SolidColorBrush = "Microsoft.UI.Xaml.Media.SolidColorBrush";
    const VisualTreeHelper = "Microsoft.UI.Xaml.Media.VisualTreeHelper";
    const XamlControlsResources = "Microsoft.UI.Xaml.Controls.XamlControlsResources";
    const XamlMetadataProvider = "Microsoft.UI.Xaml.XamlTypeInfo.XamlControlsXamlMetaDataProvider";
    const SplitButton = "Microsoft.UI.Xaml.Controls.SplitButton";
    const MenuFlyout = "Microsoft.UI.Xaml.Controls.MenuFlyout";
};
const InitialTabTitle = "Terminal";

const InitCallback = com_aggregation.InitCallback(App);
const AppOuter = com_aggregation.AppOuter;
const guidEql = com_aggregation.guidEql;

extern "kernel32" fn GetCurrentPackageFullName(package_full_name_length: *u32, package_full_name: ?[*]u16) callconv(.winapi) i32;

const StartupStage = enum {
    not_started,
    xaml_entered,
    application_ready,
    window_ready,
    window_activated,
    content_ready,
    parity_checked,
    init_complete,
    failed,
};

const ExitIntent = enum {
    none,
    window_closed,
    terminate,
    request_close_window,
    quit_action,
    close_all_windows,
};

pub const KeyboardFocusTarget = enum {
    xaml_surface,
    ime_text_box,
};

pub const SplitMode = split_view.Mode;

test {
    _ = tab_context_menu;
    _ = flight_recorder;
    _ = split_view;
    _ = tab_slot;
    _ = @import("web_cdp.zig");
    _ = control_plane_mod;
    _ = session_restore;
    _ = tabview_runtime;
}

const TypedHandler = gen.TypedEventHandlerImpl(App, *const fn (*App, ?*anyopaque, ?*anyopaque) void);
const SelectionHandler = gen.SelectionChangedEventHandlerImpl(App, *const fn (*App, ?*anyopaque, ?*anyopaque) void);
const ResourceManagerRequestedHandler = gen.TypedEventHandlerImpl(App, *const fn (*App, ?*anyopaque, ?*anyopaque) void);
const TappedHandler = gen.TappedEventHandlerImpl(App, *const fn (*App, ?*anyopaque, ?*anyopaque) void);
const SplitPointerHandler = gen.PointerEventHandlerImpl(App, *const fn (*App, ?*anyopaque, ?*anyopaque) void);

/// The core application.
core_app: *CoreApp,
/// COM aggregation outer object that implements IXamlMetadataProvider.
/// Must be kept alive for the lifetime of the Application.
app_outer: AppOuter = undefined,

/// The WinUI 3 Application instance (needed for calling Exit() on shutdown).
xaml_app: ?*com.IApplication = null,
xaml_controls_resources: ?*winrt.IInspectable = null,

/// NonClientIslandWindow — owns the HWND and DesktopWindowXamlSource.
nci_window: ?*NonClientIslandWindow = null,

/// The native HWND (alias for nci_window.island.hwnd).
hwnd: ?os.HWND = null,

/// Our own input HWND — kept as a transparent child window for fallback/native
/// behaviors, but no longer the default keyboard text owner.
input_hwnd: ?os.HWND = null,

/// Desired keyboard focus owner. With direct TSF, focus stays on the
/// SwapChainPanel — TSF is associated with the main HWND and handles
/// IME composition directly without needing the TextBox.
keyboard_focus_target: KeyboardFocusTarget = .xaml_surface,

/// IME coordinate cache instance
ime_coord_cache: IMECoordinateCache = .{},
ime_composing: bool = false,
ime_last_had_result: bool = false,

/// All surfaces (one per tab).
surfaces: std.ArrayListUnmanaged(*Surface) = .{},

/// Mutex protecting the surfaces list for thread-safe access from CP and UI threads.
surfaces_mutex: std.Thread.Mutex = .{},

/// Thread-safe snapshot of surfaces for read-only access (CP thread).
/// Updated by the UI thread whenever 'surfaces' changes.
surfaces_snapshot: []const *Surface = &[_]*Surface{},
/// Index of the currently active/selected tab.
active_surface_idx: usize = 0,
/// Previously active tab index (used to pair with the active tab on split toggle).
last_active_surface_idx: ?usize = null,
/// Side-by-side / top-bottom 2-pane split view state.
split_mode: SplitMode = .none,
/// MaxWidth last applied to the TabView (event_handlers.capTabStripWidth).
tab_strip_max_width: f64 = 0,
/// First tab of the shown window (split_view.windowStart); the split shows
/// tabs [split_start, split_start + paneCount).
split_start: usize = 0,
split_button_panel: ?*com.IPanel = null,
split_button_ui: ?*com.IUIElement = null,
split_button_tapped_handler: ?*TappedHandler = null,
split_button_enter_handler: ?*SplitPointerHandler = null,
split_button_exit_handler: ?*SplitPointerHandler = null,
split_button_tapped_token: ?i64 = null,
split_button_enter_token: ?i64 = null,
split_button_exit_token: ?i64 = null,
/// One-line header above each split pane ("2  title"). Grid (background)
/// holding a ContentControl (text). Created lazily on first split.
split_headers: [split_view.MAX_PANES]?SplitHeader = .{null} ** split_view.MAX_PANES,
/// Tabs to reopen after "restart and restore tabs" (KS_RESTORE_FILE).
restore_plan: ?std.json.Parsed(session_restore.Plan) = null,
/// Command / folder for the next tab created (consumed by applyTabOverride).
pending_tab_override: ?session_restore.Tab = null,

/// Monotonic counter for stable tab IDs (never reused across tab close/create cycles).
next_tab_id: u64 = 1,

/// Guard flag: true while newTab/closeTab are mutating tab state.
/// onSelectionChanged skips updateSelectedTab while this is true.
tab_mutation_in_progress: bool = false,

/// CP push: timestamp (ms) of last notifyStatus call. Throttles to 1/sec.
cp_last_notify_ts: i64 = 0,
/// Atomic mirror of cp_last_notify_ts published for the cascade detector
/// thread (#231). Updated alongside cp_last_notify_ts in drainMailbox.
cp_last_notify_ms_atomic: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),

/// The TabView control that manages tabs.
tab_view: ?*com.ITabView = null,
add_tab_split_button: ?*com.ISplitButton = null,
profile_menu_flyout: ?*com.IMenuFlyout = null,
/// WT: _dragBar — XAML Border between tabs and caption buttons.
drag_bar: ?*com.IUIElement = null,
last_polled_tab_items_size: ?u32 = null,

/// The root grid (XamlSource.Content) — must be explicitly sized on WM_SIZE.
/// Windows Terminal sets _rootGrid.Width/Height on every resize; without this,
/// XAML layout doesn't track the actual window size correctly.
root_grid: ?*winrt.IInspectable = null,

/// The content grid (Row 1 of RootGrid) where SwapChainPanel is placed.
/// In Issue #28 architecture, SwapChainPanel lives here, NOT in TabViewItem.Content.
tab_content_grid: ?*winrt.IInspectable = null,

/// Whether the app is running.
running: bool = false,
/// Wall-clock nanosecond timestamp captured at App.init entry.
/// Used for cold-start timing instrumentation (PERF lines in debug log).
init_start_ns: i128 = 0,
startup_stage: StartupStage = .not_started,
startup_bootstrapped: bool = false,
parity_verified: bool = false,
exit_intent: ExitIntent = .none,
close_event_seen: bool = false,

/// Whether the user is currently in a modal resize/move loop.
/// Set by WM_ENTERSIZEMOVE / WM_EXITSIZEMOVE.
resizing: bool = false,

/// Pending size from WM_SIZE during modal resize. Applied on WM_EXITSIZEMOVE.
pending_size: ?struct { width: u32, height: u32 } = null,

/// Fullscreen state.
is_fullscreen: bool = false,
saved_style: usize = 0,
saved_placement: os.WINDOWPLACEMENT = .{},

/// TabView event handlers.
tab_close_handler: ?*TypedHandler = null,
add_tab_handler: ?*TypedHandler = null,
selection_changed_handler: ?*SelectionHandler = null,
layout_updated_handler: ?*TypedHandler = null,
resource_manager_requested_handler: ?*ResourceManagerRequestedHandler = null,
tab_close_token: ?i64 = null,
add_tab_token: ?i64 = null,
selection_changed_token: ?i64 = null,
layout_updated_token: ?i64 = null,
resource_manager_requested_token: ?i64 = null,

/// Cached VisualTreeHelper statics for hit-testing in drag bar.
vth_statics: ?*com.IVisualTreeHelperStatics = null,
/// Cached XamlReader statics for dynamic tab vector slot injection (SET_TAB_SLOT).
xaml_reader_statics: ?*com.IXamlReaderStatics = null,
/// Optional side-channel control plane for session-aware automation.
/// Uses the Zig-native control plane (replaces Rust DLL).
control_plane: ?*ControlPlaneNative = null,

/// Cached window title to prevent redundant SetWindowTextW calls.
window_title: ?[:0]u8 = null,

/// TSF (Text Services Framework) implementation for IME composition.
tsf_impl: ?Tsf.TsfImplementation = null,

/// Timestamp (ms since epoch) when tsfHandleOutput last committed text.
/// Consumed by the next CharacterReceived to suppress the matching first
/// non-ASCII unit that may also arrive through the XAML input path after a TSF
/// commit. 0 means "no pending commit". The receiver also treats a
/// timestamp older than tsf_logic.STALE_COMMIT_THRESHOLD_MS as stale so
/// the suppression does not eat the first Japanese char of an unrelated
/// later typing burst (e.g. via a mobile/remote input bridge).
tsf_just_committed_at_ms: i64 = 0,
/// First UTF-16 code unit of the pending TSF commit, for exact duplicate matching.
tsf_just_committed_first_unit: u16 = 0,

/// DispatcherQueueController — must be kept alive for the lifetime of the app.
dq_controller: ?*winrt.IInspectable = null,

/// DispatcherQueue for thread-safe TryEnqueue wakeup (avoids PostMessageW deprioritization).
dispatcher_queue: ?*gen.IDispatcherQueue = null,

/// Named Pipe IPC server for cross-process communication.
ipc_server: ?*IpcServer = null,

/// UI-thread heartbeat watchdog (Tier 1, issue #212).
/// Updated from the UI thread on every HEARTBEAT_TIMER_ID tick (~100ms).
/// Read from the watchdog background thread to detect UI-thread stalls.
///
/// DEPRECATED (#235): The i128 type cannot be atomic-stored on x86_64 MSVC
/// ReleaseFast (no native 16-byte atomic, no libcall fallback). All write
/// sites and the watchdogLoop reader use `last_ui_heartbeat_ns_i64` below.
/// Field retained to avoid struct-layout churn; remove in a follow-up.
last_ui_heartbeat_ns: std.atomic.Value(i128) = std.atomic.Value(i128).init(0),
last_ui_stall_ms: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
ui_stalled_reported: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
watchdog_stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
watchdog_thread: ?std.Thread = null,

/// Phase 4 (#232) i64 mirror of `last_ui_heartbeat_ns`. The Phase 4
/// watchdog uses i64 because Zig atomics top out at 64-bit. Updated
/// alongside the i128 value on every HEARTBEAT_TIMER_ID tick.
last_ui_heartbeat_ns_i64: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),

/// Phase 4 (#232) in-process UI-thread crash-guard. Lives next to the
/// soft Tier 1 watchdog above but escalates to dump + process.exit(2)
/// per "stuck > crash". Configured via env vars; see watchdog.zig.
phase4_watchdog: ?watchdog_mod.Watchdog = null,

/// Cascade deadlock detector (#231) — apprt-local chain breakers that
/// observe wakeup backlog, drain-tick latency, CP push staleness, and
/// "watchdog near-fire" heartbeat distance. Logs precursor signals
/// *before* the Phase 4 watchdog has to crash the process. Entirely in
/// `src/apprt/winui3/` per #231 fork-stewardship rule. See cascade_detector.zig.
cascade_stats: cascade_detector_mod.Stats = .{},
cascade_detector: ?cascade_detector_mod.Detector = null,

/// Renderer thread OS handle, registered with the cascade detector so it
/// can call SetThreadPriority(ABOVE_NORMAL) when Signal 5 (renderer_locked)
/// fires, and restore NORMAL after 3 quiet polls. Owned by the renderer
/// thread itself (we do not OpenThread/CloseHandle here); this field is
/// just a published reference for the detector poll thread to use.
///
/// Companion to `feat-stream-handler-lf-yield` — the two mitigations layer
/// additively (termio yields more often, renderer is scheduled harder).
/// See `cascade_detector.zig` for the FSM contract.
renderer_thread_handle: ?os.HANDLE = null,

// Wakeup coalescing (issue #214). Under high-frequency producer wakeups
// (e.g. PTY byte storm during Claude xhigh thinking bursts) DispatcherQueue
// .TryEnqueue does NOT coalesce identical handler instances — each wakeup
// stacks another drainMailbox callback, so the UI thread spends time on
// redundant empty drains instead of other pump work. This flag elides
// redundant enqueues: wakeup() only calls TryEnqueue when CAS(false→true)
// wins; drainMailbox clears the flag at entry so a wakeup concurrent with
// tick still schedules a fresh drain. Safe because core_app.tick drains the
// full mailbox on every invocation.
wakeup_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

/// Cached configuration snapshot (Tier 4, issue #212 P0 #4).
/// configpkg.Config.load performs synchronous disk I/O (XDG config dirs,
/// platform-specific app-data dirs, theme dir scans) which deterministically
/// stalls the UI thread on Ctrl+T. We load once at App.init, serve newTab
/// from this cache via clone-under-lock, and refresh on .reload_config on a
/// background thread.
cached_config: ?configpkg.Config = null,
cached_config_lock: std.Thread.Mutex = .{},
cached_config_epoch: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

/// Get a surface by index. Thread-safe (acquires surfaces_mutex).
/// Returns the Surface pointer with the mutex released — caller must not
/// hold the pointer across any operation that could mutate surfaces.
pub fn getSurface(self: *App, idx: usize) ?*Surface {
    self.surfaces_mutex.lock();
    defer self.surfaces_mutex.unlock();
    const snapshot = self.surfaces_snapshot;
    if (idx >= snapshot.len) return null;
    return snapshot[idx];
}

/// Get the number of active surfaces. Thread-safe (acquires surfaces_mutex).
pub fn countSurfaces(self: *App) usize {
    self.surfaces_mutex.lock();
    defer self.surfaces_mutex.unlock();
    return self.surfaces_snapshot.len;
}

/// Clone the cached Config under the cache lock for use on the UI thread.
/// Caller owns the returned Config and must call deinit().
/// Falls back to a synchronous Config.load if the cache is empty (e.g.
/// init-time load failed). Issue #212 P0 #4.
pub fn cloneCachedConfig(self: *App) !configpkg.Config {
    const alloc = self.core_app.alloc;
    self.cached_config_lock.lock();
    if (self.cached_config) |*cached| {
        const cloned = cached.clone(alloc) catch |err| {
            self.cached_config_lock.unlock();
            log.warn("cloneCachedConfig: clone failed err={} — falling back to sync Config.load", .{err});
            return try configpkg.Config.load(alloc);
        };
        self.cached_config_lock.unlock();
        return cloned;
    }
    self.cached_config_lock.unlock();
    log.warn("cloneCachedConfig: cache miss — falling back to sync Config.load", .{});
    return try configpkg.Config.load(alloc);
}

/// Reload the cached Config on a detached background thread and swap it
/// atomically. Safe to call from the UI thread — returns immediately.
/// Issue #212 P0 #4.
pub fn reloadConfigAsync(self: *App) void {
    const thread = std.Thread.spawn(.{}, reloadConfigThreadMain, .{self}) catch |err| {
        log.warn("reloadConfigAsync: spawn failed err={} — running reload inline", .{err});
        reloadConfigThreadMain(self);
        return;
    };
    thread.detach();
}

fn reloadConfigThreadMain(self: *App) void {
    const alloc = self.core_app.alloc;
    const new_config = configpkg.Config.load(alloc) catch |err| {
        log.warn("reloadConfigThreadMain: Config.load failed err={}", .{err});
        return;
    };

    self.cached_config_lock.lock();
    var old_opt = self.cached_config;
    self.cached_config = new_config;
    _ = self.cached_config_epoch.fetchAdd(1, .acq_rel);
    self.cached_config_lock.unlock();

    if (old_opt) |*old| old.deinit();

    log.info("reloadConfigThreadMain: config cache refreshed (epoch={d})", .{
        self.cached_config_epoch.load(.acquire),
    });
}

/// Update the thread-safe surfaces snapshot. Must be called on the UI thread
/// after any modification to self.surfaces.
/// The old snapshot is freed while holding the mutex so that CP-thread readers
/// that acquire the mutex before reading cannot observe a freed pointer.
pub fn updateSurfacesSnapshot(self: *App) !void {
    const alloc = self.core_app.alloc;
    const new_snapshot = try alloc.dupe(*Surface, self.surfaces.items);

    self.surfaces_mutex.lock();
    const old = self.surfaces_snapshot;
    self.surfaces_snapshot = new_snapshot;
    // Free old snapshot inside the lock so no reader can access it after free.
    if (old.len > 0) alloc.free(old);
    self.surfaces_mutex.unlock();
}

pub fn init(
    self: *App,
    core_app: *CoreApp,
    opts: struct {},
) !void {
    _ = opts;

    // Cold-start timing baseline. All PERF_INIT lines below report elapsed
    // milliseconds since this point. Stored on self at the end so initXaml
    // (called later from Application.Start callback) can chain off the same
    // baseline. Also published to the renderer-side perf module so the D3D11
    // backend can stamp first-Present relative to the same epoch (see
    // src/renderer/perf.zig — kept inside the renderer namespace so backends
    // don't reach across into apprt for a shared mutable global).
    const init_start_ns = std.time.nanoTimestamp();
    renderer_perf.setStartupBaseline(init_start_ns);
    var prev_ns = init_start_ns;

    log.info("App.init: ENTRY (winui3)", .{});

    // Redirect stderr to a debug log file so log output is preserved for GUI apps.
    os.attachDebugConsole();
    perfStep("attachDebugConsole", init_start_ns, &prev_ns);

    // Detach the conhost window that Windows auto-allocates because ghostty.exe
    // is linked as a CONSOLE subsystem binary (see src/build/GhosttyExe.zig).
    // Stderr was already redirected to the log file by attachDebugConsole(), and
    // SetStdHandle's value survives FreeConsole(), so panic/log output is preserved.
    // Doing this at startup (instead of at normal-shutdown only) guarantees the
    // conhost goes away even when the process lingers — IPC server, watchdog,
    // child-process handle inheritance, or abnormal exit paths previously kept
    // the console alive after the main window closed.
    _ = os.FreeConsole();
    perfStep("FreeConsole", init_start_ns, &prev_ns);

    // WT: BufferedPaintInit() — required once before BeginBufferedPaint in WM_PAINT.
    _ = os.BufferedPaintInit();
    perfStep("BufferedPaintInit", init_start_ns, &prev_ns);

    // Install a Vectored Exception Handler to capture details of
    // STATUS_STOWED_EXCEPTION before the process terminates.
    _ = os.AddVectoredExceptionHandler(1, &stowedExceptionHandler);
    perfStep("VEH install", init_start_ns, &prev_ns);

    // Request 1ms timer resolution for smooth animation timing.
    _ = os.timeBeginPeriod(1);
    perfStep("timeBeginPeriod", init_start_ns, &prev_ns);

    logPackageIdentity();
    perfStep("logPackageIdentity", init_start_ns, &prev_ns);

    // Step 1: Bootstrap the Windows App SDK runtime.
    bootstrap.init() catch |err| {
        log.err("App.init: bootstrap FAILED err={}", .{err});
        log.err("Windows App SDK bootstrap failed: {}", .{err});
        return error.AppInitFailed;
    };
    perfStep("bootstrap.init", init_start_ns, &prev_ns);

    // Step 2: Initialize WinRT.
    winrt.hrCheck(winrt.RoInitialize(winrt.RO_INIT_SINGLETHREADED)) catch |err| {
        log.err("App.init: RoInitialize FAILED err={}", .{err});
        log.err("RoInitialize failed: {}", .{err});
        return error.AppInitFailed;
    };
    perfStep("RoInitialize", init_start_ns, &prev_ns);

    // Step 3: Create a DispatcherQueue for the current thread.
    // This is required before creating any XAML objects.
    const dq_opts = winrt.DispatcherQueueOptions{};
    const dq_controller = winrt.createDispatcherQueueController(&dq_opts) catch |err| {
        log.err("App.init: DispatcherQueue FAILED err={}", .{err});
        log.err("CreateDispatcherQueueController failed: {}", .{err});
        return error.AppInitFailed;
    };
    perfStep("DispatcherQueue", init_start_ns, &prev_ns);

    // IDispatcherQueue QI is deferred to initXaml — XAML must be initialized first.

    self.* = .{
        .core_app = core_app,
        .surfaces = .{},
        .running = true,
        .init_start_ns = init_start_ns,
        .dq_controller = dq_controller,
        .dispatcher_queue = null,
    };
    {
        const ts = std.time.nanoTimestamp();
        // Skip i128 atomic .store: x86_64 MSVC has no native 16-byte atomic
        // store and ReleaseFast won't libcall (#235). The i64 mirror is what
        // the Phase 4 watchdog actually consumes.
        self.last_ui_heartbeat_ns_i64.store(@as(i64, @truncate(ts)), .release);
    }

    // Prime the config cache synchronously at init so the UI thread never has
    // to touch disk on the newTab hot path (issue #212 P0 #4). The cost here
    // is the same disk I/O that would happen on first Ctrl+T anyway, just
    // moved to startup where a one-time stall is expected.
    if (configpkg.Config.load(core_app.alloc)) |loaded| {
        self.cached_config = loaded;
        self.cached_config_epoch.store(1, .release);
        log.info("App.init: config cache primed (epoch=1)", .{});
    } else |err| {
        log.warn("App.init: config cache prime failed err={} — newTab will fall back to sync load", .{err});
    }
    perfStep("config cache prime", init_start_ns, &prev_ns);

    // Window/UI creation happens inside run() via Application.Start(callback).
    // WinUI 3 requires Window creation on the XAML thread which is set up by Start().
    log.info("WinUI 3 Islands runtime initialized (window creation deferred to run)", .{});
    log.info(
        "PERF_INIT: total App.init = {d:.1}ms",
        .{@as(f64, @floatFromInt(std.time.nanoTimestamp() - init_start_ns)) / 1_000_000.0},
    );
    // Stable marker preserved for existing log-grep tests
    // (test-05-ghost-demo, run-all-tests phase1-ghost-demo-smoke). Keep the
    // exact wording — changing it has historically broken the lifecycle
    // test grep.
    log.info("App.init: EXIT OK", .{});
}

/// Log the elapsed wall-clock time for a startup step.
/// Emits two numbers per step: cumulative ms since `init_start_ns`, and
/// delta ms since `prev_ns` (the previous perfStep call). `prev_ns` is
/// updated in place so the next call measures the next step's duration.
/// Format intentionally machine-grep-friendly: `PERF_INIT step="X" t=AAAms d=BBBms`
fn perfStep(name: []const u8, init_start_ns: i128, prev_ns: *i128) void {
    const now_ns = std.time.nanoTimestamp();
    const total_ms = @as(f64, @floatFromInt(now_ns - init_start_ns)) / 1_000_000.0;
    const delta_ms = @as(f64, @floatFromInt(now_ns - prev_ns.*)) / 1_000_000.0;
    prev_ns.* = now_ns;
    log.info("PERF_INIT step=\"{s}\" t={d:.1}ms d={d:.1}ms", .{ name, total_ms, delta_ms });
}

/// COM callback entry point for Application.Start() delegate.
/// Called from com_aggregation.InitCallback.invokeFn.
pub fn onApplicationStart(self: *App) winrt.HRESULT {
    // Time gap between App.init exit and XAML thread callback firing.
    log.info(
        "PERF_INIT step=\"onApplicationStart entry\" t={d:.1}ms d=-",
        .{@as(f64, @floatFromInt(std.time.nanoTimestamp() - self.init_start_ns)) / 1_000_000.0},
    );
    self.initXaml() catch |err| {
        log.err("initXaml failed in Application.Start callback: {}", .{err});
        return winrt.E_FAIL;
    };
    return winrt.S_OK;
}

/// Internal XAML initialization — called from onApplicationStart.
fn initXaml(self: *App) !void {
    var prev_ns = std.time.nanoTimestamp();
    log.info("initXaml: START (winui3)", .{});
    log.info("initXaml: creating NonClientIslandWindow inside XAML thread", .{});
    self.startup_bootstrapped = false;
    self.parity_verified = false;
    self.setStartupStage(.xaml_entered);
    errdefer self.setStartupStage(.failed);

    // Step 0: Create the Application instance via COM aggregation — UNCHANGED.
    try self.createAggregatedApplication();
    self.setStartupStage(.application_ready);
    perfStep("createAggregatedApplication", self.init_start_ns, &prev_ns);

    // Step 1: Create NonClientIslandWindow (CreateWindowEx + DWM frame).
    log.debug("initXaml step 1: NonClientIslandWindow.init...", .{});
    const nci = try self.core_app.alloc.create(NonClientIslandWindow);
    errdefer self.core_app.alloc.destroy(nci);
    try nci.init(self);
    log.debug("initXaml step 1 OK: HWND=0x{x}", .{@intFromPtr(nci.island.hwnd)});
    perfStep("NonClientIslandWindow.init (HWND created)", self.init_start_ns, &prev_ns);

    // Step 2: Initialize DesktopWindowXamlSource with our window's WindowId.
    log.debug("initXaml step 2: island.initialize...", .{});
    try nci.island.initialize();
    log.debug("initXaml step 2 OK: DesktopWindowXamlSource initialized", .{});
    perfStep("DesktopWindowXamlSource.initialize", self.init_start_ns, &prev_ns);

    // Step 3: Create drag bar AFTER DXWS initialization.
    // WS_EX_LAYERED on child windows fails (err=183) if called before
    // the WinUI3 runtime is initialized. Deferring to after step 2.
    nci.createDragBarIfNeeded();
    if (nci.drag_bar_hwnd) |db| {
        log.debug("initXaml step 3: drag_bar_hwnd=0x{x}", .{@intFromPtr(db)});
    } else {
        log.warn("initXaml step 3: drag_bar creation FAILED", .{});
    }

    self.nci_window = nci;
    self.hwnd = nci.island.hwnd;
    self.setStartupStage(.window_ready);

    // Obtain IDispatcherQueue via GetForCurrentThread() (WT pattern).
    // DispatcherQueueController.QI fails, but the static factory works after XAML init.
    dq_init: {
        const class_name = winrt.hstring("Microsoft.UI.Dispatching.DispatcherQueue") catch |err| {
            log.warn("initXaml: hstring creation failed err={}", .{err});
            break :dq_init;
        };
        defer winrt.deleteHString(class_name);
        if (winrt.getActivationFactory(gen.IDispatcherQueueStatics, class_name)) |statics| {
            defer statics.release();
            self.dispatcher_queue = statics.getForCurrentThread() catch |err| blk: {
                log.warn("initXaml: GetForCurrentThread failed err={}, falling back to PostMessageW", .{err});
                break :blk null;
            };
            if (self.dispatcher_queue != null) {
                log.info("initXaml: IDispatcherQueue obtained via GetForCurrentThread — TryEnqueue wakeup enabled", .{});
            }
        } else |err| {
            log.warn("initXaml: DispatcherQueue activation factory failed err={}, falling back to PostMessageW", .{err});
        }
    } // dq_init

    // Step 3.5: Enable XAML debug diagnostics.
    if (self.xaml_app) |xa| {
        self.enableDebugSettings(xa);
    }

    // Step 4: Load XamlControlsResources (themes).
    if (self.xaml_app) |xa| {
        self.loadXamlResources(xa);
    }

    // Step 5: Show the window.
    //
    // `KS_NO_ACTIVATE` env var controls launch-time activation. The
    // default (env unset) is unchanged: `SW_SHOWNORMAL` plus
    // `SetForegroundWindow` so an interactive launch ends up focused.
    // Two opt-in modes exist for non-interactive callers:
    //
    //   `KS_NO_ACTIVATE=hide` (also `1` / `true`)
    //       → `SW_HIDE`. Window is invisible. The HWND stays alive
    //         so UIA / CP / SendMessage automation can still drive it.
    //         Used by the UIA suite and the cascade-deadlock repro
    //         (`tests/winui3/test-helpers.psm1`) where popping a
    //         window on top of the developer's interactive work
    //         would be intrusive.
    //
    //   `KS_NO_ACTIVATE=visible` (also `show` / `background`)
    //       → `SW_SHOWNOACTIVATE`. Window is visible at normal size,
    //         taskbar entry appears, but foreground / focus stays
    //         with whatever process had it before launch. Used by
    //         background batch launchers (deckpilot e2e tests,
    //         scripted spawn-many) where the operator wants to see
    //         the window land but does not want their typing
    //         redirected mid-stream.
    const no_activate_mode: NoActivateMode = readNoActivateMode(self.core_app.alloc);
    switch (no_activate_mode) {
        .hide => {
            _ = os.ShowWindow(self.hwnd.?, os.SW_HIDE);
            _ = os.UpdateWindow(self.hwnd.?);
            log.debug("initXaml step 5: ShowWindow(HIDE) — KS_NO_ACTIVATE=hide", .{});
        },
        .visible => {
            // SW_SHOWNOACTIVATE: visible at normal size, no
            // SetForegroundWindow follow-up — focus stays with the
            // previously-foreground window. Taskbar entry appears
            // so a human can click into the window if they want.
            _ = os.ShowWindow(self.hwnd.?, os.SW_SHOWNOACTIVATE);
            _ = os.UpdateWindow(self.hwnd.?);
            log.debug("initXaml step 5: ShowWindow(SHOWNOACTIVATE) — KS_NO_ACTIVATE=visible", .{});
        },
        .default => {
            _ = os.ShowWindow(self.hwnd.?, os.SW_SHOWNORMAL);
            _ = os.UpdateWindow(self.hwnd.?);
            _ = os.SetForegroundWindow(self.hwnd.?);
            log.debug("initXaml step 5: ShowWindow + SetForegroundWindow OK", .{});
        },
    }
    self.setStartupStage(.window_activated);
    perfStep("ShowWindow (window visible)", self.init_start_ns, &prev_ns);

    // Step 6: Create XAML content (TabView + SwapChainPanel).
    try self.createWindowContent();
    perfStep("createWindowContent", self.init_start_ns, &prev_ns);
    try self.scheduleDebugActions();
    self.syncVisualDiagnostics();

    // Register Tapped handlers on XAML caption buttons (Min/Max/Close).
    // DWM does NOT render caption buttons when WM_NCCALCSIZE removes the NC area.
    // We must draw them ourselves (Pattern A: WT/Magpie approach).
    // Buttons are defined in TabViewRoot.xaml alongside AddTabSplitButton.
    if (self.root_grid) |rg| {
        caption_buttons_mod.install(rg, self.hwnd.?);
    }

    // Step 6.5: Re-assert drag bar Z-order after XAML content is set.
    // setContent() may internally reposition the interop HWND, pushing it
    // above the drag bar. Force interop back to BOTTOM and drag bar to TOP.
    if (self.nci_window) |nci2| {
        if (nci2.island.interop_hwnd) |ih| {
            _ = os.SetWindowPos(ih, os.HWND_BOTTOM, 0, 0, 0, 0, os.SWP_NOMOVE | os.SWP_NOSIZE | os.SWP_NOACTIVATE);
        }
        if (nci2.drag_bar_hwnd) |db| {
            _ = os.SetWindowPos(db, os.HWND_TOP, 0, 0, 0, 0, os.SWP_NOMOVE | os.SWP_NOSIZE | os.SWP_NOACTIVATE);
        }
        log.debug("initXaml step 6.5: drag bar Z-order re-asserted", .{});
    }

    // Step 7: Create native input windows (input overlay for IME).
    self.setupNativeInputWindows();

    // Step 7.5: Cache VisualTreeHelper for hit-testing in drag bar.
    const vth_class = winrt.hstring(XamlClass.VisualTreeHelper) catch null;
    if (vth_class) |vc| {
        defer winrt.deleteHString(vc);
        self.vth_statics = winrt.getActivationFactory(com.IVisualTreeHelperStatics, vc) catch null;
        if (self.vth_statics != null) {
            log.info("initXaml: VisualTreeHelper statics cached for hit-testing", .{});
        }
    }

    input_runtime.focusKeyboardTarget(self);
    self.startup_bootstrapped = true;
    self.setStartupStage(.content_ready);
    perfStep("content_ready (initXaml DONE)", self.init_start_ns, &prev_ns);
    log.info("initXaml: content_ready, entering message loop", .{});

    // --- IPC Server (Named Pipe) ---
    self.ipc_server = if (self.hwnd) |hwnd|
        IpcServer.init(self.core_app.alloc, hwnd) catch |err| blk: {
            log.err("IPC server init failed: {}", .{err});
            break :blk null;
        }
    else
        null;
    if (self.ipc_server != null) log.info("IPC server started", .{});

    // --- Control Plane (optional, env-gated) ---
    const cp_enabled = ControlPlaneNative.isEnabled(self.core_app.alloc);
    log.debug("control_plane: isEnabled={}", .{@intFromBool(cp_enabled)});
    if (cp_enabled) {
        log.debug("control_plane: hwnd={}", .{@intFromPtr(self.hwnd)});
        if (self.hwnd) |hwnd| {
            self.control_plane = ControlPlaneNative.create(
                self.core_app.alloc,
                hwnd,
                @ptrCast(self),
                controlPlaneCaptureState,
                controlPlaneCaptureTail,
                controlPlaneCaptureHistory,
                controlPlaneListTabIds,
            ) catch |err| blk: {
                log.err("control_plane: create FAILED err={s}", .{@errorName(err)});
                break :blk null;
            };
            log.info("control_plane: create OK ptr={}", .{@intFromPtr(self.control_plane)});

            // Now that CP is active, refresh tab titles and window title
            // to include the tab ID prefix and session name.
            const tab_count = self.countSurfaces();
            var i: usize = 0;
            while (i < tab_count) : (i += 1) {
                if (self.getSurface(i)) |surface| {
                    if (surface.getTitle()) |t| {
                        surface.setTabTitle(t);
                    }
                }
            }
            self.syncWindowTitleToActiveSurface();
        }
    }

    // --- Parity Validation ---
    self.validateIslandsParity() catch |err| {
        log.err("validateIslandsParity: CRITICAL_FAIL: {}", .{err});
        return;
    };
    self.parity_verified = true;
    self.setStartupStage(.parity_checked);
    self.setStartupStage(.init_complete);
    if (self.restore_plan != null) self.finishRestore() else self.applyLaunchSplitMode();

    // Dump visual tree after layout pass (needs message pump running).
    // Use SetTimer with 500ms delay so XAML has time to measure+arrange.
    if (comptime builtin.mode == .Debug) {
        _ = os.SetTimer(self.hwnd.?, DUMP_VT_TIMER_ID, 500, null);
    }

    // Tier 1 UI-thread heartbeat (issue #212). Arm WM_TIMER for heartbeat
    // updates, then spawn a background poller that flags stalls.
    {
        const ts = std.time.nanoTimestamp();
        // Skip i128 atomic .store on x86_64 MSVC ReleaseFast (#235).
        self.last_ui_heartbeat_ns_i64.store(@as(i64, @truncate(ts)), .release);
    }
    _ = os.SetTimer(self.hwnd.?, HEARTBEAT_TIMER_ID, HEARTBEAT_INTERVAL_MS, null);
    self.watchdog_thread = std.Thread.spawn(.{}, watchdogLoop, .{self}) catch |err| blk: {
        log.warn("watchdog spawn failed: {}", .{err});
        break :blk null;
    };

    // Phase 4 (#232) in-process UI-thread crash-guard. Sits alongside
    // the soft Tier 1 watchdog above but escalates to snapshot dump +
    // process.exit(2) once the UI thread has been wedged longer than
    // KS_WATCHDOG_TIMEOUT_MS (default 5s). Stuck > crash. Disable
    // explicitly via `KS_WATCHDOG=disabled` if a debugger is attached.
    if (self.hwnd) |hwnd_for_wd| {
        const cfg = watchdog_mod.Config.fromEnv(self.core_app.alloc);
        self.phase4_watchdog = watchdog_mod.Watchdog.init(
            cfg,
            hwnd_for_wd,
            &self.last_ui_heartbeat_ns_i64,
        );
        if (self.phase4_watchdog) |*wd| {
            wd.start() catch |err| {
                log.warn("phase4 watchdog start failed: {}", .{err});
                self.phase4_watchdog = null;
            };
        }
    }

    // Cascade detector (#231) — apprt-local chain breakers. Sits alongside
    // the Phase 4 watchdog and observes precursor signals (wakeup backlog,
    // long ticks, CP push staleness, watchdog near-fire) so we can log a
    // CASCADE WARNING *before* the watchdog has to crash the process. All
    // observability stays inside `src/apprt/winui3/` per #231 fork-stewardship
    // rule — no upstream-shared file edits.
    {
        const cfg = cascade_detector_mod.Config.fromEnv(self.core_app.alloc);
        const watchdog_timeout_ms: u64 = if (self.phase4_watchdog) |wd|
            wd.cfg.timeout_ms
        else
            5000;
        const view = cascade_detector_mod.View{
            .stats = &self.cascade_stats,
            .wakeup_pending = &self.wakeup_pending,
            .cp_last_notify_ms = &self.cp_last_notify_ms_atomic,
            .last_ui_heartbeat_ns = &self.last_ui_heartbeat_ns_i64,
            .watchdog_timeout_ms = watchdog_timeout_ms,
        };
        self.cascade_detector = cascade_detector_mod.Detector.init(cfg, view);
        if (self.cascade_detector) |*det| {
            if (self.control_plane) |cp| {
                det.setControlPlane(cp);
            }
            det.setCallback(cascadeOnFire, self);
            // If the renderer thread handle is already known by the time
            // the detector starts, hand it over up-front. In practice the
            // renderer thread is spawned per-Surface (later than App init),
            // so this is usually wired through `setRendererThreadHandle`
            // when the first Surface comes up.
            det.setRendererThreadHandle(self.renderer_thread_handle);
            det.start() catch |err| {
                log.warn("cascade detector start failed: {}", .{err});
                self.cascade_detector = null;
            };
        }
    }
}

/// Publish the renderer thread's OS handle to the cascade detector so it
/// can raise/lower the renderer's OS priority during Signal 5 storms.
///
/// Caller retains ownership of the handle (the detector does not duplicate
/// or close it). Pass `null` to clear the registration when the renderer
/// thread is being torn down.
///
/// This is the apprt-side hook for the priority-boost mitigation that
/// layers with `feat-stream-handler-lf-yield`. See cascade_detector.zig.
pub fn setRendererThreadHandle(self: *App, handle: ?os.HANDLE) void {
    self.renderer_thread_handle = handle;
    if (self.cascade_detector) |*det| {
        det.setRendererThreadHandle(handle);
    }
}

/// Cascade detector callback (#231). Fired from the detector poll thread
/// when 2+ precursor signals are coincident under `KS_CASCADE_DETECTOR=trigger`.
/// Must NOT block — we just log and let the Phase 4 watchdog take over if
/// the UI thread actually wedges.
fn cascadeOnFire(ctx: ?*anyopaque) void {
    const self: *App = @ptrCast(@alignCast(ctx.?));
    log.err(
        "cascade detector fired callback: phase4_watchdog={s} — watch for follow-on watchdog snapshot",
        .{if (self.phase4_watchdog == null) "absent" else "armed"},
    );
}

/// Background poller that detects UI-thread stalls by comparing now against
/// the last heartbeat timestamp. Runs until watchdog_stop is set.
fn watchdogLoop(self: *App) void {
    while (!self.watchdog_stop.load(.acquire)) {
        std.Thread.sleep(1 * std.time.ns_per_s);
        if (self.watchdog_stop.load(.acquire)) break;

        // Read the i64 mirror (#235): x86_64 MSVC ReleaseFast can't atomic-
        // load i128. The i64 truncation is safe because nanoTimestamp() is
        // only ~292 years before it overflows i64 (year 2262).
        const last_i64 = self.last_ui_heartbeat_ns_i64.load(.acquire);
        if (last_i64 == 0) continue;
        const last: i128 = last_i64;
        const now = std.time.nanoTimestamp();
        const delta: i128 = now - last;
        if (delta >= UI_STALL_THRESHOLD_NS) {
            const stall_ms: u64 = @intCast(@divTrunc(delta, std.time.ns_per_ms));
            self.last_ui_stall_ms.store(stall_ms, .release);
            if (!self.ui_stalled_reported.swap(true, .acq_rel)) {
                log.warn("ui_stall detected stall_ms={} threshold_ms=3000", .{stall_ms});
            }
        }
    }
}

fn dumpVisualTreeRoot(self: *App) void {
    if (!self.running or self.close_event_seen) return;
    const nci = self.nci_window orelse return;
    const xaml_source = nci.island.xaml_source orelse return;

    const vth_class = winrt.hstring(XamlClass.VisualTreeHelper) catch return;
    defer winrt.deleteHString(vth_class);
    var vth_guard = winrt.ComRef(com.IVisualTreeHelperStatics).init(winrt.getActivationFactory(com.IVisualTreeHelperStatics, vth_class) catch |err| {
        log.warn("dumpVisualTreeRoot: getActivationFactory failed: {}", .{err});
        return;
    });
    defer vth_guard.deinit();
    const vth = vth_guard.get();

    // The root of the visual tree in XAML Islands is the content of the DesktopWindowXamlSource.
    const root_raw = xaml_source.getContent() catch return;
    const root_insp: *winrt.IInspectable = @ptrCast(@alignCast(root_raw));
    defer _ = root_insp.release();
    log.info("--- VISUAL TREE DUMP START ---", .{});
    self.dumpVisualTree(vth, root_insp, 0);
    log.info("--- VISUAL TREE DUMP END ---", .{});
    // Dump surface vs panel size comparison.
    for (self.surfaces.items) |surface| {
        const ssize = surface.getSize() catch continue;
        var panel_w: f64 = 0;
        var panel_h: f64 = 0;
        if (surface.swap_chain_panel) |panel| {
            if (panel.queryInterface(com.IFrameworkElement)) |fe| {
                defer fe.release();
                panel_w = fe.ActualWidth() catch 0;
                panel_h = fe.ActualHeight() catch 0;
            } else |_| {}
        }
        const sc = @as(f64, @floatCast(surface.content_scale.x));
        log.debug("SIZE COMPARE: surface={}x{} panel_dip={d:.1}x{d:.1} panel_px={d:.0}x{d:.0} scale={d:.2}", .{
            ssize.width, ssize.height, panel_w, panel_h, panel_w * sc, panel_h * sc, sc,
        });
    }
}

fn dumpVisualTree(_: *App, vth: *com.IVisualTreeHelperStatics, element: ?*winrt.IInspectable, depth: usize) void {
    dumpVisualTreeImpl(vth, element, depth);
}

fn dumpVisualTreeImpl(vth: *com.IVisualTreeHelperStatics, element: ?*winrt.IInspectable, depth: usize) void {
    const elem = element orelse return;

    // Get runtime class name
    var name_hstr: ?winrt.HSTRING = null;
    const hr = elem.lpVtbl.GetRuntimeClassName(elem, &name_hstr);
    if (hr == 0) {
        if (name_hstr) |hs| {
            defer winrt.deleteHString(hs);
            const slice16 = winrt.hstringSliceRaw(hs);
            var utf8_buf: [256]u8 = undefined;
            const n = std.unicode.utf16LeToUtf8(&utf8_buf, slice16) catch 0;
            const name = if (n > 0) utf8_buf[0..n] else "Unknown";
            // Get ActualWidth/ActualHeight via IFrameworkElement
            var aw: f64 = -1;
            var ah: f64 = -1;
            if (elem.queryInterface(com.IFrameworkElement)) |fe| {
                defer fe.release();
                aw = fe.ActualWidth() catch -1;
                ah = fe.ActualHeight() catch -1;
            } else |_| {}
            log.debug("VT[{d}] {s} actual={d:.1}x{d:.1}", .{ depth, name, aw, ah });
        } else {
            log.debug("VT[{d}] <null-name>", .{depth});
        }
    } else {
        log.debug("VT[{d}] <no-name>", .{depth});
    }

    // QI for IDependencyObject — VisualTreeHelper methods require IDependencyObject, not IInspectable.
    const dep_obj = elem.queryInterface(com.IDependencyObject) catch {
        log.debug("VT[{d}] QI IDependencyObject failed", .{depth});
        return;
    };
    defer dep_obj.release();

    const count = vth.getChildrenCount(dep_obj) catch |err| blk: {
        log.debug("VT[{d}] getChildrenCount FAILED: {}", .{ depth, @intFromError(err) });
        break :blk @as(i32, 0);
    };
    log.debug("VT[{d}] children={d}", .{ depth, count });
    var i: i32 = 0;
    while (i < count) : (i += 1) {
        if (vth.getChild(dep_obj, i)) |child| {
            defer child.release();
            const child_insp: *winrt.IInspectable = @ptrCast(@alignCast(child));
            dumpVisualTreeImpl(vth, child_insp, depth + 1);
        } else |_| {}
    }
}

fn setStartupStage(self: *App, stage: StartupStage) void {
    self.startup_stage = stage;
    log.info("startup stage: {s}", .{startupStageLabel(stage)});
}

fn startupStageLabel(stage: StartupStage) []const u8 {
    return switch (stage) {
        .not_started => "not_started",
        .xaml_entered => "xaml_entered",
        .application_ready => "application_ready",
        .window_ready => "window_ready",
        .window_activated => "window_activated",
        .content_ready => "content_ready",
        .parity_checked => "parity_checked",
        .init_complete => "init_complete",
        .failed => "failed",
    };
}

fn setExitIntent(self: *App, intent: ExitIntent) void {
    if (self.exit_intent == .none) {
        self.exit_intent = intent;
    }
    log.info("exit intent: {s}", .{exitIntentLabel(self.exit_intent)});
}

fn exitIntentLabel(intent: ExitIntent) []const u8 {
    return switch (intent) {
        .none => "none",
        .window_closed => "window_closed",
        .terminate => "terminate",
        .request_close_window => "request_close_window",
        .quit_action => "quit_action",
        .close_all_windows => "close_all_windows",
    };
}

fn createAggregatedApplication(self: *App) !void {
    // Step 0: Create the Application instance via IApplicationFactory with COM aggregation.
    const app_class = try winrt.hstring(XamlClass.Application);
    defer winrt.deleteHString(app_class);
    log.info("initXaml step 0: Creating Application with COM aggregation...", .{});

    self.app_outer.init();

    const provider_class = winrt.hstring(XamlClass.XamlMetadataProvider) catch null;
    if (provider_class) |pc| {
        defer winrt.deleteHString(pc);
        const provider_inspectable = winrt.activateInstance(pc) catch |err| blk: {
            log.warn("XamlControlsXamlMetaDataProvider activation failed: {}", .{err});
            break :blk null;
        };
        if (provider_inspectable) |pi| {
            self.app_outer.provider = pi.queryInterface(com.IXamlMetadataProvider) catch null;
            if (self.app_outer.provider != null) {
                log.info("initXaml step 0: XamlControlsXamlMetaDataProvider OK", .{});
            }
        }
    }

    log.info("initXaml step 0: getActivationFactory(IApplicationFactory)...", .{});
    var app_factory_guard = winrt.ComRef(com.IApplicationFactory).init(try winrt.getActivationFactory(com.IApplicationFactory, app_class));
    defer app_factory_guard.deinit();
    const app_factory = app_factory_guard.get();
    log.info("initXaml step 0: calling CreateInstance(outer=0x{x})...", .{@intFromPtr(self.app_outer.outerPtr())});
    const result = try app_factory.CreateInstance(self.app_outer.outerPtr());
    log.info("initXaml step 0: CreateInstance returned inner=0x{x} instance=0x{x}", .{
        @intFromPtr(result.inner), @intFromPtr(result.instance),
    });
    self.app_outer.inner = @ptrCast(@alignCast(result.inner));

    self.xaml_app = result.instance.queryInterface(com.IApplication) catch null;
    if (self.xaml_app) |xa| {
        self.resource_manager_requested_handler = ResourceManagerRequestedHandler.createWithIid(
            self.core_app.alloc,
            self,
            &onResourceManagerRequested,
            &com.IID_TypedEventHandler_ResourceManagerRequested,
        ) catch |err| blk: {
            log.warn("failed to create ResourceManagerRequested handler: {}", .{err});
            break :blk null;
        };
        if (self.resource_manager_requested_handler) |h| {
            // IApplication2 has ResourceManagerRequested event
            const xa2 = xa.queryInterface(gen.IApplication2) catch |err| blk: {
                log.warn("failed to QI IApplication2: {}", .{err});
                break :blk null;
            };
            if (xa2) |app2| {
                self.resource_manager_requested_token = app2.AddResourceManagerRequested(h.comPtr()) catch |err| blk2: {
                    log.warn("failed to register ResourceManagerRequested handler: {}", .{err});
                    break :blk2 null;
                };
            } else {
                self.resource_manager_requested_token = null;
            }
            log.info("initXaml step 0: ResourceManagerRequested handler registered token={}", .{
                self.resource_manager_requested_token orelse -1,
            });
        }
    }
    log.info("initXaml step 0 OK: Application created with IXamlMetadataProvider", .{});
}

fn createWindowContent(self: *App) !void {
    var prev_ns = std.time.nanoTimestamp();

    // Create TabView root (RootGrid) using the islands-specific tabview_runtime.
    const xaml_source = self.nci_window.?.island.xaml_source orelse return error.AppInitFailed;
    const tv = try self.createTabViewRoot(xaml_source);
    self.tab_view = tv;
    perfStep("  createTabViewRoot", self.init_start_ns, &prev_ns);

    if (tv) |tab_view| {
        tabview_runtime.configureDefaults(tab_view);
    }
    perfStep("  tabview_runtime.configureDefaults", self.init_start_ns, &prev_ns);

    // Populate the profile dropdown menu with detected shells.
    if (self.profile_menu_flyout) |flyout| {
        profile_menu.populateProfileMenu(self.core_app.alloc, flyout, self) catch |err| {
            log.warn("Failed to populate profile menu: {}", .{err});
        };
    }
    perfStep("  populateProfileMenu", self.init_start_ns, &prev_ns);

    // Restarted by "restart and restore tabs": the first tab reopens the
    // saved first tab (see applyTabOverride).
    self.loadRestorePlan();

    // Create initial Surface and content.
    try self.createInitialSurfaceContent(tv);
    perfStep("  createInitialSurfaceContent", self.init_start_ns, &prev_ns);

    if (tv) |tab_view| {
        try self.registerTabViewHandlers(tab_view);
    }
    perfStep("  registerTabViewHandlers", self.init_start_ns, &prev_ns);
}

fn scheduleDebugActions(self: *App) !void {
    if (comptime builtin.mode == .Debug) {
        if (self.tab_view != null and self.hwnd != null) {
            self.last_polled_tab_items_size = try self.currentTabItemsSize();
            _ = os.SetTimer(self.hwnd.?, CLOSE_TAB_POLL_TIMER_ID, TAB_CLOSE_POLL_INTERVAL_MS, null);
        }
    }
}

fn syncVisualDiagnostics(self: *App) void {
    // In the islands variant, window_runtime diagnostics are not applicable
    // (they use IWindow). Just log the state.
    _ = self;
    log.info("syncVisualDiagnostics: islands mode (no IWindow diagnostics)", .{});
}

fn setupNativeInputWindows(self: *App) void {
    // In XAML Islands mode, we create the input overlay but do NOT subclass
    // child windows (we own the wndproc, no subclassing needed).
    const input_overlay = @import("input_overlay.zig");
    if (self.hwnd) |hwnd| {
        self.input_hwnd = input_overlay.createInputWindow(hwnd, @intFromPtr(self));
        if (self.input_hwnd) |input_hwnd| {
            _ = os.ImmAssociateContextEx(input_hwnd, null, os.IACE_DEFAULT);
            // keyboard_focus_target stays .xaml_surface — TSF is the sole IME handler.
            log.debug("setupNativeInputWindows: input HWND=0x{x} created; text owner=xaml_surface (TSF direct)", .{@intFromPtr(input_hwnd)});
        } else {
            log.warn("setupNativeInputWindows: WARNING input_hwnd creation FAILED", .{});
        }
    }

    // Initialize TSF for IME composition display.
    // CRITICAL: Initialize directly in self.tsf_impl, NOT a local variable.
    // TSF stores pointers to our inline COM objects (&self.tsf_impl._compositionSinkObj etc.)
    // during initialize(). If we init a local and copy, those pointers become dangling.
    self.tsf_impl = Tsf.TsfImplementation{};
    self.tsf_impl.?.initialize() catch |err| {
        log.err("TSF: initialize failed: {}", .{err});
        self.tsf_impl = null;
        return;
    };
    // Wire up callbacks for text output, preedit display, and cursor positioning.
    self.tsf_impl.?._userdata = @ptrCast(self);
    self.tsf_impl.?._handleOutput = &tsfHandleOutput;
    self.tsf_impl.?._handlePreedit = &tsfHandlePreedit;
    self.tsf_impl.?._getCursorRect = &tsfGetCursorRect;
    if (self.hwnd) |h| {
        self.tsf_impl.?.associateFocus(h);
    }
    log.info("setupNativeInputWindows: TSF initialized OK", .{});
}

// ---------------------------------------------------------------
// TSF callback infrastructure
// ---------------------------------------------------------------

/// TSF callback: finalized text — send each codepoint to the active surface's PTY.
fn tsfHandleOutput(userdata: ?*anyopaque, utf8: []const u8) void {
    const app: *App = @ptrCast(@alignCast(userdata orelse return));
    const surface = app.activeSurface() orelse return;
    log.debug("TSF tsfHandleOutput: {} bytes, pending_keydown={s}", .{ utf8.len, @tagName(surface.pending_keydown) });

    // CRITICAL: Clear pending_keydown before sending TSF output.
    // When IME confirms with Enter, WM_KEYDOWN sets pending_keydown=.consumed.
    // If we don't clear it, the first handleCharEvent call will see .consumed
    // and silently drop the first character — causing "kanji missing" bug.
    surface.pending_keydown = .none;

    // Signal the first committed unit so the XAML duplicate guard can match
    // the actual TSF output instead of swallowing any unrelated Unicode text.
    if (tsf_logic.firstUtf16Unit(utf8)) |first_unit| {
        app.tsf_just_committed_first_unit = first_unit;
        app.tsf_just_committed_at_ms = std.time.milliTimestamp();
    } else {
        app.tsf_just_committed_first_unit = 0;
        app.tsf_just_committed_at_ms = 0;
    }

    // Decode UTF-8 into codepoints and send each as a UTF-16 char event,
    // which follows the same path as IME commit via handleCharEvent.
    // Logic extracted to tsf_logic.decodeAndEmitUtf16 for testability.
    const emit_fn = struct {
        // Capture surface via a global — decodeAndEmitUtf16 takes a plain fn ptr.
        threadlocal var active_surface: ?*Surface = null;
        fn emit(code_unit: u16) void {
            if (active_surface) |s| s.handleCharEvent(code_unit);
        }
    };
    emit_fn.active_surface = surface;
    _ = tsf_logic.decodeAndEmitUtf16(utf8, &emit_fn.emit);
    emit_fn.active_surface = null;
    log.debug("TSF tsfHandleOutput: done, pending_keydown={s}", .{@tagName(surface.pending_keydown)});
}

/// TSF callback: preedit text — forward to the active surface's core preedit display.
fn tsfHandlePreedit(userdata: ?*anyopaque, text: ?[]const u8) void {
    const app: *App = @ptrCast(@alignCast(userdata orelse return));
    const surface = app.activeSurface() orelse return;
    surface.core_surface.preeditCallback(text) catch |err| {
        log.err("TSF tsfHandlePreedit error: {}", .{err});
    };
}

/// TSF callback: cursor screen rect — used for IME candidate window positioning.
fn tsfGetCursorRect(userdata: ?*anyopaque) os.RECT {
    const app: *App = @ptrCast(@alignCast(userdata orelse return os.RECT{}));
    const surface = app.activeSurface() orelse return os.RECT{};
    const hwnd = app.hwnd orelse return os.RECT{};

    // Get cursor position for caching logic.
    //
    // UI-thread non-blocking invariant (#212 Tier 4 P0 #1):
    // renderer_state.mutex is held by the renderer thread every frame and by
    // termio during PTY parsing. Under load, a blocking lock() here can stall
    // the UI thread for seconds (this callback runs on the UI thread from
    // WM_KEYDOWN / TSF advise sink). Use tryLock and fall back to the last
    // cached RECT on contention — the IME candidate window will be positioned
    // at the last-known-good coordinates instead of freezing the UI.
    const cache = &app.ime_coord_cache;
    const current_time = std.time.milliTimestamp();

    var cursor_x: u32 = cache.last_cursor_x;
    var cursor_y: u32 = cache.last_cursor_y;
    const got_lock = surface.core_surface.renderer_state.mutex.tryLock();
    if (got_lock) {
        cursor_x = surface.core_surface.renderer_state.terminal.screens.active.cursor.x;
        cursor_y = surface.core_surface.renderer_state.terminal.screens.active.cursor.y;
        surface.core_surface.renderer_state.mutex.unlock();
    } else if (cache.cache_valid) {
        // Lock contended; return cached RECT immediately so the UI thread
        // doesn't block on the renderer/termio mutex.
        const cell_height_cached: i32 =
            if (cache.last_ime_pos_y > 0) @intFromFloat(cache.last_ime_pos_y - cache.last_ime_pos_y) else 20;
        log.debug("TSF GetTextExt: mutex contended, returning cached RECT screen=({d},{d}) [TRYLOCK-FALLBACK]", .{
            cache.last_screen_x, cache.last_screen_y,
        });
        return os.RECT{
            .left = cache.last_screen_x,
            .top = cache.last_screen_y,
            .right = cache.last_screen_x + 1,
            .bottom = cache.last_screen_y + cell_height_cached,
        };
    }
    // else: lock contended AND no cache yet — fall through; imePoint() below
    // does not require the renderer mutex, so we can still produce a RECT.

    // Check cache validity (Phase 3 coordinate stabilization)
    const cache_expired = (current_time - cache.last_update_time) > IMECoordinateCache.CACHE_DURATION_MS;
    const cursor_moved = (cursor_x != cache.last_cursor_x) or (cursor_y != cache.last_cursor_y);

    if (cache.cache_valid and !cache_expired and !cursor_moved) {
        const cell_height: i32 = if (cache.last_ime_pos_y > 0) @intFromFloat(cache.last_ime_pos_y - cache.last_ime_pos_y) else 20;
        log.info("TSF GetTextExt: using cached coordinates cursor=({d},{d}) screen=({d},{d}) [CACHED]", .{ cursor_x, cursor_y, cache.last_screen_x, cache.last_screen_y });
        return os.RECT{
            .left = cache.last_screen_x,
            .top = cache.last_screen_y,
            .right = cache.last_screen_x + 1,
            .bottom = cache.last_screen_y + cell_height,
        };
    }

    // Calculate fresh coordinates
    const ime_pos = surface.core_surface.imePoint();
    var pt = os.POINT{ .x = @intFromFloat(ime_pos.x), .y = @intFromFloat(ime_pos.y) };
    const client_pt = pt;
    _ = os.ClientToScreen(hwnd, &pt);
    const cell_height: i32 = if (ime_pos.height > 0) @intFromFloat(ime_pos.height) else 20;

    // Check if coordinates changed significantly (Phase 3 stabilization)
    const significant_change = !cache.cache_valid or
        @abs(pt.x - cache.last_screen_x) > IMECoordinateCache.MIN_POSITION_CHANGE or
        @abs(pt.y - cache.last_screen_y) > IMECoordinateCache.MIN_POSITION_CHANGE;

    if (significant_change) {
        // Update cache with new coordinates
        cache.last_cursor_x = cursor_x;
        cache.last_cursor_y = cursor_y;
        cache.last_screen_x = pt.x;
        cache.last_screen_y = pt.y;
        cache.last_ime_pos_x = ime_pos.x;
        cache.last_ime_pos_y = ime_pos.y;
        cache.last_update_time = current_time;
        cache.cache_valid = true;

        log.info("TSF GetTextExt: UPDATED cache cursor=({d},{d}) ime_pos=({d:.2},{d:.2}) client=({d},{d}) screen=({d},{d}) size=({d:.2}x{d:.2}) cell_h={d} hwnd=0x{x}", .{ cursor_x, cursor_y, ime_pos.x, ime_pos.y, client_pt.x, client_pt.y, pt.x, pt.y, ime_pos.width, ime_pos.height, cell_height, @intFromPtr(hwnd) });
    } else {
        log.info("TSF GetTextExt: coordinate change too small ({d},{d}), using cached screen=({d},{d}) [STABILIZED]", .{ @abs(pt.x - cache.last_screen_x), @abs(pt.y - cache.last_screen_y), cache.last_screen_x, cache.last_screen_y });
        // Use cached coordinates for stability
        pt.x = cache.last_screen_x;
        pt.y = cache.last_screen_y;
    }

    return os.RECT{
        .left = pt.x,
        .top = pt.y,
        .right = pt.x + 1,
        .bottom = pt.y + cell_height,
    };
}

fn createTabViewRoot(self: *App, xaml_source: *com.IDesktopWindowXamlSource) !?*com.ITabView {
    return tabview_runtime.createRoot(self, xaml_source, XamlClass.TabView);
}

fn createInitialSurfaceContent(self: *App, tab_view: ?*com.ITabView) !void {
    const alloc = self.core_app.alloc;

    log.info("initXaml step 8: Creating initial Surface...", .{});
    var config = try self.cloneCachedConfig();
    defer config.deinit();
    self.applyTabOverride(&config);

    var surface = try alloc.create(Surface);
    errdefer alloc.destroy(surface);
    try surface.init(self, self.core_app, &config, null);
    errdefer surface.deinit();

    // Assign a stable monotonic tab ID (same as newTabWithProfile).
    surface.tab_id = self.next_tab_id;
    self.next_tab_id += 1;

    {
        self.surfaces_mutex.lock();
        defer self.surfaces_mutex.unlock();
        try self.surfaces.append(alloc, surface);
    }
    try self.updateSurfacesSnapshot();

    // Initial surface size is already derived from HWND/tab_content_grid inside
    // Surface.init() before ConPTY spawns; XAML onSizeChanged refines it once
    // layout completes.
    log.info("initXaml step 8: initial surface size={}x{} (DIP)", .{ surface.size.width, surface.size.height });

    // Prefer outer_grid (slots + surface_grid) over bare SwapChainPanel.
    const panel: *winrt.IInspectable = surface.contentRoot() orelse return;

    if (tab_view) |tv| {
        // Issue #28 architecture: TabViewItem.Content = dummy Border,
        // SwapChainPanel goes into tab_content_grid (Row 1 of RootGrid).
        const tvi_inspectable = try self.activateXamlType(XamlClass.TabViewItem);
        var tvi_guard = winrt.ComRef(com.ITabViewItem).init(try tvi_inspectable.queryInterface(com.ITabViewItem));
        defer tvi_guard.deinit();
        const tvi = tvi_guard.get();

        const initial_title = try winrt.hstring("Terminal");
        defer winrt.deleteHString(initial_title);
        var boxed_title_guard = winrt.ComRef(winrt.IInspectable).init(try self.boxString(initial_title));
        defer boxed_title_guard.deinit();
        try tvi.SetHeader(boxed_title_guard.get());
        try tvi.SetIsClosable(true);

        // Set dummy Border as TabViewItem.Content (required for drag-drop, not for rendering).
        {
            var cc_guard = winrt.ComRef(com.IContentControl).init(try tvi_inspectable.queryInterface(com.IContentControl));
            defer cc_guard.deinit();
            const border_class = try winrt.hstring(XamlClass.Border);
            defer winrt.deleteHString(border_class);
            var border_guard = winrt.ComRef(winrt.IInspectable).init(try winrt.activateInstance(border_class));
            defer border_guard.deinit();
            try cc_guard.get().SetContent(@as(?*anyopaque, @ptrCast(border_guard.get())));
            log.info("initXaml step 8: TabViewItem dummy Border content set", .{});
        }

        const tab_items_ptr: *com.IVector = @ptrCast(@alignCast(try tv.TabItems()));
        var tab_items_guard = winrt.ComRef(com.IVector).init(tab_items_ptr);
        defer tab_items_guard.deinit();
        try tab_items_guard.get().append(@ptrCast(tvi_inspectable));
        surface.tab_view_item_inspectable = tvi_inspectable;
        tab_context_menu.attach(self, surface, tvi_inspectable);

        const items_size = try tab_items_guard.get().getSize();
        log.info("initXaml step 8: TabViewItem appended, TabItems.size={}", .{items_size});

        try tv.SetSelectedIndex(0);

        surface_binding.updateSelectedTab(self, 0);
        log.info("initXaml step 8: surface panel added via updateSelectedTab", .{});
    } else {
        // Single-panel mode: SwapChainPanel directly as XamlSource content.
        const xaml_source = self.nci_window.?.island.xaml_source orelse return error.AppInitFailed;
        try xaml_source.setContent(@as(?*anyopaque, @ptrCast(panel)));
        log.info("initXaml step 8 OK: SwapChainPanel set as XamlSource content (single-tab)", .{});
    }
}

fn registerTabViewHandlers(self: *App, tab_view: ?*com.ITabView) !void {
    if (tab_view != null) {
        const alloc = self.core_app.alloc;
        self.tab_close_handler = try TypedHandler.createWithIid(alloc, self, &onTabCloseRequested, &com.IID_TypedEventHandler_TabCloseRequested);
        log.debug(
            "registerTabViewHandlers: AddTabCloseRequested start tab_view=0x{x} handler=0x{x}",
            .{ @intFromPtr(tab_view.?), @intFromPtr(self.tab_close_handler.?) },
        );
        self.tab_close_token = try tab_view.?.AddTabCloseRequested(self.tab_close_handler.?.comPtr());
        log.debug("registerTabViewHandlers: AddTabCloseRequested success token={}", .{self.tab_close_token.?});
        log.info("initXaml step 7.5: TabCloseRequested handler registered", .{});
        self.add_tab_handler = try TypedHandler.createWithIid(alloc, self, &onAddTabButtonClick, &com.IID_TypedEventHandler_AddTabButtonClick);
        self.add_tab_token = try tab_view.?.AddAddTabButtonClick(self.add_tab_handler.?.comPtr());
        log.info("initXaml step 7.5: AddTabButtonClick handler registered", .{});
        self.selection_changed_handler = try SelectionHandler.createWithIid(alloc, self, &onSelectionChanged, &com.IID_SelectionChangedEventHandler);
        self.selection_changed_token = try tab_view.?.AddSelectionChanged(self.selection_changed_handler.?.comPtr());
        log.info("initXaml step 7.5: SelectionChanged handler registered", .{});

        // WT: _OnDragBarSizeChanged — re-position drag bar after XAML layout.
        self.layout_updated_handler = try TypedHandler.createWithIid(alloc, self, &onLayoutUpdated, &com.IID_EventHandler_LayoutUpdated);
        const fe = try tab_view.?.queryInterface(com.IFrameworkElement);
        defer fe.release();
        self.layout_updated_token = try fe.AddLayoutUpdated(self.layout_updated_handler.?.comPtr());
        log.info("initXaml step 7.5: LayoutUpdated handler registered (drag bar repositioning)", .{});

        if (self.split_button_ui) |split_ui| {
            self.split_button_tapped_handler = try TappedHandler.createWithIid(alloc, self, &onSplitButtonTapped, &com.IID_TappedEventHandler);
            self.split_button_tapped_token = split_ui.AddTapped(self.split_button_tapped_handler.?.comPtr()) catch null;
            self.split_button_enter_handler = try SplitPointerHandler.createWithIid(alloc, self, &onSplitButtonPointerEntered, &gen.IID_PointerEventHandler);
            self.split_button_enter_token = split_ui.AddPointerEntered(self.split_button_enter_handler.?.comPtr()) catch null;
            self.split_button_exit_handler = try SplitPointerHandler.createWithIid(alloc, self, &onSplitButtonPointerExited, &gen.IID_PointerEventHandler);
            self.split_button_exit_token = split_ui.AddPointerExited(self.split_button_exit_handler.?.comPtr()) catch null;
            log.info("initXaml step 7.5: SplitViewButton handlers registered", .{});
        }

        log.info("initXaml step 7.5 OK: TabView event handlers registered", .{});
    }
}

fn unregisterTabViewHandlers(self: *App, tab_view: *com.ITabView) void {
    if (self.tab_close_token) |tok| tab_view.RemoveTabCloseRequested(tok) catch {};
    if (self.add_tab_token) |tok| tab_view.RemoveAddTabButtonClick(tok) catch {};
    if (self.selection_changed_token) |tok| tab_view.RemoveSelectionChanged(tok) catch {};
    if (self.layout_updated_token) |tok| {
        if (tab_view.queryInterface(com.IFrameworkElement)) |fe| {
            defer fe.release();
            fe.RemoveLayoutUpdated(tok) catch {};
        } else |_| {}
    }
    if (self.split_button_ui) |split_ui| {
        if (self.split_button_tapped_token) |tok| split_ui.RemoveTapped(tok) catch {};
        if (self.split_button_enter_token) |tok| split_ui.RemovePointerEntered(tok) catch {};
        if (self.split_button_exit_token) |tok| split_ui.RemovePointerExited(tok) catch {};
    }
    self.tab_close_token = null;
    self.add_tab_token = null;
    self.selection_changed_token = null;
    self.layout_updated_token = null;
    self.split_button_tapped_token = null;
    self.split_button_enter_token = null;
    self.split_button_exit_token = null;
}

fn currentTabItemsSize(self: *App) !u32 {
    const tv = self.tab_view orelse return 0;
    const items_vec: *com.IVector = @ptrCast(@alignCast(try tv.TabItems()));
    var items_guard = winrt.ComRef(com.IVector).init(items_vec);
    defer items_guard.deinit();
    return try items_guard.get().getSize();
}

fn pollTabCloseState(self: *App) void {
    const current_size = self.currentTabItemsSize() catch |err| {
        log.warn("pollTabCloseState: currentTabItemsSize failed err={}", .{@intFromError(err)});
        return;
    };
    const previous_size = self.last_polled_tab_items_size orelse current_size;
    self.last_polled_tab_items_size = current_size;

    if (current_size < previous_size and current_size < self.countSurfaces()) {
        log.debug(
            "pollTabCloseState: size decreased prev={} current={} surfaces={}, closing active tab",
            .{ previous_size, current_size, self.countSurfaces() },
        );
        self.closeActiveTab();
        self.last_polled_tab_items_size = self.currentTabItemsSize() catch current_size;
    }
}

/// Islands-specific parity validation (simplified — no IWindow.Content check).
fn validateIslandsParity(self: *App) !void {
    if (comptime builtin.mode == .Debug) {
        log.info("validateIslandsParity: starting audit...", .{});

        // Check that nci_window and hwnd are set.
        _ = self.nci_window orelse {
            log.err("PARITY_FAIL: nci_window is null", .{});
            return error.ParityFail;
        };
        _ = self.hwnd orelse {
            log.err("PARITY_FAIL: hwnd is null", .{});
            return error.ParityFail;
        };

        // Canonical Step 1: RootGrid set as XamlSource content, tab_content_grid exists.
        _ = self.tab_view orelse {
            log.err("PARITY_FAIL: step1_create_tabview_root", .{});
            return error.ParityFail;
        };
        _ = self.tab_content_grid orelse {
            log.err("PARITY_FAIL: step1_tab_content_grid_exists", .{});
            return error.ParityFail;
        };
        log.info("validate: [PASS] step1_rootgrid_architecture", .{});

        // Canonical Step 2: register handlers before first tab realization.
        if (self.tab_view != null) {
            const close_ok = self.tab_close_token != null;
            const add_ok = self.add_tab_token != null;
            const selection_ok = self.selection_changed_token != null;
            if (!(close_ok and add_ok and selection_ok)) {
                log.err("PARITY_FAIL: step2_handlers_registered_before_first_tab", .{});
                return error.ParityFail;
            }
            log.info("validate: [PASS] step2_handlers_registered_before_first_tab", .{});
        }

        // Canonical Step 3-5: first item exists, selected, and content attached.
        if (self.tab_view) |tv| {
            const items_vec: *com.IVector = @ptrCast(@alignCast(try tv.TabItems()));
            var items_guard = winrt.ComRef(com.IVector).init(items_vec);
            defer items_guard.deinit();
            const size = try items_guard.get().getSize();
            if (size == 0) {
                log.err("PARITY_FAIL: step3_first_tab_created", .{});
                return error.ParityFail;
            }
            log.info("validate: [PASS] step3_first_tab_created", .{});

            const selected_idx = try tv.SelectedIndex();
            if (selected_idx < 0) {
                log.err("PARITY_FAIL: step5_selected_index_valid", .{});
                return error.ParityFail;
            }
            log.info("validate: [PASS] step5_selected_index_valid", .{});
        }

        // Canonical Step 6: Loaded/SizeChanged lifecycle tokens exist on initial surface.
        if (self.surfaces_snapshot.len > 0) {
            const surf = self.surfaces_snapshot[0];

            if (surf.loaded_token == 0 or surf.size_changed_token == 0) {
                log.err("PARITY_FAIL: step6_loaded_sizechanged_lifecycle_registered", .{});
                return error.ParityFail;
            }
            log.info("validate: [PASS] step6_loaded_sizechanged_lifecycle_registered", .{});
        }

        log.info("validateIslandsParity: ALL CHECKS PASSED", .{});
    }
}

/// D3D11 doesn't use GL context — no-op for WinUI 3.
pub fn releaseGLContext(_: *App) void {}

/// D3D11 doesn't use GL context — no-op for WinUI 3.
pub fn makeGLContextCurrent(_: *App) !void {}

pub fn run(self: *App) !void {
    // Get Application statics to call Start().
    const app_class = try winrt.hstring(XamlClass.Application);
    defer winrt.deleteHString(app_class);
    var statics_guard = winrt.ComRef(com.IApplicationStatics).init(try winrt.getActivationFactory(com.IApplicationStatics, app_class));
    defer statics_guard.deinit();
    const statics = statics_guard.get();

    // Create the initialization callback (stack-allocated, used synchronously by Start).
    var callback = InitCallback.create(self);

    // Application.Start() calls our callback to create the Window,
    // then enters the XAML message loop. It blocks until the app exits.
    log.info("Calling Application.Start()...", .{});
    try statics.Start(callback.comPtr());
    log.info(
        "Application.Start() returned (startup={s} bootstrapped={} parity={} close_event={} exit_intent={s})",
        .{
            startupStageLabel(self.startup_stage),
            self.startup_bootstrapped,
            self.parity_verified,
            self.close_event_seen,
            exitIntentLabel(self.exit_intent),
        },
    );

    // CRITICAL: Perform full cleanup while WinRT is still active but after loop exit.
    self.fullCleanup();
}

pub fn terminate(self: *App) void {
    log.info("Termination requested", .{});
    if (self.ipc_server) |ipc| {
        ipc.deinit();
        self.ipc_server = null;
    }
    if (self.control_plane) |cp| {
        cp.destroy();
        self.control_plane = null;
    }
    self.stopMonitorThreads();
    self.setExitIntent(.terminate);
    self.running = false;
    // Signal XAML to exit the message loop.
    if (self.xaml_app) |xa| {
        xa.Exit() catch {};
    }
}

/// Called when the window is being closed (from wndproc WM_CLOSE).
pub fn onWindowClose(self: *App) void {
    log.info("onWindowClose called! stage={s} exit_intent={s}", .{
        startupStageLabel(self.startup_stage),
        exitIntentLabel(self.exit_intent),
    });
    self.close_event_seen = true;
    self.setExitIntent(.window_closed);
    flight_recorder.record(.window_close, @intFromEnum(self.startup_stage), self.countSurfaces());

    // Hide the window immediately so it doesn't linger as a transparent
    // rectangle while cleanup (fullCleanup / nci.close / DestroyWindow) runs.
    if (self.hwnd) |hwnd| {
        _ = os.KillTimer(hwnd, RESIZE_TIMER_ID);
        if (comptime builtin.mode == .Debug) {
            _ = os.KillTimer(hwnd, DUMP_VT_TIMER_ID);
        }
        _ = os.ShowWindow(hwnd, os.SW_HIDE);
    }

    // Tear down TSF before the HWND is destroyed (TSF holds an HWND reference).
    if (self.tsf_impl) |*tsf| {
        tsf.uninitialize();
        self.tsf_impl = null;
    }

    // Tear down drag bar and input windows immediately.
    if (self.nci_window) |nci| {
        nci.destroyDragBarWindow();
    }
    if (self.input_hwnd) |input_hwnd| {
        _ = os.DestroyWindow(input_hwnd);
        self.input_hwnd = null;
    }

    self.running = false;
    // Exit the XAML message loop so Application.Start() returns cleanly.
    if (self.xaml_app) |xa| {
        xa.Exit() catch {};
    }
}

/// Stop the UI-heartbeat watchdog, the phase-4 watchdog and the cascade
/// detector, and join their threads. They read App / Surface state on their
/// own threads, so they must be gone before surfaces are freed. Idempotent.
fn stopMonitorThreads(self: *App) void {
    self.watchdog_stop.store(true, .release);
    if (self.watchdog_thread) |t| {
        t.join();
        self.watchdog_thread = null;
    }
    if (self.phase4_watchdog) |*wd| {
        wd.stopAndJoin();
        self.phase4_watchdog = null;
    }
    if (self.cascade_detector) |*det| {
        det.stopAndJoin();
        self.cascade_detector = null;
    }
    if (self.hwnd) |h| {
        _ = os.KillTimer(h, HEARTBEAT_TIMER_ID);
    }
}

fn fullCleanup(self: *App) void {
    log.info(
        "Starting full cleanup (startup={s} bootstrapped={} parity={} close_event={} exit_intent={s})",
        .{
            startupStageLabel(self.startup_stage),
            self.startup_bootstrapped,
            self.parity_verified,
            self.close_event_seen,
            exitIntentLabel(self.exit_intent),
        },
    );
    const alloc = self.core_app.alloc;

    // 0. Stop the monitor threads first. Normal exit (Application.Start
    //    returning) does not go through terminate(), and the cascade detector
    //    kept ticking over freed surfaces (access violation in
    //    cascade_detector loop -> tick on every window close).
    self.stopMonitorThreads();

    // 0a. Uninitialize TSF before surfaces are destroyed (callbacks reference surfaces).
    if (self.tsf_impl) |*tsf| {
        tsf.uninitialize();
        self.tsf_impl = null;
    }

    // 0b. Stop control plane before surfaces are destroyed.
    if (self.control_plane) |cp| {
        cp.destroy();
        self.control_plane = null;
    }

    // 0c. Stop IPC server.
    if (self.ipc_server) |ipc| {
        ipc.deinit();
        self.ipc_server = null;
    }

    // 1. No subclassing to remove (we own the wndproc).

    // 2. Close all surfaces (stops threads).
    const surfaces_copy = blk: {
        self.surfaces_mutex.lock();
        defer self.surfaces_mutex.unlock();
        const copy = alloc.dupe(*Surface, self.surfaces.items) catch &[_]*Surface{};
        self.surfaces.deinit(alloc);
        break :blk copy;
    };
    defer alloc.free(surfaces_copy);

    for (surfaces_copy) |surface| {
        surface.deinit();
        alloc.destroy(surface);
    }

    // 3. Unregister WinRT events.
    if (self.tab_view) |tv| self.unregisterTabViewHandlers(tv);
    if (self.xaml_app) |xa| {
        if (self.resource_manager_requested_token) |tok| {
            if (xa.queryInterface(gen.IApplication2)) |app2| {
                app2.RemoveResourceManagerRequested(tok) catch {};
            } else |_| {}
        }
    }

    // 4. Release COM objects properly.
    if (self.tab_close_handler) |h| h.release();
    if (self.add_tab_handler) |h| h.release();
    if (self.selection_changed_handler) |h| h.release();
    if (self.layout_updated_handler) |h| h.release();
    if (self.resource_manager_requested_handler) |h| h.release();
    if (self.split_button_tapped_handler) |h| h.release();
    if (self.split_button_enter_handler) |h| h.release();
    if (self.split_button_exit_handler) |h| h.release();
    if (self.split_button_panel) |p| {
        p.release();
        self.split_button_panel = null;
    }
    if (self.split_button_ui) |u| {
        u.release();
        self.split_button_ui = null;
    }
    for (&self.split_headers) |*slot| {
        if (slot.*) |*h| h.release();
        slot.* = null;
    }
    if (self.restore_plan) |*p| p.deinit();
    self.restore_plan = null;

    if (self.vth_statics) |vth| {
        vth.release();
        self.vth_statics = null;
    }
    if (self.xaml_reader_statics) |xr| {
        xr.release();
        self.xaml_reader_statics = null;
    }
    if (self.drag_bar) |db| {
        db.release();
        self.drag_bar = null;
    }

    if (self.root_grid) |rg| {
        _ = rg.release();
        self.root_grid = null;
    }
    if (self.tab_content_grid) |tcg| {
        _ = tcg.release();
        self.tab_content_grid = null;
    }
    if (self.tab_view) |tv| tv.release();

    // 5. Close the XAML Islands source and destroy the window. The XAML
    //    message loop has already ended here, so skip SetContent(null):
    //    on a shut-down XAML core it dereferences null inside
    //    Microsoft.UI.Xaml.dll (crash on every window close).
    if (self.nci_window) |nci| {
        nci.closeAfterXamlExit();
        alloc.destroy(nci);
        self.nci_window = null;
    }

    if (self.xaml_app) |xa| xa.release();
    if (self.xaml_controls_resources) |xcr| _ = xcr.release();
    self.app_outer.deinit();

    if (self.input_hwnd) |h| _ = os.DestroyWindow(h);

    // Release DispatcherQueue before controller.
    if (self.dispatcher_queue) |dq| {
        dq.release();
        self.dispatcher_queue = null;
    }
    WakeupHandler.g_app.store(null, .release);

    // Release DispatcherQueueController last — it owns the message loop infrastructure.
    if (self.dq_controller) |dqc| {
        _ = dqc.release();
        self.dq_controller = null;
    }

    // BufferedPaint cleanup (paired with BufferedPaintInit in init).
    _ = os.BufferedPaintUnInit();

    // Deinit cached Config snapshot (issue #212 P0 #4). Take under the lock
    // to avoid racing a detached reload thread.
    {
        self.cached_config_lock.lock();
        defer self.cached_config_lock.unlock();
        if (self.cached_config) |*cfg| {
            cfg.deinit();
            self.cached_config = null;
        }
    }

    log.info("Cleanup complete.", .{});
}

/// Thread-safe wakeup: any thread can call this to unblock the event loop.
/// Uses DispatcherQueue.TryEnqueue to avoid OS deprioritization of background windows.
pub fn wakeup(self: *App) void {
    if (self.dispatcher_queue) |dq| {
        // Coalesce: if a drainMailbox is already scheduled, skip TryEnqueue.
        // drainMailbox clears the flag at entry, so any wakeup during tick
        // will re-arm this path and schedule a fresh drain.
        if (self.wakeup_pending.cmpxchgStrong(false, true, .acq_rel, .monotonic)) |_| {
            // Someone else already scheduled a drain, but we cannot prove the
            // dispatcher callback will actually fire (shutdown race, COM
            // reentry cancellation, spurious drop). Post WM_USER as a
            // belt-and-suspenders fallback: Windows coalesces posted messages
            // per-window/per-message, so this does not re-flood the
            // Dispatcher while still guaranteeing at least one delivery path
            // survives callback-dropped races.
            if (self.hwnd) |hwnd| _ = postMessageWarn(hwnd, os.WM_USER, 0, 0, "WM_USER");
            return;
        }
        WakeupHandler.g_app.store(self, .release);
        _ = dq.tryEnqueue(@ptrCast(&WakeupHandler.instance)) catch {
            // TryEnqueue failed — clear the flag so future wakeups retry,
            // then fall back to the Win32 path.
            self.wakeup_pending.store(false, .release);
            if (self.hwnd) |hwnd| _ = postMessageWarn(hwnd, os.WM_USER, 0, 0, "WM_USER");
        };
    } else {
        if (self.hwnd) |hwnd| _ = postMessageWarn(hwnd, os.WM_USER, 0, 0, "WM_USER");
    }
}

/// Static COM callback for DispatcherQueue.TryEnqueue that calls drainMailbox.
/// Uses a module-level atomic App pointer — no heap allocation per wakeup.
const WakeupHandler = struct {
    const HRESULT = gen.HRESULT;
    const GUID = gen.GUID;
    const S_OK: HRESULT = 0;
    const E_NOINTERFACE: HRESULT = @bitCast(@as(u32, 0x80004002));
    const IID_IUnknown = GUID{ .data1 = 0x00000000, .data2 = 0x0000, .data3 = 0x0000, .data4 = .{ 0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 } };
    const IID_IAgileObject = GUID{ .data1 = 0x94ea2b94, .data2 = 0xe9cc, .data3 = 0x49e0, .data4 = .{ 0xc0, 0xff, 0xee, 0x64, 0xca, 0x8f, 0x5b, 0x90 } };

    lpVtbl: *const gen.DispatcherQueueHandler.VTable,

    /// Atomic App pointer set by wakeup(), read by invoke on the dispatcher thread.
    var g_app: std.atomic.Value(?*App) = std.atomic.Value(?*App).init(null);

    /// Single static instance — ref counting is no-op (static lifetime).
    var instance: WakeupHandler = .{ .lpVtbl = &vtable };

    const vtable = gen.DispatcherQueueHandler.VTable{
        .QueryInterface = &queryInterfaceFn,
        .AddRef = &addRefFn,
        .Release = &releaseFn,
        .Invoke = &invokeFn,
    };

    fn queryInterfaceFn(this: *anyopaque, riid: *const GUID, ppv: *?*anyopaque) callconv(.winapi) HRESULT {
        const eql = com_aggregation.guidEql;
        if (eql(riid, &IID_IUnknown) or eql(riid, &IID_IAgileObject) or eql(riid, &gen.IID_DispatcherQueueHandler)) {
            ppv.* = this;
            return S_OK;
        }
        ppv.* = null;
        return E_NOINTERFACE;
    }

    fn addRefFn(_: *anyopaque) callconv(.winapi) u32 {
        return 1; // Static object, no-op.
    }

    fn releaseFn(_: *anyopaque) callconv(.winapi) u32 {
        return 1; // Static object, no-op.
    }

    fn invokeFn(_: *anyopaque) callconv(.winapi) HRESULT {
        if (g_app.load(.acquire)) |app| {
            app.drainMailbox();
        }
        return S_OK;
    }
};

pub fn requestCloseWindow(self: *App) void {
    log.info("requestCloseWindow called! stage={s} exit_intent={s}", .{
        startupStageLabel(self.startup_stage),
        exitIntentLabel(self.exit_intent),
    });
    self.setExitIntent(.request_close_window);
    self.running = false;
    // In XAML Islands mode, destroy our own window to trigger cleanup.
    if (self.hwnd) |hwnd| {
        _ = os.DestroyWindow(hwnd);
    }
    if (self.xaml_app) |xa| xa.Exit() catch {};
}

pub fn performAction(
    self: *App,
    target: apprt.Target,
    comptime action: apprt.Action.Key,
    value: apprt.Action.Value(action),
) !bool {
    switch (action) {
        .quit => {
            log.info("performAction: .quit", .{});
            self.setExitIntent(.quit_action);
            self.running = false;
            if (self.xaml_app) |xa| {
                xa.Exit() catch {};
            }
            return true;
        },
        .new_window => {
            // MVP: single window only
            return false;
        },
        .close_all_windows => {
            log.info("performAction: .close_all_windows", .{});
            self.setExitIntent(.close_all_windows);
            self.running = false;
            if (self.xaml_app) |xa| {
                xa.Exit() catch {};
            }
            return true;
        },
        .new_tab => {
            self.newTab() catch |err| {
                log.err("Failed to create new tab: {}", .{err});
                return false;
            };
            return true;
        },
        .close_tab => {
            self.closeActiveTab();
            return true;
        },
        .new_split => {
            const target_mode: SplitMode = switch (value) {
                .down, .up => .top_bottom,
                .right, .left => .left_right,
            };
            self.toggleSplitMode(target_mode);
            return true;
        },
        .reload_config => {
            log.info("performAction: reload_config", .{});
            // Apply current cache immediately so the caller sees a consistent
            // result, and kick off a disk reload on a background thread so the
            // UI thread never blocks on file I/O. Issue #212 P0 #4.
            var config = try self.cloneCachedConfig();
            defer config.deinit();

            switch (target) {
                .app => try self.core_app.updateConfig(self, &config),
                .surface => |core| try core.updateConfig(&config),
            }

            // Refresh cache asynchronously. Next reload_config (or next new tab)
            // picks up any on-disk changes without having stalled this call.
            self.reloadConfigAsync();
            return true;
        },
        .ring_bell => {
            switch (target) {
                .app => {},
                .surface => |core| core.rt_surface.setBellRinging(true),
            }
            return true;
        },
        .goto_tab => {
            if (self.tab_view) |tv| {
                const tab_count = self.countSurfaces();
                if (tab_count == 0) return true;
                const new_idx = tab_index.computeGotoIndex(self.active_surface_idx, tab_count, value);
                tv.SetSelectedIndex(@intCast(new_idx)) catch {};
                self.active_surface_idx = new_idx;
            }
            return true;
        },
        .set_title => {
            log.info("performAction: set_title", .{});
            switch (target) {
                .app => self.setTitle(value.title),
                .surface => |core| self.setSurfaceTitle(core.rt_surface, value.title),
            }
            return true;
        },
        .toggle_fullscreen => {
            self.toggleFullscreen();
            return true;
        },
        .mouse_shape => {
            switch (target) {
                .app => {},
                .surface => |core| core.rt_surface.setMouseShape(value),
            }
            return true;
        },
        .progress_report => {
            switch (target) {
                .app => {},
                .surface => |core| core.rt_surface.setProgressReport(value),
            }
            return true;
        },
        .command_finished => {
            switch (target) {
                .app => return true,
                .surface => |core| return core.rt_surface.commandFinished(value),
            }
        },
        .start_search => {
            switch (target) {
                .app => {},
                .surface => |core| try core.rt_surface.search_overlay.show(),
            }
            return true;
        },
        .end_search => {
            switch (target) {
                .app => {},
                .surface => |core| core.rt_surface.search_overlay.hide(),
            }
            return true;
        },
        .scrollbar => {
            switch (target) {
                .app => {},
                .surface => |core| {
                    log.debug("performAction: scrollbar total={} offset={} len={}", .{ value.total, value.offset, value.len });
                    core.rt_surface.updateScrollbarUi(value.total, value.offset, value.len);
                },
            }
            return true;
        },
        .initial_size => {
            switch (target) {
                .app => return false,
                .surface => {
                    const hwnd = self.hwnd orelse return false;
                    const dpi = os.GetDpiForWindow(hwnd);
                    const style: os.DWORD = @truncate(@as(usize, @bitCast(os.GetWindowLongPtrW(hwnd, os.GWL_STYLE))));
                    const ex_style: os.DWORD = @truncate(@as(usize, @bitCast(os.GetWindowLongPtrW(hwnd, os.GWL_EXSTYLE))));

                    // Compute non-client area size via AdjustWindowRectExForDpi
                    var rect = os.RECT{
                        .left = 0,
                        .top = 0,
                        .right = @intCast(value.width),
                        .bottom = @intCast(value.height),
                    };
                    _ = os.AdjustWindowRectExForDpi(&rect, style, 0, ex_style, dpi);

                    const total_width = rect.right - rect.left;
                    const total_height = rect.bottom - rect.top;
                    log.info("performAction: initial_size client={}x{} window={}x{} dpi={}", .{
                        value.width, value.height, total_width, total_height, dpi,
                    });
                    _ = os.SetWindowPos(
                        hwnd,
                        null,
                        0,
                        0,
                        total_width,
                        total_height,
                        os.SWP_NOMOVE | os.SWP_NOZORDER | os.SWP_NOACTIVATE,
                    );
                    return true;
                },
            }
        },
        .open_url => {
            // Shell handlers can block while negotiating with the browser.
            const alloc = self.core_app.alloc;
            const duped_url = try alloc.dupe(u8, value.url);
            errdefer alloc.free(duped_url);
            const thread = try std.Thread.spawn(.{}, struct {
                fn run(a: Allocator, u: []const u8) void {
                    defer a.free(u);
                    open_url.open(a, u) catch |err| {
                        log.warn("open_url failed err={}", .{err});
                    };
                }
            }.run, .{ alloc, duped_url });
            thread.detach();
            return true;
        },

        else => return false,
    }
}

pub fn performIpc(
    alloc: Allocator,
    _: apprt.ipc.Target,
    comptime action: apprt.ipc.Action.Key,
    _: apprt.ipc.Action.Value(action),
) !bool {
    // Map IPC action keys to named pipe action strings.
    const action_str = switch (action) {
        .new_window => "new-window",
    };
    return IpcServer.sendIpc(alloc, action_str) catch false;
}

pub fn redrawInspector(_: *App, _: *Surface) void {}

// ---------------------------------------------------------------
// Tab management
// ---------------------------------------------------------------

/// Create a new tab with a fresh Surface.
pub fn newTab(self: *App) !void {
    return tab_manager.newTab(self, XamlClass.TabViewItem, InitialTabTitle);
}

/// Close the active tab and its surface.
pub fn closeActiveTab(self: *App) void {
    log.debug("closeActiveTab: ENTRY active={} total={}", .{ self.active_surface_idx, self.countSurfaces() });
    if (tab_manager.closeActiveTab(self)) {
        log.info("closeActiveTab: no tabs remain, requesting app exit", .{});
        self.running = false;
        if (self.xaml_app) |xa| xa.Exit() catch {};
    }
    log.debug("closeActiveTab: EXIT total={}", .{self.countSurfaces()});
}

/// Close a specific tab by index.
pub fn closeTab(self: *App, idx: usize) void {
    log.debug("closeTab: ENTRY idx={} total={}", .{ idx, self.countSurfaces() });
    if (tab_manager.closeTab(self, idx)) {
        log.info("closeTab: no tabs remain, requesting app exit", .{});
        self.running = false;
        if (self.xaml_app) |xa| xa.Exit() catch {};
    }
    log.debug("closeTab: EXIT total={}", .{self.countSurfaces()});
}

/// Cycle split view mode: none -> top_bottom -> left_right -> grid -> none.
/// Top/bottom is first because wide terminal rows are easier to read stacked.
pub fn cycleSplitView(self: *App) void {
    self.applySplitMode(split_view.nextMode(self.split_mode));
}

/// Toggle a specific split mode (used by Ctrl+Shift+E / Ctrl+Shift+O).
pub fn toggleSplitMode(self: *App, mode: SplitMode) void {
    self.applySplitMode(split_view.toggleMode(self.split_mode, mode));
}

/// Apply `KS_SPLIT_VIEW` (top_bottom / left_right) at launch. Lets the UIA
/// suite open split view without sending keys to the foreground window.
fn applyLaunchSplitMode(self: *App) void {
    const raw = std.process.getEnvVarOwned(self.core_app.alloc, "KS_SPLIT_VIEW") catch return;
    defer self.core_app.alloc.free(raw);
    const mode = split_view.parseMode(raw);
    if (mode != .none) self.applySplitMode(mode);
}

fn applySplitMode(self: *App, mode: SplitMode) void {
    if (mode == .none) {
        self.split_mode = .none;
        surface_binding.updateSelectedTab(self, self.active_surface_idx);
        self.updateSplitButtonVisual();
        input_runtime.focusKeyboardTarget(self);
        log.info("applySplitMode: none (active={})", .{self.active_surface_idx});
        return;
    }

    var count = self.countSurfaces();
    if (count < 2) {
        self.newTab() catch |err| {
            log.warn("applySplitMode: failed to create second tab: {}", .{err});
            return;
        };
        count = self.countSurfaces();
        if (count < 2) return;
    }

    self.split_mode = mode;
    surface_binding.updateSelectedTab(self, self.active_surface_idx);
    self.updateSplitButtonVisual();
    input_runtime.focusKeyboardTarget(self);
    log.info("applySplitMode: {s} start={} tabs={} active={}", .{ @tagName(mode), self.split_start, count, self.active_surface_idx });
}

/// Switch active surface focus when clicking a pane in split view.
pub fn focusSplitSurface(self: *App, target_surface: *Surface) void {
    if (self.split_mode == .none) return;

    const count = self.countSurfaces();
    var target_idx: ?usize = null;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        if (self.getSurface(i) == target_surface) {
            target_idx = i;
            break;
        }
    }
    const new_idx = target_idx orelse return;
    if (new_idx == self.active_surface_idx) return;

    if (self.getSurface(self.active_surface_idx)) |old_surface| {
        old_surface.has_focus = false;
        old_surface.core_surface.focusCallback(false) catch {};
    }

    self.last_active_surface_idx = self.active_surface_idx;
    self.active_surface_idx = new_idx;

    if (self.tab_view) |tv| {
        self.tab_mutation_in_progress = true;
        defer self.tab_mutation_in_progress = false;
        tv.SetSelectedIndex(@intCast(new_idx)) catch {};
    }
    self.syncWindowTitleToActiveSurface();
    surface_binding.refreshSplitHeaders(self);
    target_surface.has_focus = true;
    target_surface.core_surface.focusCallback(true) catch {};
}

/// Header of split pane `slot` (0 = top/left, 1 = bottom/right).
pub const SplitHeader = struct {
    /// Grid: background + hit target. Placed in tab_content_grid.
    root: *winrt.IInspectable,
    panel: *com.IPanel,
    /// ContentControl showing the text.
    label: *com.IContentControl,
    label_control: *com.IControl,
    tapped_handler: ?*TappedHandler = null,
    tapped_token: ?i64 = null,

    pub fn release(self: *SplitHeader) void {
        if (self.tapped_token) |tok| {
            if (self.root.queryInterface(com.IUIElement)) |ui| {
                defer ui.release();
                ui.RemoveTapped(tok) catch {};
            } else |_| {}
        }
        if (self.tapped_handler) |h| h.release();
        self.label_control.release();
        self.label.release();
        self.panel.release();
        _ = self.root.release();
    }
};

/// Create (once) and return header `slot`. Null if XAML activation fails;
/// split view then shows panes without headers.
pub fn ensureSplitHeader(self: *App, slot: usize) ?*SplitHeader {
    if (self.split_headers[slot] == null) {
        self.split_headers[slot] = createSplitHeader(self, slot) catch |err| blk: {
            log.warn("split header {} create failed: {}", .{ slot, err });
            break :blk null;
        };
    }
    if (self.split_headers[slot]) |*h| return h;
    return null;
}

fn createSplitHeader(self: *App, slot: usize) !SplitHeader {
    const grid_class = try winrt.hstring("Microsoft.UI.Xaml.Controls.Grid");
    defer winrt.deleteHString(grid_class);
    const root = try winrt.activateInstance(grid_class);
    errdefer _ = root.release();
    const panel = try root.queryInterface(com.IPanel);
    errdefer panel.release();

    const cc_class = try winrt.hstring("Microsoft.UI.Xaml.Controls.ContentControl");
    defer winrt.deleteHString(cc_class);
    const cc_insp = try winrt.activateInstance(cc_class);
    defer _ = cc_insp.release();
    const label = try cc_insp.queryInterface(com.IContentControl);
    errdefer label.release();
    const label_control = try cc_insp.queryInterface(com.IControl);
    errdefer label_control.release();

    label_control.SetFontSize(12.0) catch {};
    label_control.SetPadding(.{ .Left = 8, .Top = 2, .Right = 8, .Bottom = 3 }) catch {};
    label_control.SetHorizontalContentAlignment(0) catch {}; // Left
    label_control.SetVerticalContentAlignment(1) catch {}; // Center
    if (cc_insp.queryInterface(com.IUIElement)) |ui| {
        defer ui.release();
        ui.SetIsTabStop(false) catch {};
        // Clicks land on the Grid behind the label.
        ui.SetIsHitTestVisible(false) catch {};
    } else |_| {}

    const children_raw = try panel.Children();
    const children: *com.IVector = @ptrCast(@alignCast(children_raw));
    defer children.release();
    try children.append(@ptrCast(cc_insp));

    var header = SplitHeader{ .root = root, .panel = panel, .label = label, .label_control = label_control };

    // Clicking a header focuses that pane.
    if (root.queryInterface(com.IUIElement)) |ui| {
        defer ui.release();
        const cb = split_header_tap_cbs[slot];
        if (TappedHandler.createWithIid(self.core_app.alloc, self, cb, &com.IID_TappedEventHandler)) |h| {
            header.tapped_handler = h;
            header.tapped_token = ui.AddTapped(h.comPtr()) catch null;
        } else |_| {}
    } else |_| {}
    return header;
}

fn onSplitHeaderTapped(self: *App, slot: usize) void {
    if (self.split_mode == .none) return;
    const surface = self.getSurface(self.split_start + slot) orelse return;
    self.focusSplitSurface(surface);
    input_runtime.focusKeyboardTarget(self);
}

const SplitHeaderTapFn = *const fn (*App, ?*anyopaque, ?*anyopaque) void;
/// One Tapped callback per header slot (the slot is baked in at comptime).
const split_header_tap_cbs: [split_view.MAX_PANES]SplitHeaderTapFn = blk: {
    var cbs: [split_view.MAX_PANES]SplitHeaderTapFn = undefined;
    for (0..split_view.MAX_PANES) |i| {
        cbs[i] = &struct {
            fn f(self: *App, _: ?*anyopaque, _: ?*anyopaque) void {
                self.onSplitHeaderTapped(i);
            }
        }.f;
    }
    break :blk cbs;
};

// ---------------------------------------------------------------------------
// Restart and restore tabs (session_restore.zig)
// ---------------------------------------------------------------------------

fn setEnvW(comptime name: []const u8, value: ?[]const u8) void {
    var vbuf: [1024]u16 = undefined;
    const name_w = std.unicode.utf8ToUtf16LeStringLiteral(name);
    if (value) |v| {
        const n = std.unicode.utf8ToUtf16Le(&vbuf, v) catch return;
        if (n >= vbuf.len) return;
        vbuf[n] = 0;
        _ = std.os.windows.kernel32.SetEnvironmentVariableW(name_w, @ptrCast(&vbuf));
    } else {
        _ = std.os.windows.kernel32.SetEnvironmentVariableW(name_w, null);
    }
}

fn restoreDir(alloc: Allocator) ![]u8 {
    const base = try std.process.getEnvVarOwned(alloc, "LOCALAPPDATA");
    defer alloc.free(base);
    return std.fs.path.join(alloc, &.{ base, "ghostty-winui3", "restore" });
}

/// Save every tab (folder + Claude/Codex conversation), start this exe again
/// with KS_RESTORE_FILE, and quit. The new process waits for this one to
/// exit before resuming the same conversations.
pub fn restartWithRestore(self: *App) void {
    const alloc = self.core_app.alloc;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const procs = session_restore.snapshotProcesses(a);
    const count = self.countSurfaces();
    const tabs = a.alloc(session_restore.Tab, count) catch return;
    for (0..count) |i| {
        tabs[i] = .{};
        const surface = self.getSurface(i) orelse continue;
        const cwd: ?[]const u8 = surface.pwd(a) catch null;
        const pid = surface.panePid() orelse {
            tabs[i].cwd = cwd;
            continue;
        };
        tabs[i] = session_restore.inspectTab(a, procs, pid, cwd);
        log.info("restart: tab {} kind={s} cwd={?s} session={?s}", .{ i, @tagName(tabs[i].kind), tabs[i].cwd, tabs[i].session_id });
    }
    const plan = session_restore.Plan{
        .active = self.active_surface_idx,
        .split_mode = @tagName(self.split_mode),
        .split_first = self.split_start,
        .tabs = tabs,
    };
    const json = session_restore.writePlan(a, plan) catch return;

    const dir = restoreDir(a) catch return;
    std.fs.cwd().makePath(dir) catch {};
    const my_pid = std.os.windows.GetCurrentProcessId();
    const file = std.fmt.allocPrint(a, "{s}\\restore-{d}.json", .{ dir, my_pid }) catch return;
    std.fs.cwd().writeFile(.{ .sub_path = file, .data = json }) catch |err| {
        log.err("restart: cannot write {s}: {}", .{ file, err });
        return;
    };

    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = std.fs.selfExePath(&exe_buf) catch return;
    var env = std.process.getEnvMap(a) catch return;
    env.put(session_restore.ENV_FILE, file) catch return;
    env.put(session_restore.ENV_WAIT_PID, std.fmt.allocPrint(a, "{d}", .{my_pid}) catch return) catch return;
    var child = std.process.Child.init(&.{exe}, a);
    child.env_map = &env;
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Ignore;
    child.spawn() catch |err| {
        log.err("restart: spawn {s} failed: {}", .{ exe, err });
        return;
    };
    log.info("restart: spawned pid for {s}, plan {s} ({} tabs); exiting", .{ exe, file, count });
    self.running = false;
    if (self.xaml_app) |xa| xa.Exit() catch {};
}

/// Read KS_RESTORE_FILE (set by restartWithRestore in the old process).
fn loadRestorePlan(self: *App) void {
    const alloc = self.core_app.alloc;
    const file = std.process.getEnvVarOwned(alloc, session_restore.ENV_FILE) catch return;
    defer alloc.free(file);
    // Children (shells) must not inherit these, or a ghostty started from
    // one of them would restore this window again.
    setEnvW(session_restore.ENV_FILE, null);
    if (std.process.getEnvVarOwned(alloc, session_restore.ENV_WAIT_PID)) |pid_s| {
        defer alloc.free(pid_s);
        setEnvW(session_restore.ENV_WAIT_PID, null);
        if (std.fmt.parseInt(u32, pid_s, 10)) |pid| session_restore.waitForPidExit(pid, 15_000) else |_| {}
    } else |_| {}

    const bytes = std.fs.cwd().readFileAlloc(alloc, file, 4 << 20) catch |err| {
        log.err("restore: cannot read {s}: {}", .{ file, err });
        return;
    };
    defer alloc.free(bytes);
    std.fs.cwd().deleteFile(file) catch {};
    const parsed = session_restore.parsePlan(alloc, bytes) catch |err| {
        log.err("restore: bad plan {s}: {}", .{ file, err });
        return;
    };
    if (parsed.value.tabs.len == 0) {
        var p = parsed;
        p.deinit();
        return;
    }
    self.restore_plan = parsed;
    self.pending_tab_override = parsed.value.tabs[0];
    log.info("restore: {} tabs from {s}", .{ parsed.value.tabs.len, file });
}

/// Open the remaining saved tabs, then reselect the active tab and split.
fn finishRestore(self: *App) void {
    const plan = (self.restore_plan orelse return).value;
    for (plan.tabs[1..]) |t| {
        self.pending_tab_override = t;
        self.newTab() catch |err| log.warn("restore: newTab failed: {}", .{err});
    }
    self.pending_tab_override = null;
    const count = self.countSurfaces();
    if (count == 0) return;
    const active = @min(plan.active, count - 1);
    if (self.tab_view) |tv| tv.SetSelectedIndex(@intCast(active)) catch {};
    const mode = std.meta.stringToEnum(SplitMode, plan.split_mode) orelse .none;
    if (mode != .none and count >= 2) {
        self.split_start = plan.split_first; // first shown tab (clamped on layout)
        self.applySplitMode(mode);
    }
}

/// Apply the pending restored-tab command / folder to a fresh config clone.
pub fn applyTabOverride(self: *App, config: *configpkg.Config) void {
    const t = self.pending_tab_override orelse return;
    self.pending_tab_override = null;
    const arena = if (config._arena) |*ar| ar.allocator() else return;
    if (t.cwd) |cwd| {
        if (arena.dupe(u8, cwd)) |d| config.@"working-directory" = .{ .path = d } else |_| {}
    }
    if (session_restore.restoreCommand(arena, t) catch null) |cmd| {
        config.command = .{ .shell = cmd };
    }
}

/// Keep split-pane headers in sync with tab titles.
pub fn onSurfaceTitleChanged(self: *App, surface: *Surface) void {
    if (surface_binding.isSplitMember(self, surface)) surface_binding.refreshSplitHeaders(self);
}

pub fn solidBrush(color: gen.Color) !*gen.ISolidColorBrush {
    return createSolidColorBrush(color);
}

/// Apply (or clear when argb == 0) a 3px top role-accent border on both the
/// TabViewItem and the terminal surface_grid. Must be called on the UI STA thread.
pub fn applyTabAccent(self: *App, tab_idx: usize, argb: u32) void {
    const surface = self.getSurface(tab_idx) orelse return;
    if (argb == 0) {
        const zero: gen.Thickness = .{ .Left = 0, .Top = 0, .Right = 0, .Bottom = 0 };
        if (surface.tab_view_item_inspectable) |tvi| {
            if (tvi.queryInterface(com.IControl)) |ctrl| {
                defer ctrl.release();
                ctrl.SetBorderThickness(zero) catch {};
                ctrl.SetBorderBrush(null) catch {};
            } else |_| {}
        }
        if (surface.surface_grid) |sg| {
            if (sg.queryInterface(com.IGrid)) |grid| {
                defer grid.release();
                grid.SetBorderThickness(zero) catch {};
                grid.SetBorderBrush(null) catch {};
            } else |_| {}
        }
        return;
    }

    const color: gen.Color = .{
        .A = @truncate(argb >> 24),
        .R = @truncate(argb >> 16),
        .G = @truncate(argb >> 8),
        .B = @truncate(argb),
    };
    const brush = createSolidColorBrush(color) catch |err| {
        log.warn("applyTabAccent: createSolidColorBrush failed: {}", .{err});
        return;
    };
    defer brush.release();

    const strip: gen.Thickness = .{ .Left = 0, .Top = 3, .Right = 0, .Bottom = 0 };
    if (surface.tab_view_item_inspectable) |tvi| {
        if (tvi.queryInterface(com.IControl)) |ctrl| {
            defer ctrl.release();
            ctrl.SetBorderBrush(@ptrCast(brush)) catch {};
            ctrl.SetBorderThickness(strip) catch {};
        } else |_| {}
    }
    if (surface.surface_grid) |sg| {
        if (sg.queryInterface(com.IGrid)) |grid| {
            defer grid.release();
            grid.SetBorderBrush(@ptrCast(brush)) catch {};
            grid.SetBorderThickness(strip) catch {};
        } else |_| {}
    }
}

fn ensureXamlReader(self: *App) !*com.IXamlReaderStatics {
    if (self.xaml_reader_statics) |xr| return xr;
    const class_name = try winrt.hstring("Microsoft.UI.Xaml.Markup.XamlReader");
    defer winrt.deleteHString(class_name);
    const statics = try winrt.getActivationFactory(com.IXamlReaderStatics, class_name);
    self.xaml_reader_statics = statics;
    return statics;
}

pub fn findSurfaceByTabId(self: *App, tab_id: u64) ?*Surface {
    self.surfaces_mutex.lock();
    defer self.surfaces_mutex.unlock();
    for (self.surfaces_snapshot) |s| {
        if (s.tab_id == tab_id) return s;
    }
    return null;
}

pub fn findTabIndexBySurface(self: *App, target: *Surface) ?usize {
    self.surfaces_mutex.lock();
    defer self.surfaces_mutex.unlock();
    for (self.surfaces_snapshot, 0..) |s, i| {
        if (s == target) return i;
    }
    return null;
}

fn currentContentDipBounds(self: *App) struct { w: f64, h: f64 } {
    if (self.tab_content_grid) |tcg| {
        if (tcg.queryInterface(com.IFrameworkElement)) |fe| {
            defer fe.release();
            const aw = fe.ActualWidth() catch 0.0;
            const ah = fe.ActualHeight() catch 0.0;
            if (aw > 0.0 and ah > 0.0) return .{ .w = aw, .h = ah };
        } else |_| {}
    }
    if (self.hwnd) |hwnd| {
        var rect: os.RECT = .{};
        if (os.GetClientRect(hwnd, &rect) != 0) {
            const dpi = os.GetDpiForWindow(hwnd);
            const scale: f64 = if (dpi > 0) @as(f64, @floatFromInt(dpi)) / 96.0 else 1.0;
            const w = @as(f64, @floatFromInt(@max(1, rect.right - rect.left))) / scale;
            const h_total = @as(f64, @floatFromInt(@max(1, rect.bottom - rect.top))) / scale;
            const h = @max(1.0, h_total - 40.0);
            return .{ .w = w, .h = h };
        }
    }
    return .{ .w = tab_slot.FALLBACK_WIDTH_DIP, .h = tab_slot.FALLBACK_HEIGHT_DIP };
}

/// Apply all coalesced SET_TAB_SLOT / SET_TAB_IMAGE updates on the UI STA thread.
pub fn drainTabSlots(self: *App) void {
    const cp = self.control_plane orelse return;
    var updates = cp.drainPendingSlotUpdates();
    defer updates.deinit(cp.allocator);
    if (updates.items.len == 0) return;

    const bounds = self.currentContentDipBounds();
    for (updates.items) |*entry| {
        defer entry.payload.deinit(cp.allocator);

        const surface = self.findSurfaceByTabId(entry.tab_id) orelse {
            log.warn("drainTabSlots: tab_id=t_{d:0>3} no longer exists; dropped", .{entry.tab_id});
            continue;
        };
        if (surface.closed) continue;

        if (entry.payload == .clear) {
            surface.clearSlot(entry.edge);
            log.info("drainTabSlots: cleared tab_id=t_{d:0>3} edge={s}", .{ entry.tab_id, entry.edge.name() });
            continue;
        }

        const xr = self.ensureXamlReader() catch |err| {
            log.warn("drainTabSlots: ensureXamlReader failed err={}", .{err});
            continue;
        };
        surface.applySlotUpdate(xr, entry.edge, entry.size, &entry.payload, bounds.w, bounds.h) catch |err| {
            log.warn("drainTabSlots: applySlotUpdate failed tab_id=t_{d:0>3} edge={s} kind={s} err={}", .{
                entry.tab_id,
                entry.edge.name(),
                entry.payload.kindName(),
                err,
            });
            continue;
        };
        switch (entry.payload) {
            .xaml => |x| log.info("drainTabSlots: applied tab_id=t_{d:0>3} edge={s} kind=xaml bytes={d}", .{
                entry.tab_id,
                entry.edge.name(),
                x.len,
            }),
            .image => |img| log.info("drainTabSlots: applied tab_id=t_{d:0>3} edge={s} kind=image pages={d} first={s}", .{
                entry.tab_id,
                entry.edge.name(),
                img.paths_utf8.len,
                if (img.paths_utf8.len > 0) img.paths_utf8[0] else "",
            }),
            .web => |w| log.info("drainTabSlots: applied tab_id=t_{d:0>3} edge={s} kind=web url={s}", .{
                entry.tab_id,
                entry.edge.name(),
                w.url_utf8,
            }),
            .surface => |s| log.info("drainTabSlots: applied tab_id=t_{d:0>3} edge={s} kind=surface pid={d}", .{
                entry.tab_id,
                entry.edge.name(),
                s.pid,
            }),
            .clear => {},
        }
    }
}

/// FOCUS_TAB_WEB on the UI thread: keyboard to the web preview of that tab's
/// edge, or back to the terminal. Only the active tab takes the keyboard.
fn focusTabWeb(self: *App, req: anytype) void {
    const surface = self.findSurfaceByTabId(req.tab_id) orelse {
        log.warn("focusTabWeb: tab_id=t_{d:0>3} not found", .{req.tab_id});
        return;
    };
    if (self.activeSurface() != surface) {
        log.info("focusTabWeb: tab_id=t_{d:0>3} is not the active tab; ignored", .{req.tab_id});
        return;
    }
    if (req.target.edge()) |edge| {
        if (!surface.slots.focusWeb(edge)) log.info("focusTabWeb: no web preview on edge={s}", .{edge.name()});
    } else {
        input_runtime.focusKeyboardTarget(self);
    }
}

/// Apply all coalesced SET_TAB_LABEL updates on the UI STA thread.
pub fn drainTabLabels(self: *App) void {
    const cp = self.control_plane orelse return;
    var updates = cp.drainPendingLabelUpdates();
    defer updates.deinit(cp.allocator);
    if (updates.items.len == 0) return;

    for (updates.items) |entry| {
        defer if (entry.label_utf8) |l| cp.allocator.free(l);

        const surface = self.findSurfaceByTabId(entry.tab_id) orelse {
            log.warn("drainTabLabels: tab_id=t_{d:0>3} no longer exists; dropped", .{entry.tab_id});
            continue;
        };
        if (surface.closed) continue;

        surface.setPinnedLabel(entry.label_utf8);
        if (entry.label_utf8) |l| {
            log.info("drainTabLabels: pinned tab_id=t_{d:0>3} label=\"{s}\"", .{ entry.tab_id, l });
        } else {
            log.info("drainTabLabels: cleared tab_id=t_{d:0>3}", .{entry.tab_id});
        }
    }
}

pub fn updateSplitButtonVisual(self: *App) void {
    const panel = self.split_button_panel orelse return;
    const color_opt: ?gen.Color = switch (self.split_mode) {
        .none => null,
        .top_bottom => .{ .A = 120, .R = 0x3A, .G = 0x7A, .B = 0xFE },
        .left_right => .{ .A = 120, .R = 0x2E, .G = 0xA0, .B = 0x80 },
        .grid => .{ .A = 120, .R = 0x9A, .G = 0x5C, .B = 0xE6 },
    };
    if (color_opt) |color| {
        if (createSolidColorBrush(color)) |brush| {
            defer brush.release();
            panel.SetBackground(@ptrCast(brush)) catch {};
        } else |_| {}
    } else {
        panel.SetBackground(null) catch {};
    }
}

fn createSolidColorBrush(color: gen.Color) !*gen.ISolidColorBrush {
    const class = try winrt.hstring("Microsoft.UI.Xaml.Media.SolidColorBrush");
    defer winrt.deleteHString(class);
    const insp = try winrt.activateInstance(class);
    defer _ = insp.release();
    const brush = try insp.queryInterface(gen.ISolidColorBrush);
    try brush.SetColor(color);
    return brush;
}

fn onSplitButtonTapped(self: *App, _: ?*anyopaque, _: ?*anyopaque) void {
    self.cycleSplitView();
}

fn onSplitButtonPointerEntered(self: *App, _: ?*anyopaque, _: ?*anyopaque) void {
    if (self.split_mode != .none) return;
    const panel = self.split_button_panel orelse return;
    if (createSolidColorBrush(.{ .A = 35, .R = 255, .G = 255, .B = 255 })) |brush| {
        defer brush.release();
        panel.SetBackground(@ptrCast(brush)) catch {};
    } else |_| {}
}

fn onSplitButtonPointerExited(self: *App, _: ?*anyopaque, _: ?*anyopaque) void {
    self.updateSplitButtonVisual();
}
/// Close a surface by pointer (called from Surface.close).
pub fn closeSurface(self: *App, surface: *Surface) void {
    const tab_count = self.countSurfaces();
    var i: usize = 0;
    while (i < tab_count) : (i += 1) {
        if (self.getSurface(i)) |s| {
            if (s == surface) {
                self.closeTab(i);
                return;
            }
        }
    }

    // Fallback: close the app if surface not found
    if (self.hwnd) |hwnd| {
        _ = postMessageWarn(hwnd, os.WM_CLOSE, 0, 0, "WM_CLOSE");
    }
}

/// Switch to a specific tab by index.
pub fn switchToTab(self: *App, idx: usize) void {
    if (idx >= self.countSurfaces()) return;
    if (self.tab_view) |tv| {
        tv.SetSelectedIndex(@intCast(idx)) catch {};
        self.active_surface_idx = idx;
        surface_binding.updateSelectedTab(self, idx);
        self.syncWindowTitleToActiveSurface();
        input_runtime.focusKeyboardTarget(self);
    }
}

/// Core surface a control-plane input goes to: the tab at `tab` (index),
/// or the active tab when `tab` is null. Null when that tab does not exist.
/// Called by ControlPlane.drainPendingInputs on the UI thread.
pub fn controlInputSurface(self: *App, tab: ?usize) ?*CoreSurface {
    const surface = if (tab) |idx| self.getSurface(idx) else self.activeSurface();
    const s = surface orelse return null;
    return &s.core_surface;
}

/// Get the currently active Surface, or null if none.
pub fn activeSurface(self: *App) ?*Surface {
    const tab_count = self.countSurfaces();
    if (tab_count == 0) return null;
    if (!tab_index.isValid(self.active_surface_idx, tab_count)) return null;
    return self.getSurface(self.active_surface_idx);
}

// ---------------------------------------------------------------
// Control plane capture callbacks
//
// CP read protocol: pipe-server client thread → these callbacks →
// Surface.* getters → renderer_state.mutex. The renderer thread holds
// that mutex for most of every frame and termio holds it during PTY
// parsing. A blocking `lock()` here parks the CP client thread on the
// wait queue indefinitely under sustained PTY load (issue #207
// hypothesis #1, audit notes/2026-04-26_cp_stall_source_audit.md
// cause A).
//
// Fix: use the `*Locked` (tryLock) variants. On contention, return
// `error.RendererLocked`; the provider layer in control_plane.zig sets
// `last_renderer_locked` and the upper layer translates it to the wire
// response `ERR|BUSY|renderer_locked\n`. The deckpilot poller treats
// BUSY as "skip this poll, retry later" (correct: data was unavailable
// for 1 frame, not "session is dead").
//
// See `apprt/winui3/App.zig:1034 tsfGetCursorRect` for the canonical
// tryLock pattern (commit b7de73893, "#212 Tier 4 P0 #1").
// ---------------------------------------------------------------

fn controlPlaneCaptureState(ctx: *anyopaque, allocator: Allocator, tab_idx: ?usize) !?ControlPlaneNative.StateSnapshot {
    const self: *App = @ptrCast(@alignCast(ctx));
    const surface = if (tab_idx) |idx|
        self.getSurface(idx)
    else
        self.activeSurface();
    const s = surface orelse return null;
    // Use tryLock variants so we never park the CP pipe-server thread.
    // If any field reports renderer-locked, propagate
    // `error.RendererLocked` for the whole snapshot — partial state
    // would be inconsistent and worse than no state for a poller.
    const pwd_val = s.pwdLocked(allocator) catch |err| switch (err) {
        error.RendererLocked => {
            log.warn("CP captureState: renderer mutex contended (pwd); BUSY tab_idx={?}", .{tab_idx});
            return error.RendererLocked;
        },
        else => |e| return e,
    };
    errdefer if (pwd_val) |p| allocator.free(p);
    const has_selection = s.hasSelectionLocked() orelse {
        log.warn("CP captureState: renderer mutex contended (hasSelection); BUSY tab_idx={?}", .{tab_idx});
        return error.RendererLocked;
    };
    const at_prompt = s.cursorIsAtPromptLocked() orelse {
        log.warn("CP captureState: renderer mutex contended (atPrompt); BUSY tab_idx={?}", .{tab_idx});
        return error.RendererLocked;
    };
    const pane_pid_opt = s.panePidLocked() catch |err| switch (err) {
        error.RendererLocked => {
            log.warn("CP captureState: renderer mutex contended (panePid); BUSY tab_idx={?}", .{tab_idx});
            return error.RendererLocked;
        },
    };
    const title_val = s.copyHeaderTitle(allocator) catch null;
    errdefer if (title_val) |t| allocator.free(t);
    return .{
        .pwd = pwd_val,
        .title = title_val,
        .has_selection = has_selection,
        .at_prompt = at_prompt,
        .tab_count = self.countSurfaces(),
        .active_tab = self.active_surface_idx,
        .pane_pid = pane_pid_opt orelse 0,
    };
}

fn controlPlaneCaptureTail(ctx: *anyopaque, allocator: Allocator, tab_idx: ?usize) !?[]u8 {
    const self: *App = @ptrCast(@alignCast(ctx));
    const surface = if (tab_idx) |idx|
        self.getSurface(idx)
    else
        self.activeSurface();
    const s = surface orelse return null;
    const viewport = s.viewportStringLocked(allocator) catch |err| switch (err) {
        error.RendererLocked => {
            log.warn("CP captureTail: renderer mutex contended; BUSY tab_idx={?}", .{tab_idx});
            return error.RendererLocked;
        },
        else => |e| return e,
    };
    defer allocator.free(viewport);
    return try allocator.dupe(u8, viewport);
}

fn controlPlaneCaptureHistory(ctx: *anyopaque, allocator: Allocator, tab_idx: ?usize) !?[]u8 {
    const self: *App = @ptrCast(@alignCast(ctx));
    const surface = if (tab_idx) |idx|
        self.getSurface(idx)
    else
        self.activeSurface();
    const s = surface orelse return null;
    const history = s.historyStringLocked(allocator) catch |err| switch (err) {
        error.RendererLocked => {
            log.warn("CP captureHistory: renderer mutex contended; BUSY tab_idx={?}", .{tab_idx});
            return error.RendererLocked;
        },
        else => |e| return e,
    };
    defer allocator.free(history);
    return try allocator.dupe(u8, history);
}

fn controlPlaneListTabIds(ctx: *anyopaque, allocator: Allocator) Allocator.Error![]u64 {
    const self: *App = @ptrCast(@alignCast(ctx));
    self.surfaces_mutex.lock();
    defer self.surfaces_mutex.unlock();
    const ids = try allocator.alloc(u64, self.surfaces_snapshot.len);
    for (self.surfaces_snapshot, ids) |surface, *id| id.* = surface.tab_id;
    return ids;
}

// ---------------------------------------------------------------
// TabView event callbacks
// ---------------------------------------------------------------

fn onTabCloseRequested(self: *App, sender: ?*anyopaque, args: ?*anyopaque) void {
    log.debug("onTabCloseRequested: ENTRY sender={} args={} tabs={}", .{
        @intFromPtr(sender),
        @intFromPtr(args),
        self.countSurfaces(),
    });
    event_handlers.onTabCloseRequested(self, sender, args);
    log.debug("onTabCloseRequested: EXIT tabs={}", .{self.countSurfaces()});
}

fn onAddTabButtonClick(self: *App, sender: ?*anyopaque, args: ?*anyopaque) void {
    log.debug("onAddTabButtonClick: ENTRY tabs={}", .{self.countSurfaces()});
    event_handlers.onAddTabButtonClick(self, sender, args);
    log.debug("onAddTabButtonClick: EXIT tabs={}", .{self.countSurfaces()});
}

fn onResourceManagerRequested(self: *App, sender: ?*anyopaque, args: ?*anyopaque) void {
    _ = self;
    _ = sender;
    log.debug("onResourceManagerRequested: ENTRY", .{});
    const args_insp: *winrt.IInspectable = @ptrCast(@alignCast(args orelse return));
    const e = args_insp.queryInterface(gen.IResourceManagerRequestedEventArgs) catch |err| {
        log.err("onResourceManagerRequested: QI IResourceManagerRequestedEventArgs failed: {}", .{@intFromError(err)});
        return;
    };
    defer e.release();

    const res_manager_class = winrt.hstring("Microsoft.Windows.ApplicationModel.Resources.ResourceManager") catch |err| {
        log.err("onResourceManagerRequested: hstring failed: {}", .{@intFromError(err)});
        return;
    };
    defer winrt.deleteHString(res_manager_class);

    // Fallback: DllGetActivationFactory → IActivationFactory.ActivateInstance (default ctor)
    // This creates a ResourceManager that auto-discovers resources.pri in the exe directory
    log.debug("onResourceManagerRequested: trying DllGetActivationFactory+ActivateInstance", .{});
    const resource_manager = activateResourceManagerDirect(res_manager_class) catch |err2| {
        log.err("onResourceManagerRequested: direct activation failed: {}", .{@intFromError(err2)});
        return;
    };
    // DO NOT release resource_manager here — XAML framework takes ownership
    // and will use it throughout the app lifetime.

    e.SetCustomResourceManager(@ptrCast(resource_manager)) catch |err| {
        log.err("onResourceManagerRequested: SetCustomResourceManager failed: {}", .{@intFromError(err)});
        return;
    };

    log.info("onResourceManagerRequested: SUCCESS - custom ResourceManager set", .{});
}

fn activateResourceManagerDirect(class_name: winrt.HSTRING) !*winrt.IInspectable {
    const dll_name_z = [_:0]u16{ 'M', 'i', 'c', 'r', 'o', 's', 'o', 'f', 't', '.', 'W', 'i', 'n', 'd', 'o', 'w', 's', '.', 'A', 'p', 'p', 'l', 'i', 'c', 'a', 't', 'i', 'o', 'n', 'M', 'o', 'd', 'e', 'l', '.', 'R', 'e', 's', 'o', 'u', 'r', 'c', 'e', 's', '.', 'd', 'l', 'l' };
    const module = std.os.windows.kernel32.LoadLibraryW(&dll_name_z) orelse {
        log.err("activateResourceManagerDirect: LoadLibrary failed", .{});
        return error.WinRTFailed;
    };

    const DllGetActivationFactoryFn = *const fn (winrt.HSTRING, *?*anyopaque) callconv(.winapi) i32;
    const get_factory_fn: DllGetActivationFactoryFn = @ptrCast(std.os.windows.kernel32.GetProcAddress(
        module,
        "DllGetActivationFactory",
    ) orelse {
        log.err("activateResourceManagerDirect: GetProcAddress failed", .{});
        return error.WinRTFailed;
    });

    var act_factory: ?*anyopaque = null;
    const hr1 = get_factory_fn(class_name, &act_factory);
    if (hr1 < 0 or act_factory == null) {
        log.err("activateResourceManagerDirect: DllGetActivationFactory failed: 0x{x}", .{@as(u32, @bitCast(hr1))});
        return error.WinRTFailed;
    }
    log.debug("activateResourceManagerDirect: DllGetActivationFactory OK", .{});

    // IActivationFactory vtable: slots 0-5 = IInspectable, slot 6 = ActivateInstance
    const IActivationFactoryVTable = extern struct {
        QueryInterface: *const fn (*anyopaque, *const winrt.GUID, *?*anyopaque) callconv(.winapi) i32,
        AddRef: *const fn (*anyopaque) callconv(.winapi) u32,
        Release: *const fn (*anyopaque) callconv(.winapi) u32,
        GetIids: *const fn (*anyopaque, *u32, *?*anyopaque) callconv(.winapi) i32,
        GetRuntimeClassName: *const fn (*anyopaque, *?winrt.HSTRING) callconv(.winapi) i32,
        GetTrustLevel: *const fn (*anyopaque, *i32) callconv(.winapi) i32,
        ActivateInstance: *const fn (*anyopaque, *?*anyopaque) callconv(.winapi) i32,
    };
    const act_vtbl: *const *const IActivationFactoryVTable = @ptrCast(@alignCast(act_factory.?));

    var instance: ?*anyopaque = null;
    const hr2 = act_vtbl.*.ActivateInstance(act_factory.?, &instance);
    // Release the factory
    _ = act_vtbl.*.Release(act_factory.?);

    if (hr2 < 0 or instance == null) {
        log.err("activateResourceManagerDirect: ActivateInstance failed: 0x{x}", .{@as(u32, @bitCast(hr2))});
        return error.WinRTFailed;
    }
    log.info("activateResourceManagerDirect: SUCCESS", .{});
    return @ptrCast(@alignCast(instance.?));
}

fn onSelectionChanged(self: *App, sender: ?*anyopaque, args: ?*anyopaque) void {
    event_handlers.onSelectionChanged(self, sender, args);
}

fn onLayoutUpdated(self: *App, sender: ?*anyopaque, args: ?*anyopaque) void {
    event_handlers.onLayoutUpdated(self, sender, args);
}

fn logPackageIdentity() void {
    var len: u32 = 0;
    const rc1 = GetCurrentPackageFullName(&len, null);
    if (rc1 == APPMODEL_ERROR_NO_PACKAGE) {
        log.info("pkgid: unpackaged (rc=15700 APPMODEL_ERROR_NO_PACKAGE)", .{});
        return;
    }
    if (rc1 != 0) {
        log.warn("pkgid: GetCurrentPackageFullName probe failed rc={} len={}", .{ rc1, len });
        return;
    }
    if (len == 0 or len > 512) {
        log.warn("pkgid: unexpected full name length={}", .{len});
        return;
    }

    var wbuf: [512]u16 = undefined;
    var len2 = len;
    const rc2 = GetCurrentPackageFullName(&len2, &wbuf);
    if (rc2 != 0 or len2 == 0) {
        log.warn("pkgid: GetCurrentPackageFullName read failed rc={} len={}", .{ rc2, len2 });
        return;
    }

    const slice = wbuf[0 .. len2 - 1];
    var utf8: [1024]u8 = undefined;
    const n = std.unicode.utf16LeToUtf8(&utf8, slice) catch {
        log.warn("pkgid: utf16->utf8 conversion failed", .{});
        return;
    };
    log.info("pkgid: packaged full={s}", .{utf8[0..n]});
}

// ---------------------------------------------------------------
// Private helpers
// ---------------------------------------------------------------

/// Set the background of a Control to a solid color.
pub fn setControlBackground(_: *App, control_insp: *winrt.IInspectable, color: com.Color) void {
    if (std.process.getEnvVarOwned(std.heap.page_allocator, "GHOSTTY_WINUI3_DISABLE_BACKGROUNDS")) |v| {
        defer std.heap.page_allocator.free(v);
        if (std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "true")) {
            log.info("setControlBackground: disabled by env flag", .{});
            return;
        }
    } else |_| {}

    // SwapChainPanel background assignment can trigger InvalidOperation/E_FAIL in WinUI.
    var scp_raw: ?*anyopaque = null;
    const scp_hr = control_insp.lpVtbl.QueryInterface(@ptrCast(control_insp), &com.ISwapChainPanelNative.IID, &scp_raw);
    if (scp_hr >= 0 and scp_raw != null) {
        var scp_native_guard = winrt.ComRef(com.ISwapChainPanelNative).init(@ptrCast(@alignCast(scp_raw.?)));
        defer scp_native_guard.deinit();
        log.info("setControlBackground: skip for ISwapChainPanelNative target", .{});
        return;
    }

    const brush_class = winrt.hstring(XamlClass.SolidColorBrush) catch return;
    defer winrt.deleteHString(brush_class);
    var brush_insp_guard = winrt.ComRef(winrt.IInspectable).init(winrt.activateInstance(brush_class) catch |err| {
        log.warn("setControlBackground: SolidColorBrush activation failed: {}", .{err});
        return;
    });
    defer brush_insp_guard.deinit();
    const brush_insp = brush_insp_guard.get();

    var brush_guard = winrt.ComRef(com.ISolidColorBrush).init(brush_insp.queryInterface(com.ISolidColorBrush) catch |err| {
        log.warn("setControlBackground: QI ISolidColorBrush failed: {}", .{err});
        return;
    });
    defer brush_guard.deinit();
    const brush = brush_guard.get();

    brush.SetColor(color) catch |err| {
        log.warn("setControlBackground: SetColor failed: {}", .{err});
        return;
    };

    var control_raw: ?*anyopaque = null;
    const control_hr = control_insp.lpVtbl.QueryInterface(@ptrCast(control_insp), &com.IControl.IID, &control_raw);
    if (control_hr >= 0 and control_raw != null) {
        var control_guard = winrt.ComRef(com.IControl).init(@ptrCast(@alignCast(control_raw.?)));
        defer control_guard.deinit();
        const control = control_guard.get();
        control.SetBackground(brush) catch |err| {
            log.warn("setControlBackground: IControl.putBackground failed: {}", .{err});
        };
        return;
    }

    var panel_raw: ?*anyopaque = null;
    const panel_hr = control_insp.lpVtbl.QueryInterface(@ptrCast(control_insp), &com.IPanel.IID, &panel_raw);
    if (panel_hr >= 0 and panel_raw != null) {
        var panel_guard = winrt.ComRef(com.IPanel).init(@ptrCast(@alignCast(panel_raw.?)));
        defer panel_guard.deinit();
        const panel = panel_guard.get();
        panel.SetBackground(brush) catch |err| {
            log.warn("setControlBackground: IPanel.putBackground failed: {}", .{err});
        };
        return;
    }

    log.warn(
        "setControlBackground: QI failed (IControl=0x{x:0>8}, IPanel=0x{x:0>8})",
        .{ @as(u32, @bitCast(control_hr)), @as(u32, @bitCast(panel_hr)) },
    );
}

fn setTabItemContent(_: *App, tvi_insp: *winrt.IInspectable, content: ?*winrt.IInspectable) !void {
    return surface_binding.setTabItemContent(tvi_insp, content);
}

pub fn ensureVisibleSurfaceAttached(self: *App, surface: *Surface) void {
    surface_binding.ensureVisibleSurfaceAttached(self, surface);
}

/// Show context menu at cursor position (stub — not yet implemented for islands).
pub fn showContextMenuAtCursor(_: *App) void {
    // TODO: Implement context menu for XAML Islands apprt.
}

pub fn activateXamlType(self: *App, comptime class_name: [:0]const u8) !*winrt.IInspectable {
    return xaml_helpers.activateXamlType(self, class_name);
}

pub fn boxString(_: *App, str: winrt.HSTRING) !*winrt.IInspectable {
    return xaml_helpers.boxString(str);
}

/// Toggle fullscreen mode using Win32 borderless window approach.
fn toggleFullscreen(self: *App) void {
    const hwnd = self.hwnd orelse return;

    if (self.is_fullscreen) {
        // Restore windowed mode.
        _ = os.SetWindowLongPtrW(hwnd, os.GWL_STYLE, self.saved_style);
        _ = os.SetWindowPlacement(hwnd, &self.saved_placement);
        const SWP_NOMOVE = 0x0002;
        const SWP_NOSIZE = 0x0001;
        _ = os.SetWindowPos(hwnd, null, 0, 0, 0, 0, os.SWP_FRAMECHANGED | os.SWP_NOOWNERZORDER | os.SWP_NOZORDER | SWP_NOMOVE | SWP_NOSIZE);
        self.is_fullscreen = false;
    } else {
        // Save current state and enter fullscreen.
        self.saved_style = os.GetWindowLongPtrW(hwnd, os.GWL_STYLE);
        _ = os.GetWindowPlacement(hwnd, &self.saved_placement);

        // Remove caption and thick frame for borderless.
        const new_style = self.saved_style & ~@as(usize, os.WS_OVERLAPPEDWINDOW);
        _ = os.SetWindowLongPtrW(hwnd, os.GWL_STYLE, new_style);

        // Expand to cover the full monitor.
        const monitor = os.MonitorFromWindow(hwnd, os.MONITOR_DEFAULTTONEAREST) orelse return;
        var mi: os.MONITORINFO = .{};
        if (os.GetMonitorInfoW(monitor, &mi) != 0) {
            _ = os.SetWindowPos(
                hwnd,
                os.HWND_TOP,
                mi.rcMonitor.left,
                mi.rcMonitor.top,
                mi.rcMonitor.right - mi.rcMonitor.left,
                mi.rcMonitor.bottom - mi.rcMonitor.top,
                os.SWP_FRAMECHANGED | os.SWP_NOOWNERZORDER,
            );
        }
        self.is_fullscreen = true;
    }
}

pub fn loadXamlResources(self: *App, xa: *com.IApplication) void {
    xaml_helpers.loadXamlResources(self, xa);
}

fn enableDebugSettings(_: *App, xa: *com.IApplication) void {
    // Only enable XAML debug tracing if explicitly requested via env var.
    // These fire on every layout pass and hurt debug build performance.
    const enable_tracing = if (std.process.getenvW(std.unicode.utf8ToUtf16LeStringLiteral("GHOSTTY_XAML_DEBUG_TRACING"))) |val|
        std.mem.eql(u16, val, std.unicode.utf8ToUtf16LeStringLiteral("1"))
    else
        false;

    if (!enable_tracing) {
        log.debug("DebugSettings: tracing disabled (set GHOSTTY_XAML_DEBUG_TRACING=1 to enable)", .{});
        return;
    }

    const ds = xa.DebugSettings() catch |err| {
        log.warn("DebugSettings: failed to get: {}", .{@intFromError(err)});
        return;
    };
    ds.SetIsBindingTracingEnabled(true) catch {};
    log.debug("DebugSettings: BindingTracing enabled", .{});

    // IDebugSettings2: resource reference tracing
    if (ds.queryInterface(com.IDebugSettings2)) |ds2| {
        ds2.SetIsXamlResourceReferenceTracingEnabled(true) catch {};
        log.debug("DebugSettings: XamlResourceReferenceTracing enabled", .{});
    } else |_| {
        log.debug("DebugSettings: IDebugSettings2 not available", .{});
    }
}

/// Counter for periodic diagnostic snapshots (every N ticks).
var diagnostic_tick_count: u32 = 0;
const diagnostic_interval: u32 = 500; // ~every 500 ticks

/// Budget for a single UI-thread tick slice. ~4ms ≈ one 240Hz frame.
/// If a single core_app.tick exceeds this, we log and re-post WM_USER so
/// subsequent drain work runs on a fresh pump turn, yielding to repaints /
/// input / other WM_* that have accumulated during the long tick.
const tick_slice_warn_ns: u64 = 4 * std.time.ns_per_ms;

pub fn drainMailbox(self: *App) void {
    // Clear wakeup_pending at entry so any wakeup that races with this tick
    // schedules a fresh drain. core_app.tick drains the full mailbox, so any
    // message written before this store is visible to the tick below, and any
    // message written after the store will cause a new drain to be scheduled.
    self.wakeup_pending.store(false, .release);
    log.info("drainMailbox: tick...", .{});
    const t_start = std.time.nanoTimestamp();
    self.core_app.tick(self) catch |err| {
        log.warn("tick error: {}", .{err});
    };
    const elapsed_ns: u64 = @intCast(@max(0, std.time.nanoTimestamp() - t_start));
    log.info("drainMailbox: tick done", .{});

    // Cascade detector (#231): record this tick into apprt-local stats so
    // the detector thread can compute long-tick rate / max-tick / last-tick-age.
    self.cascade_stats.recordTick(
        elapsed_ns,
        tick_slice_warn_ns,
        100 * std.time.ns_per_ms,
    );

    // UI-thread non-blocking invariant (Tier 4 / issue #212 P1 #1):
    // core_app.tick drains the full core→apprt mailbox in one shot. Under a
    // PTY/CP storm that can be hundreds of performAction calls monopolizing
    // this UI-thread callback. We can't bound the tick internally (apprt
    // layer), but if it blew the slice budget we re-post WM_USER so any new
    // messages enqueued during the long tick run on a fresh pump turn instead
    // of chaining back-to-back — letting repaints / input interleave.
    if (elapsed_ns > tick_slice_warn_ns) {
        const ms = elapsed_ns / std.time.ns_per_ms;
        log.warn("ui tick long_ms={} (slice budget={}ms) — re-posting WM_USER to yield", .{
            ms,
            tick_slice_warn_ns / std.time.ns_per_ms,
        });
        if (self.hwnd) |hwnd| {
            _ = postMessageWarn(hwnd, os.WM_USER, 0, 0, "WM_USER(yield)");
        }
    }

    // Flush batched UI updates accumulated during this tick.
    self.flushDirtyUi();

    // CP push: drainMailbox is called when PTY output arrives (wakeup → WM_USER).
    // Emit "running" status, throttled to at most once per second.
    if (self.control_plane) |cp| {
        const now = std.time.milliTimestamp();
        const elapsed = now - self.cp_last_notify_ts;
        if (elapsed >= 1000 or self.cp_last_notify_ts == 0) {
            self.cp_last_notify_ts = now;
            // Cascade detector mirror (#231) — readable from poll thread.
            self.cp_last_notify_ms_atomic.store(now, .release);
            cp.notifyStatus("running");
        }
    }

    // Periodic internal state snapshot
    diagnostic_tick_count += 1;
    if (diagnostic_tick_count % diagnostic_interval == 0) {
        self.logDiagnosticSnapshot();
    }
}

/// Flush all batched UI updates accumulated during the current drainMailbox cycle.
/// performAction sets dirty flags and stores pending values; this function
/// applies them all at once — one scrollbar update, one mouse shape change
/// per tick, regardless of how many times the core requested each action.
///
/// Note: window title is applied immediately in performAction because the
/// title slice points into the mailbox message which is invalidated before
/// flushDirtyUi runs.
fn flushDirtyUi(self: *App) void {
    const snapshot = self.surfaces_snapshot;
    for (snapshot) |surface| {
        surface.flushDirtyUi();
    }
}

fn logDiagnosticSnapshot(self: *App) void {
    // Only run in Debug mode — the full page list walk is O(n) in the
    // number of scrollback pages and becomes expensive with large
    // scrollback buffers (Issue #138).
    if (comptime builtin.mode != .Debug) return;

    log.debug("=== DIAGNOSTIC tick={} ===", .{diagnostic_tick_count});
    log.debug("  surfaces={} active_idx={}", .{ self.countSurfaces(), self.active_surface_idx });
    log.debug("  resizing={} pending_size={}", .{
        @intFromBool(self.resizing),
        @intFromBool(self.pending_size != null),
    });

    // Per-surface terminal stats
    const tab_count = self.countSurfaces();
    var i: usize = 0;
    while (i < tab_count) : (i += 1) {
        if (self.getSurface(i)) |surface| {
            if (surface.core_initialized) {
                const t = surface.core_surface.renderer_state.terminal;
                const screen = t.screens.active;
                var page_count: usize = 0;
                var it = screen.pages.pages.first;
                while (it) |node| : (it = node.next) {
                    page_count += 1;
                }
                const tracked_pins = screen.pages.countTrackedPins();
                log.debug("  surface[{}] pages={} rows={} cols={} pins={} page_size={}", .{
                    i,
                    page_count,
                    screen.pages.rows,
                    screen.pages.cols,
                    tracked_pins,
                    screen.pages.page_size,
                });
            }
        }
    }
    log.debug("=== END DIAGNOSTIC ===", .{});
}

fn setWindowTitle(self: *App, title: [:0]const u8) void {
    if (self.window_title) |old_title| {
        if (std.mem.eql(u8, old_title, title)) return;
    }

    const alloc = self.core_app.alloc;
    if (self.window_title) |old_title| alloc.free(old_title);
    self.window_title = alloc.dupeZ(u8, title) catch null;

    // In XAML Islands mode, use Win32 SetWindowTextW instead of IWindow.SetTitle.
    const hwnd = self.hwnd orelse return;
    // Convert UTF-8 to UTF-16 for SetWindowTextW.
    var wbuf: [512]u16 = undefined;
    const len = std.unicode.utf8ToUtf16Le(&wbuf, title) catch 0;
    if (len > 0 and len < wbuf.len) {
        wbuf[len] = 0;
        _ = os.SetWindowTextW(hwnd, @ptrCast(&wbuf));
    }
}

pub fn syncWindowTitleToActiveSurface(self: *App) void {
    const title = if (self.activeSurface()) |surface|
        (surface.getHeaderTitle() orelse "Ghostty")
    else
        "Ghostty";
    self.setWindowTitleWithSession(title);
}

fn setTitle(self: *App, title: [:0]const u8) void {
    log.info("setTitle: \"{s}\"", .{title});
    self.setWindowTitleWithSession(title);

    if (self.activeSurface()) |surface| {
        surface.setTabTitle(title);
    }
    log.info("setTitle: completed", .{});
}

/// Title change from one terminal: name THAT tab (not whichever tab is
/// selected), and update the window title only when it is the active tab.
/// Background tabs — and the unfocused pane in split view — used to rename
/// the active tab instead.
fn setSurfaceTitle(self: *App, surface: *Surface, title: [:0]const u8) void {
    log.info("setSurfaceTitle: \"{s}\"", .{title});
    surface.setTabTitle(title);
    if (self.activeSurface()) |active| {
        if (active == surface) self.setWindowTitleWithSession(title);
    }
}

/// Set the window title, using "Ghostty [session-name]" when CP is active.
/// Redundant calls are deduplicated by setWindowTitle's cached-title check.
fn setWindowTitleWithSession(self: *App, title: [:0]const u8) void {
    if (self.control_plane) |cp| {
        if (cp.session_name) |sn| {
            const alloc = self.core_app.alloc;
            const raw = std.fmt.allocPrint(alloc, "Ghostty [{s}]", .{sn}) catch {
                self.setWindowTitle(title);
                return;
            };
            defer alloc.free(raw);
            const decorated = alloc.dupeZ(u8, raw) catch {
                self.setWindowTitle(title);
                return;
            };
            defer alloc.free(decorated);
            self.setWindowTitle(decorated);
            return;
        }
    }
    self.setWindowTitle(title);
}

// ---------------------------------------------------------------
// WndProc message handler — called from nonclient_island_window.wndProc
// ---------------------------------------------------------------

/// Handle App-specific window messages forwarded from the wndproc.
/// Returns the LRESULT if handled, or null if the message should be
/// passed to DefWindowProcW.
pub fn handleWndProcMessage(self: *App, hwnd: os.HWND, msg: os.UINT, wparam: os.WPARAM, lparam: os.LPARAM) ?os.LRESULT {
    switch (msg) {
        os.WM_USER => {
            // Wakeup / mailbox drain.
            self.drainMailbox();
            return 0;
        },
        os.WM_APP_CLOSE_TAB => {
            self.closeActiveTab();
            return 0;
        },
        os.WM_TIMER => {
            return self.handleTimer(hwnd, wparam);
        },
        os.WM_SIZE => {
            return self.handleSize(hwnd, wparam, lparam);
        },
        os.WM_ENTERSIZEMOVE => {
            self.resizing = true;
            return 0;
        },
        os.WM_EXITSIZEMOVE => {
            self.resizing = false;
            _ = os.KillTimer(hwnd, RESIZE_TIMER_ID);
            self.flushPendingSurfaceSizes();
            if (self.pending_size) |ps| {
                self.pending_size = null;
                self.applySizeChange(ps.width, ps.height);
            }
            return 0;
        },
        os.WM_SETFOCUS => {
            input_runtime.ensureInputFocus(self);
            // TSF focus/unfocus is managed via WM_ACTIVATE below (safe from
            // recursion). Do NOT call tsf.focus()/unfocus() here — SetFocus
            // triggers WM_SETFOCUS internally, causing infinite recursion.
            return 0;
        },
        os.WM_ACTIVATE => {
            // WM_ACTIVATE is safe for TSF focus management (no recursion risk).
            // WA_ACTIVE (1) or WA_CLICKACTIVE (2) = window activated;
            // WA_INACTIVE (0) = window deactivated.
            const activation: usize = @as(usize, @bitCast(wparam)) & 0xFFFF;
            if (activation != 0) {
                // Window activated — set TSF focus
                if (self.tsf_impl) |*tsf_inst| {
                    tsf_inst.focus();
                }
            } else {
                // Window deactivated — remove TSF focus
                if (self.tsf_impl) |*tsf_inst| {
                    tsf_inst.unfocus();
                }
            }
            // Pass through to DefWindowProc for default activation handling
            return os.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        os.WM_CLOSE => {
            self.onWindowClose();
            return 0;
        },
        os.WM_IME_CHAR => {
            // Chrome Remote Desktop and similar tools send WM_IME_CHAR for
            // pre-composed CJK text instead of going through TSF/IMM.
            // Route to the active surface's char handler.
            const wp: usize = @bitCast(wparam);
            if (self.activeSurface()) |surface| {
                surface.handleCharEvent(@truncate(wp));
            }
            return 0;
        },
        os.WM_APP_BIND_SWAP_CHAIN => {
            // Complete swap chain binding on the UI thread.
            const surface: *Surface = @ptrFromInt(@as(usize, @bitCast(lparam)));
            const swap_chain: *anyopaque = @ptrFromInt(@as(usize, @bitCast(wparam)));
            var alive = false;
            for (self.surfaces_snapshot) |s| {
                if (s == surface) {
                    alive = true;
                    break;
                }
            }
            if (!alive) {
                log.warn("handleBindSwapChain: drop stale surface ptr=0x{x}", .{@intFromPtr(surface)});
                return 0;
            }
            surface.completeBindSwapChain(swap_chain);
            return 0;
        },
        os.WM_APP_BIND_SWAP_CHAIN_HANDLE => {
            // Complete handle-based swap chain binding on the UI thread.
            const surface: *Surface = @ptrFromInt(@as(usize, @bitCast(lparam)));
            const swap_chain_handle: usize = @as(usize, @bitCast(wparam));
            var alive = false;
            for (self.surfaces_snapshot) |s| {
                if (s == surface) {
                    alive = true;
                    break;
                }
            }
            if (!alive) {
                log.warn("handleBindSwapChainHandle: drop stale surface ptr=0x{x}", .{@intFromPtr(surface)});
                return 0;
            }
            surface.completeBindSwapChainHandle(swap_chain_handle);
            return 0;
        },
        os.WM_DPICHANGED => {
            // DPI change: full DWM re-init (frame + SWP_FRAMECHANGED + attributes).
            if (self.nci_window) |nci| {
                nci.initFrameMargins();
            }
            // Apply the recommended window rect.
            const rect_ptr: ?*const os.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
            if (rect_ptr) |rect| {
                _ = os.SetWindowPos(
                    hwnd,
                    null,
                    rect.left,
                    rect.top,
                    rect.right - rect.left,
                    rect.bottom - rect.top,
                    os.SWP_NOZORDER | os.SWP_NOACTIVATE,
                );
            }
            return 0;
        },
        os.WM_APP_CONTROL_INPUT => {
            // Drain pending control plane inputs, each to the PTY of the tab
            // its request named (the active tab when it named none).
            if (self.control_plane) |cp| {
                log.info("WM_APP_CONTROL_INPUT: draining (active idx={})", .{self.active_surface_idx});
                cp.drainPendingInputs(self);
            } else {
                log.warn("WM_APP_CONTROL_INPUT: no control_plane", .{});
            }
            return 0;
        },
        os.WM_APP_IME_INJECT => {
            // Drain pending IME inject texts and set on the active surface's IME TextBox.
            // This simulates committed IME input: TextBox.Text is set, which triggers
            // TextChanged -> flushImeTextBoxCommittedDelta -> characters sent to PTY.
            if (self.control_plane) |cp| {
                if (self.activeSurface()) |surface| {
                    if (cp.drainPendingImeInjects()) |utf8_text| {
                        defer cp.allocator.free(utf8_text);
                        // Use hstringRuntime to convert runtime UTF-8 to HSTRING
                        const hstr = winrt.hstringRuntime(cp.allocator, utf8_text) catch {
                            log.warn("IME_INJECT: failed to create HSTRING", .{});
                            return 0;
                        };
                        defer winrt.deleteHString(hstr);
                        // Clear TextBox and delta tracking state first, so the
                        // sent.len==0 path in flushImeTextBoxCommittedDelta fires
                        // and sends all injected characters correctly.
                        surface.clearImeTextBoxText();
                        // Set TextBox.Text (do NOT set internal_update = true, so TextChanged fires)
                        if (surface.ime_text_box) |ime_tb| {
                            ime_tb.SetText(hstr) catch |err| {
                                log.warn("IME_INJECT: SetText failed: {}", .{err});
                                return 0;
                            };
                            log.info("IME_INJECT: set TextBox.Text len={}", .{utf8_text.len});
                        } else {
                            log.warn("IME_INJECT: no IME TextBox available", .{});
                        }
                    }
                }
            }
            return 0;
        },
        os.WM_APP_TSF_INJECT => {
            // Simulate the full TSF composition lifecycle:
            //   OnStartComposition → OnUpdateComposition → textEditSinkOnEndEdit
            //   → requestEditSession → doCompositionUpdate → tsfHandleOutput
            //   → OnEndComposition
            // This exercises Fix 1-4 code paths with real composition state.
            if (self.control_plane) |cp| {
                if (cp.drainPendingImeInjects()) |utf8_text| {
                    defer cp.allocator.free(utf8_text);
                    log.info("TSF_INJECT: simulating TSF commit len={}", .{utf8_text.len});

                    if (self.tsf_impl) |*tsf_impl| {
                        // 1. OnStartComposition
                        tsf_impl._compositions += 1;
                        log.debug("TSF_INJECT: OnStartComposition (compositions={})", .{tsf_impl._compositions});

                        // 2. OnUpdateComposition (preedit) — just log, no visual
                        log.debug("TSF_INJECT: OnUpdateComposition (compositions={})", .{tsf_impl._compositions});

                        // 3. textEditSinkOnEndEdit → requestEditSession
                        //    This is where Fix 2 (_compositions >= 1) matters.
                        if (tsf_impl._compositions >= 1) {
                            log.debug("TSF_INJECT: textEditSinkOnEndEdit requesting edit session (compositions={})", .{tsf_impl._compositions});
                        }

                        // 4. tsfHandleOutput — the real commit path (sets tsf_just_committed_at_ms)
                        tsfHandleOutput(@ptrCast(self), utf8_text);

                        // 5. OnEndComposition
                        if (tsf_impl._compositions > 0) tsf_impl._compositions -= 1;
                        log.debug("TSF_INJECT: OnEndComposition (compositions={})", .{tsf_impl._compositions});
                    } else {
                        // No TSF — fallback to direct output
                        tsfHandleOutput(@ptrCast(self), utf8_text);
                    }
                }
            }
            return 0;
        },
        os.WM_APP_RESTART_RESTORE => {
            self.restartWithRestore();
            return 0;
        },
        os.WM_APP_CONTROL_ACTION => {
            // Execute a tab/window action from the control plane.
            const action: ControlPlaneNative.Action = @enumFromInt(@as(usize, @bitCast(wparam)));
            const param: usize = @bitCast(lparam);
            switch (action) {
                .new_tab => self.newTab() catch |err| {
                    log.warn("control_plane new_tab failed: {}", .{err});
                },
                .close_tab => {
                    if (param < self.countSurfaces()) {
                        self.closeTab(param);
                    } else {
                        self.closeActiveTab();
                    }
                },
                .switch_tab => {
                    if (self.tab_view) |tv| {
                        tv.SetSelectedIndex(@intCast(param)) catch {};
                    }
                },
                .focus_window => {
                    if (self.hwnd) |h| {
                        _ = os.SetForegroundWindow(h);
                    }
                },
                .set_tab_accent => {
                    const tab_idx: usize = param >> 32;
                    const argb: u32 = @truncate(param);
                    if (self.getSurface(tab_idx)) |surface| {
                        surface.explicit_tab_accent = (argb != 0);
                    }
                    self.applyTabAccent(tab_idx, argb);
                },
                .drain_tab_slots => {
                    self.drainTabSlots();
                },
                .drain_tab_labels => {
                    self.drainTabLabels();
                },
                .focus_tab_web => {
                    self.focusTabWeb(tab_slot.unpackFocusParam(param));
                },
                .web_cdp => {
                    const cp = self.control_plane orelse return 0;
                    const work = cp.web_cdp_jobs.take(cp.allocator, param, std.time.milliTimestamp()) orelse return 0;
                    defer cp.allocator.free(work.params);
                    const surface = self.findSurfaceByTabId(work.tab) orelse {
                        cp.finishWebCDP(param, work, "unresolved", .{ .err = "tab_not_found" });
                        return 0;
                    };
                    const view = surface.slots.webCDPView(work.edge) orelse {
                        cp.finishWebCDP(param, work, "unresolved", .{ .err = "cdp_webview_not_found" });
                        return 0;
                    };
                    cp.startWebCDP(param, work, view);
                },
            }
            return 0;
        },
        else => return null,
    }
}

fn handleTimer(self: *App, hwnd: os.HWND, wparam: os.WPARAM) os.LRESULT {
    const timer_id = wparam;
    switch (timer_id) {
        RESIZE_TIMER_ID => {
            // Coalesced live resize preview timer during WM_ENTERSIZEMOVE..WM_EXITSIZEMOVE.
            _ = os.KillTimer(hwnd, RESIZE_TIMER_ID);
            self.flushPendingSurfaceSizes();
            if (self.pending_size) |ps| {
                self.pending_size = null;
                self.applySizeChange(ps.width, ps.height);
            }
            return 0;
        },
        HEARTBEAT_TIMER_ID => {
            if (self.control_plane) |cp| cp.pollWebCDP();
            // Refresh elapsed-time display for tabs with a pinned project/role label.
            // Snapshot tab IDs under surfaces_mutex first so XAML re-entrancy
            // inside refreshPinnedLabelDisplay cannot invalidate surfaces_snapshot.
            var tab_ids_buf: [64]u64 = undefined;
            var tab_id_count: usize = 0;
            {
                self.surfaces_mutex.lock();
                defer self.surfaces_mutex.unlock();
                for (self.surfaces_snapshot) |s| {
                    if (tab_id_count >= tab_ids_buf.len) break;
                    if (!s.closed and s.pinned_label != null) {
                        tab_ids_buf[tab_id_count] = s.tab_id;
                        tab_id_count += 1;
                    }
                }
            }
            for (tab_ids_buf[0..tab_id_count]) |tid| {
                if (self.findSurfaceByTabId(tid)) |s| {
                    if (!s.closed and s.pinned_label != null) s.refreshPinnedLabelDisplay();
                }
            }
            // UI-thread heartbeat: we're alive — stamp timestamp and clear
            // the stall-reported latch so a future re-stall can re-fire.
            const ts = std.time.nanoTimestamp();
            // Skip i128 atomic .store on x86_64 MSVC ReleaseFast (#235).
            self.last_ui_heartbeat_ns_i64.store(@as(i64, @truncate(ts)), .release);
            self.ui_stalled_reported.store(false, .release);
            return 0;
        },
        CLOSE_TAB_POLL_TIMER_ID => {
            self.pollTabCloseState();
            return 0;
        },
        CLOSE_TIMER_ID => {
            // Auto-close timer.
            _ = os.KillTimer(hwnd, CLOSE_TIMER_ID);
            self.requestCloseWindow();
            return 0;
        },
        CLOSE_TAB_TIMER_ID => {
            // Close-tab timer.
            _ = os.KillTimer(hwnd, CLOSE_TAB_TIMER_ID);
            self.closeActiveTab();
            return 0;
        },
        DUMP_VT_TIMER_ID => if (comptime builtin.mode == .Debug) {
            // One-shot visual tree dump after layout.
            _ = os.KillTimer(hwnd, DUMP_VT_TIMER_ID);
            if (self.running and !self.close_event_seen) {
                self.dumpVisualTreeRoot();
            }
            return 0;
        } else return 0,
        else => return 0,
    }
}

fn handleSize(self: *App, hwnd: os.HWND, _: os.WPARAM, lparam: os.LPARAM) os.LRESULT {
    const lp: usize = @bitCast(lparam);
    const width: u32 = @intCast(lp & 0xFFFF);
    const height: u32 = @intCast((lp >> 16) & 0xFFFF);
    flight_recorder.record(.wm_size, width, height);

    // Update DWM frame margins on every resize (WT: _UpdateFrameMargins in OnSize).
    if (self.nci_window) |nci| {
        nci.updateFrameMargins();
    }

    // WT: OnSize → _UpdateIslandPosition (which also calls _ResizeDragBarWindow).
    if (self.nci_window) |nci| {
        nci.updateIslandPosition(@intCast(width), @intCast(height));
    }

    // Update RootGrid explicit dimensions (Windows Terminal pattern).
    // WT: GetLogicalSize() — convert physical pixels to DIPs.
    // Size must match the island (height - top_offset), not the full client area.
    if (self.root_grid) |rg| {
        const fe = rg.queryInterface(com.IFrameworkElement) catch null;
        if (fe) |framework| {
            defer framework.release();
            const dpi = os.GetDpiForWindow(hwnd);
            const scale: f64 = if (dpi > 0) @as(f64, @floatFromInt(dpi)) / 96.0 else 1.0;
            const top_offset: u32 = if (self.nci_window) |nci|
                @intCast(@max(0, NonClientIslandWindow.getTopBorderHeight(nci.island.hwnd)))
            else
                0;
            const island_height = if (height > top_offset) height - top_offset else 0;
            const width_dip: f64 = @as(f64, @floatFromInt(width)) / scale;
            const height_dip: f64 = @as(f64, @floatFromInt(island_height)) / scale;
            framework.SetWidth(@floatCast(width_dip)) catch {};
            framework.SetHeight(@floatCast(height_dip)) catch {};
            const content_h_dip = @max(1.0, height_dip - 40.0);
            const tab_count = self.countSurfaces();
            var idx: usize = 0;
            while (idx < tab_count) : (idx += 1) {
                if (self.getSurface(idx)) |s| {
                    s.updateSlotMaxBounds(width_dip, content_h_dip);
                }
            }
        }
    }

    // Do NOT call applySizeChange here — let XAML layout (onSizeChanged)
    // provide the correct SwapChainPanel size. handleSize only updates
    // RootGrid dimensions; the XAML layout cascade then fires SizeChanged
    // on the SwapChainPanel with the actual content area size.
    // Calling applySizeChange here would use a stale/incorrect height
    // (missing TabView strip, or self.tab_view not yet initialized).

    return 0;
}

pub fn scheduleResizeCoalesce(self: *App) void {
    if (self.hwnd) |hwnd| {
        _ = os.SetTimer(hwnd, RESIZE_TIMER_ID, 60, null);
    }
}

fn flushPendingSurfaceSizes(self: *App) void {
    const tab_count = self.countSurfaces();
    var i: usize = 0;
    while (i < tab_count) : (i += 1) {
        if (self.getSurface(i)) |surface| {
            surface.flushPendingSizeCallback();
        }
    }
}

fn applySizeChange(self: *App, width: u32, height: u32) void {
    if (width == 0 or height == 0) return;

    const tab_count = self.countSurfaces();
    var i: usize = 0;
    while (i < tab_count) : (i += 1) {
        if (self.getSurface(i)) |surface| {
            surface.updateSize(width, height);
        }
    }
}

/// VEH for debugging — log only non-stowed exceptions (real crashes).
/// WinUI3/XAML runtime throws and catches stowed exceptions (0xC000027B)
/// internally as normal operation — logging those is just noise.
pub fn stowedExceptionHandler(exception_info: *os.EXCEPTION_POINTERS) callconv(.winapi) c_long {
    const rec = exception_info.ExceptionRecord orelse return 0;
    const code = rec.ExceptionCode;
    // Stowed exceptions are WinRT internal — ignore.
    if (code == os.STATUS_STOWED_EXCEPTION) return 0;
    // C++ exceptions (used by WinRT/COM internally).
    if (code == 0xE06D7363) return 0;
    // MS_VC_EXCEPTION: SetThreadName via RaiseException (debugger thread naming).
    if (code == 0x406D1388) return 0;
    // DBG_PRINTEXCEPTION_C: Windows uses this to deliver OutputDebugStringA
    // payloads. Decode the message string (arg0=length, arg1=ANSI ptr) so we
    // can see what D3D11 debug layer is shouting about.
    if (code == 0x40010006 or code == 0x4001000A) {
        if (rec.NumberParameters >= 2) {
            const len = rec.ExceptionInformation[0];
            const ansi_ptr_addr = rec.ExceptionInformation[1];
            if (len > 0 and ansi_ptr_addr != 0) {
                const ptr: [*]const u8 = @ptrFromInt(ansi_ptr_addr);
                // Trim final NUL/newline if present.
                var n: usize = if (len > 0) len - 1 else 0;
                while (n > 0 and (ptr[n - 1] == 0 or ptr[n - 1] == '\n' or ptr[n - 1] == '\r')) n -= 1;
                if (n > 0) {
                    log.info("dbg_print: {s}", .{ptr[0..n]});
                }
            }
        }
        return 0;
    }
    log.err("!!! EXCEPTION code=0x{X:0>8} addr={?} !!!", .{ code, rec.ExceptionAddress });
    flight_recorder.record(.veh_exception, code, @intFromPtr(rec.ExceptionAddress));
    if (code == 0xC0000005 or code == 0x80000003 or code == 0xC0000409) {
        flight_recorder.dumpToCrashDir("veh_fatal");
    }
    return 0; // EXCEPTION_CONTINUE_SEARCH
}

test "App.performAction logic" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var app = App{
        .core_app = undefined,
        .surfaces = .{},
    };
    defer app.surfaces.deinit(alloc);

    // Test quit action
    app.running = true;
    _ = try app.performAction(.app, .quit, {});
    try testing.expect(!app.running);

    // Test close_all_windows action
    app.running = true;
    _ = try app.performAction(.app, .close_all_windows, {});
    try testing.expect(!app.running);
}
