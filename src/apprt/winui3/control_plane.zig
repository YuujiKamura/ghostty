const std = @import("std");
const os = @import("os.zig");
const tab_slot = @import("tab_slot.zig");
const web_cdp = @import("web_cdp.zig");
const web_cdp_winrt = @import("web_cdp_winrt.zig");
const D3D11RenderPass = @import("../../renderer/d3d11/RenderPass.zig");

const zcp = @import("zig-control-plane");
const ControlPlaneLib = zcp.ControlPlane;
const Provider = zcp.Provider;
const PipeServer = zcp.pipe_server.PipeServer;

const windows = std.os.windows;
const Allocator = std.mem.Allocator;

extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;

const log = std.log.scoped(.winui3_control_plane);

fn postMessageWarn(hwnd: os.HWND, msg: os.UINT, wparam: os.WPARAM, lparam: os.LPARAM, msg_name: []const u8) bool {
    const result = os.PostMessageW(hwnd, msg, wparam, lparam);
    if (result == 0) {
        log.warn("PostMessageW failed msg={s} err={}", .{ msg_name, os.GetLastError() });
        return false;
    }
    return true;
}

const PendingInput = struct {
    from: []u8,
    text: []u8,
    raw: bool = false,
    cmd_id: u32 = 0,
    /// Tab the request named (INPUT|from|payload|<tab>), or null for the
    /// active tab. Resolved to a surface on the UI thread at drain time.
    tab: ?usize = null,
};

const default_max_pending_inputs: usize = 128;
const default_max_inflight_data_requests: u32 = 1;

/// Circuit-breaker thresholds for the `renderer_locked` storm guard
/// (#242). Threshold = number of BUSY|renderer_locked emissions within
/// the rolling window that trips the breaker; once tripped, every
/// inbound request is short-circuited to BUSY for `open_ns`.
const renderer_locked_circuit_threshold: u32 = 5;
const renderer_locked_circuit_window_ns: i64 = 1 * std.time.ns_per_s;
const renderer_locked_circuit_open_ns: i64 = 100 * std.time.ns_per_ms;

// ── UI-thread stall watchdog (#212) ──
//
// Two atomic timestamps that let an external observer (deckpilot daemon,
// test harness, etc.) detect "CP posted a WM_APP_CONTROL_INPUT but the UI
// thread never drained it" faster and more deterministically than
// IsHungAppWindow. Strictly observational: this module records timestamps
// and answers `isStalled(threshold_ns)`; it does NOT take any action on
// detection (kill / recover are explicitly out of scope per #212).
//
// Storage is i64 nanoseconds since the UNIX epoch (`std.time.nanoTimestamp`
// truncated to i64). i64 covers ~292 years from 1970, so safe through 2262.
// Sentinel value `0` means "never recorded".
//
// Memory ordering:
//   - Writers use `.release` so that any state mutated before the store is
//     visible to a reader that performs an `.acquire` load.
//   - Readers use `.acquire` for the same reason.
var pending_posted_at: std.atomic.Value(i64) = std.atomic.Value(i64).init(0);
var last_drained_at: std.atomic.Value(i64) = std.atomic.Value(i64).init(0);

fn nowNs() i64 {
    return @as(i64, @intCast(std.time.nanoTimestamp()));
}

/// Record that a `WM_APP_CONTROL_INPUT` was just posted from the CP pipe
/// thread. Called immediately after `PostMessageW`.
fn recordPendingPost() void {
    pending_posted_at.store(nowNs(), .release);
}

/// Record that the UI thread just finished `drainPendingInputs`. Called at
/// the bottom of the drain handler.
fn recordDrain() void {
    last_drained_at.store(nowNs(), .release);
}

/// Pure stall predicate suitable for unit tests: takes the current
/// timestamp and threshold explicitly so synthetic clocks can be injected.
///
/// Stalled iff: (a) we've actually posted at least once, (b) more than
/// `threshold_ns` has elapsed since the most recent post, AND (c) no
/// drain has caught up to that post (`last_drained_at < pending_posted_at`).
///
/// The first clause matters: with both atomics at 0 (fresh boot), the
/// raw `(now - 0 > threshold) and (0 < 0)` would be `(true) and (false)`
/// = false anyway, but the explicit guard makes the intent obvious and
/// guards against future refactors that could change the sentinel.
pub fn isStalledAt(now_ns: i64, threshold_ns: i64) bool {
    const posted = pending_posted_at.load(.acquire);
    const drained = last_drained_at.load(.acquire);
    if (posted == 0) return false;
    return (now_ns - posted > threshold_ns) and (drained < posted);
}

/// Production stall predicate. Reads the monotonic wall clock and delegates
/// to `isStalledAt`. Daemon-side observers (deckpilot etc.) call this.
pub fn isStalled(threshold_ns: i64) bool {
    return isStalledAt(nowNs(), threshold_ns);
}

/// Snapshot of the watchdog atomics for the daemon-side observer. Both
/// fields are i64 nanoseconds since UNIX epoch; `0` means "never recorded".
pub const Observation = struct {
    pending_posted_at: i64,
    last_drained_at: i64,
};

pub fn lastObservation() Observation {
    return .{
        .pending_posted_at = pending_posted_at.load(.acquire),
        .last_drained_at = last_drained_at.load(.acquire),
    };
}

/// Test-only: reset both timestamps to 0. Lets each test start from a
/// known-clean state regardless of test ordering.
fn resetWatchdogForTest() void {
    pending_posted_at.store(0, .release);
    last_drained_at.store(0, .release);
}

const ResponseCache = struct {
    req: ?[]u8 = null,
    resp: ?[]u8 = null,
    ts_ns: i128 = 0,
    ttl_ns: i128 = 150 * std.time.ns_per_ms,

    fn clear(self: *ResponseCache, allocator: Allocator) void {
        if (self.req) |v| allocator.free(v);
        if (self.resp) |v| allocator.free(v);
        self.req = null;
        self.resp = null;
        self.ts_ns = 0;
    }
};

/// Zig-native control plane that replaces the Rust DLL.
///
/// Integrates the zig-control-plane library with the WinUI3 App runtime.
/// Thread-safe architecture:
/// - Mutations (newTab, closeTab, etc.) via PostMessageW (async) to UI thread.
/// - Reads (STATE, TAIL, etc.) use shared-memory snapshots (lock-free or mutex).
/// - No SendMessageW calls from CP thread to prevent UI-induced deadlocks.
pub const ControlPlane = struct {
    const BackendFn = *const fn (ctx: ?*anyopaque, request: []const u8, allocator: Allocator) anyerror![]const u8;
    /// Action codes posted via WM_APP_CONTROL_ACTION (wparam).
    /// Wire-compatible action codes used by ipc.zig PostMessageW dispatch.
    pub const Action = enum(usize) {
        new_tab = 1,
        close_tab = 2,
        switch_tab = 3,
        focus_window = 4,
        set_tab_accent = 5,
        drain_tab_slots = 6,
        drain_tab_labels = 7,
        /// LPARAM = tab_slot.packFocusParam(tab_id, target).
        focus_tab_web = 8,
        web_cdp = 9,
    };

    // Capture function types for App.zig callbacks
    pub const StateSnapshot = struct {
        pwd: ?[]const u8 = null,
        title: ?[]const u8 = null,
        has_selection: bool = false,
        at_prompt: bool = false,
        tab_count: usize = 0,
        active_tab: usize = 0,
        pane_pid: u32 = 0,

        pub fn deinit(self: *StateSnapshot, allocator: Allocator) void {
            if (self.pwd) |pwd| allocator.free(pwd);
            if (self.title) |title| allocator.free(title);
            self.* = .{};
        }
    };

    pub const CaptureStateFn = *const fn (ctx: *anyopaque, allocator: Allocator, tab_idx: ?usize) anyerror!?StateSnapshot;
    pub const CaptureTailFn = *const fn (ctx: *anyopaque, allocator: Allocator, tab_idx: ?usize) anyerror!?[]u8;
    pub const CaptureHistoryFn = *const fn (ctx: *anyopaque, allocator: Allocator, tab_idx: ?usize) anyerror!?[]u8;
    pub const ListTabIdsFn = *const fn (ctx: *anyopaque, allocator: Allocator) Allocator.Error![]u64;

    allocator: Allocator,
    hwnd: os.HWND,
    /// Session name (e.g. "ghostty-30052") — stored for window title display.
    session_name: ?[:0]const u8 = null,
    pending_inputs_lock: std.Thread.Mutex = .{},
    pending_inputs: std.ArrayListUnmanaged(PendingInput) = .{},
    /// Drained cmd_ids — set by drainPendingInputs, read by ACK_POLL.
    drained_lock: std.Thread.Mutex = .{},
    last_drained_cmd_id: u32 = 0,
    pending_ime_injects_lock: std.Thread.Mutex = .{},
    pending_ime_injects: std.ArrayListUnmanaged([]u8) = .{},
    pending_slot_updates: tab_slot.PendingQueue = .{},
    web_cdp_jobs: web_cdp.Table = .{},
    // The UI STA owns these operation references.
    web_cdp_operations: [web_cdp.limit]?web_cdp_winrt.Operation = @splat(null),
    pending_label_updates: tab_slot.PendingLabelQueue = .{},
    callback_ctx: ?*anyopaque = null,

    // zig-control-plane library state
    cp: ?ControlPlaneLib = null,
    pipe_server: ?PipeServer = null,
    provider: ?Provider = null,

    cache_lock: std.Thread.Mutex = .{},
    cache: ResponseCache = .{},

    capture_state_fn: ?CaptureStateFn = null,
    capture_tail_fn: ?CaptureTailFn = null,
    capture_history_fn: ?CaptureHistoryFn = null,
    list_tab_ids_fn: ?ListTabIdsFn = null,
    max_pending_inputs: usize = default_max_pending_inputs,
    max_inflight_data_requests: u32 = default_max_inflight_data_requests,
    inflight_data_requests: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    last_provider_timeout: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Set by provCaptureSnapshot/provCaptureHistory when the App-side
    /// callback returns `error.RendererLocked` (i.e. the CP read-lane
    /// tryLock found `Surface.renderer_state.mutex` contended). The
    /// upper layer (handleRequestWith) consumes this flag and overrides
    /// the response with `ERR|BUSY|renderer_locked\n`.
    ///
    /// See `notes/2026-04-26_cp_stall_source_audit.md` cause (A) and
    /// the fix in `Surface.zig` `*Locked` variants.
    last_renderer_locked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Circuit breaker for renderer_locked storms (#242). When
    /// `renderer_locked_circuit_threshold` events occur within a
    /// `renderer_locked_circuit_window_ns` window, hold the circuit
    /// open for `renderer_locked_circuit_open_ns` and short-circuit
    /// inbound requests with `ERR|BUSY|renderer_locked` *without*
    /// dispatching to backend_fn — so clients back off and the
    /// `Surface.renderer_state.mutex` stops being further contended.
    /// Empirically (`tests/winui3/repro_panic_in_panic_under_load.ps1`)
    /// the unbounded retry pattern caused 17+ BUSY events in 4s and
    /// silent process death within ~18s under shell-flood load; the
    /// circuit breaker turns that into bounded retry pressure.
    renderer_locked_event_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    renderer_locked_window_start_ns: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    renderer_locked_circuit_open_until_ns: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),

    pub fn isEnabled(allocator: Allocator) bool {
        return checkEnvFlag(allocator, "GHOSTTY_CONTROL_PLANE") or
            checkEnvFlag(allocator, "WINDOWS_TERMINAL_CONTROL_PLANE");
    }

    fn checkEnvFlag(allocator: Allocator, name: []const u8) bool {
        const value = std.process.getEnvVarOwned(allocator, name) catch return false;
        defer allocator.free(value);
        return std.mem.eql(u8, value, "1") or
            std.ascii.eqlIgnoreCase(value, "true") or
            std.ascii.eqlIgnoreCase(value, "yes");
    }

    pub fn create(
        allocator: Allocator,
        hwnd: os.HWND,
        callback_ctx: ?*anyopaque,
        capture_state_fn: ?CaptureStateFn,
        capture_tail_fn: ?CaptureTailFn,
        capture_history_fn: ?CaptureHistoryFn,
        list_tab_ids_fn: ?ListTabIdsFn,
    ) !*ControlPlane {
        const self = try allocator.create(ControlPlane);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .hwnd = hwnd,
            .callback_ctx = callback_ctx,
            .capture_state_fn = capture_state_fn,
            .capture_tail_fn = capture_tail_fn,
            .capture_history_fn = capture_history_fn,
            .list_tab_ids_fn = list_tab_ids_fn,
        };
        self.cache.ttl_ns = self.loadCacheTtlNs();
        self.max_pending_inputs = self.loadMaxPendingInputs();
        self.max_inflight_data_requests = self.loadMaxInflightDataRequests();

        // Initialize the Zig-native control plane
        self.initControlPlane() catch |err| {
            log.warn("control plane init failed: {} — control plane disabled", .{err});
            // Not fatal: control plane is simply disabled.
            return self;
        };

        return self;
    }

    fn initControlPlane(self: *ControlPlane) !void {
        const pid = GetCurrentProcessId();
        const session_name = loadSessionName(self.allocator, pid) catch |err| {
            log.warn("failed to load session name: {}", .{err});
            return error.SessionNameFailed;
        };
        defer self.allocator.free(session_name);

        // Keep a copy for window title display
        self.session_name = try self.allocator.dupeZ(u8, session_name);

        // Build the Provider vtable — callbacks bridge to self
        self.provider = .{
            .ctx = @ptrCast(self),
            .captureSnapshot = &provCaptureSnapshot,
            .listTabIds = if (self.list_tab_ids_fn != null) &provListTabIds else null,
            .captureHistory = &provCaptureHistory,
            .sendInput = &provSendInput,
            .ackPoll = &provAckPoll,
            .newTab = &provNewTab,
            .closeTab = &provCloseTab,
            .switchTab = &provSwitchTab,
            .focus = &provFocus,
            .hwnd = &provHwnd,
        };

        // Initialize ControlPlane library
        self.cp = try ControlPlaneLib.init(
            self.allocator,
            session_name,
            "ghostty-winui3",
            "ghostty-winui3",
            &self.provider.?,
        );

        // Start the session file
        try self.cp.?.start();

        // Build pipe name for the pipe server
        const safe_name = try zcp.session.sanitizeSessionName(self.allocator, session_name);
        defer self.allocator.free(safe_name);
        const pipe_name = try std.fmt.allocPrint(
            self.allocator,
            "\\\\.\\pipe\\ghostty-winui3-{s}-{d}",
            .{ safe_name, pid },
        );
        defer self.allocator.free(pipe_name);

        // Initialize and start the pipe server
        self.pipe_server = try PipeServer.init(self.allocator, pipe_name, &pipeHandler, @ptrCast(self));
        try self.pipe_server.?.start();

        log.info("control plane started (zig-native, pipe_prefix=ghostty-winui3, session={s})", .{session_name});
    }

    /// Pipe server handler — called from the pipe server thread.
    fn pipeHandler(request: []const u8, ctx: *anyopaque, allocator: Allocator) []const u8 {
        const self: *ControlPlane = @ptrCast(@alignCast(ctx));
        const req = std.mem.trim(u8, request, " \r\n\t");
        if (std.mem.indexOf(u8, req, "BGTRACE_STATE") != null) {
            const diag = D3D11RenderPass.traceDiagnostics();
            return std.fmt.allocPrint(
                allocator,
                "OK|enabled={d}|bind_counter={d}|sentinel={d}\n",
                .{
                    if (diag.enabled) @as(u8, 1) else @as(u8, 0),
                    diag.bind_counter,
                    if (diag.sentinel_emitted) @as(u8, 1) else @as(u8, 0),
                },
            ) catch return "ERR|oom\n";
        }
        if (std.mem.startsWith(u8, req, "SET_TAB_ACCENT|")) {
            return self.handleSetTabAccent(req, allocator);
        }
        if (std.mem.startsWith(u8, req, "SET_TAB_SLOT|")) {
            return self.handleSetTabSlot(req, allocator);
        }
        if (std.mem.startsWith(u8, req, "SET_TAB_IMAGE|")) {
            return self.handleSetTabImage(req, allocator);
        }
        if (std.mem.startsWith(u8, req, "SET_TAB_LABEL|")) {
            return self.handleSetTabLabel(req, allocator);
        }
        if (std.mem.startsWith(u8, req, "FOCUS_TAB_WEB|") or std.mem.eql(u8, std.mem.trimRight(u8, req, "\r\n"), "FOCUS_TAB_WEB")) {
            return self.handleFocusTabWeb(req, allocator);
        }
        if (std.mem.startsWith(u8, req, "SET_TAB_WEB|")) {
            return self.handleSetTabWeb(req, allocator);
        }
        if (std.mem.startsWith(u8, req, "SET_TAB_SURFACE|")) {
            return self.handleSetTabSurface(req, allocator);
        }
        const cdp_request = std.mem.trimRight(u8, req, "\r\n");
        var cdp_fields = std.mem.splitScalar(u8, cdp_request, '|');
        const cdp_command = cdp_fields.next().?;
        if (std.mem.eql(u8, cdp_command, "WEB_CDP")) return self.handleWebCDP(cdp_request, allocator);
        if (std.mem.eql(u8, cdp_command, "WEB_CDP_RESULT")) return self.handleWebCDPResult(cdp_fields.rest(), allocator);
        if (self.cp) |*cp| {
            return self.handleRequestWith(request, allocator, cp, cpBackend);
        }
        return allocator.dupe(u8, "ERR|not_initialized\n") catch return "ERR|not_initialized\n";
    }

    fn handleRequestWith(
        self: *ControlPlane,
        request: []const u8,
        allocator: Allocator,
        backend_ctx: ?*anyopaque,
        backend_fn: BackendFn,
    ) []const u8 {
        const req = std.mem.trim(u8, request, " \r\n\t");
        const cmd = commandName(req);
        const cacheable = isCacheableCommand(cmd) and
            (self.list_tab_ids_fn == null or
                (!std.mem.eql(u8, cmd, "LIST_TABS") and std.mem.indexOf(u8, req, "|id=") == null));
        if (std.mem.eql(u8, cmd, "CAPABILITIES")) {
            return std.fmt.allocPrint(
                allocator,
                "OK|{s}|CAPABILITIES|transport=polling|reads=STATE,CAPTURE_PANE,TAIL,HISTORY,WAIT_FOR,PANE_PID,CURSOR_POS,PANE_TITLE,LIST_TABS|writes=INPUT,RAW_INPUT,PASTE,SEND_KEYS,ACK_POLL|control=NEW_TAB,CLOSE_TAB,SWITCH_TAB,FOCUS,SET_TAB_ACCENT,SET_TAB_SLOT,SET_TAB_IMAGE,SET_TAB_WEB,SET_TAB_SURFACE,FOCUS_TAB_WEB,SET_TAB_LABEL,WEB_CDP,WEB_CDP_RESULT|features=input_tab_routing,tab_slots,tab_images,tab_web,tab_surfaces,tab_web_focus,tab_labels,tab_web_cdp{s}\n",
                .{ self.session_name orelse "ghostty", if (self.list_tab_ids_fn != null) ",display_tab_ids" else "" },
            ) catch "ERR|oom\n";
        }
        if (isBackpressureCommand(cmd) and self.pendingInputLen() >= self.max_pending_inputs) {
            return allocator.dupe(u8, "ERR|BUSY|input_queue_full\n") catch "ERR|BUSY|input_queue_full\n";
        }
        // #242 circuit breaker: short-circuit during a renderer_locked
        // storm so we don't pile more tryLock attempts on the renderer
        // mutex. Open until is set on the cooldown path below.
        const cb_now_ns: i64 = @intCast(std.time.nanoTimestamp());
        if (cb_now_ns < self.renderer_locked_circuit_open_until_ns.load(.acquire)) {
            return allocator.dupe(u8, "ERR|BUSY|renderer_locked\n") catch "ERR|BUSY|renderer_locked\n";
        }
        if (cacheable) {
            if (self.tryGetCachedResponse(req, allocator)) |cached| {
                return cached;
            }
        } else if (isMutatingCommand(cmd)) {
            self.clearResponseCache();
        }

        var data_lane_token = false;
        if (isDataLaneCommand(cmd)) {
            const prev = self.inflight_data_requests.fetchAdd(1, .acq_rel);
            if (prev >= self.max_inflight_data_requests) {
                _ = self.inflight_data_requests.fetchSub(1, .acq_rel);
                return allocator.dupe(u8, "ERR|BUSY|data_lane_full\n") catch "ERR|BUSY|data_lane_full\n";
            }
            data_lane_token = true;
        }
        defer if (data_lane_token) {
            _ = self.inflight_data_requests.fetchSub(1, .acq_rel);
        };

        const resp = backend_fn(backend_ctx, request, allocator) catch |err| {
            log.warn("handleRequest error: {}", .{err});
            return allocator.dupe(u8, "ERR|internal_error\n") catch return "ERR|internal_error\n";
        };
        if (self.last_provider_timeout.swap(false, .acq_rel)) {
            allocator.free(resp);
            return allocator.dupe(u8, "ERR|TIMEOUT|ui_thread_busy\n") catch return "ERR|TIMEOUT|ui_thread_busy\n";
        }
        // Issue #207 hyp 1: CP read lane tryLock contended on
        // renderer_state.mutex → translate the generic SNAPSHOT_FAILED
        // (which the vendor lib emits when captureSnapshot returns false)
        // into a specific BUSY response so deckpilot can interpret it as
        // "skip this poll, retry later" rather than "session is dead".
        if (self.last_renderer_locked.swap(false, .acq_rel)) {
            allocator.free(resp);
            // Track for #242 circuit breaker. Roll the window each
            // time it expires so a slow trickle of locks does not trip
            // the breaker, but a burst within window_ns will.
            const now_ns: i64 = @intCast(std.time.nanoTimestamp());
            const w_start = self.renderer_locked_window_start_ns.load(.acquire);
            if (w_start == 0 or now_ns - w_start > renderer_locked_circuit_window_ns) {
                self.renderer_locked_window_start_ns.store(now_ns, .release);
                self.renderer_locked_event_count.store(1, .release);
            } else {
                const cnt = self.renderer_locked_event_count.fetchAdd(1, .acq_rel) + 1;
                if (cnt >= renderer_locked_circuit_threshold) {
                    self.renderer_locked_circuit_open_until_ns.store(
                        now_ns + renderer_locked_circuit_open_ns,
                        .release,
                    );
                    log.warn("renderer_locked storm: {d} events in window — circuit open for {d}ms", .{
                        cnt, @divTrunc(renderer_locked_circuit_open_ns, std.time.ns_per_ms),
                    });
                }
            }
            return allocator.dupe(u8, "ERR|BUSY|renderer_locked\n") catch return "ERR|BUSY|renderer_locked\n";
        }
        if (cacheable and !std.mem.startsWith(u8, std.mem.trim(u8, resp, " \r\n\t"), "ERR|")) {
            self.updateCachedResponse(req, resp);
        }
        return resp;
    }

    fn cpBackend(ctx: ?*anyopaque, request: []const u8, allocator: Allocator) ![]const u8 {
        _ = allocator;
        const cp: *ControlPlaneLib = @ptrCast(@alignCast(ctx orelse return error.InvalidContext));
        return cp.handleRequest(request);
    }

    pub fn destroy(self: *ControlPlane) void {
        // Stop the pipe server first
        if (self.pipe_server) |*ps| {
            ps.deinit();
            self.pipe_server = null;
        }

        // Stop and deinit the control plane library
        if (self.cp) |*cp| {
            cp.stop();
            cp.deinit();
            self.cp = null;
        }

        self.clearPendingInputs();
        self.pending_slot_updates.clear(self.allocator);
        for (self.web_cdp_operations) |slot| {
            if (slot) |operation| operation.release(true);
        }
        self.web_cdp_jobs.clear(self.allocator);
        self.pending_label_updates.clear(self.allocator);
        self.clearResponseCache();
        if (self.session_name) |sn| {
            self.allocator.free(sn);
            self.session_name = null;
        }
        log.info("control plane stopped", .{});
        self.allocator.destroy(self);
    }

    fn clearPendingInputs(self: *ControlPlane) void {
        self.pending_inputs_lock.lock();
        defer self.pending_inputs_lock.unlock();

        for (self.pending_inputs.items) |entry| {
            self.allocator.free(entry.from);
            self.allocator.free(entry.text);
        }
        self.pending_inputs.deinit(self.allocator);
        self.pending_inputs = .{};

        self.pending_ime_injects_lock.lock();
        defer self.pending_ime_injects_lock.unlock();
        for (self.pending_ime_injects.items) |text| {
            self.allocator.free(text);
        }
        self.pending_ime_injects.deinit(self.allocator);
        self.pending_ime_injects = .{};
    }

    fn loadCacheTtlNs(self: *ControlPlane) i128 {
        const raw = std.process.getEnvVarOwned(self.allocator, "GHOSTTY_CP_CACHE_MS") catch return 150 * std.time.ns_per_ms;
        defer self.allocator.free(raw);
        const parsed = std.fmt.parseInt(u64, raw, 10) catch return 150 * std.time.ns_per_ms;
        if (parsed == 0) return 0;
        // Hard cap to keep staleness bounded.
        const bounded = @min(parsed, 2000);
        return @as(i128, @intCast(bounded)) * std.time.ns_per_ms;
    }

    fn loadMaxPendingInputs(self: *ControlPlane) usize {
        const raw = std.process.getEnvVarOwned(self.allocator, "GHOSTTY_CP_MAX_PENDING") catch return default_max_pending_inputs;
        defer self.allocator.free(raw);
        const parsed = std.fmt.parseInt(u32, raw, 10) catch return default_max_pending_inputs;
        if (parsed == 0) return default_max_pending_inputs;
        return @as(usize, @intCast(@min(parsed, 4096)));
    }

    fn loadMaxInflightDataRequests(self: *ControlPlane) u32 {
        const raw = std.process.getEnvVarOwned(self.allocator, "GHOSTTY_CP_MAX_INFLIGHT_DATA") catch return default_max_inflight_data_requests;
        defer self.allocator.free(raw);
        const parsed = std.fmt.parseInt(u32, raw, 10) catch return default_max_inflight_data_requests;
        if (parsed == 0) return default_max_inflight_data_requests;
        return @max(@as(u32, 1), @min(parsed, 1024));
    }

    fn clearResponseCache(self: *ControlPlane) void {
        self.cache_lock.lock();
        defer self.cache_lock.unlock();
        self.cache.clear(self.allocator);
    }

    fn tryGetCachedResponse(self: *ControlPlane, req: []const u8, allocator: Allocator) ?[]u8 {
        self.cache_lock.lock();
        defer self.cache_lock.unlock();
        if (self.cache.ttl_ns <= 0) return null;
        const cached_req = self.cache.req orelse return null;
        const cached_resp = self.cache.resp orelse return null;
        if (!std.mem.eql(u8, cached_req, req)) return null;
        const now = std.time.nanoTimestamp();
        if (now - self.cache.ts_ns > self.cache.ttl_ns) return null;
        return allocator.dupe(u8, cached_resp) catch null;
    }

    fn pendingInputLen(self: *ControlPlane) usize {
        self.pending_inputs_lock.lock();
        defer self.pending_inputs_lock.unlock();
        return self.pending_inputs.items.len;
    }

    fn updateCachedResponse(self: *ControlPlane, req: []const u8, resp: []const u8) void {
        const req_copy = self.allocator.dupe(u8, req) catch return;
        errdefer self.allocator.free(req_copy);
        const resp_copy = self.allocator.dupe(u8, resp) catch return;
        self.cache_lock.lock();
        defer self.cache_lock.unlock();
        if (self.cache.req) |old| self.allocator.free(old);
        if (self.cache.resp) |old| self.allocator.free(old);
        self.cache.req = req_copy;
        self.cache.resp = resp_copy;
        self.cache.ts_ns = std.time.nanoTimestamp();
    }

    fn enqueueInput(self: *ControlPlane, from: []const u8, text: []const u8, raw: bool, cmd_id: u32, tab: ?usize) bool {
        const owned_from = self.allocator.dupe(u8, from) catch return false;
        const owned_text = self.allocator.dupe(u8, text) catch {
            self.allocator.free(owned_from);
            return false;
        };

        self.pending_inputs_lock.lock();
        defer self.pending_inputs_lock.unlock();
        if (self.pending_inputs.items.len >= self.max_pending_inputs) {
            self.allocator.free(owned_from);
            self.allocator.free(owned_text);
            return false;
        }
        self.pending_inputs.append(self.allocator, .{
            .from = owned_from,
            .text = owned_text,
            .raw = raw,
            .cmd_id = cmd_id,
            .tab = tab,
        }) catch {
            self.allocator.free(owned_from);
            self.allocator.free(owned_text);
            return false;
        };
        return true;
    }

    /// Write every queued input to its tab's PTY. `router` maps a request's
    /// tab to a core surface: `router.controlInputSurface(?usize)` returns
    /// the surface for that tab index (null = the active tab), or null when
    /// there is no such tab.
    ///
    /// - An input that named a tab which no longer exists is dropped and not
    ///   acknowledged. It is never redirected to another tab: that would
    ///   type one agent's instructions into another's prompt.
    /// - An input for the active tab while there is no active surface (a tab
    ///   is closing or switching) stays queued, ahead of anything queued
    ///   since, and goes out on the next drain — as before tab routing.
    pub fn drainPendingInputs(self: *ControlPlane, router: anytype) void {
        self.pending_inputs_lock.lock();
        var pending = self.pending_inputs;
        self.pending_inputs = .{};
        self.pending_inputs_lock.unlock();
        defer pending.deinit(self.allocator);

        log.info("drainPendingInputs: {} items", .{pending.items.len});

        const termio = @import("../../termio.zig");

        var requeue: std.ArrayListUnmanaged(PendingInput) = .{};
        defer requeue.deinit(self.allocator);

        var max_cmd_id: u32 = 0;
        for (pending.items) |entry| {
            var keep = false;
            defer if (!keep) {
                self.allocator.free(entry.from);
                self.allocator.free(entry.text);
            };

            const surface = router.controlInputSurface(entry.tab) orelse {
                if (entry.tab == null) {
                    if (requeue.append(self.allocator, entry)) |_| {
                        keep = true;
                        log.warn("drainPendingInputs: no active surface; cmd_id={} kept queued", .{entry.cmd_id});
                    } else |_| {
                        log.warn("drainPendingInputs: no active surface and OOM; cmd_id={} dropped", .{entry.cmd_id});
                    }
                } else {
                    log.warn("drainPendingInputs: no surface for tab={?} cmd_id={}; dropped", .{ entry.tab, entry.cmd_id });
                }
                continue;
            };

            // Route ALL CP-originated text through queueIo, never textCallback.
            //
            // textCallback → completeClipboardPaste acquires renderer_state.mutex
            // on the UI thread. Under heavy CP input bursts (deckpilot send-text
            // storms) this serializes every keystroke through the renderer mutex,
            // letting a PTY-busy renderer stall the UI. queueIo hands the bytes
            // to termio's own queue, which drains off-UI.
            //
            // The CP protocol layer (vendor/zig-control-plane) already applies
            // bracketed-paste wrapping for .paste requests before they reach us,
            // so we never need to go through the clipboard-paste path here. Both
            // .input (raw=false) and .raw_input (raw=true) are written verbatim;
            // `entry.raw` is retained only for logging/symmetry. writeReq copies
            // the bytes (small-inline or alloc.dupe), so the `defer free` above
            // cleanly releases our owned buffer without double-free.
            _ = entry.raw;
            const msg = termio.Message.writeReq(self.allocator, entry.text) catch |err| {
                log.warn("failed to create cp write message: {}", .{err});
                continue;
            };
            surface.queueIo(msg, .unlocked);
            if (entry.cmd_id > max_cmd_id) max_cmd_id = entry.cmd_id;
        }

        if (requeue.items.len > 0) {
            self.pending_inputs_lock.lock();
            defer self.pending_inputs_lock.unlock();
            self.pending_inputs.insertSlice(self.allocator, 0, requeue.items) catch {
                log.warn("drainPendingInputs: OOM re-queueing {} input(s); dropped", .{requeue.items.len});
                for (requeue.items) |entry| {
                    self.allocator.free(entry.from);
                    self.allocator.free(entry.text);
                }
            };
        }

        // Update last drained cmd_id for ACK polling
        if (max_cmd_id > 0) {
            self.drained_lock.lock();
            defer self.drained_lock.unlock();
            if (max_cmd_id > self.last_drained_cmd_id) {
                self.last_drained_cmd_id = max_cmd_id;
                log.info("drainPendingInputs: ack cmd_id={}", .{max_cmd_id});
            }
        }

        // #212: stamp the drain timestamp unconditionally (even when the
        // pending list was empty) — a spurious WM_APP_CONTROL_INPUT that
        // finds nothing to drain is still a UI-thread liveness signal.
        recordDrain();
    }

    pub fn drainPendingImeInjects(self: *ControlPlane) ?[]u8 {
        self.pending_ime_injects_lock.lock();
        var pending = self.pending_ime_injects;
        self.pending_ime_injects = .{};
        self.pending_ime_injects_lock.unlock();

        if (pending.items.len == 0) {
            pending.deinit(self.allocator);
            return null;
        }

        var total_len: usize = 0;
        for (pending.items) |text| {
            total_len += text.len;
        }
        const result = self.allocator.alloc(u8, total_len) catch {
            for (pending.items) |text| self.allocator.free(text);
            pending.deinit(self.allocator);
            return null;
        };
        var offset: usize = 0;
        for (pending.items) |text| {
            @memcpy(result[offset..][0..text.len], text);
            offset += text.len;
            self.allocator.free(text);
        }
        pending.deinit(self.allocator);
        return result;
    }

    fn enqueueImeInject(self: *ControlPlane, text: []const u8) void {
        const owned = self.allocator.dupe(u8, text) catch return;
        self.pending_ime_injects_lock.lock();
        defer self.pending_ime_injects_lock.unlock();
        self.pending_ime_injects.append(self.allocator, owned) catch {
            self.allocator.free(owned);
        };
    }

    // ── Provider callbacks ──
    // Called from the pipe server thread. Read callbacks acquire
    // renderer_state.mutex directly (no SendMessageW round-trip).
    // Mutations use PostMessageW to the UI thread (async, no deadlock).

    /// Atomic cmd_id counter for ACK tracking.
    var next_cmd_id: u32 = 1;

    fn provSendInput(ctx: *anyopaque, text: []const u8, raw: bool, tab_index: ?usize) u32 {
        const self: *ControlPlane = @ptrCast(@alignCast(ctx));

        const cmd_id = @atomicRmw(u32, &next_cmd_id, .Add, 1, .monotonic);
        log.info("provSendInput hwnd=0x{x} len={} raw={} tab={?} cmd_id={}", .{ @intFromPtr(self.hwnd), text.len, raw, tab_index, cmd_id });

        // Special prefix "\x1b[TSF:" routes text through the TSF commit path
        const tsf_prefix = "\x1b[TSF:";
        if (text.len > tsf_prefix.len and std.mem.startsWith(u8, text, tsf_prefix)) {
            const payload = text[tsf_prefix.len..];
            self.enqueueImeInject(payload);
            const tsf_result = if (postMessageWarn(self.hwnd, os.WM_APP_TSF_INJECT, 0, 0, "WM_APP_TSF_INJECT")) @as(os.BOOL, 1) else 0;
            log.info("provSendInput PostMessageW(WM_APP_TSF_INJECT) result={}", .{tsf_result});
            return cmd_id;
        }

        if (!self.enqueueInput("zig-cp", text, raw, cmd_id, tab_index)) {
            log.warn("provSendInput dropped input due to full queue (max={})", .{self.max_pending_inputs});
            return cmd_id;
        }
        const result = if (postMessageWarn(self.hwnd, os.WM_APP_CONTROL_INPUT, 0, 0, "WM_APP_CONTROL_INPUT")) @as(os.BOOL, 1) else 0;
        log.info("provSendInput PostMessageW(WM_APP_CONTROL_INPUT) result={}", .{result});
        if (result == 0) {
            return 0;
        }
        // #212: record post timestamp only after a successful PostMessageW.
        // A failed post leaves the prior `pending_posted_at` value in place,
        // which is correct: if an earlier post is still undrained, that
        // pending stall signal must continue to fire.
        recordPendingPost();
        return cmd_id;
    }

    fn provAckPoll(ctx: *anyopaque, cmd_id: u32) bool {
        const self: *ControlPlane = @ptrCast(@alignCast(ctx));
        self.drained_lock.lock();
        defer self.drained_lock.unlock();
        return cmd_id <= self.last_drained_cmd_id;
    }

    fn provListTabIds(ctx: *anyopaque, allocator: Allocator) Allocator.Error![]u64 {
        const self: *ControlPlane = @ptrCast(@alignCast(ctx));
        return self.list_tab_ids_fn.?(self.callback_ctx.?, allocator);
    }

    /// Issue #142: capture all tab state in a single SendMessageW round-trip.
    /// Called from zig-control-plane when captureSnapshot is wired into Provider.
    fn provCaptureSnapshot(ctx: *anyopaque, tab_index: usize, result: *zcp.CombinedSnapshot) bool {
        const self: *ControlPlane = @ptrCast(@alignCast(ctx));
        const callback_ctx = self.callback_ctx orelse return false;
        const capture_fn = self.capture_state_fn orelse return false;
        const capture_tail_fn = self.capture_tail_fn orelse return false;

        // 1. Capture basic state (pwd, etc.)
        var snapshot = (capture_fn(callback_ctx, self.allocator, tab_index) catch |err| {
            // Issue #207 hyp 1: signal renderer-locked so the upper
            // layer overrides SNAPSHOT_FAILED with ERR|BUSY|renderer_locked.
            if (err == error.RendererLocked) {
                self.last_renderer_locked.store(true, .release);
            }
            return false;
        }) orelse return false;
        defer snapshot.deinit(self.allocator);

        result.tab_count = snapshot.tab_count;
        result.active_tab = snapshot.active_tab;
        result.pane_pid = snapshot.pane_pid;
        result.has_selection = snapshot.has_selection;

        if (snapshot.pwd) |pwd| {
            const pwd_len = @min(pwd.len, result.pwd.len);
            @memcpy(result.pwd[0..pwd_len], pwd[0..pwd_len]);
            result.pwd_len = pwd_len;
        } else {
            result.pwd_len = 0;
        }

        if (snapshot.title) |title| {
            const title_len = @min(title.len, result.title.len);
            @memcpy(result.title[0..title_len], title[0..title_len]);
            result.title_len = title_len;
        } else {
            result.title_len = 0;
        }

        // 2. Capture viewport/tail
        const tail = (capture_tail_fn(callback_ctx, self.allocator, tab_index) catch |err| {
            if (err == error.RendererLocked) {
                self.last_renderer_locked.store(true, .release);
            }
            return false;
        }) orelse return false;
        defer self.allocator.free(tail);

        const tail_len = @min(tail.len, result.viewport.len);
        @memcpy(result.viewport[0..tail_len], tail[0..tail_len]);
        result.viewport_len = tail_len;

        return true;
    }

    /// Capture full scrollback history via SendMessageW round-trip.
    /// Same pattern as provCaptureSnapshot but uses capture_history QueryKind.
    fn provCaptureHistory(ctx: *anyopaque, tab_index: usize, result: *zcp.CombinedSnapshot) bool {
        const self: *ControlPlane = @ptrCast(@alignCast(ctx));
        const callback_ctx = self.callback_ctx orelse return false;
        const capture_fn = self.capture_state_fn orelse return false;
        const capture_history_fn = self.capture_history_fn orelse return false;

        // 1. Capture basic state (pwd, etc.)
        var snapshot = (capture_fn(callback_ctx, self.allocator, tab_index) catch |err| {
            if (err == error.RendererLocked) {
                self.last_renderer_locked.store(true, .release);
            }
            return false;
        }) orelse return false;
        defer snapshot.deinit(self.allocator);

        result.tab_count = snapshot.tab_count;
        result.active_tab = snapshot.active_tab;
        result.pane_pid = snapshot.pane_pid;
        result.has_selection = snapshot.has_selection;

        if (snapshot.pwd) |pwd| {
            const pwd_len = @min(pwd.len, result.pwd.len);
            @memcpy(result.pwd[0..pwd_len], pwd[0..pwd_len]);
            result.pwd_len = pwd_len;
        } else {
            result.pwd_len = 0;
        }

        if (snapshot.title) |title| {
            const title_len = @min(title.len, result.title.len);
            @memcpy(result.title[0..title_len], title[0..title_len]);
            result.title_len = title_len;
        } else {
            result.title_len = 0;
        }

        // 2. Capture history
        const history = (capture_history_fn(callback_ctx, self.allocator, tab_index) catch |err| {
            if (err == error.RendererLocked) {
                self.last_renderer_locked.store(true, .release);
            }
            return false;
        }) orelse return false;
        defer self.allocator.free(history);

        const history_len = @min(history.len, result.viewport.len);
        @memcpy(result.viewport[0..history_len], history[0..history_len]);
        result.viewport_len = history_len;

        return true;
    }

    fn provNewTab(ctx: *anyopaque) void {
        const self: *ControlPlane = @ptrCast(@alignCast(ctx));
        _ = postMessageWarn(self.hwnd, os.WM_APP_CONTROL_ACTION, @intFromEnum(Action.new_tab), 0, "WM_APP_CONTROL_ACTION");
    }

    fn provCloseTab(ctx: *anyopaque, index: usize) void {
        const self: *ControlPlane = @ptrCast(@alignCast(ctx));
        _ = postMessageWarn(self.hwnd, os.WM_APP_CONTROL_ACTION, @intFromEnum(Action.close_tab), @bitCast(index), "WM_APP_CONTROL_ACTION");
    }

    fn provSwitchTab(ctx: *anyopaque, index: usize) void {
        const self: *ControlPlane = @ptrCast(@alignCast(ctx));
        _ = postMessageWarn(self.hwnd, os.WM_APP_CONTROL_ACTION, @intFromEnum(Action.switch_tab), @bitCast(index), "WM_APP_CONTROL_ACTION");
    }

    fn provFocus(ctx: *anyopaque) void {
        const self: *ControlPlane = @ptrCast(@alignCast(ctx));
        _ = postMessageWarn(self.hwnd, os.WM_APP_CONTROL_ACTION, @intFromEnum(Action.focus_window), 0, "WM_APP_CONTROL_ACTION");
    }

    /// Handle `SET_TAB_ACCENT|<tab_selector>|<color>` where `<tab_selector>` is a
    /// 0-based index or `id=t_NNN` and `<color>` is a preset name, `#RRGGBB`, or `clear`.
    fn handleSetTabAccent(self: *ControlPlane, req: []const u8, allocator: Allocator) []const u8 {
        var it = std.mem.splitScalar(u8, req, '|');
        _ = it.next(); // "SET_TAB_ACCENT"
        const tab_sel = it.next() orelse return allocator.dupe(u8, "ERR|usage: SET_TAB_ACCENT|<tab>|<color>\n") catch return "ERR|oom\n";
        const color_str = it.next() orelse return allocator.dupe(u8, "ERR|usage: SET_TAB_ACCENT|<tab>|<color>\n") catch return "ERR|oom\n";

        const tab_idx: usize = blk: {
            if (std.mem.startsWith(u8, tab_sel, "id=")) {
                const id_val = tab_sel[3..];
                const raw_num = if (std.mem.startsWith(u8, id_val, "t_")) id_val[2..] else id_val;
                const want_id = std.fmt.parseInt(u64, raw_num, 10) catch
                    return allocator.dupe(u8, "ERR|invalid_tab_id\n") catch return "ERR|oom\n";
                const list_fn = self.list_tab_ids_fn orelse
                    return allocator.dupe(u8, "ERR|tab_ids_unavailable\n") catch return "ERR|oom\n";
                const cb_ctx = self.callback_ctx orelse
                    return allocator.dupe(u8, "ERR|not_initialized\n") catch return "ERR|oom\n";
                const ids = list_fn(cb_ctx, allocator) catch
                    return allocator.dupe(u8, "ERR|oom\n") catch return "ERR|oom\n";
                defer allocator.free(ids);
                for (ids, 0..) |tid, idx| {
                    if (tid == want_id) break :blk idx;
                }
                return allocator.dupe(u8, "ERR|tab_not_found\n") catch return "ERR|oom\n";
            }
            break :blk std.fmt.parseInt(usize, tab_sel, 10) catch
                return allocator.dupe(u8, "ERR|invalid_tab_index\n") catch return "ERR|oom\n";
        };

        const argb = parseAccentColor(color_str) orelse
            return allocator.dupe(u8, "ERR|invalid_color\n") catch return "ERR|oom\n";

        // Pack (tab_idx << 32) | argb into lparam (zero heap alloc across threads).
        const packed_param: usize = (@as(usize, tab_idx & 0xFFFF_FFFF) << 32) | @as(usize, argb);
        _ = postMessageWarn(self.hwnd, os.WM_APP_CONTROL_ACTION, @intFromEnum(Action.set_tab_accent), @bitCast(packed_param), "WM_APP_CONTROL_ACTION");
        return std.fmt.allocPrint(allocator, "OK|tab={d}|argb=0x{x:0>8}\n", .{ tab_idx, argb }) catch return "ERR|oom\n";
    }

    /// Handle `SET_TAB_SLOT|<tab>|<edge>|<size>|<b64_xaml|clear>`.
    /// Validates and decodes XAML on the pipe thread, coalesces by `(tab_id, edge)`,
    /// and posts `WM_APP_CONTROL_ACTION(drain_tab_slots)` to the UI STA thread.
    fn handleSetTabSlot(self: *ControlPlane, req: []const u8, allocator: Allocator) []const u8 {
        var parsed = tab_slot.parseRequest(self.allocator, req) catch |err| {
            return allocator.dupe(u8, tab_slot.errorWireMessage(err)) catch return "ERR|oom\n";
        };
        errdefer parsed.deinit(self.allocator);

        const tab_id: u64 = self.resolveTabId(parsed.tab_selector, allocator) catch |err| {
            parsed.deinit(self.allocator);
            const msg: []const u8 = switch (err) {
                error.InvalidTabId => "ERR|invalid_tab_id\n",
                error.InvalidTabIndex => "ERR|invalid_tab_index\n",
                error.TabIdsUnavailable => "ERR|tab_ids_unavailable\n",
                error.NotInitialized => "ERR|not_initialized\n",
                error.TabNotFound => "ERR|tab_not_found\n",
                error.OutOfMemory => "ERR|oom\n",
            };
            return allocator.dupe(u8, msg) catch return "ERR|oom\n";
        };

        const byte_len: usize = if (parsed.xaml_utf8) |x| x.len else 0;
        const payload: tab_slot.Payload = if (parsed.xaml_utf8) |x| .{ .xaml = x } else .clear;
        self.pending_slot_updates.upsert(
            self.allocator,
            tab_id,
            parsed.edge,
            parsed.size,
            payload,
        ) catch |err| {
            parsed.deinit(self.allocator);
            return allocator.dupe(u8, tab_slot.errorWireMessage(err)) catch return "ERR|oom\n";
        };
        parsed.xaml_utf8 = null; // Ownership transferred to pending_slot_updates.

        _ = postMessageWarn(
            self.hwnd,
            os.WM_APP_CONTROL_ACTION,
            @intFromEnum(Action.drain_tab_slots),
            0,
            "WM_APP_CONTROL_ACTION",
        );
        return std.fmt.allocPrint(
            allocator,
            "OK|tab_id=t_{d:0>3}|edge={s}|bytes={d}\n",
            .{ tab_id, parsed.edge.name(), byte_len },
        ) catch return "ERR|oom\n";
    }

    /// Handle `SET_TAB_IMAGE|<tab>|<edge>|<size>|<path_b64|clear>[|<caption_b64>]`.
    /// Validates the local image path and file existence on the pipe thread without
    /// weakening `SET_TAB_SLOT` XAML checks, then queues the update for the UI STA thread.
    fn handleSetTabImage(self: *ControlPlane, req: []const u8, allocator: Allocator) []const u8 {
        var parsed = tab_slot.parseImageRequest(self.allocator, req) catch |err| {
            return allocator.dupe(u8, tab_slot.errorWireMessage(err)) catch return "ERR|oom\n";
        };
        errdefer parsed.deinit(self.allocator);

        if (parsed.image) |img| {
            tab_slot.checkLocalImageFilesExist(img.paths_utf8) catch |err| {
                parsed.deinit(self.allocator);
                return allocator.dupe(u8, tab_slot.errorWireMessage(err)) catch return "ERR|oom\n";
            };
        }

        const tab_id: u64 = self.resolveTabId(parsed.tab_selector, allocator) catch |err| {
            parsed.deinit(self.allocator);
            const msg: []const u8 = switch (err) {
                error.InvalidTabId => "ERR|invalid_tab_id\n",
                error.InvalidTabIndex => "ERR|invalid_tab_index\n",
                error.TabIdsUnavailable => "ERR|tab_ids_unavailable\n",
                error.NotInitialized => "ERR|not_initialized\n",
                error.TabNotFound => "ERR|tab_not_found\n",
                error.OutOfMemory => "ERR|oom\n",
            };
            return allocator.dupe(u8, msg) catch return "ERR|oom\n";
        };

        const page_count: usize = if (parsed.image) |img| img.paths_utf8.len else 0;
        const payload: tab_slot.Payload = if (parsed.image) |img| .{ .image = img } else .clear;
        const kind_name = payload.kindName();
        self.pending_slot_updates.upsert(
            self.allocator,
            tab_id,
            parsed.edge,
            parsed.size,
            payload,
        ) catch |err| {
            parsed.deinit(self.allocator);
            return allocator.dupe(u8, tab_slot.errorWireMessage(err)) catch return "ERR|oom\n";
        };
        parsed.image = null; // Ownership transferred to pending_slot_updates.

        _ = postMessageWarn(
            self.hwnd,
            os.WM_APP_CONTROL_ACTION,
            @intFromEnum(Action.drain_tab_slots),
            0,
            "WM_APP_CONTROL_ACTION",
        );
        if (page_count > 1) {
            return std.fmt.allocPrint(
                allocator,
                "OK|tab_id=t_{d:0>3}|edge={s}|kind={s}|pages={d}\n",
                .{ tab_id, parsed.edge.name(), kind_name, page_count },
            ) catch return "ERR|oom\n";
        }
        return std.fmt.allocPrint(
            allocator,
            "OK|tab_id=t_{d:0>3}|edge={s}|kind={s}\n",
            .{ tab_id, parsed.edge.name(), kind_name },
        ) catch return "ERR|oom\n";
    }

    /// Handle `SET_TAB_WEB|<tab>|<edge>|<size>|<url_b64|clear>[|<caption_b64>]`.
    /// Validates the http/https URL on the pipe thread, then queues the update
    /// for the UI STA thread exactly like `SET_TAB_IMAGE`.
    /// `FOCUS_TAB_WEB|<tab>|<right|bottom|terminal>`: hand the keyboard to a
    /// web preview (or back to the terminal) on the UI thread.
    fn handleFocusTabWeb(self: *ControlPlane, req: []const u8, allocator: Allocator) []const u8 {
        const parsed = tab_slot.parseFocusRequest(req) catch |err| {
            return allocator.dupe(u8, tab_slot.errorWireMessage(err)) catch return "ERR|oom\n";
        };
        const tab_id: u64 = self.resolveTabId(parsed.tab_selector, allocator) catch |err| {
            const msg: []const u8 = switch (err) {
                error.InvalidTabId => "ERR|invalid_tab_id\n",
                error.InvalidTabIndex => "ERR|invalid_tab_index\n",
                error.TabIdsUnavailable => "ERR|tab_ids_unavailable\n",
                error.NotInitialized => "ERR|not_initialized\n",
                error.TabNotFound => "ERR|tab_not_found\n",
                error.OutOfMemory => "ERR|oom\n",
            };
            return allocator.dupe(u8, msg) catch return "ERR|oom\n";
        };
        _ = postMessageWarn(
            self.hwnd,
            os.WM_APP_CONTROL_ACTION,
            @intFromEnum(Action.focus_tab_web),
            @bitCast(tab_slot.packFocusParam(tab_id, parsed.target)),
            "WM_APP_CONTROL_ACTION",
        );
        return std.fmt.allocPrint(allocator, "OK|tab_id=t_{d:0>3}|focus={s}\n", .{ tab_id, @tagName(parsed.target) }) catch "ERR|oom\n";
    }

    fn handleWebCDP(self: *ControlPlane, req: []const u8, allocator: Allocator) []const u8 {
        const parsed = web_cdp.parse(self.allocator, req) catch |err| {
            log.info("WEB_CDP method=unavailable tab=unresolved origin=unresolved job=none err={s}", .{@errorName(err)});
            return cdpError(allocator, @errorName(err));
        };
        const tab = self.resolveTabId(parsed.tab, allocator) catch |err| {
            self.allocator.free(parsed.params);
            log.info("WEB_CDP method={s} tab=unresolved origin=unresolved job=none err={s}", .{ @tagName(parsed.method), @errorName(err) });
            return cdpError(allocator, @errorName(err));
        };
        const id = self.web_cdp_jobs.submit(self.allocator, std.time.milliTimestamp(), tab, parsed) catch |err| {
            self.allocator.free(parsed.params);
            log.info("WEB_CDP method={s} tab={d} origin=unresolved job=none err={s}", .{ @tagName(parsed.method), tab, @errorName(err) });
            return cdpError(allocator, @errorName(err));
        };
        const response = std.fmt.allocPrint(allocator, "OK|job={d}\n", .{id}) catch {
            self.web_cdp_jobs.discard(self.allocator, id);
            log.info("WEB_CDP method={s} tab={d} origin=unresolved job={d} err=oom", .{ @tagName(parsed.method), tab, id });
            return cdpError(allocator, "oom");
        };
        if (!postMessageWarn(self.hwnd, os.WM_APP_CONTROL_ACTION, @intFromEnum(Action.web_cdp), @bitCast(id), "WM_APP_CONTROL_ACTION")) {
            allocator.free(response);
            self.web_cdp_jobs.discard(self.allocator, id);
            log.info("WEB_CDP method={s} tab={d} origin=unresolved job={d} err=cdp_queue_failed", .{ @tagName(parsed.method), tab, id });
            return cdpError(allocator, "cdp_queue_failed");
        }
        log.info("WEB_CDP method={s} tab={d} origin=unresolved job={d} ok=queued", .{ @tagName(parsed.method), tab, id });
        return response;
    }

    fn cdpError(allocator: Allocator, reason: []const u8) []const u8 {
        return std.fmt.allocPrint(allocator, "ERR|{s}\n", .{reason}) catch "ERR|oom\n";
    }

    fn handleWebCDPResult(self: *ControlPlane, job: []const u8, allocator: Allocator) []const u8 {
        if (job.len == 0) return cdpError(allocator, "cdp_invalid_job");
        for (job) |byte| {
            if (!std.ascii.isDigit(byte)) return cdpError(allocator, "cdp_invalid_job");
        }
        const id = std.fmt.parseInt(usize, job, 10) catch return cdpError(allocator, "cdp_invalid_job");
        switch (self.web_cdp_jobs.poll(self.allocator, id, std.time.milliTimestamp())) {
            .missing => return cdpError(allocator, "cdp_job_not_found"),
            .pending => return allocator.dupe(u8, "PENDING\n") catch return "ERR|oom\n",
            .done => |result| switch (result) {
                .err => |reason| return cdpError(allocator, reason),
                .hresult => |hr| return std.fmt.allocPrint(allocator, "ERR|cdp_hresult_0x{x:0>8}\n", .{@as(u32, @bitCast(hr))}) catch "ERR|oom\n",
                .ok => |json| {
                    defer self.allocator.free(json);
                    const encoder = std.base64.standard.Encoder;
                    const response = allocator.alloc(u8, 4 + encoder.calcSize(json.len)) catch return cdpError(allocator, "oom");
                    @memcpy(response[0..3], "OK|");
                    _ = encoder.encode(response[3 .. response.len - 1], json);
                    response[response.len - 1] = '\n';
                    return response;
                },
            },
        }
    }

    pub fn finishWebCDP(self: *ControlPlane, id: usize, work: web_cdp.Work, host: []const u8, result: web_cdp.Result) void {
        web_cdp.audit(work.tab, work.method, id, host, result);
        self.web_cdp_jobs.finish(self.allocator, id, std.time.milliTimestamp(), result);
    }

    pub fn startWebCDP(self: *ControlPlane, id: usize, work: web_cdp.Work, view: *web_cdp_winrt.IWebView2) void {
        const slot = for (&self.web_cdp_operations) |*entry| {
            if (entry.* == null) break entry;
        } else {
            self.finishWebCDP(id, work, "unresolved", .{ .err = "cdp_jobs_full" });
            return;
        };
        var host: []const u8 = "unresolved";
        switch (web_cdp_winrt.start(view, self.allocator, id, work, &host)) {
            .active => |operation| slot.* = operation,
            .failed => |result| self.finishWebCDP(id, work, host, result),
        }
    }

    pub fn pollWebCDP(self: *ControlPlane) void {
        const now = std.time.milliTimestamp();
        for (&self.web_cdp_operations) |*slot| {
            const operation = slot.* orelse continue;
            const expired = now >= operation.deadline;
            const result: web_cdp.Result = if (expired) .{ .err = "cdp_expired" } else operation.poll(self.allocator) orelse continue;
            slot.* = null;
            web_cdp.audit(operation.tab, operation.method, operation.id, operation.host, result);
            self.web_cdp_jobs.finish(self.allocator, operation.id, now, result);
            operation.release(expired);
        }
        self.web_cdp_jobs.sweep(self.allocator, now);
    }

    fn handleSetTabWeb(self: *ControlPlane, req: []const u8, allocator: Allocator) []const u8 {
        var parsed = tab_slot.parseWebRequest(self.allocator, req) catch |err| {
            return allocator.dupe(u8, tab_slot.errorWireMessage(err)) catch return "ERR|oom\n";
        };

        // Without a WebView2 Runtime the control would stay blank forever;
        // refuse the web preview instead and leave the rest of Ghostty alone.
        if (parsed.web != null and !tab_slot.webView2RuntimeAvailable()) {
            parsed.deinit(self.allocator);
            return allocator.dupe(u8, tab_slot.errorWireMessage(error.WebView2RuntimeMissing)) catch return "ERR|oom\n";
        }

        const tab_id: u64 = self.resolveTabId(parsed.tab_selector, allocator) catch |err| {
            parsed.deinit(self.allocator);
            const msg: []const u8 = switch (err) {
                error.InvalidTabId => "ERR|invalid_tab_id\n",
                error.InvalidTabIndex => "ERR|invalid_tab_index\n",
                error.TabIdsUnavailable => "ERR|tab_ids_unavailable\n",
                error.NotInitialized => "ERR|not_initialized\n",
                error.TabNotFound => "ERR|tab_not_found\n",
                error.OutOfMemory => "ERR|oom\n",
            };
            return allocator.dupe(u8, msg) catch return "ERR|oom\n";
        };

        const payload: tab_slot.Payload = if (parsed.web) |w| .{ .web = w } else .clear;
        const kind_name = payload.kindName();
        self.pending_slot_updates.upsert(
            self.allocator,
            tab_id,
            parsed.edge,
            parsed.size,
            payload,
        ) catch |err| {
            parsed.deinit(self.allocator);
            return allocator.dupe(u8, tab_slot.errorWireMessage(err)) catch return "ERR|oom\n";
        };
        parsed.web = null; // Ownership transferred to pending_slot_updates.

        _ = postMessageWarn(
            self.hwnd,
            os.WM_APP_CONTROL_ACTION,
            @intFromEnum(Action.drain_tab_slots),
            0,
            "WM_APP_CONTROL_ACTION",
        );
        return std.fmt.allocPrint(
            allocator,
            "OK|tab_id=t_{d:0>3}|edge={s}|kind={s}\n",
            .{ tab_id, parsed.edge.name(), kind_name },
        ) catch return "ERR|oom\n";
    }

    /// Handle `SET_TAB_SURFACE|<tab>|<edge>|<size>|<pid>|<handle_hex>[|<caption_b64>]`.
    /// Duplicates the sender's DirectComposition surface handle synchronously on the
    /// pipe thread so the caller can close its handle once OK is returned, queues
    /// the update, and posts `WM_APP_CONTROL_ACTION(drain_tab_slots)`.
    fn handleSetTabSurface(self: *ControlPlane, req: []const u8, allocator: Allocator) []const u8 {
        var parsed = tab_slot.parseSurfaceRequest(self.allocator, req) catch |err| {
            return allocator.dupe(u8, tab_slot.errorWireMessage(err)) catch return "ERR|oom\n";
        };
        errdefer parsed.deinit(self.allocator);

        const tab_id: u64 = self.resolveTabId(parsed.tab_selector, allocator) catch |err| {
            parsed.deinit(self.allocator);
            const msg: []const u8 = switch (err) {
                error.InvalidTabId => "ERR|invalid_tab_id\n",
                error.InvalidTabIndex => "ERR|invalid_tab_index\n",
                error.TabIdsUnavailable => "ERR|tab_ids_unavailable\n",
                error.NotInitialized => "ERR|not_initialized\n",
                error.TabNotFound => "ERR|tab_not_found\n",
                error.OutOfMemory => "ERR|oom\n",
            };
            return allocator.dupe(u8, msg) catch return "ERR|oom\n";
        };

        var payload: tab_slot.Payload = if (parsed.surface) |*s| blk: {
            const dup_handle = tab_slot.duplicateSurfaceHandle(s.pid, s.remote_handle) catch |err| {
                parsed.deinit(self.allocator);
                return allocator.dupe(u8, tab_slot.errorWireMessage(err)) catch return "ERR|oom\n";
            };
            const cap = s.caption_utf8;
            s.caption_utf8 = null;
            break :blk .{ .surface = .{
                .handle = dup_handle,
                .pid = s.pid,
                .caption_utf8 = cap,
            } };
        } else .clear;
        parsed.surface = null;

        const kind_name = payload.kindName();
        self.pending_slot_updates.upsert(
            self.allocator,
            tab_id,
            parsed.edge,
            parsed.size,
            payload,
        ) catch |err| {
            payload.deinit(self.allocator);
            return allocator.dupe(u8, tab_slot.errorWireMessage(err)) catch return "ERR|oom\n";
        };

        _ = postMessageWarn(
            self.hwnd,
            os.WM_APP_CONTROL_ACTION,
            @intFromEnum(Action.drain_tab_slots),
            0,
            "WM_APP_CONTROL_ACTION",
        );
        return std.fmt.allocPrint(
            allocator,
            "OK|tab_id=t_{d:0>3}|edge={s}|kind={s}\n",
            .{ tab_id, parsed.edge.name(), kind_name },
        ) catch return "ERR|oom\n";
    }

    /// Handle `SET_TAB_LABEL|<tab>|<label_b64|clear>`.
    /// Pins a short tab header label that OSC 0/2 title updates cannot overwrite
    /// until `clear` is sent.
    fn handleSetTabLabel(self: *ControlPlane, req: []const u8, allocator: Allocator) []const u8 {
        var parsed = tab_slot.parseLabelRequest(self.allocator, req) catch |err| {
            return allocator.dupe(u8, tab_slot.errorWireMessage(err)) catch return "ERR|oom\n";
        };
        errdefer parsed.deinit(self.allocator);

        const tab_id: u64 = self.resolveTabId(parsed.tab_selector, allocator) catch |err| {
            parsed.deinit(self.allocator);
            const msg: []const u8 = switch (err) {
                error.InvalidTabId => "ERR|invalid_tab_id\n",
                error.InvalidTabIndex => "ERR|invalid_tab_index\n",
                error.TabIdsUnavailable => "ERR|tab_ids_unavailable\n",
                error.NotInitialized => "ERR|not_initialized\n",
                error.TabNotFound => "ERR|tab_not_found\n",
                error.OutOfMemory => "ERR|oom\n",
            };
            return allocator.dupe(u8, msg) catch return "ERR|oom\n";
        };

        const mode_str: []const u8 = if (parsed.label_utf8 != null) "set" else "clear";
        self.pending_label_updates.upsert(self.allocator, tab_id, parsed.label_utf8) catch |err| {
            parsed.deinit(self.allocator);
            return allocator.dupe(u8, tab_slot.errorWireMessage(err)) catch return "ERR|oom\n";
        };
        parsed.label_utf8 = null; // Ownership transferred to pending_label_updates.

        _ = postMessageWarn(
            self.hwnd,
            os.WM_APP_CONTROL_ACTION,
            @intFromEnum(Action.drain_tab_labels),
            0,
            "WM_APP_CONTROL_ACTION",
        );
        return std.fmt.allocPrint(
            allocator,
            "OK|tab_id=t_{d:0>3}|label={s}\n",
            .{ tab_id, mode_str },
        ) catch return "ERR|oom\n";
    }

    /// Take all queued tab label updates for UI-thread application.
    pub fn drainPendingLabelUpdates(self: *ControlPlane) std.ArrayListUnmanaged(tab_slot.PendingLabelUpdate) {
        return self.pending_label_updates.drainTake();
    }

    fn resolveTabId(
        self: *ControlPlane,
        tab_sel: []const u8,
        allocator: Allocator,
    ) error{ InvalidTabId, InvalidTabIndex, TabIdsUnavailable, NotInitialized, TabNotFound, OutOfMemory }!u64 {
        const list_fn = self.list_tab_ids_fn orelse return error.TabIdsUnavailable;
        const cb_ctx = self.callback_ctx orelse return error.NotInitialized;
        const ids = try list_fn(cb_ctx, allocator);
        defer allocator.free(ids);

        if (std.mem.startsWith(u8, tab_sel, "id=")) {
            const id_val = tab_sel[3..];
            const raw_num = if (std.mem.startsWith(u8, id_val, "t_")) id_val[2..] else id_val;
            const want_id = std.fmt.parseInt(u64, raw_num, 10) catch return error.InvalidTabId;
            for (ids) |tid| {
                if (tid == want_id) return tid;
            }
            return error.TabNotFound;
        }
        const idx = std.fmt.parseInt(usize, tab_sel, 10) catch return error.InvalidTabIndex;
        if (idx >= ids.len) return error.TabNotFound;
        return ids[idx];
    }

    /// Take all queued slot updates for UI-thread application.
    pub fn drainPendingSlotUpdates(self: *ControlPlane) std.ArrayListUnmanaged(tab_slot.PendingUpdate) {
        return self.pending_slot_updates.drainTake();
    }

    fn parseAccentColor(raw: []const u8) ?u32 {
        const s = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(s, "clear") or std.ascii.eqlIgnoreCase(s, "none") or std.ascii.eqlIgnoreCase(s, "off")) {
            return 0;
        }
        if (std.ascii.eqlIgnoreCase(s, "green") or std.ascii.eqlIgnoreCase(s, "emerald")) return 0xFF10B981;
        if (std.ascii.eqlIgnoreCase(s, "amber") or std.ascii.eqlIgnoreCase(s, "orange")) return 0xFFF59E0B;
        if (std.ascii.eqlIgnoreCase(s, "blue") or std.ascii.eqlIgnoreCase(s, "cyan")) return 0xFF3B82F6;
        if (std.ascii.eqlIgnoreCase(s, "purple") or std.ascii.eqlIgnoreCase(s, "violet")) return 0xFFA855F7;
        if (std.ascii.eqlIgnoreCase(s, "red") or std.ascii.eqlIgnoreCase(s, "rose")) return 0xFFEF4444;
        if (std.ascii.eqlIgnoreCase(s, "teal")) return 0xFF14B8A6;
        if (s.len == 7 and s[0] == '#') {
            const rgb = std.fmt.parseInt(u32, s[1..], 16) catch return null;
            return 0xFF000000 | rgb;
        }
        return null;
    }

    fn provHwnd(ctx: *anyopaque) usize {
        const self: *ControlPlane = @ptrCast(@alignCast(ctx));
        return @intFromPtr(self.hwnd);
    }

    // Push notification API removed — event threads deleted in zig-control-plane.
    // Agent-deck polls TAIL/STATE directly; push events are unused.
    pub fn notifyStatus(self: *ControlPlane, status: []const u8) void {
        _ = self;
        _ = status;
    }
};

fn commandName(req: []const u8) []const u8 {
    const ws = std.mem.indexOfAny(u8, req, " \t\r\n") orelse req.len;
    const pipe = std.mem.indexOfScalar(u8, req, '|') orelse req.len;
    return req[0..@min(ws, pipe)];
}

fn isCacheableCommand(cmd: []const u8) bool {
    return std.mem.eql(u8, cmd, "STATE") or
        std.mem.eql(u8, cmd, "TAIL") or
        std.mem.eql(u8, cmd, "HISTORY") or
        std.mem.eql(u8, cmd, "LIST_TABS");
}

fn isMutatingCommand(cmd: []const u8) bool {
    return std.mem.eql(u8, cmd, "INPUT") or
        std.mem.eql(u8, cmd, "RAW_INPUT") or
        std.mem.eql(u8, cmd, "PASTE") or
        std.mem.eql(u8, cmd, "NEW_TAB") or
        std.mem.eql(u8, cmd, "CLOSE_TAB") or
        std.mem.eql(u8, cmd, "SWITCH_TAB") or
        std.mem.eql(u8, cmd, "FOCUS");
}

fn isBackpressureCommand(cmd: []const u8) bool {
    return std.mem.eql(u8, cmd, "INPUT") or
        std.mem.eql(u8, cmd, "RAW_INPUT") or
        std.mem.eql(u8, cmd, "PASTE");
}

fn isDataLaneCommand(cmd: []const u8) bool {
    return std.mem.eql(u8, cmd, "STATE") or
        std.mem.eql(u8, cmd, "TAIL") or
        std.mem.eql(u8, cmd, "HISTORY") or
        std.mem.eql(u8, cmd, "LIST_TABS");
}

fn loadSessionName(allocator: Allocator, pid: u32) ![]u8 {
    const env_name = std.process.getEnvVarOwned(allocator, "GHOSTTY_SESSION_NAME") catch null;
    if (env_name) |value| {
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        if (trimmed.len == 0) {
            allocator.free(value);
        } else if (trimmed.ptr == value.ptr and trimmed.len == value.len) {
            return value;
        } else {
            const duped = try allocator.dupe(u8, trimmed);
            allocator.free(value);
            return duped;
        }
    }
    return std.fmt.allocPrint(allocator, "ghostty-{d}", .{pid});
}

// ═══════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════

test "commandName parses up to delimiter" {
    try std.testing.expectEqualStrings("STATE", commandName("STATE"));
    try std.testing.expectEqualStrings("TAIL", commandName("TAIL|1"));
    try std.testing.expectEqualStrings("LIST_TABS", commandName("LIST_TABS \r\n"));
}

test "isCacheableCommand classification" {
    try std.testing.expect(isCacheableCommand("STATE"));
    try std.testing.expect(isCacheableCommand("TAIL"));
    try std.testing.expect(isCacheableCommand("HISTORY"));
    try std.testing.expect(isCacheableCommand("LIST_TABS"));
    try std.testing.expect(!isCacheableCommand("INPUT"));
    try std.testing.expect(!isCacheableCommand("RAW_INPUT"));
}

test "isMutatingCommand classification" {
    try std.testing.expect(isMutatingCommand("INPUT"));
    try std.testing.expect(isMutatingCommand("RAW_INPUT"));
    try std.testing.expect(isMutatingCommand("PASTE"));
    try std.testing.expect(isMutatingCommand("NEW_TAB"));
    try std.testing.expect(isMutatingCommand("CLOSE_TAB"));
    try std.testing.expect(isMutatingCommand("SWITCH_TAB"));
    try std.testing.expect(isMutatingCommand("FOCUS"));
    try std.testing.expect(!isMutatingCommand("PING"));
    try std.testing.expect(!isMutatingCommand("STATE"));
    try std.testing.expect(!isMutatingCommand("TAIL"));
}

test "isBackpressureCommand classification" {
    try std.testing.expect(isBackpressureCommand("INPUT"));
    try std.testing.expect(isBackpressureCommand("RAW_INPUT"));
    try std.testing.expect(isBackpressureCommand("PASTE"));
    try std.testing.expect(!isBackpressureCommand("TAIL"));
    try std.testing.expect(!isBackpressureCommand("STATE"));
}

test "isDataLaneCommand classification" {
    try std.testing.expect(isDataLaneCommand("STATE"));
    try std.testing.expect(isDataLaneCommand("TAIL"));
    try std.testing.expect(isDataLaneCommand("HISTORY"));
    try std.testing.expect(isDataLaneCommand("LIST_TABS"));
    try std.testing.expect(!isDataLaneCommand("PING"));
    try std.testing.expect(!isDataLaneCommand("INPUT"));
}

test "ResponseCache clear keeps ttl" {
    var cache = ResponseCache{
        .req = try std.testing.allocator.dupe(u8, "TAIL|x|40"),
        .resp = try std.testing.allocator.dupe(u8, "OK|cached"),
        .ts_ns = 123,
        .ttl_ns = 777,
    };
    defer cache.clear(std.testing.allocator);
    cache.clear(std.testing.allocator);
    try std.testing.expect(cache.req == null);
    try std.testing.expect(cache.resp == null);
    try std.testing.expectEqual(@as(i128, 0), cache.ts_ns);
    try std.testing.expectEqual(@as(i128, 777), cache.ttl_ns);
}

// ── Test fixtures (file-private) ──
//
// Sentinel hwnd for unit tests. Non-null so that any code path that does
// `if (hwnd) |h| ...` does not silently skip in tests, but **must never be
// dereferenced**: `@ptrFromInt(1)` is not a valid HWND, so calling any Win32
// API on it (PostMessageW, SendMessageW, IsWindow, etc.) is undefined
// behavior in production and either AV or silent OS-level failure under
// test. The current `handleRequestWith` code path tested below never
// dereferences `self.hwnd`; that invariant is pinned by the test
// "control_plane test fixture: hwnd sentinel non-deref tripwire" further down.
//
// If you need a test that exercises a hwnd-dereferencing path (provSendInput,
// provNewTab, provCloseTab, provSwitchTab, provFocus, or any postMessageWarn
// caller), do NOT use this sentinel — stand up a real message-only window
// via CreateWindowExW(HWND_MESSAGE, ...) instead.
const TEST_HWND_SENTINEL: os.HWND = @ptrFromInt(1);

/// Build a minimal `ControlPlane` value suitable for `handleRequestWith`-style
/// unit tests. Caller is responsible for `defer cp.cache.clear(allocator)`
/// (and `defer cp.clearPendingInputs()` if they call `enqueueInput`).
fn testCp(allocator: Allocator) ControlPlane {
    return .{
        .allocator = allocator,
        .hwnd = TEST_HWND_SENTINEL,
    };
}

const TestBackendCtx = struct {
    calls: usize = 0,
};

fn testBackend(ctx: ?*anyopaque, request: []const u8, allocator: Allocator) ![]const u8 {
    const tb: *TestBackendCtx = @ptrCast(@alignCast(ctx orelse return error.InvalidContext));
    tb.calls += 1;
    return try std.fmt.allocPrint(allocator, "OK|calls={d}|req={s}", .{ tb.calls, request });
}

fn contractBackend(_: ?*anyopaque, request: []const u8, allocator: Allocator) ![]const u8 {
    const cmd = commandName(std.mem.trim(u8, request, " \r\n\t"));
    if (std.mem.eql(u8, cmd, "PING")) return try allocator.dupe(u8, "OK|PONG\n");
    if (std.mem.eql(u8, cmd, "STATE")) return try allocator.dupe(u8, "OK|state\n");
    if (std.mem.eql(u8, cmd, "TAIL")) return try allocator.dupe(u8, "OK|tail\n");
    if (std.mem.eql(u8, cmd, "INPUT")) return try allocator.dupe(u8, "OK|input\n");
    if (std.mem.eql(u8, cmd, "ACK_POLL")) return try allocator.dupe(u8, "OK|ack\n");
    return try std.fmt.allocPrint(allocator, "ERR|UNSUPPORTED|{s}\n", .{cmd});
}

test "handleRequestWith caches read commands and invalidates on mutating command" {
    var cp = testCp(std.testing.allocator);
    cp.cache.ttl_ns = 5 * std.time.ns_per_s;
    defer cp.cache.clear(std.testing.allocator);

    var tb = TestBackendCtx{};

    const r1 = cp.handleRequestWith("TAIL|test-client|20", std.testing.allocator, &tb, testBackend);
    defer std.testing.allocator.free(r1);
    try std.testing.expectEqual(@as(usize, 1), tb.calls);

    const r2 = cp.handleRequestWith("TAIL|test-client|20", std.testing.allocator, &tb, testBackend);
    defer std.testing.allocator.free(r2);
    try std.testing.expectEqual(@as(usize, 1), tb.calls);
    try std.testing.expectEqualStrings(r1, r2);

    const r3 = cp.handleRequestWith("INPUT|test-client|echo hi", std.testing.allocator, &tb, testBackend);
    defer std.testing.allocator.free(r3);
    try std.testing.expectEqual(@as(usize, 2), tb.calls);

    const r4 = cp.handleRequestWith("TAIL|test-client|20", std.testing.allocator, &tb, testBackend);
    defer std.testing.allocator.free(r4);
    try std.testing.expectEqual(@as(usize, 3), tb.calls);
}

test "handleRequestWith rejects input when queue is full" {
    var cp = testCp(std.testing.allocator);
    cp.max_pending_inputs = 1;
    defer cp.clearPendingInputs();

    try std.testing.expect(cp.enqueueInput("zig-cp", "echo hi", false, 1, null));

    const resp = cp.handleRequestWith("INPUT|test-client|echo again", std.testing.allocator, null, testBackend);
    defer std.testing.allocator.free(resp);
    try std.testing.expectEqualStrings("ERR|BUSY|input_queue_full\n", resp);
}

test "handleRequestWith limits data lane but allows control lane" {
    var cp = testCp(std.testing.allocator);
    cp.max_inflight_data_requests = 1;
    cp.inflight_data_requests.store(1, .release);

    var tb = TestBackendCtx{};

    const data_resp = cp.handleRequestWith("TAIL|test-client|20", std.testing.allocator, &tb, testBackend);
    defer std.testing.allocator.free(data_resp);
    try std.testing.expectEqualStrings("ERR|BUSY|data_lane_full\n", data_resp);
    try std.testing.expectEqual(@as(usize, 0), tb.calls);

    const ping_resp = cp.handleRequestWith("PING", std.testing.allocator, &tb, testBackend);
    defer std.testing.allocator.free(ping_resp);
    try std.testing.expectEqual(@as(usize, 1), tb.calls);
}

test "handleRequestWith serves CAPABILITIES without backend call" {
    var cp = testCp(std.testing.allocator);
    cp.session_name = "ghostty-test";

    var tb = TestBackendCtx{};
    const resp = cp.handleRequestWith("CAPABILITIES", std.testing.allocator, &tb, testBackend);
    defer std.testing.allocator.free(resp);

    try std.testing.expectEqual(@as(usize, 0), tb.calls);
    try std.testing.expect(std.mem.startsWith(u8, resp, "OK|ghostty-test|CAPABILITIES|"));
    try std.testing.expect(std.mem.indexOf(u8, resp, "reads=STATE,CAPTURE_PANE,TAIL,HISTORY,WAIT_FOR,PANE_PID,CURSOR_POS,PANE_TITLE,LIST_TABS") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "writes=INPUT,RAW_INPUT,PASTE,SEND_KEYS,ACK_POLL") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "control=NEW_TAB,CLOSE_TAB,SWITCH_TAB,FOCUS") != null);
    // Clients (deckpilot send --tab) only aim input at a background tab
    // when the terminal says it routes INPUT|...|<tab> to that tab.
    try std.testing.expect(std.mem.indexOf(u8, resp, "features=input_tab_routing") != null);
}

test "handleRequestWith keeps legacy commands working without CAPABILITIES query" {
    var cp = testCp(std.testing.allocator);
    defer cp.cache.clear(std.testing.allocator);

    const ping = cp.handleRequestWith("PING", std.testing.allocator, null, contractBackend);
    defer std.testing.allocator.free(ping);
    try std.testing.expectEqualStrings("OK|PONG\n", ping);

    const state = cp.handleRequestWith("STATE|test-client|0", std.testing.allocator, null, contractBackend);
    defer std.testing.allocator.free(state);
    try std.testing.expectEqualStrings("OK|state\n", state);

    const tail = cp.handleRequestWith("TAIL|test-client|20", std.testing.allocator, null, contractBackend);
    defer std.testing.allocator.free(tail);
    try std.testing.expectEqualStrings("OK|tail\n", tail);

    const input = cp.handleRequestWith("INPUT|test-client|echo hi", std.testing.allocator, null, contractBackend);
    defer std.testing.allocator.free(input);
    try std.testing.expectEqualStrings("OK|input\n", input);

    const ack = cp.handleRequestWith("ACK_POLL|test-client", std.testing.allocator, null, contractBackend);
    defer std.testing.allocator.free(ack);
    try std.testing.expectEqualStrings("OK|ack\n", ack);
}

test "handleRequestWith returns deterministic ERR for unsupported command" {
    var cp = testCp(std.testing.allocator);

    const resp = cp.handleRequestWith("RAW_INPUT|test-client|hello", std.testing.allocator, null, contractBackend);
    defer std.testing.allocator.free(resp);
    try std.testing.expectEqualStrings("ERR|UNSUPPORTED|RAW_INPUT\n", resp);
}

test "control_plane test fixture: hwnd sentinel non-deref tripwire" {
    // Tripwire: pin the invariant that the `handleRequestWith` paths
    // exercised by the surrounding tests do NOT dereference `self.hwnd`.
    // `TEST_HWND_SENTINEL` is `@ptrFromInt(1)` — a non-null but invalid
    // pointer. If a future refactor adds a hwnd-touching call (e.g. routes
    // a command through `postMessageWarn`, `IsWindow`, or `@intFromPtr`
    // followed by a real Win32 op) into one of these dispatch paths, this
    // test will either AV (debug builds) or fail with an unexpected
    // response, forcing the change author to either:
    //   (a) update the test fixture to use a real message-only window via
    //       CreateWindowExW(HWND_MESSAGE, ...), or
    //   (b) move the test to integration/UIA where a real hwnd exists.
    //
    // The command set here mirrors the contracts pinned by
    // "handleRequestWith keeps legacy commands working ..." and the
    // CAPABILITIES / queue-full tests above. ack-action commands
    // (NEW_TAB, CLOSE_TAB, SWITCH_TAB, FOCUS) are intentionally excluded:
    // those routes dereference hwnd via `provNewTab` / `provCloseTab` /
    // `provSwitchTab` / `provFocus`, so iterating them with the sentinel
    // would be the very bug this tripwire detects.
    var cp = testCp(std.testing.allocator);
    defer cp.cache.clear(std.testing.allocator);

    const non_deref_cmds = [_][]const u8{
        "PING",
        "STATE|c|0",
        "TAIL|c|1",
        "INPUT|c|x",
        "ACK_POLL|c",
        "CAPABILITIES",
        "RAW_INPUT|c|x",
    };
    for (non_deref_cmds) |cmd| {
        const resp = cp.handleRequestWith(cmd, std.testing.allocator, null, contractBackend);
        defer std.testing.allocator.free(resp);
        // If we got here without segfault on hwnd=TEST_HWND_SENTINEL, the
        // sentinel is still safe for this command. Response shape is
        // checked elsewhere; this test only pins the non-deref invariant.
        try std.testing.expect(resp.len > 0);
    }
}

// ── #212: UI-thread stall watchdog ──
//
// These tests drive the module-level `pending_posted_at` / `last_drained_at`
// atomics directly via `resetWatchdogForTest` + the public store helpers,
// so the assertions don't depend on the wall clock or on any actual UI
// thread. `isStalledAt` takes the synthetic `now_ns` so each test pins a
// deterministic time.

test "isStalled: fresh state never alarms (no posts, no drains)" {
    resetWatchdogForTest();
    // Both sentinels at 0. Even at very large `now_ns` and tiny threshold,
    // we must NOT report stalled — that would be a spurious alarm before
    // CP has actually seen any traffic.
    try std.testing.expect(!isStalledAt(1_000_000_000_000, 1));
    try std.testing.expect(!isStalledAt(0, 0));
}

test "isStalled: post without subsequent drain past threshold returns true" {
    resetWatchdogForTest();
    const t_post: i64 = 1_000_000_000;
    pending_posted_at.store(t_post, .release);
    // 5ms threshold, simulate 10ms elapsed since post.
    const threshold_ns: i64 = 5 * std.time.ns_per_ms;
    const now: i64 = t_post + 10 * std.time.ns_per_ms;
    try std.testing.expect(isStalledAt(now, threshold_ns));
}

test "isStalled: post and drain at same instant is not stalled" {
    resetWatchdogForTest();
    const t: i64 = 1_000_000_000;
    pending_posted_at.store(t, .release);
    last_drained_at.store(t, .release);
    // Even far past the post timestamp, drained==posted means caught up,
    // so we are not stalled. (drained < posted is false.)
    const threshold_ns: i64 = 1 * std.time.ns_per_ms;
    const now: i64 = t + 1 * std.time.ns_per_s;
    try std.testing.expect(!isStalledAt(now, threshold_ns));
}

test "isStalled: post→drain→repost within threshold is not stalled" {
    resetWatchdogForTest();
    const t1: i64 = 1_000_000_000;
    pending_posted_at.store(t1, .release);
    last_drained_at.store(t1 + 1 * std.time.ns_per_ms, .release);
    // Second post happens AFTER the first drain — drained < posted now true.
    const t2: i64 = t1 + 5 * std.time.ns_per_ms;
    pending_posted_at.store(t2, .release);
    // 50ms threshold; only 10ms has elapsed since the second post.
    const threshold_ns: i64 = 50 * std.time.ns_per_ms;
    const now: i64 = t2 + 10 * std.time.ns_per_ms;
    try std.testing.expect(!isStalledAt(now, threshold_ns));
}

test "isStalled: post→drain→repost past threshold returns true" {
    resetWatchdogForTest();
    const t1: i64 = 1_000_000_000;
    pending_posted_at.store(t1, .release);
    last_drained_at.store(t1 + 1 * std.time.ns_per_ms, .release);
    const t2: i64 = t1 + 5 * std.time.ns_per_ms;
    pending_posted_at.store(t2, .release);
    // 50ms threshold; 100ms has elapsed since the second post — stalled.
    const threshold_ns: i64 = 50 * std.time.ns_per_ms;
    const now: i64 = t2 + 100 * std.time.ns_per_ms;
    try std.testing.expect(isStalledAt(now, threshold_ns));
}

test "lastObservation reflects the most recent stored values" {
    resetWatchdogForTest();
    const tp: i64 = 12_345;
    const td: i64 = 67_890;
    pending_posted_at.store(tp, .release);
    last_drained_at.store(td, .release);
    const obs = lastObservation();
    try std.testing.expectEqual(tp, obs.pending_posted_at);
    try std.testing.expectEqual(td, obs.last_drained_at);
}

// ── drainPendingInputs tab routing ──

/// Stand-in for a core surface: records the bytes queued to its PTY.
const TestInputSurface = struct {
    got: std.ArrayListUnmanaged(u8) = .{},

    fn queueIo(self: *TestInputSurface, msg: @import("../../termio.zig").Message, _: anytype) void {
        switch (msg) {
            .write_small => |v| self.got.appendSlice(std.testing.allocator, v.data[0..v.len]) catch unreachable,
            .write_alloc => |v| {
                self.got.appendSlice(std.testing.allocator, v.data) catch unreachable;
                v.alloc.free(v.data);
            },
            else => unreachable,
        }
    }
};

/// Stand-in for App: tabs 0..n-1, one of them active.
const TestInputRouter = struct {
    surfaces: []TestInputSurface,
    /// null: no active surface (a tab is closing / switching).
    active: ?usize,

    pub fn controlInputSurface(self: *TestInputRouter, tab: ?usize) ?*TestInputSurface {
        const idx = tab orelse (self.active orelse return null);
        if (idx >= self.surfaces.len) return null;
        return &self.surfaces[idx];
    }
};

// Every window shape (1..3 tabs) x active tab (each tab, or none while a
// tab is closing) x requested tab (none, each existing tab, one past the
// end) x input kind (INPUT / RAW_INPUT) x text size (fits the small message
// / needs an allocation): the text reaches exactly the requested tab (the
// active one when none was named); a missing tab gets nothing and is not
// acknowledged; an input for the active tab while there is none stays
// queued, unacknowledged.
test "drainPendingInputs routes each input to its tab" {
    const alloc = std.testing.allocator;
    const long_text = "x" ** 200;
    var cases: usize = 0;
    for (1..4) |n| {
        for (0..n + 1) |active_choice| {
            const active: ?usize = if (active_choice == n) null else active_choice;
            for (0..n + 2) |choice| {
                const tab: ?usize = if (choice == 0) null else choice - 1;
                for ([_]bool{ false, true }) |raw| {
                    for ([_][]const u8{ "hello\r", long_text }) |text| {
                        cases += 1;
                        var cp = testCp(alloc);
                        defer cp.clearPendingInputs();

                        var surfaces: [3]TestInputSurface = .{ .{}, .{}, .{} };
                        defer for (&surfaces) |*s| s.got.deinit(alloc);
                        var router: TestInputRouter = .{ .surfaces = surfaces[0..n], .active = active };

                        try std.testing.expect(cp.enqueueInput("t", text, raw, 7, tab));
                        cp.drainPendingInputs(&router);

                        const target: ?usize = if (tab) |t| (if (t < n) t else null) else active;
                        for (0..n) |i| {
                            const want: []const u8 = if (target != null and target.? == i) text else "";
                            try std.testing.expectEqualStrings(want, surfaces[i].got.items);
                        }
                        const acked: u32 = if (target != null) 7 else 0;
                        try std.testing.expectEqual(acked, cp.last_drained_cmd_id);
                        const still_queued: usize = if (tab == null and active == null) 1 else 0;
                        try std.testing.expectEqual(still_queued, cp.pendingInputLen());
                    }
                }
            }
        }
    }
    // sum over n=1..3 of (n+1) active choices * (n+2) tab choices * 2 * 2
    try std.testing.expectEqual(@as(usize, (2 * 3 + 3 * 4 + 4 * 5) * 4), cases);
}

// Inputs for the active tab that arrive while no tab is active wait in
// order, ahead of later inputs, and all go out once a tab is active again.
test "drainPendingInputs keeps active-tab inputs queued while no tab is active" {
    const alloc = std.testing.allocator;
    var cp = testCp(alloc);
    defer cp.clearPendingInputs();
    var surfaces: [2]TestInputSurface = .{ .{}, .{} };
    defer for (&surfaces) |*s| s.got.deinit(alloc);
    var router: TestInputRouter = .{ .surfaces = surfaces[0..], .active = null };

    try std.testing.expect(cp.enqueueInput("t", "A", false, 1, null));
    try std.testing.expect(cp.enqueueInput("t", "x", false, 2, 0)); // explicit tab still delivered
    try std.testing.expect(cp.enqueueInput("t", "B", false, 3, null));
    cp.drainPendingInputs(&router);
    try std.testing.expectEqualStrings("x", surfaces[0].got.items);
    try std.testing.expectEqual(@as(usize, 2), cp.pendingInputLen());
    try std.testing.expectEqual(@as(u32, 2), cp.last_drained_cmd_id);

    try std.testing.expect(cp.enqueueInput("t", "C", false, 4, null));
    router.active = 1;
    cp.drainPendingInputs(&router);
    try std.testing.expectEqualStrings("ABC", surfaces[1].got.items);
    try std.testing.expectEqual(@as(usize, 0), cp.pendingInputLen());
    try std.testing.expectEqual(@as(u32, 4), cp.last_drained_cmd_id);
}

// One drain carrying inputs for several tabs keeps each tab's order, and
// the acknowledgement covers the inputs that were delivered.
test "drainPendingInputs splits a mixed batch by tab in order" {
    const alloc = std.testing.allocator;
    var cp = testCp(alloc);
    defer cp.clearPendingInputs();
    var surfaces: [2]TestInputSurface = .{ .{}, .{} };
    defer for (&surfaces) |*s| s.got.deinit(alloc);
    var router: TestInputRouter = .{ .surfaces = surfaces[0..], .active = 1 };

    try std.testing.expect(cp.enqueueInput("t", "a1", false, 1, 0));
    try std.testing.expect(cp.enqueueInput("t", "b1", false, 2, null));
    try std.testing.expect(cp.enqueueInput("t", "a2", true, 3, 0));
    try std.testing.expect(cp.enqueueInput("t", "zz", false, 4, 5));
    try std.testing.expect(cp.enqueueInput("t", "b2", true, 5, 1));
    cp.drainPendingInputs(&router);

    try std.testing.expectEqualStrings("a1a2", surfaces[0].got.items);
    try std.testing.expectEqualStrings("b1b2", surfaces[1].got.items);
    try std.testing.expectEqual(@as(u32, 5), cp.last_drained_cmd_id);
}

// A batch whose only input names a missing tab acknowledges nothing, so the
// sender's ACK_POLL never reports it as delivered.
test "drainPendingInputs does not acknowledge an undeliverable input" {
    const alloc = std.testing.allocator;
    var cp = testCp(alloc);
    defer cp.clearPendingInputs();
    var surfaces: [1]TestInputSurface = .{.{}};
    defer surfaces[0].got.deinit(alloc);
    var router: TestInputRouter = .{ .surfaces = surfaces[0..], .active = 0 };

    try std.testing.expect(cp.enqueueInput("t", "lost", false, 9, 3));
    cp.drainPendingInputs(&router);
    try std.testing.expectEqualStrings("", surfaces[0].got.items);
    try std.testing.expectEqual(@as(u32, 0), cp.last_drained_cmd_id);
}
